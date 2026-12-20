#!/usr/bin/env python3
"""
Génère `FlowServerRust/data/toulon_schedule.json` depuis le GTFS officiel Réseau Mistral
pour servir d'horaires théoriques de secours lorsque le flux GTFS-RT RD TPM n'émet aucun
`TripUpdate` pour une ligne (ex. téléphérique T, lignes périphériques ou service réduit).
"""

import csv
import io
import json
import os
import zipfile
from collections import defaultdict

GTFS_ZIP = "/Users/antoine/.gemini/antigravity/brain/f0ab1372-645a-49c1-9cd1-9228cf571ae5/scratch/gtfs_cache/toulon.zip"
OUT_PATH = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "data", "toulon_schedule.json")


def parse_hhmmss_to_min(s):
    parts = s.strip().split(":")
    if len(parts) < 2:
        return None
    try:
        h = int(parts[0])
        m = int(parts[1])
        return h * 60 + m
    except ValueError:
        return None


def main():
    with zipfile.ZipFile(GTFS_ZIP, "r") as zf:
        # 1. routes.txt
        routes = {}
        with zf.open("routes.txt") as raw:
            for row in csv.DictReader(io.TextIOWrapper(raw, encoding="utf-8-sig")):
                rid = (row.get("route_id") or "").strip()
                short = (row.get("route_short_name") or rid).strip()
                rtype = (row.get("route_type") or "3").strip()
                mode = "cable" if rtype in ("6", "7") else "bus"
                routes[rid] = (short, mode)

        # 2. calendar.txt -> weekday bitmask (bit 0 = Mon ... bit 6 = Sun)
        services = {}
        names = set(zf.namelist())
        if "calendar.txt" in names:
            with zf.open("calendar.txt") as raw:
                for row in csv.DictReader(io.TextIOWrapper(raw, encoding="utf-8-sig")):
                    sid = (row.get("service_id") or "").strip()
                    days = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
                    mask = 0
                    for bit, col in enumerate(days):
                        if row.get(col, "0").strip() == "1":
                            mask |= (1 << bit)
                    start = (row.get("start_date") or "").strip()
                    end = (row.get("end_date") or "").strip()
                    if sid and mask:
                        services[sid] = [mask, start, end]

        # 3. calendar_dates.txt -> exceptions (1=added, 2=removed)
        added_dates = defaultdict(list)
        removed_dates = defaultdict(list)
        if "calendar_dates.txt" in names:
            with zf.open("calendar_dates.txt") as raw:
                for row in csv.DictReader(io.TextIOWrapper(raw, encoding="utf-8-sig")):
                    sid = (row.get("service_id") or "").strip()
                    dt = (row.get("date") or "").strip()
                    ex = (row.get("exception_type") or "").strip()
                    if not sid or not dt:
                        continue
                    if ex == "1":
                        added_dates[sid].append(dt)
                    elif ex == "2":
                        removed_dates[sid].append(dt)

        # 4. trips.txt
        trips = {}
        with zf.open("trips.txt") as raw:
            for row in csv.DictReader(io.TextIOWrapper(raw, encoding="utf-8-sig")):
                tid = (row.get("trip_id") or "").strip()
                rid = (row.get("route_id") or "").strip()
                sid = (row.get("service_id") or "").strip()
                head = (row.get("trip_headsign") or "").strip()
                if tid and rid in routes:
                    trips[tid] = (rid, sid, head)

        # 5. Build compact palette for (route_id, code, mode, headsign, service_id)
        pattern_idx = {}
        patterns = []

        def get_pat_id(rid, sid, head):
            code, mode = routes[rid]
            key = (rid, code, mode, head, sid)
            pid = pattern_idx.get(key)
            if pid is None:
                pid = len(patterns)
                pattern_idx[key] = pid
                patterns.append([rid, code, mode, head, sid])
            return pid

        # 6. stop_times.txt -> stop_id -> {pat_id: sorted unique minutes}
        stops_map = defaultdict(lambda: defaultdict(set))
        with zf.open("stop_times.txt") as raw:
            for row in csv.DictReader(io.TextIOWrapper(raw, encoding="utf-8-sig")):
                tid = (row.get("trip_id") or "").strip()
                tinfo = trips.get(tid)
                if not tinfo:
                    continue
                stop_id = (row.get("stop_id") or "").strip()
                dep_raw = (row.get("departure_time") or row.get("arrival_time") or "").strip()
                mins = parse_hhmmss_to_min(dep_raw)
                if not stop_id or mins is None:
                    continue
                rid, sid, head = tinfo
                pid = get_pat_id(rid, sid, head)
                stops_map[stop_id][pid].add(mins)

    # Compact format: stops[stop_id] = [[pid, [m1, m2, ...]], ...]
    stops_compact = {}
    for stop_id, pmap in stops_map.items():
        entries = []
        for pid, mset in pmap.items():
            entries.append([pid, sorted(mset)])
        stops_compact[stop_id] = entries

    payload = {
        "services": services,
        "added": dict(added_dates),
        "removed": dict(removed_dates),
        "patterns": patterns,
        "stops": stops_compact,
    }
    os.makedirs(os.path.dirname(OUT_PATH), exist_ok=True)
    with open(OUT_PATH, "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False, separators=(",", ":"))

    kb = os.path.getsize(OUT_PATH) / 1024
    print(f"Wrote {OUT_PATH}: {kb:.0f} KB | {len(patterns)} patterns | {len(stops_compact)} stops | {len(services)} services")


if __name__ == "__main__":
    main()
