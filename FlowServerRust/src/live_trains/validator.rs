use crate::disruptions::{BlockedSegment, DisruptionOverlay};
use crate::live_trains::model::{DataSource, LiveStop, ScheduleBounds};
use crate::topology::{haversine_meters, normalize_stop_name, IdfTopology};
use chrono::{Duration as ChronoDuration, Timelike, Utc};
use chrono_tz::Europe::Paris;
use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};

pub fn hhmmss_to_secs(hhmmss: &str) -> Option<i32> {
    if hhmmss.len() < 6 {
        return None;
    }
    let h: i32 = hhmmss[0..2].parse().ok()?;
    let m: i32 = hhmmss[2..4].parse().ok()?;
    let s: i32 = hhmmss[4..6].parse().ok()?;
    if !(0..=30).contains(&h) || !(0..=59).contains(&m) || !(0..=59).contains(&s) {
        return None;
    }
    Some(h * 3600 + m * 60 + s)
}

pub fn secs_to_hhmmss(total_secs: i32) -> String {
    let normalized = total_secs.rem_euclid(86_400);
    let h = normalized / 3600;
    let m = (normalized % 3600) / 60;
    let s = normalized % 60;
    format!("{:02}{:02}{:02}", h, m, s)
}

pub fn iso_to_paris_hhmmss(iso: Option<&str>) -> Option<String> {
    let s = iso?.trim();
    if s.is_empty() {
        return None;
    }
    if let Ok(dt) = chrono::DateTime::parse_from_rfc3339(s) {
        let p = dt.with_timezone(&Paris);
        return Some(format!("{:02}{:02}{:02}", p.hour(), p.minute(), p.second()));
    }
    extract_hhmmss_from_iso(Some(s))
}

pub fn extract_hhmmss_from_iso(iso: Option<&str>) -> Option<String> {
    let s = iso?;
    if let Some(t_idx) = s.find('T') {
        let time_part: String = s[t_idx + 1..]
            .chars()
            .filter(|c| c.is_ascii_digit())
            .take(6)
            .collect();
        if time_part.len() == 6 {
            return Some(time_part);
        }
    }
    None
}

pub fn paris_midnight_epoch_ms(now_epoch_ms: u64, shift_back_one_day: bool) -> u64 {
    let dt = chrono::DateTime::from_timestamp_millis(now_epoch_ms as i64)
        .unwrap_or_else(Utc::now)
        .with_timezone(&Paris);
    let mut naive_date = dt.date_naive();
    if shift_back_one_day {
        naive_date -= ChronoDuration::days(1);
    }
    let midnight_naive = naive_date.and_hms_opt(0, 0, 0).unwrap();
    let midnight_paris = midnight_naive
        .and_local_timezone(Paris)
        .earliest()
        .or_else(|| midnight_naive.and_local_timezone(Paris).latest())
        .unwrap_or(dt);
    midnight_paris.timestamp_millis().max(0) as u64
}

pub fn paris_secs_from_epoch_ms(now_epoch_ms: u64) -> i32 {
    let dt = chrono::DateTime::from_timestamp_millis(now_epoch_ms as i64)
        .unwrap_or_else(Utc::now)
        .with_timezone(&Paris);
    (dt.hour() * 3600 + dt.minute() * 60 + dt.second()) as i32
}

pub fn clean_stop_label(raw: &str) -> String {
    let mut trimmed = raw.trim();
    if let Some((prefix, rest)) = trimmed.split_once('_') {
        if prefix.len() <= 5 && prefix.chars().all(|c| c.is_ascii_alphanumeric()) && !rest.is_empty()
        {
            trimmed = rest.trim();
        }
    }
    if let Some(rest) = trimmed.strip_prefix("Métro ") {
        return rest.trim().to_string();
    }
    if let Some(rest) = trimmed.strip_prefix("RER ") {
        return rest.trim().to_string();
    }
    if let Some(rest) = trimmed.strip_prefix("Tramway ") {
        return rest.trim().to_string();
    }
    trimmed.to_string()
}

fn stop_raw_secs(stop: &LiveStop) -> Option<i32> {
    stop.departure_time
        .as_deref()
        .or(stop.arrival_time.as_deref())
        .and_then(hhmmss_to_secs)
}

fn is_active_stop(stop: &LiveStop) -> bool {
    !stop.deleted_stop && !stop.skipped_stop
}

/// Nettoie, enrichit en coordonnées via la topologie IDF et valide physiquement/géographiquement les arrêts.
/// Rejette les courses corrompues (collisions multi-trains RATP-SIV, téléportations, demi-tours, écarts anormaux).
pub fn validate_and_enrich_stops(
    stops: &mut Vec<LiveStop>,
    transport_type: &str,
    line_code: &str,
    topo: &IdfTopology,
) -> bool {
    // 1. Nettoyage des libellés et filtrage des arrêts sans nom ou sans horaire valide
    for st in stops.iter_mut() {
        st.name = clean_stop_label(&st.name);
        if st.lat.is_none() || st.lon.is_none() {
            if let Some((lat, lon)) = topo.lookup_stop(&st.id, line_code, &st.name) {
                st.lat = Some(lat);
                st.lon = Some(lon);
            }
        }
    }
    stops.retain(|st| !st.name.is_empty() && stop_raw_secs(st).is_some());

    let min_stops = match transport_type {
        "metro" | "tram" => 3,
        _ => 2,
    };
    if stops.len() < min_stops {
        return false;
    }

    // 2. Tri chronologique avec gestion sûre du passage de minuit
    let mut raw_secs: Vec<i32> = stops.iter().filter_map(stop_raw_secs).collect();
    if raw_secs.len() != stops.len() {
        return false;
    }
    let min_s = raw_secs.iter().copied().min().unwrap_or(0);
    let max_s = raw_secs.iter().copied().max().unwrap_or(0);
    let crosses_midnight = max_s >= 18 * 3600 && min_s < 6 * 3600;
    if crosses_midnight {
        for s in &mut raw_secs {
            if *s < 6 * 3600 {
                *s += 86_400;
            }
        }
    }

    let mut paired: Vec<(i32, LiveStop)> = raw_secs.into_iter().zip(stops.drain(..)).collect();
    paired.sort_by_key(|(s, _)| *s);

    // 3. Déduplication des arrêts consécutifs identiques
    let mut deduped: Vec<(i32, LiveStop)> = Vec::with_capacity(paired.len());
    for (s, st) in paired {
        if let Some((_, prev)) = deduped.last() {
            let same_id = !prev.id.is_empty() && prev.id == st.id;
            let same_name = normalize_stop_name(&prev.name) == normalize_stop_name(&st.name);
            if same_id || same_name {
                continue;
            }
        }
        deduped.push((s, st));
    }

    if deduped.len() < min_stops {
        return false;
    }

    // 4. Vérification des écarts temporels sur arrêts actifs
    let (min_gap, max_gap, max_dist_m, max_speed_kmh) = match transport_type {
        "metro" => (35, 420, 3_500.0, 80.0),
        "tram" => (35, 480, 2_500.0, 65.0),
        _ => (20, 3600, 35_000.0, 160.0),
    };

    let active_indices: Vec<usize> = deduped
        .iter()
        .enumerate()
        .filter_map(|(i, (_, st))| if is_active_stop(st) { Some(i) } else { None })
        .collect();

    if active_indices.len() < 2 {
        return false;
    }

    for pair in active_indices.windows(2) {
        let i0 = pair[0];
        let i1 = pair[1];
        let gap = deduped[i1].0 - deduped[i0].0;
        if gap < min_gap || gap > max_gap {
            return false;
        }
        if let (Some(lat0), Some(lon0), Some(lat1), Some(lon1)) = (
            deduped[i0].1.lat,
            deduped[i0].1.lon,
            deduped[i1].1.lat,
            deduped[i1].1.lon,
        ) {
            let dist_m = haversine_meters(lat0, lon0, lat1, lon1);
            if dist_m > max_dist_m {
                return false;
            }
            if dist_m > 250.0 {
                let speed_kmh = (dist_m / 1000.0) / ((gap as f64) / 3600.0);
                if speed_kmh > max_speed_kmh {
                    return false;
                }
            }
        }
    }

    // 5. Détection anti-demi-tour / anti-zig-zag sur les arrêts actifs géolocalisés
    let positioned: Vec<(f64, f64)> = active_indices
        .iter()
        .filter_map(|&idx| {
            let st = &deduped[idx].1;
            Some((st.lat?, st.lon?))
        })
        .collect();

    if positioned.len() >= 3 {
        let cos_lat = positioned[0].0.to_radians().cos();
        for w in positioned.windows(3) {
            let (lat_a, lon_a) = w[0];
            let (lat_b, lon_b) = w[1];
            let (lat_c, lon_c) = w[2];
            let d_ab = haversine_meters(lat_a, lon_a, lat_b, lon_b);
            let d_bc = haversine_meters(lat_b, lon_b, lat_c, lon_c);
            if d_ab > 400.0 && d_bc > 400.0 {
                let v1x = (lon_b - lon_a) * cos_lat;
                let v1y = lat_b - lat_a;
                let v2x = (lon_c - lon_b) * cos_lat;
                let v2y = lat_c - lat_b;
                let n1 = (v1x * v1x + v1y * v1y).sqrt();
                let n2 = (v2x * v2x + v2y * v2y).sqrt();
                if n1 > 0.0 && n2 > 0.0 {
                    let dot = (v1x * v2x + v1y * v2y) / (n1 * n2);
                    if dot < -0.5 {
                        return false;
                    }
                }
            }
        }
    }

    *stops = deduped.into_iter().map(|(_, st)| st).collect();
    true
}

fn push_unique_name(vec: &mut Vec<String>, name: &str) {
    let norm = normalize_stop_name(name);
    if !vec.iter().any(|existing| normalize_stop_name(existing) == norm) {
        vec.push(name.to_string());
    }
}

/// Normalise les horaires sur une timeline monotone sans jamais trier silencieusement.
/// Retourne `None` si un horaire est manquant ou non monotone (`t_next < t_prev`).
fn extract_monotonic_secs(stops: &[LiveStop]) -> Option<Vec<i32>> {
    let mut result = Vec::with_capacity(stops.len());
    let mut prev_s: Option<i32> = None;
    for st in stops {
        let raw = stop_raw_secs(st)?;
        let adjusted = if let Some(p) = prev_s {
            if raw < p && (p - raw) > 12 * 3600 {
                raw + 86_400
            } else {
                raw
            }
        } else {
            raw
        };
        if let Some(p) = prev_s {
            if adjusted < p {
                return None;
            }
        }
        prev_s = Some(adjusted);
        result.push(adjusted);
    }
    Some(result)
}

/// Reconstruit les arrêts manquants sur le squelette topologique (lignes omnibus métro/tram),
/// tronque avant tout tronçon bloqué (`BlockedSegment`) et valide via le pare-feu strict.
pub fn reconstruct_and_validate_stops(
    stops: Vec<LiveStop>,
    line_code: &str,
    transport_type: &str,
    topo: &IdfTopology,
    overlay: &DisruptionOverlay,
) -> Option<(Vec<LiveStop>, DataSource, Vec<String>, Vec<BlockedSegment>)> {
    reconstruct_and_validate_stops_with_hint(stops, line_code, transport_type, None, topo, overlay)
}

pub fn reconstruct_and_validate_stops_with_hint(
    mut stops: Vec<LiveStop>,
    line_code: &str,
    transport_type: &str,
    terminus_hint: Option<&str>,
    topo: &IdfTopology,
    overlay: &DisruptionOverlay,
) -> Option<(Vec<LiveStop>, DataSource, Vec<String>, Vec<BlockedSegment>)> {
    for st in stops.iter_mut() {
        st.name = clean_stop_label(&st.name);
        if st.lat.is_none() || st.lon.is_none() {
            if let Some((lat, lon)) = topo.lookup_stop(&st.id, line_code, &st.name) {
                st.lat = Some(lat);
                st.lon = Some(lon);
            }
        }
    }
    stops.retain(|st| !st.name.is_empty() && stop_raw_secs(st).is_some());
    if stops.len() < 2 {
        return None;
    }

    // Déduplication des arrêts consécutifs identiques sans trier
    let mut deduped: Vec<LiveStop> = Vec::with_capacity(stops.len());
    for st in stops {
        if let Some(prev) = deduped.last() {
            let same_id = !prev.id.is_empty() && prev.id == st.id;
            let same_name = normalize_stop_name(&prev.name) == normalize_stop_name(&st.name);
            if same_id || same_name {
                continue;
            }
        }
        deduped.push(st);
    }
    if deduped.len() < 2 {
        return None;
    }

    // Rejet immédiat si horaires non monotones (jamais de tri silencieux)
    let times = extract_monotonic_secs(&deduped)?;

    let mut data_source = DataSource::LiveSiri;
    let mut skipped_stops: Vec<String> = Vec::new();
    let interrupted_segments = overlay.blocked_segments_for_line(line_code);

    let is_omnibus = topo.is_omnibus_line(line_code, transport_type);
    let stop_pairs: Vec<(String, String)> = deduped
        .iter()
        .map(|s| (s.id.clone(), s.name.clone()))
        .collect();
    let branch = topo
        .best_matching_branch(line_code, &stop_pairs, terminus_hint)
        .or_else(|| topo.line_skeleton(line_code));

    let mut reconstructed: Vec<LiveStop> = Vec::with_capacity(deduped.len());
    let mut prev_anchor_idx: Option<usize> = None;
    let mut prev_t: Option<i32> = None;
    let mut dir_sign: Option<isize> = None;

    for (mut st, t_curr) in deduped.into_iter().zip(times.into_iter()) {
        if overlay.is_stop_closed(line_code, &st.name) {
            st.skipped_stop = true;
        }
        if st.skipped_stop || st.deleted_stop {
            push_unique_name(&mut skipped_stops, &st.name);
        }

        let curr_idx = branch.and_then(|b| b.stop_index(&st.id, &st.name));

        if let (Some(idx_a), Some(idx_b)) = (prev_anchor_idx, curr_idx) {
            if idx_a == idx_b {
                continue;
            }
            let step_dir = (idx_b as isize - idx_a as isize).signum();
            if let Some(d) = dir_sign {
                if d != step_dir {
                    // Retour en arrière topologique
                    return None;
                }
            } else {
                dir_sign = Some(step_dir);
            }

            if overlay.crosses_blocked_segment(line_code, idx_a, idx_b) {
                // Tronquer la course avant le tronçon bloqué : ne jamais franchir la coupure
                break;
            }

            if is_omnibus && idx_a.abs_diff(idx_b) > 1 {
                if let Some(skel) = branch {
                    let inter = skel.intermediate_stops(idx_a, idx_b);
                    if !inter.is_empty() {
                        let t_a = prev_t?;
                        let mut seg_weights: Vec<f64> = Vec::with_capacity(inter.len() + 1);
                        if idx_a < idx_b {
                            for k in (idx_a + 1)..=idx_b {
                                let w = skel
                                    .ordered_stops
                                    .get(k)
                                    .map(|o| o.travel_secs_from_prev.max(30) as f64)
                                    .unwrap_or(60.0);
                                seg_weights.push(w);
                            }
                        } else {
                            for k in ((idx_b + 1)..=idx_a).rev() {
                                let w = skel
                                    .ordered_stops
                                    .get(k)
                                    .map(|o| o.travel_secs_from_prev.max(30) as f64)
                                    .unwrap_or(60.0);
                                seg_weights.push(w);
                            }
                        }
                        let total_w: f64 = seg_weights.iter().sum::<f64>().max(1.0);
                        let mut cum_w = 0.0;
                        let dt = (t_curr - t_a) as f64;

                        for (m_idx, ord) in inter.iter().enumerate() {
                            cum_w += seg_weights[m_idx];
                            let t_m = t_a + (dt * (cum_w / total_w)).round() as i32;
                            let hhmmss = secs_to_hhmmss(t_m);
                            let is_closed = overlay.is_stop_closed(line_code, &ord.name);
                            if is_closed {
                                push_unique_name(&mut skipped_stops, &ord.name);
                            }
                            reconstructed.push(LiveStop {
                                id: ord.id.clone(),
                                stop_area_id: ord.stop_area_id.clone(),
                                name: ord.name.clone(),
                                lat: Some(ord.lat),
                                lon: Some(ord.lon),
                                arrival_time: Some(hhmmss.clone()),
                                departure_time: Some(hhmmss),
                                base_arrival_time: None,
                                base_departure_time: None,
                                skipped_stop: is_closed,
                                deleted_stop: false,
                            });
                        }
                        data_source = DataSource::InterpolatedFromLive;
                    }
                }
            }
        }

        reconstructed.push(st);
        if curr_idx.is_some() {
            prev_anchor_idx = curr_idx;
        }
        prev_t = Some(t_curr);
    }

    if !validate_stops_strict_on_branch(&reconstructed, line_code, transport_type, branch, topo, overlay) {
        return None;
    }

    Some((
        reconstructed,
        data_source,
        skipped_stops,
        interrupted_segments,
    ))
}

/// Pare-feu strict sur une séquence d'arrêts :
/// - Rejette les horaires non monotones (sans jamais trier)
/// - Rejette tout retour en arrière topologique
/// - Rejette tout saut d'index topologique `|idx_b - idx_a| > 1` sur métro/tram entre arrêts actifs
///   sauf si 100 % des arrêts sautés sont `skipped_stop`/`deleted_stop` ou dans `overlay.closed_stops`
/// - Rejette tout franchissement d'un `BlockedSegment`
/// - Rejette toute vitesse aberrante (> 100 km/h métro, > 85 km/h tram, > 180 km/h RER/Transilien dès dist > 100 m)
pub fn validate_stops_strict(
    stops: &[LiveStop],
    line_code: &str,
    transport_type: &str,
    topo: &IdfTopology,
    overlay: &DisruptionOverlay,
) -> bool {
    let stop_pairs: Vec<(String, String)> = stops
        .iter()
        .map(|s| (s.id.clone(), s.name.clone()))
        .collect();
    let branch = topo
        .best_matching_branch(line_code, &stop_pairs, None)
        .or_else(|| topo.line_skeleton(line_code));
    validate_stops_strict_on_branch(stops, line_code, transport_type, branch, topo, overlay)
}

pub fn validate_stops_strict_on_branch(
    stops: &[LiveStop],
    line_code: &str,
    transport_type: &str,
    branch: Option<&crate::topology::LineSkeleton>,
    topo: &IdfTopology,
    overlay: &DisruptionOverlay,
) -> bool {
    if stops.len() < 2 {
        return false;
    }
    if stops.iter().any(|s| s.name.trim().is_empty()) {
        return false;
    }

    let Some(times) = extract_monotonic_secs(stops) else {
        return false;
    };

    let active_indices: Vec<usize> = stops
        .iter()
        .enumerate()
        .filter_map(|(i, st)| if is_active_stop(st) { Some(i) } else { None })
        .collect();

    if active_indices.len() < 2 {
        return false;
    }

    // Contrôle topologique sur tous les arrêts ancrés (actifs ou non) pour anti-retour et coupures
    let topo_indices: Vec<Option<usize>> = stops
        .iter()
        .map(|st| branch.and_then(|b| b.stop_index(&st.id, &st.name)))
        .collect();

    let mut dir_sign: Option<isize> = None;
    let mut prev_idx: Option<usize> = None;
    let mut anchored_count = 0usize;
    for idx_opt in &topo_indices {
        if let Some(idx_b) = *idx_opt {
            anchored_count += 1;
            if let Some(idx_a) = prev_idx {
                if idx_b == idx_a {
                    return false;
                }
                let step_dir = (idx_b as isize - idx_a as isize).signum();
                if let Some(d) = dir_sign {
                    if d != step_dir {
                        return false;
                    }
                } else {
                    dir_sign = Some(step_dir);
                }
                if overlay.crosses_blocked_segment(line_code, idx_a, idx_b) {
                    return false;
                }
            }
            prev_idx = Some(idx_b);
        }
    }
    let all_anchored_on_branch = anchored_count >= 2 && anchored_count == stops.len();

    let is_metro_or_tram = matches!(transport_type, "metro" | "tram");
    let (min_gap, max_gap, max_dist_m, max_speed_kmh) = match transport_type {
        "metro" => (25, 420, 3_500.0, 100.0),
        "tram" => (25, 480, 2_500.0, 85.0),
        _ => (20, 3_600, 35_000.0, 180.0),
    };

    for pair in active_indices.windows(2) {
        let i0 = pair[0];
        let i1 = pair[1];
        let skipped_count = i1.saturating_sub(i0).saturating_sub(1);

        if is_metro_or_tram && topo.is_omnibus_line(line_code, transport_type) {
            if let (Some(skel), Some(idx_a), Some(idx_b)) = (branch, topo_indices[i0], topo_indices[i1]) {
                if overlay.crosses_blocked_segment(line_code, idx_a, idx_b) {
                    return false;
                }
                if idx_a.abs_diff(idx_b) > 1 {
                    let inter_topo = skel.intermediate_stops(idx_a, idx_b);
                    let all_accounted = inter_topo.iter().all(|ord| {
                        let ord_norm = normalize_stop_name(&ord.name);
                        let skipped_in_slice = stops[(i0 + 1)..i1].iter().any(|s| {
                            (s.skipped_stop || s.deleted_stop)
                                && normalize_stop_name(&s.name) == ord_norm
                        });
                        skipped_in_slice || overlay.is_stop_closed(line_code, &ord.name)
                    });
                    if !all_accounted {
                        return false;
                    }
                }
            }
        }

        let gap = times[i1] - times[i0];
        let allowed_max_gap = max_gap * ((skipped_count as i32) + 1);
        if gap < min_gap || gap > allowed_max_gap {
            return false;
        }

        let p0 = stops[i0]
            .lat
            .zip(stops[i0].lon)
            .or_else(|| topo.lookup_stop(&stops[i0].id, line_code, &stops[i0].name));
        let p1 = stops[i1]
            .lat
            .zip(stops[i1].lon)
            .or_else(|| topo.lookup_stop(&stops[i1].id, line_code, &stops[i1].name));

        if let (Some((lat0, lon0)), Some((lat1, lon1))) = (p0, p1) {
            let dist_m = haversine_meters(lat0, lon0, lat1, lon1);
            let allowed_max_dist = max_dist_m * ((skipped_count as f64) + 1.0);
            if dist_m > allowed_max_dist {
                return false;
            }
            if dist_m > 100.0 {
                let speed_kmh = (dist_m / 1000.0) / ((gap as f64) / 3600.0);
                if speed_kmh > max_speed_kmh {
                    return false;
                }
            }
        }
    }

    // Contrôle anti-demi-tour géométrique sur arrêts actifs géolocalisés
    // (ignoré si la séquence suit déjà exactement l'ordre d'une branche officielle de la topologie)
    if !all_anchored_on_branch {
        let positioned: Vec<(f64, f64)> = active_indices
            .iter()
            .filter_map(|&idx| {
                let st = &stops[idx];
                st.lat
                    .zip(st.lon)
                    .or_else(|| topo.lookup_stop(&st.id, line_code, &st.name))
            })
            .collect();

        if positioned.len() >= 3 {
            let cos_lat = positioned[0].0.to_radians().cos();
            for w in positioned.windows(3) {
                let (lat_a, lon_a) = w[0];
                let (lat_b, lon_b) = w[1];
                let (lat_c, lon_c) = w[2];
                let d_ab = haversine_meters(lat_a, lon_a, lat_b, lon_b);
                let d_bc = haversine_meters(lat_b, lon_b, lat_c, lon_c);
                if d_ab > 400.0 && d_bc > 400.0 {
                    let v1x = (lon_b - lon_a) * cos_lat;
                    let v1y = lat_b - lat_a;
                    let v2x = (lon_c - lon_b) * cos_lat;
                    let v2y = lat_c - lat_b;
                    let n1 = (v1x * v1x + v1y * v1y).sqrt();
                    let n2 = (v2x * v2x + v2y * v2y).sqrt();
                    if n1 > 0.0 && n2 > 0.0 {
                        let dot = (v1x * v2x + v1y * v2y) / (n1 * n2);
                        if dot < -0.5 {
                            return false;
                        }
                    }
                }
            }
        }
    }

    true
}

/// Préfixe l'arrêt précédent sur la branche directionnelle si le premier appel est dans le futur
/// (train actuellement en tunnel/voie entre deux gares) afin qu'il reste visible sur la carte.
pub fn prefix_previous_branch_stop_if_approaching(
    stops: &mut Vec<LiveStop>,
    line_code: &str,
    terminus_hint: Option<&str>,
    now_epoch_ms: u64,
    topo: &IdfTopology,
    overlay: &DisruptionOverlay,
) {
    if stops.len() < 2 {
        return;
    }
    let Some(first_raw) = stop_raw_secs(&stops[0]) else {
        return;
    };
    let now_s = paris_secs_from_epoch_ms(now_epoch_ms);
    let eval_now_s = if now_s < 6 * 3600 && first_raw >= 18 * 3600 {
        now_s + 86_400
    } else {
        now_s
    };
    if eval_now_s >= first_raw - 15 {
        return;
    }

    let pairs: Vec<(String, String)> = stops.iter().map(|s| (s.id.clone(), s.name.clone())).collect();
    let Some(branch) = topo.best_matching_branch(line_code, &pairs, terminus_hint) else {
        return;
    };
    let (Some(i0), Some(i1)) = (
        branch.stop_index(&stops[0].id, &stops[0].name),
        branch.stop_index(&stops[1].id, &stops[1].name),
    ) else {
        return;
    };
    if i0 == i1 {
        return;
    }
    let step_dir: isize = if i1 > i0 { 1 } else { -1 };
    let prev_idx_isize = (i0 as isize) - step_dir;
    if prev_idx_isize < 0 || prev_idx_isize >= branch.ordered_stops.len() as isize {
        return;
    }
    let prev_idx = prev_idx_isize as usize;
    if overlay.crosses_blocked_segment(line_code, prev_idx, i0) {
        return;
    }
    let prev_ord = &branch.ordered_stops[prev_idx];
    let travel_s = if step_dir > 0 {
        branch.ordered_stops[i0].travel_secs_from_prev.max(45)
    } else {
        prev_ord.travel_secs_from_prev.max(45)
    };
    // Ne préfixer que si le train est raisonnablement sur ce segment (pas 2h à l'avance)
    if first_raw - eval_now_s > travel_s.max(300) {
        return;
    }
    let dep_s = first_raw - travel_s;
    let dep_str = secs_to_hhmmss(dep_s);
    stops.insert(
        0,
        LiveStop {
            id: prev_ord.id.clone(),
            stop_area_id: prev_ord.stop_area_id.clone(),
            name: prev_ord.name.clone(),
            lat: Some(prev_ord.lat),
            lon: Some(prev_ord.lon),
            arrival_time: Some(dep_str.clone()),
            departure_time: Some(dep_str.clone()),
            base_arrival_time: Some(dep_str.clone()),
            base_departure_time: Some(dep_str),
            skipped_stop: overlay.is_stop_closed(line_code, &prev_ord.name),
            deleted_stop: false,
        },
    );
}

/// Fusionne les arrêts déjà passés (issus de l'historique disque/RAM) avec un nouveau snapshot
/// SIRI qui ne contient souvent que les arrêts restants à venir.
pub fn merge_past_and_future_stops(
    existing_stops: &[LiveStop],
    mut fresh_stops: Vec<LiveStop>,
) -> Vec<LiveStop> {
    if existing_stops.is_empty() || fresh_stops.is_empty() {
        return fresh_stops;
    }
    let first_fresh_norm = normalize_stop_name(&fresh_stops[0].name);
    let first_fresh_id = fresh_stops[0].id.as_str();
    let match_pos = existing_stops.iter().position(|s| {
        (!first_fresh_id.is_empty() && s.id == first_fresh_id)
            || (!first_fresh_norm.is_empty() && normalize_stop_name(&s.name) == first_fresh_norm)
    });
    let Some(pos) = match_pos else {
        return fresh_stops;
    };
    if pos == 0 {
        return fresh_stops;
    }
    let mut merged = Vec::with_capacity(pos + fresh_stops.len());
    merged.extend_from_slice(&existing_stops[..pos]);
    merged.append(&mut fresh_stops);
    merged
}

/// Réduit une fiche horaire complète à une fenêtre glissante compacte (<= 5 arrêts)
/// pour économiser la RAM du registre et alléger les payloads carte :
/// 1 arrêt précédent + jusqu'à 3 prochains arrêts + le terminus.
pub fn compact_window_stops(full_stops: &[LiveStop], now_epoch_ms: u64) -> Vec<LiveStop> {
    if full_stops.len() <= 5 {
        return full_stops.to_vec();
    }
    let Some(first_raw) = stop_raw_secs(&full_stops[0]) else {
        return full_stops.to_vec();
    };
    let now_s = paris_secs_from_epoch_ms(now_epoch_ms);
    let eval_now_s = if now_s < 6 * 3600 && first_raw >= 18 * 3600 {
        now_s + 86_400
    } else {
        now_s
    };

    let mut last_passed_idx = 0usize;
    let mut prev_s = first_raw;
    for (i, st) in full_stops.iter().enumerate() {
        let mut s = stop_raw_secs(st).unwrap_or(prev_s);
        if i > 0 && s < prev_s && (prev_s - s) > 6 * 3600 {
            s += 86_400;
        }
        prev_s = s;
        if s <= eval_now_s {
            last_passed_idx = i;
        } else {
            break;
        }
    }

    let start = last_passed_idx;
    let end = (start + 4).min(full_stops.len());
    let mut window: Vec<LiveStop> = full_stops[start..end].to_vec();
    let last_idx = full_stops.len() - 1;
    if end <= last_idx {
        window.push(full_stops[last_idx].clone());
    }
    window
}

pub fn compute_schedule_bounds(stops: &[LiveStop], now_epoch_ms: u64) -> Option<ScheduleBounds> {
    let mut dep_secs = Vec::with_capacity(stops.len());
    let mut base_secs = Vec::with_capacity(stops.len());

    for st in stops {
        if let Some(s) = stop_raw_secs(st) {
            dep_secs.push(s);
        }
        if let Some(bs) = st
            .base_arrival_time
            .as_deref()
            .or(st.base_departure_time.as_deref())
            .and_then(hhmmss_to_secs)
        {
            base_secs.push(bs);
        }
    }

    if dep_secs.is_empty() {
        return None;
    }

    let first_s = dep_secs[0];
    let mut last_s = first_s;
    for &raw_s in dep_secs.iter().skip(1) {
        let mut s = raw_s;
        if s < last_s && (last_s - s) > 6 * 3600 {
            s += 86_400;
        }
        if s > last_s {
            last_s = s;
        }
    }

    let mut base_last_s = base_secs.first().copied().unwrap_or(last_s);
    for &raw_s in base_secs.iter().skip(1) {
        let mut s = raw_s;
        if s < base_last_s && (base_last_s - s) > 6 * 3600 {
            s += 86_400;
        }
        if s > base_last_s {
            base_last_s = s;
        }
    }

    let now_s = paris_secs_from_epoch_ms(now_epoch_ms);
    let shift_back = now_s < 6 * 3600 && first_s >= 18 * 3600;
    let eval_now_s = if shift_back { now_s + 86_400 } else { now_s };
    let midnight_ms = paris_midnight_epoch_ms(now_epoch_ms, shift_back);
    let expires_at_ms = midnight_ms + ((last_s as i64 + 30).max(0) as u64) * 1000;

    let first_stop = stops.first()?;
    let last_stop = stops.last()?;
    let departure_time = first_stop
        .departure_time
        .clone()
        .or_else(|| first_stop.arrival_time.clone());
    let arrival_time = last_stop
        .arrival_time
        .clone()
        .or_else(|| last_stop.departure_time.clone());
    let theoretical_arrival_time = if base_secs.is_empty() {
        arrival_time.clone()
    } else {
        Some(secs_to_hhmmss(base_last_s))
    };

    Some(ScheduleBounds {
        departure_time,
        arrival_time,
        theoretical_arrival_time,
        first_s,
        eval_now_s,
        expires_at_ms,
    })
}

pub fn compute_train_fingerprint(mission_code: Option<&str>, stops: &[LiveStop]) -> u64 {
    let mut h = DefaultHasher::new();
    mission_code.hash(&mut h);
    stops.len().hash(&mut h);
    for st in stops {
        st.id.hash(&mut h);
        st.arrival_time.hash(&mut h);
        st.departure_time.hash(&mut h);
        st.base_arrival_time.hash(&mut h);
        st.base_departure_time.hash(&mut h);
        st.skipped_stop.hash(&mut h);
        st.deleted_stop.hash(&mut h);
    }
    h.finish()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::topology::idf_topology;

    #[allow(clippy::too_many_arguments)]
    fn make_stop(
        id: &str,
        name: &str,
        arr: &str,
        dep: &str,
        base_arr: &str,
        base_dep: &str,
        skipped: bool,
        deleted: bool,
    ) -> LiveStop {
        LiveStop {
            id: id.to_string(),
            stop_area_id: None,
            name: name.to_string(),
            lat: None,
            lon: None,
            arrival_time: Some(arr.to_string()),
            departure_time: Some(dep.to_string()),
            base_arrival_time: Some(base_arr.to_string()),
            base_departure_time: Some(base_dep.to_string()),
            skipped_stop: skipped,
            deleted_stop: deleted,
        }
    }

    #[test]
    fn test_rejects_ratp_siv_metro13_collision() {
        let topo = idf_topology();
        let mut stops = vec![
            make_stop("", "Brochant", "005000", "005000", "005000", "005000", false, false),
            make_stop("", "Miromesnil", "005100", "005100", "005100", "005100", false, false),
            make_stop("", "Duroc", "005200", "005200", "005200", "005200", false, false),
            make_stop("", "Varenne", "005240", "005240", "005240", "005240", false, false),
            make_stop("", "Place de Clichy", "005320", "005320", "005320", "005320", false, false),
            make_stop("", "Saint-François-Xavier", "005355", "005355", "005355", "005355", false, false),
            make_stop("", "Mairie de Clichy", "005440", "005440", "005440", "005440", false, false),
        ];
        assert!(!validate_and_enrich_stops(&mut stops, "metro", "13", topo));
    }

    #[test]
    fn test_rejects_metro1_teleportation() {
        let topo = idf_topology();
        let mut stops = vec![
            make_stop("", "Concorde", "005450", "005450", "005450", "005450", false, false),
            make_stop("", "Châtelet", "005451", "005451", "005451", "005451", false, false),
            make_stop("", "Bastille", "005700", "005700", "005700", "005700", false, false),
        ];
        assert!(!validate_and_enrich_stops(&mut stops, "metro", "1", topo));
    }

    #[test]
    fn test_rejects_metro12_uturn() {
        let topo = idf_topology();
        let mut stops = vec![
            make_stop("", "Falguière", "120000", "120000", "120000", "120000", false, false),
            make_stop("", "Volontaires", "120130", "120130", "120130", "120130", false, false),
            make_stop("", "Vaugirard", "120300", "120300", "120300", "120300", false, false),
            make_stop("", "Convention", "120430", "120430", "120430", "120430", false, false),
            make_stop("", "Montparnasse-Bienvenue", "120700", "120700", "120700", "120700", false, false),
        ];
        assert!(!validate_and_enrich_stops(&mut stops, "metro", "12", topo));
    }

    #[test]
    fn test_accepts_valid_metro4_tram_t3b_and_rer_with_delay_and_deleted() {
        let topo = idf_topology();

        // Métro 4 valide
        let mut m4 = vec![
            make_stop("", "M4_Porte de Clignancourt", "120000", "120000", "120000", "120000", false, false),
            make_stop("", "Simplon", "120130", "120130", "120130", "120130", false, false),
            make_stop("", "Marcadet - Poissonniers", "120300", "120300", "120300", "120300", false, false),
            make_stop("", "Château Rouge", "120430", "120430", "120430", "120430", false, false),
        ];
        assert!(validate_and_enrich_stops(&mut m4, "metro", "4", topo));
        assert_eq!(m4[0].name, "Porte de Clignancourt");
        assert!(m4[0].lat.is_some() && m4[0].lon.is_some());

        // Tram T3b valide
        let mut t3b = vec![
            make_stop("", "Porte de la Chapelle", "120000", "120000", "120000", "120000", false, false),
            make_stop("", "Porte d'Aubervilliers", "120200", "120200", "120200", "120200", false, false),
            make_stop("", "Rosa Parks", "120400", "120400", "120400", "120400", false, false),
        ];
        assert!(validate_and_enrich_stops(&mut t3b, "tram", "T3b", topo));
        assert!(t3b.iter().all(|s| s.lat.is_some() && s.lon.is_some()));

        // RER A avec retard et arrêt supprimé
        let mut rera = vec![
            make_stop("", "La Défense", "120000", "120000", "120000", "120000", false, false),
            make_stop("", "Charles de Gaulle - Étoile", "120400", "120400", "120400", "120400", false, true),
            make_stop("", "Auber", "120900", "120900", "120700", "120700", false, false),
        ];
        assert!(validate_and_enrich_stops(&mut rera, "rer", "A", topo));
        assert!(rera[1].deleted_stop);
        assert_eq!(rera[2].arrival_time.as_deref(), Some("120900"));
        assert_eq!(rera[2].base_arrival_time.as_deref(), Some("120700"));
    }

    #[test]
    fn test_midnight_rollover_and_exact_30s_expiry() {
        // 2026-12-08 12:00:00 Paris
        let noon_ms: u64 = 1_796_727_600_000;
        let midnight = paris_midnight_epoch_ms(noon_ms, false);

        // 00:05 Paris (après minuit), train 23:55 -> 00:15
        let after_midnight_ms = midnight + 86_400 * 1000 + 300 * 1000;
        let night_stops = vec![
            make_stop("", "A", "235500", "235500", "235500", "235500", false, false),
            make_stop("", "B", "001500", "001500", "001500", "001500", false, false),
        ];
        let bounds = compute_schedule_bounds(&night_stops, after_midnight_ms).unwrap();
        assert_eq!(bounds.eval_now_s, 86_700);
        assert!(bounds.eval_now_s >= bounds.first_s);
        // 00:15:30 = 86400 + 930 = 87330s depuis minuit de la veille
        assert_eq!(bounds.expires_at_ms, midnight + 87_330 * 1000);
    }

    #[test]
    fn test_hhmmss_accepts_gtfs_over_24h() {
        assert_eq!(hhmmss_to_secs("240000"), Some(24 * 3600));
        assert_eq!(hhmmss_to_secs("253015"), Some(25 * 3600 + 30 * 60 + 15));
        assert_eq!(hhmmss_to_secs("305959"), Some(30 * 3600 + 59 * 60 + 59));
        assert_eq!(hhmmss_to_secs("310000"), None);
    }

    #[test]
    fn test_reconstruct_interpolates_metro4_and_strict_rejects_raw_jump() {
        let topo = idf_topology();
        let overlay = DisruptionOverlay::default();
        let raw = vec![
            make_stop("", "Gare du Nord", "120000", "120000", "120000", "120000", false, false),
            make_stop("", "Alésia", "122000", "122000", "122000", "122000", false, false),
        ];

        assert!(!validate_stops_strict(&raw, "4", "metro", topo, &overlay));

        if topo.is_omnibus_line("4", "metro") {
            let (reconstructed, data_source, _, _) =
                reconstruct_and_validate_stops(raw, "4", "metro", topo, &overlay)
                    .expect("M4 Gare du Nord -> Alésia doit être reconstruit");
            assert_eq!(data_source, DataSource::InterpolatedFromLive);
            assert!(reconstructed.len() > 10);
            assert_eq!(reconstructed.first().unwrap().name, "Gare du Nord");
            assert_eq!(reconstructed.last().unwrap().name, "Alésia");
            assert!(reconstructed.iter().any(|s| s.name.contains("Châtelet")));
            assert!(reconstructed.iter().any(|s| s.name.contains("Denfert")));
        }
    }

    #[test]
    fn test_strict_firewall_rejects_non_monotonic_and_aberrant_speed() {
        let topo = idf_topology();
        let overlay = DisruptionOverlay::default();

        // Horaires non monotones : ne doit PAS trier silencieusement
        let non_mono = vec![
            make_stop("", "Porte de Clignancourt", "120300", "120300", "120300", "120300", false, false),
            make_stop("", "Simplon", "120130", "120130", "120130", "120130", false, false),
            make_stop("", "Marcadet - Poissonniers", "120400", "120400", "120400", "120400", false, false),
        ];
        assert!(!validate_stops_strict(&non_mono, "4", "metro", topo, &overlay));
        assert!(reconstruct_and_validate_stops(non_mono, "4", "metro", topo, &overlay).is_none());

        // Vitesse aberrante (> 100 km/h métro : Bercy -> Bibliothèque F. Mitterrand ~1.1km en 25s => ~158 km/h)
        let fast_m14 = vec![
            make_stop("", "Gare de Lyon", "120000", "120000", "120000", "120000", false, false),
            make_stop("", "Bercy", "120100", "120100", "120100", "120100", false, false),
            make_stop("", "Bibliothèque François Mitterrand", "120125", "120125", "120125", "120125", false, false),
        ];
        assert!(!validate_stops_strict(&fast_m14, "14", "metro", topo, &overlay));
    }

    #[test]
    fn test_case2_closed_or_cancelled_stop_accepted_with_skipped_flag() {
        let topo = idf_topology();
        if !topo.is_omnibus_line("4", "metro") {
            return;
        }
        let mut overlay = DisruptionOverlay::default();
        for i in 0..3 {
            overlay.record_siri_stop_cancellation("4", "Simplon", 1_796_727_600_000 + i * 1000);
        }

        // Course M4 avec Simplon absent du flux brut mais fermé dans DisruptionOverlay
        let stops = vec![
            make_stop("", "Porte de Clignancourt", "120000", "120000", "120000", "120000", false, false),
            make_stop("", "Marcadet - Poissonniers", "120300", "120300", "120300", "120300", false, false),
            make_stop("", "Château Rouge", "120430", "120430", "120430", "120430", false, false),
        ];

        let (reconstructed, data_source, skipped_stops, _) =
            reconstruct_and_validate_stops(stops, "4", "metro", topo, &overlay)
                .expect("La course avec un arrêt fermé dans l'overlay doit être acceptée");
        assert_eq!(data_source, DataSource::InterpolatedFromLive);
        let simplon = reconstructed
            .iter()
            .find(|s| s.name == "Simplon")
            .expect("Simplon doit être projeté");
        assert!(simplon.skipped_stop);
        assert!(skipped_stops.iter().any(|n| n == "Simplon"));
        assert!(validate_stops_strict(&reconstructed, "4", "metro", topo, &overlay));
    }

    #[test]
    fn test_reconstruct_truncates_before_blocked_segment() {
        let topo = idf_topology();
        if !topo.is_omnibus_line("4", "metro") {
            return;
        }
        let idx_chatelet = topo.stop_index_on_line("4", "", "Châtelet");
        let idx_montparnasse = topo.stop_index_on_line("4", "", "Montparnasse-Bienvenüe");
        if let (Some(a), Some(b)) = (idx_chatelet, idx_montparnasse) {
            let mut overlay = DisruptionOverlay::default();
            overlay.lines.insert(
                "4".to_string(),
                crate::disruptions::LineDisruptionState {
                    line_code: "4".to_string(),
                    blocked_segments: vec![BlockedSegment {
                        from_stop_norm: "chatelet".to_string(),
                        to_stop_norm: "montparnasse bienvenue".to_string(),
                        from_idx: Some(a),
                        to_idx: Some(b),
                        reason: "Incident".to_string(),
                    }],
                    ..Default::default()
                },
            );
            let stops = vec![
                make_stop("", "Porte de Clignancourt", "120000", "120000", "120000", "120000", false, false),
                make_stop("", "Gare du Nord", "120600", "120600", "120600", "120600", false, false),
                make_stop("", "Alésia", "122000", "122000", "122000", "122000", false, false),
            ];
            let (rec, _, _, interrupted) =
                reconstruct_and_validate_stops(stops, "4", "metro", topo, &overlay)
                    .expect("Tronçon nord valide avant la coupure");
            assert!(!interrupted.is_empty());
            assert!(rec.iter().all(|s| s.name != "Alésia"));
        }
    }
}
