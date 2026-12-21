use crate::live_trains::model::LiveTrainRecord;
use serde::Serialize;
use serde_json::{json, Value};
use std::collections::BTreeMap;

#[derive(Clone, Debug, Serialize)]
pub struct PropagatedStop {
    pub name: String,
    pub base_eta: Option<String>,
    pub real_eta: Option<String>,
    pub predicted_eta: Option<String>,
    pub observed_delay_secs: Option<i32>,
    pub predicted_delay_secs: i32,
    pub is_projected: bool,
}

#[derive(Clone, Debug, Serialize)]
pub struct TrainDelayPrediction {
    pub id: String,
    pub line_code: String,
    pub mission_code: String,
    pub origin_name: String,
    pub terminus_name: String,
    pub transport_type: String,
    pub current_delay_secs: i32,
    pub delay_trend: String, // "worsening" | "recovering" | "stable"
    pub confidence: f32,
    pub observations_count: usize,
    pub predicted_terminus_delay_secs: i32,
    pub predicted_terminus_eta: Option<String>,
    pub propagated_stops: Vec<PropagatedStop>,
}

#[derive(Clone, Debug, Serialize)]
pub struct LineDelaySummary {
    pub line_code: String,
    pub active_trains: usize,
    pub delayed_trains: usize,
    pub avg_delay_secs: i32,
    pub max_delay_secs: i32,
    pub trend: String,
    pub worst_terminus: String,
}

fn parse_hhmmss(s: &str) -> Option<i32> {
    let t = s.trim();
    if t.len() < 4 {
        return None;
    }
    let clean: String = t.chars().filter(|c| c.is_ascii_digit()).collect();
    if clean.len() < 4 {
        return None;
    }
    let h: i32 = clean[0..2].parse().ok()?;
    let m: i32 = clean[2..4].parse().ok()?;
    let sec: i32 = if clean.len() >= 6 {
        clean[4..6].parse().ok()?
    } else {
        0
    };
    Some(h * 3600 + m * 60 + sec)
}

fn fmt_hhmmss(secs: i32) -> String {
    let w = ((secs % 86400) + 86400) % 86400;
    let h = w / 3600;
    let m = (w % 3600) / 60;
    let s = w % 60;
    format!("{:02}{:02}{:02}", h, m, s)
}

fn diff_wrap(actual: i32, base: i32) -> i32 {
    let mut d = actual - base;
    if d > 43200 {
        d -= 86400;
    } else if d < -43200 {
        d += 86400;
    }
    d
}

pub fn build_delay_predictions(trains: &[LiveTrainRecord], line_filter: Option<&str>) -> Value {
    let filter_upper = line_filter.map(|s| s.trim().to_ascii_uppercase());
    let mut predictions: Vec<TrainDelayPrediction> = Vec::new();
    let mut line_buckets: BTreeMap<String, Vec<(i32, String, &str)>> = BTreeMap::new();

    for t in trains {
        if let Some(ref flt) = filter_upper {
            if !flt.is_empty() && t.line_code.to_ascii_uppercase() != *flt {
                continue;
            }
        }
        if t.stops.is_empty() {
            continue;
        }

        // 1. Collecte des observations de retard (réel - théorique)
        let mut obs: Vec<(usize, i32)> = Vec::new();
        for (idx, st) in t.stops.iter().enumerate() {
            let real_opt = st
                .arrival_time
                .as_deref()
                .or(st.departure_time.as_deref())
                .and_then(parse_hhmmss);
            let base_opt = st
                .base_arrival_time
                .as_deref()
                .or(st.base_departure_time.as_deref())
                .and_then(parse_hhmmss);
            if let (Some(r), Some(b)) = (real_opt, base_opt) {
                let d = diff_wrap(r, b);
                // Ignore les écarts aberrants (> 3h)
                if d.abs() < 10_800 {
                    obs.push((idx, d));
                }
            }
        }

        let current_delay_secs = obs.last().map(|&(_, d)| d).unwrap_or(0);

        // 2. Tendance (pente entre le début et la fin des observations)
        let delay_trend = if obs.len() >= 2 {
            let delta = obs.last().unwrap().1 - obs.first().unwrap().1;
            if delta >= 45 {
                "worsening".to_string()
            } else if delta <= -45 {
                "recovering".to_string()
            } else {
                "stable".to_string()
            }
        } else {
            "stable".to_string()
        };

        // 3. Facteur de propagation par arrêt restant :
        //    - si le retard s'aggrave -> propagation pleine (1.0) + légère dérive plafonnée
        //    - si le retard se résorbe -> amortissement réaliste (0.90 par arrêt)
        //    - si stable -> légère absorption naturelle (0.96 par arrêt)
        let damping = match delay_trend.as_str() {
            "worsening" => 1.0_f64,
            "recovering" => 0.90_f64,
            _ => 0.96_f64,
        };

        let last_obs_idx = obs.last().map(|&(i, _)| i).unwrap_or(0);
        let mut propagated_stops: Vec<PropagatedStop> = Vec::with_capacity(t.stops.len());

        for (idx, st) in t.stops.iter().enumerate() {
            let real_str = st.arrival_time.clone().or_else(|| st.departure_time.clone());
            let base_str = st
                .base_arrival_time
                .clone()
                .or_else(|| st.base_departure_time.clone());
            let real_s = real_str.as_deref().and_then(parse_hhmmss);
            let base_s = base_str.as_deref().and_then(parse_hhmmss);

            let observed = match (real_s, base_s) {
                (Some(r), Some(b)) => {
                    let d = diff_wrap(r, b);
                    if d.abs() < 10_800 { Some(d) } else { None }
                }
                _ => None,
            };

            let (pred_delay, is_projected) = if let Some(d) = observed {
                (d, false)
            } else if idx > last_obs_idx && current_delay_secs != 0 {
                let steps = (idx - last_obs_idx) as i32;
                let projected = (current_delay_secs as f64 * damping.powi(steps)).round() as i32;
                (projected, true)
            } else {
                (current_delay_secs, idx > last_obs_idx)
            };

            let pred_eta = base_s
                .map(|b| fmt_hhmmss(b + pred_delay))
                .or_else(|| real_str.clone());

            propagated_stops.push(PropagatedStop {
                name: st.name.clone(),
                base_eta: base_str,
                real_eta: real_str,
                predicted_eta: pred_eta,
                observed_delay_secs: observed,
                predicted_delay_secs: pred_delay,
                is_projected,
            });
        }

        let predicted_terminus_delay_secs = propagated_stops
            .last()
            .map(|s| s.predicted_delay_secs)
            .unwrap_or(current_delay_secs);
        let predicted_terminus_eta = propagated_stops
            .last()
            .and_then(|s| s.predicted_eta.clone());

        let confidence = match obs.len() {
            0 => 0.45,
            1..=2 => 0.72,
            3..=5 => 0.85,
            _ => 0.94,
        };

        line_buckets
            .entry(t.line_code.clone())
            .or_default()
            .push((current_delay_secs, t.terminus_name.clone(), match delay_trend.as_str() {
                "worsening" => "worsening",
                "recovering" => "recovering",
                _ => "stable",
            }));

        predictions.push(TrainDelayPrediction {
            id: t.id.clone(),
            line_code: t.line_code.clone(),
            mission_code: t.mission_code.clone().unwrap_or_default(),
            origin_name: t.origin_name.clone(),
            terminus_name: t.terminus_name.clone(),
            transport_type: t.transport_type.clone(),
            current_delay_secs,
            delay_trend,
            confidence,
            observations_count: obs.len(),
            predicted_terminus_delay_secs,
            predicted_terminus_eta,
            propagated_stops,
        });
    }

    // Trie les trains par retard actuel décroissant (les plus en retard en premier)
    predictions.sort_by(|a, b| b.current_delay_secs.cmp(&a.current_delay_secs));

    // Synthèse par ligne
    let mut lines: Vec<LineDelaySummary> = Vec::with_capacity(line_buckets.len());
    for (line_code, entries) in line_buckets {
        let count = entries.len();
        let delayed = entries.iter().filter(|(d, _, _)| *d >= 60).count();
        let sum: i64 = entries.iter().map(|(d, _, _)| *d as i64).sum();
        let avg = if count > 0 { (sum / count as i64) as i32 } else { 0 };
        let (max_d, worst_term) = entries
            .iter()
            .max_by_key(|(d, _, _)| *d)
            .map(|(d, term, _)| (*d, term.clone()))
            .unwrap_or((0, String::new()));
        let worsening = entries.iter().filter(|(_, _, tr)| *tr == "worsening").count();
        let recovering = entries.iter().filter(|(_, _, tr)| *tr == "recovering").count();
        let trend = if worsening > recovering && worsening > 0 {
            "worsening"
        } else if recovering > worsening && recovering > 0 {
            "recovering"
        } else {
            "stable"
        };
        lines.push(LineDelaySummary {
            line_code,
            active_trains: count,
            delayed_trains: delayed,
            avg_delay_secs: avg,
            max_delay_secs: max_d,
            trend: trend.to_string(),
            worst_terminus: worst_term,
        });
    }
    lines.sort_by(|a, b| b.max_delay_secs.cmp(&a.max_delay_secs));

    json!({
        "engine": "deterministic_delay_propagation_v1",
        "trains_count": predictions.len(),
        "lines_count": lines.len(),
        "lines": lines,
        "trains": predictions.into_iter().take(200).collect::<Vec<_>>()
    })
}
