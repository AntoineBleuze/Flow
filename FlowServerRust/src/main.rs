mod elevators;
mod gtfs_rt;
mod itinerary;
mod passkey;
mod regional;

#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

use axum::{
    body::Bytes,
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        Path as AxumPath, Query, State,
    },
    http::{header, HeaderMap, StatusCode},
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
use tower_http::cors::CorsLayer;

const NAVITIA_BASE: &str = "https://prim.iledefrance-mobilites.fr/marketplace/v2/navitia";
const SCREEN_MESSAGES_URL: &str =
    "https://prim.iledefrance-mobilites.fr/marketplace/general-message?LineRef=ALL";
const SIRI_ESTIMATED_TIMETABLE_URL: &str =
    "https://prim.iledefrance-mobilites.fr/marketplace/estimated-timetable?LineRef=ALL";
const SIRI_GLOBAL_INTERVAL_SECS: u64 = 62; // ~1393 req/jour (marge sous 1400/1500)
const TRAFFIC_REFRESH_INTERVAL_SECS: u64 = 16;
const ACTIVE_REFRESH_INTERVAL_SECS: u64 = 15;
const GLOBAL_RAIL_INTERVAL_SECS: u64 = 45;
const SCREEN_MESSAGES_INTERVAL_SECS: u64 = 30;
const ELEVATORS_REFRESH_INTERVAL_SECS: u64 = 8 * 60 * 60;
const CACHE_SAVE_INTERVAL_SECS: u64 = 10 * 60;
const MAX_CONCURRENT_REQUESTS: usize = 6;
const MAX_LOG_LINES: usize = 1000;

fn now_ms() -> u64 {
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
struct DepartureCacheEntry {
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

#[derive(Clone)]
struct VehicleJourneyCacheEntry {
    timestamp: u64,
    data: Value,
}

#[derive(Clone)]
struct LiveTrainRecord {
    id: String,
    vehicle_journey_id: String,
    line_code: String,
    transport_type: String,
    color_hex: String,
    mission_code: Option<String>,
    origin_name: String,
    terminus_name: String,
    departure_time: Option<String>,
    arrival_time: Option<String>,
    theoretical_arrival_time: Option<String>,
    expires_at_ms: u64,
    stops: Vec<Value>,
    created_version: u64,
    updated_version: u64,
    fingerprint: u64,
    last_vj_refresh_ms: u64,
    needs_refresh: bool,
}

impl LiveTrainRecord {
    fn to_client_json(&self) -> Value {
        json!({
            "id": self.id,
            "vehicle_journey_id": self.vehicle_journey_id,
            "line_code": self.line_code,
            "transport_type": self.transport_type,
            "color_hex": self.color_hex,
            "mission_code": self.mission_code,
            "origin_name": self.origin_name,
            "terminus_name": self.terminus_name,
            "departure_time": self.departure_time,
            "arrival_time": self.arrival_time,
            "theoretical_arrival_time": self.theoretical_arrival_time,
            "expires_at_ms": self.expires_at_ms,
            "stops": self.stops,
        })
    }
}

struct LiveTrainsDelta {
    epoch: String,
    base_version: u64,
    version: u64,
    updated_at: u64,
    added: Vec<Value>,
    updated: Vec<Value>,
    removed: Vec<String>,
}

impl LiveTrainsDelta {
    fn is_empty(&self) -> bool {
        self.added.is_empty() && self.updated.is_empty() && self.removed.is_empty()
    }

    fn to_ws_payload(&self) -> String {
        json!({
            "type": "live_trains_delta",
            "data": {
                "mode": "delta",
                "epoch": self.epoch,
                "base_version": self.base_version,
                "version": self.version,
                "updated_at": self.updated_at,
                "added": self.added,
                "updated": self.updated,
                "removed": self.removed,
            }
        })
        .to_string()
    }
}

enum DeltaOp {
    Added(Value),
    Updated(Value),
}

const MAX_REMOVED_HISTORY: usize = 2000;

struct LiveTrainsRegistry {
    epoch: String,
    version: u64,
    min_delta_version: u64,
    trains: HashMap<String, LiveTrainRecord>,
    removed_history: VecDeque<(u64, String)>,
    recently_expired: HashMap<String, u64>,
}

impl LiveTrainsRegistry {
    fn new(now_epoch_ms: u64) -> Self {
        Self {
            epoch: format!("e_{}", now_epoch_ms),
            version: 0,
            min_delta_version: 0,
            trains: HashMap::new(),
            removed_history: VecDeque::new(),
            recently_expired: HashMap::new(),
        }
    }

    fn push_removed_history(&mut self, ver: u64, id: String) {
        self.removed_history.push_back((ver, id));
        while self.removed_history.len() > MAX_REMOVED_HISTORY {
            if let Some((evicted_ver, _)) = self.removed_history.pop_front() {
                if evicted_ver > self.min_delta_version {
                    self.min_delta_version = evicted_ver;
                }
            }
        }
    }

    fn prune_expired(&mut self, now_epoch_ms: u64) -> Option<LiveTrainsDelta> {
        let expired_ids: Vec<(String, String)> = self
            .trains
            .iter()
            .filter(|(_, rec)| now_epoch_ms >= rec.expires_at_ms)
            .map(|(id, rec)| (id.clone(), rec.vehicle_journey_id.clone()))
            .collect();

        if expired_ids.is_empty() {
            return None;
        }

        let base_version = self.version;
        self.version += 1;
        let new_version = self.version;
        let mut removed = Vec::with_capacity(expired_ids.len());

        for (id, vj_id) in expired_ids {
            self.trains.remove(&id);
            self.recently_expired.insert(vj_id, now_epoch_ms);
            self.push_removed_history(new_version, id.clone());
            removed.push(id);
        }

        self.recently_expired
            .retain(|_, ts| now_epoch_ms.saturating_sub(*ts) <= 600_000);

        Some(LiveTrainsDelta {
            epoch: self.epoch.clone(),
            base_version,
            version: new_version,
            updated_at: now_epoch_ms,
            added: Vec::new(),
            updated: Vec::new(),
            removed,
        })
    }

    fn upsert_train(&mut self, mut rec: LiveTrainRecord, now_epoch_ms: u64) -> Option<DeltaOp> {
        if now_epoch_ms >= rec.expires_at_ms {
            return None;
        }
        if let Some(existing) = self.trains.get_mut(&rec.id) {
            // Préserver les horaires théoriques d'origine si absents dans le nouveau payload
            for (idx, new_stop) in rec.stops.iter_mut().enumerate() {
                if let Some(old_stop) = existing.stops.get(idx) {
                    if let Some(obj) = new_stop.as_object_mut() {
                        if obj.get("base_arrival_time").and_then(|v| v.as_str()).is_none() {
                            if let Some(old_ba) = old_stop.get("base_arrival_time").and_then(|v| v.as_str()) {
                                obj.insert("base_arrival_time".to_string(), Value::String(old_ba.to_string()));
                            }
                        }
                        if obj.get("base_departure_time").and_then(|v| v.as_str()).is_none() {
                            if let Some(old_bd) = old_stop.get("base_departure_time").and_then(|v| v.as_str()) {
                                obj.insert("base_departure_time".to_string(), Value::String(old_bd.to_string()));
                            }
                        }
                    }
                }
            }
            rec.fingerprint = compute_train_fingerprint(rec.mission_code.as_deref(), &rec.stops);

            if rec.fingerprint != existing.fingerprint || rec.expires_at_ms != existing.expires_at_ms {
                self.version += 1;
                rec.created_version = existing.created_version;
                rec.updated_version = self.version;
                rec.needs_refresh = false;
                let json_val = rec.to_client_json();
                *existing = rec;
                Some(DeltaOp::Updated(json_val))
            } else {
                existing.last_vj_refresh_ms = rec.last_vj_refresh_ms;
                existing.needs_refresh = false;
                None
            }
        } else {
            self.version += 1;
            rec.created_version = self.version;
            rec.updated_version = self.version;
            rec.needs_refresh = false;
            let json_val = rec.to_client_json();
            self.trains.insert(rec.id.clone(), rec);
            Some(DeltaOp::Added(json_val))
        }
    }

    fn build_response(&self, since: Option<u64>, epoch: Option<&str>, now_epoch_ms: u64) -> Value {
        if let (Some(s), Some(req_epoch)) = (since, epoch) {
            if req_epoch == self.epoch && s >= self.min_delta_version && s <= self.version {
                let added: Vec<Value> = self
                    .trains
                    .values()
                    .filter(|rec| {
                        now_epoch_ms < rec.expires_at_ms
                            && now_epoch_ms.saturating_sub(rec.last_vj_refresh_ms) <= 300_000
                            && rec.created_version > s
                    })
                    .map(|rec| rec.to_client_json())
                    .collect();
                let updated: Vec<Value> = self
                    .trains
                    .values()
                    .filter(|rec| {
                        now_epoch_ms < rec.expires_at_ms
                            && now_epoch_ms.saturating_sub(rec.last_vj_refresh_ms) <= 300_000
                            && rec.created_version <= s
                            && rec.updated_version > s
                    })
                    .map(|rec| rec.to_client_json())
                    .collect();
                let mut seen_removed = HashSet::new();
                let mut removed: Vec<String> = Vec::new();
                for (ver, id) in &self.removed_history {
                    if *ver > s && !self.trains.contains_key(id) && seen_removed.insert(id.clone()) {
                        removed.push(id.clone());
                    }
                }
                return json!({
                    "mode": "delta",
                    "epoch": self.epoch,
                    "base_version": s,
                    "version": self.version,
                    "updated_at": now_epoch_ms,
                    "added": added,
                    "updated": updated,
                    "removed": removed,
                });
            }
        }

        let trains: Vec<Value> = self
            .trains
            .values()
            .filter(|rec| now_epoch_ms < rec.expires_at_ms)
            .map(|rec| rec.to_client_json())
            .collect();

        json!({
            "mode": "full",
            "epoch": self.epoch,
            "version": self.version,
            "updated_at": now_epoch_ms,
            "count": trains.len(),
            "trains": trains,
        })
    }
}

fn paris_midnight_epoch_ms(now_epoch_ms: u64, shift_back_one_day: bool) -> u64 {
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

fn paris_secs_from_epoch_ms(now_epoch_ms: u64) -> i32 {
    let dt = chrono::DateTime::from_timestamp_millis(now_epoch_ms as i64)
        .unwrap_or_else(Utc::now)
        .with_timezone(&Paris);
    (dt.hour() as i32) * 3600 + (dt.minute() as i32) * 60 + (dt.second() as i32)
}

struct StopScheduleBounds {
    first_s: i32,
    effective_last_s: i32,
    eval_now_s: i32,
    expires_at_ms: u64,
    departure_time: Option<String>,
    arrival_time: Option<String>,
    theoretical_arrival_time: Option<String>,
}

fn compute_stop_schedule_bounds(stops: &[Value], now_epoch_ms: u64) -> Option<StopScheduleBounds> {
    if stops.len() < 2 {
        return None;
    }
    let raw_now_sec = paris_secs_from_epoch_ms(now_epoch_ms);
    let mut rt_secs: Vec<i32> = Vec::with_capacity(stops.len());
    let mut base_secs: Vec<i32> = Vec::with_capacity(stops.len());
    let mut last_rt = 0;
    let mut last_base = 0;

    for (idx, st) in stops.iter().enumerate() {
        let mut s = parse_hhmmss_secs(st.get("arrival_time").and_then(|v| v.as_str()))
            .or_else(|| parse_hhmmss_secs(st.get("departure_time").and_then(|v| v.as_str())))
            .or_else(|| parse_hhmmss_secs(st.get("base_arrival_time").and_then(|v| v.as_str())))
            .or_else(|| parse_hhmmss_secs(st.get("base_departure_time").and_then(|v| v.as_str())))
            .unwrap_or(last_rt);
        if idx > 0 && s < last_rt {
            s += 86_400;
        }
        last_rt = s;
        rt_secs.push(s);

        let mut b = parse_hhmmss_secs(st.get("base_arrival_time").and_then(|v| v.as_str()))
            .or_else(|| parse_hhmmss_secs(st.get("base_departure_time").and_then(|v| v.as_str())))
            .unwrap_or(s);
        if idx > 0 && b < last_base {
            b += 86_400;
        }
        last_base = b;
        base_secs.push(b);
    }

    let first_s = *rt_secs.first().unwrap_or(&0);
    let rt_last_s = *rt_secs.last().unwrap_or(&0);
    let base_last_s = *base_secs.last().unwrap_or(&rt_last_s);
    // Option B : max(arrivée théorique, arrivée temps réel) + 120 secondes
    let effective_last_s = rt_last_s.max(base_last_s);
    let shift_back = effective_last_s >= 86_400 && raw_now_sec < 4 * 3600;
    let eval_now_s = if shift_back { raw_now_sec + 86_400 } else { raw_now_sec };
    let service_midnight_ms = paris_midnight_epoch_ms(now_epoch_ms, shift_back);
    let expires_at_ms = service_midnight_ms.saturating_add(((effective_last_s as u64) + 120) * 1000);

    let first_stop = stops.first();
    let last_stop = stops.last();
    let departure_time = first_stop
        .and_then(|s| s.get("departure_time").or_else(|| s.get("base_departure_time")))
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    let arrival_time = last_stop
        .and_then(|s| s.get("arrival_time").or_else(|| s.get("departure_time")))
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    let theoretical_arrival_time = last_stop
        .and_then(|s| s.get("base_arrival_time").or_else(|| s.get("base_departure_time")))
        .and_then(|v| v.as_str())
        .map(|s| s.to_string())
        .or_else(|| arrival_time.clone());

    Some(StopScheduleBounds {
        first_s,
        effective_last_s,
        eval_now_s,
        expires_at_ms,
        departure_time,
        arrival_time,
        theoretical_arrival_time,
    })
}

fn compute_train_fingerprint(mission_code: Option<&str>, stops: &[Value]) -> u64 {
    use std::hash::{Hash, Hasher};
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    mission_code.hash(&mut hasher);
    stops.len().hash(&mut hasher);
    for st in stops {
        st.get("id").and_then(|v| v.as_str()).hash(&mut hasher);
        st.get("name").and_then(|v| v.as_str()).hash(&mut hasher);
        st.get("arrival_time").and_then(|v| v.as_str()).hash(&mut hasher);
        st.get("departure_time").and_then(|v| v.as_str()).hash(&mut hasher);
        st.get("base_arrival_time").and_then(|v| v.as_str()).hash(&mut hasher);
        st.get("base_departure_time").and_then(|v| v.as_str()).hash(&mut hasher);
        st.get("skipped_stop").and_then(|v| v.as_bool()).hash(&mut hasher);
        st.get("deleted_stop").and_then(|v| v.as_bool()).hash(&mut hasher);
    }
    hasher.finish()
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
            global_rail_enabled: true,
            screen_messages_enabled: true,
            siri_global_enabled: true,
        }
    }
}

struct AppState {
    http: Client,
    api_key: String,
    admin_key: Option<String>,
    rp_id: String,
    rp_origin: String,
    passkeys: RwLock<Vec<passkey::StoredPasskey>>,
    passkeys_file: PathBuf,
    pending_challenges: Mutex<HashMap<String, u64>>,
    admin_sessions: RwLock<HashMap<String, u64>>,
    config: RwLock<RuntimeConfig>,
    config_notify: Notify,
    config_file: PathBuf,
    navitia_sem: Arc<Semaphore>,
    traffic: RwLock<TrafficCache>,
    screen_messages: RwLock<ScreenMessagesCache>,
    is_refreshing_traffic: AtomicBool,
    is_refreshing_screens: AtomicBool,
    departures: RwLock<HashMap<String, DepartureCacheEntry>>,
    vehicle_journeys: RwLock<HashMap<String, VehicleJourneyCacheEntry>>,
    live_trains: RwLock<LiveTrainsRegistry>,
    live_trains_tx: broadcast::Sender<String>,
    live_trains_notify: Arc<Notify>,
    in_flight_stops: Mutex<HashMap<String, Arc<Notify>>>,
    active_stop_counts: Mutex<HashMap<String, usize>>,
    elevators: RwLock<ElevatorsDb>,
    traffic_tx: broadcast::Sender<String>,
    stop_update_tx: broadcast::Sender<String>,
    connected_clients: AtomicUsize,
    logs: Mutex<VecDeque<String>>,
    cache_file: PathBuf,
    elevators_cache_file: PathBuf,
    regional: Arc<regional::RegionalState>,
}

impl AppState {
    async fn log(&self, level: &str, msg: &str) {
        let line = format!("[{}] [{}] {}", paris_time_str(), level, msg);
        println!("{}", line);
        let mut logs = self.logs.lock().await;
        if logs.len() >= MAX_LOG_LINES {
            logs.pop_front();
        }
        logs.push_back(line);
    }
}

// ============================================================
// Navitia Client avec Semaphore + Quota journalier + Backoff 429
// ============================================================
const NAVITIA_DAILY_LIMIT: u64 = 18_500;
static NAVITIA_QUOTA_DAY: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
static NAVITIA_QUOTA_COUNT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

fn check_and_increment_navitia_quota() -> Result<(), String> {
    // Reset à 00:00 UTC (= 01:00 heure de Paris en hiver, aligné sur x-ratelimit-remaining-day IDFM)
    let today = now_ms() / 86_400_000;
    let prev_day = NAVITIA_QUOTA_DAY.load(std::sync::atomic::Ordering::Relaxed);
    if prev_day != today {
        NAVITIA_QUOTA_DAY.store(today, std::sync::atomic::Ordering::Relaxed);
        NAVITIA_QUOTA_COUNT.store(0, std::sync::atomic::Ordering::Relaxed);
    }
    let count = NAVITIA_QUOTA_COUNT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    if count >= NAVITIA_DAILY_LIMIT {
        return Err(format!("Quota journalier Navitia atteint ({}/{})", count, NAVITIA_DAILY_LIMIT));
    }
    Ok(())
}

async fn navitia_fetch_typed<T: serde::de::DeserializeOwned>(
    state: &Arc<AppState>,
    url: &str,
) -> Result<T, String> {
    check_and_increment_navitia_quota()?;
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
                let status = resp.status();
                if status == reqwest::StatusCode::TOO_MANY_REQUESTS && retries < 3 {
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
                if !status.is_success() {
                    let text = resp.text().await.unwrap_or_default();
                    return Err(format!("Navitia {}: {}", status.as_u16(), text));
                }
                return resp.json::<T>().await.map_err(|e| e.to_string());
            }
            Err(e) => return Err(e.to_string()),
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
    let slim = slim_disruptions(&all_disruptions);
    let now_iso = Utc::now().to_rfc3339();
    let full_bytes = Bytes::from(
        serde_json::to_vec(&json!({ "disruptions": &all_disruptions })).unwrap_or_default(),
    );
    let arc_disruptions: Vec<Arc<Value>> = all_disruptions.into_iter().map(Arc::new).collect();
    let push_payload = json!({
        "type": "traffic_update",
        "timestamp": now_iso,
        "data": { "disruptions": slim },
    })
    .to_string();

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

    let res = state
        .http
        .get(SCREEN_MESSAGES_URL)
        .header("apiKey", &state.api_key)
        .timeout(Duration::from_secs(30))
        .send()
        .await;

    match res {
        Ok(resp) if resp.status().is_success() => {
            if let Ok(json_val) = resp.json::<Value>().await {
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
        }
        Ok(resp) => {
            state
                .log("WARN", &format!("⚠️ [Écrans] HTTP {}", resp.status()))
                .await;
        }
        Err(e) => {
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
#[derive(Deserialize)]
struct NavitiaDeparturesResponse {
    #[serde(default)]
    departures: Vec<RawDeparture>,
}

#[derive(Deserialize)]
struct RawLink {
    id: Option<String>,
    #[serde(rename = "type")]
    link_type: Option<String>,
}

#[derive(Deserialize)]
struct RawDeparture {
    display_informations: Option<RawDisplayInformations>,
    stop_date_time: Option<RawStopDateTime>,
    stop_point: Option<RawStopPoint>,
    links: Option<Vec<RawLink>>,
}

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

#[derive(Deserialize)]
struct RawStopDateTime {
    departure_date_time: Option<String>,
    base_departure_date_time: Option<String>,
    stop_point: Option<RawStopPointRef>,
}

#[derive(Deserialize)]
struct RawStopPointRef {
    id: Option<String>,
    name: Option<String>,
}

#[derive(Deserialize)]
struct RawStopPoint {
    id: Option<String>,
    name: Option<String>,
    stop_area: Option<RawStopAreaRef>,
}

#[derive(Deserialize)]
struct RawStopAreaRef {
    id: Option<String>,
}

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
    }

    for id in updated_ids {
        let _ = state.stop_update_tx.send(id);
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

    let endpoint = if stop_id.contains("stop_point") {
        "stop_points"
    } else {
        "stop_areas"
    };
    let url = format!(
        "{}/{}/{}/departures?count=1000&disable_geojson=true",
        NAVITIA_BASE, endpoint, stop_id
    );

    match navitia_fetch_typed::<NavitiaDeparturesResponse>(state, &url).await {
        Ok(data) => {
            let arc_deps: Vec<Arc<Value>> = data
                .departures
                .into_iter()
                .map(|d| Arc::new(raw_to_slim_value(d)))
                .collect();
            update_cache(state, stop_id, arc_deps).await;
        }
        Err(err) => {
            let mut handled = false;
            if err.contains("404") || err.contains("unknown_object") {
                let retry_url = if !stop_id.contains("stop_point") {
                    let retry_id = if stop_id.starts_with("stop_point:") {
                        stop_id.to_string()
                    } else {
                        format!("stop_point:{}", stop_id)
                    };
                    Some(format!(
                        "{}/stop_points/{}/departures?count=1000&disable_geojson=true",
                        NAVITIA_BASE, retry_id
                    ))
                } else {
                    stop_id.strip_prefix("stop_point:").map(|raw| {
                        format!(
                            "{}/stop_areas/stop_area:{}/departures?count=1000&disable_geojson=true",
                            NAVITIA_BASE, raw
                        )
                    })
                };

                if let Some(r_url) = retry_url {
                    if let Ok(data) =
                        navitia_fetch_typed::<NavitiaDeparturesResponse>(state, &r_url).await
                    {
                        let arc_deps: Vec<Arc<Value>> = data
                            .departures
                            .into_iter()
                            .map(|d| Arc::new(raw_to_slim_value(d)))
                            .collect();
                        update_cache(state, stop_id, arc_deps).await;
                        handled = true;
                    }
                }
            }
            if !handled {
                update_cache(state, stop_id, Vec::new()).await;
            }
        }
    }

    {
        let mut in_flight = state.in_flight_stops.lock().await;
        in_flight.remove(stop_id);
    }
    notify.notify_waiters();
}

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

async fn refresh_all_global_rail_departures(state: Arc<AppState>) {
    if state.navitia_sem.available_permits() == 0 {
        state
            .log(
                "WARN",
                "⚠️ [Global Rail] File occupée, skip de ce refresh global.",
            )
            .await;
        return;
    }

    let modes = [
        ("physical_mode:Metro", 1000),
        ("physical_mode:RapidTransit", 800),
        ("physical_mode:LocalTrain", 800),
        ("physical_mode:Tramway", 500),
    ];

    let futures = modes.iter().map(|(mode, count)| {
        let state = Arc::clone(&state);
        let url = format!(
            "{}/physical_modes/{}/departures?count={}&disable_geojson=true",
            NAVITIA_BASE, mode, count
        );
        async move {
            match navitia_fetch_typed::<NavitiaDeparturesResponse>(&state, &url).await {
                Ok(data) => {
                    ingest_global_departures(&state, data.departures).await;
                }
                Err(e) => {
                    state
                        .log("ERROR", &format!("❌ [Global Fetch Error] {}: {}", mode, e))
                        .await;
                }
            }
        }
    });

    join_all(futures).await;
    state.live_trains_notify.notify_one();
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
                Some(c) => now.saturating_sub(c.timestamp) > active_ttl_ms || c.source == "global",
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
        Ok(content) => match serde_json::from_str::<HashMap<String, DepartureCacheEntry>>(&content) {
            Ok(parsed) => {
                let count = parsed.len();
                *state.departures.write().await = parsed;
                state
                    .log(
                        "INFO",
                        &format!("💾 [Persistent Cache] {} arrêts restaurés.", count),
                    )
                    .await;
            }
            Err(e) => {
                state
                    .log(
                        "ERROR",
                        &format!("❌ [Persistent Cache] Parse error: {}", e),
                    )
                    .await;
            }
        },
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
        purged = before.saturating_sub(cache.len());
        snapshot = cache.clone();
    }

    if let Ok(json_bytes) = serde_json::to_vec(&snapshot) {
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
                                snapshot.len(),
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
                    let _ = tokio::fs::write(&state.elevators_cache_file, &csv_text).await;
                    if let Some(db) = parse_elevators_csv(&csv_text) {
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
                d_line == sub.line && (d_dir.contains(&sub.direction) || sub.direction.contains(d_dir))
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
    let mut dep_sub: Option<DepartureSub> = None;
    let mut station_sub: Option<Vec<String>> = None;
    let mut ping_interval = tokio::time::interval(Duration::from_secs(30));
    ping_interval.tick().await;
    let mut awaiting_pong = false;
    let mut push_deadline: Option<tokio::time::Instant> = None;

    loop {
        tokio::select! {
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
            Some(c) => now.saturating_sub(c.timestamp) > active_ttl_ms || c.source == "global",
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
async fn get_logs(State(state): State<Arc<AppState>>) -> Json<Value> {
    let logs = state.logs.lock().await;
    let vec: Vec<String> = logs.iter().cloned().collect();
    Json(json!({ "logs": vec }))
}

async fn get_health(State(state): State<Arc<AppState>>) -> Json<Value> {
    let tc = state.traffic.read().await;
    let cfg = state.config.read().await.clone();
    let cache_age = if tc.timestamp > 0 {
        format!("{}s", (now_ms().saturating_sub(tc.timestamp)) / 1000)
    } else {
        "empty".to_string()
    };
    Json(json!({
        "status": "ok",
        "engine": "rust",
        "timestamp": Utc::now().to_rfc3339(),
        "connectedClients": state.connected_clients.load(Ordering::SeqCst),
        "lastUpdate": tc.last_full_update.clone().unwrap_or_else(|| "pas encore".to_string()),
        "cacheAge": cache_age,
        "trafficInterval": format!("{}s", cfg.traffic_refresh_secs),
        "globalRailInterval": format!("{}s", cfg.global_rail_interval_secs),
        "activeRefreshInterval": format!("{}s", cfg.active_refresh_secs),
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

async fn check_admin_auth(state: &AppState, headers: &HeaderMap) -> Result<(), (StatusCode, Json<Value>)> {
    let provided = headers
        .get("x-admin-key")
        .and_then(|v| v.to_str().ok())
        .or_else(|| {
            headers
                .get(header::AUTHORIZATION)
                .and_then(|v| v.to_str().ok())
                .and_then(|s| s.strip_prefix("Bearer "))
        });

    let Some(token) = provided else {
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
    let sessions = state.admin_sessions.read().await;
    if sessions.get(token).is_some_and(|&exp| exp > now) {
        return Ok(());
    }

    Err((
        StatusCode::UNAUTHORIZED,
        Json(json!({ "error": "Clé d'accès ou session invalide" })),
    ))
}

async fn load_runtime_config(path: &PathBuf) -> RuntimeConfig {
    match tokio::fs::read_to_string(path).await {
        Ok(content) => serde_json::from_str::<RuntimeConfig>(&content).unwrap_or_default(),
        Err(_) => RuntimeConfig::default(),
    }
}

async fn save_runtime_config(path: &PathBuf, cfg: &RuntimeConfig) -> Result<(), String> {
    let data = serde_json::to_string_pretty(cfg).map_err(|e| e.to_string())?;
    tokio::fs::write(path, data)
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
    let logs: Vec<String> = state.logs.lock().await.iter().cloned().collect();
    let passkeys: Vec<Value> = state
        .passkeys
        .read()
        .await
        .iter()
        .map(|p| json!({ "id": p.id, "label": p.label, "created_at": p.created_at }))
        .collect();

    Ok(Json(json!({
        "config": cfg,
        "passkeys": passkeys,
        "stats": {
            "connected_clients": state.connected_clients.load(Ordering::SeqCst),
            "disruptions_count": disruptions_count,
            "cached_stops": cached_stops,
            "screen_messages_count": screen_messages_count,
            "active_subscriptions": active_subscriptions,
            "elevators_total": elevators_total,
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
            tokio::spawn(async move { refresh_all_global_rail_departures(st).await });
            "Refresh départs globaux déclenché"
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

async fn post_passkey_register_start(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    check_admin_auth(&state, &headers).await?;

    let challenge = passkey::random_b64url(32);
    {
        let mut challenges = state.pending_challenges.lock().await;
        challenges.insert(challenge.clone(), passkey::now_secs() + 300);
    }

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

    {
        let mut keys = state.passkeys.write().await;
        keys.retain(|k| k.id != stored.id);
        keys.push(stored.clone());
        let _ = passkey::save_passkeys(&state.passkeys_file, &keys).await;
    }

    state
        .log("INFO", &format!("🔑 [Admin] Passkey enregistrée ({})", stored.label))
        .await;
    Ok(Json(json!({ "ok": true, "id": stored.id, "label": stored.label })))
}

async fn post_passkey_login_start(
    State(state): State<Arc<AppState>>,
) -> Json<Value> {
    let challenge = passkey::random_b64url(32);
    {
        let mut challenges = state.pending_challenges.lock().await;
        challenges.insert(challenge.clone(), passkey::now_secs() + 300);
    }

    Json(json!({
        "challenge": challenge,
        "rpId": state.rp_id,
        "allowCredentials": [],
        "userVerification": "preferred",
        "timeout": 60000
    }))
}

async fn post_passkey_login_finish(
    State(state): State<Arc<AppState>>,
    Json(payload): Json<passkey::LoginFinishPayload>,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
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

    let _ = passkey::save_passkeys(&state.passkeys_file, &keys).await;
    drop(keys);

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

    let mut keys = state.passkeys.write().await;
    let before = keys.len();
    keys.retain(|k| k.id != id);
    if keys.len() == before {
        return Err((
            StatusCode::NOT_FOUND,
            Json(json!({ "error": "Passkey introuvable" })),
        ));
    }
    let _ = passkey::save_passkeys(&state.passkeys_file, &keys).await;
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

    let is_force = query.force.as_deref() == Some("true");
    let now = now_ms();
    let (has_cache, is_expired) = {
        let cache = state.departures.read().await;
        match cache.get(&station_id) {
            None => (false, true),
            Some(c) => (
                true,
                now.saturating_sub(c.timestamp) > 20_000 || c.source == "global",
            ),
        }
    };

    if is_force || !has_cache {
        refresh_stop(&state, &station_id).await;
    } else if is_expired {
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

async fn fetch_or_get_vehicle_journey(state: &Arc<AppState>, vj_id: &str, _force: bool) -> Option<Value> {
    let cache = state.vehicle_journeys.read().await;
    cache.get(vj_id).map(|entry| entry.data.clone())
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
        let sim_payload = build_simulated_live_trains(None, None);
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

fn parse_hhmmss_secs(raw: Option<&str>) -> Option<i32> {
    let s = raw?;
    let digits: String = s.chars().filter(|c| c.is_ascii_digit()).collect();
    if digits.len() < 6 {
        return None;
    }
    let h: i32 = digits[0..2].parse().ok()?;
    let m: i32 = digits[2..4].parse().ok()?;
    let sec: i32 = digits[4..6].parse().ok()?;
    Some(h * 3600 + m * 60 + sec)
}

fn current_paris_secs() -> i32 {
    let paris_now = Utc::now().with_timezone(&Paris);
    (paris_now.hour() as i32) * 3600 + (paris_now.minute() as i32) * 60 + (paris_now.second() as i32)
}

fn classify_transport_type(mode_raw: &str) -> Option<&'static str> {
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

fn format_hhmmss_from_secs(total_secs: i32) -> String {
    let normalized = total_secs.rem_euclid(86_400);
    let h = normalized / 3600;
    let m = (normalized % 3600) / 60;
    let s = normalized % 60;
    format!("{:02}{:02}{:02}", h, m, s)
}

fn build_simulated_live_trains(since: Option<u64>, epoch: Option<&str>) -> Value {
    struct SimStopSpec {
        name: &'static str,
        lat: f64,
        lon: f64,
        offset_secs: i32,
        delay_secs: i32,
        skipped: bool,
    }
    struct SimTrainSpec {
        id: &'static str,
        line_code: &'static str,
        transport_type: &'static str,
        color_hex: &'static str,
        mission_code: Option<&'static str>,
        direction: &'static str,
        stops: &'static [SimStopSpec],
    }

    let now = now_ms();
    let now_sec = current_paris_secs();
    // Ancre fixe sur un cycle de 30 minutes (1800s) : les horaires ne glissent pas à chaque poll,
    // donc les trains avancent réellement de l'origine vers le terminus !
    let cycle_anchor_sec = now_sec - now_sec.rem_euclid(1800);
    let sim_version = cycle_anchor_sec.max(1) as u64;
    if epoch == Some("sim") && since == Some(sim_version) {
        return json!({
            "mode": "delta",
            "epoch": "sim",
            "base_version": sim_version,
            "version": sim_version,
            "updated_at": now,
            "added": [],
            "updated": [],
            "removed": [],
            "simulated": true
        });
    }
    let specs: &[SimTrainSpec] = &[
        SimTrainSpec {
            id: "sim_m1_ladefense",
            line_code: "1",
            transport_type: "metro",
            color_hex: "#FFCD00",
            mission_code: None,
            direction: "La Défense",
            stops: &[
                SimStopSpec { name: "Château de Vincennes", lat: 48.8444, lon: 2.4398, offset_secs: -660, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Nation", lat: 48.8483, lon: 2.3959, offset_secs: -480, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Gare de Lyon", lat: 48.8443, lon: 2.3744, offset_secs: -330, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Bastille", lat: 48.8531, lon: 2.3692, offset_secs: -240, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Châtelet", lat: 48.8584, lon: 2.3470, offset_secs: -120, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Louvre - Rivoli", lat: 48.8608, lon: 2.3409, offset_secs: -30, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Concorde", lat: 48.8655, lon: 2.3214, offset_secs: 120, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Franklin D. Roosevelt", lat: 48.8691, lon: 2.3095, offset_secs: 240, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Charles de Gaulle - Étoile", lat: 48.8738, lon: 2.2950, offset_secs: 390, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Porte Maillot", lat: 48.8780, lon: 2.2825, offset_secs: 540, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Pont de Neuilly", lat: 48.8848, lon: 2.2591, offset_secs: 720, delay_secs: 0, skipped: false },
                SimStopSpec { name: "La Défense", lat: 48.8918, lon: 2.2384, offset_secs: 900, delay_secs: 0, skipped: false },
            ],
        },
        SimTrainSpec {
            id: "sim_m14_pleyel",
            line_code: "14",
            transport_type: "metro",
            color_hex: "#62259D",
            mission_code: None,
            direction: "Saint-Denis - Pleyel",
            stops: &[
                SimStopSpec { name: "Aéroport d'Orly", lat: 48.7290, lon: 2.3614, offset_secs: -960, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Villejuif - Gustave Roussy", lat: 48.7933, lon: 2.3489, offset_secs: -660, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Olympiades", lat: 48.8268, lon: 2.3673, offset_secs: -420, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Bibliothèque François Mitterrand", lat: 48.8297, lon: 2.3760, offset_secs: -300, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Bercy", lat: 48.8402, lon: 2.3794, offset_secs: -180, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Gare de Lyon", lat: 48.8443, lon: 2.3744, offset_secs: -60, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Châtelet", lat: 48.8584, lon: 2.3470, offset_secs: 90, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Pyramides", lat: 48.8668, lon: 2.3338, offset_secs: 210, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Madeleine", lat: 48.8700, lon: 2.3249, offset_secs: 300, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Saint-Lazare", lat: 48.8756, lon: 2.3256, offset_secs: 420, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Pont Cardinet", lat: 48.8878, lon: 2.3137, offset_secs: 540, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Porte de Clichy", lat: 48.8944, lon: 2.3130, offset_secs: 660, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Mairie de Saint-Ouen", lat: 48.9116, lon: 2.3339, offset_secs: 800, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Saint-Denis - Pleyel", lat: 48.9182, lon: 2.3463, offset_secs: 960, delay_secs: 0, skipped: false },
            ],
        },
        SimTrainSpec {
            id: "sim_rera_chessy",
            line_code: "A",
            transport_type: "rer",
            color_hex: "#E3051C",
            mission_code: Some("ZEUS"),
            direction: "Marne-la-Vallée Chessy",
            stops: &[
                SimStopSpec { name: "Saint-Germain-en-Laye", lat: 48.8986, lon: 2.0947, offset_secs: -1140, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Nanterre-Préfecture", lat: 48.8959, lon: 2.2230, offset_secs: -660, delay_secs: 0, skipped: false },
                SimStopSpec { name: "La Défense", lat: 48.8918, lon: 2.2384, offset_secs: -540, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Charles de Gaulle - Étoile", lat: 48.8738, lon: 2.2950, offset_secs: -360, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Auber", lat: 48.8722, lon: 2.3292, offset_secs: -180, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Châtelet - Les Halles", lat: 48.8619, lon: 2.3470, offset_secs: 60, delay_secs: 180, skipped: false },
                SimStopSpec { name: "Gare de Lyon", lat: 48.8443, lon: 2.3744, offset_secs: 240, delay_secs: 180, skipped: false },
                SimStopSpec { name: "Nation", lat: 48.8483, lon: 2.3959, offset_secs: 420, delay_secs: 180, skipped: false },
                SimStopSpec { name: "Vincennes", lat: 48.8473, lon: 2.4329, offset_secs: 600, delay_secs: 180, skipped: false },
                SimStopSpec { name: "Val de Fontenay", lat: 48.8543, lon: 2.4888, offset_secs: 840, delay_secs: 180, skipped: false },
                SimStopSpec { name: "Torcy", lat: 48.8398, lon: 2.6548, offset_secs: 1320, delay_secs: 180, skipped: false },
                SimStopSpec { name: "Marne-la-Vallée Chessy", lat: 48.8698, lon: 2.7826, offset_secs: 1800, delay_secs: 180, skipped: false },
            ],
        },
        SimTrainSpec {
            id: "sim_rerb_cdg2",
            line_code: "B",
            transport_type: "rer",
            color_hex: "#5291CE",
            mission_code: Some("ELBA"),
            direction: "Aéroport Charles de Gaulle 2",
            stops: &[
                SimStopSpec { name: "Saint-Rémy-lès-Chevreuse", lat: 48.7027, lon: 2.0714, offset_secs: -1560, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Massy - Palaiseau", lat: 48.7255, lon: 2.2587, offset_secs: -960, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Bourg-la-Reine", lat: 48.7802, lon: 2.3125, offset_secs: -660, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Denfert-Rochereau", lat: 48.8339, lon: 2.3324, offset_secs: -300, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Saint-Michel Notre-Dame", lat: 48.8534, lon: 2.3444, offset_secs: -90, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Châtelet - Les Halles", lat: 48.8619, lon: 2.3470, offset_secs: 90, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Gare du Nord", lat: 48.8809, lon: 2.3553, offset_secs: 270, delay_secs: 0, skipped: false },
                SimStopSpec { name: "La Plaine Stade de France", lat: 48.9182, lon: 2.3623, offset_secs: 450, delay_secs: 0, skipped: true },
                SimStopSpec { name: "Aulnay-sous-Bois", lat: 48.9321, lon: 2.4956, offset_secs: 840, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Parc des Expositions", lat: 48.9735, lon: 2.5149, offset_secs: 1140, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Aéroport Charles de Gaulle 2", lat: 49.0041, lon: 2.5712, offset_secs: 1500, delay_secs: 0, skipped: false },
            ],
        },
        SimTrainSpec {
            id: "sim_rerc_sqy",
            line_code: "C",
            transport_type: "rer",
            color_hex: "#F3D03E",
            mission_code: Some("SARA"),
            direction: "Saint-Quentin-en-Yvelines",
            stops: &[
                SimStopSpec { name: "Gare d'Austerlitz", lat: 48.8423, lon: 2.3652, offset_secs: -480, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Saint-Michel Notre-Dame", lat: 48.8534, lon: 2.3444, offset_secs: -300, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Invalides", lat: 48.8623, lon: 2.3143, offset_secs: -120, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Champ de Mars - Tour Eiffel", lat: 48.8558, lon: 2.2892, offset_secs: 120, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Issy-Val de Seine", lat: 48.8303, lon: 2.2640, offset_secs: 360, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Viroflay-Rive-Gauche", lat: 48.8007, lon: 2.1715, offset_secs: 780, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Versailles-Chantiers", lat: 48.7955, lon: 2.1355, offset_secs: 1020, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Saint-Quentin-en-Yvelines", lat: 48.7875, lon: 2.0445, offset_secs: 1380, delay_secs: 0, skipped: false },
            ],
        },
        SimTrainSpec {
            id: "sim_transilienj_gisors",
            line_code: "J",
            transport_type: "transilien",
            color_hex: "#D5C900",
            mission_code: Some("GISO"),
            direction: "Gisors",
            stops: &[
                SimStopSpec { name: "Gare Saint-Lazare", lat: 48.8763, lon: 2.3252, offset_secs: -600, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Argenteuil", lat: 48.9470, lon: 2.2579, offset_secs: -240, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Herblay", lat: 48.9903, lon: 2.1620, offset_secs: 120, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Conflans-Sainte-Honorine", lat: 48.9968, lon: 2.0990, offset_secs: 360, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Pontoise", lat: 49.0468, lon: 2.0956, offset_secs: 720, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Gisors", lat: 49.2849, lon: 1.7847, offset_secs: 1920, delay_secs: 0, skipped: false },
            ],
        },
        SimTrainSpec {
            id: "sim_t2_bezons",
            line_code: "T2",
            transport_type: "tram",
            color_hex: "#C04191",
            mission_code: None,
            direction: "Pont de Bezons",
            stops: &[
                SimStopSpec { name: "Porte de Versailles", lat: 48.8323, lon: 2.2877, offset_secs: -420, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Suzanne Lenglen", lat: 48.8336, lon: 2.2797, offset_secs: -300, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Issy-Val de Seine", lat: 48.8303, lon: 2.2640, offset_secs: -120, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Jacques-Henri Lartigue", lat: 48.8249, lon: 2.2584, offset_secs: 60, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Les Moulineaux", lat: 48.8213, lon: 2.2512, offset_secs: 200, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Musée de Sèvres", lat: 48.8280, lon: 2.2255, offset_secs: 420, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Parc de Saint-Cloud", lat: 48.8424, lon: 2.2221, offset_secs: 600, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Suresnes Longchamp", lat: 48.8675, lon: 2.2216, offset_secs: 840, delay_secs: 0, skipped: false },
                SimStopSpec { name: "La Défense", lat: 48.8918, lon: 2.2384, offset_secs: 1140, delay_secs: 0, skipped: false },
                SimStopSpec { name: "Pont de Bezons", lat: 48.9233, lon: 2.2179, offset_secs: 1500, delay_secs: 0, skipped: false },
            ],
        },
    ];

    let trains: Vec<Value> = specs
        .iter()
        .map(|spec| {
            let origin_name = spec.stops.first().map(|s| s.name).unwrap_or(spec.direction);
            let terminus_name = spec.stops.last().map(|s| s.name).unwrap_or(spec.direction);
            let first_offset = spec.stops.first().map(|s| s.offset_secs).unwrap_or(0);
            let stops_json: Vec<Value> = spec
                .stops
                .iter()
                .enumerate()
                .map(|(idx, st)| {
                    let base_secs = cycle_anchor_sec + (st.offset_secs - first_offset);
                    let rt_secs = base_secs + st.delay_secs;
                    let base_str = format_hhmmss_from_secs(base_secs);
                    let rt_str = format_hhmmss_from_secs(rt_secs);
                    let is_deleted = st.skipped && spec.id == "sim_rerb_cdg2";
                    let is_skipped = st.skipped && spec.id != "sim_rerb_cdg2";
                    json!({
                        "id": format!("{}_s{}", spec.id, idx),
                        "name": st.name,
                        "arrival_time": rt_str,
                        "departure_time": rt_str,
                        "base_arrival_time": base_str,
                        "base_departure_time": base_str,
                        "skipped_stop": is_skipped,
                        "deleted_stop": is_deleted,
                        "lat": st.lat,
                        "lon": st.lon
                    })
                })
                .collect();

            let departure_time = stops_json
                .first()
                .and_then(|s| s.get("departure_time"))
                .and_then(|v| v.as_str())
                .map(|s| s.to_string());
            let arrival_time = stops_json
                .last()
                .and_then(|s| s.get("arrival_time"))
                .and_then(|v| v.as_str())
                .map(|s| s.to_string());
            let theoretical_arrival_time = stops_json
                .last()
                .and_then(|s| s.get("base_arrival_time"))
                .and_then(|v| v.as_str())
                .map(|s| s.to_string());
            let expires_at_ms = compute_stop_schedule_bounds(&stops_json, now)
                .map(|b| b.expires_at_ms)
                .unwrap_or_else(|| now + 1_800_000);

            json!({
                "id": spec.id,
                "vehicle_journey_id": spec.id,
                "line_code": spec.line_code,
                "transport_type": spec.transport_type,
                "color_hex": spec.color_hex,
                "mission_code": spec.mission_code,
                "origin_name": origin_name,
                "terminus_name": terminus_name,
                "departure_time": departure_time,
                "arrival_time": arrival_time,
                "theoretical_arrival_time": theoretical_arrival_time,
                "expires_at_ms": expires_at_ms,
                "stops": stops_json
            })
        })
        .collect();

    json!({
        "mode": "full",
        "epoch": "sim",
        "version": sim_version,
        "updated_at": now,
        "trains": trains,
        "count": trains.len(),
        "simulated": true
    })
}

fn extract_hhmmss_from_iso(raw: Option<&str>) -> Option<String> {
    let s = raw?;
    if let Some(pos) = s.find('T') {
        let rest: String = s[pos + 1..].chars().filter(|c| c.is_ascii_digit()).collect();
        if rest.len() >= 6 {
            return Some(rest[..6].to_string());
        }
    }
    let digits: String = s.chars().filter(|c| c.is_ascii_digit()).collect();
    if digits.len() >= 6 {
        return Some(digits[digits.len() - 6..].to_string());
    }
    None
}

async fn refresh_live_trains_registry(state: Arc<AppState>) {
    let now = now_ms();

    #[derive(Clone)]
    struct CandidateTrain {
        vj_id: String,
        line_code: String,
        transport_type: &'static str,
        color_hex: String,
        mission_code: Option<String>,
        direction: String,
    }

    let mut candidates: HashMap<String, CandidateTrain> = HashMap::new();
    let mut dep_times_by_vj: HashMap<String, Vec<(Option<String>, Option<String>, String)>> = HashMap::new();

    {
        let deps_cache = state.departures.read().await;
        for entry in deps_cache.values() {
            if now.saturating_sub(entry.timestamp) > 300_000 {
                continue;
            }
            for dep in &entry.data {
                let Some(vj_id) = dep.get("vehicle_journey_id").and_then(|v| v.as_str()) else {
                    continue;
                };
                if let Some(dep_hhmmss) = extract_hhmmss_from_iso(
                    dep.pointer("/stop_date_time/departure_date_time").and_then(|v| v.as_str()),
                ) {
                    let sp_id = dep.pointer("/stop_point/id").and_then(|v| v.as_str()).map(|s| s.to_string());
                    let sp_name = dep.pointer("/stop_point/name").and_then(|v| v.as_str()).map(|s| s.to_string());
                    dep_times_by_vj
                        .entry(vj_id.to_string())
                        .or_default()
                        .push((sp_id, sp_name, dep_hhmmss));
                }

                if candidates.contains_key(vj_id) {
                    continue;
                }
                let di = dep.get("display_informations");
                let mode_str = di
                    .and_then(|d| d.get("commercial_mode"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let Some(t_type) = classify_transport_type(mode_str) else {
                    continue;
                };
                let label = di
                    .and_then(|d| d.get("label"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .trim();
                if label.is_empty() || matches!(label, "15" | "16" | "17" | "18") {
                    continue;
                }
                let color = di
                    .and_then(|d| d.get("color"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("0055C8")
                    .to_string();
                let direction = di
                    .and_then(|d| d.get("direction"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let headsign = di
                    .and_then(|d| d.get("headsign"))
                    .and_then(|v| v.as_str())
                    .map(|s| s.to_string());

                candidates.insert(
                    vj_id.to_string(),
                    CandidateTrain {
                        vj_id: vj_id.to_string(),
                        line_code: label.to_string(),
                        transport_type: t_type,
                        color_hex: color,
                        mission_code: headsign,
                        direction,
                    },
                );
            }
        }
    }

    // Mise à jour directe des retards depuis state.departures (0 appel vehicle_journeys)
    // + sélection des nouveaux trains uniquement
    let mut new_candidates = Vec::new();
    let mut direct_updated: Vec<Value> = Vec::new();
    let (direct_epoch, direct_base_ver, direct_new_ver);
    {
        let mut reg = state.live_trains.write().await;
        direct_base_ver = reg.version;

        for (vj_id, dep_obs) in &dep_times_by_vj {
            let live_id = format!("live_{}", vj_id);
            let mut changed = false;
            let mut updated_json: Option<Value> = None;
            let next_ver = reg.version + 1;
            if let Some(rec) = reg.trains.get_mut(&live_id) {
                for (sp_id, sp_name, dep_hhmmss) in dep_obs {
                    if let Some(st) = rec.stops.iter_mut().find(|st| {
                        let st_id = st.get("id").and_then(|v| v.as_str());
                        let st_name = st.get("name").and_then(|v| v.as_str());
                        (sp_id.is_some() && st_id == sp_id.as_deref())
                            || (sp_name.is_some() && st_name == sp_name.as_deref())
                    }) {
                        let stored = st
                            .get("departure_time")
                            .or_else(|| st.get("arrival_time"))
                            .and_then(|v| v.as_str())
                            .map(|s| s.to_string());
                        if stored.as_deref() != Some(dep_hhmmss.as_str()) {
                            if let Some(obj) = st.as_object_mut() {
                                if obj.get("base_departure_time").and_then(|v| v.as_str()).is_none() {
                                    if let Some(old_dep) = stored.as_ref() {
                                        obj.insert("base_departure_time".to_string(), Value::String(old_dep.clone()));
                                    }
                                }
                                obj.insert("departure_time".to_string(), Value::String(dep_hhmmss.clone()));
                                obj.insert("arrival_time".to_string(), Value::String(dep_hhmmss.clone()));
                                changed = true;
                            }
                        }
                    }
                }
                if changed {
                    let new_fp = compute_train_fingerprint(rec.mission_code.as_deref(), &rec.stops);
                    if new_fp != rec.fingerprint {
                        rec.fingerprint = new_fp;
                        if let Some(bounds) = compute_stop_schedule_bounds(&rec.stops, now) {
                            rec.departure_time = bounds.departure_time;
                            rec.arrival_time = bounds.arrival_time;
                            rec.theoretical_arrival_time = bounds.theoretical_arrival_time;
                            rec.expires_at_ms = bounds.expires_at_ms;
                        }
                        rec.updated_version = next_ver;
                        updated_json = Some(rec.to_client_json());
                    }
                }
            }
            if let Some(json_val) = updated_json {
                reg.version = next_ver;
                direct_updated.push(json_val);
            }
        }

        for cand in candidates.values() {
            let live_id = format!("live_{}", cand.vj_id);
            if !reg.trains.contains_key(&live_id) && !reg.recently_expired.contains_key(&cand.vj_id) {
                new_candidates.push(cand.clone());
            }
        }

        direct_epoch = reg.epoch.clone();
        direct_new_ver = reg.version;
    }

    if !direct_updated.is_empty() {
        let delta = LiveTrainsDelta {
            epoch: direct_epoch,
            base_version: direct_base_ver,
            version: direct_new_ver,
            updated_at: now,
            added: Vec::new(),
            updated: direct_updated,
            removed: Vec::new(),
        };
        let _ = state.live_trains_tx.send(delta.to_ws_payload());
    }

    new_candidates.truncate(10);

    let fetches = new_candidates.into_iter().map(|cand| {
        let st = Arc::clone(&state);
        async move {
            let vj = fetch_or_get_vehicle_journey(&st, &cand.vj_id, false).await?;
            Some((cand, vj))
        }
    });
    let resolved = join_all(fetches).await;
    let resolve_now = now_ms();

    let mut added = Vec::new();
    let mut updated = Vec::new();
    let mut removed = Vec::new();
    let (epoch, base_version, new_version);

    {
        let mut reg = state.live_trains.write().await;
        base_version = reg.version;

        if let Some(prune_delta) = reg.prune_expired(resolve_now) {
            removed.extend(prune_delta.removed);
        }

        for item in resolved.into_iter().flatten() {
            let (cand, vj) = item;
            let Some(mut stops) = vj.get("stops").and_then(|v| v.as_array()).cloned() else {
                continue;
            };
            let min_stops = match cand.transport_type {
                "metro" => {
                    if matches!(cand.line_code.as_str(), "3B" | "3bis" | "7B" | "7bis") { 3 } else { 8 }
                }
                "tram" => 6,
                _ => 3,
            };
            if stops.len() < min_stops {
                continue;
            }
            // Trier les arrêts chronologiquement (gestion du passage minuit) pour éviter les trajets désordonnés (ex: RATP-SIV)
            if let Some(first_raw) = stops.first().and_then(|s| {
                parse_hhmmss_secs(s.get("departure_time").and_then(|v| v.as_str()))
                    .or_else(|| parse_hhmmss_secs(s.get("arrival_time").and_then(|v| v.as_str())))
            }) {
                stops.sort_by_key(|s| {
                    let raw = parse_hhmmss_secs(s.get("departure_time").and_then(|v| v.as_str()))
                        .or_else(|| parse_hhmmss_secs(s.get("arrival_time").and_then(|v| v.as_str())))
                        .unwrap_or(first_raw);
                    if raw < first_raw - 6 * 3600 { raw + 86_400 } else { raw }
                });
            }
            let Some(bounds) = compute_stop_schedule_bounds(&stops, resolve_now) else {
                continue;
            };
            if bounds.eval_now_s < bounds.first_s - 120 || resolve_now >= bounds.expires_at_ms {
                continue;
            }

            let clean_stop_label = |raw: &str| -> String {
                if let Some((prefix, rest)) = raw.split_once('_') {
                    if prefix.len() <= 5 && prefix.chars().all(|c| c.is_ascii_alphanumeric()) && !rest.is_empty() {
                        return rest.to_string();
                    }
                }
                raw.to_string()
            };
            let origin_name = clean_stop_label(
                stops
                    .first()
                    .and_then(|s| s.get("name"))
                    .and_then(|v| v.as_str())
                    .unwrap_or(""),
            );
            let terminus_name = clean_stop_label(
                stops
                    .last()
                    .and_then(|s| s.get("name"))
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&cand.direction),
            );
            let mission_code = vj
                .get("headsign")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(|s| s.to_string())
                .or(cand.mission_code);
            let fingerprint = compute_train_fingerprint(mission_code.as_deref(), &stops);

            let rec = LiveTrainRecord {
                id: format!("live_{}", cand.vj_id),
                vehicle_journey_id: cand.vj_id,
                line_code: cand.line_code,
                transport_type: cand.transport_type.to_string(),
                color_hex: cand.color_hex,
                mission_code,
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
                last_vj_refresh_ms: resolve_now,
                needs_refresh: false,
            };

            match reg.upsert_train(rec, resolve_now) {
                Some(DeltaOp::Added(val)) => added.push(val),
                Some(DeltaOp::Updated(val)) => updated.push(val),
                None => {}
            }
        }

        epoch = reg.epoch.clone();
        new_version = reg.version;
    }

    let delta = LiveTrainsDelta {
        epoch,
        base_version,
        version: new_version,
        updated_at: resolve_now,
        added,
        updated,
        removed,
    };

    if !delta.is_empty() {
        let _ = state.live_trains_tx.send(delta.to_ws_payload());
    }
}

fn iso_to_paris_hhmmss(raw: Option<&str>) -> Option<String> {
    let s = raw?.trim();
    if let Ok(dt) = chrono::DateTime::parse_from_rfc3339(s) {
        return Some(dt.with_timezone(&Paris).format("%H%M%S").to_string());
    }
    extract_hhmmss_from_iso(Some(s))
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

async fn refresh_siri_global_estimated_timetable(state: Arc<AppState>) {
    let res = state
        .http
        .get(SIRI_ESTIMATED_TIMETABLE_URL)
        .header("apiKey", &state.api_key)
        .timeout(Duration::from_secs(20))
        .send()
        .await;

    let raw: Value = match res {
        Ok(resp) if resp.status().is_success() => match resp.json::<Value>().await {
            Ok(v) => v,
            Err(e) => {
                state.log("WARN", &format!("⚠️ [SIRI Global] JSON error: {}", e)).await;
                return;
            }
        },
        Ok(resp) => {
            state.log("WARN", &format!("⚠️ [SIRI Global] HTTP {}", resp.status())).await;
            return;
        }
        Err(e) => {
            state.log("WARN", &format!("⚠️ [SIRI Global] Request error: {}", e)).await;
            return;
        }
    };

    let Some(deliveries) = raw.pointer("/Siri/ServiceDelivery/EstimatedTimetableDelivery").and_then(|v| v.as_array()) else {
        return;
    };

    let now = now_ms();
    let mut added = Vec::new();
    let mut updated = Vec::new();
    let mut parsed_count = 0usize;
    let (epoch, base_version, new_version);

    {
        let mut reg = state.live_trains.write().await;
        base_version = reg.version;

        for deliv in deliveries {
            let Some(frames) = deliv.get("EstimatedJourneyVersionFrame").and_then(|v| v.as_array()) else {
                continue;
            };
            for frame in frames {
                let Some(journeys) = frame.get("EstimatedVehicleJourney").and_then(|v| v.as_array()) else {
                    continue;
                };
                for evj in journeys {
                    let modes = evj.get("VehicleMode").and_then(|v| v.as_array()).map(|a| a.as_slice()).unwrap_or(&[]);
                    let Some(t_type) = siri_mode_to_transport_type(modes) else {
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
                    let Some(vj_id) = evj.pointer("/DatedVehicleJourneyRef/value").and_then(|v| v.as_str()) else {
                        continue;
                    };
                    let Some(calls) = evj.pointer("/EstimatedCalls/EstimatedCall").and_then(|v| v.as_array()) else {
                        continue;
                    };
                    if calls.len() < 2 {
                        continue;
                    }

                    let mut stops = Vec::with_capacity(calls.len());
                    for c in calls {
                        let sp_id = c.pointer("/StopPointRef/value").and_then(|v| v.as_str()).unwrap_or("").to_string();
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
                        let base_arr = iso_to_paris_hhmmss(c.get("AimedArrivalTime").and_then(|v| v.as_str()));
                        let base_dep = iso_to_paris_hhmmss(c.get("AimedDepartureTime").and_then(|v| v.as_str()));
                        let rt_arr = iso_to_paris_hhmmss(c.get("ExpectedArrivalTime").and_then(|v| v.as_str())).or_else(|| base_arr.clone());
                        let rt_dep = iso_to_paris_hhmmss(c.get("ExpectedDepartureTime").and_then(|v| v.as_str())).or_else(|| base_dep.clone());
                        let cancelled = c.get("Cancellation").and_then(|v| v.as_bool()).unwrap_or(false)
                            || c.get("ArrivalStatus").and_then(|v| v.as_str()).map(|s| s.eq_ignore_ascii_case("cancelled")).unwrap_or(false)
                            || c.get("DepartureStatus").and_then(|v| v.as_str()).map(|s| s.eq_ignore_ascii_case("cancelled")).unwrap_or(false);

                        stops.push(json!({
                            "id": sp_id,
                            "name": sp_name,
                            "arrival_time": rt_arr,
                            "departure_time": rt_dep,
                            "base_arrival_time": base_arr,
                            "base_departure_time": base_dep,
                            "skipped_stop": false,
                            "deleted_stop": cancelled,
                        }));
                    }

                    let Some(bounds) = compute_stop_schedule_bounds(&stops, now) else {
                        continue;
                    };
                    if bounds.eval_now_s < bounds.first_s - 120 || now >= bounds.expires_at_ms {
                        continue;
                    }

                    let origin_name = stops.first().and_then(|s| s.get("name")).and_then(|v| v.as_str()).unwrap_or("").to_string();
                    let terminus_name = evj
                        .get("DestinationName")
                        .and_then(|v| v.as_array())
                        .and_then(|a| a.first())
                        .and_then(|x| x.get("value"))
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                        .map(|s| s.to_string())
                        .unwrap_or_else(|| stops.last().and_then(|s| s.get("name")).and_then(|v| v.as_str()).unwrap_or("").to_string());
                    let mission_code = evj
                        .get("JourneyNote")
                        .and_then(|v| v.as_array())
                        .and_then(|a| a.first())
                        .and_then(|x| x.get("value"))
                        .and_then(|v| v.as_str())
                        .filter(|s| s.len() == 4)
                        .map(|s| s.to_string());

                    let fingerprint = compute_train_fingerprint(mission_code.as_deref(), &stops);
                    let rec = LiveTrainRecord {
                        id: format!("live_{}", vj_id),
                        vehicle_journey_id: vj_id.to_string(),
                        line_code,
                        transport_type: t_type.to_string(),
                        color_hex: "0055C8".to_string(),
                        mission_code,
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
                        last_vj_refresh_ms: now,
                        needs_refresh: false,
                    };

                    parsed_count += 1;
                    match reg.upsert_train(rec, now) {
                        Some(DeltaOp::Added(val)) => added.push(val),
                        Some(DeltaOp::Updated(val)) => updated.push(val),
                        None => {}
                    }
                }
            }
        }

        epoch = reg.epoch.clone();
        new_version = reg.version;
    }

    state
        .log(
            "INFO",
            &format!("🚆 [SIRI Global] {} courses actives traitées (+{} / ~{})", parsed_count, added.len(), updated.len()),
        )
        .await;

    let delta = LiveTrainsDelta {
        epoch,
        base_version,
        version: new_version,
        updated_at: now,
        added,
        updated,
        removed: Vec::new(),
    };
    if !delta.is_empty() {
        let _ = state.live_trains_tx.send(delta.to_ws_payload());
    }
}

async fn get_live_trains(
    Query(query): Query<LiveTrainsQuery>,
    State(state): State<Arc<AppState>>,
) -> impl IntoResponse {
    if query.simulate.unwrap_or(false) {
        return Json(build_simulated_live_trains(query.since, query.epoch.as_deref()));
    }
    let reg = state.live_trains.read().await;
    Json(reg.build_response(query.since, query.epoch.as_deref(), now_ms()))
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
    stop_ids: Option<String>,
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
        "attribution": "Données SNCF (ODbL), via Train Nomade",
        "departures": departures
    }))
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

    let http_client = Client::new();
    let regional_keys = regional::RegionalKeys::from_env();
    let regional_state = Arc::new(regional::RegionalState::new(http_client.clone(), regional_keys));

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
        config: RwLock::new(initial_config),
        config_notify: Notify::new(),
        config_file,
        navitia_sem: Arc::new(Semaphore::new(MAX_CONCURRENT_REQUESTS)),
        traffic: RwLock::new(TrafficCache::default()),
        screen_messages: RwLock::new(ScreenMessagesCache::default()),
        is_refreshing_traffic: AtomicBool::new(false),
        is_refreshing_screens: AtomicBool::new(false),
        departures: RwLock::new(HashMap::new()),
        vehicle_journeys: RwLock::new(HashMap::new()),
        live_trains: RwLock::new(LiveTrainsRegistry::new(now_ms())),
        live_trains_tx,
        live_trains_notify,
        in_flight_stops: Mutex::new(HashMap::new()),
        active_stop_counts: Mutex::new(HashMap::new()),
        elevators: RwLock::new(initial_elevators),
        traffic_tx,
        stop_update_tx,
        connected_clients: AtomicUsize::new(0),
        logs: Mutex::new(VecDeque::with_capacity(MAX_LOG_LINES)),
        cache_file,
        elevators_cache_file,
        regional: regional_state,
    });

    load_persistent_cache(&state).await;
    state
        .log(
            "INFO",
            &format!(
                "🚀 FlowServer (Rust) démarré sur 0.0.0.0:{} ({} ascenseurs chargés)",
                port,
                state.elevators.read().await.total_lifts
            ),
        )
        .await;

    // Tâches en arrière-plan (intervalles dynamiques)
    {
        let st = Arc::clone(&state);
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
        tokio::spawn(async move {
            if st.config.read().await.global_rail_enabled {
                refresh_all_global_rail_departures(Arc::clone(&st)).await;
            }
            loop {
                let (secs, enabled) = {
                    let c = st.config.read().await;
                    (c.global_rail_interval_secs, c.global_rail_enabled)
                };
                tokio::select! {
                    _ = tokio::time::sleep(Duration::from_secs(secs)) => {
                        if enabled {
                            refresh_all_global_rail_departures(Arc::clone(&st)).await;
                        }
                    }
                    _ = st.config_notify.notified() => {}
                }
            }
        });
    }
    {
        let st = Arc::clone(&state);
        tokio::spawn(async move {
            loop {
                let secs = st.config.read().await.active_refresh_secs;
                tokio::select! {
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
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_secs(5)).await;
            refresh_elevators_from_api(&st).await;
            loop {
                let hours = st.config.read().await.elevators_refresh_hours;
                tokio::select! {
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
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(CACHE_SAVE_INTERVAL_SECS));
            interval.tick().await;
            loop {
                interval.tick().await;
                save_persistent_cache(&st).await;
            }
        });
    }
    // Tâche de purge rapide (toutes les 5s) : supprime les trains 2 min après leur arrivée effective
    {
        let st = Arc::clone(&state);
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(5));
            interval.tick().await;
            loop {
                interval.tick().await;
                let maybe_delta = {
                    let mut reg = st.live_trains.write().await;
                    reg.prune_expired(now_ms())
                };
                if let Some(delta) = maybe_delta {
                    if !delta.is_empty() {
                        let _ = st.live_trains_tx.send(delta.to_ws_payload());
                    }
                }
            }
        });
    }
    // Tâche SIRI Global (estimated-timetable?LineRef=ALL, 1 requête/cycle, quota séparé)
    {
        let st = Arc::clone(&state);
        tokio::spawn(async move {
            if st.config.read().await.siri_global_enabled {
                refresh_siri_global_estimated_timetable(Arc::clone(&st)).await;
            }
            loop {
                let (secs, enabled) = {
                    let c = st.config.read().await;
                    (c.siri_global_interval_secs, c.siri_global_enabled)
                };
                tokio::select! {
                    _ = tokio::time::sleep(Duration::from_secs(secs)) => {
                        if enabled {
                            refresh_siri_global_estimated_timetable(Arc::clone(&st)).await;
                        }
                    }
                    _ = st.config_notify.notified() => {}
                }
            }
        });
    }
    // Tâche de maintien du registre des trains en circulation (nouveaux trains, retards, arrêts supprimés)
    {
        let st = Arc::clone(&state);
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_secs(2)).await;
            refresh_live_trains_registry(Arc::clone(&st)).await;
            loop {
                tokio::select! {
                    _ = tokio::time::sleep(Duration::from_secs(30)) => {}
                    _ = st.live_trains_notify.notified() => {}
                }
                refresh_live_trains_registry(Arc::clone(&st)).await;
            }
        });
    }

    let app = Router::new()
        .route("/", get(ws_handler))
        .route("/ws", get(ws_handler))
        .route("/admin", get(get_admin_page))
        .route("/api/admin/status", get(get_admin_status))
        .route("/api/admin/config", post(post_admin_config))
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
        .route("/api/sncf/departures/:uic", get(get_sncf_departures))
        .fallback(|| async { (StatusCode::NOT_FOUND, Json(json!({ "error": "Not Found" }))) })
        .layer(CorsLayer::permissive())
        .with_state(Arc::clone(&state));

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
                .log("INFO", "🛑 Fermeture propre, sauvegarde du cache...")
                .await;
            save_persistent_cache(&st_shutdown).await;
        })
        .await
        .expect("Erreur serveur Axum");
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_test_stop(name: &str, arr: &str, dep: &str, base_arr: &str, base_dep: &str, skipped: bool) -> Value {
        json!({
            "id": format!("stop_{}", name),
            "name": name,
            "arrival_time": arr,
            "departure_time": dep,
            "base_arrival_time": base_arr,
            "base_departure_time": base_dep,
            "skipped_stop": skipped,
            "lat": 48.85,
            "lon": 2.35
        })
    }

    fn make_test_record(id: &str, stops: Vec<Value>, now_epoch_ms: u64) -> LiveTrainRecord {
        let bounds = compute_stop_schedule_bounds(&stops, now_epoch_ms).expect("valid bounds");
        let fp = compute_train_fingerprint(Some("ZEUS"), &stops);
        LiveTrainRecord {
            id: id.to_string(),
            vehicle_journey_id: id.trim_start_matches("live_").to_string(),
            line_code: "A".to_string(),
            transport_type: "rer".to_string(),
            color_hex: "#E3051C".to_string(),
            mission_code: Some("ZEUS".to_string()),
            origin_name: "Paris".to_string(),
            terminus_name: "Chessy".to_string(),
            departure_time: bounds.departure_time,
            arrival_time: bounds.arrival_time,
            theoretical_arrival_time: bounds.theoretical_arrival_time,
            expires_at_ms: bounds.expires_at_ms,
            stops,
            created_version: 0,
            updated_version: 0,
            fingerprint: fp,
            last_vj_refresh_ms: now_epoch_ms,
            needs_refresh: false,
        }
    }

    #[test]
    fn test_option_b_expiration_delayed_and_midnight_rollover() {
        // 2026-12-08 12:00:00 Europe/Paris (UTC+1) = 1796727600000 ms
        let noon_ms: u64 = 1_796_727_600_000;
        let stops_delayed = vec![
            make_test_stop("A", "115000", "115000", "115000", "115000", false),
            make_test_stop("B", "120500", "120500", "120000", "120000", false), // +5 min delay
        ];
        let bounds = compute_stop_schedule_bounds(&stops_delayed, noon_ms).unwrap();
        let midnight = paris_midnight_epoch_ms(noon_ms, false);
        // Option B: max(12:00:00, 12:05:00) + 120s = 12:07:00 = 43620s
        assert_eq!(bounds.expires_at_ms, midnight + 43_620 * 1000);

        // Midnight rollover: 00:30 Paris time, train 23:50 -> 00:40
        let after_midnight_ms = paris_midnight_epoch_ms(noon_ms, false) + 86_400 * 1000 + 1800 * 1000;
        let stops_night = vec![
            make_test_stop("A", "235000", "235000", "235000", "235000", false),
            make_test_stop("B", "004000", "004000", "004000", "004000", false),
        ];
        let night_bounds = compute_stop_schedule_bounds(&stops_night, after_midnight_ms).unwrap();
        assert!(night_bounds.expires_at_ms > after_midnight_ms);
    }

    #[test]
    fn test_fingerprint_detects_delay_and_skipped_stop() {
        let s1 = vec![
            make_test_stop("A", "120000", "120000", "120000", "120000", false),
            make_test_stop("B", "121000", "121000", "121000", "121000", false),
        ];
        let s2_delay = vec![
            make_test_stop("A", "120000", "120000", "120000", "120000", false),
            make_test_stop("B", "121300", "121300", "121000", "121000", false),
        ];
        let s3_skip = vec![
            make_test_stop("A", "120000", "120000", "120000", "120000", false),
            make_test_stop("B", "121000", "121000", "121000", "121000", true),
        ];
        let fp1 = compute_train_fingerprint(Some("ZEUS"), &s1);
        let fp2 = compute_train_fingerprint(Some("ZEUS"), &s2_delay);
        let fp3 = compute_train_fingerprint(Some("ZEUS"), &s3_skip);
        assert_ne!(fp1, fp2);
        assert_ne!(fp1, fp3);
        assert_ne!(fp2, fp3);
    }

    #[test]
    fn test_registry_full_delta_and_auto_prune() {
        let noon_ms: u64 = 1_796_727_600_000;
        let mut reg = LiveTrainsRegistry::new(noon_ms);
        let epoch = reg.epoch.clone();

        let t1 = make_test_record(
            "live_t1",
            vec![
                make_test_stop("A", "115000", "115000", "115000", "115000", false),
                make_test_stop("B", "121000", "121000", "121000", "121000", false),
            ],
            noon_ms,
        );
        assert!(matches!(reg.upsert_train(t1, noon_ms), Some(DeltaOp::Added(_))));
        let v1 = reg.version;

        // Full response initially
        let full = reg.build_response(None, None, noon_ms);
        assert_eq!(full["mode"], "full");
        assert_eq!(full["trains"].as_array().unwrap().len(), 1);

        // Add t2 and update t1 with delay
        let t2 = make_test_record(
            "live_t2",
            vec![
                make_test_stop("A", "115500", "115500", "115500", "115500", false),
                make_test_stop("B", "115900", "115900", "115900", "115900", false), // expires 12:01:00
            ],
            noon_ms,
        );
        assert!(matches!(reg.upsert_train(t2, noon_ms), Some(DeltaOp::Added(_))));

        let t1_delayed = make_test_record(
            "live_t1",
            vec![
                make_test_stop("A", "115000", "115000", "115000", "115000", false),
                make_test_stop("B", "121400", "121400", "121000", "121000", false),
            ],
            noon_ms,
        );
        assert!(matches!(reg.upsert_train(t1_delayed, noon_ms), Some(DeltaOp::Updated(_))));

        // Delta since v1 should contain t2 in added, t1 in updated, empty removed
        let delta = reg.build_response(Some(v1), Some(&epoch), noon_ms);
        assert_eq!(delta["mode"], "delta");
        assert_eq!(delta["added"].as_array().unwrap().len(), 1);
        assert_eq!(delta["updated"].as_array().unwrap().len(), 1);
        assert_eq!(delta["removed"].as_array().unwrap().len(), 0);

        // Advance time to 12:02:00 -> t2 (arrived 11:59 + 2 min = 12:01) should be pruned
        let later_ms = noon_ms + 120_000;
        let v2 = reg.version;
        let prune_delta = reg.prune_expired(later_ms).expect("t2 should expire");
        assert_eq!(prune_delta.removed, vec!["live_t2".to_string()]);

        let delta2 = reg.build_response(Some(v2), Some(&epoch), later_ms);
        assert_eq!(delta2["mode"], "delta");
        assert_eq!(delta2["removed"].as_array().unwrap(), &vec![json!("live_t2")]);

        // Epoch mismatch falls back to full
        let mismatch = reg.build_response(Some(v2), Some("wrong_epoch"), later_ms);
        assert_eq!(mismatch["mode"], "full");
        assert_eq!(mismatch["trains"].as_array().unwrap().len(), 1);
    }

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
