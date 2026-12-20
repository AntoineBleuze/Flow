#!/usr/bin/env python3
"""
Génère FlowServerRust/data/idf_topology.json à partir des données officielles IDFM :
- Flow/Data/arrets-lignes.csv
- Flow/Data/referentiel-des-lignes.geojson
- Flow/Data/linesstops.json (parcours directionnels réels par branche et boucle)
"""

import csv
import json
import re
import sys
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ARRETS_CSV = ROOT / "Flow" / "Data" / "arrets-lignes.csv"
LINES_GEOJSON = ROOT / "Flow" / "Data" / "referentiel-des-lignes.geojson"
LINESSTOPS_JSON = ROOT / "Flow" / "Data" / "linesstops.json"
OUT_JSON = ROOT / "FlowServerRust" / "data" / "idf_topology.json"

sys.path.insert(0, str(ROOT / "Scripts"))
from compact_gtfs import LOOPED_DIRECTIONAL_PATHS, extract_paths_from_line  # noqa: E402

ALLOWED_MODES = {
    "Metro",
    "RapidTransit",
    "LocalTrain",
    "Tramway",
    "RailShuttle",
    "Funicular",
}

NUMERIC_ID_RE = re.compile(r"(\d{4,})")


def map_csv_mode(raw_mode: str, geo_mode: str = "") -> str:
    if raw_mode == "Metro":
        return "metro"
    if raw_mode == "RapidTransit":
        return "rer"
    if raw_mode == "LocalTrain":
        return "transilien"
    if raw_mode == "Tramway":
        return "tram"
    if raw_mode in ("RailShuttle", "Funicular"):
        if geo_mode == "tram":
            return "tram"
        return "metro"
    return "metro"


def map_geo_mode(raw_mode: str) -> str:
    m = (raw_mode or "").strip().lower()
    if m == "metro":
        return "metro"
    if m == "tram":
        return "tram"
    if m == "rail":
        return "transilien"
    if m in ("cableway", "funicular"):
        return "cable"
    return m


def normalize_linesstops_code(raw_code: str, raw_type: str) -> str:
    c = raw_code.strip().upper()
    t = raw_type.strip().lower()
    if t == "metro":
        if c == "M3BIS":
            return "3B"
        if c == "M7BIS":
            return "7B"
        if c.startswith("M") and c[1:].isdigit():
            return c[1:]
    if t == "rer" and c.startswith("RER "):
        return c[4:].strip()
    return c


def extract_num_id(raw_id: str) -> str:
    matches = NUMERIC_ID_RE.findall(raw_id or "")
    return matches[-1] if matches else ""


def main() -> None:
    with open(LINES_GEOJSON, "r", encoding="utf-8") as f:
        geojson = json.load(f)

    # Index couleurs, modes et codes C0xxxx depuis referentiel-des-lignes.geojson
    color_by_line_id: dict[str, str] = {}
    geo_mode_by_line_id: dict[str, str] = {}
    color_by_key: dict[tuple[str, str], str] = {}
    c_codes_by_key: dict[tuple[str, str], set[str]] = defaultdict(set)

    lines_map: dict[tuple[str, str], str] = {}
    stops_seen: set[tuple[str, str, str]] = set()
    stops_list: list[dict] = []

    for feat in geojson.get("features", []):
        props = feat.get("properties") or {}
        tmode = map_geo_mode(props.get("transportmode") or "")
        if tmode not in ("metro", "tram", "transilien", "rer", "cable", "bus"):
            continue
        id_line = (props.get("id_line") or "").strip()
        short = (props.get("shortname_line") or "").strip().upper()
        color = (props.get("colourweb_hexa") or "").strip().lstrip("#").upper()
        if not color or len(color) != 6:
            color = "0055C8"
        if id_line:
            raw_id = id_line if id_line.startswith("IDFM:") else f"IDFM:{id_line}"
            c_code = id_line.split(":")[-1].strip().upper()
            color_by_line_id[raw_id] = color
            geo_mode_by_line_id[raw_id] = tmode
            if short:
                eff_mode = "rer" if (tmode == "transilien" and short in ("A", "B", "C", "D", "E")) else tmode
                c_codes_by_key[(eff_mode, short)].add(c_code)
                if tmode == "bus":
                    lines_map.setdefault(("bus", short), color)
        if short:
            if tmode == "transilien" and short in ("A", "B", "C", "D", "E"):
                color_by_key[("rer", short)] = color
            else:
                color_by_key[(tmode, short)] = color

    with open(ARRETS_CSV, "r", encoding="utf-8-sig") as f:
        reader = csv.DictReader(f, delimiter=";")
        for row in reader:
            raw_mode = (row.get("mode") or "").strip()
            if raw_mode not in ALLOWED_MODES:
                continue

            line_id = (row.get("id") or "").strip()
            short = (row.get("shortname") or "").strip()
            if not short:
                continue

            geo_mode = geo_mode_by_line_id.get(line_id, "")
            mode = map_csv_mode(raw_mode, geo_mode)
            if mode == "transilien" and short.upper() in ("A", "B", "C", "D", "E"):
                mode = "rer"

            c_code = line_id.split(":")[-1].strip().upper()
            if c_code:
                c_codes_by_key[(mode, short.upper())].add(c_code)

            color = (
                color_by_line_id.get(line_id)
                or color_by_key.get((mode, short.upper()))
                or "0055C8"
            )
            lines_map[(mode, short.upper())] = color

            stop_id = (row.get("stop_id") or "").strip()
            stop_name = (row.get("stop_name") or "").strip()
            try:
                lat = round(float(row.get("stop_lat") or ""), 6)
                lon = round(float(row.get("stop_lon") or ""), 6)
            except ValueError:
                continue

            if not stop_id or not stop_name:
                continue

            dedup_key = (short.upper(), mode, stop_id)
            if dedup_key in stops_seen:
                continue
            stops_seen.add(dedup_key)

            stops_list.append(
                {
                    "id": stop_id,
                    "num_id": extract_num_id(stop_id),
                    "line": short,
                    "mode": mode,
                    "name": stop_name,
                    "lat": lat,
                    "lon": lon,
                }
            )

    # Extraire les parcours directionnels réels depuis linesstops.json
    routes_list: list[dict] = []
    if LINESSTOPS_JSON.is_file():
        with open(LINESSTOPS_JSON, "r", encoding="utf-8") as f:
            ls_data = json.load(f)
        for raw_line in ls_data.get("lignes", []):
            raw_id = raw_line.get("id", "").strip()
            raw_type = (raw_line.get("type") or "metro").strip().lower()
            code = normalize_linesstops_code(raw_id, raw_type)
            mode = "cable" if raw_type in ("cable", "telepherique") else raw_type
            if mode == "cable" and (mode, code) not in lines_map:
                lines_map[(mode, code)] = (raw_line.get("couleur") or "3C91DC").lstrip("#").upper()

            if raw_id in LOOPED_DIRECTIONAL_PATHS:
                d0, d1 = LOOPED_DIRECTIONAL_PATHS[raw_id]
                branches = [d0, d1]
            else:
                paths = extract_paths_from_line(raw_line)
                branches = []
                for p in paths:
                    if len(p) >= 2:
                        branches.append(p)
                        branches.append(list(reversed(p)))
            if branches:
                routes_list.append(
                    {
                        "code": code,
                        "mode": mode,
                        "branches": branches,
                    }
                )

    lines_list = [
        {
            "code": code,
            "mode": mode,
            "color_hex": color,
            "c_codes": sorted(c_codes_by_key.get((mode, code), set())),
        }
        for (mode, code), color in sorted(lines_map.items())
    ]

    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    payload = {"lines": lines_list, "stops": stops_list, "routes": routes_list}
    with open(OUT_JSON, "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False, separators=(",", ":"))

    size_kb = OUT_JSON.stat().st_size / 1024.0
    print(
        f"Generated {OUT_JSON}: {len(lines_list)} lines, {len(stops_list)} stops, {len(routes_list)} directional route specs ({size_kb:.1f} KB)"
    )


if __name__ == "__main__":
    main()
