mod disruptions;
mod elevators;
mod gtfs_rt;
mod itinerary;
mod live_trains;
mod lm_studio;
mod passkey;
mod prediction;
mod quota;
mod referentials;
mod regional;
mod theoretical;
mod topology;

use live_trains::model::LiveStop;
use live_trains::registry::LiveTrainsRegistry;
use live_trains::timetable_cache::{StoredTimetable, TimetableDiskCache};
use quota::PrimBucket;

#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

use axum::{
    body::Bytes,
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        Path as AxumPath, Query, State,
    },
    http::{header, HeaderMap, HeaderValue, Method, StatusCode},
    response::{Html, IntoResponse},
    routing::{get, post},
    Json, Router,
};
use chrono::{Duration as ChronoDuration, Timelike, Utc};
use chrono_tz::Europe::Paris;
use elevators::{
    get_distance_meters, load_elevators_from_disk, normalize_string, parse_elevators_csv,
    ElevatorsDb,
};
use futures_util::{future::join_all, SinkExt, StreamExt};
use itinerary::enrich_itinerary;
use reqwest::Client;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet, VecDeque},
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, AtomicUsize, Ordering},
        Arc,
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::sync::{broadcast, mpsc, Mutex, Notify, RwLock, Semaphore};
use tower_http::cors::{AllowOrigin, CorsLayer};

const NAVITIA_BASE: &str = "https://prim.iledefrance-mobilites.fr/marketplace/v2/navitia";
const SCREEN_MESSAGES_URL: &str =
    "https://prim.iledefrance-mobilites.fr/marketplace/general-message?LineRef=ALL";
pub(crate) const SIRI_ESTIMATED_TIMETABLE_URL: &str =
    "https://prim.iledefrance-mobilites.fr/marketplace/estimated-timetable?LineRef=ALL";
pub(crate) const SIRI_STOP_MONITORING_URL: &str =
    "https://prim.iledefrance-mobilites.fr/marketplace/stop-monitoring";
const SIRI_GLOBAL_INTERVAL_SECS: u64 = 62; // ~1393 req/jour (marge sous 1400/1500)
const SIRI_UNITARY_KEY_INTERVAL_SECS: u64 = 60; // 530 stations/60s = ~763k/j (~237k marge sur 1M/j)
const REFERENTIALS_SYNC_INTERVAL_SECS: u64 = 3600; // 1h
const MAX_DEPARTURES_CACHE_ENTRIES: usize = 5000;
const MAX_JOURNEYS_CACHE_ENTRIES: usize = 200;
const MAX_PENDING_CHALLENGES: usize = 100;
const TRAFFIC_REFRESH_INTERVAL_SECS: u64 = 60; // 5 req/60s = 7200 req/jour (sur 30 000)
const ACTIVE_REFRESH_INTERVAL_SECS: u64 = 30;
const GLOBAL_RAIL_INTERVAL_SECS: u64 = 60; // 4 req/60s = 5760 req/jour (sur 20 000)
const SCREEN_MESSAGES_INTERVAL_SECS: u64 = 30;
const ELEVATORS_REFRESH_INTERVAL_SECS: u64 = 8 * 60 * 60;
const CACHE_SAVE_INTERVAL_SECS: u64 = 10 * 60;
const MAX_CONCURRENT_REQUESTS: usize = 6;
const MAX_LOG_LINES: usize = 1000;

fn env_usize(name: &str, default: usize) -> usize {
    std::env::var(name)
        .ok()
        .and_then(|v| v.trim().parse::<usize>().ok())
        .filter(|&v| v > 0)
        .unwrap_or(default)
}

fn max_departures_cache_entries() -> usize {
    static V: std::sync::OnceLock<usize> = std::sync::OnceLock::new();
    *V.get_or_init(|| env_usize("MAX_DEPARTURES_CACHE_ENTRIES", MAX_DEPARTURES_CACHE_ENTRIES))
}

fn max_journeys_cache_entries() -> usize {
    static V: std::sync::OnceLock<usize> = std::sync::OnceLock::new();
    *V.get_or_init(|| env_usize("MAX_JOURNEYS_CACHE_ENTRIES", MAX_JOURNEYS_CACHE_ENTRIES))
}

fn max_concurrent_requests() -> usize {
    static V: std::sync::OnceLock<usize> = std::sync::OnceLock::new();
    *V.get_or_init(|| env_usize("MAX_CONCURRENT_REQUESTS", MAX_CONCURRENT_REQUESTS))
}

fn max_log_lines() -> usize {
    static V: std::sync::OnceLock<usize> = std::sync::OnceLock::new();
    *V.get_or_init(|| env_usize("MAX_LOG_LINES", MAX_LOG_LINES))
}

fn ram_only_cache() -> bool {
    static V: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *V.get_or_init(|| {
        std::env::var("RAM_ONLY_CACHE")
            .ok()
            .map(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "true" | "yes"))
            .unwrap_or(false)
    })
}

pub(crate) fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

fn paris_time_str() -> String {
    Utc::now()
        .with_timezone(&Paris)
        .format("%H:%M:%S")
        .to_string()
}

#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct DepartureCacheEntry {
    data: Vec<Arc<Value>>,
    timestamp: u64,
    source: String,
}

#[derive(Default)]
struct TrafficCache {
    disruptions: Vec<Arc<Value>>,
    serialized_rest: Option<Bytes>,
    serialized_push: Option<String>,
    timestamp: u64,
    last_full_update: Option<String>,
}

#[derive(Default)]
struct ScreenMessagesCache {
    messages: Vec<Value>,
    serialized_rest: Option<Bytes>,
    timestamp: u64,
    last_update: Option<String>,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(default)]
struct RuntimeConfig {
    traffic_refresh_secs: u64,
    global_rail_interval_secs: u64,
    active_refresh_secs: u64,
    elevators_refresh_hours: u64,
    screen_messages_interval_secs: u64,
    siri_global_interval_secs: u64,
    traffic_enabled: bool,
    global_rail_enabled: bool,
    screen_messages_enabled: bool,
    siri_global_enabled: bool,
}

impl Default for RuntimeConfig {
    fn default() -> Self {
        Self {
            traffic_refresh_secs: TRAFFIC_REFRESH_INTERVAL_SECS,
            global_rail_interval_secs: GLOBAL_RAIL_INTERVAL_SECS,
            active_refresh_secs: ACTIVE_REFRESH_INTERVAL_SECS,
            elevators_refresh_hours: ELEVATORS_REFRESH_INTERVAL_SECS / 3600,
            screen_messages_interval_secs: SCREEN_MESSAGES_INTERVAL_SECS,
            siri_global_interval_secs: SIRI_GLOBAL_INTERVAL_SECS,
            traffic_enabled: true,
            global_rail_enabled: false, // Coupé : 0 appel Navitia en fond
            screen_messages_enabled: false,
            siri_global_enabled: true,
        }
    }
}

pub(crate) struct AppState {
    pub(crate) http: Client,
    pub(crate) api_key: String,
    admin_key: Option<String>,
    rp_id: String,
    rp_origin: String,
    passkeys: RwLock<Vec<passkey::StoredPasskey>>,
    passkeys_file: PathBuf,
    pending_challenges: Mutex<HashMap<String, u64>>,
    admin_sessions: RwLock<HashMap<String, u64>>,
    admin_rate_limiter: Mutex<HashMap<String, (u32, u64)>>,
    config: RwLock<RuntimeConfig>,
    config_notify: Notify,
    config_file: PathBuf,
    pub(crate) navitia_sem: Arc<Semaphore>,
    traffic: RwLock<TrafficCache>,
    screen_messages: RwLock<ScreenMessagesCache>,
    is_refreshing_traffic: AtomicBool,
    is_refreshing_screens: AtomicBool,
    is_refreshing_elevators: AtomicBool,
    pub(crate) departures: RwLock<HashMap<String, DepartureCacheEntry>>,
    journeys_cache: RwLock<HashMap<String, (u64, Value)>>,
    pub(crate) live_trains: RwLock<LiveTrainsRegistry>,
    pub(crate) timetable_cache: Arc<TimetableDiskCache>,
    pub(crate) live_trains_tx: broadcast::Sender<String>,
    live_trains_notify: Arc<Notify>,
    pub(crate) disruptions: RwLock<disruptions::DisruptionOverlay>,
    pub(crate) referentials: Arc<referentials::ReferentialsState>,
    in_flight_stops: Mutex<HashMap<String, Arc<Notify>>>,
    active_stop_counts: Mutex<HashMap<String, usize>>,
    elevators: RwLock<ElevatorsDb>,
    traffic_tx: broadcast::Sender<String>,
    stop_update_tx: broadcast::Sender<String>,
    shutdown_tx: broadcast::Sender<()>,
    connected_clients: AtomicUsize,
    logs: Mutex<VecDeque<String>>,
    cache_file: PathBuf,
    elevators_cache_file: PathBuf,
    regional: Arc<regional::RegionalState>,
    lm_studio: Arc<lm_studio::LmStudioState>,
}

impl AppState {
    pub(crate) async fn log(&self, level: &str, msg: &str) {
        let line = format!("[{}] [{}] {}", paris_time_str(), level, msg);
        println!("{}", line);
        let mut logs = self.logs.lock().await;
        if logs.len() >= max_log_lines() {
            logs.pop_front();
        }
        logs.push_back(line);
    }
}

// ============================================================
// Navitia Client avec Semaphore + Quotas PRIM centralisés + Circuit-Breaker + Backoff 429
// ============================================================
async fn navitia_fetch_typed<T: serde::de::DeserializeOwned>(
    state: &Arc<AppState>,
    url: &str,
) -> Result<T, String> {
    let bucket_kind = if url.contains("/line_reports") {
        PrimBucket::InfoTraficV2
    } else {
        PrimBucket::NavitiaGeneric
    };
    let bucket = quota::bucket(bucket_kind);
    let now = now_ms();
    if bucket.is_circuit_open(now) {
        return Err(format!("Circuit-breaker ouvert pour {:?}", bucket_kind));
    }
    // Ne pas re-appeler try_acquire sur retry backoff 429
    bucket.try_acquire(now)?;

    let mut retries = 0u32;
    loop {
        let permit = state
            .navitia_sem
            .acquire()
            .await
            .map_err(|e| e.to_string())?;

        let res = state
            .http
            .get(url)
            .header("apiKey", &state.api_key)
            .timeout(Duration::from_secs(10))
            .send()
            .await;

        drop(permit);

        match res {
            Ok(resp) => {
                let req_now = now_ms();
                bucket.record_headers(resp.headers(), req_now);
                let status = resp.status();
                if status == reqwest::StatusCode::TOO_MANY_REQUESTS {
                    bucket.record_failure(status.as_u16(), req_now);
                    let day_rem = resp
                        .headers()
                        .get("x-ratelimit-remaining-day")
                        .and_then(|v| v.to_str().ok())
                        .and_then(|s| s.parse::<u64>().ok());
                    if day_rem == Some(0) {
                        return Err("Navitia 429: quota journalier IDFM épuisé".to_string());
                    }
                    if retries < 3 {
                        let delay_ms = 2000 * 2u64.pow(retries);
                        state
                            .log(
                                "WARN",
                                &format!(
                                    "⚠️ 429 détecté (essai {}/3), retry dans {}ms...",
                                    retries + 1,
                                    delay_ms
                                ),
                            )
                            .await;
                        retries += 1;
                        tokio::time::sleep(Duration::from_millis(delay_ms)).await;
                        continue;
                    }
                    return Err("Navitia 429: trop de tentatives".to_string());
                }
                if !status.is_success() {
                    if status.is_server_error() {
                        bucket.record_failure(status.as_u16(), req_now);
                    }
                    let text = resp.text().await.unwrap_or_default();
                    return Err(format!("Navitia {}: {}", status.as_u16(), text));
                }
                bucket.record_success();
                return resp.json::<T>().await.map_err(|e| e.to_string());
            }
            Err(e) => {
                bucket.record_failure(503, now_ms());
                return Err(e.to_string());
            }
        }
    }
}

async fn navitia_fetch(state: &Arc<AppState>, url: &str) -> Result<Value, String> {
    navitia_fetch_typed::<Value>(state, url).await
}

async fn fetch_all_pages(
    state: &Arc<AppState>,
    initial_url: &str,
    max_pages: usize,
) -> Result<Vec<Value>, String> {
    let mut url = Some(initial_url.to_string());
    let mut all_disruptions = Vec::new();
    let mut page = 0usize;

    while let Some(current_url) = url {
        if page >= max_pages {
            break;
        }
        let data = navitia_fetch(state, &current_url).await?;
        if let Some(arr) = data.get("disruptions").and_then(|v| v.as_array()) {
            all_disruptions.extend(arr.iter().cloned());
        }
        url = data
            .get("links")
            .and_then(|v| v.as_array())
            .and_then(|links| {
                links.iter().find_map(|l| {
                    (l.get("rel").and_then(|r| r.as_str()) == Some("next"))
                        .then(|| l.get("href").and_then(|h| h.as_str()).map(|s| s.to_string()))
                        .flatten()
                })
            });
        page += 1;
    }

    Ok(all_disruptions)
}

fn slim_disruptions(disruptions: &[Value]) -> Vec<Value> {
    disruptions
        .iter()
        .map(|d| {
            let severity = d.get("severity").filter(|v| !v.is_null()).map(|s| {
                json!({
                    "effect": s.get("effect").cloned().unwrap_or(Value::Null),
                    "color": s.get("color").cloned().unwrap_or(Value::Null),
                    "priority": s.get("priority").cloned().unwrap_or(Value::Null),
                    "name": s.get("name").cloned().unwrap_or(Value::Null),
                })
            });

            let messages = d.get("messages").and_then(|v| v.as_array()).map(|arr| {
                arr.iter()
                    .take(1)
                    .map(|m| {
                        let channel = m.get("channel").filter(|v| !v.is_null()).map(|c| {
                            json!({
                                "name": c.get("name").cloned().unwrap_or(Value::Null),
                                "content_type": c.get("content_type").cloned().unwrap_or(Value::Null),
                            })
                        });
                        json!({
                            "text": m.get("text").cloned().unwrap_or(Value::Null),
                            "channel": channel,
                        })
                    })
                    .collect::<Vec<_>>()
            });

            let impacted_objects = d
                .get("impacted_objects")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .map(|obj| {
                            let pt_object =
                                obj.get("pt_object").filter(|v| !v.is_null()).map(|pt| {
                                    let line = pt.get("line").filter(|v| !v.is_null()).map(|l| {
                                        json!({
                                            "id": l.get("id").cloned().unwrap_or(Value::Null),
                                            "code": l.get("code").cloned().unwrap_or(Value::Null),
                                            "name": l.get("name").cloned().unwrap_or(Value::Null),
                                            "commercial_mode": l.get("commercial_mode").cloned().unwrap_or(Value::Null),
                                            "color": l.get("color").cloned().unwrap_or(Value::Null),
                                            "text_color": l.get("text_color").cloned().unwrap_or(Value::Null),
                                        })
                                    });
                                    json!({
                                        "id": pt.get("id").cloned().unwrap_or(Value::Null),
                                        "name": pt.get("name").cloned().unwrap_or(Value::Null),
                                        "line": line,
                                    })
                                });

                            let impacted_stops =
                                obj.get("impacted_stops").and_then(|v| v.as_array()).map(|stops| {
                                    stops
                                        .iter()
                                        .map(|s| {
                                            let sp = s
                                                .get("stop_point")
                                                .filter(|v| !v.is_null())
                                                .map(|p| {
                                                    json!({
                                                        "id": p.get("id").cloned().unwrap_or(Value::Null),
                                                        "name": p.get("name").cloned().unwrap_or(Value::Null),
                                                    })
                                                });
                                            json!({
                                                "stop_point": sp,
                                                "cause": s.get("cause").cloned().unwrap_or(Value::Null),
                                            })
                                        })
                                        .collect::<Vec<_>>()
                                });

                            let impacted_section =
                                obj.get("impacted_section").filter(|v| !v.is_null()).map(|sec| {
                                    json!({
                                        "from": sec.get("from").filter(|v| !v.is_null()).map(|f| json!({ "name": f.get("name").cloned().unwrap_or(Value::Null) })),
                                        "to": sec.get("to").filter(|v| !v.is_null()).map(|t| json!({ "name": t.get("name").cloned().unwrap_or(Value::Null) })),
                                    })
                                });

                            json!({
                                "pt_object": pt_object,
                                "impacted_stops": impacted_stops,
                                "impacted_section": impacted_section,
                            })
                        })
                        .collect::<Vec<_>>()
                });

            json!({
                "id": d.get("id").cloned().unwrap_or(Value::Null),
                "status": d.get("status").cloned().unwrap_or(Value::Null),
                "cause": d.get("cause").cloned().unwrap_or(Value::Null),
                "category": d.get("category").cloned().unwrap_or(Value::Null),
                "severity": severity,
                "messages": messages,
                "application_periods": d.get("application_periods").cloned().unwrap_or(Value::Null),
                "updated_at": d.get("updated_at").cloned().unwrap_or(Value::Null),
                "impacted_objects": impacted_objects,
            })
        })
        .collect()
}

// ============================================================
// Refresh Trafic
// ============================================================
async fn auto_refresh(state: Arc<AppState>) {
    if state
        .is_refreshing_traffic
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        state
            .log("INFO", "⏳ Auto-refresh trafic déjà en cours, ignoré.")
            .await;
        return;
    }

    state
        .log("INFO", "🔄 Auto-refresh des perturbations trafic...")
        .await;

    let modes = [
        "physical_mode:Metro",
        "physical_mode:RapidTransit",
        "physical_mode:Tramway",
        "physical_mode:LocalTrain",
        "physical_mode:Bus",
    ];

    let since = (Utc::now() - ChronoDuration::hours(24))
        .with_timezone(&Paris)
        .format("%Y%m%dT%H%M%S")
        .to_string();

    let futures = modes.iter().map(|mode| {
        let state = Arc::clone(&state);
        let url = format!(
            "{}/line_reports/physical_modes/{}/line_reports?count=500&since={}",
            NAVITIA_BASE, mode, since
        );
        async move {
            match fetch_all_pages(&state, &url, 20).await {
                Ok(d) => d,
                Err(e) => {
                    state
                        .log("WARN", &format!("⚠️ Erreur sur {}: {}", mode, e))
                        .await;
                    Vec::new()
                }
            }
        }
    });

    let all_disruptions: Vec<Value> = join_all(futures).await.into_iter().flatten().collect();
    let count = all_disruptions.len();

    {
        let topo = topology::idf_topology();
        state
            .disruptions
            .write()
            .await
            .update_from_navitia_disruptions(&all_disruptions, topo, now_ms());
    }

    let now_iso = Utc::now().to_rfc3339();
    let now_iso_clone = now_iso.clone();
    let (arc_disruptions, full_bytes, push_payload) = tokio::task::spawn_blocking(move || {
        let slim = slim_disruptions(&all_disruptions);
        let full_bytes = Bytes::from(
            serde_json::to_vec(&json!({ "disruptions": &all_disruptions })).unwrap_or_default(),
        );
        // En RAM, ne conserver que la version allégée pour enrich_itinerary (la version REST complète est déjà dans full_bytes)
        let push_payload = json!({
            "type": "traffic_update",
            "timestamp": now_iso_clone,
            "data": { "disruptions": &slim },
        })
        .to_string();
        let arc_disruptions: Vec<Arc<Value>> = slim.into_iter().map(Arc::new).collect();
        (arc_disruptions, full_bytes, push_payload)
    })
    .await
    .unwrap_or_else(|_| (Vec::new(), Bytes::new(), String::new()));

    {
        let mut tc = state.traffic.write().await;
        tc.disruptions = arc_disruptions;
        tc.serialized_rest = Some(full_bytes);
        tc.serialized_push = Some(push_payload.clone());
        tc.timestamp = now_ms();
        tc.last_full_update = Some(now_iso);
    }

    state
        .log("INFO", &format!("✅ {} perturbations récupérées", count))
        .await;

    let _ = state.traffic_tx.send(push_payload);
    state.is_refreshing_traffic.store(false, Ordering::SeqCst);
}

fn extract_line_code_from_gm(item: &Value) -> Option<String> {
    if let Some(lines) = item.pointer("/Content/LineRef").and_then(|v| v.as_array()) {
        for l in lines {
            if let Some(s) = l.get("value").and_then(|v| v.as_str()) {
                if let Some(code) = s.split("::").nth(1) {
                    return Some(code.trim_end_matches(':').to_string());
                }
            }
        }
    }
    if let Some(id_str) = item.get("ItemIdentifier").and_then(|v| v.as_str()) {
        for part in id_str.split('.') {
            if part.starts_with('C') && part.len() == 6 && part[1..].chars().all(|c| c.is_ascii_digit()) {
                return Some(part.to_string());
            }
        }
    }
    None
}

async fn refresh_screen_messages(state: Arc<AppState>) {
    if state
        .is_refreshing_screens
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return;
    }

    let qb = quota::bucket(PrimBucket::SiriGeneralMessage);
    let req_ms = now_ms();
    if let Err(err) = qb.try_acquire(req_ms) {
        state.log("WARN", &format!("⚠️ [Écrans] {}", err)).await;
        state.is_refreshing_screens.store(false, Ordering::SeqCst);
        return;
    }

    let res = state
        .http
        .get(SCREEN_MESSAGES_URL)
        .header("apiKey", &state.api_key)
        .timeout(Duration::from_secs(30))
        .send()
        .await;

    match res {
        Ok(resp) => {
            let resp_ms = now_ms();
            qb.record_headers(resp.headers(), resp_ms);
            let status = resp.status();
            if status.is_success() {
                if let Ok(json_val) = resp.json::<Value>().await {
                    qb.record_success();
                    let mut parsed = Vec::new();
                    if let Some(deliveries) = json_val
                        .pointer("/Siri/ServiceDelivery/GeneralMessageDelivery")
                        .and_then(|v| v.as_array())
                    {
                        for del in deliveries {
                            if let Some(infos) = del.get("InfoMessage").and_then(|v| v.as_array()) {
                                for item in infos {
                                    let id = item
                                        .pointer("/InfoMessageIdentifier/value")
                                        .or_else(|| item.get("ItemIdentifier"))
                                        .and_then(|v| v.as_str())
                                        .unwrap_or_default();
                                    let channel = item
                                        .pointer("/InfoChannelRef/value")
                                        .and_then(|v| v.as_str())
                                        .unwrap_or("Information");
                                    let text = item
                                        .pointer("/Content/Message/0/MessageText/value")
                                        .and_then(|v| v.as_str())
                                        .unwrap_or_default();
                                    if text.is_empty() {
                                        continue;
                                    }
                                    let line_id = extract_line_code_from_gm(item);
                                    parsed.push(json!({
                                        "id": id,
                                        "lineId": line_id,
                                        "channel": channel,
                                        "recordedAt": item.get("RecordedAtTime"),
                                        "validUntil": item.get("ValidUntilTime"),
                                        "text": text,
                                    }));
                                }
                            }
                        }
                    }
                    let count = parsed.len();
                    let now_iso = Utc::now().to_rfc3339();
                    let bytes = Bytes::from(
                        serde_json::to_vec(&json!({
                            "timestamp": now_iso,
                            "count": count,
                            "messages": &parsed,
                        }))
                        .unwrap_or_default(),
                    );
                    {
                        let mut sc = state.screen_messages.write().await;
                        sc.messages = parsed;
                        sc.serialized_rest = Some(bytes);
                        sc.timestamp = now_ms();
                        sc.last_update = Some(now_iso);
                    }
                    state
                        .log("INFO", &format!("📺 [Écrans] {} messages récupérés", count))
                        .await;
                }
            } else {
                qb.record_failure(status.as_u16(), resp_ms);
                state
                    .log("WARN", &format!("⚠️ [Écrans] HTTP {}", status))
                    .await;
            }
        }
        Err(e) => {
            qb.record_failure(0, now_ms());
            state
                .log("WARN", &format!("⚠️ [Écrans] Erreur réseau: {}", e))
                .await;
        }
    }

    state.is_refreshing_screens.store(false, Ordering::SeqCst);
}

// ============================================================
// Cache départs + Typed Deserialization + Coalescing
// ============================================================
#[allow(dead_code)]
#[derive(Deserialize)]
struct NavitiaDeparturesResponse {
    #[serde(default)]
    departures: Vec<RawDeparture>,
}

#[allow(dead_code)]
#[derive(Deserialize)]
struct RawLink {
    id: Option<String>,
    #[serde(rename = "type")]
    link_type: Option<String>,
}

#[allow(dead_code)]
#[derive(Deserialize)]
struct RawDeparture {
    display_informations: Option<RawDisplayInformations>,
    stop_date_time: Option<RawStopDateTime>,
    stop_point: Option<RawStopPoint>,
    links: Option<Vec<RawLink>>,
}

#[allow(dead_code)]
#[derive(Deserialize)]
struct RawDisplayInformations {
    direction: Option<String>,
    label: Option<String>,
    code: Option<String>,
    color: Option<String>,
    commercial_mode: Option<String>,
    network: Option<String>,
    text_color: Option<String>,
    name: Option<String>,
    headsign: Option<String>,
}

#[allow(dead_code)]
#[derive(Deserialize)]
struct RawStopDateTime {
    departure_date_time: Option<String>,
    base_departure_date_time: Option<String>,
    stop_point: Option<RawStopPointRef>,
}

#[allow(dead_code)]
#[derive(Deserialize)]
struct RawStopPointRef {
    id: Option<String>,
    name: Option<String>,
}

#[allow(dead_code)]
#[derive(Deserialize)]
struct RawStopPoint {
    id: Option<String>,
    name: Option<String>,
    stop_area: Option<RawStopAreaRef>,
}

#[allow(dead_code)]
#[derive(Deserialize)]
struct RawStopAreaRef {
    id: Option<String>,
}

#[allow(dead_code)]
fn raw_to_slim_value(dep: RawDeparture) -> Value {
    let slim_di = dep
        .display_informations
        .map(|info| {
            json!({
                "direction": info.direction,
                "label": info.label,
                "code": info.code,
                "color": info.color,
                "commercial_mode": info.commercial_mode,
                "network": info.network,
                "text_color": info.text_color,
                "name": info.name,
                "headsign": info.headsign,
            })
        })
        .unwrap_or(Value::Null);

    let slim_sdt = dep
        .stop_date_time
        .map(|s| {
            let mut obj = serde_json::Map::new();
            if let Some(dt) = s.departure_date_time {
                obj.insert("departure_date_time".to_string(), Value::String(dt));
            }
            if let Some(bdt) = s.base_departure_date_time {
                obj.insert("base_departure_date_time".to_string(), Value::String(bdt));
            }
            if let Some(sp) = s.stop_point.filter(|p| p.id.is_some()) {
                obj.insert(
                    "stop_point".to_string(),
                    json!({
                        "id": sp.id,
                        "name": sp.name,
                    }),
                );
            }
            Value::Object(obj)
        })
        .unwrap_or(Value::Null);

    let mut root = serde_json::Map::new();
    root.insert("display_informations".to_string(), slim_di);
    root.insert("stop_date_time".to_string(), slim_sdt);

    if let Some(sp) = dep.stop_point {
        let mut sp_obj = serde_json::Map::new();
        if let Some(id) = sp.id {
            sp_obj.insert("id".to_string(), Value::String(id));
        }
        if let Some(name) = sp.name {
            sp_obj.insert("name".to_string(), Value::String(name));
        }
        if let Some(sa_id) = sp.stop_area.and_then(|sa| sa.id) {
            sp_obj.insert("stop_area".to_string(), json!({ "id": sa_id }));
        }
        root.insert("stop_point".to_string(), Value::Object(sp_obj));
    }

    if let Some(vj_id) = dep
        .links
        .into_iter()
        .flatten()
        .find(|l| l.link_type.as_deref() == Some("vehicle_journey"))
        .and_then(|l| l.id)
    {
        root.insert("vehicle_journey_id".to_string(), Value::String(vj_id));
    }

    Value::Object(root)
}

async fn update_cache(state: &Arc<AppState>, stop_id: &str, departures: Vec<Arc<Value>>) {
    let ts = now_ms();
    let mut updated_ids = vec![stop_id.to_string()];

    {
        let mut cache = state.departures.write().await;
        cache.insert(
            stop_id.to_string(),
            DepartureCacheEntry {
                data: departures.clone(),
                timestamp: ts,
                source: "on-demand".to_string(),
            },
        );

        if stop_id.starts_with("stop_area:") && !departures.is_empty() {
            let mut grouped: HashMap<String, Vec<Arc<Value>>> = HashMap::new();
            for dep in &departures {
                if let Some(sp_id) = dep.pointer("/stop_point/id").and_then(|v| v.as_str()) {
                    grouped
                        .entry(sp_id.to_string())
                        .or_default()
                        .push(Arc::clone(dep));
                }
            }
            for (sp_id, deps) in grouped {
                updated_ids.push(sp_id.clone());
                cache.insert(
                    sp_id,
                    DepartureCacheEntry {
                        data: deps,
                        timestamp: ts,
                        source: "on-demand".to_string(),
                    },
                );
            }
        }
        enforce_departures_cap(&mut cache, ts);
    }

    for id in updated_ids {
        let _ = state.stop_update_tx.send(id);
    }
}

fn enforce_departures_cap(cache: &mut HashMap<String, DepartureCacheEntry>, now: u64) {
    let cap = max_departures_cache_entries();
    if cache.len() <= cap {
        return;
    }
    cache.retain(|_, v| {
        let max_age = if v.source == "global" {
            3 * 60 * 1000
        } else {
            15 * 60 * 1000
        };
        now.saturating_sub(v.timestamp) < max_age
    });
    if cache.len() > cap {
        let mut entries: Vec<(String, u64)> = cache
            .iter()
            .map(|(k, v)| (k.clone(), v.timestamp))
            .collect();
        entries.sort_by_key(|(_, ts)| *ts);
        let to_remove = cache.len() - cap;
        for (k, _) in entries.into_iter().take(to_remove) {
            cache.remove(&k);
        }
    }
}

async fn refresh_stop(state: &Arc<AppState>, stop_id: &str) {
    if stop_id.contains("stop_area:") && stop_id.contains(":C") {
        return;
    }

    let (notify, is_leader) = {
        let mut in_flight = state.in_flight_stops.lock().await;
        if let Some(existing) = in_flight.get(stop_id) {
            (Arc::clone(existing), false)
        } else {
            let n = Arc::new(Notify::new());
            in_flight.insert(stop_id.to_string(), Arc::clone(&n));
            (n, true)
        }
    };

    if !is_leader {
        notify.notified().await;
        return;
    }

    let Some(monitoring_ref) = live_trains::siri::to_siri_monitoring_ref(stop_id) else {
        return;
    };

    let now = now_ms();
    let topo = topology::idf_topology();
    let mut deps: Vec<Value> = Vec::new();
    let mut siri_ok = false;

    match live_trains::siri::fetch_siri_unitary_stop(state, &monitoring_ref).await {
        Ok(visits) => {
            siri_ok = true;
            deps = live_trains::siri::siri_visits_to_navitia_departures(&visits, stop_id, topo);

            // Alimenter aussi le registre LiveTrains + cache disque fiches horaires sans requête supplémentaire
            let st_clone = Arc::clone(state);
            let visits_for_trains: Vec<(Option<String>, Value)> =
                visits.into_iter().map(|v| (None, v)).collect();
            tokio::spawn(async move {
                live_trains::siri::ingest_unitary_visits_into_live_trains(
                    &st_clone,
                    visits_for_trains,
                    now,
                )
                .await;
            });
        }
        Err(err) => {
            state
                .log("WARN", &format!("⚠️ [SIRI Unitary] {}: {}", stop_id, err))
                .await;
        }
    }

    // Fallback horaires théoriques pour toute ligne/direction absente du temps réel
    if let Some(sched) = theoretical::theoretical_schedule() {
        let mut covered: HashSet<(String, String)> = HashSet::new();
        let mut resolved_stop_name: Option<String> = topo.stop_name_by_id(stop_id).map(|s| s.to_string());
        for d in &deps {
            let line = d
                .pointer("/display_informations/label")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .to_uppercase();
            let dir = d
                .pointer("/display_informations/direction")
                .and_then(|v| v.as_str())
                .map(topology::normalize_stop_name)
                .unwrap_or_default();
            if !line.is_empty() && !dir.is_empty() {
                covered.insert((line, dir));
            }
            if resolved_stop_name.is_none() {
                if let Some(sn) = d.pointer("/stop_point/name").and_then(|v| v.as_str()) {
                    if !sn.trim().is_empty() {
                        resolved_stop_name = Some(sn.to_string());
                    }
                }
            }
        }
        if let Some(stop_name) = resolved_stop_name {
            let overlay = state.disruptions.read().await.clone();
            let theo_deps = sched.lookup_departures(&stop_name, now, &covered, &overlay, 24);
            if !theo_deps.is_empty() {
                deps.extend(theo_deps);
            }
        }
    }

    if siri_ok || !deps.is_empty() {
        let arc_deps: Vec<Arc<Value>> = deps.into_iter().map(Arc::new).collect();
        update_cache(state, stop_id, arc_deps).await;
    } else {
        let has_existing = state.departures.read().await.contains_key(stop_id);
        if !has_existing {
            update_cache(state, stop_id, Vec::new()).await;
        }
    }

    {
        let mut in_flight = state.in_flight_stops.lock().await;
        in_flight.remove(stop_id);
    }
    notify.notify_waiters();
}

#[allow(dead_code)]
async fn ingest_global_departures(state: &Arc<AppState>, departures: Vec<RawDeparture>) {
    if departures.is_empty() {
        return;
    }

    let mut by_stop: HashMap<String, Vec<Arc<Value>>> = HashMap::new();
    let total = departures.len();

    for dep in departures {
        let arc_dep = Arc::new(raw_to_slim_value(dep));
        let sp_id = arc_dep
            .pointer("/stop_point/id")
            .and_then(|v| v.as_str())
            .map(|s| s.to_string());
        let sa_id = arc_dep
            .pointer("/stop_point/stop_area/id")
            .and_then(|v| v.as_str())
            .map(|s| s.to_string());

        if let Some(id) = sp_id {
            by_stop.entry(id).or_default().push(Arc::clone(&arc_dep));
        }
        if let Some(id) = sa_id {
            by_stop.entry(id).or_default().push(arc_dep);
        }
    }

    let now = now_ms();
    let mut updated_ids = Vec::new();

    {
        let mut cache = state.departures.write().await;
        for (stop_id, deps) in by_stop {
            if let Some(existing) = cache.get(&stop_id) {
                if existing.source == "on-demand" && now.saturating_sub(existing.timestamp) < 20_000 {
                    continue;
                }
            }
            cache.insert(
                stop_id.clone(),
                DepartureCacheEntry {
                    data: deps,
                    timestamp: now,
                    source: "global".to_string(),
                },
            );
            updated_ids.push(stop_id);
        }
        enforce_departures_cap(&mut cache, now);
    }

    state
        .log(
            "INFO",
            &format!(
                "💾 [Global Ingest] Mis à jour {} arrêt(s) ({} départs traités)",
                updated_ids.len(),
                total
            ),
        )
        .await;

    for id in updated_ids {
        let _ = state.stop_update_tx.send(id);
    }
}

async fn refresh_active_stops(state: Arc<AppState>) {
    let active_ids: Vec<String> = {
        let counts = state.active_stop_counts.lock().await;
        counts.keys().cloned().collect()
    };
    if active_ids.is_empty() {
        return;
    }

    let now = now_ms();
    let active_ttl_ms = state.config.read().await.active_refresh_secs * 1000;
    let expired: Vec<String> = {
        let cache = state.departures.read().await;
        active_ids
            .into_iter()
            .filter(|id| match cache.get(id) {
                None => true,
                Some(c) => c.source != "global" && now.saturating_sub(c.timestamp) >= active_ttl_ms,
            })
            .collect()
    };

    if expired.is_empty() {
        return;
    }

    let futures = expired.into_iter().map(|id| {
        let state = Arc::clone(&state);
        async move { refresh_stop(&state, &id).await }
    });
    join_all(futures).await;
    state.live_trains_notify.notify_one();
}

// ============================================================
// Cache disque persistant (async + purge RAM)
// ============================================================
async fn load_persistent_cache(state: &Arc<AppState>) {
    match tokio::fs::read_to_string(&state.cache_file).await {
        Ok(content) => {
            let parsed_res = tokio::task::spawn_blocking(move || {
                serde_json::from_str::<HashMap<String, DepartureCacheEntry>>(&content)
            })
            .await;
            match parsed_res {
                Ok(Ok(parsed)) => {
                    let count = parsed.len();
                    *state.departures.write().await = parsed;
                    state
                        .log(
                            "INFO",
                            &format!("💾 [Persistent Cache] {} arrêts restaurés.", count),
                        )
                        .await;
                }
                Ok(Err(e)) => {
                    state
                        .log(
                            "ERROR",
                            &format!("❌ [Persistent Cache] Parse error: {}", e),
                        )
                        .await;
                }
                Err(e) => {
                    state
                        .log(
                            "ERROR",
                            &format!("❌ [Persistent Cache] Task error: {}", e),
                        )
                        .await;
                }
            }
        }
        Err(_) => {
            state
                .log(
                    "INFO",
                    "💾 [Persistent Cache] Aucun cache disque trouvé, démarrage à vide.",
                )
                .await;
        }
    }
}

async fn save_persistent_cache(state: &Arc<AppState>) {
    if ram_only_cache() {
        return;
    }
    let now = now_ms();
    let max_global_age_ms = 3 * 60 * 1000;
    let max_ondemand_age_ms = 15 * 60 * 1000;
    let snapshot: HashMap<String, DepartureCacheEntry>;
    let purged: usize;

    {
        let mut cache = state.departures.write().await;
        let before = cache.len();
        cache.retain(|_, v| {
            let max_age = if v.source == "global" {
                max_global_age_ms
            } else {
                max_ondemand_age_ms
            };
            now.saturating_sub(v.timestamp) < max_age
        });
        enforce_departures_cap(&mut cache, now);
        purged = before.saturating_sub(cache.len());
        snapshot = cache.clone();
    }

    {
        let mut jc = state.journeys_cache.write().await;
        jc.retain(|_, (ts, _)| now.saturating_sub(*ts) < 60_000);
    }
    let _expired_tt = state.timetable_cache.remove_expired(now).await;

    let snapshot_len = snapshot.len();
    let json_res = tokio::task::spawn_blocking(move || serde_json::to_vec(&snapshot)).await;
    if let Ok(Ok(json_bytes)) = json_res {
        let tmp_file = state.cache_file.with_extension("json.tmp");
        match tokio::fs::write(&tmp_file, &json_bytes).await {
            Ok(_) => {
                if let Err(e) = tokio::fs::rename(&tmp_file, &state.cache_file).await {
                    state
                        .log(
                            "ERROR",
                            &format!("❌ [Persistent Cache] Rename échoué: {}", e),
                        )
                        .await;
                } else {
                    state
                        .log(
                            "INFO",
                            &format!(
                                "💾 [Persistent Cache] Sauvegarde effectuée ({} conservés, {} expirés purgés).",
                                snapshot_len,
                                purged
                            ),
                        )
                        .await;
                }
            }
            Err(e) => {
                state
                    .log(
                        "ERROR",
                        &format!("❌ [Persistent Cache] Sauvegarde échouée: {}", e),
                    )
                    .await;
            }
        }
    }
}

// ============================================================
// Ascenseurs
// ============================================================
async fn refresh_elevators_from_api(state: &Arc<AppState>) {
    if state
        .is_refreshing_elevators
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        state
            .log("INFO", "⏳ [Elevators] Refresh déjà en cours, ignoré.")
            .await;
        return;
    }

    state
        .log(
            "INFO",
            "🔄 [Elevators 3x/jour] Vérification et actualisation des ascenseurs...",
        )
        .await;
    let url = "https://data.iledefrance-mobilites.fr/api/explore/v2.1/catalog/datasets/etat-des-ascenseurs/exports/csv?delimiter=%3B";

    let resp = state
        .http
        .get(url)
        .header("User-Agent", "FlowServer/1.0")
        .header("apiKey", &state.api_key)
        .timeout(Duration::from_secs(15))
        .send()
        .await;

    match resp {
        Ok(r) if r.status().is_success() => {
            if let Ok(csv_text) = r.text().await {
                let line_count = csv_text.lines().filter(|l| !l.trim().is_empty()).count();
                if line_count > 50 {
                    let csv_for_parse = csv_text.clone();
                    let parsed = tokio::task::spawn_blocking(move || parse_elevators_csv(&csv_for_parse))
                        .await
                        .ok()
                        .flatten();

                    if let Some(db) = parsed {
                        let tmp_file = state.elevators_cache_file.with_extension("csv.tmp");
                        if tokio::fs::write(&tmp_file, csv_text.as_bytes()).await.is_ok() {
                            let _ = tokio::fs::rename(&tmp_file, &state.elevators_cache_file).await;
                        }
                        *state.elevators.write().await = db;
                        state
                            .log(
                                "INFO",
                                &format!(
                                    "✅ [Elevators 3x/jour] Mise à jour réussie ({} ascenseurs).",
                                    line_count.saturating_sub(1)
                                ),
                            )
                            .await;
                    } else {
                        state
                            .log(
                                "WARN",
                                "⚠️ [Elevators 3x/jour] CSV invalide après parsing, base existante conservée.",
                            )
                            .await;
                    }
                } else {
                    state
                        .log(
                            "INFO",
                            &format!(
                                "ℹ️ [Elevators 3x/jour] Peu de données ({} lignes), base conservée.",
                                line_count
                            ),
                        )
                        .await;
                }
            }
        }
        Ok(r) => {
            state
                .log(
                    "WARN",
                    &format!("⚠️ [Elevators 3x/jour] API status {}", r.status()),
                )
                .await;
        }
        Err(e) => {
            state
                .log(
                    "WARN",
                    &format!("⚠️ [Elevators 3x/jour] Erreur réseau: {}", e),
                )
                .await;
        }
    }

    state.is_refreshing_elevators.store(false, Ordering::SeqCst);
}

// ============================================================
// WebSocket Handler
// ============================================================
#[derive(Clone)]
struct DepartureSub {
    stop_ids: Vec<String>,
    line: String,
    direction: String,
}

async fn add_stop_interest(state: &Arc<AppState>, stop_ids: &[String]) {
    let mut counts = state.active_stop_counts.lock().await;
    for id in stop_ids {
        *counts.entry(id.clone()).or_insert(0) += 1;
    }
}

async fn remove_stop_interest(state: &Arc<AppState>, stop_ids: &[String]) {
    let mut counts = state.active_stop_counts.lock().await;
    for id in stop_ids {
        if let Some(c) = counts.get_mut(id) {
            if *c > 1 {
                *c -= 1;
            } else {
                counts.remove(id);
            }
        }
    }
}

fn dedup_and_sort_departures(deps: Vec<Arc<Value>>) -> Vec<Arc<Value>> {
    let mut seen = HashSet::new();
    let mut unique = Vec::new();
    for dep in deps {
        let time = dep
            .pointer("/stop_date_time/departure_date_time")
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let line_label = dep
            .pointer("/display_informations/label")
            .or_else(|| dep.pointer("/display_informations/code"))
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let direction = dep
            .pointer("/display_informations/direction")
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let key = format!("{}-{}-{}", line_label, direction, time);
        if seen.insert(key) {
            unique.push(dep);
        }
    }
    unique.sort_by(|a, b| {
        let ta = a
            .pointer("/stop_date_time/departure_date_time")
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let tb = b
            .pointer("/stop_date_time/departure_date_time")
            .and_then(|v| v.as_str())
            .unwrap_or("");
        ta.cmp(tb)
    });
    unique
}

async fn build_subscription_payload(
    state: &Arc<AppState>,
    dep_sub: &Option<DepartureSub>,
    station_sub: &Option<Vec<String>>,
) -> Option<String> {
    let mut all_deps = Vec::new();
    let is_station: bool;

    {
        let cache = state.departures.read().await;
        if let Some(sub) = dep_sub {
            is_station = false;
            for id in &sub.stop_ids {
                if let Some(entry) = cache.get(id) {
                    all_deps.extend(entry.data.iter().cloned());
                }
            }
            let norm_line = |s: &str| -> String {
                match s.trim().to_uppercase().as_str() {
                    "3B" | "M3BIS" => "3BIS".to_string(),
                    "7B" | "M7BIS" => "7BIS".to_string(),
                    other => other.to_string(),
                }
            };
            let target_line = norm_line(&sub.line);
            all_deps.retain(|d| {
                let d_line = d
                    .pointer("/display_informations/label")
                    .or_else(|| d.pointer("/display_informations/code"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let d_dir = d
                    .pointer("/display_informations/direction")
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                norm_line(d_line) == target_line && (d_dir.contains(&sub.direction) || sub.direction.contains(d_dir))
            });
        } else if let Some(stop_ids) = station_sub {
            is_station = true;
            for id in stop_ids {
                if let Some(entry) = cache.get(id) {
                    all_deps.extend(entry.data.iter().cloned());
                }
            }
        } else {
            return None;
        }
    }

    if all_deps.is_empty() {
        return None;
    }

    let unique = dedup_and_sort_departures(all_deps);
    let msg_type = if is_station {
        "station_update"
    } else {
        "departure_update"
    };
    Some(
        json!({
            "type": msg_type,
            "timestamp": Utc::now().to_rfc3339(),
            "data": { "departures": unique },
        })
        .to_string(),
    )
}

async fn ws_handler(
    ws: WebSocketUpgrade,
    State(state): State<Arc<AppState>>,
) -> impl IntoResponse {
    ws.on_upgrade(move |socket| handle_socket(socket, state))
}

async fn handle_socket(socket: WebSocket, state: Arc<AppState>) {
    let count = state.connected_clients.fetch_add(1, Ordering::SeqCst) + 1;
    state
        .log("INFO", &format!("🔌 Nouveau client WebSocket (Total: {})", count))
        .await;

    let (mut sender, mut receiver) = socket.split();
    let (out_tx, mut out_rx) = mpsc::unbounded_channel::<Message>();

    if let Some(push) = state.traffic.read().await.serialized_push.clone() {
        let _ = out_tx.send(Message::Text(push));
    }

    let writer_task = tokio::spawn(async move {
        while let Some(msg) = out_rx.recv().await {
            if sender.send(msg).await.is_err() {
                break;
            }
        }
    });

    let mut traffic_rx = state.traffic_tx.subscribe();
    let mut stop_rx = state.stop_update_tx.subscribe();
    let mut live_trains_rx = state.live_trains_tx.subscribe();
    let mut shutdown_rx = state.shutdown_tx.subscribe();
    let mut dep_sub: Option<DepartureSub> = None;
    let mut station_sub: Option<Vec<String>> = None;
    let mut ping_interval = tokio::time::interval(Duration::from_secs(30));
    ping_interval.tick().await;
    let mut awaiting_pong = false;
    let mut push_deadline: Option<tokio::time::Instant> = None;

    loop {
        tokio::select! {
            _ = shutdown_rx.recv() => {
                let _ = out_tx.send(Message::Close(None));
                break;
            }
            _ = ping_interval.tick() => {
                if awaiting_pong {
                    break;
                }
                awaiting_pong = true;
                if out_tx.send(Message::Ping(Vec::new())).is_err() {
                    break;
                }
            }
            _ = async {
                match push_deadline {
                    Some(deadline) => tokio::time::sleep_until(deadline).await,
                    None => std::future::pending::<()>().await,
                }
            }, if push_deadline.is_some() => {
                push_deadline = None;
                if let Some(payload) = build_subscription_payload(&state, &dep_sub, &station_sub).await {
                    if out_tx.send(Message::Text(payload)).is_err() {
                        break;
                    }
                }
            }
            res = traffic_rx.recv() => {
                match res {
                    Ok(payload) => {
                        if out_tx.send(Message::Text(payload)).is_err() {
                            break;
                        }
                    }
                    Err(broadcast::error::RecvError::Lagged(_)) => {
                        if let Some(push) = state.traffic.read().await.serialized_push.clone() {
                            if out_tx.send(Message::Text(push)).is_err() {
                                break;
                            }
                        }
                    }
                    Err(broadcast::error::RecvError::Closed) => break,
                }
            }
            res = stop_rx.recv() => {
                match res {
                    Ok(updated_stop) => {
                        let interested = dep_sub.as_ref().map(|s| s.stop_ids.contains(&updated_stop)).unwrap_or(false)
                            || station_sub.as_ref().map(|s| s.contains(&updated_stop)).unwrap_or(false);
                        if interested {
                            push_deadline = Some(tokio::time::Instant::now() + Duration::from_millis(300));
                        }
                    }
                    Err(broadcast::error::RecvError::Lagged(_)) => {
                        if dep_sub.is_some() || station_sub.is_some() {
                            push_deadline = Some(tokio::time::Instant::now() + Duration::from_millis(300));
                        }
                    }
                    Err(broadcast::error::RecvError::Closed) => break,
                }
            }
            res = live_trains_rx.recv() => {
                match res {
                    Ok(payload) => {
                        if out_tx.send(Message::Text(payload)).is_err() {
                            break;
                        }
                    }
                    Err(broadcast::error::RecvError::Lagged(_)) => {
                        // Le client rattrapera via GET /api/live-trains?since=...&epoch=...
                    }
                    Err(broadcast::error::RecvError::Closed) => break,
                }
            }
            msg_opt = receiver.next() => {
                match msg_opt {
                    Some(Ok(Message::Pong(_))) => {
                        awaiting_pong = false;
                    }
                    Some(Ok(Message::Text(text))) => {
                        if let Ok(val) = serde_json::from_str::<Value>(&text) {
                            let msg_type = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
                            match msg_type {
                                "request_refresh" => {
                                    let st = Arc::clone(&state);
                                    tokio::spawn(async move { auto_refresh(st).await; });
                                }
                                "subscribe_departures" => {
                                    if let Some(data) = val.get("data") {
                                        let stop_ids: Vec<String> = data.get("stopIds").and_then(|v| v.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(|s| s.to_string())).collect()).unwrap_or_default();
                                        let line = data.get("line").and_then(|v| v.as_str()).unwrap_or("").to_string();
                                        let direction = data.get("direction").and_then(|v| v.as_str()).unwrap_or("").to_string();
                                        if !stop_ids.is_empty() {
                                            if let Some(old) = &dep_sub {
                                                remove_stop_interest(&state, &old.stop_ids).await;
                                            }
                                            add_stop_interest(&state, &stop_ids).await;
                                            dep_sub = Some(DepartureSub { stop_ids: stop_ids.clone(), line, direction });
                                            if let Some(payload) = build_subscription_payload(&state, &dep_sub, &station_sub).await {
                                                let _ = out_tx.send(Message::Text(payload));
                                            }
                                            trigger_expired_stops(&state, &stop_ids).await;
                                        }
                                    }
                                }
                                "unsubscribe_departures" => {
                                    if let Some(old) = dep_sub.take() {
                                        remove_stop_interest(&state, &old.stop_ids).await;
                                    }
                                }
                                "subscribe_station" => {
                                    if let Some(stop_ids) = val.pointer("/data/stopIds").and_then(|v| v.as_array()) {
                                        let ids: Vec<String> = stop_ids.iter().filter_map(|x| x.as_str().map(|s| s.to_string())).collect();
                                        if !ids.is_empty() {
                                            if let Some(old) = &station_sub {
                                                remove_stop_interest(&state, old).await;
                                            }
                                            add_stop_interest(&state, &ids).await;
                                            station_sub = Some(ids.clone());
                                            if let Some(payload) = build_subscription_payload(&state, &dep_sub, &station_sub).await {
                                                let _ = out_tx.send(Message::Text(payload));
                                            }
                                            trigger_expired_stops(&state, &ids).await;
                                        }
                                    }
                                }
                                "unsubscribe_station" => {
                                    if let Some(old) = station_sub.take() {
                                        remove_stop_interest(&state, &old).await;
                                    }
                                }
                                _ => {}
                            }
                        }
                    }
                    Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break,
                    _ => {}
                }
            }
        }
    }

    if let Some(old) = dep_sub {
        remove_stop_interest(&state, &old.stop_ids).await;
    }
    if let Some(old) = station_sub {
        remove_stop_interest(&state, &old).await;
    }
    writer_task.abort();
    let remaining = state.connected_clients.fetch_sub(1, Ordering::SeqCst).saturating_sub(1);
    state
        .log("INFO", &format!("🔌 Client déconnecté. Restant: {}", remaining))
        .await;
}

async fn trigger_expired_stops(state: &Arc<AppState>, stop_ids: &[String]) {
    let now = now_ms();
    let active_ttl_ms = state.config.read().await.active_refresh_secs * 1000;
    let cache = state.departures.read().await;
    for id in stop_ids {
        let expired = match cache.get(id) {
            None => true,
            Some(c) => c.source != "global" && now.saturating_sub(c.timestamp) >= active_ttl_ms,
        };
        if expired {
            let st = Arc::clone(state);
            let sid = id.clone();
            tokio::spawn(async move {
                refresh_stop(&st, &sid).await;
            });
        }
    }
}

// ============================================================
// REST Endpoints
// ============================================================
async fn get_logs(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    check_admin_auth(&state, &headers).await?;
    let logs = state.logs.lock().await;
    let vec: Vec<String> = logs.iter().cloned().collect();
    Ok(Json(json!({ "logs": vec })))
}

async fn get_health(State(state): State<Arc<AppState>>) -> Json<Value> {
    let tc = state.traffic.read().await;
    let cfg = state.config.read().await.clone();
    let cache_age = if tc.timestamp > 0 {
        format!("{}s", (now_ms().saturating_sub(tc.timestamp)) / 1000)
    } else {
        "empty".to_string()
    };
    let live_trains_count = state.live_trains.read().await.active_count(now_ms());
    let timetables_cached = state.timetable_cache.count().await;
    let now = now_ms();
    Json(json!({
        "status": "ok",
        "engine": "rust",
        "timestamp": Utc::now().to_rfc3339(),
        "connectedClients": state.connected_clients.load(Ordering::SeqCst),
        "live_trains_count": live_trains_count,
        "timetables_cached_on_disk": timetables_cached,
        "lastUpdate": tc.last_full_update.clone().unwrap_or_else(|| "pas encore".to_string()),
        "cacheAge": cache_age,
        "trafficInterval": format!("{}s", cfg.traffic_refresh_secs),
        "globalRailInterval": format!("{}s", cfg.global_rail_interval_secs),
        "activeRefreshInterval": format!("{}s", cfg.active_refresh_secs),
        "quotas": quota::all_quotas_snapshot(now),
        "regional_quotas": state.regional.quotas_snapshot(now),
        "referentials": state.referentials.status_snapshot(),
    }))
}

// ============================================================
// Admin Web Server & API (verrouillé par ADMIN_ACCESS_KEY)
// ============================================================
fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn client_rate_key(headers: &HeaderMap, scope: &str) -> String {
    let ip = headers
        .get("x-forwarded-for")
        .or_else(|| headers.get("x-real-ip"))
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.split(',').next())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("global");
    format!("{}:{}", scope, ip)
}

async fn check_admin_rate_limit(
    state: &AppState,
    headers: &HeaderMap,
    scope: &str,
    max_requests: u32,
    window_secs: u64,
) -> Result<(), (StatusCode, Json<Value>)> {
    let key = client_rate_key(headers, scope);
    let now = passkey::now_secs();
    let mut limiter = state.admin_rate_limiter.lock().await;
    if limiter.len() > 1000 {
        limiter.retain(|_, (_, win_start)| now.saturating_sub(*win_start) < window_secs);
    }
    let entry = limiter.entry(key).or_insert((0, now));
    if now.saturating_sub(entry.1) >= window_secs {
        *entry = (1, now);
        return Ok(());
    }
    if entry.0 >= max_requests {
        return Err((
            StatusCode::TOO_MANY_REQUESTS,
            Json(json!({ "error": "Trop de tentatives, réessayez dans quelques instants" })),
        ));
    }
    entry.0 += 1;
    Ok(())
}

fn extract_admin_token(headers: &HeaderMap) -> Option<&str> {
    headers
        .get("x-admin-key")
        .and_then(|v| v.to_str().ok())
        .or_else(|| {
            headers
                .get(header::AUTHORIZATION)
                .and_then(|v| v.to_str().ok())
                .and_then(|s| s.strip_prefix("Bearer "))
        })
}

async fn check_admin_auth(state: &AppState, headers: &HeaderMap) -> Result<(), (StatusCode, Json<Value>)> {
    let Some(token) = extract_admin_token(headers) else {
        if state.admin_key.as_deref().filter(|s| !s.is_empty()).is_none() {
            return Err((
                StatusCode::SERVICE_UNAVAILABLE,
                Json(json!({ "error": "ADMIN_ACCESS_KEY non configurée sur le serveur" })),
            ));
        }
        return Err((
            StatusCode::UNAUTHORIZED,
            Json(json!({ "error": "Clé d'accès manquante" })),
        ));
    };

    if let Some(expected) = state.admin_key.as_deref().filter(|s| !s.is_empty()) {
        if constant_time_eq(token.as_bytes(), expected.as_bytes()) {
            return Ok(());
        }
    }

    let now = passkey::now_secs();
    {
        let sessions = state.admin_sessions.read().await;
        if sessions.get(token).is_some_and(|&exp| exp > now) {
            return Ok(());
        }
    }

    check_admin_rate_limit(state, headers, "admin_auth_fail", 20, 60).await?;

    Err((
        StatusCode::UNAUTHORIZED,
        Json(json!({ "error": "Clé d'accès ou session invalide" })),
    ))
}

async fn post_admin_logout(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> Json<Value> {
    if let Some(token) = extract_admin_token(&headers) {
        let mut sessions = state.admin_sessions.write().await;
        sessions.remove(token);
    }
    Json(json!({ "ok": true }))
}

async fn load_runtime_config(path: &PathBuf) -> RuntimeConfig {
    match tokio::fs::read_to_string(path).await {
        Ok(content) => serde_json::from_str::<RuntimeConfig>(&content).unwrap_or_default(),
        Err(_) => RuntimeConfig::default(),
    }
}

async fn save_runtime_config(path: &PathBuf, cfg: &RuntimeConfig) -> Result<(), String> {
    let data = serde_json::to_string_pretty(cfg).map_err(|e| e.to_string())?;
    let tmp_path = path.with_extension("json.tmp");
    tokio::fs::write(&tmp_path, data)
        .await
        .map_err(|e| e.to_string())?;
    tokio::fs::rename(&tmp_path, path)
        .await
        .map_err(|e| e.to_string())
}

async fn get_admin_page() -> Html<&'static str> {
    Html(include_str!("admin.html"))
}

async fn get_admin_status(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    check_admin_auth(&state, &headers).await?;

    let cfg = state.config.read().await.clone();
    let tc = state.traffic.read().await;
    let cache_age = if tc.timestamp > 0 {
        format!("{}s", (now_ms().saturating_sub(tc.timestamp)) / 1000)
    } else {
        "empty".to_string()
    };
    let disruptions_count = tc.disruptions.len();
    drop(tc);

    let cached_stops = state.departures.read().await.len();
    let screen_messages_count = state.screen_messages.read().await.messages.len();
    let active_subscriptions = state.active_stop_counts.lock().await.len();
    let elevators_total = state.elevators.read().await.total_lifts;
    let live_trains_count = state.live_trains.read().await.active_count(now_ms());
    let timetables_cached_on_disk = state.timetable_cache.count().await;
    let logs: Vec<String> = state.logs.lock().await.iter().cloned().collect();
    let passkeys: Vec<Value> = state
        .passkeys
        .read()
        .await
        .iter()
        .map(|p| json!({ "id": p.id, "label": p.label, "created_at": p.created_at }))
        .collect();
    let now = now_ms();

    Ok(Json(json!({
        "config": cfg,
        "passkeys": passkeys,
        "quotas": quota::all_quotas_snapshot(now),
        "regional_quotas": state.regional.quotas_snapshot(now),
        "referentials": state.referentials.status_snapshot(),
        "stats": {
            "connected_clients": state.connected_clients.load(Ordering::SeqCst),
            "disruptions_count": disruptions_count,
            "cached_stops": cached_stops,
            "screen_messages_count": screen_messages_count,
            "active_subscriptions": active_subscriptions,
            "elevators_total": elevators_total,
            "live_trains_count": live_trains_count,
            "timetables_cached_on_disk": timetables_cached_on_disk,
            "cache_age": cache_age,
        },
        "logs": logs,
    })))
}

async fn post_admin_config(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(payload): Json<RuntimeConfig>,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    check_admin_auth(&state, &headers).await?;

    if !(5..=3600).contains(&payload.traffic_refresh_secs)
        || !(5..=3600).contains(&payload.global_rail_interval_secs)
        || !(5..=300).contains(&payload.active_refresh_secs)
        || !(5..=3600).contains(&payload.screen_messages_interval_secs)
        || !(15..=3600).contains(&payload.siri_global_interval_secs)
        || !(1..=72).contains(&payload.elevators_refresh_hours)
    {
        return Err((
            StatusCode::BAD_REQUEST,
            Json(json!({ "error": "Valeurs hors limites autorisées (trafic/global: 5-3600s, actifs: 5-300s, ascenseurs: 1-72h)" })),
        ));
    }

    {
        let mut cfg = state.config.write().await;
        *cfg = payload.clone();
    }
    if let Err(e) = save_runtime_config(&state.config_file, &payload).await {
        state
            .log("ERROR", &format!("❌ [Admin] Erreur sauvegarde config: {}", e))
            .await;
    }

    state.config_notify.notify_waiters();
    state
        .log(
            "INFO",
            &format!(
                "⚙️ [Admin] Config mise à jour: trafic={}s (on={}), global={}s (on={}), actifs={}s, ascenseurs={}h",
                payload.traffic_refresh_secs,
                payload.traffic_enabled,
                payload.global_rail_interval_secs,
                payload.global_rail_enabled,
                payload.active_refresh_secs,
                payload.elevators_refresh_hours
            ),
        )
        .await;

    Ok(Json(json!({ "ok": true, "config": payload })))
}

async fn post_admin_trigger(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    AxumPath(action): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    check_admin_auth(&state, &headers).await?;

    let st = Arc::clone(&state);
    let msg = match action.as_str() {
        "traffic" => {
            tokio::spawn(async move { auto_refresh(st).await });
            "Refresh trafic déclenché"
        }
        "screen_messages" => {
            tokio::spawn(async move { refresh_screen_messages(st).await });
            "Refresh messages écrans déclenché"
        }
        "global_rail" => {
            return Err((
                StatusCode::BAD_REQUEST,
                Json(json!({ "error": "Polling global Navitia désactivé (quota NavitiaGeneric réservé à /api/itinerary)" })),
            ));
        }
        "siri_global" => {
            tokio::spawn(async move { live_trains::siri::refresh_siri_global(st).await });
            "Refresh SIRI Global déclenché"
        }
        "siri_unitary" => {
            tokio::spawn(async move { live_trains::siri::refresh_siri_unitary_key_stops(st).await });
            "Refresh SIRI Unitary déclenché"
        }
        "referentials" => {
            tokio::spawn(async move { st.referentials.sync_if_due(&st.http, &st.api_key).await });
            "Sync référentiels déclenchée"
        }
        "elevators" => {
            tokio::spawn(async move { refresh_elevators_from_api(&st).await });
            "Refresh ascenseurs déclenché"
        }
        "save_cache" => {
            tokio::spawn(async move { save_persistent_cache(&st).await });
            "Sauvegarde du cache déclenchée"
        }
        _ => {
            return Err((
                StatusCode::BAD_REQUEST,
                Json(json!({ "error": "Action inconnue" })),
            ));
        }
    };

    state.log("INFO", &format!("⚡ [Admin] {}", msg)).await;
    Ok(Json(json!({ "ok": true, "message": msg })))
}

async fn insert_pending_challenge(
    state: &AppState,
    challenge: String,
    ttl_secs: u64,
) -> Result<(), (StatusCode, Json<Value>)> {
    let now = passkey::now_secs();
    let mut challenges = state.pending_challenges.lock().await;
    challenges.retain(|_, exp| *exp > now);
    if challenges.len() >= MAX_PENDING_CHALLENGES {
        return Err((
            StatusCode::TOO_MANY_REQUESTS,
            Json(json!({ "error": "Trop de challenges en attente, réessayez plus tard" })),
        ));
    }
    challenges.insert(challenge, now + ttl_secs);
    Ok(())
}

async fn post_passkey_register_start(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    check_admin_auth(&state, &headers).await?;

    let challenge = passkey::random_b64url(32);
    insert_pending_challenge(&state, challenge.clone(), 300).await?;

    let exclude: Vec<Value> = state
        .passkeys
        .read()
        .await
        .iter()
        .map(|p| json!({ "type": "public-key", "id": p.id }))
        .collect();

    Ok(Json(json!({
        "challenge": challenge,
        "rp": { "id": state.rp_id, "name": "FlowServer Admin" },
        "user": {
            "id": "Zmxvdy1hZG1pbg",
            "name": format!("admin@{}", state.rp_id),
            "displayName": "FlowServer Admin"
        },
        "pubKeyCredParams": [{ "type": "public-key", "alg": -7 }],
        "timeout": 60000,
        "excludeCredentials": exclude,
        "authenticatorSelection": {
            "residentKey": "required",
            "requireResidentKey": true,
            "userVerification": "preferred",
            "authenticatorAttachment": "platform"
        },
        "attestation": "none"
    })))
}

async fn post_passkey_register_finish(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(payload): Json<passkey::RegisterFinishPayload>,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    check_admin_auth(&state, &headers).await?;

    let stored = {
        let mut challenges = state.pending_challenges.lock().await;
        passkey::verify_registration(&payload, &state.rp_id, &state.rp_origin, &mut challenges)
    }
    .map_err(|e| (StatusCode::BAD_REQUEST, Json(json!({ "error": e }))))?;

    let keys_snapshot = {
        let mut keys = state.passkeys.write().await;
        keys.retain(|k| k.id != stored.id);
        keys.push(stored.clone());
        keys.clone()
    };
    let _ = passkey::save_passkeys(&state.passkeys_file, &keys_snapshot).await;

    state
        .log("INFO", &format!("🔑 [Admin] Passkey enregistrée ({})", stored.label))
        .await;
    Ok(Json(json!({ "ok": true, "id": stored.id, "label": stored.label })))
}

async fn post_passkey_login_start(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    check_admin_rate_limit(&state, &headers, "passkey_login_start", 15, 60).await?;
    let challenge = passkey::random_b64url(32);
    insert_pending_challenge(&state, challenge.clone(), 300).await?;

    Ok(Json(json!({
        "challenge": challenge,
        "rpId": state.rp_id,
        "allowCredentials": [],
        "userVerification": "preferred",
        "timeout": 60000
    })))
}

async fn post_passkey_login_finish(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(payload): Json<passkey::LoginFinishPayload>,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    check_admin_rate_limit(&state, &headers, "passkey_login_finish", 15, 60).await?;
    let keys_snapshot = {
        let mut keys = state.passkeys.write().await;
        let Some(stored) = keys.iter_mut().find(|k| k.id == payload.id) else {
            return Err((
                StatusCode::NOT_FOUND,
                Json(json!({ "error": "Passkey inconnue sur ce serveur" })),
            ));
        };

        {
            let mut challenges = state.pending_challenges.lock().await;
            passkey::verify_assertion(
                &payload,
                stored,
                &state.rp_id,
                &state.rp_origin,
                &mut challenges,
            )
        }
        .map_err(|e| (StatusCode::UNAUTHORIZED, Json(json!({ "error": e }))))?;

        keys.clone()
    };

    let _ = passkey::save_passkeys(&state.passkeys_file, &keys_snapshot).await;

    let token = passkey::random_hex(32);
    let now = passkey::now_secs();
    {
        let mut sessions = state.admin_sessions.write().await;
        sessions.retain(|_, exp| *exp > now);
        sessions.insert(token.clone(), now + 24 * 3600);
    }

    state.log("INFO", "🔓 [Admin] Connexion par Passkey réussie").await;
    Ok(Json(json!({ "ok": true, "token": token })))
}

async fn delete_passkey(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    AxumPath(id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    check_admin_auth(&state, &headers).await?;

    let keys_snapshot = {
        let mut keys = state.passkeys.write().await;
        let before = keys.len();
        keys.retain(|k| k.id != id);
        if keys.len() == before {
            return Err((
                StatusCode::NOT_FOUND,
                Json(json!({ "error": "Passkey introuvable" })),
            ));
        }
        keys.clone()
    };
    let _ = passkey::save_passkeys(&state.passkeys_file, &keys_snapshot).await;
    state.log("INFO", "🗑️ [Admin] Passkey supprimée").await;
    Ok(Json(json!({ "ok": true })))
}

#[derive(Deserialize)]
struct ScreenMessagesQuery {
    #[serde(rename = "lineId")]
    line_id: Option<String>,
}

async fn get_screen_messages(
    State(state): State<Arc<AppState>>,
    Query(query): Query<ScreenMessagesQuery>,
) -> impl IntoResponse {
    let sc = state.screen_messages.read().await;
    if let Some(filter) = query.line_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        let norm = filter.trim_start_matches("line:IDFM:").trim_end_matches(':');
        let filtered: Vec<&Value> = sc
            .messages
            .iter()
            .filter(|m| m.get("lineId").and_then(|v| v.as_str()) == Some(norm))
            .collect();
        return Json(json!({
            "timestamp": sc.last_update,
            "count": filtered.len(),
            "messages": filtered,
        }))
        .into_response();
    }
    if let Some(bytes) = &sc.serialized_rest {
        return (
            StatusCode::OK,
            [(header::CONTENT_TYPE, "application/json")],
            bytes.clone(),
        )
            .into_response();
    }
    Json(json!({ "count": 0, "messages": [] })).into_response()
}

async fn get_traffic(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let tc = state.traffic.read().await;
    if let Some(bytes) = &tc.serialized_rest {
        return (
            StatusCode::OK,
            [(header::CONTENT_TYPE, "application/json")],
            bytes.clone(),
        )
            .into_response();
    }
    (
        StatusCode::SERVICE_UNAVAILABLE,
        Json(json!({ "error": "Données pas encore disponibles, premier refresh en cours..." })),
    )
        .into_response()
}

#[derive(Deserialize)]
struct DeparturesQuery {
    force: Option<String>,
}

async fn get_departures(
    AxumPath(raw_id): AxumPath<String>,
    Query(query): Query<DeparturesQuery>,
    State(state): State<Arc<AppState>>,
) -> impl IntoResponse {
    let mut station_id = raw_id;
    if station_id.contains("stop_area") {
        if !station_id.starts_with("stop_area:") {
            station_id = format!("stop_area:{}", station_id);
        }
    } else if !station_id.starts_with("stop_point:") {
        station_id = format!("stop_point:{}", station_id);
    }

    if station_id.contains("stop_area:") && station_id.contains(":C") {
        return Json(json!({ "departures": [] }));
    }

    let now = now_ms();
    let (has_cache, is_global, age_ms) = {
        let cache = state.departures.read().await;
        match cache.get(&station_id) {
            None => (false, false, 0),
            Some(c) => (true, c.source == "global", now.saturating_sub(c.timestamp)),
        }
    };

    if !has_cache {
        refresh_stop(&state, &station_id).await;
    } else if !is_global {
        if query.force.as_deref() == Some("true") && age_ms >= 15_000 {
            refresh_stop(&state, &station_id).await;
        } else if age_ms >= 30_000 {
            let st = Arc::clone(&state);
            let sid = station_id.clone();
            tokio::spawn(async move {
                refresh_stop(&st, &sid).await;
            });
        }
    } else if age_ms >= 120_000 {
        let st = Arc::clone(&state);
        let sid = station_id.clone();
        tokio::spawn(async move {
            refresh_stop(&st, &sid).await;
        });
    }

    let cache = state.departures.read().await;
    if let Some(entry) = cache.get(&station_id) {
        let unique = dedup_and_sort_departures(entry.data.clone());
        return Json(json!({ "departures": unique }));
    }
    Json(json!({ "departures": [] }))
}

#[derive(Deserialize, Default)]
struct VehicleJourneyQuery {
    force: Option<bool>,
}

#[allow(dead_code)]
fn parse_navitia_vehicle_journey(raw: &Value, fallback_vj_id: &str) -> Value {
    let vj = raw
        .get("vehicle_journeys")
        .and_then(|v| v.as_array())
        .and_then(|arr| arr.first());
    let resolved_vj_id = vj
        .and_then(|j| j.get("id"))
        .and_then(|v| v.as_str())
        .unwrap_or(fallback_vj_id);

    #[derive(Default)]
    struct ImpactedStopOverride {
        base_arrival_time: Option<String>,
        base_departure_time: Option<String>,
        amended_arrival_time: Option<String>,
        amended_departure_time: Option<String>,
        is_deleted: bool,
    }

    let vj_disruption_ids: HashSet<String> = vj
        .and_then(|j| j.get("disruptions"))
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|d| d.get("id").and_then(|v| v.as_str()).map(|s| s.to_string()))
                .collect()
        })
        .unwrap_or_default();

    let mut overrides_by_sp_id: HashMap<String, ImpactedStopOverride> = HashMap::new();
    let mut overrides_by_name: HashMap<String, ImpactedStopOverride> = HashMap::new();

    if let Some(disruptions) = raw.get("disruptions").and_then(|v| v.as_array()) {
        for d in disruptions {
            let d_id = d.get("id").and_then(|v| v.as_str()).unwrap_or("");
            let matches_vj_id_list = !vj_disruption_ids.is_empty() && vj_disruption_ids.contains(d_id);
            let Some(impacted_objects) = d.get("impacted_objects").and_then(|v| v.as_array()) else {
                continue;
            };
            for io in impacted_objects {
                let pt_id = io
                    .pointer("/pt_object/id")
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let matches_pt = pt_id == resolved_vj_id || pt_id == fallback_vj_id;
                if !matches_vj_id_list && !matches_pt && !vj_disruption_ids.is_empty() {
                    continue;
                }
                let Some(impacted_stops) = io.get("impacted_stops").and_then(|v| v.as_array()) else {
                    continue;
                };
                for imp in impacted_stops {
                    let effect = imp
                        .get("stop_time_effect")
                        .and_then(|v| v.as_str())
                        .unwrap_or("");
                    let arr_status = imp
                        .get("arrival_status")
                        .and_then(|v| v.as_str())
                        .unwrap_or("");
                    let dep_status = imp
                        .get("departure_status")
                        .and_then(|v| v.as_str())
                        .unwrap_or("");
                    let is_deleted = effect.eq_ignore_ascii_case("deleted")
                        || arr_status.eq_ignore_ascii_case("deleted")
                        || dep_status.eq_ignore_ascii_case("deleted");

                    let base_arr = imp
                        .get("base_arrival_time")
                        .and_then(|v| v.as_str())
                        .map(|s| s.to_string());
                    let base_dep = imp
                        .get("base_departure_time")
                        .and_then(|v| v.as_str())
                        .map(|s| s.to_string());
                    let amend_arr = imp
                        .get("amended_arrival_time")
                        .and_then(|v| v.as_str())
                        .map(|s| s.to_string());
                    let amend_dep = imp
                        .get("amended_departure_time")
                        .and_then(|v| v.as_str())
                        .map(|s| s.to_string());

                    if let Some(sp_id) = imp.pointer("/stop_point/id").and_then(|v| v.as_str()) {
                        let entry = overrides_by_sp_id.entry(sp_id.to_string()).or_default();
                        if base_arr.is_some() { entry.base_arrival_time = base_arr.clone(); }
                        if base_dep.is_some() { entry.base_departure_time = base_dep.clone(); }
                        if amend_arr.is_some() { entry.amended_arrival_time = amend_arr.clone(); }
                        if amend_dep.is_some() { entry.amended_departure_time = amend_dep.clone(); }
                        if is_deleted { entry.is_deleted = true; }
                    }
                    if let Some(sp_name) = imp.pointer("/stop_point/name").and_then(|v| v.as_str()) {
                        let entry = overrides_by_name.entry(sp_name.to_lowercase()).or_default();
                        if base_arr.is_some() { entry.base_arrival_time = base_arr; }
                        if base_dep.is_some() { entry.base_departure_time = base_dep; }
                        if amend_arr.is_some() { entry.amended_arrival_time = amend_arr; }
                        if amend_dep.is_some() { entry.amended_departure_time = amend_dep; }
                        if is_deleted { entry.is_deleted = true; }
                    }
                }
            }
        }
    }

    let mut stops = Vec::new();
    if let Some(stop_times) = vj.and_then(|j| j.get("stop_times")).and_then(|s| s.as_array()) {
        for st in stop_times {
            let sp = st.get("stop_point");
            let id = sp
                .and_then(|p| p.get("id"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let name = sp
                .and_then(|p| p.get("name"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let stop_area_id = sp
                .and_then(|p| p.get("stop_area"))
                .and_then(|sa| sa.get("id"))
                .and_then(|v| v.as_str())
                .map(|s| s.to_string());
            let lat = sp
                .and_then(|p| p.get("coord"))
                .and_then(|c| c.get("lat"))
                .and_then(|v| v.as_str().and_then(|s| s.parse::<f64>().ok()).or_else(|| v.as_f64()));
            let lon = sp
                .and_then(|p| p.get("coord"))
                .and_then(|c| c.get("lon"))
                .and_then(|v| v.as_str().and_then(|s| s.parse::<f64>().ok()).or_else(|| v.as_f64()));

            let ov = overrides_by_sp_id
                .get(&id)
                .or_else(|| overrides_by_name.get(&name.to_lowercase()));

            let st_arr = st.get("arrival_time").and_then(|v| v.as_str()).map(|s| s.to_string());
            let st_dep = st.get("departure_time").and_then(|v| v.as_str()).map(|s| s.to_string());
            let st_base_arr = st.get("base_arrival_time").and_then(|v| v.as_str()).map(|s| s.to_string());
            let st_base_dep = st.get("base_departure_time").and_then(|v| v.as_str()).map(|s| s.to_string());

            let rt_arr = ov.and_then(|o| o.amended_arrival_time.clone()).or_else(|| st_arr.clone());
            let rt_dep = ov.and_then(|o| o.amended_departure_time.clone()).or_else(|| st_dep.clone());
            let base_arr = ov.and_then(|o| o.base_arrival_time.clone()).or(st_base_arr).or(st_arr);
            let base_dep = ov.and_then(|o| o.base_departure_time.clone()).or(st_base_dep).or(st_dep);

            // skipped_stop dans Navitia stop_times = arrêt volontairement non desservi (express/semi-direct)
            // deleted_stop = arrêt supprimé en temps réel via disruption (stop_time_effect == "deleted")
            let is_skipped = st.get("skipped_stop").and_then(|v| v.as_bool()).unwrap_or(false);
            let is_deleted = ov.map(|o| o.is_deleted).unwrap_or(false);

            stops.push(json!({
                "id": id,
                "stop_area_id": stop_area_id,
                "name": name,
                "lat": lat,
                "lon": lon,
                "arrival_time": rt_arr,
                "departure_time": rt_dep,
                "base_arrival_time": base_arr,
                "base_departure_time": base_dep,
                "skipped_stop": is_skipped,
                "deleted_stop": is_deleted,
            }));
        }
    }

    json!({
        "id": resolved_vj_id,
        "name": vj.and_then(|j| j.get("name")).and_then(|v| v.as_str()),
        "headsign": vj.and_then(|j| j.get("headsign")).and_then(|v| v.as_str()),
        "stops": stops,
    })
}

pub(crate) async fn fetch_or_get_vehicle_journey(state: &Arc<AppState>, vj_id: &str, _force: bool) -> Option<Value> {
    state
        .timetable_cache
        .get_json(vj_id, now_ms())
        .await
        .map(|arc| (*arc).clone())
}

#[derive(Deserialize, Default)]
struct LiveTrainsQuery {
    simulate: Option<bool>,
    since: Option<u64>,
    epoch: Option<String>,
}

async fn get_vehicle_journey(
    AxumPath(raw_id): AxumPath<String>,
    Query(query): Query<VehicleJourneyQuery>,
    State(state): State<Arc<AppState>>,
) -> impl IntoResponse {
    let vj_id = raw_id.trim().to_string();
    if vj_id.is_empty() {
        return Json(json!({ "id": vj_id, "stops": [] }));
    }
    if vj_id.starts_with("sim_") {
        let sim_payload = live_trains::simulator::build_simulated_live_trains(None, None);
        if let Some(trains) = sim_payload.get("trains").and_then(|v| v.as_array()) {
            if let Some(found) = trains.iter().find(|t| t.get("id").and_then(|v| v.as_str()) == Some(vj_id.as_str())) {
                let stops = found.get("stops").cloned().unwrap_or_else(|| json!([]));
                return Json(json!({ "id": vj_id, "stops": stops }));
            }
        }
        return Json(json!({ "id": vj_id, "stops": [] }));
    }
    if let Some(data) = fetch_or_get_vehicle_journey(&state, &vj_id, query.force.unwrap_or(false)).await {
        return Json(data);
    }
    Json(json!({ "id": vj_id, "stops": [] }))
}

#[allow(dead_code)]
pub(crate) fn classify_transport_type(mode_raw: &str) -> Option<&'static str> {
    let lower = mode_raw.to_lowercase();
    if lower.contains("bus") {
        return None;
    }
    if lower.contains("metro") || lower.contains("métro") || lower.contains("subway") {
        return Some("metro");
    }
    if lower.contains("rer") || lower.contains("rapidtransit") {
        return Some("rer");
    }
    if lower.contains("tram") {
        return Some("tram");
    }
    if lower.contains("train") || lower.contains("transilien") || lower.contains("localtrain") {
        return Some("transilien");
    }
    if lower.contains("cable") || lower.contains("câble") || lower.contains("funicular") {
        return Some("cable");
    }
    None
}

async fn get_live_trains(
    Query(query): Query<LiveTrainsQuery>,
    State(state): State<Arc<AppState>>,
) -> impl IntoResponse {
    if query.simulate.unwrap_or(false) {
        return Json(live_trains::simulator::build_simulated_live_trains(
            query.since,
            query.epoch.as_deref(),
        ));
    }
    let reg = state.live_trains.read().await;
    Json(reg.build_response(query.since, query.epoch.as_deref(), now_ms()))
}

async fn get_llm_status(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    Json(state.lm_studio.status_json().await)
}

async fn get_llm_traffic(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    Json(state.lm_studio.traffic_json().await)
}

async fn get_llm_live_trains(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    Json(state.lm_studio.trains_json().await)
}

async fn get_llm_compare(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    Json(state.lm_studio.compare_json().await)
}

async fn post_llm_trigger(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    state.lm_studio.trigger_cycle();
    (
        StatusCode::ACCEPTED,
        Json(json!({ "status": "triggered", "model": state.lm_studio.config.model })),
    )
}

#[derive(Deserialize, Default)]
struct DelayPredictionQuery {
    line: Option<String>,
}

async fn get_delay_predictions(
    Query(query): Query<DelayPredictionQuery>,
    State(state): State<Arc<AppState>>,
) -> impl IntoResponse {
    let records = state.live_trains.read().await.active_records(now_ms());
    Json(prediction::build_delay_predictions(&records, query.line.as_deref()))
}

async fn get_itinerary(
    Query(params): Query<Vec<(String, String)>>,
    State(state): State<Arc<AppState>>,
) -> impl IntoResponse {
    let from = params.iter().find(|(k, _)| k == "from").map(|(_, v)| v.as_str());
    let to = params.iter().find(|(k, _)| k == "to").map(|(_, v)| v.as_str());
    let datetime = params
        .iter()
        .find(|(k, _)| k == "datetime")
        .map(|(_, v)| v.clone());

    if from.is_none() || to.is_none() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "error": "Paramètres 'from' et 'to' requis" })),
        );
    }

    let mut req_params: Vec<(String, String)> = Vec::new();
    let mut has_count = false;
    let mut has_depth = false;
    for (k, v) in params {
        if k == "count" {
            has_count = true;
        }
        if k == "depth" {
            has_depth = true;
        }
        if k == "forbidden_uris" {
            req_params.push(("forbidden_uris[]".to_string(), v));
        } else {
            req_params.push((k, v));
        }
    }
    if !has_count {
        req_params.push(("count".to_string(), "5".to_string()));
    }
    if !has_depth {
        req_params.push(("depth".to_string(), "3".to_string()));
    }

    let url = match reqwest::Url::parse_with_params(&format!("{}/journeys", NAVITIA_BASE), &req_params)
    {
        Ok(u) => u.to_string(),
        Err(e) => {
            return (
                StatusCode::BAD_REQUEST,
                Json(json!({ "error": e.to_string() })),
            )
        }
    };

    let now = now_ms();
    {
        let cache = state.journeys_cache.read().await;
        if let Some((ts, cached)) = cache.get(&url) {
            if now.saturating_sub(*ts) < 60_000 {
                return (StatusCode::OK, Json(cached.clone()));
            }
        }
    }

    match navitia_fetch(&state, &url).await {
        Ok(mut data) => {
            let disruptions: Vec<Value> = state
                .traffic
                .read()
                .await
                .disruptions
                .iter()
                .map(|d| (**d).clone())
                .collect();
            enrich_itinerary(&mut data, &disruptions, datetime.as_deref());
            {
                let mut cache = state.journeys_cache.write().await;
                let cap = max_journeys_cache_entries();
                if cache.len() >= cap {
                    cache.retain(|_, (ts, _)| now.saturating_sub(*ts) < 60_000);
                }
                while cache.len() >= cap {
                    if let Some(oldest_key) = cache
                        .iter()
                        .min_by_key(|(_, (ts, _))| *ts)
                        .map(|(k, _)| k.clone())
                    {
                        cache.remove(&oldest_key);
                    } else {
                        break;
                    }
                }
                cache.insert(url, (now, data.clone()));
            }
            (StatusCode::OK, Json(data))
        }
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "error": e })),
        ),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ElevatorsQuery {
    name: Option<String>,
    stop_area_id: Option<String>,
    lat: Option<f64>,
    lon: Option<f64>,
}

async fn get_elevators(
    AxumPath(station_id): AxumPath<String>,
    Query(query): Query<ElevatorsQuery>,
    State(state): State<Arc<AppState>>,
) -> Json<Value> {
    let db = state.elevators.read().await;
    let mut matched_lifts = None;
    let mut matched_name = query
        .name
        .clone()
        .unwrap_or_else(|| station_id.clone());

    if let Some(sa) = &query.stop_area_id {
        let clean: String = sa
            .split("IDFM:")
            .last()
            .unwrap_or(sa)
            .chars()
            .filter(|c| c.is_ascii_digit())
            .collect();
        if !clean.is_empty() {
            matched_lifts = db.zdc_map.get(&clean).cloned();
        }
    }

    if matched_lifts.is_none() && !station_id.is_empty() {
        let after_idfm = station_id.split("IDFM:").last().unwrap_or(&station_id);
        let before_underscore = after_idfm.split('_').next().unwrap_or(after_idfm);
        let clean: String = before_underscore
            .chars()
            .filter(|c| c.is_ascii_digit())
            .collect();
        if !clean.is_empty() {
            matched_lifts = db.zdc_map.get(&clean).cloned();
        }
    }

    if matched_lifts.is_none() {
        for candidate in [query.name.as_deref(), Some(station_id.as_str())]
            .into_iter()
            .flatten()
        {
            let norm = normalize_string(candidate);
            if !norm.is_empty() {
                if let Some(lifts) = db.name_map.get(&norm) {
                    matched_lifts = Some(lifts.clone());
                    break;
                }
            }
        }
    }

    if matched_lifts.is_none() {
        if let (Some(q_lat), Some(q_lon)) = (query.lat, query.lon) {
            let mut closest_dist = f64::INFINITY;
            for item in &db.coords_list {
                let d = get_distance_meters(q_lat, q_lon, item.lat, item.lon);
                if d < closest_dist && d <= 450.0 {
                    closest_dist = d;
                    matched_lifts = Some(item.lifts.clone());
                    matched_name = item.name.clone();
                }
            }
        }
    }

    if let Some(lifts) = matched_lifts.filter(|l| !l.is_empty()) {
        if !lifts[0].zdcname.is_empty() {
            matched_name = lifts[0].zdcname.clone();
        }
        let mut functional = 0usize;
        let details: Vec<Value> = lifts
            .iter()
            .map(|l| {
                let is_avail = l.liftstatus == "available" || l.liftstate == "1";
                if is_avail {
                    functional += 1;
                }
                json!({
                    "id": l.liftid,
                    "name": l.privateelevatorid,
                    "situation": l.liftsituation,
                    "direction": l.liftdirection,
                    "status": l.liftstatus,
                    "isAvailable": is_avail,
                    "reason": l.liftreason,
                    "lastUpdate": l.liftstateupdate,
                    "mode": l.liftmode,
                })
            })
            .collect();

        return Json(json!({
            "status": "success",
            "hasEquipments": true,
            "stationName": matched_name,
            "lastUpdate": db.last_update,
            "elevators": {
                "functional": functional,
                "total": lifts.len(),
                "details": details
            },
            "escalators": { "functional": 0, "total": 0 }
        }));
    }

    Json(json!({
        "status": "success",
        "hasEquipments": false,
        "stationName": matched_name,
        "lastUpdate": db.last_update,
        "elevators": { "functional": 0, "total": 0, "details": [] },
        "escalators": { "functional": 0, "total": 0 }
    }))
}

#[derive(Deserialize)]
struct RegionalDeparturesQuery {
    #[serde(alias = "stopIds")]
    stop_ids: Option<String>,
    #[serde(alias = "stationName")]
    station_name: Option<String>,
}

async fn get_cities(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    Json(json!({
        "cities": state.regional.supported_cities()
    }))
}

async fn get_regional_departures(
    State(state): State<Arc<AppState>>,
    AxumPath(city): AxumPath<String>,
    Query(query): Query<RegionalDeparturesQuery>,
) -> impl IntoResponse {
    let stop_ids: Vec<String> = query
        .stop_ids
        .unwrap_or_default()
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();

    match state
        .regional
        .fetch_city_departures(&city, &stop_ids, query.station_name.as_deref())
        .await
    {
        Ok(departures) => (
            StatusCode::OK,
            Json(json!({
                "city": city,
                "departures": departures
            })),
        )
            .into_response(),
        Err(err) => (
            StatusCode::BAD_REQUEST,
            Json(json!({ "error": err })),
        )
            .into_response(),
    }
}

async fn get_regional_traffic(
    State(state): State<Arc<AppState>>,
    AxumPath(city): AxumPath<String>,
) -> impl IntoResponse {
    match state.regional.fetch_city_traffic(&city).await {
        Ok(alerts) => (
            StatusCode::OK,
            Json(json!({
                "city": city,
                "alerts": alerts
            })),
        )
            .into_response(),
        Err(err) => (
            StatusCode::BAD_REQUEST,
            Json(json!({ "error": err })),
        )
            .into_response(),
    }
}

async fn get_sncf_departures(
    State(state): State<Arc<AppState>>,
    AxumPath(uic): AxumPath<String>,
) -> impl IntoResponse {
    let departures = state.regional.fetch_sncf_departures(&uic).await;
    Json(json!({
        "uic": uic,
        "attribution": "Données SNCF (ODbL), via Train Nomade & SNCF Open Data",
        "departures": departures
    }))
}

async fn get_sncf_traffic(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let alerts = state.regional.fetch_sncf_traffic().await;
    Json(json!({
        "network": "SNCF",
        "alerts": alerts
    }))
}

async fn get_sncf_elevators(
    State(state): State<Arc<AppState>>,
    AxumPath(uic): AxumPath<String>,
) -> impl IntoResponse {
    Json(state.regional.fetch_sncf_elevators(&uic).await)
}

fn regional_payload_to_timetables(payload: &regional::ServerLiveTrainsPayload, now: u64) -> Vec<StoredTimetable> {
    payload
        .trains
        .iter()
        .filter(|t| t.stops.len() >= 2)
        .map(|t| {
            let stops: Vec<LiveStop> = t
                .stops
                .iter()
                .map(|s| LiveStop {
                    id: s.id.clone(),
                    stop_area_id: s.stop_area_id.clone(),
                    name: s.name.clone(),
                    lat: s.lat,
                    lon: s.lon,
                    arrival_time: s.arrival_time.clone(),
                    departure_time: s.departure_time.clone(),
                    base_arrival_time: s.base_arrival_time.clone(),
                    base_departure_time: s.base_departure_time.clone(),
                    skipped_stop: s.skipped_stop.unwrap_or(false),
                    deleted_stop: s.deleted_stop.unwrap_or(false),
                })
                .collect();
            let fp = live_trains::validator::compute_train_fingerprint(t.mission_code.as_deref(), &stops);
            StoredTimetable {
                id: t.vehicle_journey_id.clone(),
                live_id: t.id.clone(),
                line_code: t.line_code.clone(),
                transport_type: t.transport_type.clone(),
                name: Some(t.line_code.clone()),
                headsign: t.mission_code.clone().or_else(|| Some(t.terminus_name.clone())),
                origin_name: t.origin_name.clone(),
                terminus_name: t.terminus_name.clone(),
                expires_at_ms: t.expires_at_ms.unwrap_or(now + 120_000),
                updated_at_ms: now,
                fingerprint: fp,
                stops,
            }
        })
        .collect()
}

async fn get_regional_live_trains(
    State(state): State<Arc<AppState>>,
    AxumPath(city): AxumPath<String>,
) -> impl IntoResponse {
    match state.regional.fetch_city_live_trains(&city).await {
        Ok(payload) => {
            let timetables = regional_payload_to_timetables(&payload, now_ms());
            if !timetables.is_empty() {
                let tc = Arc::clone(&state.timetable_cache);
                tokio::spawn(async move {
                    tc.put_batch(timetables).await;
                });
            }
            (StatusCode::OK, Json(json!(payload))).into_response()
        }
        Err(err) => (
            StatusCode::BAD_REQUEST,
            Json(json!({ "error": err })),
        )
            .into_response(),
    }
}

async fn get_sncf_live_trains(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let payload = state.regional.fetch_sncf_live_trains().await;
    let timetables = regional_payload_to_timetables(&payload, now_ms());
    if !timetables.is_empty() {
        let tc = Arc::clone(&state.timetable_cache);
        tokio::spawn(async move {
            tc.put_batch(timetables).await;
        });
    }
    Json(payload)
}

async fn refresh_theoretical_live_trains(state: &Arc<AppState>) {
    let Some(sched) = theoretical::theoretical_schedule() else {
        return;
    };
    let now = now_ms();
    let overlay = state.disruptions.read().await.clone();
    let pairs = sched.active_trains(now, &overlay);

    let mut recs = Vec::with_capacity(pairs.len());
    let mut timetables = Vec::with_capacity(pairs.len());
    for (r, tt) in pairs {
        recs.push(r);
        timetables.push(tt);
    }

    if !timetables.is_empty() {
        let _ = state.timetable_cache.put_batch(timetables).await;
    }

    let topo = topology::idf_topology();
    let delta = {
        let mut reg = state.live_trains.write().await;
        reg.reconcile_source_with_overlay(
            live_trains::model::TrainSource::Theoretical,
            recs,
            now,
            topo,
            &overlay,
        )
    };
    if !delta.is_empty() {
        let _ = state.live_trains_tx.send(delta.to_ws_payload());
    }
}

#[tokio::main]
async fn main() {
    let _ = dotenvy::dotenv();

    let port: u16 = std::env::var("PORT")
        .ok()
        .and_then(|p| p.parse().ok())
        .unwrap_or(3001);
    let api_key = std::env::var("IDFM_API_KEY").expect("IDFM_API_KEY manquante");
    let admin_key = std::env::var("ADMIN_ACCESS_KEY")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let rp_id = std::env::var("WEBAUTHN_RP_ID")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "apiflow.hd.free.fr".to_string());
    let rp_origin = std::env::var("WEBAUTHN_ORIGIN")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| format!("https://{}", rp_id));

    let cache_dir = PathBuf::from("cache");
    let _ = tokio::fs::create_dir_all(&cache_dir).await;

    let (traffic_tx, _) = broadcast::channel(16);
    let (stop_update_tx, _) = broadcast::channel(4096);
    let (live_trains_tx, _) = broadcast::channel(64);
    let (shutdown_tx, _) = broadcast::channel(4);
    let live_trains_notify = Arc::new(Notify::new());

    let cache_file = cache_dir.join("cache_departures.json");
    let config_file = cache_dir.join("admin_config.json");
    let passkeys_file = cache_dir.join("admin_passkeys.json");
    let elevators_file = PathBuf::from("etat-des-ascenseurs.csv");
    let elevators_cache_file = cache_dir.join("cache_etat_des_ascenseurs.csv");

    let initial_config = load_runtime_config(&config_file).await;
    let initial_passkeys = passkey::load_passkeys(&passkeys_file).await;
    let initial_elevators =
        load_elevators_from_disk(&elevators_cache_file, &elevators_file).unwrap_or_default();

    let http_client = Client::builder()
        .pool_max_idle_per_host(64)
        .tcp_nodelay(true)
        .build()
        .unwrap_or_else(|_| Client::new());
    let regional_keys = regional::RegionalKeys::from_env();
    let regional_state = Arc::new(regional::RegionalState::new(http_client.clone(), regional_keys));
    let lm_studio_state = Arc::new(lm_studio::LmStudioState::new(http_client.clone()));
    let referentials_state = Arc::new(referentials::ReferentialsState::new(cache_dir.join("referentials")));
    let timetable_cache = Arc::new(TimetableDiskCache::new(cache_dir.join("timetables")));
    let restored_tt = timetable_cache.init_from_disk(now_ms()).await;

    let state = Arc::new(AppState {
        http: http_client,
        api_key,
        admin_key,
        rp_id,
        rp_origin,
        passkeys: RwLock::new(initial_passkeys),
        passkeys_file,
        pending_challenges: Mutex::new(HashMap::new()),
        admin_sessions: RwLock::new(HashMap::new()),
        admin_rate_limiter: Mutex::new(HashMap::new()),
        config: RwLock::new(initial_config),
        config_notify: Notify::new(),
        config_file,
        navitia_sem: Arc::new(Semaphore::new(max_concurrent_requests())),
        traffic: RwLock::new(TrafficCache::default()),
        screen_messages: RwLock::new(ScreenMessagesCache::default()),
        is_refreshing_traffic: AtomicBool::new(false),
        is_refreshing_screens: AtomicBool::new(false),
        is_refreshing_elevators: AtomicBool::new(false),
        departures: RwLock::new(HashMap::new()),
        journeys_cache: RwLock::new(HashMap::new()),
        live_trains: RwLock::new(LiveTrainsRegistry::new(now_ms())),
        timetable_cache,
        live_trains_tx,
        live_trains_notify,
        disruptions: RwLock::new(disruptions::DisruptionOverlay::default()),
        referentials: referentials_state,
        in_flight_stops: Mutex::new(HashMap::new()),
        active_stop_counts: Mutex::new(HashMap::new()),
        elevators: RwLock::new(initial_elevators),
        traffic_tx,
        stop_update_tx,
        shutdown_tx,
        connected_clients: AtomicUsize::new(0),
        logs: Mutex::new(VecDeque::with_capacity(max_log_lines().min(4096))),
        cache_file,
        elevators_cache_file,
        regional: regional_state,
        lm_studio: lm_studio_state,
    });

    load_persistent_cache(&state).await;
    let total_lifts = state.elevators.read().await.total_lifts;
    state
        .log(
            "INFO",
            &format!(
                "🚀 FlowServer (Rust) démarré sur 0.0.0.0:{} ({} ascenseurs, {} fiches horaires disque)",
                port, total_lifts, restored_tt
            ),
        )
        .await;

    // Tâches en arrière-plan (intervalles dynamiques + arrêt gracieux)
    {
        let st = Arc::clone(&state);
        let mut shutdown_rx = st.shutdown_tx.subscribe();
        tokio::spawn(async move {
            if st.config.read().await.traffic_enabled {
                auto_refresh(Arc::clone(&st)).await;
            }
            loop {
                let (secs, enabled) = {
                    let c = st.config.read().await;
                    (c.traffic_refresh_secs, c.traffic_enabled)
                };
                tokio::select! {
                    _ = shutdown_rx.recv() => break,
                    _ = tokio::time::sleep(Duration::from_secs(secs)) => {
                        if enabled {
                            auto_refresh(Arc::clone(&st)).await;
                        }
                    }
                    _ = st.config_notify.notified() => {}
                }
            }
        });
    }
    {
        let st = Arc::clone(&state);
        let mut shutdown_rx = st.shutdown_tx.subscribe();
        tokio::spawn(async move {
            loop {
                let secs = st.config.read().await.active_refresh_secs;
                tokio::select! {
                    _ = shutdown_rx.recv() => break,
                    _ = tokio::time::sleep(Duration::from_secs(secs)) => {
                        refresh_active_stops(Arc::clone(&st)).await;
                    }
                    _ = st.config_notify.notified() => {}
                }
            }
        });
    }
    {
        let st = Arc::clone(&state);
        let mut shutdown_rx = st.shutdown_tx.subscribe();
        tokio::spawn(async move {
            if st.config.read().await.screen_messages_enabled {
                refresh_screen_messages(Arc::clone(&st)).await;
            }
            loop {
                let (secs, enabled) = {
                    let c = st.config.read().await;
                    (c.screen_messages_interval_secs, c.screen_messages_enabled)
                };
                tokio::select! {
                    _ = shutdown_rx.recv() => break,
                    _ = tokio::time::sleep(Duration::from_secs(secs)) => {
                        if enabled {
                            refresh_screen_messages(Arc::clone(&st)).await;
                        }
                    }
                    _ = st.config_notify.notified() => {}
                }
            }
        });
    }
    {
        let st = Arc::clone(&state);
        let mut shutdown_rx = st.shutdown_tx.subscribe();
        tokio::spawn(async move {
            tokio::select! {
                _ = shutdown_rx.recv() => return,
                _ = tokio::time::sleep(Duration::from_secs(5)) => {}
            }
            refresh_elevators_from_api(&st).await;
            loop {
                let hours = st.config.read().await.elevators_refresh_hours;
                tokio::select! {
                    _ = shutdown_rx.recv() => break,
                    _ = tokio::time::sleep(Duration::from_secs(hours * 3600)) => {
                        refresh_elevators_from_api(&st).await;
                    }
                    _ = st.config_notify.notified() => {}
                }
            }
        });
    }
    {
        let st = Arc::clone(&state);
        let mut shutdown_rx = st.shutdown_tx.subscribe();
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(CACHE_SAVE_INTERVAL_SECS));
            interval.tick().await;
            loop {
                tokio::select! {
                    _ = shutdown_rx.recv() => break,
                    _ = interval.tick() => {
                        save_persistent_cache(&st).await;
                    }
                }
            }
        });
    }
    // Tâche de purge rapide (toutes les 5s) : supprime les trains 2 min après leur arrivée effective
    {
        let st = Arc::clone(&state);
        let mut shutdown_rx = st.shutdown_tx.subscribe();
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(5));
            interval.tick().await;
            let mut tick_count = 0u64;
            loop {
                tokio::select! {
                    _ = shutdown_rx.recv() => break,
                    _ = interval.tick() => {
                        let now = now_ms();
                        let maybe_delta = {
                            let mut reg = st.live_trains.write().await;
                            reg.prune_expired(now)
                        };
                        if let Some(delta) = maybe_delta {
                            if !delta.is_empty() {
                                let _ = st.live_trains_tx.send(delta.to_ws_payload());
                            }
                        }
                        tick_count += 1;
                        if tick_count % 12 == 0 {
                            let _ = st.timetable_cache.remove_expired(now).await;
                        }
                    }
                }
            }
        });
    }
    // Tâche SIRI Global (estimated-timetable?LineRef=ALL, cadence adaptative selon heure Paris + jitter 0-4s)
    {
        let st = Arc::clone(&state);
        let mut shutdown_rx = st.shutdown_tx.subscribe();
        tokio::spawn(async move {
            if st.config.read().await.siri_global_enabled {
                live_trains::siri::refresh_siri_global(Arc::clone(&st)).await;
            }
            loop {
                let (enabled, configured_secs) = {
                    let c = st.config.read().await;
                    (c.siri_global_enabled, c.siri_global_interval_secs)
                };
                let paris_hour = Utc::now().with_timezone(&Paris).hour();
                let jitter_secs = rand::random::<u64>() % 5;
                let secs =
                    quota::effective_siri_global_interval_secs(configured_secs, paris_hour)
                        + jitter_secs;
                tokio::select! {
                    _ = shutdown_rx.recv() => break,
                    _ = tokio::time::sleep(Duration::from_secs(secs)) => {
                        if enabled {
                            live_trains::siri::refresh_siri_global(Arc::clone(&st)).await;
                        }
                    }
                    _ = st.config_notify.notified() => {}
                }
            }
        });
    }
    // Tâche SIRI Unitary ciblée (stations clés, < 25% du plafond 1M/j)
    {
        let st = Arc::clone(&state);
        let mut shutdown_rx = st.shutdown_tx.subscribe();
        tokio::spawn(async move {
            tokio::select! {
                _ = shutdown_rx.recv() => return,
                _ = tokio::time::sleep(Duration::from_secs(10)) => {}
            }
            loop {
                live_trains::siri::refresh_siri_unitary_key_stops(Arc::clone(&st)).await;
                let adaptive_secs = {
                    let h = Utc::now().with_timezone(&Paris).hour();
                    if h < 5 {
                        180 // Heure creuse nuit
                    } else if (7..=10).contains(&h) || (17..=20).contains(&h) {
                        45 // Heure de pointe
                    } else {
                        SIRI_UNITARY_KEY_INTERVAL_SECS
                    }
                };
                tokio::select! {
                    _ = shutdown_rx.recv() => break,
                    _ = tokio::time::sleep(Duration::from_secs(adaptive_secs)) => {}
                }
            }
        });
    }
    // Tâche planifiée horaire : synchronisation des référentiels IDFM
    {
        let st = Arc::clone(&state);
        let mut shutdown_rx = st.shutdown_tx.subscribe();
        tokio::spawn(async move {
            tokio::select! {
                _ = shutdown_rx.recv() => return,
                _ = tokio::time::sleep(Duration::from_secs(15)) => {}
            }
            loop {
                st.referentials.sync_if_due(&st.http, &st.api_key).await;
                tokio::select! {
                    _ = shutdown_rx.recv() => break,
                    _ = tokio::time::sleep(Duration::from_secs(REFERENTIALS_SYNC_INTERVAL_SECS)) => {}
                }
            }
        });
    }
    // Tâche de maintien de la flotte théorique + fiches horaires sur disque (0 appel API)
    {
        let st = Arc::clone(&state);
        let mut shutdown_rx = st.shutdown_tx.subscribe();
        tokio::spawn(async move {
            tokio::select! {
                _ = shutdown_rx.recv() => return,
                _ = tokio::time::sleep(Duration::from_secs(2)) => {}
            }
            live_trains::navitia::refresh_navitia_live_trains(Arc::clone(&st)).await;
            refresh_theoretical_live_trains(&st).await;
            loop {
                tokio::select! {
                    _ = shutdown_rx.recv() => break,
                    _ = tokio::time::sleep(Duration::from_secs(30)) => {}
                    _ = st.live_trains_notify.notified() => {}
                }
                refresh_theoretical_live_trains(&st).await;
            }
        });
    }

    let allow_dev_origins = matches!(
        std::env::var("ALLOW_DEV_ORIGINS").ok().as_deref(),
        Some("1") | Some("true") | Some("TRUE")
    );
    let cors_layer = CorsLayer::new()
        .allow_origin(AllowOrigin::predicate(move |origin: &HeaderValue, _| {
            let Ok(s) = origin.to_str() else {
                return false;
            };
            if s == "https://apiflow.hd.free.fr" {
                return true;
            }
            if allow_dev_origins
                && (s.starts_with("http://localhost:")
                    || s == "http://localhost"
                    || s.starts_with("http://127.0.0.1:")
                    || s == "http://127.0.0.1")
            {
                return true;
            }
            false
        }))
        .allow_methods([Method::GET, Method::POST, Method::DELETE, Method::OPTIONS])
        .allow_headers([
            header::CONTENT_TYPE,
            header::AUTHORIZATION,
            header::HeaderName::from_static("x-admin-key"),
        ]);

    let app = Router::new()
        .route("/", get(ws_handler))
        .route("/ws", get(ws_handler))
        .route("/admin", get(get_admin_page))
        .route("/api/admin/status", get(get_admin_status))
        .route("/api/admin/config", post(post_admin_config))
        .route("/api/admin/logout", post(post_admin_logout))
        .route("/api/admin/trigger/:action", post(post_admin_trigger))
        .route("/api/admin/passkey/register/start", post(post_passkey_register_start))
        .route("/api/admin/passkey/register/finish", post(post_passkey_register_finish))
        .route("/api/admin/passkey/login/start", post(post_passkey_login_start))
        .route("/api/admin/passkey/login/finish", post(post_passkey_login_finish))
        .route("/api/admin/passkey/:id", axum::routing::delete(delete_passkey))
        .route("/api/logs", get(get_logs))
        .route("/api/health", get(get_health))
        .route("/api/traffic", get(get_traffic))
        .route("/api/screen-messages", get(get_screen_messages))
        .route("/api/departures/:stationId", get(get_departures))
        .route("/api/vehicle-journey/:id", get(get_vehicle_journey))
        .route("/api/live-trains", get(get_live_trains))
        .route("/api/itinerary", get(get_itinerary))
        .route("/api/elevators/:stationId", get(get_elevators))
        .route("/api/cities", get(get_cities))
        .route("/api/regional/:city/departures", get(get_regional_departures))
        .route("/api/regional/:city/traffic", get(get_regional_traffic))
        .route("/api/regional/:city/live-trains", get(get_regional_live_trains))
        .route("/api/sncf/departures/:uic", get(get_sncf_departures))
        .route("/api/sncf/traffic", get(get_sncf_traffic))
        .route("/api/sncf/elevators/:uic", get(get_sncf_elevators))
        .route("/api/sncf/live-trains", get(get_sncf_live_trains))
        .route("/api/llm/status", get(get_llm_status))
        .route("/api/llm/traffic", get(get_llm_traffic))
        .route("/api/llm/live-trains", get(get_llm_live_trains))
        .route("/api/llm/compare", get(get_llm_compare))
        .route("/api/llm/trigger", post(post_llm_trigger))
        .route("/api/predictions/delays", get(get_delay_predictions))
        .fallback(|| async { (StatusCode::NOT_FOUND, Json(json!({ "error": "Not Found" }))) })
        .layer(cors_layer)
        .with_state(Arc::clone(&state));

    // Tâche de fond LM Studio (batching IDF par ligne + régions par lots de 5)
    {
        let st = Arc::clone(&state);
        let mut shutdown_rx = st.shutdown_tx.subscribe();
        tokio::spawn(async move {
            // Petit délai pour laisser le premier refresh SIRI/trafic remplir le cache RAM
            tokio::time::sleep(Duration::from_secs(6)).await;
            loop {
                if st.lm_studio.config.enabled {
                    let idf_trains: Vec<Value> = {
                        let reg = st.live_trains.read().await;
                        let val = reg.build_response(None, None, now_ms());
                        val.get("trains")
                            .and_then(|v| v.as_array())
                            .cloned()
                            .unwrap_or_default()
                    };
                    let idf_traffic: Vec<Value> = {
                        let tr = st.traffic.read().await;
                        tr.disruptions.iter().map(|d| (**d).clone()).collect()
                    };
                    // Croisement temps réel multi-stations & toutes directions depuis state.departures
                    let station_rt_by_line: HashMap<String, Vec<Value>> = {
                        let deps = st.departures.read().await;
                        let mut by_line: HashMap<String, Vec<Value>> = HashMap::new();
                        for (stop_id, entry) in deps.iter() {
                            for d in entry.data.iter().take(6) {
                                let line_opt = d
                                    .get("lineCode")
                                    .or_else(|| d.get("line_code"))
                                    .or_else(|| d.get("line"))
                                    .and_then(|v| v.as_str())
                                    .map(|s| s.trim().to_string());
                                if let Some(line) = line_opt {
                                    if !line.is_empty() {
                                        by_line.entry(line).or_default().push(json!({
                                            "stop_id": stop_id,
                                            "direction": d.get("direction").or_else(|| d.get("destination")),
                                            "mission": d.get("mission").or_else(|| d.get("headsign")),
                                            "expected": d.get("expectedDepartureTime").or_else(|| d.get("time")),
                                            "aimed": d.get("aimedDepartureTime"),
                                            "status": d.get("status")
                                        }));
                                    }
                                }
                            }
                        }
                        by_line
                    };
                    let jobs = lm_studio::LmStudioState::build_jobs(
                        &idf_trains,
                        &idf_traffic,
                        &station_rt_by_line,
                        Vec::new(),
                    );
                    if !jobs.is_empty() {
                        st.log(
                            "INFO",
                            &format!(
                                "🧠 [LM Studio] Cycle lancé : {} lots vers {} ({})",
                                jobs.len(),
                                st.lm_studio.config.model,
                                st.lm_studio.config.base_url
                            ),
                        )
                        .await;
                        let lm = Arc::clone(&st.lm_studio);
                        lm.run_cycle(jobs).await;
                    }
                }
                let wait_secs = st.lm_studio.config.interval_secs;
                tokio::select! {
                    _ = shutdown_rx.recv() => break,
                    _ = tokio::time::sleep(Duration::from_secs(wait_secs)) => {}
                    _ = st.lm_studio.trigger_notify.notified() => {}
                }
            }
        });
    }

    let listener = tokio::net::TcpListener::bind(("0.0.0.0", port))
        .await
        .expect("Impossible d'ouvrir le port");

    let st_shutdown = Arc::clone(&state);
    axum::serve(listener, app)
        .with_graceful_shutdown(async move {
            #[cfg(unix)]
            {
                let mut sigterm =
                    tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
                        .expect("Impossible d'installer le handler SIGTERM");
                tokio::select! {
                    _ = tokio::signal::ctrl_c() => {},
                    _ = sigterm.recv() => {},
                }
            }
            #[cfg(not(unix))]
            {
                let _ = tokio::signal::ctrl_c().await;
            }
            st_shutdown
                .log("INFO", "🛑 Fermeture propre, arrêt des connexions et sauvegarde du cache...")
                .await;
            let _ = st_shutdown.shutdown_tx.send(());
            tokio::time::sleep(Duration::from_millis(200)).await;
            save_persistent_cache(&st_shutdown).await;
        })
        .await
        .expect("Erreur serveur Axum");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_parse_navitia_vj_distinguishes_express_skipped_vs_realtime_deleted_and_delays() {
        let raw = json!({
            "vehicle_journeys": [{
                "id": "vj_elao",
                "headsign": "ELAO",
                "disruptions": [{ "id": "d_mod" }, { "id": "d_del" }],
                "stop_times": [
                    {
                        "stop_point": { "id": "sp_bfm", "name": "Bibliothèque François Mitterrand" },
                        "arrival_time": "100400",
                        "departure_time": "100400",
                        "skipped_stop": false
                    },
                    {
                        "stop_point": { "id": "sp_ivry", "name": "Ivry-sur-Seine" },
                        "arrival_time": "100400",
                        "departure_time": "100400",
                        "skipped_stop": true
                    },
                    {
                        "stop_point": { "id": "sp_choisy", "name": "Choisy-le-Roi" },
                        "arrival_time": "101200",
                        "departure_time": "101200",
                        "skipped_stop": true
                    },
                    {
                        "stop_point": { "id": "sp_juvisy", "name": "Juvisy" },
                        "arrival_time": "102100",
                        "departure_time": "102100",
                        "skipped_stop": false
                    }
                ]
            }],
            "disruptions": [
                {
                    "id": "d_mod",
                    "impacted_objects": [{
                        "impacted_stops": [{
                            "stop_point": { "id": "sp_juvisy", "name": "Juvisy" },
                            "stop_time_effect": "delayed",
                            "base_arrival_time": "102100",
                            "base_departure_time": "102100",
                            "amended_arrival_time": "102500",
                            "amended_departure_time": "102500"
                        }]
                    }]
                },
                {
                    "id": "d_del",
                    "impacted_objects": [{
                        "impacted_stops": [{
                            "stop_point": { "id": "sp_choisy", "name": "Choisy-le-Roi" },
                            "stop_time_effect": "deleted",
                            "arrival_status": "deleted",
                            "departure_status": "deleted",
                            "base_arrival_time": "101200"
                        }]
                    }]
                }
            ]
        });

        let parsed = parse_navitia_vehicle_journey(&raw, "vj_elao");
        let stops = parsed["stops"].as_array().unwrap();
        assert_eq!(stops.len(), 4);
        // Ivry: express skip -> skipped_stop=true, deleted_stop=false
        assert_eq!(stops[1]["skipped_stop"], true);
        assert_eq!(stops[1]["deleted_stop"], false);
        // Choisy: real-time disruption deleted -> deleted_stop=true
        assert_eq!(stops[2]["deleted_stop"], true);
        // Juvisy: real-time delay merged -> arrival_time=102500, base_arrival_time=102100
        assert_eq!(stops[3]["arrival_time"], "102500");
        assert_eq!(stops[3]["base_arrival_time"], "102100");
        assert_eq!(stops[3]["deleted_stop"], false);
    }

}
