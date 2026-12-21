use crate::disruptions::DisruptionOverlay;
use crate::live_trains::model::{DataSource, LiveStop, LiveTrainRecord, LiveTrainsDelta, TrainSource};
use crate::live_trains::timetable_cache::StoredTimetable;
use crate::live_trains::validator::{
    clean_stop_label, compact_window_stops, compute_schedule_bounds, compute_train_fingerprint,
    hhmmss_to_secs, iso_to_paris_hhmmss, merge_past_and_future_stops, paris_secs_from_epoch_ms,
    prefix_previous_branch_stop_if_approaching, reconstruct_and_validate_stops_with_hint,
    secs_to_hhmmss,
};
use crate::quota::{bucket, PrimBucket};
use crate::topology::{extract_numeric_stop_id, idf_topology, normalize_stop_name, IdfTopology};
use crate::{now_ms, AppState, SIRI_ESTIMATED_TIMETABLE_URL, SIRI_STOP_MONITORING_URL};
use chrono_tz::Europe::Paris;
use serde_json::{json, Value};
use std::collections::HashSet;
use std::sync::Arc;
use std::time::Duration;

fn extract_siri_text(val: Option<&Value>) -> Option<String> {
    let v = val?;
    if let Some(s) = v.as_str() {
        let t = s.trim();
        if !t.is_empty() {
            return Some(t.to_string());
        }
    }
    if let Some(s) = v.get("value").and_then(|x| x.as_str()) {
        let t = s.trim();
        if !t.is_empty() {
            return Some(t.to_string());
        }
    }
    if let Some(arr) = v.as_array() {
        for item in arr {
            if let Some(s) = item.get("value").and_then(|x| x.as_str()).or_else(|| item.as_str()) {
                let t = s.trim();
                if !t.is_empty() {
                    return Some(t.to_string());
                }
            }
        }
    }
    None
}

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

/// Convertit un identifiant Navitia (`stop_area:IDFM:71264`, `stop_point:IDFM:462952`) ou brut
/// en `MonitoringRef` SIRI Lite (`STIF:StopArea:SP:...:` ou `STIF:StopPoint:Q:...:`).
pub fn to_siri_monitoring_ref(stop_id: &str) -> Option<String> {
    let trimmed = stop_id.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed.starts_with("STIF:") {
        return Some(if trimmed.ends_with(':') {
            trimmed.to_string()
        } else {
            format!("{}:", trimmed)
        });
    }
    let num_id = extract_numeric_stop_id(trimmed)?;
    if trimmed.contains("stop_area") || trimmed.contains("monomodalStopPlace") {
        Some(format!("STIF:StopArea:SP:{}:", num_id))
    } else {
        Some(format!("STIF:StopPoint:Q:{}:", num_id))
    }
}

fn iso_to_navitia_paris(iso: Option<&str>) -> Option<String> {
    let s = iso?.trim();
    if s.is_empty() {
        return None;
    }
    if let Ok(dt) = chrono::DateTime::parse_from_rfc3339(s) {
        return Some(dt.with_timezone(&Paris).format("%Y%m%dT%H%M%S").to_string());
    }
    None
}

fn first_non_empty_str<'a>(obj: &'a Value, keys: &[&str]) -> Option<&'a str> {
    for k in keys {
        if let Some(s) = obj.get(*k).and_then(|v| v.as_str()) {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                return Some(trimmed);
            }
        }
    }
    None
}

/// Convertit des `MonitoredStopVisit` SIRI Lite bruts au format `Departure` Navitia
/// attendu par `dedup_and_sort_departures`, `build_subscription_payload` et l'app iOS.
pub fn siri_visits_to_navitia_departures(
    visits: &[Value],
    fallback_stop_id: &str,
    topo: &IdfTopology,
) -> Vec<Value> {
    let mut out = Vec::with_capacity(visits.len());

    for visit in visits {
        let Some(mvj) = visit.get("MonitoredVehicleJourney") else {
            continue;
        };
        let Some(call) = mvj.get("MonitoredCall") else {
            continue;
        };

        let line_ref = extract_siri_text(mvj.get("LineRef")).unwrap_or_default();
        let pub_line = extract_siri_text(mvj.get("PublishedLineName"));
        let ref_lookup = topo.lookup_line_by_ref(&line_ref);

        let line_code = ref_lookup
            .map(|(c, _)| c.to_string())
            .or(pub_line)
            .or_else(|| {
                line_ref
                    .split([':', '.'])
                    .find(|p| p.starts_with('C') && p.len() == 6)
                    .map(|s| s.to_string())
            })
            .unwrap_or_default();
        if line_code.is_empty() {
            continue;
        }

        let modes = mvj
            .get("VehicleMode")
            .and_then(|v| v.as_array())
            .map(|a| a.as_slice())
            .unwrap_or(&[]);
        let t_type = ref_lookup
            .map(|(_, m)| m)
            .or_else(|| siri_mode_to_transport_type(modes))
            .unwrap_or("bus");

        let commercial_mode = match t_type {
            "metro" => "Métro",
            "rer" => "RER",
            "tram" => "Tramway",
            "transilien" => "Train",
            "cable" => "Téléphérique",
            _ => "Bus",
        };
        let color_hex = topo.line_color_hex(&line_code, t_type).unwrap_or("0055C8");
        let direction = extract_siri_text(mvj.get("DestinationName"))
            .or_else(|| extract_siri_text(mvj.get("DirectionName")))
            .map(|s| clean_stop_label(&s))
            .unwrap_or_else(|| line_code.clone());
        let headsign = extract_siri_text(mvj.get("JourneyNote"))
            .or_else(|| extract_siri_text(mvj.get("VehicleJourneyName")));

        let expected_iso = first_non_empty_str(
            call,
            &[
                "ExpectedDepartureTime",
                "ExpectedArrivalTime",
                "AimedDepartureTime",
                "AimedArrivalTime",
            ],
        );
        let Some(dep_navitia) = iso_to_navitia_paris(expected_iso) else {
            continue;
        };

        let aimed_iso = first_non_empty_str(call, &["AimedDepartureTime", "AimedArrivalTime"]);
        let base_navitia = iso_to_navitia_paris(aimed_iso).unwrap_or_else(|| dep_navitia.clone());

        let sp_ref = extract_siri_text(call.get("StopPointRef"))
            .or_else(|| extract_siri_text(visit.get("MonitoringRef")))
            .unwrap_or_else(|| fallback_stop_id.to_string());
        let sp_name = extract_siri_text(call.get("StopPointName"))
            .map(|s| clean_stop_label(&s))
            .or_else(|| topo.stop_name_by_id(&sp_ref).map(|s| s.to_string()))
            .unwrap_or_default();

        let platform = extract_siri_text(call.get("ArrivalPlatformName"))
            .or_else(|| extract_siri_text(call.get("DeparturePlatformName")));
        let cancelled = is_call_cancelled(call);
        let vj_id = mvj
            .pointer("/FramedVehicleJourneyRef/DatedVehicleJourneyRef")
            .and_then(|v| v.as_str())
            .or_else(|| mvj.pointer("/DatedVehicleJourneyRef/value").and_then(|v| v.as_str()))
            .map(|s| s.to_string());

        let mut dep_obj = json!({
            "display_informations": {
                "direction": direction,
                "label": line_code,
                "code": line_code,
                "color": color_hex,
                "commercial_mode": commercial_mode,
                "network": "IDFM",
                "text_color": "FFFFFF",
                "name": line_code,
                "headsign": headsign,
            },
            "stop_date_time": {
                "departure_date_time": dep_navitia,
                "base_departure_date_time": base_navitia,
                "stop_point": {
                    "id": sp_ref,
                    "name": sp_name,
                },
                "platform": platform,
                "is_cancelled": cancelled,
                "realtime_status": if cancelled { "Supprimé" } else { "Temps réel" },
            },
            "stop_point": {
                "id": sp_ref,
                "name": sp_name,
                "stop_area": {
                    "id": fallback_stop_id,
                }
            }
        });

        if let Some(vj) = vj_id {
            if let Some(obj) = dep_obj.as_object_mut() {
                obj.insert("vehicle_journey_id".to_string(), Value::String(vj));
            }
        }
        out.push(dep_obj);
    }

    out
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
                let line_ref = extract_siri_text(evj.get("LineRef")).unwrap_or_default();
                let ref_lookup = topo.lookup_line_by_ref(&line_ref);

                let Some(raw_type) =
                    ref_lookup.map(|(_, m)| m).or_else(|| siri_mode_to_transport_type(modes))
                else {
                    continue;
                };
                if raw_type == "bus" {
                    continue;
                }
                let line_code = ref_lookup
                    .map(|(c, _)| c.to_string())
                    .or_else(|| extract_siri_text(evj.get("PublishedLineName")))
                    .unwrap_or_default();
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
                let Some(vj_id) = extract_siri_text(evj.get("DatedVehicleJourneyRef")) else {
                    continue;
                };
                let Some(calls) = evj
                    .pointer("/EstimatedCalls/EstimatedCall")
                    .and_then(|v| v.as_array())
                else {
                    continue;
                };
                if calls.is_empty() {
                    continue;
                }

                let mut stops = Vec::with_capacity(calls.len());
                let mut last_active_name: Option<String> = None;
                let mut saw_cancelled_after_active = false;

                for c in calls {
                    let sp_id = extract_siri_text(c.get("StopPointRef")).unwrap_or_default();
                    let sp_name = extract_siri_text(c.get("StopPointName"))
                        .or_else(|| topo.stop_name_by_id(&sp_id).map(|s| s.to_string()))
                        .unwrap_or_default();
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

                if stops.is_empty() {
                    continue;
                }

                if saw_cancelled_after_active {
                    if let Some(term) = last_active_name {
                        detected_provisional_termini.push((line_code.clone(), term));
                    }
                }

                let terminus_name = clean_stop_label(
                    extract_siri_text(evj.get("DestinationName"))
                        .as_deref()
                        .unwrap_or_else(|| stops.last().map(|s| s.name.as_str()).unwrap_or("")),
                );
                let mission_code = extract_siri_text(evj.get("JourneyNote")).filter(|s| s.len() == 4);

                candidates.push(ParsedSiriJourney {
                    vj_id,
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
    let mut timetables_to_store: Vec<StoredTimetable> = Vec::new();
    let mut rejected_invalid = 0usize;

    for cand in candidates {
        if overlay.is_line_closed(&cand.line_code) {
            continue;
        }
        // Fusionner avec les arrêts déjà passés stockés sur disque pour conserver la fiche horaire complète
        let mut candidate_stops =
            if let Some(past_stops) = state.timetable_cache.get_stops(&cand.vj_id, now).await {
                merge_past_and_future_stops(&past_stops, cand.stops)
            } else {
                cand.stops
            };

        prefix_previous_branch_stop_if_approaching(
            &mut candidate_stops,
            &cand.line_code,
            Some(&cand.terminus_name),
            now,
            topo,
            &overlay,
        );

        let Some((full_stops, data_source, skipped_stops, interrupted_segments)) =
            reconstruct_and_validate_stops_with_hint(
                candidate_stops,
                &cand.line_code,
                cand.t_type,
                Some(&cand.terminus_name),
                topo,
                &overlay,
            )
        else {
            rejected_invalid += 1;
            continue;
        };

        let Some(bounds) = compute_schedule_bounds(&full_stops, now) else {
            continue;
        };
        let approach_window_s = if matches!(cand.t_type, "metro" | "tram" | "cable") {
            600
        } else {
            1200
        };
        if bounds.eval_now_s < bounds.first_s - approach_window_s || now >= bounds.expires_at_ms {
            continue;
        }

        let origin_name = full_stops.first().map(|s| s.name.clone()).unwrap_or_default();
        let terminus_name = if cand.terminus_name.is_empty() {
            full_stops.last().map(|s| s.name.clone()).unwrap_or_default()
        } else {
            cand.terminus_name
        };
        let color_hex = topo
            .line_color_hex(&cand.line_code, cand.t_type)
            .unwrap_or("0055C8")
            .to_string();
        let full_fingerprint =
            compute_train_fingerprint(cand.mission_code.as_deref(), &full_stops);
        let live_id = format!("live_{}", cand.vj_id);

        timetables_to_store.push(StoredTimetable {
            id: cand.vj_id.clone(),
            live_id: live_id.clone(),
            line_code: cand.line_code.clone(),
            transport_type: cand.t_type.to_string(),
            name: Some(cand.line_code.clone()),
            headsign: cand
                .mission_code
                .clone()
                .or_else(|| Some(terminus_name.clone())),
            origin_name: origin_name.clone(),
            terminus_name: terminus_name.clone(),
            expires_at_ms: bounds.expires_at_ms,
            updated_at_ms: now,
            fingerprint: full_fingerprint,
            stops: full_stops.clone(),
        });

        // Fenêtre glissante compacte en RAM (<= 5 arrêts)
        let ram_stops = compact_window_stops(&full_stops, now);
        let ram_fp = compute_train_fingerprint(cand.mission_code.as_deref(), &ram_stops);

        valid_trains.push(LiveTrainRecord {
            source: TrainSource::SiriGlobal,
            id: live_id,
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
            stops: ram_stops,
            created_version: 0,
            updated_version: 0,
            fingerprint: ram_fp,
            last_seen_ms: now,
            data_source,
            last_live_update: Some(now),
            skipped_stops,
            interrupted_segments,
        });
    }

    let stored_disk = state.timetable_cache.put_batch(timetables_to_store).await;
    let accepted_count = valid_trains.len();
    let delta = {
        let mut reg = state.live_trains.write().await;
        reg.reconcile_source_with_overlay(TrainSource::SiriGlobal, valid_trains, now, topo, &overlay)
    };

    state
        .log(
            "INFO",
            &format!(
                "🚆 [SIRI Global] {} valides, {} rejetés, {} fiches disque (+{} / ~{} / -{})",
                accepted_count,
                rejected_invalid,
                stored_disk,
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
fn normalize_unitary_monitoring_ref(raw: &str) -> String {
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
    let siri_ref = normalize_unitary_monitoring_ref(monitoring_ref);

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

/// Projette une course complète (fiche horaire) depuis un passage unitaire `StopMonitoring`
/// sur la branche directionnelle de `IdfTopology`, pour les métros/trams absents de `EstimatedTimetable`.
fn project_unitary_visit_to_train(
    visit: &Value,
    line_hint: Option<&str>,
    now: u64,
    topo: &IdfTopology,
    overlay: &DisruptionOverlay,
) -> Option<(LiveTrainRecord, StoredTimetable)> {
    let mvj = visit.get("MonitoredVehicleJourney")?;
    let call = mvj.get("MonitoredCall")?;

    let line_ref = extract_siri_text(mvj.get("LineRef")).unwrap_or_default();
    let ref_lookup = topo.lookup_line_by_ref(&line_ref);
    let line_code = ref_lookup
        .map(|(c, _)| c.to_string())
        .or_else(|| extract_siri_text(mvj.get("PublishedLineName")))
        .or_else(|| line_hint.map(|s| s.to_string()))?;
    if line_code.is_empty()
        || matches!(line_code.as_str(), "15" | "16" | "17" | "18")
        || overlay.is_line_closed(&line_code)
    {
        return None;
    }

    let modes = mvj
        .get("VehicleMode")
        .and_then(|v| v.as_array())
        .map(|a| a.as_slice())
        .unwrap_or(&[]);
    let t_type = ref_lookup
        .map(|(_, m)| m)
        .or_else(|| siri_mode_to_transport_type(modes))
        .or_else(|| {
            topo.line_skeleton(&line_code)
                .map(|s| match s.mode.as_str() {
                    "metro" => "metro",
                    "tram" | "tramway" => "tram",
                    "rer" => "rer",
                    "transilien" => "transilien",
                    "cable" => "cable",
                    _ => "metro",
                })
        })?;

    if !matches!(t_type, "metro" | "tram" | "rer" | "transilien" | "cable") {
        return None;
    }

    let sp_id = extract_siri_text(call.get("StopPointRef"))
        .or_else(|| extract_siri_text(visit.get("MonitoringRef")))
        .unwrap_or_default();
    let sp_name = extract_siri_text(call.get("StopPointName"))
        .map(|s| clean_stop_label(&s))
        .or_else(|| topo.stop_name_by_id(&sp_id).map(|s| s.to_string()))?;
    if sp_name.is_empty() {
        return None;
    }

    let dest_name = extract_siri_text(mvj.get("DestinationName"))
        .map(|s| clean_stop_label(&s))
        .unwrap_or_default();
    if dest_name.is_empty() {
        return None;
    }

    let rt_arr = iso_to_paris_hhmmss(call.get("ExpectedArrivalTime").and_then(|v| v.as_str()));
    let rt_dep = iso_to_paris_hhmmss(call.get("ExpectedDepartureTime").and_then(|v| v.as_str()));
    let call_hhmmss = rt_dep.clone().or_else(|| rt_arr.clone())?;
    let call_s = hhmmss_to_secs(&call_hhmmss)?;

    let now_s = paris_secs_from_epoch_ms(now);
    let eval_now_s = if now_s < 6 * 3600 && call_s >= 18 * 3600 {
        now_s + 86_400
    } else {
        now_s
    };
    // Ne projeter que les trains imminents ou récemment passés à la station observée
    let delta_s = call_s - eval_now_s;
    if !(-60..=600).contains(&delta_s) {
        return None;
    }

    let pairs = vec![(sp_id.clone(), sp_name.clone())];
    let branch = topo.best_matching_branch(&line_code, &pairs, Some(&dest_name))?;
    let obs_idx = branch.stop_index(&sp_id, &sp_name)?;
    let term_idx = branch
        .stop_index("", &dest_name)
        .unwrap_or(branch.ordered_stops.len().saturating_sub(1));

    if obs_idx == term_idx {
        return None;
    }

    let forward = term_idx > obs_idx;
    let range: Vec<usize> = if forward {
        (0..=term_idx).collect()
    } else {
        (term_idx..=branch.ordered_stops.len().saturating_sub(1))
            .rev()
            .collect()
    };
    let obs_pos = range.iter().position(|&idx| idx == obs_idx)?;

    // Calculer les horaires projetés autour de obs_pos
    let mut times_s = vec![0i32; range.len()];
    times_s[obs_pos] = call_s;
    for pos in (obs_pos + 1)..range.len() {
        let prev_b = range[pos - 1];
        let curr_b = range[pos];
        let step_s = if forward {
            branch.ordered_stops[curr_b].travel_secs_from_prev.max(45)
        } else {
            branch.ordered_stops[prev_b].travel_secs_from_prev.max(45)
        };
        times_s[pos] = times_s[pos - 1] + step_s;
    }
    for pos in (0..obs_pos).rev() {
        let next_b = range[pos + 1];
        let curr_b = range[pos];
        let step_s = if forward {
            branch.ordered_stops[next_b].travel_secs_from_prev.max(45)
        } else {
            branch.ordered_stops[curr_b].travel_secs_from_prev.max(45)
        };
        times_s[pos] = times_s[pos + 1] - step_s;
    }

    let mut full_stops: Vec<LiveStop> = Vec::with_capacity(range.len());
    for (pos, &b_idx) in range.iter().enumerate() {
        if pos > 0 {
            let prev_b = range[pos - 1];
            if overlay.crosses_blocked_segment(&line_code, prev_b, b_idx) {
                break;
            }
        }
        let ord = &branch.ordered_stops[b_idx];
        let t_str = secs_to_hhmmss(times_s[pos]);
        full_stops.push(LiveStop {
            id: ord.id.clone(),
            stop_area_id: ord.stop_area_id.clone(),
            name: ord.name.clone(),
            lat: Some(ord.lat),
            lon: Some(ord.lon),
            arrival_time: Some(t_str.clone()),
            departure_time: Some(t_str.clone()),
            base_arrival_time: Some(t_str.clone()),
            base_departure_time: Some(t_str),
            skipped_stop: overlay.is_stop_closed(&line_code, &ord.name),
            deleted_stop: false,
        });
    }

    if full_stops.len() < 2 {
        return None;
    }
    let bounds = compute_schedule_bounds(&full_stops, now)?;
    if now >= bounds.expires_at_ms {
        return None;
    }

    let vj_id = mvj
        .pointer("/FramedVehicleJourneyRef/DatedVehicleJourneyRef")
        .and_then(|v| v.as_str())
        .or_else(|| mvj.pointer("/DatedVehicleJourneyRef/value").and_then(|v| v.as_str()))
        .map(|s| s.to_string())
        .unwrap_or_else(|| {
            let origin_dep = times_s.first().copied().unwrap_or(call_s) / 60;
            format!(
                "u_{}_{}_{}",
                line_code,
                normalize_stop_name(&dest_name).replace(' ', "_"),
                origin_dep
            )
        });
    let live_id = format!("live_{}", vj_id);
    let mission_code = extract_siri_text(mvj.get("JourneyNote")).filter(|s| s.len() == 4);
    let origin_name = full_stops.first().map(|s| s.name.clone()).unwrap_or_default();
    let terminus_name = full_stops.last().map(|s| s.name.clone()).unwrap_or(dest_name);
    let color_hex = topo
        .line_color_hex(&line_code, t_type)
        .unwrap_or("0055C8")
        .to_string();
    let full_fp = compute_train_fingerprint(mission_code.as_deref(), &full_stops);
    let ram_stops = compact_window_stops(&full_stops, now);
    let ram_fp = compute_train_fingerprint(mission_code.as_deref(), &ram_stops);

    let tt = StoredTimetable {
        id: vj_id.clone(),
        live_id: live_id.clone(),
        line_code: line_code.clone(),
        transport_type: t_type.to_string(),
        name: Some(line_code.clone()),
        headsign: mission_code.clone().or_else(|| Some(terminus_name.clone())),
        origin_name: origin_name.clone(),
        terminus_name: terminus_name.clone(),
        expires_at_ms: bounds.expires_at_ms,
        updated_at_ms: now,
        fingerprint: full_fp,
        stops: full_stops,
    };

    let rec = LiveTrainRecord {
        source: TrainSource::SiriUnitary,
        id: live_id,
        vehicle_journey_id: vj_id,
        line_code,
        transport_type: t_type.to_string(),
        color_hex,
        mission_code,
        origin_name,
        terminus_name,
        departure_time: bounds.departure_time,
        arrival_time: bounds.arrival_time,
        theoretical_arrival_time: bounds.theoretical_arrival_time,
        expires_at_ms: bounds.expires_at_ms,
        stops: ram_stops,
        created_version: 0,
        updated_version: 0,
        fingerprint: ram_fp,
        last_seen_ms: now,
        data_source: DataSource::InterpolatedFromLive,
        last_live_update: Some(now),
        skipped_stops: Vec::new(),
        interrupted_segments: overlay.blocked_segments_for_line(&tt.line_code),
    };

    Some((rec, tt))
}

/// Ingère des visites `StopMonitoring` dans `LiveTrainsRegistry` et `TimetableDiskCache` :
/// met à jour les trains existants et crée les trains manquants (ex. métros/trams absents de `EstimatedTimetable`).
pub async fn ingest_unitary_visits_into_live_trains(
    state: &Arc<AppState>,
    visits_with_line_hint: Vec<(Option<String>, Value)>,
    now: u64,
) {
    if visits_with_line_hint.is_empty() {
        return;
    }

    let topo = idf_topology();
    let mut cancellations: Vec<(String, String)> = Vec::new();
    let mut stop_updates: Vec<(String, String, Option<String>, Option<String>, bool)> = Vec::new();
    let mut visit_candidates: Vec<(Option<String>, Value)> = Vec::new();

    for (line_hint, visit) in visits_with_line_hint {
        let Some(mvj) = visit.get("MonitoredVehicleJourney") else {
            continue;
        };
        let Some(call) = mvj.get("MonitoredCall") else {
            continue;
        };
        let sp_name = extract_siri_text(call.get("StopPointName"))
            .map(|s| clean_stop_label(&s))
            .unwrap_or_default();
        let line_ref = extract_siri_text(mvj.get("LineRef")).unwrap_or_default();
        let line_code = extract_siri_text(mvj.get("PublishedLineName"))
            .or_else(|| topo.lookup_line_by_ref(&line_ref).map(|(c, _)| c.to_string()))
            .or_else(|| line_hint.clone())
            .unwrap_or_default();

        let cancelled = is_call_cancelled(call);
        if cancelled && !sp_name.is_empty() && !line_code.is_empty() {
            cancellations.push((line_code, sp_name.clone()));
        }

        let vj_id = mvj
            .pointer("/FramedVehicleJourneyRef/DatedVehicleJourneyRef")
            .and_then(|v| v.as_str())
            .or_else(|| mvj.pointer("/DatedVehicleJourneyRef/value").and_then(|v| v.as_str()));
        if let (Some(vj), false) = (vj_id, sp_name.is_empty()) {
            let rt_arr = iso_to_paris_hhmmss(
                call.get("ExpectedArrivalTime").and_then(|v| v.as_str()),
            );
            let rt_dep = iso_to_paris_hhmmss(
                call.get("ExpectedDepartureTime").and_then(|v| v.as_str()),
            );
            stop_updates.push((vj.to_string(), sp_name, rt_arr, rt_dep, cancelled));
        }
        visit_candidates.push((line_hint, visit));
    }

    if !cancellations.is_empty() {
        let mut disruptions = state.disruptions.write().await;
        for (line_code, stop_name) in cancellations {
            disruptions.record_siri_stop_cancellation(&line_code, &stop_name, now);
        }
    }

    let overlay = state.disruptions.read().await.clone();
    let mut added_json: Vec<Value> = Vec::new();
    let mut updated_json: Vec<Value> = Vec::new();
    let mut timetables_to_store: Vec<StoredTimetable> = Vec::new();
    let mut seen_projected_ids: HashSet<String> = HashSet::new();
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

        // Calibrer d'abord les trains théoriques existants, puis projeter les éventuels trains manquants
        let mut calibrated_disk_jobs: Vec<(String, i32)> = Vec::new();
        for (line_hint, visit) in visit_candidates {
            if let Some(mvj) = visit.get("MonitoredVehicleJourney") {
                if let Some(call) = mvj.get("MonitoredCall") {
                    let line_ref = extract_siri_text(mvj.get("LineRef")).unwrap_or_default();
                    let ref_lookup = topo.lookup_line_by_ref(&line_ref);
                    let lc = ref_lookup
                        .map(|(c, _)| c.to_string())
                        .or_else(|| extract_siri_text(mvj.get("PublishedLineName")))
                        .or_else(|| line_hint.clone())
                        .unwrap_or_default();
                    let dest = extract_siri_text(mvj.get("DestinationName"))
                        .map(|s| clean_stop_label(&s))
                        .unwrap_or_default();
                    let sp_id = extract_siri_text(call.get("StopPointRef"))
                        .or_else(|| extract_siri_text(visit.get("MonitoringRef")))
                        .unwrap_or_default();
                    let sp_name = extract_siri_text(call.get("StopPointName"))
                        .map(|s| clean_stop_label(&s))
                        .or_else(|| topo.stop_name_by_id(&sp_id).map(|s| s.to_string()))
                        .unwrap_or_default();
                    let rt_hhmmss = iso_to_paris_hhmmss(
                        call.get("ExpectedDepartureTime")
                            .or_else(|| call.get("ExpectedArrivalTime"))
                            .and_then(|v| v.as_str()),
                    );
                    if let (false, false, Some(hhmmss)) =
                        (lc.is_empty(), sp_name.is_empty(), rt_hhmmss)
                    {
                        if let Some(rt_s) = hhmmss_to_secs(&hhmmss) {
                            let now_s = paris_secs_from_epoch_ms(now);
                            let rt_adj = if now_s < 6 * 3600 && rt_s < 6 * 3600 {
                                rt_s + 86_400
                            } else {
                                rt_s
                            };
                            if let Some((vj_id, delay_s, json_val)) = reg
                                .calibrate_theoretical_train_from_stop(
                                    &lc, &dest, &sp_name, rt_adj, now,
                                )
                            {
                                updated_json.push(json_val);
                                calibrated_disk_jobs.push((vj_id, delay_s));
                                continue;
                            }
                        }
                    }
                }
            }

            let Some((rec, tt)) =
                project_unitary_visit_to_train(&visit, line_hint.as_deref(), now, topo, &overlay)
            else {
                continue;
            };
            if reg.trains.contains_key(&rec.id) || !seen_projected_ids.insert(rec.id.clone()) {
                continue;
            }
            if let Some(op) = reg.upsert_train_with_overlay(rec, now, topo, &overlay) {
                timetables_to_store.push(tt);
                match op {
                    crate::live_trains::model::DeltaOp::Added(v) => added_json.push(v),
                    crate::live_trains::model::DeltaOp::Updated(v) => updated_json.push(v),
                }
            }
        }

        epoch = reg.epoch.clone();
        new_version = reg.version;
        if !calibrated_disk_jobs.is_empty() {
            let tc = Arc::clone(&state.timetable_cache);
            tokio::spawn(async move {
                for (vj_id, delay_s) in calibrated_disk_jobs {
                    tc.shift_timetable_times(&vj_id, delay_s, now).await;
                }
            });
        }
    }

    if !timetables_to_store.is_empty() {
        state.timetable_cache.put_batch(timetables_to_store).await;
    }

    if !added_json.is_empty() || !updated_json.is_empty() {
        let delta = LiveTrainsDelta {
            epoch,
            base_version,
            version: new_version,
            updated_at: now,
            added: added_json,
            updated: updated_json,
            removed: Vec::new(),
        };
        let _ = state.live_trains_tx.send(delta.to_ws_payload());
    }
}

/// Rafraîchit les arrêts clés métro/tram via SIRI StopMonitoring unitaire :
/// détecte les suppressions d'arrêts, crée les trains manquants et actualise les horaires temps réel.
pub async fn refresh_siri_unitary_key_stops(state: Arc<AppState>) {
    let key_stops = idf_topology().key_polling_stops();
    if key_stops.is_empty() {
        return;
    }

    let now = now_ms();
    let mut collected: Vec<(Option<String>, Value)> = Vec::new();

    for chunk in key_stops.chunks(24) {
        let futs = chunk.iter().map(|(line_code, monitoring_ref)| {
            let st = Arc::clone(&state);
            let lc = line_code.clone();
            let mr = monitoring_ref.clone();
            async move { (lc, fetch_siri_unitary_stop(&st, &mr).await) }
        });
        let results = futures_util::future::join_all(futs).await;

        for (line_code, res) in results {
            if let Ok(visits) = res {
                for visit in visits {
                    collected.push((Some(line_code.clone()), visit));
                }
            }
        }
    }

    ingest_unitary_visits_into_live_trains(&state, collected, now).await;
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;

    #[test]
    fn test_to_siri_monitoring_ref_and_extract_siri_text() {
        assert_eq!(
            to_siri_monitoring_ref("stop_area:IDFM:71264"),
            Some("STIF:StopArea:SP:71264:".to_string())
        );
        assert_eq!(
            to_siri_monitoring_ref("stop_point:IDFM:462952"),
            Some("STIF:StopPoint:Q:462952:".to_string())
        );
        assert_eq!(
            to_siri_monitoring_ref("STIF:StopPoint:Q:462952:"),
            Some("STIF:StopPoint:Q:462952:".to_string())
        );

        let arr = json!([{ "value": "A" }]);
        let obj = json!({ "value": "14" });
        assert_eq!(extract_siri_text(Some(&arr)).as_deref(), Some("A"));
        assert_eq!(extract_siri_text(Some(&obj)).as_deref(), Some("14"));
    }

    #[test]
    fn test_siri_visits_to_navitia_departures_and_projection() {
        let topo = idf_topology();
        let now_dt = Paris.with_ymd_and_hms(2026, 12, 20, 14, 0, 0).unwrap();
        let now = now_dt.timestamp_millis() as u64;
        let expected_iso = (now_dt + chrono::Duration::seconds(120)).to_rfc3339();
        let aimed_iso = (now_dt + chrono::Duration::seconds(60)).to_rfc3339();

        let visit = json!({
            "MonitoringRef": { "value": "STIF:StopPoint:Q:462952:" },
            "MonitoredVehicleJourney": {
                "LineRef": { "value": "STIF:Line::C01371:" },
                "PublishedLineName": [{ "value": "1" }],
                "VehicleMode": ["metro"],
                "DestinationName": [{ "value": "La Défense" }],
                "FramedVehicleJourneyRef": { "DatedVehicleJourneyRef": "RATP:VJ:999" },
                "MonitoredCall": {
                    "StopPointRef": { "value": "STIF:StopPoint:Q:462952:" },
                    "StopPointName": [{ "value": "Châtelet" }],
                    "ExpectedDepartureTime": expected_iso,
                    "AimedDepartureTime": aimed_iso
                }
            }
        });

        let deps = siri_visits_to_navitia_departures(&[visit.clone()], "stop_area:IDFM:71264", topo);
        assert_eq!(deps.len(), 1);
        assert_eq!(deps[0]["display_informations"]["label"], "1");
        assert_eq!(deps[0]["display_informations"]["direction"], "La Défense");
        assert_eq!(deps[0]["vehicle_journey_id"], "RATP:VJ:999");
        assert!(deps[0]["stop_date_time"]["departure_date_time"]
            .as_str()
            .unwrap()
            .contains('T'));

        let (rec, tt) =
            project_unitary_visit_to_train(&visit, Some("1"), now, topo, &DisruptionOverlay::default())
                .expect("M1 unitary projection must succeed");
        assert_eq!(rec.line_code, "1");
        assert!(tt.stops.len() >= 20, "full timetable should have all M1 stops");
        assert!(rec.stops.len() <= 5, "RAM window must be <= 5 stops");
    }

    #[test]
    fn test_siri_visits_to_navitia_departures_bus_without_published_name_or_mode() {
        let topo = idf_topology();
        let visit = json!({
            "MonitoringRef": { "value": "STIF:StopPoint:Q:422537:" },
            "MonitoredVehicleJourney": {
                "LineRef": { "value": "STIF:Line::C01103:" },
                "DestinationName": [{ "value": "Stade Charléty - Porte de Gentilly" }],
                "FramedVehicleJourneyRef": { "DatedVehicleJourneyRef": "MeC_Bus_PC:VehicleJourney::123:LOC" },
                "MonitoredCall": {
                    "StopPointName": [{ "value": "Châtelet - Quai de Gesvres" }],
                    "ExpectedArrivalTime": "",
                    "ExpectedDepartureTime": "2026-12-20T19:41:42.000+01:00"
                }
            }
        });

        let deps = siri_visits_to_navitia_departures(&[visit], "stop_point:IDFM:422537", topo);
        assert_eq!(deps.len(), 1);
        assert_eq!(deps[0]["display_informations"]["label"], "67");
        assert_eq!(deps[0]["display_informations"]["commercial_mode"], "Bus");
        assert_eq!(deps[0]["display_informations"]["color"], "FF82B4");
        assert_eq!(deps[0]["stop_date_time"]["departure_date_time"], "20261220T194142");
    }
}

