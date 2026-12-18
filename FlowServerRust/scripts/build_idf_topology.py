#!/usr/bin/env python3
"""
Génère FlowServerRust/data/idf_topology.json à partir des données officielles IDFM :
- Flow/Data/arrets-lignes.csv
- Flow/Data/referentiel-des-lignes.geojson
"""

import csv
import json
import os
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ARRETS_CSV = ROOT / "Flow" / "Data" / "arrets-lignes.csv"
LINES_GEOJSON = ROOT / "Flow" / "Data" / "referentiel-des-lignes.geojson"
OUT_JSON = ROOT / "FlowServerRust" / "data" / "idf_topology.json"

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
    return m


def extract_num_id(raw_id: str) -> str:
    matches = NUMERIC_ID_RE.findall(raw_id or "")
    return matches[-1] if matches else ""


def main() -> None:
    with open(LINES_GEOJSON, "r", encoding="utf-8") as f:
        geojson = json.load(f)

    # Index couleurs et modes depuis referentiel-des-lignes.geojson
    color_by_line_id: dict[str, str] = {}
    geo_mode_by_line_id: dict[str, str] = {}
    color_by_key: dict[tuple[str, str], str] = {}

    for feat in geojson.get("features", []):
        props = feat.get("properties") or {}
        tmode = map_geo_mode(props.get("transportmode") or "")
        if tmode not in ("metro", "tram", "transilien", "rer"):
            continue
        id_line = (props.get("id_line") or "").strip()
        short = (props.get("shortname_line") or "").strip().upper()
        color = (props.get("colourweb_hexa") or "").strip().lstrip("#").upper()
        if not color or len(color) != 6:
            continue
        if id_line:
            raw_id = id_line if id_line.startswith("IDFM:") else f"IDFM:{id_line}"
            color_by_line_id[raw_id] = color
            geo_mode_by_line_id[raw_id] = tmode
        if short:
            # Dans referentiel-des-lignes, les RER A-E ont transportmode == "rail"
            if tmode == "transilien" and short in ("A", "B", "C", "D", "E"):
                color_by_key[("rer", short)] = color
            else:
                color_by_key[(tmode, short)] = color

    lines_map: dict[tuple[str, str], str] = {}
    stops_seen: set[tuple[str, str, str]] = set()
    stops_list: list[dict] = []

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

    lines_list = [
        {"code": code, "mode": mode, "color_hex": color}
        for (mode, code), color in sorted(lines_map.items())
    ]

    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    payload = {"lines": lines_list, "stops": stops_list}
    with open(OUT_JSON, "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False, separators=(",", ":"))

    size_kb = OUT_JSON.stat().st_size / 1024.0
    print(f"Generated {OUT_JSON}: {len(lines_list)} lines, {len(stops_list)} stops ({size_kb:.1f} KB)")


if __name__ == "__main__":
    main()
