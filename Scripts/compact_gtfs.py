#!/usr/bin/env python3
"""
compact_gtfs.py — Phase 1 Pipeline d'extraction et de compactage GTFS pour le moteur CSA Flow.

Deux modes d'entrée supportés :
  1. Archive/dossier GTFS officiel (ex. IDFM Open Data) :
       python3 Scripts/compact_gtfs.py --gtfs /chemin/vers/IDFM-gtfs.zip --output Flow/Data/transit_schedule.bin
  2. Génération initiale à partir des référentiels locaux Flow (linesstops.json + gares/arrêts IDF) :
       python3 Scripts/compact_gtfs.py --bootstrap-from-flow --output Flow/Data/transit_schedule.bin

Sorties supportées :
  - Format binaire plat aligné (`FCSA` v1) indexé en Int32 pour lecture ultra-rapide en ContiguousArray<Connection>
  - Format JSON compact (`--json <chemin.json>`) indexé en Int32 pour inspection/debug
"""

from __future__ import annotations

import argparse
import csv
import datetime
import io
import json
import math
import struct
import sys
import unicodedata
import zipfile
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Set, Tuple

MAGIC = b"FCSA"
FORMAT_VERSION = 1

# Modes de transport CSA (UInt8)
MODE_TRAM = 0
MODE_METRO = 1
MODE_RER = 2
MODE_TRANSILIEN = 3
MODE_CABLE = 4
MODE_BUS = 5


@dataclass
class CompactLine:
    id: int
    code: str
    name: str
    mode: int
    color_hex: str


@dataclass
class CompactStop:
    id: int
    name: str
    latitude: float
    longitude: float
    parent_station_id: Optional[int]


@dataclass
class CompactTransfer:
    from_stop: int
    to_stop: int
    duration_seconds: int


# Connection tuple: (departure_stop, arrival_stop, departure_time, arrival_time, trip_id, line_id)
ConnectionTuple = Tuple[int, int, int, int, int, int]


def normalize_name(text: str) -> str:
    text = unicodedata.normalize("NFD", text.lower().strip())
    text = "".join(ch for ch in text if unicodedata.category(ch) != "Mn")
    text = text.replace("œ", "oe").replace("æ", "ae")
    for ch in ("-", "'", "\u2019", ".", ",", "/", "(", ")"):
        text = text.replace(ch, " ")
    tokens = []
    for tok in text.split():
        if tok == "st":
            tokens.append("saint")
        elif tok == "ste":
            tokens.append("sainte")
        elif tok == "pdt":
            tokens.append("president")
        else:
            tokens.append(tok)
    return " ".join(tokens)


def parse_gtfs_time(raw: str) -> Optional[int]:
    raw = raw.strip()
    if not raw:
        return None
    parts = raw.split(":")
    if len(parts) != 3:
        return None
    try:
        return int(parts[0]) * 3600 + int(parts[1]) * 60 + int(parts[2])
    except ValueError:
        return None


def haversine_meters(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    r = 6_371_000.0
    p1 = math.radians(lat1)
    p2 = math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lon2 - lon1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * r * math.atan2(math.sqrt(a), math.sqrt(1 - a))


class GTFSReader:
    """Lit indifféremment un dossier GTFS décompressé ou une archive .zip."""

    def __init__(self, source: Path):
        self.source = source
        self._zip: Optional[zipfile.ZipFile] = None
        self._zip_lookup: Dict[str, str] = {}
        if source.is_file() and zipfile.is_zipfile(source):
            self._zip = zipfile.ZipFile(source, "r")
            for member in self._zip.namelist():
                base = Path(member).name
                if base and not member.endswith("/"):
                    self._zip_lookup[base] = member
        elif not source.is_dir():
            raise FileNotFoundError(f"Source GTFS introuvable ou invalide : {source}")

    def close(self) -> None:
        if self._zip is not None:
            self._zip.close()

    def exists(self, filename: str) -> bool:
        if self._zip is not None:
            return filename in self._zip_lookup
        return (self.source / filename).is_file()

    def iter_csv(self, filename: str) -> Iterable[Dict[str, str]]:
        if not self.exists(filename):
            return
        if self._zip is not None:
            member = self._zip_lookup[filename]
            with self._zip.open(member, "r") as raw_stream:
                text_stream = io.TextIOWrapper(raw_stream, encoding="utf-8-sig", newline="")
                yield from csv.DictReader(text_stream)
        else:
            with open(self.source / filename, "r", encoding="utf-8-sig", newline="") as f:
                yield from csv.DictReader(f)


def select_representative_services(reader: GTFSReader) -> Optional[Set[str]]:
    """
    Sélectionne le jeu de service_id d'un mardi représentatif (hors jours fériés)
    afin de ne pas dupliquer les circulations de plusieurs jours dans la même table CSA.
    """
    if not reader.exists("calendar.txt") and not reader.exists("calendar_dates.txt"):
        return None

    date_counts: Dict[str, Set[str]] = defaultdict(set)
    weekday_services: List[Tuple[str, str, str]] = []

    if reader.exists("calendar.txt"):
        for row in reader.iter_csv("calendar.txt"):
            if row.get("tuesday") == "1":
                sid = row["service_id"].strip()
                start = row.get("start_date", "20000101").strip()
                end = row.get("end_date", "20991231").strip()
                weekday_services.append((sid, start, end))

    candidate_date: Optional[str] = None
    if weekday_services:
        starts = sorted(s for _, s, _ in weekday_services)
        mid_start = starts[len(starts) // 2]
        try:
            dt = datetime.datetime.strptime(mid_start, "%Y%m%d").date()
            while dt.weekday() != 1:  # 1 = Mardi
                dt += datetime.timedelta(days=1)
            candidate_date = dt.strftime("%Y%m%d")
            for sid, start, end in weekday_services:
                if start <= candidate_date <= end:
                    date_counts[candidate_date].add(sid)
        except ValueError:
            candidate_date = None

    if reader.exists("calendar_dates.txt"):
        for row in reader.iter_csv("calendar_dates.txt"):
            d = (row.get("date") or "").strip()
            sid = (row.get("service_id") or "").strip()
            exc = (row.get("exception_type") or "").strip()
            if candidate_date is not None:
                if d == candidate_date:
                    if exc == "1":
                        date_counts[candidate_date].add(sid)
                    elif exc == "2":
                        date_counts[candidate_date].discard(sid)
            else:
                if exc == "1":
                    date_counts[d].add(sid)

    if candidate_date and date_counts.get(candidate_date):
        return date_counts[candidate_date]

    if date_counts:
        best_date = max(date_counts.items(), key=lambda kv: len(kv[1]))[0]
        return date_counts[best_date]

    if weekday_services:
        return {sid for sid, _, _ in weekday_services}

    return None


def gtfs_mode_from_route(route_type: str, short_name: str) -> int:
    upper = short_name.upper().strip()
    if route_type == "0":
        return MODE_TRAM
    if route_type == "1":
        return MODE_METRO
    if route_type == "6":
        return MODE_CABLE
    if route_type == "2":
        if upper in {"A", "B", "C", "D", "E"} or upper.startswith("RER"):
            return MODE_RER
        return MODE_TRANSILIEN
    return MODE_BUS


def extract_from_gtfs(gtfs_path: Path, allowed_route_types: Set[str]) -> Tuple[
    List[CompactLine], List[CompactStop], List[CompactTransfer], List[ConnectionTuple]
]:
    reader = GTFSReader(gtfs_path)
    try:
        active_services = select_representative_services(reader)

        # 1. routes.txt
        route_id_to_line: Dict[str, int] = {}
        lines: List[CompactLine] = []
        for row in reader.iter_csv("routes.txt"):
            rtype = (row.get("route_type") or "").strip()
            if rtype not in allowed_route_types:
                continue
            rid = row["route_id"].strip()
            short_name = (row.get("route_short_name") or row.get("route_long_name") or rid).strip()
            long_name = (row.get("route_long_name") or short_name).strip()
            color = (row.get("route_color") or "0055C8").strip().lstrip("#")
            mode = gtfs_mode_from_route(rtype, short_name)
            code = short_name
            if mode == MODE_METRO and not code.upper().startswith("M"):
                code = f"M{code}"
            elif mode == MODE_RER and not code.upper().startswith("RER"):
                code = f"RER {code}"
            elif mode == MODE_TRAM and not code.upper().startswith("T"):
                code = f"T{code}"

            line_idx = len(lines)
            route_id_to_line[rid] = line_idx
            lines.append(
                CompactLine(
                    id=line_idx,
                    code=code,
                    name=long_name,
                    mode=mode,
                    color_hex=f"#{color}",
                )
            )

        # 2. trips.txt
        trip_id_to_int: Dict[str, Tuple[int, int]] = {}
        for row in reader.iter_csv("trips.txt"):
            rid = (row.get("route_id") or "").strip()
            if rid not in route_id_to_line:
                continue
            sid = (row.get("service_id") or "").strip()
            if active_services is not None and sid not in active_services:
                continue
            tid = row["trip_id"].strip()
            compact_tid = len(trip_id_to_int)
            trip_id_to_int[tid] = (compact_tid, route_id_to_line[rid])

        # 3. stop_times.txt
        used_gtfs_stops: Set[str] = set()
        stop_times_by_trip: Dict[int, List[Tuple[int, str, int, int]]] = defaultdict(list)

        for row in reader.iter_csv("stop_times.txt"):
            tid = (row.get("trip_id") or "").strip()
            trip_info = trip_id_to_int.get(tid)
            if trip_info is None:
                continue
            arr = parse_gtfs_time(row.get("arrival_time") or "")
            dep = parse_gtfs_time(row.get("departure_time") or "")
            if arr is None or dep is None:
                continue
            seq = int((row.get("stop_sequence") or "0").strip())
            stop_id_raw = row["stop_id"].strip()
            used_gtfs_stops.add(stop_id_raw)
            stop_times_by_trip[trip_info[0]].append((seq, stop_id_raw, arr, dep))

        # 4. stops.txt
        raw_stops: Dict[str, Dict[str, str]] = {}
        for row in reader.iter_csv("stops.txt"):
            raw_stops[row["stop_id"].strip()] = row

        parent_ids_needed: Set[str] = set()
        for sid in list(used_gtfs_stops):
            row = raw_stops.get(sid)
            if row:
                pid = (row.get("parent_station") or "").strip()
                if pid and pid in raw_stops:
                    parent_ids_needed.add(pid)

        all_keep_stops = parent_ids_needed | used_gtfs_stops
        gtfs_stop_to_int: Dict[str, int] = {}
        stops: List[CompactStop] = []

        for sid in sorted(parent_ids_needed):
            row = raw_stops[sid]
            idx = len(stops)
            gtfs_stop_to_int[sid] = idx
            stops.append(
                CompactStop(
                    id=idx,
                    name=(row.get("stop_name") or sid).strip(),
                    latitude=float(row.get("stop_lat") or 0.0),
                    longitude=float(row.get("stop_lon") or 0.0),
                    parent_station_id=None,
                )
            )

        for sid in sorted(all_keep_stops - parent_ids_needed):
            row = raw_stops.get(sid)
            if not row:
                continue
            pid_raw = (row.get("parent_station") or "").strip()
            parent_int = gtfs_stop_to_int.get(pid_raw) if pid_raw else None
            idx = len(stops)
            gtfs_stop_to_int[sid] = idx
            stops.append(
                CompactStop(
                    id=idx,
                    name=(row.get("stop_name") or sid).strip(),
                    latitude=float(row.get("stop_lat") or 0.0),
                    longitude=float(row.get("stop_lon") or 0.0),
                    parent_station_id=parent_int,
                )
            )

        # 5. transfers.txt + correspondances implicites intra-station parente
        transfer_map: Dict[Tuple[int, int], int] = {}
        if reader.exists("transfers.txt"):
            for row in reader.iter_csv("transfers.txt"):
                if (row.get("transfer_type") or "0").strip() == "3":
                    continue
                fs = gtfs_stop_to_int.get((row.get("from_stop_id") or "").strip())
                ts = gtfs_stop_to_int.get((row.get("to_stop_id") or "").strip())
                if fs is None or ts is None or fs == ts:
                    continue
                dur_str = (row.get("min_transfer_time") or "").strip()
                dur = int(dur_str) if dur_str.isdigit() else 180
                prev = transfer_map.get((fs, ts))
                if prev is None or dur < prev:
                    transfer_map[(fs, ts)] = dur

        children_by_parent: Dict[int, List[int]] = defaultdict(list)
        for s in stops:
            if s.parent_station_id is not None:
                children_by_parent[s.parent_station_id].append(s.id)

        for _, child_ids in children_by_parent.items():
            for a in child_ids:
                for b in child_ids:
                    if a != b and (a, b) not in transfer_map:
                        transfer_map[(a, b)] = 180

        transfers = [
            CompactTransfer(from_stop=a, to_stop=b, duration_seconds=dur)
            for (a, b), dur in sorted(transfer_map.items())
        ]

        # 6. Connexions triées par departureTime croissant
        trip_to_line: Dict[int, int] = {ctid: lid for ctid, lid in trip_id_to_int.values()}
        connections: List[ConnectionTuple] = []

        for compact_tid, st_list in stop_times_by_trip.items():
            if len(st_list) < 2:
                continue
            st_list.sort(key=lambda item: item[0])
            line_id = trip_to_line[compact_tid]
            for i in range(len(st_list) - 1):
                _, dep_sid_raw, _, dep_t = st_list[i]
                _, arr_sid_raw, arr_t, _ = st_list[i + 1]
                dep_sid = gtfs_stop_to_int.get(dep_sid_raw)
                arr_sid = gtfs_stop_to_int.get(arr_sid_raw)
                if dep_sid is None or arr_sid is None or dep_sid == arr_sid:
                    continue
                if arr_t < dep_t:
                    arr_t = dep_t
                connections.append((dep_sid, arr_sid, dep_t, arr_t, compact_tid, line_id))

        connections.sort(key=lambda c: (c[2], c[3], c[4]))
        return lines, stops, transfers, connections
    finally:
        reader.close()


# ---------------------------------------------------------------------------
# Mode Bootstrap depuis les fichiers locaux Flow (linesstops.json + gares IDF)
# ---------------------------------------------------------------------------


def extract_paths_from_line(line_obj: dict) -> List[List[str]]:
    """Extrait les parcours ordonnés (tronc + branches) d'une ligne de linesstops.json."""

    def station_names(items: list) -> List[str]:
        return [s["nom"] for s in items if not s.get("isUnderConstruction", False)]

    def dedupe_consecutive(seq: List[str]) -> List[str]:
        out: List[str] = []
        for st in seq:
            if not out or out[-1] != st:
                out.append(st)
        return out

    def decode_dir_field(val) -> Tuple[List[str], List[List[str]]]:
        if not val:
            return [], []
        if isinstance(val, list) and val:
            if "stations" in val[0]:
                return [], [station_names(b["stations"]) for b in val if b.get("stations")]
            return station_names(val), []
        return [], []

    code = (line_obj.get("id") or "").strip()

    # Missions réelles pour les réseaux complexes multi-branches (évite les diamétrales impossibles)
    if code == "RER C":
        trunk_all = station_names(line_obj.get("tronc_central") or [])
        branches_map = {
            (b.get("id") or ""): station_names(b.get("stations") or [])
            for b in (line_obj.get("branches") or [])
        }
        if trunk_all and "Champ de Mars-Tour Eiffel" in trunk_all and "Choisy-le-Roi" in trunk_all:
            idx_cm = trunk_all.index("Champ de Mars-Tour Eiffel")
            idx_inv = trunk_all.index("Invalides")
            idx_choisy = trunk_all.index("Choisy-le-Roi")
            idx_juvisy = trunk_all.index("Juvisy")
            idx_bret = trunk_all.index("Brétigny")

            north_pontoise = trunk_all[: idx_cm + 1]  # Pontoise -> Champ de Mars
            central_trunk = trunk_all[idx_cm : idx_choisy + 1]  # Champ de Mars -> Choisy-le-Roi
            central_invalides = trunk_all[idx_inv : idx_choisy + 1]  # Invalides -> Choisy-le-Roi
            choisy_to_juvisy = trunk_all[idx_choisy + 1 : idx_juvisy + 1]
            choisy_to_bret = trunk_all[idx_choisy + 1 : idx_bret + 1]
            etampes_tail = trunk_all[idx_bret + 1 :]

            # Versailles-Château RG -> Javel -> Champ de Mars
            versailles_west = branches_map.get("Versailles-Château", [])
            # Saint-Quentin -> Saint-Cyr -> Versailles-Chantiers -> Viroflay-Rive Gauche -> ... -> Javel
            sqy_head = branches_map.get("Saint-Quentin-en-Yvelines", [])
            viroflay_tail = (
                versailles_west[versailles_west.index("Viroflay-Rive Gauche") :]
                if "Viroflay-Rive Gauche" in versailles_west
                else []
            )
            sqy_west = sqy_head + viroflay_tail
            massy_tail = branches_map.get("Massy-Palaiseau", [])
            dourdan_tail = branches_map.get("Dourdan-la-Forêt", [])

            rer_c_missions = [
                # C1-C2 : Pontoise <-> Massy-Palaiseau (via Ermont, Paris, Choisy, Pont de Rungis)
                dedupe_consecutive(north_pontoise + central_trunk + massy_tail),
                # C5 : Versailles-Château Rive Gauche <-> Juvisy
                dedupe_consecutive(versailles_west + central_trunk + choisy_to_juvisy),
                # C7-C6 : Saint-Quentin-en-Yvelines <-> Saint-Martin d'Étampes (ELBA / SARA)
                dedupe_consecutive(sqy_west + central_trunk + choisy_to_bret + etampes_tail),
                # C4 : Invalides <-> Dourdan-la-Forêt (DEBA / DEBO)
                dedupe_consecutive(central_invalides + choisy_to_bret + dourdan_tail),
            ]
            return [m for m in rer_c_missions if len(m) >= 2]

    if code == "RER A":
        west_map = {
            (b.get("id") or ""): station_names(b.get("stations") or [])
            for b in (line_obj.get("branches_ouest") or [])
        }
        east_map = {
            (b.get("id") or ""): station_names(b.get("stations") or [])
            for b in (line_obj.get("branches_est") or [])
        }
        trunk = station_names(line_obj.get("tronc_central") or [])
        if west_map and east_map and trunk:
            cergy = west_map.get("Cergy", [])
            poissy = west_map.get("Poissy", [])
            st_germain = west_map.get("St-Germain", [])
            boissy = east_map.get("Boissy", [])
            mlv = east_map.get("Marne-la-Vallée", [])
            # Respect des dessertes RATP/SNCF réelles : Cergy/Poissy <-> MLV/Boissy, St-Germain <-> Boissy/MLV
            rer_a_missions = [
                dedupe_consecutive(cergy + trunk + mlv),
                dedupe_consecutive(poissy + trunk + boissy),
                dedupe_consecutive(st_germain + trunk + boissy),
                dedupe_consecutive(st_germain + trunk + mlv),
            ]
            return [m for m in rer_a_missions if len(m) >= 2]

    structure = line_obj.get("structure", "linear")
    if "stations" in line_obj and line_obj["stations"]:
        names = station_names(line_obj["stations"])
        return [names] if len(names) >= 2 else []

    if structure == "branched":
        trunk = station_names(line_obj.get("tronc_commun") or line_obj.get("stations_tronc") or [])
        raw_branches = [b for b in (line_obj.get("branches") or []) if b.get("stations")]
        if raw_branches:
            paths = []
            # Détecter une navette transversale (ex. H Pontoise -> Creil) dont le départ n'est pas relié au tronc
            branch_endpoints = {
                s for b in raw_branches for s in station_names(b["stations"])
            }
            trunk_tail = trunk[-1] if trunk else None
            for b in raw_branches:
                br = station_names(b["stations"])
                if code == "H" and (b.get("id") == "Creil" or (br and br[0] == "Pontoise" and trunk_tail == "Épinay-Villetaneuse")):
                    if len(br) >= 2:
                        paths.append(dedupe_consecutive(br))
                elif br and trunk and br[0] in branch_endpoints and trunk_tail and br[0] != trunk_tail and len(br) >= 8 and b.get("id") == "Creil":
                    paths.append(dedupe_consecutive(br))
                else:
                    combined = dedupe_consecutive(trunk + br)
                    if len(combined) >= 2:
                        paths.append(combined)
            return paths
        return [trunk] if len(trunk) >= 2 else []

    top_branches: List[List[str]] = []
    lead_in: List[str] = []
    trunk = station_names(
        line_obj.get("tronc_central")
        or line_obj.get("tronc_commun")
        or line_obj.get("stations_tronc")
        or []
    )
    end_branches: List[List[str]] = []
    lead_out: List[str] = []

    for key in ("branches_ouest", "branches_nord"):
        if line_obj.get(key):
            top_branches.extend(station_names(b["stations"]) for b in line_obj[key] if b.get("stations"))

    if not top_branches:
        for key in ("nord_ouest", "ouest", "nord"):
            lin, brs = decode_dir_field(line_obj.get(key))
            lead_in.extend(lin)
            top_branches.extend(brs)

    for key in ("branches_est", "branches_sud"):
        if line_obj.get(key):
            end_branches.extend(station_names(b["stations"]) for b in line_obj[key] if b.get("stations"))

    for key in ("sud", "est", "sud_est", "nord_est", "sud_ouest"):
        lin, brs = decode_dir_field(line_obj.get(key))
        lead_out.extend(lin)
        end_branches.extend(brs)

    starts = top_branches if top_branches else ([lead_in] if lead_in else [[]])
    ends = end_branches if end_branches else ([lead_out] if lead_out else [[]])

    paths: List[List[str]] = []
    max_pairs = max(len(starts), len(ends))
    for i in range(max_pairs):
        s_part = starts[i % len(starts)]
        e_part = ends[i % len(ends)]
        combined = dedupe_consecutive(s_part + trunk + e_part)
        if len(combined) >= 2:
            paths.append(combined)

    return paths


# Alias & coordonnées explicites vérifiées pour les arrêts non-standardisés dans linesstops.json
LINE_STATION_COORD_OVERRIDES: Dict[Tuple[str, str], Tuple[float, float]] = {
    ("RER B", "aeroport cdg 2 tgv"): (49.00412, 2.57090),
    ("T1", "les barbanniers"): (48.93610, 2.30355),
    ("T1", "gilbert bonnemaison"): (48.93327, 2.30183),  # Timbaud / Gennevilliers sur T1
    ("T1", "chemin des mariniers"): (48.93480, 2.32420),  # entre Parc des Chanteraines et La Noue
    ("T3B", "porte de saint mande"): (48.84430, 2.41095),
    ("T7", "coeur d orly"): (48.73412, 2.37112),
    ("M18", "cea saint aubin"): (48.72993, 2.16138),
    ("M18", "orsay gif"): (48.71215, 2.17329),
    ("M18", "saint quentin est"): (48.76013, 2.07183),
    ("M18", "massy opera"): (48.73149, 2.29081),
}

LINE_STATION_NAME_ALIASES: Dict[Tuple[str, str], str] = {
    ("RER B", "aeroport cdg 1"): "aeroport cdg 1 terminal 3 rer",
    ("RER C", "avenue du president kennedy"): "avenue du president kennedy maison de radio france",
    ("RER D", "le mee sur seine"): "le mee",
    ("J", "clairiere de verneuil"): "les clairieres de verneuil",
    ("L", "garches marne la coquette"): "garches marnes la coquette",
    ("T1", "luth"): "le luth",
    ("T1", "gare de gennevilliers"): "gennevilliers",
    ("T4", "clichy sous bois"): "clichy sous bois mairie",
    ("T4", "romainville hauts de clichy"): "romain rolland",
    ("T8", "pablo picasso"): "pablo neruda",
    ("C1", "pointe du lac"): "creteil pointe du lac",
    ("C1", "limeil brevannes plage bleue"): "limeil brevannes",
    ("C1", "valenton le chateau"): "valenton",
    ("C1", "la vegetale la fontaine saint martin"): "la vegetale",
    ("M15", "villiers champigny bry"): "bry villiers champigny",
    ("M16", "le bourget rer"): "le bourget",
    ("M16", "chelles"): "chelles gournay",
    ("M17", "le bourget rer"): "le bourget",
    ("M17", "aeroport charles de gaulle terminal 2"): "aeroport charles de gaulle t2",
    ("M18", "antonypole"): "antonypole wissous centre",
}


class FlowCoordResolver:
    def __init__(self, data_dir: Path) -> None:
        self.by_line: Dict[str, Dict[str, Tuple[float, float]]] = defaultdict(dict)
        self.global_candidates: Dict[str, List[Tuple[float, float]]] = defaultdict(list)
        self.bus_candidates: Dict[str, List[Tuple[float, float]]] = defaultdict(list)
        self._load(data_dir)

    @staticmethod
    def _normalize_res_token(token: str) -> str:
        t = token.strip().upper()
        if t.startswith("METRO "):
            num = t[6:].strip()
            return "M" + ("3BIS" if num == "3B" else "7BIS" if num == "7B" else num)
        if t.startswith("TRAM "):
            return "T" + t[5:].strip()
        if t.startswith("TRAIN "):
            return t[6:].strip()
        if t.startswith("CABLE "):
            return "C" + t[6:].strip()
        if t.startswith("RER "):
            return t
        return t

    def _load(self, data_dir: Path) -> None:
        rail_json = data_dir / "gares-et-stations-du-reseau-ferre-dile-de-france-donnee-generalisee.json"
        if rail_json.is_file():
            with open(rail_json, "r", encoding="utf-8") as f:
                items = json.load(f)
            for item in items:
                gp = item.get("geo_point_2d") or {}
                lat = gp.get("lat")
                lon = gp.get("lon")
                if lat is None or lon is None:
                    continue
                coord = (float(lat), float(lon))
                res_parts = [self._normalize_res_token(p) for p in (item.get("res_com") or "").split("/") if p.strip()]
                for field in ("nom_zdc", "nom_zda", "nom_long"):
                    val = item.get(field)
                    if not val:
                        continue
                    key = normalize_name(val)
                    self.global_candidates[key].append(coord)
                    for lkey in res_parts:
                        self.by_line[lkey].setdefault(key, coord)

        arrets_csv = data_dir / "arrets-lignes.csv"
        if arrets_csv.is_file():
            with open(arrets_csv, "r", encoding="utf-8-sig", newline="") as f:
                reader = csv.DictReader(f, delimiter=";")
                for row in reader:
                    mode = (row.get("mode") or "").lower()
                    name = row.get("stop_name") or ""
                    try:
                        lat = float(row.get("stop_lat") or "")
                        lon = float(row.get("stop_lon") or "")
                    except ValueError:
                        continue
                    coord = (lat, lon)
                    key = normalize_name(name)
                    if mode == "bus":
                        self.bus_candidates[key].append(coord)
                        continue
                    short = (row.get("shortname") or "").strip().upper()
                    if mode == "metro":
                        lkey = "M" + ("3BIS" if short == "3B" else "7BIS" if short == "7B" else short)
                    elif mode == "rapidtransit":
                        lkey = "RER " + short
                    else:
                        lkey = short
                    # Prioritaire pour le quai exact de la ligne
                    self.by_line[lkey][key] = coord
                    self.global_candidates[key].append(coord)

        proj_json = data_dir / "projets_arrets_idf.geojson"
        if proj_json.is_file():
            with open(proj_json, "r", encoding="utf-8") as f:
                feats = json.load(f).get("features") or []
            for feat in feats:
                p = feat.get("properties") or {}
                n = p.get("nom_arret") or ""
                gp = p.get("geo_point_2d") or {}
                lat = gp.get("lat")
                lon = gp.get("lon")
                if not n or lat is None or lon is None:
                    continue
                coord = (float(lat), float(lon))
                key = normalize_name(n)
                indice = (p.get("indice") or "").strip().upper()
                if indice and indice != "NR":
                    pmode = (p.get("mode") or "").lower()
                    lkey = f"M{indice}" if "met" in pmode or "mét" in pmode else (f"T{indice}" if "tram" in pmode else indice)
                    self.by_line[lkey].setdefault(key, coord)
                self.global_candidates[key].append(coord)

    def line_anchor(self, line_code: str) -> Optional[Tuple[float, float]]:
        pts = list(self.by_line.get(line_code.upper(), {}).values())
        if not pts:
            return None
        return (sum(p[0] for p in pts) / len(pts), sum(p[1] for p in pts) / len(pts))

    def lookup(self, station_name: str, line_code: str, anchor: Optional[Tuple[float, float]] = None) -> Optional[Tuple[float, float]]:
        lkey = line_code.upper()
        norm = normalize_name(station_name)

        if (lkey, norm) in LINE_STATION_COORD_OVERRIDES:
            return LINE_STATION_COORD_OVERRIDES[(lkey, norm)]

        alias = LINE_STATION_NAME_ALIASES.get((lkey, norm))
        lookup_norms = [norm, alias] if alias else [norm]

        line_dict = self.by_line.get(lkey, {})
        for candidate_norm in lookup_norms:
            if candidate_norm in line_dict:
                return line_dict[candidate_norm]

        for candidate_norm in lookup_norms:
            cands = self.global_candidates.get(candidate_norm) or []
            if cands:
                if anchor:
                    return min(cands, key=lambda c: haversine_meters(c[0], c[1], anchor[0], anchor[1]))
                return cands[0]

        if " - " in station_name:
            prefix = normalize_name(station_name.split(" - ")[0])
            if prefix in line_dict:
                return line_dict[prefix]
            cands = self.global_candidates.get(prefix) or []
            if cands and anchor:
                best = min(cands, key=lambda c: haversine_meters(c[0], c[1], anchor[0], anchor[1]))
                if haversine_meters(best[0], best[1], anchor[0], anchor[1]) < 35_000:
                    return best

        for candidate_norm in lookup_norms:
            bus_cands = self.bus_candidates.get(candidate_norm) or []
            if bus_cands and anchor:
                return min(bus_cands, key=lambda c: haversine_meters(c[0], c[1], anchor[0], anchor[1]))

        return None


# Parcours directionnels explicites pour les lignes à boucle à sens unique ("structure": "looped")
# car une simple inversion du tableau plat mélangerait les deux sens des boucles.
LOOPED_DIRECTIONAL_PATHS: Dict[str, Tuple[List[str], List[str]]] = {
    "M10": (
        # Direction 0 : Gare d'Austerlitz -> Boulogne - Pont de Saint-Cloud (branche nord : Église d'Auteuil -> Michel-Ange - Auteuil -> Porte d'Auteuil)
        [
            "Gare d'Austerlitz",
            "Jussieu",
            "Cardinal Lemoine",
            "Maubert - Mutualité",
            "Cluny - La Sorbonne",
            "Odéon",
            "Mabillon",
            "Sèvres - Babylone",
            "Vaneau",
            "Duroc",
            "Ségur",
            "La Motte-Picquet - Grenelle",
            "Avenue Émile Zola",
            "Charles Michels",
            "Javel - André Citroën",
            "Église d'Auteuil",
            "Michel-Ange - Auteuil",
            "Porte d'Auteuil",
            "Boulogne - Jean Jaurès",
            "Boulogne - Pont de Saint-Cloud",
        ],
        # Direction 1 : Boulogne - Pont de Saint-Cloud -> Gare d'Austerlitz (branche sud : Michel-Ange - Molitor -> Chardon-Lagache -> Mirabeau)
        [
            "Boulogne - Pont de Saint-Cloud",
            "Boulogne - Jean Jaurès",
            "Michel-Ange - Molitor",
            "Chardon-Lagache",
            "Mirabeau",
            "Javel - André Citroën",
            "Charles Michels",
            "Avenue Émile Zola",
            "La Motte-Picquet - Grenelle",
            "Ségur",
            "Duroc",
            "Vaneau",
            "Sèvres - Babylone",
            "Mabillon",
            "Odéon",
            "Cluny - La Sorbonne",
            "Maubert - Mutualité",
            "Cardinal Lemoine",
            "Jussieu",
            "Gare d'Austerlitz",
        ],
    ),
    "M7bis": (
        # Direction 0 : Louis Blanc -> Pré-Saint-Gervais (via Place des Fêtes)
        [
            "Louis Blanc",
            "Jaurès",
            "Bolivar",
            "Buttes Chaumont",
            "Botzaris",
            "Place des Fêtes",
            "Pré-Saint-Gervais",
        ],
        # Direction 1 : Pré-Saint-Gervais -> Louis Blanc (via Danube)
        [
            "Pré-Saint-Gervais",
            "Danube",
            "Botzaris",
            "Buttes Chaumont",
            "Bolivar",
            "Jaurès",
            "Louis Blanc",
        ],
    ),
}


def bootstrap_from_flow(project_root: Path) -> Tuple[
    List[CompactLine], List[CompactStop], List[CompactTransfer], List[ConnectionTuple]
]:
    data_dir = project_root / "Flow" / "Data"
    linesstops_path = data_dir / "linesstops.json"
    if not linesstops_path.is_file():
        raise FileNotFoundError(f"Fichier introuvable : {linesstops_path}")

    with open(linesstops_path, "r", encoding="utf-8") as f:
        network = json.load(f)

    resolver = FlowCoordResolver(data_dir)

    lines: List[CompactLine] = []
    line_directional_paths: List[Tuple[CompactLine, List[Tuple[List[str], List[str]]]]] = []
    unique_station_names: Dict[str, str] = {}

    for raw_line in network.get("lignes", []):
        code = raw_line["id"].strip()
        directional_override = LOOPED_DIRECTIONAL_PATHS.get(code)
        if directional_override is not None:
            directional_branches = [directional_override]
        else:
            paths = extract_paths_from_line(raw_line)
            if not paths:
                continue
            directional_branches = [(p, list(reversed(p))) for p in paths]

        ltype = (raw_line.get("type") or "metro").lower()
        if ltype == "metro":
            mode = MODE_METRO
        elif ltype == "rer":
            mode = MODE_RER
        elif ltype == "tram":
            mode = MODE_TRAM
        elif ltype in ("cable", "telepherique"):
            mode = MODE_CABLE
        else:
            mode = MODE_TRANSILIEN

        cline = CompactLine(
            id=len(lines),
            code=code,
            name=code,
            mode=mode,
            color_hex=raw_line.get("couleur") or "#0055C8",
        )
        lines.append(cline)
        line_directional_paths.append((cline, directional_branches))

        for dir0_names, dir1_names in directional_branches:
            for sname in dir0_names + dir1_names:
                norm = normalize_name(sname)
                unique_station_names.setdefault(norm, sname)

    stops: List[CompactStop] = []
    parent_id_by_norm: Dict[str, int] = {}

    for norm in sorted(unique_station_names.keys()):
        display = unique_station_names[norm]
        cands = resolver.global_candidates.get(norm) or resolver.bus_candidates.get(norm)
        lat, lon = cands[0] if cands else (48.8566, 2.3522)
        sid = len(stops)
        parent_id_by_norm[norm] = sid
        stops.append(
            CompactStop(
                id=sid,
                name=display,
                latitude=lat,
                longitude=lon,
                parent_station_id=None,
            )
        )

    platform_stop_by_station_line: Dict[Tuple[int, int], int] = {}
    platforms_by_parent: Dict[int, List[int]] = defaultdict(list)

    for cline, directional_branches in line_directional_paths:
        anchor = resolver.line_anchor(cline.code)
        # Résoudre d'abord chaque station sur la ligne, puis interpoler toute lacune éventuelle
        line_coords_by_norm: Dict[str, Tuple[float, float]] = {}
        seen_norms: Set[str] = set()
        for dir0_names, dir1_names in directional_branches:
            for seq in (dir0_names, dir1_names):
                resolved_seq: List[Optional[Tuple[float, float]]] = []
                for sname in seq:
                    norm = normalize_name(sname)
                    c = line_coords_by_norm.get(norm)
                    if c is None:
                        c = resolver.lookup(sname, cline.code, anchor)
                        if c is not None:
                            line_coords_by_norm[norm] = c
                    resolved_seq.append(c)

                # Interpolation linéaire entre voisins connus pour ne jamais utiliser un repli Paris absurde
                n_seq = len(seq)
                for idx in range(n_seq):
                    if resolved_seq[idx] is not None:
                        continue
                    prev_i = next((j for j in range(idx - 1, -1, -1) if resolved_seq[j] is not None), None)
                    next_i = next((j for j in range(idx + 1, n_seq) if resolved_seq[j] is not None), None)
                    if prev_i is not None and next_i is not None:
                        frac = (idx - prev_i) / float(next_i - prev_i)
                        c1 = resolved_seq[prev_i]
                        c2 = resolved_seq[next_i]
                        interp = (c1[0] + frac * (c2[0] - c1[0]), c1[1] + frac * (c2[1] - c1[1]))
                    elif prev_i is not None:
                        interp = resolved_seq[prev_i]
                    elif next_i is not None:
                        interp = resolved_seq[next_i]
                    else:
                        interp = anchor or (48.8566, 2.3522)
                    resolved_seq[idx] = interp
                    line_coords_by_norm[normalize_name(seq[idx])] = interp

            for sname in dir0_names + dir1_names:
                norm = normalize_name(sname)
                if norm in seen_norms:
                    continue
                seen_norms.add(norm)
                parent_id = parent_id_by_norm[norm]
                parent_stop = stops[parent_id]
                lat, lon = line_coords_by_norm[norm]
                pid = len(stops)
                platform_stop_by_station_line[(parent_id, cline.id)] = pid
                platforms_by_parent[parent_id].append(pid)
                stops.append(
                    CompactStop(
                        id=pid,
                        name=parent_stop.name,
                        latitude=lat,
                        longitude=lon,
                        parent_station_id=parent_id,
                    )
                )

    transfers: List[CompactTransfer] = []
    for _, plat_ids in sorted(platforms_by_parent.items()):
        if len(plat_ids) < 2:
            continue
        for a in plat_ids:
            sa = stops[a]
            for b in plat_ids:
                if a != b:
                    sb = stops[b]
                    # Ne relier deux quais homonymes que s'ils sont au même endroit (< 1000 m, exclut ex. Saint-Fargeau M3bis vs RER D)
                    if haversine_meters(sa.latitude, sa.longitude, sb.latitude, sb.longitude) <= 1000.0:
                        transfers.append(CompactTransfer(from_stop=a, to_stop=b, duration_seconds=180))

    fast_metro_codes = {"M1", "M4", "M14", "M15", "M16", "M17", "M18"}
    tram_train_codes = {"T4", "T11", "T12", "T13", "T14"}

    def segment_travel_seconds(s1: CompactStop, s2: CompactStop, mode: int, line_code: str) -> int:
        dist = haversine_meters(s1.latitude, s1.longitude, s2.latitude, s2.longitude)
        if dist < 50:
            defaults = {
                MODE_METRO: 85,
                MODE_TRAM: 95,
                MODE_RER: 150,
                MODE_TRANSILIEN: 180,
                MODE_CABLE: 150,
            }
            return defaults.get(mode, 100)

        code_upper = line_code.upper()
        if mode == MODE_METRO:
            if code_upper in fast_metro_codes:
                v = 17.5 if dist > 2000 else (15.0 if dist > 1500 else 13.0)
            else:
                v = 12.5 if dist > 1500 else 10.5
            d = 20
        elif mode == MODE_TRAM:
            v = 12.0 if code_upper in tram_train_codes else 7.2
            d = 20
        elif mode == MODE_RER:
            v = 22.0 if dist >= 4000 else 16.5
            d = 30
        elif mode == MODE_TRANSILIEN:
            v = 25.0 if dist >= 5000 else 18.5
            d = 35
        elif mode == MODE_CABLE:
            v = 6.0
            d = 20
        else:
            v = 10.0
            d = 20

        return max(60, int(round(dist / v)) + d)

    def trunk_headway_seconds(t_sec: int, mode: int, n_comp: int, line_code: str) -> int:
        is_peak = (7 * 3600 <= t_sec <= 9 * 3600 + 1800) or (16 * 3600 + 1800 <= t_sec <= 19 * 3600 + 1800)
        is_night = t_sec < 6 * 3600 + 1800 or t_sec > 22 * 3600 + 1800
        code_upper = line_code.upper()
        if mode == MODE_METRO:
            if code_upper in {"M1", "M4", "M14"}:
                base = (150, 240, 390)
            elif code_upper in {"M15", "M16", "M17", "M18"}:
                base = (180, 300, 480)
            else:
                base = (150, 240, 420)
        elif mode == MODE_RER:
            base = (240, 360, 600)
        elif mode == MODE_TRAM:
            base = (600, 900, 1200) if code_upper in tram_train_codes else (300, 420, 660)
        elif mode == MODE_TRANSILIEN:
            if code_upper == "R":
                base = (900, 1200, 1800)
            elif code_upper == "P":
                base = (600, 900, 1500)
            elif n_comp >= 3:
                base = (420, 600, 960)
            elif n_comp == 2:
                base = (480, 720, 1200)
            else:
                base = (720, 1080, 1620)
        elif mode == MODE_CABLE:
            base = (240, 300, 420)
        else:
            base = (300, 480, 720)
        return base[0] if is_peak else (base[2] if is_night else base[1])

    connections: List[ConnectionTuple] = []
    next_trip_id = 0
    service_start = 5 * 3600 + 1800   # 05:30
    service_end = 25 * 3600 + 900     # 01:15 (lendemain)

    for cline, directional_branches in line_directional_paths:
        # Grouper les parcours en composantes partageant des arrêts communs (ex. H tronc Gare du Nord vs navette Pontoise-Creil)
        dir0_sets = [set(normalize_name(n) for n in d0) for d0, _ in directional_branches]
        n_paths = len(directional_branches)
        visited = [False] * n_paths
        components: List[List[int]] = []
        for idx in range(n_paths):
            if visited[idx]:
                continue
            comp = []
            stack = [idx]
            visited[idx] = True
            while stack:
                cur = stack.pop()
                comp.append(cur)
                for nxt in range(n_paths):
                    if not visited[nxt] and len(dir0_sets[cur] & dir0_sets[nxt]) >= 2:
                        visited[nxt] = True
                        stack.append(nxt)
            comp.sort()
            components.append(comp)

        for comp in components:
            n_comp = len(comp)
            for direction_idx in (0, 1):
                seq_list: List[List[int]] = []
                dur_list: List[List[int]] = []
                for p_idx in comp:
                    names = directional_branches[p_idx][direction_idx]
                    seq_stops = [
                        platform_stop_by_station_line[(parent_id_by_norm[normalize_name(n)], cline.id)]
                        for n in names
                    ]
                    seg_durs = [
                        segment_travel_seconds(stops[seq_stops[i]], stops[seq_stops[i + 1]], cline.mode, cline.code)
                        for i in range(len(seq_stops) - 1)
                    ]
                    seq_list.append(seq_stops)
                    dur_list.append(seg_durs)

                # Trouver la station de convergence/tronc partagée pour cadencer sans convois ni collisions
                stop_counts: Dict[int, int] = defaultdict(int)
                for seq in seq_list:
                    for sid in set(seq):
                        stop_counts[sid] += 1
                max_shared = max(stop_counts.values()) if stop_counts else 1
                shared_stops = {sid for sid, cnt in stop_counts.items() if cnt == max_shared}

                pre_anchor_sec: List[int] = []
                for seq, durs in zip(seq_list, dur_list):
                    acc = 0
                    found_acc = 0
                    for i, sid in enumerate(seq):
                        if sid in shared_stops:
                            found_acc = acc
                            break
                        if i < len(durs):
                            acc += durs[i]
                    pre_anchor_sec.append(found_acc)

                # Horloge maîtresse unique au tronc : zéro dérive lors des transitions pointe / creux
                first_hw = trunk_headway_seconds(service_start, cline.mode, n_comp, cline.code)
                phase = (first_hw // 2) if direction_idx == 1 else 0
                t_cursor = service_start + phase
                slot_idx = 0
                while t_cursor <= service_end:
                    local_i = slot_idx % n_comp
                    dep_t = t_cursor - pre_anchor_sec[local_i]
                    if 4 * 3600 <= dep_t <= service_end + 3600:
                        trip_id = next_trip_id
                        next_trip_id += 1
                        seq_stops = seq_list[local_i]
                        seg_durs = dur_list[local_i]
                        cur_t = dep_t
                        for i, dur in enumerate(seg_durs):
                            arr_t = cur_t + dur
                            connections.append(
                                (seq_stops[i], seq_stops[i + 1], cur_t, arr_t, trip_id, cline.id)
                            )
                            cur_t = arr_t
                    t_cursor += trunk_headway_seconds(t_cursor, cline.mode, n_comp, cline.code)
                    slot_idx += 1

    connections.sort(key=lambda c: (c[2], c[3], c[4]))
    return lines, stops, transfers, connections


# ---------------------------------------------------------------------------
# Sérialisation binaire plate (`FCSA` v1) & JSON compact
# ---------------------------------------------------------------------------


def write_binary_schedule(
    output_path: Path,
    lines: List[CompactLine],
    stops: List[CompactStop],
    transfers: List[CompactTransfer],
    connections: List[ConnectionTuple],
) -> None:
    output_path.parent.mkdir(parents=True, exist_ok=True)
    buf = bytearray()

    buf.extend(
        struct.pack(
            "<4sIIIII",
            MAGIC,
            FORMAT_VERSION,
            len(stops),
            len(lines),
            len(transfers),
            len(connections),
        )
    )

    for line in lines:
        code_b = line.code.encode("utf-8")
        name_b = line.name.encode("utf-8")
        color_b = line.color_hex.encode("utf-8")
        buf.extend(struct.pack("<iBH", line.id, line.mode, len(code_b)))
        buf.extend(code_b)
        buf.extend(struct.pack("<H", len(name_b)))
        buf.extend(name_b)
        buf.extend(struct.pack("<B", len(color_b)))
        buf.extend(color_b)

    for stop in stops:
        name_b = stop.name.encode("utf-8")
        parent_val = -1 if stop.parent_station_id is None else stop.parent_station_id
        buf.extend(
            struct.pack(
                "<iiddH",
                stop.id,
                parent_val,
                stop.latitude,
                stop.longitude,
                len(name_b),
            )
        )
        buf.extend(name_b)

    remainder = len(buf) % 4
    if remainder != 0:
        buf.extend(b"\x00" * (4 - remainder))

    for tr in transfers:
        buf.extend(struct.pack("<iii", tr.from_stop, tr.to_stop, tr.duration_seconds))

    conn_packer = struct.Struct("<iiiiii").pack
    for conn in connections:
        buf.extend(conn_packer(*conn))

    with open(output_path, "wb") as f:
        f.write(buf)


def write_compact_json(
    json_path: Path,
    lines: List[CompactLine],
    stops: List[CompactStop],
    transfers: List[CompactTransfer],
    connections: List[ConnectionTuple],
) -> None:
    json_path.parent.mkdir(parents=True, exist_ok=True)
    payload = {
        "version": FORMAT_VERSION,
        "lines": [
            {
                "id": l.id,
                "code": l.code,
                "name": l.name,
                "mode": l.mode,
                "colorHex": l.color_hex,
            }
            for l in lines
        ],
        "stops": [
            {
                "id": s.id,
                "name": s.name,
                "latitude": round(s.latitude, 6),
                "longitude": round(s.longitude, 6),
                "parentStationId": s.parent_station_id,
            }
            for s in stops
        ],
        "transfers": [[t.from_stop, t.to_stop, t.duration_seconds] for t in transfers],
        "connections": connections,
    }
    with open(json_path, "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False, separators=(",", ":"))


def main() -> int:
    parser = argparse.ArgumentParser(description="Compacteur GTFS -> binaire CSA pour Flow")
    src_group = parser.add_mutually_exclusive_group(required=True)
    src_group.add_argument("--gtfs", type=Path, help="Chemin vers un dossier ou .zip GTFS")
    src_group.add_argument(
        "--bootstrap-from-flow",
        action="store_true",
        help="Générer le dataset initial depuis les référentiels ferrés locaux de Flow",
    )
    parser.add_argument(
        "--project-root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Racine du projet Flow",
    )
    parser.add_argument(
        "--output",
        type=Path,
        required=True,
        help="Chemin du fichier binaire de sortie (ex: Flow/Data/transit_schedule.bin)",
    )
    parser.add_argument(
        "--json",
        type=Path,
        default=None,
        help="Chemin optionnel d'export JSON compact indexé par Int32",
    )
    parser.add_argument(
        "--route-types",
        type=str,
        default="0,1,2,6,7",
        help="Types GTFS à inclure séparés par virgules (défaut: 0,1,2,6,7 = Tram/Métro/RER/Train/Câble)",
    )

    args = parser.parse_args()

    if args.gtfs:
        allowed_types = {t.strip() for t in args.route_types.split(",") if t.strip()}
        lines, stops, transfers, connections = extract_from_gtfs(args.gtfs, allowed_types)
    else:
        lines, stops, transfers, connections = bootstrap_from_flow(args.project_root)

    for i in range(len(connections) - 1):
        if connections[i][2] > connections[i + 1][2]:
            raise RuntimeError(
                f"Invariant CSA violé à l'index {i}: {connections[i][2]} > {connections[i + 1][2]}"
            )

    write_binary_schedule(args.output, lines, stops, transfers, connections)
    size_mb = args.output.stat().st_size / (1024 * 1024)
    parent_count = sum(1 for s in stops if s.parent_station_id is None)
    print(
        f"[OK] {args.output} généré ({size_mb:.2f} Mo) : "
        f"{len(lines)} lignes, {len(stops)} arrêts ({parent_count} stations parentes), "
        f"{len(transfers)} transferts, {len(connections)} connexions triées."
    )

    if args.json:
        write_compact_json(args.json, lines, stops, transfers, connections)
        json_mb = args.json.stat().st_size / (1024 * 1024)
        print(f"[OK] Export JSON compact écrit : {args.json} ({json_mb:.2f} Mo)")

    return 0


if __name__ == "__main__":
    sys.exit(main())
