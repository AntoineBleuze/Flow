use crate::topology::{normalize_stop_name, IdfTopology};
use chrono::Utc;
use chrono_tz::Europe::Paris;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{HashMap, HashSet};

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct BlockedSegment {
    pub from_stop_norm: String,
    pub to_stop_norm: String,
    pub from_idx: Option<usize>,
    pub to_idx: Option<usize>,
    pub reason: String,
}

#[derive(Clone, Debug, Default, Serialize)]
pub struct LineDisruptionState {
    pub line_code: String,
    pub is_line_closed: bool,
    pub closure_reason: Option<String>,
    pub closed_stops: HashSet<String>,
    pub blocked_segments: Vec<BlockedSegment>,
    pub provisional_termini: HashSet<String>,
    pub siri_cancel_counts: HashMap<String, (usize, u64)>,
    pub updated_at_ms: u64,
}

#[derive(Clone, Debug, Default)]
pub struct DisruptionOverlay {
    pub lines: HashMap<String, LineDisruptionState>,
}

fn extract_reason(d: &Value) -> String {
    if let Some(msgs) = d.get("messages").and_then(|v| v.as_array()) {
        for m in msgs {
            if let Some(txt) = m.get("text").and_then(|v| v.as_str()) {
                let clean = txt.trim();
                if !clean.is_empty() {
                    return clean.chars().take(160).collect();
                }
            }
        }
    }
    if let Some(cause) = d.get("cause").and_then(|v| v.as_str()) {
        let clean = cause.trim();
        if !clean.is_empty() {
            return clean.to_string();
        }
    }
    "Perturbation en cours".to_string()
}

fn is_full_line_closure_message(reason: &str) -> bool {
    let low = reason.to_lowercase();
    let needles = [
        "ensemble de la ligne",
        "totalement interrompu",
        "toute la ligne",
        "ligne fermée",
        "ligne fermee",
        "aucun train",
        "aucune circulation",
        "interruption totale",
    ];
    needles.iter().any(|n| low.contains(n))
}

impl DisruptionOverlay {
    pub fn update_from_navitia_disruptions(
        &mut self,
        disruptions: &[Value],
        topo: &IdfTopology,
        now_ms: u64,
    ) {
        self.lines.clear();

        let ref_date_str = chrono::DateTime::from_timestamp_millis(now_ms as i64)
            .unwrap_or_else(Utc::now)
            .with_timezone(&Paris)
            .format("%Y%m%dT%H%M%S")
            .to_string();

        for d in disruptions {
            let status = d.get("status").and_then(|v| v.as_str()).unwrap_or("");
            if status.eq_ignore_ascii_case("past") {
                continue;
            }
            let is_active = if let Some(periods) =
                d.get("application_periods").and_then(|v| v.as_array())
            {
                if periods.is_empty() {
                    status.eq_ignore_ascii_case("active")
                } else {
                    periods.iter().any(|p| {
                        let begin = p.get("begin").and_then(|v| v.as_str());
                        let end = p.get("end").and_then(|v| v.as_str());
                        match (begin, end) {
                            (Some(b), Some(e)) => {
                                ref_date_str.as_str() >= b && ref_date_str.as_str() <= e
                            }
                            (Some(b), None) => ref_date_str.as_str() >= b,
                            (None, Some(e)) => ref_date_str.as_str() <= e,
                            (None, None) => true,
                        }
                    })
                }
            } else {
                status.eq_ignore_ascii_case("active")
            };
            if !is_active {
                continue;
            }

            let severity_effect = d
                .pointer("/severity/effect")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let is_no_service = severity_effect.eq_ignore_ascii_case("NO_SERVICE");

            let reason = extract_reason(d);
            let Some(impacted_objects) = d.get("impacted_objects").and_then(|v| v.as_array()) else {
                continue;
            };

            for obj in impacted_objects {
                let line_raw = obj
                    .pointer("/pt_object/line/code")
                    .or_else(|| obj.pointer("/pt_object/name"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .trim();
                if line_raw.is_empty() {
                    continue;
                }
                let line_code = line_raw.to_uppercase();

                let entry = self
                    .lines
                    .entry(line_code.clone())
                    .or_insert_with(|| LineDisruptionState {
                        line_code: line_code.clone(),
                        ..Default::default()
                    });
                entry.updated_at_ms = now_ms;

                let has_impacted_stops = obj
                    .get("impacted_stops")
                    .and_then(|v| v.as_array())
                    .map(|a| !a.is_empty())
                    .unwrap_or(false);
                let has_impacted_section = obj
                    .get("impacted_section")
                    .filter(|v| v.is_object())
                    .is_some();

                if is_no_service
                    && ((!has_impacted_section && !has_impacted_stops)
                        || is_full_line_closure_message(&reason))
                {
                    entry.is_line_closed = true;
                    if entry.closure_reason.is_none() {
                        entry.closure_reason = Some(reason.clone());
                    }
                }

                if let Some(stops) = obj.get("impacted_stops").and_then(|v| v.as_array()) {
                    for s in stops {
                        let stop_effect = s
                            .get("stop_time_effect")
                            .and_then(|v| v.as_str())
                            .unwrap_or("");
                        let arr_status = s
                            .get("arrival_status")
                            .and_then(|v| v.as_str())
                            .unwrap_or("");
                        let dep_status = s
                            .get("departure_status")
                            .and_then(|v| v.as_str())
                            .unwrap_or("");
                        let explicitly_deleted = stop_effect.eq_ignore_ascii_case("deleted")
                            || arr_status.eq_ignore_ascii_case("deleted")
                            || dep_status.eq_ignore_ascii_case("deleted");
                        if !explicitly_deleted && !is_no_service {
                            continue;
                        }

                        let stop_name = s
                            .pointer("/stop_point/name")
                            .and_then(|v| v.as_str())
                            .unwrap_or("");
                        let stop_id = s
                            .pointer("/stop_point/id")
                            .and_then(|v| v.as_str())
                            .unwrap_or("");

                        let norm = normalize_stop_name(stop_name);
                        if !norm.is_empty() {
                            entry.closed_stops.insert(norm);
                        } else if !stop_id.is_empty() {
                            if let Some(idx) = topo.stop_index_on_line(&line_code, stop_id, "") {
                                if let Some(skel) = topo.line_skeleton(&line_code) {
                                    if let Some(os) = skel.ordered_stops.get(idx) {
                                        entry.closed_stops.insert(os.normalized_name.clone());
                                    }
                                }
                            }
                        }
                    }
                }

                if let Some(sec) = obj.get("impacted_section").filter(|v| v.is_object()) {
                    let from_name = sec
                        .pointer("/from/name")
                        .and_then(|v| v.as_str())
                        .unwrap_or("");
                    let to_name = sec
                        .pointer("/to/name")
                        .and_then(|v| v.as_str())
                        .unwrap_or("");
                    let from_id = sec
                        .pointer("/from/id")
                        .and_then(|v| v.as_str())
                        .unwrap_or("");
                    let to_id = sec
                        .pointer("/to/id")
                        .and_then(|v| v.as_str())
                        .unwrap_or("");

                    let from_stop_norm = normalize_stop_name(from_name);
                    let to_stop_norm = normalize_stop_name(to_name);
                    if !from_stop_norm.is_empty() && !to_stop_norm.is_empty() {
                        let from_idx = topo.stop_index_on_line(&line_code, from_id, from_name);
                        let to_idx = topo.stop_index_on_line(&line_code, to_id, to_name);
                        let seg = BlockedSegment {
                            from_stop_norm,
                            to_stop_norm,
                            from_idx,
                            to_idx,
                            reason: reason.clone(),
                        };
                        if !entry.blocked_segments.contains(&seg) {
                            entry.blocked_segments.push(seg);
                        }
                    }
                }
            }
        }
    }

    pub fn record_siri_stop_cancellation(&mut self, line_code: &str, stop_name: &str, now_ms: u64) {
        let code = line_code.trim().to_uppercase();
        let norm = normalize_stop_name(stop_name);
        if code.is_empty() || norm.is_empty() {
            return;
        }
        let entry = self
            .lines
            .entry(code.clone())
            .or_insert_with(|| LineDisruptionState {
                line_code: code,
                ..Default::default()
            });
        let counter = entry.siri_cancel_counts.entry(norm.clone()).or_insert((0, now_ms));
        if now_ms.saturating_sub(counter.1) > 15 * 60 * 1000 {
            *counter = (1, now_ms);
        } else {
            counter.0 += 1;
            counter.1 = now_ms;
        }
        if counter.0 >= 3 {
            entry.closed_stops.insert(norm);
        }
        entry.updated_at_ms = now_ms;
    }

    pub fn record_provisional_terminus(
        &mut self,
        line_code: &str,
        terminus_name: &str,
        now_ms: u64,
    ) {
        let code = line_code.trim().to_uppercase();
        let norm = normalize_stop_name(terminus_name);
        if code.is_empty() || norm.is_empty() {
            return;
        }
        let entry = self
            .lines
            .entry(code.clone())
            .or_insert_with(|| LineDisruptionState {
                line_code: code,
                ..Default::default()
            });
        entry.provisional_termini.insert(norm);
        entry.updated_at_ms = now_ms;
    }

    pub fn is_line_closed(&self, line_code: &str) -> bool {
        let code = line_code.trim().to_uppercase();
        if code.is_empty() {
            return false;
        }
        self.lines
            .get(&code)
            .map(|st| st.is_line_closed)
            .unwrap_or(false)
    }

    pub fn is_stop_closed(&self, line_code: &str, stop_name: &str) -> bool {
        let code = line_code.trim().to_uppercase();
        let norm = normalize_stop_name(stop_name);
        if code.is_empty() || norm.is_empty() {
            return false;
        }
        self.lines
            .get(&code)
            .map(|st| st.closed_stops.contains(&norm))
            .unwrap_or(false)
    }

    pub fn crosses_blocked_segment(&self, line_code: &str, idx_a: usize, idx_b: usize) -> bool {
        let code = line_code.trim().to_uppercase();
        let Some(st) = self.lines.get(&code) else {
            return false;
        };
        let (lo, hi) = if idx_a <= idx_b {
            (idx_a, idx_b)
        } else {
            (idx_b, idx_a)
        };
        for seg in &st.blocked_segments {
            if let (Some(f), Some(t)) = (seg.from_idx, seg.to_idx) {
                let (seg_lo, seg_hi) = if f <= t { (f, t) } else { (t, f) };
                if lo < hi {
                    if lo < seg_hi && hi > seg_lo {
                        return true;
                    }
                } else if seg_lo <= lo && lo <= seg_hi {
                    return true;
                }
            }
        }
        false
    }

    pub fn blocked_segments_for_line(&self, line_code: &str) -> Vec<BlockedSegment> {
        let code = line_code.trim().to_uppercase();
        self.lines
            .get(&code)
            .map(|st| st.blocked_segments.clone())
            .unwrap_or_default()
    }

    pub fn skipped_stops_for_line(&self, line_code: &str) -> Vec<String> {
        let code = line_code.trim().to_uppercase();
        self.lines
            .get(&code)
            .map(|st| {
                let mut v: Vec<String> = st.closed_stops.iter().cloned().collect();
                v.sort();
                v
            })
            .unwrap_or_default()
    }

    pub fn all_stops_between_are_closed(
        &self,
        line_code: &str,
        idx_a: usize,
        idx_b: usize,
        topo: &IdfTopology,
    ) -> bool {
        let intermediates = topo.intermediate_stops(line_code, idx_a, idx_b);
        if intermediates.is_empty() {
            return false;
        }
        intermediates
            .iter()
            .all(|s| self.is_stop_closed(line_code, &s.name))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::topology::idf_topology;
    use serde_json::json;

    #[test]
    fn test_navitia_disruptions_parsing_and_queries() {
        let topo = idf_topology();
        let mut overlay = DisruptionOverlay::default();

        let disruptions = vec![
            json!({
                "id": "dis-1",
                "status": "active",
                "cause": "travaux",
                "severity": { "effect": "NO_SERVICE" },
                "messages": [{ "text": "Trafic interrompu entre Châtelet et Denfert-Rochereau" }],
                "impacted_objects": [{
                    "pt_object": { "line": { "code": "4" } },
                    "impacted_stops": [
                        { "stop_point": { "name": "Cité" } },
                        { "stop_point": { "name": "Saint-Michel" } }
                    ],
                    "impacted_section": {
                        "from": { "name": "Châtelet" },
                        "to": { "name": "Denfert-Rochereau" }
                    }
                }]
            }),
            json!({
                "id": "dis-inactive",
                "status": "past",
                "impacted_objects": [{
                    "pt_object": { "line": { "code": "1" } },
                    "impacted_stops": [{ "stop_point": { "name": "Bastille" } }]
                }]
            }),
        ];

        overlay.update_from_navitia_disruptions(&disruptions, topo, 1_700_000_000_000);

        assert!(overlay.is_stop_closed("4", "Cité"));
        assert!(overlay.is_stop_closed("4", "Saint-Michel"));
        assert!(!overlay.is_stop_closed("1", "Bastille"));

        let idx_gdn = topo.stop_index_on_line("4", "", "Gare du Nord").unwrap();
        let idx_alesia = topo.stop_index_on_line("4", "", "Alésia").unwrap();
        assert!(overlay.crosses_blocked_segment("4", idx_gdn, idx_alesia));

        let idx_clignancourt = topo
            .stop_index_on_line("4", "", "Porte de Clignancourt")
            .unwrap();
        assert!(!overlay.crosses_blocked_segment("4", idx_clignancourt, idx_gdn));

        let segs = overlay.blocked_segments_for_line("4");
        assert_eq!(segs.len(), 1);
        assert_eq!(segs[0].from_stop_norm, "chatelet");
        assert_eq!(segs[0].to_stop_norm, "denfert rochereau");

        let idx_chatelet = topo.stop_index_on_line("4", "", "Châtelet").unwrap();
        let idx_odeon = topo.stop_index_on_line("4", "", "Odéon").unwrap();
        assert!(overlay.all_stops_between_are_closed("4", idx_chatelet, idx_odeon, topo));
        assert!(!overlay.is_line_closed("4"));
    }

    #[test]
    fn test_full_line_closure_detection() {
        let topo = idf_topology();
        let mut overlay = DisruptionOverlay::default();

        let disruptions = vec![
            json!({
                "id": "dis-full-1",
                "status": "active",
                "cause": "travaux",
                "severity": { "effect": "NO_SERVICE" },
                "messages": [{ "text": "Ligne fermée pour travaux de modernisation" }],
                "impacted_objects": [{
                    "pt_object": { "line": { "code": "14" } }
                }]
            }),
            json!({
                "id": "dis-full-msg",
                "status": "active",
                "cause": "travaux",
                "severity": { "effect": "NO_SERVICE" },
                "messages": [{ "text": "Trafic interrompu sur l'ensemble de la ligne" }],
                "impacted_objects": [{
                    "pt_object": { "line": { "code": "2" } },
                    "impacted_stops": [{ "stop_point": { "name": "Pigalle" } }]
                }]
            }),
            json!({
                "id": "dis-single-stop",
                "status": "active",
                "cause": "travaux",
                "severity": { "effect": "NO_SERVICE" },
                "messages": [{ "text": "Station non desservie pour travaux" }],
                "impacted_objects": [{
                    "pt_object": { "line": { "code": "1" } },
                    "impacted_stops": [{ "stop_point": { "name": "Bastille" } }]
                }]
            }),
        ];

        overlay.update_from_navitia_disruptions(&disruptions, topo, 1_700_000_000_000);
        assert!(overlay.is_line_closed("14"));
        assert!(overlay.is_line_closed("2"));
        assert!(!overlay.is_line_closed("1"));
        assert!(overlay.is_stop_closed("1", "Bastille"));
    }
}
