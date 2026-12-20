#!/usr/bin/env python3
"""
Pipeline offline Flow :
1. Récupère les `shapes.txt` GTFS officiels (transport.data.gouv.fr / AOM) pour
   remplacer les tracés « carrés » / grossiers des villes régionales.
2. Simplifie légèrement par Douglas-Peucker (~3.5 m) pour garder des courbes fluides
   tout en limitant la taille du bundle iOS.
3. Déduplique les polylines superposées (aller/retour, variantes) en conservant
   uniquement les branches réellement divergentes et en snappant les jonctions.

Usage :
    python3 Scripts/update_city_polylines.py --step smooth
    python3 Scripts/update_city_polylines.py --step dedup
    python3 Scripts/update_city_polylines.py --step all
"""

import argparse
import csv
import io
import json
import math
import os
import sys
import urllib.request
import zipfile
from collections import Counter, defaultdict

CITIES_DIR = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "Flow", "Data", "Cities")
DEFAULT_CACHE_DIR = os.path.join(
    "/Users/antoine/.gemini/antigravity/brain/f0ab1372-645a-49c1-9cd1-9228cf571ae5/scratch/gtfs_cache"
)

GTFS_FEEDS = {
    "nantes": "https://data.nantesmetropole.fr/explore/dataset/244400404_transports_commun_naolib_nantes_metropole_gtfs/files/0cc0469a72de54ee045cb66d1a21de9e/download/",
    "toulouse": "https://data.toulouse-metropole.fr/explore/dataset/tisseo-gtfs/files/fc1dda89077cf37e4f7521760e0ef4e9/download/",
    "bordeaux": "https://bdx.mecatran.com/utw/ws/gtfsfeed/static/bordeaux?apiKey=opendata-bordeaux-metropole-flux-gtfs-rt",
    "nice": "https://chouette.enroute.mobi/api/v1/datas/OpendataRLA/gtfs.zip",
    "marseille": "https://app.mecatran.com/utw/ws/gtfsfeed/static/mamp-rtm?apiKey=16421b08630a7d065c6d250051780f484b673659",
    "lyon": "https://gtech-transit-prod.apigee.net/v1/google/gtfs/odbl/lyon_tcl.zip?apikey=BasyG6OFZXgXnzWdQLTwJFGcGmeOs204&secret=gNo6F5PhQpsGRBCK",
    "lille": "https://media.ilevia.fr/opendata/gtfs.zip",
    "strasbourg": "https://opendata.cts-strasbourg.eu/google_transit.zip",
    "toulon": "https://static.data.gouv.fr/resources/reseau-de-transport-urbain-de-la-metropole-toulon-provence-mediterranee/b0789d9e-5077-4124-b6b2-773353ada8cf/20261203-154330/gtfs-farev2-03122026.zip",
}

SKIP_SMOOTH_CODES = {
    ("toulon", "8M"),
    ("toulon", "18M"),
    ("toulon", "28M"),
}


# ---------------------------------------------------------------------------
# Géométrie métrique locale (projection équirectangulaire centrée sur la ville)
# ---------------------------------------------------------------------------

def to_m(lon, lat, cos0):
    return (lon * 111319.5 * cos0, lat * 111319.5)


def from_m(x, y, cos0):
    return [round(x / (111319.5 * cos0), 5), round(y / 111319.5, 5)]


def dist_ll_m(p1, p2):
    lat_mid = (p1[1] + p2[1]) * 0.5 * math.pi / 180.0
    dx = (p2[0] - p1[0]) * 111319.5 * math.cos(lat_mid)
    dy = (p2[1] - p1[1]) * 111319.5
    return math.hypot(dx, dy)


def polyline_length_ll(poly):
    return sum(dist_ll_m(poly[i], poly[i + 1]) for i in range(len(poly) - 1))


def median_segment_m(polys):
    dists = []
    for p in polys:
        for i in range(len(p) - 1):
            d = dist_ll_m(p[i], p[i + 1])
            if d > 0.1:
                dists.append(d)
    if not dists:
        return 9999.0
    dists.sort()
    return dists[len(dists) // 2]


def pt_to_seg_proj(px, py, ax, ay, bx, by):
    vx, vy = bx - ax, by - ay
    l2 = vx * vx + vy * vy
    if l2 < 1e-8:
        return math.hypot(px - ax, py - ay), ax, ay
    t = max(0.0, min(1.0, ((px - ax) * vx + (py - ay) * vy) / l2))
    qx, qy = ax + t * vx, ay + t * vy
    return math.hypot(px - qx, py - qy), qx, qy


def nearest_point_on_polys_m(px, py, polys_m):
    best_d = 1e18
    best_q = (px, py)
    for poly in polys_m:
        for i in range(len(poly) - 1):
            d, qx, qy = pt_to_seg_proj(px, py, poly[i][0], poly[i][1], poly[i + 1][0], poly[i + 1][1])
            if d < best_d:
                best_d = d
                best_q = (qx, qy)
    return best_d, best_q


# ---------------------------------------------------------------------------
# Simplification Douglas-Peucker (tolérance en mètres)
# ---------------------------------------------------------------------------

def rdp_m(points_m, tol):
    if len(points_m) <= 2:
        return points_m
    stack = [(0, len(points_m) - 1)]
    keep = [False] * len(points_m)
    keep[0] = True
    keep[-1] = True
    while stack:
        start, end = stack.pop()
        if end <= start + 1:
            continue
        ax, ay = points_m[start]
        bx, by = points_m[end]
        max_d = -1.0
        max_idx = -1
        for i in range(start + 1, end):
            d, _, _ = pt_to_seg_proj(points_m[i][0], points_m[i][1], ax, ay, bx, by)
            if d > max_d:
                max_d = d
                max_idx = i
        if max_d > tol and max_idx != -1:
            keep[max_idx] = True
            stack.append((start, max_idx))
            stack.append((max_idx, end))
    return [points_m[i] for i in range(len(points_m)) if keep[i]]


def simplify_poly_ll(poly, tol_m=1.0, cos0=0.7):
    if len(poly) <= 2:
        return [[round(p[0], 5), round(p[1], 5)] for p in poly]
    # Supprimer les doublons consécutifs issus des jonctions GTFS
    deduped = [poly[0]]
    for p in poly[1:]:
        if abs(p[0] - deduped[-1][0]) > 1e-6 or abs(p[1] - deduped[-1][1]) > 1e-6:
            deduped.append(p)
    if len(deduped) <= 2:
        return [[round(p[0], 5), round(p[1], 5)] for p in deduped]
    pts_m = [to_m(p[0], p[1], cos0) for p in deduped]
    simp_m = rdp_m(pts_m, tol_m)
    return [from_m(x, y, cos0) for (x, y) in simp_m]


# ---------------------------------------------------------------------------
# Chargement GTFS shapes.txt
# ---------------------------------------------------------------------------

def gtfs_route_type_to_mode(rt_str):
    try:
        rt = int(str(rt_str).strip())
    except ValueError:
        return "bus"
    if rt in (0, 900, 901, 902, 903, 904, 905, 906):
        return "tram"
    if rt in (1, 400, 401, 402, 403, 404, 405):
        return "metro"
    if rt in (2, 100, 101, 102, 103, 106, 109):
        return "train"
    if rt in (6, 7):
        return "cable"
    return "bus"


def download_gtfs(city, url, cache_dir):
    os.makedirs(cache_dir, exist_ok=True)
    zip_path = os.path.join(cache_dir, f"{city}.zip")
    if os.path.exists(zip_path) and os.path.getsize(zip_path) > 10_000:
        return zip_path
    print(f"  [download] {city} -> {url}")
    req = urllib.request.Request(url, headers={"User-Agent": "FlowApp/1.0 (iOS transit)"})
    with urllib.request.urlopen(req, timeout=90) as resp:
        data = resp.read()
    with open(zip_path, "wb") as f:
        f.write(data)
    print(f"  [download] {city}: {len(data) / (1024*1024):.1f} MB")
    return zip_path


def extract_gtfs_shapes_by_line(zip_path):
    """
    Retourne dict:
      by_route_id[route_id] = [poly, ...]
      by_code_mode[(CODE_UPPER, mode)] = [poly, ...]
      has_shapes: bool
    """
    with zipfile.ZipFile(zip_path, "r") as zf:
        names = {os.path.basename(n): n for n in zf.namelist()}
        if "shapes.txt" not in names or "trips.txt" not in names or "routes.txt" not in names:
            return {}, {}, False

        # 1. routes.txt
        route_info = {}
        with zf.open(names["routes.txt"]) as raw:
            reader = csv.DictReader(io.TextIOWrapper(raw, encoding="utf-8-sig"))
            for row in reader:
                rid = (row.get("route_id") or "").strip()
                short = (row.get("route_short_name") or "").strip().upper()
                mode = gtfs_route_type_to_mode(row.get("route_type") or "3")
                if rid:
                    route_info[rid] = (short, mode)

        # 2. trips.txt -> count shape_id per route_id
        route_shape_counts = defaultdict(Counter)
        needed_shapes = set()
        with zf.open(names["trips.txt"]) as raw:
            reader = csv.DictReader(io.TextIOWrapper(raw, encoding="utf-8-sig"))
            for row in reader:
                rid = (row.get("route_id") or "").strip()
                sid = (row.get("shape_id") or "").strip()
                if rid and sid:
                    route_shape_counts[rid][sid] += 1

        # Garder les 6 shapes les plus fréquentes par ligne (suffisant pour couvrir aller/retour + branches)
        route_top_shapes = {}
        for rid, counter in route_shape_counts.items():
            top = [sid for sid, _ in counter.most_common(6)]
            route_top_shapes[rid] = top
            needed_shapes.update(top)

        if not needed_shapes:
            return {}, {}, False

        # 3. shapes.txt (uniquement les shape_id retenus)
        shapes_raw = defaultdict(list)
        with zf.open(names["shapes.txt"]) as raw:
            reader = csv.DictReader(io.TextIOWrapper(raw, encoding="utf-8-sig"))
            for row in reader:
                sid = (row.get("shape_id") or "").strip()
                if sid not in needed_shapes:
                    continue
                try:
                    lat = float(row["shape_pt_lat"])
                    lon = float(row["shape_pt_lon"])
                    seq = int(row["shape_pt_sequence"])
                except (KeyError, ValueError):
                    continue
                shapes_raw[sid].append((seq, [lon, lat]))

        shapes_ll = {}
        for sid, pts in shapes_raw.items():
            if len(pts) < 2:
                continue
            pts.sort(key=lambda x: x[0])
            shapes_ll[sid] = [p for _, p in pts]

        by_route_id = {}
        by_code_mode = defaultdict(list)
        for rid, sids in route_top_shapes.items():
            polys = [shapes_ll[sid] for sid in sids if sid in shapes_ll]
            if not polys:
                continue
            by_route_id[rid] = polys
            if rid in route_info:
                short, mode = route_info[rid]
                if short:
                    # Conserver le groupe avec le plus de points / meilleur détail
                    existing = by_code_mode.get((short, mode))
                    if not existing or sum(len(p) for p in polys) > sum(len(p) for p in existing):
                        by_code_mode[(short, mode)] = polys

        return by_route_id, dict(by_code_mode), bool(shapes_ll)


def normalize_code_variants(code, mode):
    c = code.strip().upper()
    out = [c]
    if mode == "tram":
        if c.startswith("T") and len(c) > 1:
            out.append(c[1:])
        elif c.startswith("L") and len(c) > 1:
            out.append(c[1:])
            out.append("T" + c[1:])
        else:
            out.append("T" + c)
    elif mode == "metro":
        if c.startswith("M") and len(c) > 1:
            out.append(c[1:])
        else:
            out.append("M" + c)
    return out


def smooth_city(city, cache_dir, tol_m=3.5):
    path = os.path.join(CITIES_DIR, f"city_{city}.json")
    if not os.path.exists(path):
        print(f"[smooth] {city}: fichier introuvable")
        return

    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)

    cos0 = math.cos(data["center"]["lat"] * math.pi / 180.0)
    url = GTFS_FEEDS.get(city)
    if not url:
        print(f"[smooth] {city}: pas de flux GTFS configuré")
        return

    try:
        zip_path = download_gtfs(city, url, cache_dir)
        by_route_id, by_code_mode, has_shapes = extract_gtfs_shapes_by_line(zip_path)
    except Exception as e:
        print(f"[smooth] {city}: ERREUR GTFS ({e})")
        return

    if not has_shapes:
        print(f"[smooth] {city}: shapes.txt absent ou vide dans le GTFS")
        return

    updated = 0
    for line in data["lines"]:
        code = line["code"]
        mode = line["mode"]
        if mode == "cable" or (city, code) in SKIP_SMOOTH_CODES:
            continue

        cur_polys = line["polylines"]
        cur_med = median_segment_m(cur_polys)
        cur_pts = sum(len(p) for p in cur_polys)

        # Essayer match exact par route_id puis par (code, mode)
        candidates = by_route_id.get(line["id"])
        if not candidates:
            for variant in normalize_code_variants(code, mode):
                candidates = by_code_mode.get((variant, mode))
                if candidates:
                    break
        if not candidates:
            # Certains flux (ex. RTM / TCL) marquent un suffixe ou sans préfixe
            for (k_code, k_mode), polys in by_code_mode.items():
                if k_mode == mode and k_code == code.upper():
                    candidates = polys
                    break
        if not candidates:
            continue

        simp = [simplify_poly_ll(p, tol_m=tol_m, cos0=cos0) for p in candidates if len(p) >= 2]
        if not simp:
            continue
        new_med = median_segment_m(simp)
        new_pts = sum(len(p) for p in simp)

        # Remplacer si le tracé officiel est plus fin ou plus complet (sans cap 250 pts)
        should_replace = (
            city == "toulon"
            or (new_med < cur_med * 0.90 and new_med < 100.0)
            or (new_pts > cur_pts * 1.15 and new_med <= cur_med * 1.02)
        )
        if should_replace:
            line["polylines"] = simp
            updated += 1
            print(f"    + {city} {mode} {code}: med_seg {cur_med:.1f}m -> {new_med:.1f}m ({cur_pts} -> {new_pts} pts, {len(simp)} shapes)")

    if updated > 0:
        with open(path, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, separators=(",", ":"))
    print(f"[smooth] {city}: {updated}/{len(data['lines'])} lignes améliorées depuis shapes.txt")


# ---------------------------------------------------------------------------
# Étape 3 : Déduplication géométrique (préserve les branches divergentes)
# ---------------------------------------------------------------------------

def extract_divergent_branches_m(candidate_m, kept_polys_m, threshold_m, min_branch_len_m):
    """
    Extrait les sous-chaînes de `candidate_m` qui s'écartent de >= `threshold_m`
    de toutes les polylines déjà conservées (`kept_polys_m`), sur au moins
    `min_branch_len_m` mètres consécutifs.
    Snappe le début et la fin de chaque branche au point le plus proche de `kept_polys_m`.
    """
    if len(candidate_m) < 2:
        return []

    dists = []
    nearest = []
    for (px, py) in candidate_m:
        d, q = nearest_point_on_polys_m(px, py, kept_polys_m)
        dists.append(d)
        nearest.append(q)

    # Masque booléen des points divergents
    is_div = [d > threshold_m for d in dists]
    n = len(candidate_m)

    # Regrouper les plages consécutives de True
    ranges = []
    i = 0
    while i < n:
        if is_div[i]:
            j = i
            while j < n and is_div[j]:
                j += 1
            ranges.append((i, j - 1))
            i = j
        else:
            i += 1

    # Fusionner deux plages séparées par un micro-rapprochement (<= 1 point et < 60m)
    merged = []
    for r in ranges:
        if merged and r[0] - merged[-1][1] <= 2:
            gap_len = sum(
                math.hypot(candidate_m[k + 1][0] - candidate_m[k][0], candidate_m[k + 1][1] - candidate_m[k][1])
                for k in range(merged[-1][1], r[0])
            )
            if gap_len < 60.0:
                merged[-1] = (merged[-1][0], r[1])
                continue
        merged.append(r)

    branches = []
    for start_i, end_i in merged:
        sub = candidate_m[start_i:end_i + 1]
        if len(sub) < 1:
            continue
        length = sum(
            math.hypot(sub[k + 1][0] - sub[k][0], sub[k + 1][1] - sub[k][1])
            for k in range(len(sub) - 1)
        )
        if length < min_branch_len_m:
            continue

        branch = []
        # Snap début au point le plus proche du tronc (soit le point d'entrée start_i - 1 s'il existe)
        anchor_start = nearest[start_i - 1] if start_i > 0 else nearest[start_i]
        if math.hypot(sub[0][0] - anchor_start[0], sub[0][1] - anchor_start[1]) > 0.5:
            branch.append(anchor_start)
        branch.extend(sub)
        # Snap fin au point le plus proche du tronc
        anchor_end = nearest[end_i + 1] if end_i + 1 < n else nearest[end_i]
        if math.hypot(sub[-1][0] - anchor_end[0], sub[-1][1] - anchor_end[1]) > 0.5:
            branch.append(anchor_end)

        if len(branch) >= 2:
            branches.append(branch)
    return branches


def dedup_city(city, bus_thresh_m=30.0, rail_thresh_m=20.0, min_branch_len_m=90.0):
    path = os.path.join(CITIES_DIR, f"city_{city}.json")
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)

    cos0 = math.cos(data["center"]["lat"] * math.pi / 180.0)
    before_polys = 0
    after_polys = 0
    before_pts = 0
    after_pts = 0

    for line in data["lines"]:
        polys = line["polylines"]
        before_polys += len(polys)
        before_pts += sum(len(p) for p in polys)
        if len(polys) <= 1:
            after_polys += len(polys)
            after_pts += sum(len(p) for p in polys)
            continue

        mode = line["mode"]
        thresh = bus_thresh_m if mode == "bus" else rail_thresh_m

        mpolys = [[to_m(p[0], p[1], cos0) for p in poly] for poly in polys if len(poly) >= 2]
        if not mpolys:
            continue

        # Backbone = polyline la plus longue
        mpolys.sort(
            key=lambda ps: sum(math.hypot(ps[i + 1][0] - ps[i][0], ps[i + 1][1] - ps[i][1]) for i in range(len(ps) - 1)),
            reverse=True,
        )
        kept = [mpolys[0]]

        for cand in mpolys[1:]:
            branches = extract_divergent_branches_m(
                cand,
                kept,
                threshold_m=thresh,
                min_branch_len_m=min_branch_len_m,
            )
            kept.extend(branches)

        new_polys = [[from_m(x, y, cos0) for (x, y) in k] for k in kept if len(k) >= 2]
        line["polylines"] = new_polys
        after_polys += len(new_polys)
        after_pts += sum(len(p) for p in new_polys)

    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, separators=(",", ":"))

    size_kb = os.path.getsize(path) / 1024
    print(f"[dedup] {city:12s}: polys {before_polys:3d} -> {after_polys:3d} | pts {before_pts:5d} -> {after_pts:5d} | {size_kb:.0f} KB")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--step", choices=["smooth", "dedup", "all"], default="all")
    parser.add_argument("--cache-dir", default=DEFAULT_CACHE_DIR)
    parser.add_argument("--tol", type=float, default=1.0)
    parser.add_argument("--cities", nargs="*", default=None)
    args = parser.parse_args()

    all_cities = sorted(
        f[len("city_"):-len(".json")]
        for f in os.listdir(CITIES_DIR)
        if f.startswith("city_") and f.endswith(".json")
    )

    if args.step in ("smooth", "all"):
        print("=== ÉTAPE 2 : Récupération des shapes.txt GTFS officiels ===")
        targets = args.cities if args.cities else list(GTFS_FEEDS.keys())
        for city in targets:
            if city in GTFS_FEEDS:
                smooth_city(city, args.cache_dir, tol_m=args.tol)

    if args.step in ("dedup", "all"):
        print("=== ÉTAPE 3 : Déduplication géométrique (branches divergentes conservées) ===")
        targets = args.cities if args.cities else all_cities
        for city in targets:
            dedup_city(city)


if __name__ == "__main__":
    main()
