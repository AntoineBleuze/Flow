use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::sync::OnceLock;
use unicode_normalization::UnicodeNormalization;

#[derive(Deserialize)]
struct RawTopology {
    lines: Vec<RawLine>,
    stops: Vec<RawStop>,
    #[serde(default)]
    routes: Vec<RawRouteSpec>,
}

#[derive(Deserialize)]
struct RawLine {
    code: String,
    mode: String,
    color_hex: String,
    #[serde(default)]
    c_codes: Vec<String>,
}

#[derive(Deserialize)]
struct RawRouteSpec {
    code: String,
    mode: String,
    branches: Vec<Vec<String>>,
}

#[derive(Deserialize)]
struct RawStop {
    id: String,
    num_id: String,
    line: String,
    mode: String,
    name: String,
    lat: f64,
    lon: f64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct OrderedStop {
    pub id: String,
    pub num_id: String,
    pub stop_area_id: Option<String>,
    pub name: String,
    pub normalized_name: String,
    pub lat: f64,
    pub lon: f64,
    pub travel_secs_from_prev: i32,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct LineSkeleton {
    pub line_code: String,
    pub mode: String,
    pub ordered_stops: Vec<OrderedStop>,
    #[serde(skip)]
    pub idx_by_num_id: HashMap<String, usize>,
    #[serde(skip)]
    pub idx_by_name: HashMap<String, usize>,
}

impl LineSkeleton {
    pub fn stop_index(&self, raw_id: &str, stop_name: &str) -> Option<usize> {
        if let Some(num_id) = extract_numeric_stop_id(raw_id) {
            if let Some(&idx) = self.idx_by_num_id.get(num_id) {
                return Some(idx);
            }
        }
        let norm = normalize_stop_name(stop_name);
        if !norm.is_empty() {
            if let Some(&idx) = self.idx_by_name.get(&norm) {
                return Some(idx);
            }
        }
        None
    }

    pub fn intermediate_stops(&self, from_idx: usize, to_idx: usize) -> Vec<&OrderedStop> {
        let len = self.ordered_stops.len();
        if from_idx >= len || to_idx >= len || from_idx == to_idx {
            return Vec::new();
        }
        if from_idx < to_idx {
            self.ordered_stops[(from_idx + 1)..to_idx].iter().collect()
        } else {
            self.ordered_stops[(to_idx + 1)..from_idx].iter().rev().collect()
        }
    }
}

pub struct IdfTopology {
    /// (line_code_upper, num_id) -> (lat, lon)
    by_line_num_id: HashMap<(String, String), (f64, f64)>,
    /// num_id -> (lat, lon)
    by_num_id: HashMap<String, (f64, f64)>,
    /// num_id -> stop_name
    stop_name_by_num_id: HashMap<String, String>,
    /// (line_code_upper, normalized_name) -> (lat, lon)
    by_line_name: HashMap<(String, String), (f64, f64)>,
    /// normalized_name -> (lat, lon)
    by_name: HashMap<String, (f64, f64)>,
    /// (mode, line_code_upper) -> color_hex
    line_colors: HashMap<(String, String), String>,
    /// line_code_upper -> color_hex
    line_colors_any_mode: HashMap<String, String>,
    /// C-code (ex: "C01742") -> (line_code, transport_type)
    line_by_c_code: HashMap<String, (String, String)>,
    /// line_code_upper -> LineSkeleton (branche principale)
    skeletons: HashMap<String, LineSkeleton>,
    /// line_code_upper -> toutes les branches directionnelles
    branches_by_line: HashMap<String, Vec<LineSkeleton>>,
    /// (line_code_upper, num_id) -> index dans ordered_stops (branche principale)
    stop_idx_by_line_num_id: HashMap<(String, String), usize>,
    /// (line_code_upper, normalized_name) -> index dans ordered_stops (branche principale)
    stop_idx_by_line_name: HashMap<(String, String), usize>,
}

static TOPOLOGY: OnceLock<IdfTopology> = OnceLock::new();

pub fn idf_topology() -> &'static IdfTopology {
    TOPOLOGY.get_or_init(|| {
        let raw_json = include_str!("../data/idf_topology.json");
        match IdfTopology::build_from_json_str(raw_json) {
            Some(topo) => topo,
            None => {
                eprintln!("[topology] Erreur parsing idf_topology.json, fallback sur topologie vide");
                IdfTopology::empty()
            }
        }
    })
}

fn commercial_speed_and_dwell(mode: &str) -> (f64, f64, i32, i32) {
    match mode {
        "metro" => (8.0, 20.0, 45, 300),
        "tram" | "tramway" => (5.5, 20.0, 45, 360),
        "rer" | "transilien" => (14.0, 30.0, 60, 900),
        _ => (8.0, 20.0, 45, 600),
    }
}

fn estimate_travel_secs(prev: &OrderedStop, curr: &OrderedStop, mode: &str) -> i32 {
    let dist_m = haversine_meters(prev.lat, prev.lon, curr.lat, curr.lon);
    let (speed_mps, dwell_s, min_s, max_s) = commercial_speed_and_dwell(mode);
    let secs = (dist_m / speed_mps + dwell_s).round() as i32;
    secs.clamp(min_s, max_s)
}

fn order_stops_nearest_neighbor(stops: Vec<(OrderedStop, Vec<String>)>, mode: &str) -> (Vec<OrderedStop>, Vec<Vec<String>>) {
    let n = stops.len();
    if n <= 1 {
        let ordered: Vec<OrderedStop> = stops.iter().map(|(s, _)| s.clone()).collect();
        let num_ids: Vec<Vec<String>> = stops.iter().map(|(_, ids)| ids.clone()).collect();
        return (ordered, num_ids);
    }

    // Trouver la paire la plus éloignée géographiquement pour déterminer les deux extrémités
    let mut best_dist = -1.0f64;
    let mut end_a = 0usize;
    let mut end_b = 0usize;
    for i in 0..n {
        for j in (i + 1)..n {
            let d = haversine_meters(stops[i].0.lat, stops[i].0.lon, stops[j].0.lat, stops[j].0.lon);
            if d > best_dist {
                best_dist = d;
                end_a = i;
                end_b = j;
            }
        }
    }

    // Choisir l'extrémité la plus au nord (lat max) comme départ déterministe
    let start = if stops[end_a].0.lat >= stops[end_b].0.lat {
        end_a
    } else {
        end_b
    };

    let mut used = vec![false; n];
    let mut ordered = Vec::with_capacity(n);
    let mut all_num_ids = Vec::with_capacity(n);

    used[start] = true;
    let mut first = stops[start].0.clone();
    first.travel_secs_from_prev = 0;
    ordered.push(first);
    all_num_ids.push(stops[start].1.clone());

    while ordered.len() < n {
        let cur = ordered.last().unwrap();
        let mut best_idx = None;
        let mut best_d = f64::MAX;
        for i in 0..n {
            if used[i] {
                continue;
            }
            let d = haversine_meters(cur.lat, cur.lon, stops[i].0.lat, stops[i].0.lon);
            if d < best_d {
                best_d = d;
                best_idx = Some(i);
            }
        }
        let nxt = match best_idx {
            Some(i) => i,
            None => break,
        };
        used[nxt] = true;
        let mut next_stop = stops[nxt].0.clone();
        next_stop.travel_secs_from_prev = estimate_travel_secs(cur, &next_stop, mode);
        ordered.push(next_stop);
        all_num_ids.push(stops[nxt].1.clone());
    }

    (ordered, all_num_ids)
}

impl IdfTopology {
    pub fn empty() -> Self {
        Self {
            by_line_num_id: HashMap::new(),
            by_num_id: HashMap::new(),
            stop_name_by_num_id: HashMap::new(),
            by_line_name: HashMap::new(),
            by_name: HashMap::new(),
            line_colors: HashMap::new(),
            line_colors_any_mode: HashMap::new(),
            line_by_c_code: HashMap::new(),
            skeletons: HashMap::new(),
            branches_by_line: HashMap::new(),
            stop_idx_by_line_num_id: HashMap::new(),
            stop_idx_by_line_name: HashMap::new(),
        }
    }

    pub fn build_from_json_str(raw_json: &str) -> Option<Self> {
        let raw: RawTopology = match serde_json::from_str(raw_json) {
            Ok(r) => r,
            Err(e) => {
                eprintln!("[topology] JSON topologie invalide: {}", e);
                return None;
            }
        };

        let mut by_line_num_id = HashMap::with_capacity(raw.stops.len());
        let mut by_num_id = HashMap::with_capacity(raw.stops.len());
        let mut stop_name_by_num_id = HashMap::with_capacity(raw.stops.len());
        let mut by_line_name = HashMap::with_capacity(raw.stops.len());
        let mut by_name = HashMap::with_capacity(raw.stops.len());

        // Groupement par ligne pour construire les squelettes dédupliqués par normalized_name
        struct StationAgg {
            stop: OrderedStop,
            num_ids: Vec<String>,
        }
        let mut by_line_stations: HashMap<String, (String, HashMap<String, StationAgg>)> =
            HashMap::new();

        for stop in raw.stops {
            let line_upper = stop.line.trim().to_uppercase();
            let mode_lower = stop.mode.trim().to_lowercase();
            let coords = (stop.lat, stop.lon);
            if !stop.num_id.is_empty() {
                by_line_num_id
                    .entry((line_upper.clone(), stop.num_id.clone()))
                    .or_insert(coords);
                by_num_id.entry(stop.num_id.clone()).or_insert(coords);
                stop_name_by_num_id
                    .entry(stop.num_id.clone())
                    .or_insert_with(|| stop.name.clone());
            }
            let norm_name = normalize_stop_name(&stop.name);
            if !norm_name.is_empty() {
                by_line_name
                    .entry((line_upper.clone(), norm_name.clone()))
                    .or_insert(coords);
                by_name.entry(norm_name.clone()).or_insert(coords);

                let line_entry = by_line_stations
                    .entry(line_upper)
                    .or_insert_with(|| (mode_lower.clone(), HashMap::new()));
                if line_entry.0.is_empty() && !mode_lower.is_empty() {
                    line_entry.0 = mode_lower;
                }
                let station = line_entry.1.entry(norm_name.clone()).or_insert_with(|| {
                    StationAgg {
                        stop: OrderedStop {
                            id: stop.id.clone(),
                            num_id: stop.num_id.clone(),
                            stop_area_id: None,
                            name: stop.name.clone(),
                            normalized_name: norm_name,
                            lat: stop.lat,
                            lon: stop.lon,
                            travel_secs_from_prev: 0,
                        },
                        num_ids: Vec::new(),
                    }
                });
                if !stop.num_id.is_empty() && !station.num_ids.contains(&stop.num_id) {
                    station.num_ids.push(stop.num_id);
                }
            }
        }

        let mut line_colors = HashMap::with_capacity(raw.lines.len());
        let mut line_colors_any_mode = HashMap::with_capacity(raw.lines.len());
        let mut line_modes: HashMap<String, String> = HashMap::with_capacity(raw.lines.len());
        let mut line_by_c_code: HashMap<String, (String, String)> =
            HashMap::with_capacity(raw.lines.len() * 2);
        for line in raw.lines {
            let code_upper = line.code.trim().to_uppercase();
            let mode_lower = line.mode.trim().to_lowercase();
            line_colors.insert((mode_lower.clone(), code_upper.clone()), line.color_hex.clone());
            line_colors_any_mode
                .entry(code_upper.clone())
                .or_insert(line.color_hex);
            for cc in line.c_codes {
                let cc_up = cc.trim().to_uppercase();
                if !cc_up.is_empty() {
                    line_by_c_code.insert(cc_up, (line.code.trim().to_string(), mode_lower.clone()));
                }
            }
            line_modes.entry(code_upper).or_insert(mode_lower);
        }

        let mut routes_by_line: HashMap<String, (String, Vec<Vec<String>>)> = HashMap::new();
        for r in raw.routes {
            let code_upper = r.code.trim().to_uppercase();
            let mode_lower = r.mode.trim().to_lowercase();
            routes_by_line.insert(code_upper, (mode_lower, r.branches));
        }

        let mut skeletons = HashMap::with_capacity(by_line_stations.len());
        let mut branches_by_line: HashMap<String, Vec<LineSkeleton>> =
            HashMap::with_capacity(by_line_stations.len());
        let mut stop_idx_by_line_num_id = HashMap::with_capacity(by_line_num_id.len());
        let mut stop_idx_by_line_name = HashMap::with_capacity(by_line_name.len());

        for (line_code, (stop_mode, stations_map)) in by_line_stations {
            let mode = if !stop_mode.is_empty() {
                stop_mode
            } else {
                line_modes.get(&line_code).cloned().unwrap_or_default()
            };

            let mut line_branches: Vec<LineSkeleton> = Vec::new();
            if let Some((_, raw_branches)) = routes_by_line.get(&line_code) {
                for branch_names in raw_branches {
                    let mut ordered_stops: Vec<OrderedStop> = Vec::with_capacity(branch_names.len());
                    let mut idx_by_num_id = HashMap::new();
                    let mut idx_by_name = HashMap::new();
                    for raw_name in branch_names {
                        let norm = normalize_stop_name(raw_name);
                        let Some(agg) = stations_map.get(&norm) else {
                            continue;
                        };
                        if idx_by_name.contains_key(&norm) {
                            continue;
                        }
                        let mut st = agg.stop.clone();
                        st.travel_secs_from_prev = ordered_stops
                            .last()
                            .map(|prev| estimate_travel_secs(prev, &st, &mode))
                            .unwrap_or(0);
                        let idx = ordered_stops.len();
                        idx_by_name.insert(norm, idx);
                        for nid in &agg.num_ids {
                            idx_by_num_id.insert(nid.clone(), idx);
                        }
                        ordered_stops.push(st);
                    }
                    if ordered_stops.len() >= 2 {
                        line_branches.push(LineSkeleton {
                            line_code: line_code.clone(),
                            mode: mode.clone(),
                            ordered_stops,
                            idx_by_num_id,
                            idx_by_name,
                        });
                    }
                }
            }

            if line_branches.is_empty() {
                let mut items: Vec<(OrderedStop, Vec<String>)> = stations_map
                    .into_values()
                    .map(|agg| (agg.stop, agg.num_ids))
                    .collect();
                items.sort_by(|a, b| a.0.normalized_name.cmp(&b.0.normalized_name));
                let (ordered_stops, num_ids_per_stop) = order_stops_nearest_neighbor(items, &mode);
                let mut idx_by_num_id = HashMap::new();
                let mut idx_by_name = HashMap::new();
                for (idx, stop) in ordered_stops.iter().enumerate() {
                    idx_by_name.insert(stop.normalized_name.clone(), idx);
                    for nid in &num_ids_per_stop[idx] {
                        idx_by_num_id.insert(nid.clone(), idx);
                    }
                }
                line_branches.push(LineSkeleton {
                    line_code: line_code.clone(),
                    mode: mode.clone(),
                    ordered_stops,
                    idx_by_num_id,
                    idx_by_name,
                });
            }

            if let Some(primary) = line_branches.first() {
                for (k, &v) in &primary.idx_by_name {
                    stop_idx_by_line_name.insert((line_code.clone(), k.clone()), v);
                }
                for (k, &v) in &primary.idx_by_num_id {
                    stop_idx_by_line_num_id.insert((line_code.clone(), k.clone()), v);
                }
                skeletons.insert(line_code.clone(), primary.clone());
            }
            branches_by_line.insert(line_code, line_branches);
        }

        Some(IdfTopology {
            by_line_num_id,
            by_num_id,
            stop_name_by_num_id,
            by_line_name,
            by_name,
            line_colors,
            line_colors_any_mode,
            line_by_c_code,
            skeletons,
            branches_by_line,
            stop_idx_by_line_num_id,
            stop_idx_by_line_name,
        })
    }

    pub fn lookup_stop(&self, raw_id: &str, line_code: &str, stop_name: &str) -> Option<(f64, f64)> {
        let line_upper = line_code.trim().to_uppercase();
        if let Some(num_id) = extract_numeric_stop_id(raw_id) {
            if let Some(coords) = self
                .by_line_num_id
                .get(&(line_upper.clone(), num_id.to_string()))
            {
                return Some(*coords);
            }
            if let Some(coords) = self.by_num_id.get(num_id) {
                return Some(*coords);
            }
        }
        let norm = normalize_stop_name(stop_name);
        if !norm.is_empty() {
            if let Some(coords) = self.by_line_name.get(&(line_upper, norm.clone())) {
                return Some(*coords);
            }
            if let Some(coords) = self.by_name.get(&norm) {
                return Some(*coords);
            }
        }
        None
    }

    pub fn line_color_hex(&self, line_code: &str, transport_type: &str) -> Option<&str> {
        let code_upper = line_code.trim().to_uppercase();
        let mode_lower = transport_type.trim().to_lowercase();
        self.line_colors
            .get(&(mode_lower, code_upper.clone()))
            .or_else(|| self.line_colors_any_mode.get(&code_upper))
            .map(|s| s.as_str())
    }

    pub fn line_skeleton(&self, line_code: &str) -> Option<&LineSkeleton> {
        self.skeletons.get(&line_code.trim().to_uppercase())
    }

    pub fn lookup_line_by_ref(&self, raw_line_ref: &str) -> Option<(&str, &str)> {
        let up = raw_line_ref.trim().to_uppercase();
        for part in up.split([':', '.']) {
            if part.starts_with('C')
                && part.len() == 6
                && part[1..].chars().all(|c| c.is_ascii_digit())
            {
                if let Some((code, mode)) = self.line_by_c_code.get(part) {
                    return Some((code.as_str(), mode.as_str()));
                }
            }
        }
        None
    }

    pub fn stop_name_by_id(&self, raw_id: &str) -> Option<&str> {
        let num_id = extract_numeric_stop_id(raw_id)?;
        self.stop_name_by_num_id.get(num_id).map(|s| s.as_str())
    }

    /// Sélectionne la branche directionnelle correspondant le mieux aux arrêts observés
    /// (ordre croissant d'index sur la branche + correspondance éventuelle du terminus).
    pub fn best_matching_branch(
        &self,
        line_code: &str,
        stops: &[(String, String)],
        terminus_hint: Option<&str>,
    ) -> Option<&LineSkeleton> {
        let branches = self.branches_by_line.get(&line_code.trim().to_uppercase())?;
        if branches.is_empty() {
            return None;
        }
        if branches.len() == 1 {
            return Some(&branches[0]);
        }

        let term_norm = terminus_hint.map(normalize_stop_name).unwrap_or_default();
        let mut best_branch = &branches[0];
        let mut best_score: i32 = i32::MIN;

        for br in branches {
            let mut prev_idx: Option<usize> = None;
            let mut matched = 0i32;
            let mut inversions = 0i32;
            for (sid, sname) in stops {
                if let Some(idx) = br.stop_index(sid, sname) {
                    matched += 1;
                    if let Some(p) = prev_idx {
                        if idx < p {
                            inversions += 1;
                        }
                    }
                    prev_idx = Some(idx);
                }
            }
            let mut score = matched * 10 - inversions * 50;
            if !term_norm.is_empty() {
                if let Some(last) = br.ordered_stops.last() {
                    if last.normalized_name == term_norm {
                        score += 25;
                    } else if let Some(t_idx) = br.idx_by_name.get(&term_norm) {
                        if prev_idx.map(|p| *t_idx >= p).unwrap_or(true) {
                            score += 12;
                        }
                    }
                }
            }
            if score > best_score {
                best_score = score;
                best_branch = br;
            }
        }
        Some(best_branch)
    }

    pub fn stop_index_on_line(&self, line_code: &str, raw_id: &str, stop_name: &str) -> Option<usize> {
        let line_upper = line_code.trim().to_uppercase();
        if let Some(num_id) = extract_numeric_stop_id(raw_id) {
            if let Some(&idx) = self
                .stop_idx_by_line_num_id
                .get(&(line_upper.clone(), num_id.to_string()))
            {
                return Some(idx);
            }
        }
        let norm = normalize_stop_name(stop_name);
        if !norm.is_empty() {
            if let Some(&idx) = self.stop_idx_by_line_name.get(&(line_upper, norm)) {
                return Some(idx);
            }
        }
        None
    }

    pub fn intermediate_stops(&self, line_code: &str, from_idx: usize, to_idx: usize) -> Vec<&OrderedStop> {
        let Some(skel) = self.line_skeleton(line_code) else {
            return Vec::new();
        };
        let len = skel.ordered_stops.len();
        if from_idx >= len || to_idx >= len || from_idx == to_idx {
            return Vec::new();
        }
        if from_idx < to_idx {
            skel.ordered_stops[(from_idx + 1)..to_idx].iter().collect()
        } else {
            skel.ordered_stops[(to_idx + 1)..from_idx].iter().rev().collect()
        }
    }

    pub fn is_omnibus_line(&self, line_code: &str, transport_type: &str) -> bool {
        let mode = if !transport_type.trim().is_empty() {
            transport_type.trim().to_lowercase()
        } else if let Some(skel) = self.line_skeleton(line_code) {
            skel.mode.clone()
        } else {
            String::new()
        };
        matches!(mode.as_str(), "metro" | "tram" | "tramway")
    }

    /// Retourne ~40-60 stations clés métro/tram au format `(line_code, "STIF:StopPoint:Q:<num_id>:")`
    /// pour le polling SIRI unitaire.
    pub fn key_polling_stops(&self) -> Vec<(String, String)> {
        let mut line_codes: Vec<&String> = self
            .skeletons
            .iter()
            .filter(|(code, skel)| {
                matches!(skel.mode.as_str(), "metro" | "tram" | "tramway")
                    && !matches!(code.as_str(), "FUN" | "CDG VAL" | "ORLYVAL")
                    && !skel.ordered_stops.is_empty()
            })
            .map(|(code, _)| code)
            .collect();
        line_codes.sort();

        let mut result = Vec::with_capacity(530);
        let mut seen_refs = HashSet::new();

        for code in line_codes {
            if result.len() >= 530 {
                break;
            }
            let skel = &self.skeletons[code];
            let len = skel.ordered_stops.len();
            // Couverture maximale (530 stations / 60s = ~763k req/j, ~237k marge sur 1M/j)
            let desired = if skel.mode == "metro" { 18 } else { 10 };
            let indices: Vec<usize> = if len >= desired + 2 {
                (1..=desired)
                    .map(|k| (k * len) / (desired + 1))
                    .collect()
            } else {
                (0..len).collect()
            };
            for idx in indices {
                if result.len() >= 530 {
                    break;
                }
                let stop = &skel.ordered_stops[idx];
                if stop.num_id.is_empty() {
                    continue;
                }
                let monitoring_ref = format!("STIF:StopPoint:Q:{}:", stop.num_id);
                if seen_refs.insert(monitoring_ref.clone()) {
                    result.push((skel.line_code.clone(), monitoring_ref));
                }
            }
        }
        result
    }
}

/// Normalise un nom d'arrêt pour le matching topologique (NFD sans accents, minuscules, sans préfixes bruit).
pub fn normalize_stop_name(name: &str) -> String {
    let stripped_diacritics: String = name
        .nfd()
        .filter(|c| !unicode_normalization::char::is_combining_mark(*c))
        .collect();
    let lower = stripped_diacritics.to_lowercase();
    let mut cleaned = String::with_capacity(lower.len());
    let mut prev_space = true;
    for ch in lower.chars() {
        if ch.is_ascii_alphanumeric() {
            cleaned.push(ch);
            prev_space = false;
        } else if !prev_space {
            cleaned.push(' ');
            prev_space = true;
        }
    }
    let trimmed = cleaned.trim();
    let mut s = trimmed;
    for prefix in [
        "metro ",
        "rer ",
        "tramway ",
        "tram ",
        "gare de l ",
        "gare de la ",
        "gare de ",
        "gare d ",
        "gare du ",
        "gare des ",
        "gare ",
    ] {
        if let Some(rest) = s.strip_prefix(prefix) {
            s = rest.trim();
            break;
        }
    }
    s.to_string()
}

/// Extrait la dernière séquence numérique d'au moins 4 chiffres d'un identifiant IDFM/SIRI/Navitia.
pub fn extract_numeric_stop_id(raw_id: &str) -> Option<&str> {
    let mut last_match: Option<&str> = None;
    let mut start: Option<usize> = None;
    for (idx, b) in raw_id.bytes().enumerate() {
        if b.is_ascii_digit() {
            if start.is_none() {
                start = Some(idx);
            }
        } else if let Some(s) = start.take() {
            if idx - s >= 4 {
                last_match = Some(&raw_id[s..idx]);
            }
        }
    }
    if let Some(s) = start {
        if raw_id.len() - s >= 4 {
            last_match = Some(&raw_id[s..]);
        }
    }
    last_match
}

pub fn haversine_meters(lat1: f64, lon1: f64, lat2: f64, lon2: f64) -> f64 {
    const R: f64 = 6_371_000.0;
    let d_lat = (lat2 - lat1).to_radians();
    let d_lon = (lon2 - lon1).to_radians();
    let a = (d_lat / 2.0).sin().powi(2)
        + lat1.to_radians().cos() * lat2.to_radians().cos() * (d_lon / 2.0).sin().powi(2);
    let c = 2.0 * a.sqrt().atan2((1.0 - a).sqrt());
    R * c
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_official_line_colors() {
        let topo = idf_topology();
        assert_eq!(topo.line_color_hex("1", "metro"), Some("FFBE00"));
        assert_eq!(topo.line_color_hex("4", "metro"), Some("A0006E"));
        assert_eq!(topo.line_color_hex("13", "metro"), Some("6EC4E8"));
        assert_eq!(topo.line_color_hex("A", "rer"), Some("EB2132"));
        assert_eq!(topo.line_color_hex("T3b", "tram"), Some("00AE41"));
    }

    #[test]
    fn test_stop_lookup_by_id_and_name() {
        let topo = idf_topology();
        let by_id = topo.lookup_stop("STIF:StopPoint:Q:462952:", "13", "Inconnu");
        assert!(by_id.is_some());

        let by_name = topo.lookup_stop("", "13", "Métro Guy Môquet");
        assert!(by_name.is_some());

        let (lat1, lon1) = by_id.unwrap();
        let (lat2, lon2) = by_name.unwrap();
        assert!(haversine_meters(lat1, lon1, lat2, lon2) < 50.0);
    }

    #[test]
    fn test_extract_numeric_stop_id() {
        assert_eq!(
            extract_numeric_stop_id("STIF:StopPoint:Q:41380:"),
            Some("41380")
        );
        assert_eq!(
            extract_numeric_stop_id("stop_point:IDFM:462952"),
            Some("462952")
        );
        assert_eq!(
            extract_numeric_stop_id("IDFM:monomodalStopPlace:53784"),
            Some("53784")
        );
        assert_eq!(extract_numeric_stop_id("abc:12"), None);
    }

    #[test]
    fn test_build_from_invalid_json_returns_none() {
        assert!(IdfTopology::build_from_json_str("{invalid json").is_none());
    }

    #[test]
    fn test_m4_skeleton_order_and_intermediate_stops() {
        let topo = idf_topology();
        let skel = topo.line_skeleton("4").expect("M4 skeleton present");
        assert_eq!(skel.mode, "metro");
        assert!(skel.ordered_stops.len() >= 27);

        let idx_clignancourt = topo
            .stop_index_on_line("4", "", "Porte de Clignancourt")
            .expect("Clignancourt");
        let idx_gdn = topo
            .stop_index_on_line("4", "", "Gare du Nord")
            .expect("Gare du Nord");
        let idx_gde = topo
            .stop_index_on_line("4", "", "Gare de l'Est")
            .expect("Gare de l'Est");
        let idx_chatelet = topo
            .stop_index_on_line("4", "", "Châtelet")
            .expect("Châtelet");
        let idx_montparnasse = topo
            .stop_index_on_line("4", "", "Montparnasse Bienvenue")
            .expect("Montparnasse");
        let idx_denfert = topo
            .stop_index_on_line("4", "", "Denfert-Rochereau")
            .expect("Denfert-Rochereau");
        let idx_alesia = topo
            .stop_index_on_line("4", "", "Alésia")
            .expect("Alésia");
        let idx_bagneux = topo
            .stop_index_on_line("4", "", "Bagneux - Lucie Aubrac")
            .expect("Bagneux");

        assert!(idx_clignancourt < idx_gdn);
        assert!(idx_gdn < idx_gde);
        assert!(idx_gde < idx_chatelet);
        assert!(idx_chatelet < idx_montparnasse);
        assert!(idx_montparnasse < idx_denfert);
        assert!(idx_denfert < idx_alesia);
        assert!(idx_alesia < idx_bagneux);

        let between = topo.intermediate_stops("4", idx_gdn, idx_alesia);
        assert!(!between.is_empty());
        assert!(between.iter().any(|s| s.normalized_name == "chatelet"));
        assert!(between.iter().any(|s| s.normalized_name == "denfert rochereau"));

        let between_rev = topo.intermediate_stops("4", idx_alesia, idx_gdn);
        assert_eq!(between.len(), between_rev.len());
        assert_eq!(
            between.first().unwrap().normalized_name,
            between_rev.last().unwrap().normalized_name
        );
    }

    #[test]
    fn test_is_omnibus_and_key_polling_stops() {
        let topo = idf_topology();
        assert!(topo.is_omnibus_line("4", "metro"));
        assert!(topo.is_omnibus_line("T3a", "tram"));
        assert!(!topo.is_omnibus_line("A", "rer"));

        let key_stops = topo.key_polling_stops();
        assert!(
            (40..=60).contains(&key_stops.len()),
            "key_polling_stops len={}",
            key_stops.len()
        );
        for (_, mref) in &key_stops {
            assert!(mref.starts_with("STIF:StopPoint:Q:"));
            assert!(mref.ends_with(':'));
        }
    }

    #[test]
    fn test_directional_branches_m13_m7_m10_m6_and_c_codes() {
        let topo = idf_topology();
        // Résolution C-code SIRI
        assert_eq!(topo.lookup_line_by_ref("STIF:Line::C01742:"), Some(("A", "rer")));
        assert_eq!(topo.lookup_line_by_ref("STIF:Line::C01371:"), Some(("1", "metro")));

        // M13 branche Asnières-Gennevilliers -> Châtillon
        let m13_stops = vec![
            ("".to_string(), "Mairie de Clichy".to_string()),
            ("".to_string(), "Porte de Clichy".to_string()),
            ("".to_string(), "Place de Clichy".to_string()),
            ("".to_string(), "Saint-Lazare".to_string()),
        ];
        let m13_br = topo
            .best_matching_branch("13", &m13_stops, Some("Châtillon - Montrouge"))
            .expect("M13 Asnières branch");
        let i0 = m13_br.stop_index("", "Mairie de Clichy").unwrap();
        let i1 = m13_br.stop_index("", "Place de Clichy").unwrap();
        let i2 = m13_br.stop_index("", "Saint-Lazare").unwrap();
        assert!(i0 < i1 && i1 < i2);

        // M7 branche Villejuif
        let m7_stops = vec![
            ("".to_string(), "Maison Blanche".to_string()),
            ("".to_string(), "Le Kremlin-Bicêtre".to_string()),
            ("".to_string(), "Villejuif - Louis Aragon".to_string()),
        ];
        let m7_br = topo
            .best_matching_branch("7", &m7_stops, Some("Villejuif - Louis Aragon"))
            .expect("M7 Villejuif branch");
        let j0 = m7_br.stop_index("", "Maison Blanche").unwrap();
        let j1 = m7_br.stop_index("", "Le Kremlin-Bicêtre").unwrap();
        assert_eq!(j1, j0 + 1); // Aucun arrêt d'Ivry intercalé !

        // M6 Etoile -> Kléber -> Boissière -> Trocadéro -> Passy
        let m6_stops = vec![
            ("".to_string(), "Charles de Gaulle - Étoile".to_string()),
            ("".to_string(), "Kléber".to_string()),
            ("".to_string(), "Trocadéro".to_string()),
            ("".to_string(), "Passy".to_string()),
        ];
        let m6_br = topo.best_matching_branch("6", &m6_stops, Some("Nation")).unwrap();
        let k0 = m6_br.stop_index("", "Charles de Gaulle - Étoile").unwrap();
        let k1 = m6_br.stop_index("", "Kléber").unwrap();
        let k2 = m6_br.stop_index("", "Trocadéro").unwrap();
        let k3 = m6_br.stop_index("", "Passy").unwrap();
        assert!(k0 < k1 && k1 < k2 && k2 < k3);
    }
}
