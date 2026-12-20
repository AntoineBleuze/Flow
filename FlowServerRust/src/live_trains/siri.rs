use crate::live_trains::model::{LiveStop, LiveTrainRecord, LiveTrainsDelta, TrainSource};
use crate::live_trains::validator::{
    clean_stop_label, compute_schedule_bounds, compute_train_fingerprint, iso_to_paris_hhmmss,
    reconstruct_and_validate_stops,
};
use crate::quota::{bucket, PrimBucket};
use crate::topology::{idf_topology, normalize_stop_name};
use crate::{now_ms, AppState, SIRI_ESTIMATED_TIMETABLE_URL, SIRI_STOP_MONITORING_URL};
use serde_json::Value;
use std::sync::Arc;
use std::time::Duration;

fn siri_mode_to_transport_type(modes: &[Value]) -> Option<&'static str> {
    for m in modes {
        let lower = m.as_str().unwrap_or("").to_lowercase();
        if lower.contains("bus") || lower.contains("coach") {
            return None;
        }
        if lower.contains("metro") || lower.contains("subway") {
            return Some("metro");
        }
        if lower.contains("tram") {
            return Some("tram");
        }
        if lower.contains("suburban") || lower.contains("rer") || lower.contains("rapid") {
            return Some("rer");
        }
        if lower.contains("rail") || lower.contains("train") {
            return Some("transilien");
        }
        if lower.contains("funicular") || lower.contains("cable") {
            return Some("cable");
        }
    }
    None
}

fn is_call_cancelled(c: &Value) -> bool {
    c.get("Cancellation")
        .and_then(|v| v.as_bool())
        .unwrap_or(false)
        || c.get("ArrivalStatus")
            .and_then(|v| v.as_str())
            .map(|s| s.eq_ignore_ascii_case("cancelled"))
            .unwrap_or(false)
        || c.get("DepartureStatus")
            .and_then(|v| v.as_str())
            .map(|s| s.eq_ignore_ascii_case("cancelled"))
            .unwrap_or(false)
}

struct ParsedSiriJourney {
    vj_id: String,
    line_code: String,
    t_type: &'static str,
    terminus_name: String,
    mission_code: Option<String>,
    stops: Vec<LiveStop>,
}

pub async fn refresh_siri_global(state: Arc<AppState>) {
    let qb = bucket(PrimBucket::SiriGlobal);
    let req_ms = now_ms();
    if let Err(err) = qb.try_acquire(req_ms) {
        state.log("WARN", &format!("⚠️ [SIRI Global] {}", err)).await;
        return;
    }

    let res = state
        .http
        .get(SIRI_ESTIMATED_TIMETABLE_URL)
        .header("apiKey", &state.api_key)
        .timeout(Duration::from_secs(15))
        .send()
        .await;

    let raw: Value = match res {
        Ok(resp) => {
            let resp_ms = now_ms();
            qb.record_headers(resp.headers(), resp_ms);
            let status = resp.status();
            if status.is_success() {
                match resp.json::<Value>().await {
                    Ok(v) => {
                        qb.record_success();
                        v
                    }
                    Err(e) => {
                        qb.record_failure(500, resp_ms);
                        state
                            .log("WARN", &format!("⚠️ [SIRI Global] JSON error: {}", e))
                            .await;
                        return;
                    }
                }
            } else {
                qb.record_failure(status.as_u16(), resp_ms);
                state
                    .log("WARN", &format!("⚠️ [SIRI Global] HTTP {}", status))
                    .await;
                return;
            }
        }
        Err(e) => {
            qb.record_failure(0, now_ms());
            state
                .log("WARN", &format!("⚠️ [SIRI Global] Request error: {}", e))
                .await;
            return;
        }
    };

    let Some(deliveries) = raw
        .pointer("/Siri/ServiceDelivery/EstimatedTimetableDelivery")
        .and_then(|v| v.as_array())
    else {
        return;
    };

    let now = now_ms();
    let topo = idf_topology();
    let mut candidates: Vec<ParsedSiriJourney> = Vec::new();
    let mut detected_cancellations: Vec<(String, String)> = Vec::new();
    let mut detected_provisional_termini: Vec<(String, String)> = Vec::new();

    for deliv in deliveries {
        let Some(frames) = deliv
            .get("EstimatedJourneyVersionFrame")
            .and_then(|v| v.as_array())
        else {
            continue;
        };
        for frame in frames {
            let Some(journeys) = frame
                .get("EstimatedVehicleJourney")
                .and_then(|v| v.as_array())
            else {
                continue;
            };
            for evj in journeys {
                let modes = evj
                    .get("VehicleMode")
                    .and_then(|v| v.as_array())
                    .map(|a| a.as_slice())
                    .unwrap_or(&[]);
                let Some(raw_type) = siri_mode_to_transport_type(modes) else {
                    continue;
                };
                let line_code = evj
                    .pointer("/PublishedLineName/value")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .trim()
                    .to_string();
                if line_code.is_empty() || matches!(line_code.as_str(), "15" | "16" | "17" | "18") {
                    continue;
                }
                let t_type = if raw_type == "transilien"
                    && matches!(line_code.as_str(), "A" | "B" | "C" | "D" | "E")
                {
                    "rer"
                } else {
                    raw_type
                };
                let Some(vj_id) = evj
                    .pointer("/DatedVehicleJourneyRef/value")
                    .and_then(|v| v.as_str())
                else {
                    continue;
                };
                let Some(calls) = evj
                    .pointer("/EstimatedCalls/EstimatedCall")
                    .and_then(|v| v.as_array())
                else {
                    continue;
                };
                if calls.len() < 2 {
                    continue;
                }

                let mut stops = Vec::with_capacity(calls.len());
                let mut last_active_name: Option<String> = None;
                let mut saw_cancelled_after_active = false;

                for c in calls {
                    let sp_id = c
                        .pointer("/StopPointRef/value")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    let sp_name = c
                        .get("StopPointName")
                        .and_then(|v| v.as_array())
                        .and_then(|a| a.first())
                        .and_then(|x| x.get("value"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    if sp_name.is_empty() {
                        continue;
                    }
                    let base_arr =
                        iso_to_paris_hhmmss(c.get("AimedArrivalTime").and_then(|v| v.as_str()));
                    let base_dep =
                        iso_to_paris_hhmmss(c.get("AimedDepartureTime").and_then(|v| v.as_str()));
                    let rt_arr =
                        iso_to_paris_hhmmss(c.get("ExpectedArrivalTime").and_then(|v| v.as_str()))
                            .or_else(|| base_arr.clone());
                    let rt_dep = iso_to_paris_hhmmss(
                        c.get("ExpectedDepartureTime").and_then(|v| v.as_str()),
                    )
                    .or_else(|| base_dep.clone());
                    let cancelled = is_call_cancelled(c);
                    let cleaned = clean_stop_label(&sp_name);
                    if cancelled {
                        detected_cancellations.push((line_code.clone(), cleaned.clone()));
                        if last_active_name.is_some() {
                            saw_cancelled_after_active = true;
                        }
                    } else {
                        last_active_name = Some(cleaned);
                        saw_cancelled_after_active = false;
                    }

                    stops.push(LiveStop {
                        id: sp_id,
                        stop_area_id: None,
                        name: sp_name,
                        lat: None,
                        lon: None,
                        arrival_time: rt_arr,
                        departure_time: rt_dep,
                        base_arrival_time: base_arr,
                        base_departure_time: base_dep,
                        skipped_stop: false,
                        deleted_stop: cancelled,
                    });
                }

                if saw_cancelled_after_active {
                    if let Some(term) = last_active_name {
                        detected_provisional_termini.push((line_code.clone(), term));
                    }
                }

                let terminus_name = clean_stop_label(
                    evj.get("DestinationName")
                        .and_then(|v| v.as_array())
                        .and_then(|a| a.first())
                        .and_then(|x| x.get("value"))
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                        .unwrap_or_else(|| {
                            stops.last().map(|s| s.name.as_str()).unwrap_or("")
                        }),
                );
                let mission_code = evj
                    .get("JourneyNote")
                    .and_then(|v| v.as_array())
                    .and_then(|a| a.first())
                    .and_then(|x| x.get("value"))
                    .and_then(|v| v.as_str())
                    .filter(|s| s.len() == 4)
                    .map(|s| s.to_string());

                candidates.push(ParsedSiriJourney {
                    vj_id: vj_id.to_string(),
                    line_code,
                    t_type,
                    terminus_name,
                    mission_code,
                    stops,
                });
            }
        }
    }

    if !detected_cancellations.is_empty() || !detected_provisional_termini.is_empty() {
        let mut disruptions = state.disruptions.write().await;
        for (line_code, stop_name) in detected_cancellations {
            disruptions.record_siri_stop_cancellation(&line_code, &stop_name, now);
        }
        for (line_code, term_name) in detected_provisional_termini {
            disruptions.record_provisional_terminus(&line_code, &term_name, now);
        }
    }

    let overlay = state.disruptions.read().await.clone();
    let mut valid_trains: Vec<LiveTrainRecord> = Vec::new();
    let mut rejected_invalid = 0usize;

    for cand in candidates {
        let Some((stops, data_source, skipped_stops, interrupted_segments)) =
            reconstruct_and_validate_stops(cand.stops, &cand.line_code, cand.t_type, topo, &overlay)
        else {
            rejected_invalid += 1;
            continue;
        };
        let Some(bounds) = compute_schedule_bounds(&stops, now) else {
            continue;
        };
        if bounds.eval_now_s < bounds.first_s - 30 || now >= bounds.expires_at_ms {
            continue;
        }

        let origin_name = stops.first().map(|s| s.name.clone()).unwrap_or_default();
        let terminus_name = if cand.terminus_name.is_empty() {
            stops.last().map(|s| s.name.clone()).unwrap_or_default()
        } else {
            cand.terminus_name
        };
        let color_hex = topo
            .line_color_hex(&cand.line_code, cand.t_type)
            .unwrap_or("0055C8")
            .to_string();
        let fingerprint = compute_train_fingerprint(cand.mission_code.as_deref(), &stops);

        valid_trains.push(LiveTrainRecord {
            source: TrainSource::SiriGlobal,
            id: format!("live_{}", cand.vj_id),
            vehicle_journey_id: cand.vj_id,
            line_code: cand.line_code,
            transport_type: cand.t_type.to_string(),
            color_hex,
            mission_code: cand.mission_code,
            origin_name,
            terminus_name,
            departure_time: bounds.departure_time,
            arrival_time: bounds.arrival_time,
            theoretical_arrival_time: bounds.theoretical_arrival_time,
            expires_at_ms: bounds.expires_at_ms,
            stops,
            created_version: 0,
            updated_version: 0,
            fingerprint,
            last_seen_ms: now,
            data_source,
            last_live_update: Some(now),
            skipped_stops,
            interrupted_segments,
        });
    }

    let accepted_count = valid_trains.len();
    let delta = {
        let mut reg = state.live_trains.write().await;
        reg.reconcile_source_with_overlay(TrainSource::SiriGlobal, valid_trains, now, topo, &overlay)
    };

    state
        .log(
            "INFO",
            &format!(
                "🚆 [SIRI Global] {} valides, {} rejetés (+{} / ~{} / -{})",
                accepted_count,
                rejected_invalid,
                delta.added.len(),
                delta.updated.len(),
                delta.removed.len()
            ),
        )
        .await;

    if !delta.is_empty() {
        let _ = state.live_trains_tx.send(delta.to_ws_payload());
    }
}

/// Interroge l'API SIRI Lite StopMonitoring unitaire (1 000 000 req/j) pour un point d'arrêt.
fn to_siri_monitoring_ref(raw: &str) -> String {
    let trimmed = raw.trim();
    let stripped = trimmed
        .strip_prefix("stop_point:")
        .or_else(|| trimmed.strip_prefix("stop_area:"))
        .unwrap_or(trimmed);
    if stripped.starts_with("STIF:") {
        return stripped.to_string();
    }
    let is_area = trimmed.to_ascii_lowercase().contains("stop_area")
        || trimmed.to_ascii_lowercase().contains("stoparea");
    if let Some(num) = stripped
        .rsplit(':')
        .find(|p| !p.is_empty() && p.chars().all(|c| c.is_ascii_digit()))
    {
        if is_area {
            format!("STIF:StopArea:SP:{}:", num)
        } else {
            format!("STIF:StopPoint:Q:{}:", num)
        }
    } else {
        stripped.to_string()
    }
}

pub async fn fetch_siri_unitary_stop(
    state: &Arc<AppState>,
    monitoring_ref: &str,
) -> Result<Vec<Value>, String> {
    let qb = bucket(PrimBucket::SiriUnitary);
    let req_ms = now_ms();
    qb.try_acquire(req_ms)?;
    let siri_ref = to_siri_monitoring_ref(monitoring_ref);

    let resp = state
        .http
        .get(SIRI_STOP_MONITORING_URL)
        .query(&[("MonitoringRef", siri_ref.as_str())])
        .header("apiKey", &state.api_key)
        .timeout(Duration::from_secs(10))
        .send()
        .await
        .map_err(|e| {
            qb.record_failure(0, now_ms());
            format!("SIRI unitary request error: {}", e)
        })?;

    let resp_ms = now_ms();
    qb.record_headers(resp.headers(), resp_ms);
    let status = resp.status();
    if !status.is_success() {
        qb.record_failure(status.as_u16(), resp_ms);
        return Err(format!("SIRI unitary HTTP {}", status));
    }

    let raw: Value = resp.json::<Value>().await.map_err(|e| {
        qb.record_failure(500, resp_ms);
        format!("SIRI unitary JSON error: {}", e)
    })?;
    qb.record_success();

    let mut visits = Vec::new();
    if let Some(deliveries) = raw
        .pointer("/Siri/ServiceDelivery/StopMonitoringDelivery")
        .and_then(|v| v.as_array())
    {
        for d in deliveries {
            if let Some(arr) = d.get("MonitoredStopVisit").and_then(|v| v.as_array()) {
                visits.extend(arr.iter().cloned());
            }
        }
    }
    Ok(visits)
}

/// Rafraîchit les arrêts clés métro/tram via SIRI StopMonitoring unitaire :
/// détecte les suppressions d'arrêts, véhicules à quai et actualise les horaires temps réel.
pub async fn refresh_siri_unitary_key_stops(state: Arc<AppState>) {
    let key_stops = idf_topology().key_polling_stops();
    if key_stops.is_empty() {
        return;
    }

    let now = now_ms();
    let mut cancellations: Vec<(String, String)> = Vec::new();
    let mut stop_updates: Vec<(String, String, Option<String>, Option<String>, bool)> = Vec::new();

    for chunk in key_stops.chunks(8) {
        let futs = chunk.iter().map(|(line_code, monitoring_ref)| {
            let st = Arc::clone(&state);
            let lc = line_code.clone();
            let mr = monitoring_ref.clone();
            async move { (lc, fetch_siri_unitary_stop(&st, &mr).await) }
        });
        let results = futures_util::future::join_all(futs).await;

        for (line_code, res) in results {
            let Ok(visits) = res else {
                continue;
            };
            for visit in visits {
                let Some(mvj) = visit.get("MonitoredVehicleJourney") else {
                    continue;
                };
                let Some(call) = mvj.get("MonitoredCall") else {
                    continue;
                };
                let sp_name = call
                    .get("StopPointName")
                    .and_then(|v| v.as_array())
                    .and_then(|a| a.first())
                    .and_then(|x| x.get("value"))
                    .and_then(|v| v.as_str())
                    .map(clean_stop_label)
                    .unwrap_or_default();
                if sp_name.is_empty() {
                    continue;
                }
                let cancelled = is_call_cancelled(call);
                if cancelled {
                    cancellations.push((line_code.clone(), sp_name.clone()));
                }
                let vj_id = mvj
                    .pointer("/FramedVehicleJourneyRef/DatedVehicleJourneyRef")
                    .and_then(|v| v.as_str())
                    .or_else(|| {
                        mvj.pointer("/DatedVehicleJourneyRef/value")
                            .and_then(|v| v.as_str())
                    });
                if let Some(vj) = vj_id {
                    let rt_arr = iso_to_paris_hhmmss(
                        call.get("ExpectedArrivalTime").and_then(|v| v.as_str()),
                    );
                    let rt_dep = iso_to_paris_hhmmss(
                        call.get("ExpectedDepartureTime").and_then(|v| v.as_str()),
                    );
                    stop_updates.push((vj.to_string(), sp_name, rt_arr, rt_dep, cancelled));
                }
            }
        }
    }

    if !cancellations.is_empty() {
        let mut disruptions = state.disruptions.write().await;
        for (line_code, stop_name) in cancellations {
            disruptions.record_siri_stop_cancellation(&line_code, &stop_name, now);
        }
    }

    if stop_updates.is_empty() {
        return;
    }

    let mut updated_json: Vec<Value> = Vec::new();
    let (epoch, base_version, new_version);
    {
        let mut reg = state.live_trains.write().await;
        base_version = reg.version;

        for (vj_id, sp_name, rt_arr, rt_dep, cancelled) in stop_updates {
            let live_id = format!("live_{}", vj_id);
            let next_ver = reg.version + 1;
            let sp_norm = normalize_stop_name(&sp_name);
            let mut changed = false;
            let mut json_val = None;

            if let Some(rec) = reg.trains.get_mut(&live_id) {
                if let Some(st) = rec
                    .stops
                    .iter_mut()
                    .find(|s| normalize_stop_name(&s.name) == sp_norm)
                {
                    if let Some(arr) = rt_arr {
                        if st.arrival_time.as_deref() != Some(arr.as_str()) {
                            st.arrival_time = Some(arr);
                            changed = true;
                        }
                    }
                    if let Some(dep) = rt_dep {
                        if st.departure_time.as_deref() != Some(dep.as_str()) {
                            st.departure_time = Some(dep);
                            changed = true;
                        }
                    }
                    if cancelled && !st.deleted_stop {
                        st.deleted_stop = true;
                        changed = true;
                    }
                }
                rec.last_seen_ms = now;
                rec.last_live_update = Some(now);
                if changed {
                    let new_fp = compute_train_fingerprint(rec.mission_code.as_deref(), &rec.stops);
                    if new_fp != rec.fingerprint {
                        rec.fingerprint = new_fp;
                        if let Some(bounds) = compute_schedule_bounds(&rec.stops, now) {
                            rec.departure_time = bounds.departure_time;
                            rec.arrival_time = bounds.arrival_time;
                            rec.theoretical_arrival_time = bounds.theoretical_arrival_time;
                            rec.expires_at_ms = bounds.expires_at_ms;
                        }
                        rec.updated_version = next_ver;
                        json_val = Some(rec.to_client_json());
                    }
                }
            }
            if let Some(v) = json_val {
                reg.version = next_ver;
                updated_json.push(v);
            }
        }

        epoch = reg.epoch.clone();
        new_version = reg.version;
    }

    if !updated_json.is_empty() {
        let delta = LiveTrainsDelta {
            epoch,
            base_version,
            version: new_version,
            updated_at: now,
            added: Vec::new(),
            updated: updated_json,
            removed: Vec::new(),
        };
        let _ = state.live_trains_tx.send(delta.to_ws_payload());
    }
}
