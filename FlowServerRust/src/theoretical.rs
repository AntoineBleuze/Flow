use crate::disruptions::DisruptionOverlay;
use crate::live_trains::model::{DataSource, LiveStop, LiveTrainRecord, TrainSource};
use crate::live_trains::timetable_cache::StoredTimetable;
use crate::live_trains::validator::{
    compact_window_stops, compute_train_fingerprint, paris_midnight_epoch_ms,
    paris_secs_from_epoch_ms, secs_to_hhmmss,
};
use crate::topology::{idf_topology, normalize_stop_name};
use chrono::{DateTime, Datelike, Utc};
use chrono_tz::Europe::Paris;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::sync::OnceLock;

#[derive(Clone, Debug)]
pub struct TheoLine {
    pub code: String,
    pub mode: &'static str,
    pub color_hex: String,
}

#[derive(Clone, Debug)]
pub struct TheoStop {
    pub name: String,
    pub norm_name: String,
    pub lat: f64,
    pub lon: f64,
}

#[derive(Clone, Copy, Debug)]
pub struct TheoConn {
    pub dep_stop: u16,
    pub arr_stop: u16,
    pub dep_s: i32,
    pub arr_s: i32,
}

#[derive(Clone, Debug)]
pub struct TheoTrip {
    pub trip_id: i32,
    pub line_idx: u16,
    pub first_dep_s: i32,
    pub last_arr_s: i32,
    pub start: u32,
    pub len: u16,
}

pub struct TheoreticalSchedule {
    pub lines: Vec<TheoLine>,
    pub stops: Vec<TheoStop>,
    pub trips: Vec<TheoTrip>,
    pub trip_conns: Vec<TheoConn>,
    pub stop_ids_by_norm_name: HashMap<String, Vec<u16>>,
    /// Par stop_id : (dep_s, trip_idx, conn_rel_idx) trié par dep_s croissant
    pub departures_by_stop: Vec<Vec<(i32, u32, u16)>>,
}

static SCHEDULE: OnceLock<Option<TheoreticalSchedule>> = OnceLock::new();

pub fn theoretical_schedule() -> Option<&'static TheoreticalSchedule> {
    SCHEDULE
        .get_or_init(|| {
            let candidates = [
                "data/transit_schedule.bin",
                "FlowServerRust/data/transit_schedule.bin",
                "Flow/Data/transit_schedule.bin",
            ];
            for path in candidates {
                if let Ok(bytes) = std::fs::read(path) {
                    if let Some(sched) = TheoreticalSchedule::parse_fcsa_bytes(&bytes) {
                        println!(
                            "✅ [Theoretical] {} lignes, {} arrêts, {} courses chargées depuis {}",
                            sched.lines.len(),
                            sched.stops.len(),
                            sched.trips.len(),
                            path
                        );
                        return Some(sched);
                    }
                }
            }
            println!("⚠️ [Theoretical] Aucun fichier transit_schedule.bin trouvé");
            None
        })
        .as_ref()
}

fn normalize_fcsa_line_code(raw: &str, mode: &str) -> String {
    let up = raw.trim().to_uppercase();
    match mode {
        "metro" => {
            if up == "M3BIS" || up == "3BIS" {
                "3B".to_string()
            } else if up == "M7BIS" || up == "7BIS" {
                "7B".to_string()
            } else if let Some(rest) = up.strip_prefix('M') {
                if rest.chars().all(|c| c.is_ascii_digit()) {
                    rest.to_string()
                } else {
                    up
                }
            } else {
                up
            }
        }
        "rer" => up.strip_prefix("RER ").unwrap_or(&up).trim().to_string(),
        _ => up,
    }
}

fn read_u8(buf: &[u8], pos: &mut usize) -> Option<u8> {
    let v = *buf.get(*pos)?;
    *pos += 1;
    Some(v)
}

fn read_u16(buf: &[u8], pos: &mut usize) -> Option<u16> {
    let slice = buf.get(*pos..*pos + 2)?;
    *pos += 2;
    Some(u16::from_le_bytes([slice[0], slice[1]]))
}

fn read_u32(buf: &[u8], pos: &mut usize) -> Option<u32> {
    let slice = buf.get(*pos..*pos + 4)?;
    *pos += 4;
    Some(u32::from_le_bytes([slice[0], slice[1], slice[2], slice[3]]))
}

fn read_i32(buf: &[u8], pos: &mut usize) -> Option<i32> {
    let slice = buf.get(*pos..*pos + 4)?;
    *pos += 4;
    Some(i32::from_le_bytes([slice[0], slice[1], slice[2], slice[3]]))
}

fn read_f64(buf: &[u8], pos: &mut usize) -> Option<f64> {
    let slice = buf.get(*pos..*pos + 8)?;
    *pos += 8;
    Some(f64::from_le_bytes([
        slice[0], slice[1], slice[2], slice[3], slice[4], slice[5], slice[6], slice[7],
    ]))
}

fn read_str(buf: &[u8], pos: &mut usize, len: usize) -> Option<String> {
    let slice = buf.get(*pos..*pos + len)?;
    *pos += len;
    Some(String::from_utf8_lossy(slice).into_owned())
}

impl TheoreticalSchedule {
    pub fn parse_fcsa_bytes(buf: &[u8]) -> Option<Self> {
        if buf.len() < 24 || &buf[0..4] != b"FCSA" {
            return None;
        }
        let mut pos = 4usize;
        let version = read_u32(buf, &mut pos)?;
        if version != 1 {
            return None;
        }
        let n_stops = read_u32(buf, &mut pos)? as usize;
        let n_lines = read_u32(buf, &mut pos)? as usize;
        let n_transfers = read_u32(buf, &mut pos)? as usize;
        let n_conns = read_u32(buf, &mut pos)? as usize;

        let mut lines = Vec::with_capacity(n_lines);
        for _ in 0..n_lines {
            let _lid = read_i32(buf, &mut pos)?;
            let mode_num = read_u8(buf, &mut pos)?;
            let mode: &'static str = match mode_num {
                0 => "tram",
                1 => "metro",
                2 => "rer",
                3 => "transilien",
                4 => "cable",
                _ => "bus",
            };
            let code_len = read_u16(buf, &mut pos)? as usize;
            let raw_code = read_str(buf, &mut pos, code_len)?;
            let name_len = read_u16(buf, &mut pos)? as usize;
            let _name = read_str(buf, &mut pos, name_len)?;
            let color_len = read_u8(buf, &mut pos)? as usize;
            let raw_color = read_str(buf, &mut pos, color_len)?;

            let code = normalize_fcsa_line_code(&raw_code, mode);
            let color_hex = raw_color.trim().trim_start_matches('#').to_uppercase();
            lines.push(TheoLine {
                code,
                mode,
                color_hex: if color_hex.len() == 6 {
                    color_hex
                } else {
                    "0055C8".to_string()
                },
            });
        }

        let mut stops = Vec::with_capacity(n_stops);
        let mut stop_ids_by_norm_name: HashMap<String, Vec<u16>> = HashMap::with_capacity(n_stops);
        for idx in 0..n_stops {
            let _sid = read_i32(buf, &mut pos)?;
            let _pid = read_i32(buf, &mut pos)?;
            let lat = read_f64(buf, &mut pos)?;
            let lon = read_f64(buf, &mut pos)?;
            let name_len = read_u16(buf, &mut pos)? as usize;
            let name = read_str(buf, &mut pos, name_len)?;
            let norm_name = normalize_stop_name(&name);
            if !norm_name.is_empty() {
                stop_ids_by_norm_name
                    .entry(norm_name.clone())
                    .or_default()
                    .push(idx as u16);
            }
            stops.push(TheoStop {
                name,
                norm_name,
                lat,
                lon,
            });
        }

        let rem = pos % 4;
        if rem != 0 {
            pos += 4 - rem;
        }
        // Sauter transfers (3 x i32 = 12 octets)
        let transfers_bytes = n_transfers.checked_mul(12)?;
        if pos.checked_add(transfers_bytes)? > buf.len() {
            return None;
        }
        pos += transfers_bytes;

        let mut by_trip: HashMap<i32, (u16, Vec<TheoConn>)> = HashMap::new();
        for _ in 0..n_conns {
            let dep_s = read_i32(buf, &mut pos)? as u16;
            let arr_s = read_i32(buf, &mut pos)? as u16;
            let dep_t = read_i32(buf, &mut pos)?;
            let arr_t = read_i32(buf, &mut pos)?;
            let tid = read_i32(buf, &mut pos)?;
            let lid = read_i32(buf, &mut pos)? as u16;
            if (dep_s as usize) >= n_stops || (arr_s as usize) >= n_stops || (lid as usize) >= n_lines {
                continue;
            }
            if matches!(lines[lid as usize].code.as_str(), "15" | "16" | "17" | "18") {
                continue;
            }
            let entry = by_trip.entry(tid).or_insert_with(|| (lid, Vec::new()));
            entry.1.push(TheoConn {
                dep_stop: dep_s,
                arr_stop: arr_s,
                dep_s: dep_t,
                arr_s: arr_t,
            });
        }

        let mut sorted_tids: Vec<i32> = by_trip.keys().copied().collect();
        sorted_tids.sort_unstable();

        let mut trips = Vec::with_capacity(sorted_tids.len());
        let mut trip_conns = Vec::with_capacity(n_conns);
        let mut departures_by_stop: Vec<Vec<(i32, u32, u16)>> = vec![Vec::new(); n_stops];

        for tid in sorted_tids {
            let Some((lid, mut conns)) = by_trip.remove(&tid) else {
                continue;
            };
            if conns.is_empty() {
                continue;
            }
            conns.sort_by_key(|c| c.dep_s);
            let first_dep_s = conns[0].dep_s;
            let last_arr_s = conns.last().map(|c| c.arr_s).unwrap_or(first_dep_s);
            let start = trip_conns.len() as u32;
            let len = conns.len() as u16;
            let trip_idx = trips.len() as u32;

            for (rel_idx, c) in conns.iter().enumerate() {
                departures_by_stop[c.dep_stop as usize].push((c.dep_s, trip_idx, rel_idx as u16));
            }
            trip_conns.extend(conns);
            trips.push(TheoTrip {
                trip_id: tid,
                line_idx: lid,
                first_dep_s,
                last_arr_s,
                start,
                len,
            });
        }

        for list in &mut departures_by_stop {
            list.sort_unstable_by_key(|x| x.0);
        }

        Some(Self {
            lines,
            stops,
            trips,
            trip_conns,
            stop_ids_by_norm_name,
            departures_by_stop,
        })
    }

    fn build_full_stops(&self, trip: &TheoTrip, line_code: &str, overlay: &DisruptionOverlay) -> Vec<LiveStop> {
        let slice = &self.trip_conns[trip.start as usize..(trip.start as usize + trip.len as usize)];
        let mut full = Vec::with_capacity(slice.len() + 1);

        for (i, c) in slice.iter().enumerate() {
            let dep_st = &self.stops[c.dep_stop as usize];
            let dep_str = secs_to_hhmmss(c.dep_s);
            let arr_str = if i == 0 {
                dep_str.clone()
            } else {
                secs_to_hhmmss(slice[i - 1].arr_s)
            };
            full.push(LiveStop {
                id: format!("theo_stop_{}", c.dep_stop),
                stop_area_id: None,
                name: dep_st.name.clone(),
                lat: Some(dep_st.lat),
                lon: Some(dep_st.lon),
                arrival_time: Some(arr_str.clone()),
                departure_time: Some(dep_str.clone()),
                base_arrival_time: Some(arr_str),
                base_departure_time: Some(dep_str),
                skipped_stop: overlay.is_stop_closed(line_code, &dep_st.name),
                deleted_stop: false,
            });
        }

        if let Some(last_c) = slice.last() {
            let arr_st = &self.stops[last_c.arr_stop as usize];
            let arr_str = secs_to_hhmmss(last_c.arr_s);
            full.push(LiveStop {
                id: format!("theo_stop_{}", last_c.arr_stop),
                stop_area_id: None,
                name: arr_st.name.clone(),
                lat: Some(arr_st.lat),
                lon: Some(arr_st.lon),
                arrival_time: Some(arr_str.clone()),
                departure_time: Some(arr_str.clone()),
                base_arrival_time: Some(arr_str.clone()),
                base_departure_time: Some(arr_str),
                skipped_stop: overlay.is_stop_closed(line_code, &arr_st.name),
                deleted_stop: false,
            });
        }

        full
    }

    pub fn active_trains(
        &self,
        now_epoch_ms: u64,
        overlay: &DisruptionOverlay,
    ) -> Vec<(LiveTrainRecord, StoredTimetable)> {
        let now_s = paris_secs_from_epoch_ms(now_epoch_ms);
        let eval_now_s = if now_s < 4 * 3600 {
            now_s + 86_400
        } else {
            now_s
        };
        let shift_back = now_s < 4 * 3600;
        let midnight_ms = paris_midnight_epoch_ms(now_epoch_ms, shift_back);

        let topo = idf_topology();
        let mut out = Vec::with_capacity(1024);

        for trip in &self.trips {
            if eval_now_s < trip.first_dep_s - 30 || eval_now_s > trip.last_arr_s + 30 {
                continue;
            }
            let line = &self.lines[trip.line_idx as usize];
            if overlay.is_line_closed(&line.code) {
                continue;
            }

            // Vérifier si le segment courant du train théorique traverse une coupure travaux
            let slice = &self.trip_conns[trip.start as usize..(trip.start as usize + trip.len as usize)];
            if !slice.is_empty() && !overlay.blocked_segments_for_line(&line.code).is_empty() {
                let current_conn = slice
                    .iter()
                    .find(|c| eval_now_s >= c.dep_s - 30 && eval_now_s <= c.arr_s + 30);
                if let Some(c) = current_conn {
                    let dep_name = &self.stops[c.dep_stop as usize].name;
                    let arr_name = &self.stops[c.arr_stop as usize].name;
                    if let (Some(idx_a), Some(idx_b)) = (
                        topo.stop_index_on_line(&line.code, "", dep_name),
                        topo.stop_index_on_line(&line.code, "", arr_name),
                    ) {
                        if overlay.crosses_blocked_segment(&line.code, idx_a, idx_b) {
                            continue;
                        }
                    }
                    if overlay.is_stop_closed(&line.code, dep_name)
                        && overlay.is_stop_closed(&line.code, arr_name)
                    {
                        continue;
                    }
                }
            }

            let full_stops = self.build_full_stops(trip, &line.code, overlay);
            if full_stops.len() < 2 {
                continue;
            }

            let expires_at_ms = midnight_ms + ((trip.last_arr_s as i64 + 30).max(0) as u64) * 1000;
            if now_epoch_ms >= expires_at_ms {
                continue;
            }

            let origin_name = full_stops.first().map(|s| s.name.clone()).unwrap_or_default();
            let terminus_name = full_stops.last().map(|s| s.name.clone()).unwrap_or_default();
            let dep_time = full_stops.first().and_then(|s| s.departure_time.clone());
            let arr_time = full_stops.last().and_then(|s| s.arrival_time.clone());

            let vj_id = format!("theo_{}", trip.trip_id);
            let full_fp = compute_train_fingerprint(None, &full_stops);
            let ram_stops = compact_window_stops(&full_stops, now_epoch_ms);
            let ram_fp = compute_train_fingerprint(None, &ram_stops);

            let tt = StoredTimetable {
                id: vj_id.clone(),
                live_id: vj_id.clone(),
                line_code: line.code.clone(),
                transport_type: line.mode.to_string(),
                name: Some(line.code.clone()),
                headsign: Some(terminus_name.clone()),
                origin_name: origin_name.clone(),
                terminus_name: terminus_name.clone(),
                expires_at_ms,
                updated_at_ms: now_epoch_ms,
                fingerprint: full_fp,
                stops: full_stops,
            };

            let rec = LiveTrainRecord {
                source: TrainSource::Theoretical,
                id: vj_id.clone(),
                vehicle_journey_id: vj_id,
                line_code: line.code.clone(),
                transport_type: line.mode.to_string(),
                color_hex: line.color_hex.clone(),
                mission_code: None,
                origin_name,
                terminus_name,
                departure_time: dep_time,
                arrival_time: arr_time.clone(),
                theoretical_arrival_time: arr_time,
                expires_at_ms,
                stops: ram_stops,
                created_version: 0,
                updated_version: 0,
                fingerprint: ram_fp,
                last_seen_ms: now_epoch_ms,
                data_source: DataSource::TheoreticalOnly,
                last_live_update: None,
                skipped_stops: Vec::new(),
                interrupted_segments: overlay.blocked_segments_for_line(&line.code),
            };

            out.push((rec, tt));
        }

        out
    }

    pub fn lookup_departures(
        &self,
        stop_name: &str,
        now_epoch_ms: u64,
        covered_line_dirs: &HashSet<(String, String)>,
        overlay: &DisruptionOverlay,
        limit: usize,
    ) -> Vec<Value> {
        let norm = normalize_stop_name(stop_name);
        if norm.is_empty() {
            return Vec::new();
        }
        let Some(stop_ids) = self.stop_ids_by_norm_name.get(&norm) else {
            return Vec::new();
        };

        let now_s = paris_secs_from_epoch_ms(now_epoch_ms);
        let eval_now_s = if now_s < 4 * 3600 {
            now_s + 86_400
        } else {
            now_s
        };
        let min_dep = eval_now_s - 30;
        let max_dep = eval_now_s + 3600;

        let dt = DateTime::from_timestamp_millis(now_epoch_ms as i64)
            .unwrap_or_else(Utc::now)
            .with_timezone(&Paris);
        let mut base_date = dt.date_naive();
        if now_s < 4 * 3600 {
            base_date -= chrono::Duration::days(1);
        }

        let mut candidates: Vec<(i32, u32, u16)> = Vec::new();
        for &sid in stop_ids {
            let list = &self.departures_by_stop[sid as usize];
            let start_pos = list.partition_point(|x| x.0 < min_dep);
            for &(dep_s, trip_idx, rel_idx) in &list[start_pos..] {
                if dep_s > max_dep {
                    break;
                }
                candidates.push((dep_s, trip_idx, rel_idx));
            }
        }
        candidates.sort_unstable_by_key(|x| x.0);

        let mut out = Vec::new();
        let mut seen = HashSet::new();

        for (dep_s, trip_idx, rel_idx) in candidates {
            let trip = &self.trips[trip_idx as usize];
            let line = &self.lines[trip.line_idx as usize];
            let last_conn = &self.trip_conns[(trip.start as usize) + (trip.len as usize) - 1];
            let terminus = &self.stops[last_conn.arr_stop as usize];

            let line_upper = line.code.to_uppercase();
            if overlay.is_line_closed(&line_upper) {
                continue;
            }
            if covered_line_dirs.contains(&(line_upper.clone(), terminus.norm_name.clone())) {
                continue;
            }
            let conn_check = &self.trip_conns[(trip.start as usize) + (rel_idx as usize)];
            if overlay.is_stop_closed(&line_upper, &self.stops[conn_check.dep_stop as usize].name) {
                continue;
            }
            if !seen.insert((line_upper, terminus.norm_name.clone(), dep_s / 60)) {
                continue;
            }

            let conn = &self.trip_conns[(trip.start as usize) + (rel_idx as usize)];
            let sp = &self.stops[conn.dep_stop as usize];

            let day_offset = (dep_s / 86_400) as i64;
            let date = base_date + chrono::Duration::days(day_offset);
            let hhmmss = secs_to_hhmmss(dep_s);
            let navitia_dt = format!(
                "{:04}{:02}{:02}T{}",
                date.year(),
                date.month(),
                date.day(),
                hhmmss
            );
            let commercial_mode = match line.mode {
                "metro" => "Métro",
                "rer" => "RER",
                "tram" => "Tramway",
                "transilien" => "Train",
                "cable" => "Téléphérique",
                _ => "Bus",
            };

            out.push(json!({
                "display_informations": {
                    "direction": terminus.name,
                    "label": line.code,
                    "code": line.code,
                    "color": line.color_hex,
                    "commercial_mode": commercial_mode,
                    "network": "IDFM",
                    "text_color": "FFFFFF",
                    "name": line.code,
                    "headsign": Value::Null,
                },
                "stop_date_time": {
                    "departure_date_time": navitia_dt,
                    "base_departure_date_time": navitia_dt,
                    "stop_point": {
                        "id": format!("theo_stop_{}", conn.dep_stop),
                        "name": sp.name,
                    },
                    "platform": Value::Null,
                    "is_cancelled": false,
                    "realtime_status": "Théorique",
                },
                "stop_point": {
                    "id": format!("theo_stop_{}", conn.dep_stop),
                    "name": sp.name,
                },
                "vehicle_journey_id": format!("theo_{}", trip.trip_id),
            }));

            if out.len() >= limit {
                break;
            }
        }

        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;

    #[test]
    fn test_load_transit_schedule_and_active_trains() {
        let sched = theoretical_schedule().expect("transit_schedule.bin must load");
        assert_eq!(sched.lines.len(), 50);
        assert!(sched.stops.len() > 2000);
        assert!(sched.trips.len() > 15000);

        let noon_ms = Paris
            .with_ymd_and_hms(2026, 12, 20, 12, 0, 0)
            .unwrap()
            .timestamp_millis() as u64;
        let overlay = DisruptionOverlay::default();
        let active = sched.active_trains(noon_ms, &overlay);
        assert!(active.len() > 500, "active={}", active.len());
        assert!(active
            .iter()
            .all(|(r, tt)| r.stops.len() <= 5 && tt.stops.len() >= 2));
        assert!(active
            .iter()
            .all(|(r, _)| !matches!(r.line_code.as_str(), "15" | "16" | "17" | "18")));

        let mut covered = HashSet::new();
        covered.insert(("4".to_string(), normalize_stop_name("Bagneux - Lucie Aubrac")));
        let deps = sched.lookup_departures("Châtelet", noon_ms, &covered, &overlay, 20);
        assert!(!deps.is_empty());
        assert!(deps
            .iter()
            .all(|d| d["stop_date_time"]["realtime_status"] == "Théorique"));
        assert!(!deps.iter().any(|d| {
            d["display_informations"]["label"] == "4"
                && normalize_stop_name(d["display_informations"]["direction"].as_str().unwrap_or(""))
                    == normalize_stop_name("Bagneux - Lucie Aubrac")
        }));

        // Vérifier que les travaux fermant toute une ligne suppriment ses trains et départs théoriques
        let mut closed_overlay = DisruptionOverlay::default();
        closed_overlay.update_from_navitia_disruptions(
            &[json!({
                "id": "closed-m14",
                "status": "active",
                "cause": "travaux",
                "severity": { "effect": "NO_SERVICE" },
                "messages": [{ "text": "Trafic interrompu sur l'ensemble de la ligne pour travaux" }],
                "impacted_objects": [{ "pt_object": { "line": { "code": "14" } } }]
            })],
            idf_topology(),
            noon_ms,
        );
        let active_closed = sched.active_trains(noon_ms, &closed_overlay);
        assert!(active_closed.iter().all(|(r, _)| r.line_code != "14"));
        let deps_closed = sched.lookup_departures("Châtelet", noon_ms, &covered, &closed_overlay, 40);
        assert!(deps_closed
            .iter()
            .all(|d| d["display_informations"]["label"] != "14"));
    }
}
