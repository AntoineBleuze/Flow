//! Agrégateur temps réel multi-villes (11 métropoles françaises) et SNCF (TER / TGV / OUIGO / Intercités).
//! Centralise les appels GTFS-RT, SIRI, OpenDataSoft, OGC GeoJSON et TrainNomade/Navitia avec cache TTL.

use crate::gtfs_rt::{self, FeedMessage};
use base64::{engine::general_purpose::STANDARD as BASE64, Engine};
use chrono::{DateTime, Datelike, NaiveDateTime, TimeZone, Timelike, Utc};
use chrono_tz::Europe::Paris;
use reqwest::Client;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex as StdMutex, OnceLock,
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tokio::sync::{Mutex, Notify, RwLock, Semaphore};

const GTFS_FEED_TTL: Duration = Duration::from_secs(25);
const JSON_QUERY_TTL: Duration = Duration::from_secs(25);
const LIVE_TRAINS_TTL: Duration = Duration::from_secs(20);
const SNCF_CACHE_TTL: Duration = Duration::from_secs(45);
const MAX_CACHE_ENTRIES: usize = 250;
const MS_PER_DAY: u64 = 86_400_000;
const FLOW_SERVER_UA: &str = "FlowServer/1.0 (contact: apiflow)";

fn now_epoch_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

struct CityQuotaBucket {
    label: &'static str,
    daily_limit: u64,
    reset_lock: StdMutex<()>,
    day: AtomicU64,
    used: AtomicU64,
    circuit_open_until_ms: AtomicU64,
}

impl CityQuotaBucket {
    const fn new(label: &'static str, daily_limit: u64) -> Self {
        Self {
            label,
            daily_limit,
            reset_lock: StdMutex::new(()),
            day: AtomicU64::new(0),
            used: AtomicU64::new(0),
            circuit_open_until_ms: AtomicU64::new(0),
        }
    }

    fn maybe_reset(&self, now_ms: u64) {
        let today = now_ms / MS_PER_DAY;
        if self.day.load(Ordering::Acquire) == today {
            return;
        }
        let _guard = self.reset_lock.lock().unwrap_or_else(|e| e.into_inner());
        if self.day.load(Ordering::Relaxed) != today {
            self.used.store(0, Ordering::Release);
            self.circuit_open_until_ms.store(0, Ordering::Release);
            self.day.store(today, Ordering::Release);
        }
    }

    fn try_acquire(&self, now_ms: u64) -> bool {
        self.maybe_reset(now_ms);
        if now_ms < self.circuit_open_until_ms.load(Ordering::Acquire) {
            return false;
        }
        self.used
            .try_update(Ordering::AcqRel, Ordering::Acquire, |u| {
                if u < self.daily_limit {
                    Some(u + 1)
                } else {
                    None
                }
            })
            .is_ok()
    }

    fn record_status(&self, status: u16, now_ms: u64) {
        self.maybe_reset(now_ms);
        if status == 429 {
            self.circuit_open_until_ms
                .store(now_ms.saturating_add(120_000), Ordering::Release);
        } else if status >= 500 {
            self.circuit_open_until_ms
                .store(now_ms.saturating_add(30_000), Ordering::Release);
        }
    }

    fn snapshot(&self, now_ms: u64) -> Value {
        self.maybe_reset(now_ms);
        let open_until = self.circuit_open_until_ms.load(Ordering::Acquire);
        serde_json::json!({
            "label": self.label,
            "localUsed": self.used.load(Ordering::Acquire),
            "localLimit": self.daily_limit,
            "circuitOpen": now_ms < open_until,
        })
    }
}

pub struct RegionalQuotaTracker {
    tisseo: CityQuotaBucket,
    cts: CityQuotaBucket,
    tcl: CityQuotaBucket,
    star: CityQuotaBucket,
    ilevia: CityQuotaBucket,
    rtm: CityQuotaBucket,
    gtfs_proxy: CityQuotaBucket,
    sncf: CityQuotaBucket,
}

impl Default for RegionalQuotaTracker {
    fn default() -> Self {
        Self {
            tisseo: CityQuotaBucket::new("Toulouse (Tisséo)", 25_000),
            cts: CityQuotaBucket::new("Strasbourg (CTS)", 8_000),
            tcl: CityQuotaBucket::new("Lyon (TCL)", 15_000),
            star: CityQuotaBucket::new("Rennes (STAR)", 15_000),
            ilevia: CityQuotaBucket::new("Lille (ilévia)", 20_000),
            rtm: CityQuotaBucket::new("Marseille (RTM)", 20_000),
            gtfs_proxy: CityQuotaBucket::new("GTFS-RT Villes", 30_000),
            sncf: CityQuotaBucket::new("SNCF National", 15_000),
        }
    }
}

impl RegionalQuotaTracker {
    fn bucket_for_city(&self, city: &str) -> &CityQuotaBucket {
        match city {
            "toulouse" => &self.tisseo,
            "strasbourg" => &self.cts,
            "lyon" => &self.tcl,
            "rennes" => &self.star,
            "lille" => &self.ilevia,
            "marseille" => &self.rtm,
            "sncf" => &self.sncf,
            _ => &self.gtfs_proxy,
        }
    }

    pub fn try_acquire(&self, city: &str) -> bool {
        self.bucket_for_city(city).try_acquire(now_epoch_ms())
    }

    pub fn record_status(&self, city: &str, status: u16) {
        self.bucket_for_city(city).record_status(status, now_epoch_ms());
    }

    pub fn snapshot(&self, now_ms: u64) -> Value {
        serde_json::json!({
            "toulouse": self.tisseo.snapshot(now_ms),
            "strasbourg": self.cts.snapshot(now_ms),
            "lyon": self.tcl.snapshot(now_ms),
            "rennes": self.star.snapshot(now_ms),
            "lille": self.ilevia.snapshot(now_ms),
            "marseille": self.rtm.snapshot(now_ms),
            "gtfsVilles": self.gtfs_proxy.snapshot(now_ms),
            "sncf": self.sncf.snapshot(now_ms),
        })
    }
}

#[derive(Clone, Default)]
pub struct RegionalKeys {
    pub sncf_api_key: Option<String>,
    pub tisseo_api_key: Option<String>,
    pub cts_api_key: Option<String>,
    pub tcl_api_key: Option<String>,
    pub star_api_key: Option<String>,
    pub datagouv_api_key: Option<String>,
    pub transport_datagouv_token: Option<String>,
}

impl RegionalKeys {
    pub fn from_env() -> Self {
        let non_empty = |k: &str| {
            std::env::var(k)
                .ok()
                .map(|v| v.trim().to_string())
                .filter(|v| !v.is_empty())
        };
        Self {
            sncf_api_key: non_empty("SNCF_API_KEY"),
            tisseo_api_key: non_empty("TISSEO_API_KEY"),
            cts_api_key: non_empty("CTS_API_KEY"),
            tcl_api_key: non_empty("TCL_API_KEY"),
            star_api_key: non_empty("STAR_API_KEY"),
            datagouv_api_key: non_empty("DATAGOUV_API_KEY"),
            transport_datagouv_token: non_empty("TRANSPORT_DATAGOUV_TOKEN"),
        }
    }
}

#[derive(Clone, Serialize)]
pub struct ServerRegionalDeparture {
    pub id: String,
    pub route_id: String,
    pub line_code: String,
    pub direction: String,
    /// Format Navitia Europe/Paris: YYYYMMDDTHHMMSS
    pub departure_time: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base_departure_time: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub delay_minutes: Option<i32>,
    pub is_cancelled: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub realtime_status: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub platform: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub train_number: Option<String>,
    pub network: String,
    pub mode: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub color_hex: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text_color_hex: Option<String>,
    pub source: String,
}

#[derive(Clone, Serialize)]
pub struct ServerRegionalAlert {
    pub id: String,
    pub route_ids: Vec<String>,
    pub line_codes: Vec<String>,
    pub title: String,
    pub message: String,
    /// "normal" | "warning" | "blocked"
    pub severity: String,
    pub effect: String,
    pub source: String,
}

#[derive(Clone, Serialize)]
pub struct ServerLiveStop {
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stop_area_id: Option<String>,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lat: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lon: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub arrival_time: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub departure_time: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base_arrival_time: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base_departure_time: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub skipped_stop: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub deleted_stop: Option<bool>,
}

#[derive(Clone, Serialize)]
pub struct ServerLiveTrain {
    pub id: String,
    pub vehicle_journey_id: String,
    pub line_code: String,
    pub transport_type: String,
    pub color_hex: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mission_code: Option<String>,
    pub origin_name: String,
    pub terminus_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub departure_time: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub arrival_time: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub theoretical_arrival_time: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expires_at_ms: Option<u64>,
    pub stops: Vec<ServerLiveStop>,
}

#[derive(Clone, Serialize)]
pub struct ServerLiveTrainsPayload {
    pub mode: String,
    pub version: u64,
    pub updated_at: u64,
    pub trains: Vec<ServerLiveTrain>,
}

#[derive(Clone)]
struct CachedLiveTrains {
    fetched_at: Instant,
    payload: ServerLiveTrainsPayload,
}

#[derive(Clone)]
struct CachedFeed {
    fetched_at: Instant,
    feed: Arc<FeedMessage>,
}

#[derive(Clone)]
struct CachedDepartures {
    fetched_at: Instant,
    items: Vec<ServerRegionalDeparture>,
}

#[derive(Clone)]
struct CachedAlerts {
    fetched_at: Instant,
    items: Vec<ServerRegionalAlert>,
}

pub struct RegionalState {
    http: Client,
    pub keys: RegionalKeys,
    sem: Arc<Semaphore>,
    gtfs_cache: RwLock<HashMap<String, CachedFeed>>,
    departures_cache: RwLock<HashMap<String, CachedDepartures>>,
    sncf_cache: RwLock<HashMap<String, CachedDepartures>>,
    alerts_cache: RwLock<HashMap<String, CachedAlerts>>,
    live_trains_cache: RwLock<HashMap<String, CachedLiveTrains>>,
    in_flight: Mutex<HashMap<String, Arc<Notify>>>,
    pub quotas: RegionalQuotaTracker,
}

impl RegionalState {
    pub fn new(http: Client, keys: RegionalKeys) -> Self {
        Self {
            http,
            keys,
            sem: Arc::new(Semaphore::new(8)),
            gtfs_cache: RwLock::new(HashMap::new()),
            departures_cache: RwLock::new(HashMap::new()),
            sncf_cache: RwLock::new(HashMap::new()),
            alerts_cache: RwLock::new(HashMap::new()),
            live_trains_cache: RwLock::new(HashMap::new()),
            in_flight: Mutex::new(HashMap::new()),
            quotas: RegionalQuotaTracker::default(),
        }
    }

    pub fn quotas_snapshot(&self, now_ms: u64) -> Value {
        self.quotas.snapshot(now_ms)
    }

    pub fn supported_cities(&self) -> Vec<Value> {
        vec![
            serde_json::json!({ "id": "paris", "name": "Paris & Île-de-France", "network": "IDFM", "rt_ready": true }),
            serde_json::json!({ "id": "lyon", "name": "Lyon", "network": "TCL", "rt_ready": self.keys.tcl_api_key.is_some() }),
            serde_json::json!({ "id": "marseille", "name": "Marseille", "network": "RTM", "rt_ready": true }),
            serde_json::json!({ "id": "bordeaux", "name": "Bordeaux", "network": "TBM", "rt_ready": true }),
            serde_json::json!({ "id": "toulouse", "name": "Toulouse", "network": "Tisséo", "rt_ready": true }),
            serde_json::json!({ "id": "lille", "name": "Lille", "network": "ilévia", "rt_ready": true }),
            serde_json::json!({ "id": "nantes", "name": "Nantes", "network": "Naolib", "rt_ready": true }),
            serde_json::json!({ "id": "strasbourg", "name": "Strasbourg", "network": "CTS", "rt_ready": self.keys.cts_api_key.is_some() }),
            serde_json::json!({ "id": "rennes", "name": "Rennes", "network": "STAR", "rt_ready": true }),
            serde_json::json!({ "id": "montpellier", "name": "Montpellier", "network": "TaM", "rt_ready": true }),
            serde_json::json!({ "id": "nice", "name": "Nice", "network": "Lignes d'Azur", "rt_ready": true }),
            serde_json::json!({ "id": "toulon", "name": "Toulon", "network": "Réseau Mistral", "rt_ready": true }),
        ]
    }

    async fn fetch_gtfs_rt(&self, cache_key: &str, url: &str) -> Option<Arc<FeedMessage>> {
        {
            let guard = self.gtfs_cache.read().await;
            if let Some(entry) = guard.get(cache_key) {
                if entry.fetched_at.elapsed() < GTFS_FEED_TTL {
                    return Some(Arc::clone(&entry.feed));
                }
            }
        }

        let (notify, is_leader) = {
            let mut inflight = self.in_flight.lock().await;
            if let Some(existing) = inflight.get(cache_key) {
                (Arc::clone(existing), false)
            } else {
                let n = Arc::new(Notify::new());
                inflight.insert(cache_key.to_string(), Arc::clone(&n));
                (n, true)
            }
        };

        if !is_leader {
            notify.notified().await;
            let guard = self.gtfs_cache.read().await;
            return guard
                .get(cache_key)
                .filter(|e| e.fetched_at.elapsed() < GTFS_FEED_TTL)
                .map(|e| Arc::clone(&e.feed));
        }

        let quota_city = if cache_key.starts_with("sncf") {
            "sncf"
        } else if cache_key.starts_with("toulouse") {
            "toulouse"
        } else if cache_key.starts_with("marseille") {
            "marseille"
        } else if cache_key.starts_with("lille") {
            "lille"
        } else {
            "gtfs"
        };

        let result = async {
            if !self.quotas.try_acquire(quota_city) {
                return None;
            }
            let _permit = self.sem.acquire().await.ok()?;
            let mut req = self
                .http
                .get(url)
                .header("User-Agent", FLOW_SERVER_UA)
                .timeout(Duration::from_secs(12));
            if url.contains("proxy.transport.data.gouv.fr") {
                if let Some(ref tok) = self.keys.transport_datagouv_token {
                    req = req.header("Authorization", tok.as_str());
                }
            }
            let resp = req.send().await.ok()?;
            let status = resp.status().as_u16();
            self.quotas.record_status(quota_city, status);
            if !resp.status().is_success() {
                return None;
            }
            let bytes = resp.bytes().await.ok()?;
            if bytes.is_empty() {
                return None;
            }

            let feed =
                Arc::new(tokio::task::spawn_blocking(move || gtfs_rt::parse_feed(&bytes)).await.ok()?);
            {
                let mut guard = self.gtfs_cache.write().await;
                if guard.len() >= MAX_CACHE_ENTRIES {
                    guard.retain(|_, v| v.fetched_at.elapsed() < GTFS_FEED_TTL);
                }
                guard.insert(
                    cache_key.to_string(),
                    CachedFeed {
                        fetched_at: Instant::now(),
                        feed: Arc::clone(&feed),
                    },
                );
            }
            Some(feed)
        }
        .await;

        {
            let mut inflight = self.in_flight.lock().await;
            inflight.remove(cache_key);
        }
        notify.notify_waiters();
        result
    }

    // ============================================================
    // Départs régionaux
    // ============================================================

    pub async fn fetch_city_departures(
        &self,
        city: &str,
        stop_ids: &[String],
        station_name: Option<&str>,
    ) -> Result<Vec<ServerRegionalDeparture>, String> {
        let city_lc = city.to_lowercase();
        let clean_stops: Vec<String> = stop_ids
            .iter()
            .map(|s| strip_regional_prefix(s))
            .filter(|s| !s.is_empty())
            .collect();

        let mut sorted_key_stops = clean_stops.clone();
        sorted_key_stops.sort();
        let cache_key = format!(
            "dep:{}:{}:{}",
            city_lc,
            sorted_key_stops.join(","),
            station_name.unwrap_or("")
        );

        {
            let guard = self.departures_cache.read().await;
            if let Some(entry) = guard.get(&cache_key) {
                if entry.fetched_at.elapsed() < JSON_QUERY_TTL {
                    return Ok(entry.items.clone());
                }
            }
        }

        let deps = match city_lc.as_str() {
            "bordeaux" => self
                .gtfs_rt_departures(
                    "bordeaux_tu",
                    "https://bdx.mecatran.com/utw/ws/gtfsfeed/realtime/bordeaux?apiKey=opendata-bordeaux-metropole-flux-gtfs-rt",
                    &clean_stops,
                    "TBM",
                    "bus",
                )
                .await,
            "toulouse" => {
                let mut res = Vec::new();
                if let Some(ref key) = self.keys.tisseo_api_key {
                    if self.quotas.try_acquire("toulouse") {
                        res = self.fetch_tisseo_v2_departures(&clean_stops, key).await;
                    }
                }
                if res.is_empty() {
                    res = self
                        .gtfs_rt_departures(
                            "toulouse_tu",
                            "https://api.tisseo.fr/opendata/gtfsrt/GtfsRt.pb",
                            &clean_stops,
                            "Tisséo",
                            "bus",
                        )
                        .await;
                }
                res
            }
            "nantes" => self
                .gtfs_rt_departures(
                    "nantes_tu",
                    "https://proxy.transport.data.gouv.fr/resource/naolib-nantes-gtfs-rt-trip-update",
                    &clean_stops,
                    "Naolib",
                    "bus",
                )
                .await,
            "montpellier" => self
                .gtfs_rt_departures(
                    "montpellier_tu",
                    "https://gtfsproxy.e-tam.fr/COMMON/TripUpdate.pb",
                    &clean_stops,
                    "TaM",
                    "tram",
                )
                .await,
            "nice" => self
                .gtfs_rt_departures(
                    "nice_tu",
                    "https://ara-api.enroute.mobi/rla/gtfs/trip-updates",
                    &clean_stops,
                    "Lignes d'Azur",
                    "tram",
                )
                .await,
            "toulon" => {
                let mut deps = self
                    .gtfs_rt_departures(
                        "toulon_tu",
                        "https://feed-rdtpm-toulon.ratpdev.com/TripUpdate/GTFS-RT",
                        &clean_stops,
                        "Réseau Mistral",
                        "bus",
                    )
                    .await;
                let covered_routes: HashSet<String> = deps
                    .iter()
                    .flat_map(|d| [d.route_id.to_uppercase(), d.line_code.to_uppercase()])
                    .collect();
                let static_deps = lookup_toulon_static_departures(&clean_stops, &covered_routes);
                if !static_deps.is_empty() {
                    deps.extend(static_deps);
                    deps.sort_by(|a, b| a.departure_time.cmp(&b.departure_time));
                    deps.truncate(24);
                }
                deps
            }
            "lille" => {
                let ogc = if self.quotas.try_acquire("lille") {
                    self.fetch_lille_ogc_departures(&clean_stops, station_name).await
                } else {
                    Vec::new()
                };
                if !ogc.is_empty() {
                    ogc
                } else {
                    self.gtfs_rt_departures(
                        "lille_tu",
                        "https://proxy.transport.data.gouv.fr/resource/ilevia-lille-gtfs-rt",
                        &clean_stops,
                        "ilévia",
                        "bus",
                    )
                    .await
                }
            }
            "rennes" => {
                if self.quotas.try_acquire("rennes") {
                    self.fetch_rennes_departures(&clean_stops).await
                } else {
                    Vec::new()
                }
            }
            "marseille" => {
                if self.quotas.try_acquire("marseille") {
                    self.fetch_marseille_departures(&clean_stops).await
                } else {
                    Vec::new()
                }
            }
            "strasbourg" => {
                let Some(ref token) = self.keys.cts_api_key else {
                    return Ok(Vec::new());
                };
                if self.quotas.try_acquire("strasbourg") {
                    self.fetch_cts_siri_departures(&clean_stops, token).await
                } else {
                    Vec::new()
                }
            }
            "lyon" => {
                let Some(ref creds) = self.keys.tcl_api_key else {
                    return Ok(Vec::new());
                };
                if self.quotas.try_acquire("lyon") {
                    self.fetch_lyon_siri_departures(&clean_stops, creds).await
                } else {
                    Vec::new()
                }
            }
            other => return Err(format!("Ville non supportée: {}", other)),
        };

        if !deps.is_empty() {
            let mut guard = self.departures_cache.write().await;
            if guard.len() >= MAX_CACHE_ENTRIES {
                guard.retain(|_, v| v.fetched_at.elapsed() < JSON_QUERY_TTL);
            }
            guard.insert(
                cache_key,
                CachedDepartures {
                    fetched_at: Instant::now(),
                    items: deps.clone(),
                },
            );
        }
        Ok(deps)
    }

    async fn gtfs_rt_departures(
        &self,
        cache_key: &str,
        url: &str,
        stop_ids: &[String],
        network: &str,
        default_mode: &str,
    ) -> Vec<ServerRegionalDeparture> {
        let Some(feed) = self.fetch_gtfs_rt(cache_key, url).await else {
            return Vec::new();
        };
        let norm_targets: HashSet<String> = stop_ids.iter().map(|s| normalize_stop_id(s)).collect();
        let raw_targets: HashSet<&str> = stop_ids.iter().map(|s| s.as_str()).collect();

        let now_epoch = Utc::now().timestamp();
        let max_epoch = now_epoch + 4 * 3600;
        let mut out = Vec::new();

        for tu in &feed.trip_updates {
            for stu in &tu.stop_time_updates {
                if stu.schedule_relationship == 1 {
                    continue;
                }
                let matched = raw_targets.contains(stu.stop_id.as_str())
                    || norm_targets.contains(&normalize_stop_id(&stu.stop_id));
                if !matched {
                    continue;
                }
                let epoch = match stu.departure_time.or(stu.arrival_time) {
                    Some(t) => t,
                    None => match stu.departure_delay.or(stu.arrival_delay) {
                        Some(d) => now_epoch + (d.max(60) as i64),
                        None => continue,
                    },
                };
                if epoch < now_epoch - 60 || epoch > max_epoch {
                    continue;
                }

                let delay_sec = stu.departure_delay.or(stu.arrival_delay).unwrap_or(0);
                let delay_min = if delay_sec >= 60 { Some(delay_sec / 60) } else { None };
                let code = clean_route_code(&tu.route_id);
                let dep_str = epoch_to_navitia(epoch);

                out.push(ServerRegionalDeparture {
                    id: format!("{}_{}_{}", tu.trip_id, stu.stop_id, epoch),
                    route_id: tu.route_id.clone(),
                    line_code: code.clone(),
                    direction: format!("Ligne {}", code),
                    departure_time: dep_str,
                    base_departure_time: None,
                    delay_minutes: delay_min,
                    is_cancelled: false,
                    realtime_status: if delay_min.is_some() { Some("Retardé".into()) } else { Some("Temps réel".into()) },
                    platform: None,
                    train_number: None,
                    network: network.to_string(),
                    mode: default_mode.to_string(),
                    color_hex: None,
                    text_color_hex: None,
                    source: "gtfs-rt".to_string(),
                });
            }
        }

        out.sort_by(|a, b| a.departure_time.cmp(&b.departure_time));
        out.truncate(24);
        out
    }

    async fn fetch_tisseo_v2_departures(&self, stop_ids: &[String], api_key: &str) -> Vec<ServerRegionalDeparture> {
        let mut out = Vec::new();
        for sid in stop_ids.iter().take(4) {
            let url = format!(
                "https://api.tisseo.fr/v2/stops_schedules.json?stopAreaId={}&number=12&key={}",
                urlencoding(sid),
                urlencoding(api_key)
            );
            let Ok(resp) = self.http.get(&url).header("User-Agent", FLOW_SERVER_UA).timeout(Duration::from_secs(8)).send().await else {
                continue;
            };
            if !resp.status().is_success() {
                continue;
            }
            let Ok(json) = resp.json::<Value>().await else { continue };
            let Some(deps) = json.pointer("/departures/departure").and_then(|v| v.as_array()) else { continue };
            for d in deps {
                let Some(dt_raw) = d.get("dateTime").and_then(|v| v.as_str()) else { continue };
                let Some(dep_navitia) = parse_any_paris_datetime_to_navitia(dt_raw) else { continue };
                let code = d.pointer("/line/shortName").and_then(|v| v.as_str()).unwrap_or("?").to_string();
                let dir = d.pointer("/destination/0/name").and_then(|v| v.as_str()).unwrap_or(&code).to_string();
                let color = d.pointer("/line/bgXmlColor").and_then(|v| v.as_str()).map(|s| s.trim_start_matches('#').to_string());
                let tcolor = d.pointer("/line/fgXmlColor").and_then(|v| v.as_str()).map(|s| s.trim_start_matches('#').to_string());
                out.push(ServerRegionalDeparture {
                    id: format!("tisseo_{}_{}", code, dep_navitia),
                    route_id: code.clone(),
                    line_code: code,
                    direction: dir,
                    departure_time: dep_navitia,
                    base_departure_time: None,
                    delay_minutes: None,
                    is_cancelled: false,
                    realtime_status: Some("Temps réel".into()),
                    platform: None,
                    train_number: None,
                    network: "Tisséo".into(),
                    mode: "bus".into(),
                    color_hex: color,
                    text_color_hex: tcolor,
                    source: "tisseo-v2".into(),
                });
            }
        }
        out.sort_by(|a, b| a.departure_time.cmp(&b.departure_time));
        out.truncate(24);
        out
    }

    async fn fetch_rennes_departures(&self, stop_ids: &[String]) -> Vec<ServerRegionalDeparture> {
        let cleaned: Vec<String> = stop_ids
            .iter()
            .take(5)
            .map(|s| s.strip_prefix("7-").unwrap_or(s).to_string())
            .collect();
        if cleaned.is_empty() {
            return Vec::new();
        }

        let filter = cleaned
            .iter()
            .map(|s| format!("idarret%3D%22{}%22", urlencoding(s)))
            .collect::<Vec<_>>()
            .join("%20OR%20");

        let mut out = Vec::new();
        for (dataset, mode) in [
            ("tco-metro-circulation-passages-tr", "metro"),
            ("tco-bus-circulation-passages-tr", "bus"),
        ] {
            let mut url = format!(
                "https://data.explore.star.fr/api/explore/v2.1/catalog/datasets/{}/records?where={}&order_by=depart%20ASC&limit=20",
                dataset, filter
            );
            if let Some(ref key) = self.keys.star_api_key {
                url.push_str(&format!("&apikey={}", urlencoding(key)));
            }
            let Ok(resp) = self.http.get(&url).header("User-Agent", FLOW_SERVER_UA).timeout(Duration::from_secs(8)).send().await else {
                continue;
            };
            if !resp.status().is_success() {
                continue;
            }
            let Ok(json) = resp.json::<Value>().await else { continue };
            let Some(results) = json.get("results").and_then(|v| v.as_array()) else { continue };
            for r in results {
                let raw_dt = r.get("depart").or_else(|| r.get("arrivee")).and_then(|v| v.as_str());
                let Some(raw_dt) = raw_dt else { continue };
                let Some(dep_navitia) = parse_any_paris_datetime_to_navitia(raw_dt) else { continue };
                let code = r.get("nomcourtligne").and_then(|v| v.as_str()).unwrap_or("?").to_string();
                let dir = r.get("destination").and_then(|v| v.as_str()).unwrap_or(&code).to_string();
                let route_id = r.get("idligne").and_then(|v| v.as_str()).unwrap_or(&code).to_string();
                out.push(ServerRegionalDeparture {
                    id: format!("star_{}_{}", code, dep_navitia),
                    route_id,
                    line_code: code,
                    direction: dir,
                    departure_time: dep_navitia,
                    base_departure_time: None,
                    delay_minutes: None,
                    is_cancelled: false,
                    realtime_status: Some("Temps réel".into()),
                    platform: None,
                    train_number: None,
                    network: "STAR".into(),
                    mode: mode.into(),
                    color_hex: None,
                    text_color_hex: None,
                    source: "star-explore".into(),
                });
            }
        }

        out.sort_by(|a, b| a.departure_time.cmp(&b.departure_time));
        out.truncate(24);
        out
    }

    async fn fetch_lille_ogc_departures(&self, stop_ids: &[String], station_name: Option<&str>) -> Vec<ServerRegionalDeparture> {
        let mut cql_parts: Vec<String> = Vec::new();
        for sid in stop_ids.iter().take(4) {
            cql_parts.push(format!("identifiant_station='{}'", sid.replace('\'', "''")));
        }
        if cql_parts.is_empty() {
            if let Some(name) = station_name {
                cql_parts.push(format!("nom_station ILIKE '%{}%'", name.replace('\'', "''")));
            }
        }
        if cql_parts.is_empty() {
            return Vec::new();
        }
        let filter = cql_parts.join(" OR ");
        let url = format!(
            "https://data.lillemetropole.fr/geoserver/ogc/features/v1/collections/dsp_ilevia:prochains_passages/items?f=json&limit=25&filter={}&filter-lang=cql2-text",
            urlencoding(&filter)
        );
        let Ok(resp) = self.http.get(&url).header("User-Agent", FLOW_SERVER_UA).timeout(Duration::from_secs(8)).send().await else {
            return Vec::new();
        };
        if !resp.status().is_success() {
            return Vec::new();
        }
        let Ok(json) = resp.json::<Value>().await else { return Vec::new() };
        let Some(features) = json.get("features").and_then(|v| v.as_array()) else { return Vec::new() };

        let mut out = Vec::new();
        for feat in features {
            let Some(props) = feat.get("properties") else { continue };
            let raw_dt = props.get("heure_estimee_depart")
                .or_else(|| props.get("heure_theorique_depart"))
                .and_then(|v| v.as_str());
            let Some(raw_dt) = raw_dt else { continue };
            let Some(dep_navitia) = parse_any_paris_datetime_to_navitia(raw_dt) else { continue };
            let code = props.get("code_ligne").and_then(|v| v.as_str()).unwrap_or("?").to_string();
            let dir = props.get("sens_ligne").and_then(|v| v.as_str()).unwrap_or(&code).to_string();
            out.push(ServerRegionalDeparture {
                id: format!("ilevia_{}_{}", code, dep_navitia),
                route_id: code.clone(),
                line_code: code,
                direction: dir,
                departure_time: dep_navitia,
                base_departure_time: None,
                delay_minutes: None,
                is_cancelled: false,
                realtime_status: Some("Temps réel".into()),
                platform: None,
                train_number: None,
                network: "ilévia".into(),
                mode: "bus".into(),
                color_hex: None,
                text_color_hex: None,
                source: "ilevia-ogc".into(),
            });
        }
        out.sort_by(|a, b| a.departure_time.cmp(&b.departure_time));
        out.truncate(24);
        out
    }

    async fn fetch_marseille_departures(&self, stop_ids: &[String]) -> Vec<ServerRegionalDeparture> {
        let mut out = Vec::new();
        for sid in stop_ids.iter().take(4) {
            let url = format!(
                "https://api-mobilite.rbgl.fr/api/v1/RTM/getStopMonitoring?stop_id={}",
                urlencoding(sid)
            );
            let Ok(resp) = self.http.get(&url).header("User-Agent", FLOW_SERVER_UA).timeout(Duration::from_secs(8)).send().await else {
                continue;
            };
            if !resp.status().is_success() {
                continue;
            }
            let Ok(items) = resp.json::<Vec<Value>>().await else { continue };
            for item in items {
                let raw_dt = item.get("expectedDepartureTime")
                    .or_else(|| item.get("aimedDepartureTime"))
                    .and_then(|v| v.as_str());
                let Some(raw_dt) = raw_dt else { continue };
                let Some(dep_navitia) = parse_any_paris_datetime_to_navitia(raw_dt) else { continue };
                let code = item.get("lineRef").and_then(|v| v.as_str()).unwrap_or("?").to_string();
                let dir = item.get("destinationName").and_then(|v| v.as_str()).unwrap_or(&code).to_string();
                out.push(ServerRegionalDeparture {
                    id: format!("rtm_{}_{}", code, dep_navitia),
                    route_id: code.clone(),
                    line_code: code,
                    direction: dir,
                    departure_time: dep_navitia,
                    base_departure_time: None,
                    delay_minutes: None,
                    is_cancelled: false,
                    realtime_status: Some("Temps réel".into()),
                    platform: None,
                    train_number: None,
                    network: "RTM".into(),
                    mode: "metro".into(),
                    color_hex: None,
                    text_color_hex: None,
                    source: "rtm-rbgl".into(),
                });
            }
        }
        out.sort_by(|a, b| a.departure_time.cmp(&b.departure_time));
        out.truncate(24);
        out
    }

    async fn fetch_cts_siri_departures(&self, stop_ids: &[String], token: &str) -> Vec<ServerRegionalDeparture> {
        let mut out = Vec::new();
        let auth = format!("Basic {}", BASE64.encode(format!("{}:", token)));
        for sid in stop_ids.iter().take(4) {
            let url = format!(
                "https://api.cts-strasbourg.eu/v1/siri/2.0/stop-monitoring?MonitoringRef={}",
                urlencoding(sid)
            );
            let Ok(resp) = self.http.get(&url).header("Authorization", &auth).header("User-Agent", FLOW_SERVER_UA).timeout(Duration::from_secs(8)).send().await else {
                continue;
            };
            if !resp.status().is_success() {
                continue;
            }
            let Ok(json) = resp.json::<Value>().await else { continue };
            let Some(deliveries) = json.pointer("/ServiceDelivery/StopMonitoringDelivery").and_then(|v| v.as_array()) else { continue };
            for del in deliveries {
                let Some(visits) = del.get("MonitoredStopVisit").and_then(|v| v.as_array()) else { continue };
                for v in visits {
                    let Some(mvj) = v.get("MonitoredVehicleJourney") else { continue };
                    let call = mvj.get("MonitoredCall");
                    let raw_dt = call.and_then(|c| c.get("ExpectedDepartureTime").or_else(|| c.get("ExpectedArrivalTime")))
                        .and_then(|x| x.as_str());
                    let Some(raw_dt) = raw_dt else { continue };
                    let Some(dep_navitia) = parse_any_paris_datetime_to_navitia(raw_dt) else { continue };
                    let code = mvj.get("PublishedLineName").and_then(|x| x.as_str()).unwrap_or("?").to_string();
                    let dir = mvj.get("DestinationName").and_then(|x| x.as_str()).unwrap_or(&code).to_string();
                    out.push(ServerRegionalDeparture {
                        id: format!("cts_{}_{}", code, dep_navitia),
                        route_id: code.clone(),
                        line_code: code,
                        direction: dir,
                        departure_time: dep_navitia,
                        base_departure_time: None,
                        delay_minutes: None,
                        is_cancelled: false,
                        realtime_status: Some("Temps réel".into()),
                        platform: None,
                        train_number: None,
                        network: "CTS".into(),
                        mode: "tram".into(),
                        color_hex: None,
                        text_color_hex: None,
                        source: "cts-siri".into(),
                    });
                }
            }
        }
        out.sort_by(|a, b| a.departure_time.cmp(&b.departure_time));
        out.truncate(24);
        out
    }

    async fn fetch_lyon_siri_departures(&self, stop_ids: &[String], credentials: &str) -> Vec<ServerRegionalDeparture> {
        let mut out = Vec::new();
        let auth = format!("Basic {}", BASE64.encode(credentials));

        // 1. Datapusher WS officiel (`tcl_sytral.tclpassagearret`) filtré par identifiant TITAN
        let numeric_ids: Vec<&str> = stop_ids
            .iter()
            .map(|s| s.as_str())
            .filter(|s| !s.is_empty() && s.chars().all(|c| c.is_ascii_digit()))
            .take(20)
            .collect();
        if !numeric_ids.is_empty() {
            let dp_url = format!(
                "https://data.grandlyon.com/fr/datapusher/ws/rdata/tcl_sytral.tclpassagearret/all.json?id__in={}&maxfeatures=100",
                urlencoding(&numeric_ids.join(","))
            );
            if let Ok(resp) = self.http.get(&dp_url).header("Authorization", &auth).header("User-Agent", FLOW_SERVER_UA).timeout(Duration::from_secs(8)).send().await {
                if resp.status().is_success() {
                    if let Ok(json) = resp.json::<Value>().await {
                        if let Some(values) = json.get("values").and_then(|v| v.as_array()) {
                            for v in values {
                                let Some(raw_dt) = v.get("heurepassage").and_then(|x| x.as_str()) else { continue };
                                let Some(dep_navitia) = parse_any_paris_datetime_to_navitia(raw_dt) else { continue };
                                let code = v.get("ligne").and_then(|x| x.as_str()).unwrap_or("?").to_string();
                                let dir = v.get("direction").and_then(|x| x.as_str()).unwrap_or(&code).to_string();
                                let kind = v.get("type").and_then(|x| x.as_str()).unwrap_or("E");
                                let rt_status = if kind == "E" { "Temps réel" } else { "Théorique" };
                                let upper_code = code.to_uppercase();
                                let lyon_mode = if matches!(upper_code.as_str(), "A" | "B" | "C" | "D") {
                                    "metro"
                                } else if upper_code.starts_with('F') {
                                    "cable"
                                } else if upper_code.starts_with('T') || upper_code == "RX" {
                                    "tram"
                                } else {
                                    "bus"
                                };
                                out.push(ServerRegionalDeparture {
                                    id: format!("tcl_dp_{}_{}", code, dep_navitia),
                                    route_id: code.clone(),
                                    line_code: code,
                                    direction: dir,
                                    departure_time: dep_navitia,
                                    base_departure_time: None,
                                    delay_minutes: None,
                                    is_cancelled: false,
                                    realtime_status: Some(rt_status.into()),
                                    platform: None,
                                    train_number: None,
                                    network: "TCL".into(),
                                    mode: lyon_mode.into(),
                                    color_hex: None,
                                    text_color_hex: None,
                                    source: "tcl-datapusher".into(),
                                });
                            }
                        }
                    }
                }
            }
            if !out.is_empty() {
                out.sort_by(|a, b| a.departure_time.cmp(&b.departure_time));
                out.truncate(24);
                return out;
            }
        }

        // 2. Fallback SIRI Lite 2.0
        for sid in stop_ids.iter().take(4) {
            let url = format!(
                "https://data.grandlyon.com/siri-lite/2.0/stop-monitoring.json?MonitoringRef={}",
                urlencoding(sid)
            );
            let Ok(resp) = self.http.get(&url).header("Authorization", &auth).header("User-Agent", FLOW_SERVER_UA).timeout(Duration::from_secs(8)).send().await else {
                continue;
            };
            if !resp.status().is_success() {
                continue;
            }
            let Ok(json) = resp.json::<Value>().await else { continue };
            let Some(deliveries) = json.pointer("/Siri/ServiceDelivery/StopMonitoringDelivery").and_then(|v| v.as_array()) else { continue };
            for del in deliveries {
                let Some(visits) = del.get("MonitoredStopVisit").and_then(|v| v.as_array()) else { continue };
                for v in visits {
                    let Some(mvj) = v.get("MonitoredVehicleJourney") else { continue };
                    let call = mvj.get("MonitoredCall");
                    let raw_dt = call.and_then(|c| c.get("ExpectedDepartureTime").or_else(|| c.get("AimedDepartureTime")))
                        .and_then(|x| x.as_str());
                    let Some(raw_dt) = raw_dt else { continue };
                    let Some(dep_navitia) = parse_any_paris_datetime_to_navitia(raw_dt) else { continue };
                    let raw_line = mvj.pointer("/LineRef/value").and_then(|x| x.as_str()).unwrap_or("?");
                    let code = clean_route_code(raw_line);
                    let dir = mvj.pointer("/DestinationName/0/value").and_then(|x| x.as_str()).unwrap_or(&code).to_string();
                    out.push(ServerRegionalDeparture {
                        id: format!("tcl_{}_{}", code, dep_navitia),
                        route_id: raw_line.to_string(),
                        line_code: code,
                        direction: dir,
                        departure_time: dep_navitia,
                        base_departure_time: None,
                        delay_minutes: None,
                        is_cancelled: false,
                        realtime_status: Some("Temps réel".into()),
                        platform: None,
                        train_number: None,
                        network: "TCL".into(),
                        mode: "metro".into(),
                        color_hex: None,
                        text_color_hex: None,
                        source: "tcl-siri".into(),
                    });
                }
            }
        }
        out.sort_by(|a, b| a.departure_time.cmp(&b.departure_time));
        out.truncate(24);
        out
    }

    // ============================================================
    // Infos trafic régionales
    // ============================================================

    pub async fn fetch_city_traffic(&self, city: &str) -> Result<Vec<ServerRegionalAlert>, String> {
        let city_lc = city.to_lowercase();
        {
            let guard = self.alerts_cache.read().await;
            if let Some(entry) = guard.get(&city_lc) {
                if entry.fetched_at.elapsed() < JSON_QUERY_TTL {
                    return Ok(entry.items.clone());
                }
            }
        }

        let items = match city_lc.as_str() {
            "bordeaux" => {
                self.gtfs_rt_alerts(
                    "bordeaux_alerts",
                    "https://bdx.mecatran.com/utw/ws/gtfsfeed/alerts/bordeaux?apiKey=opendata-bordeaux-metropole-flux-gtfs-rt",
                )
                .await
            }
            "toulouse" => {
                self.gtfs_rt_alerts("toulouse_alerts", "https://api.tisseo.fr/opendata/gtfsrt/Alert.pb").await
            }
            "nantes" => {
                self.gtfs_rt_alerts(
                    "nantes_alerts",
                    "https://proxy.transport.data.gouv.fr/resource/naolib-nantes-gtfs-rt-alerts",
                )
                .await
            }
            "montpellier" => {
                self.gtfs_rt_alerts("montpellier_alerts", "https://gtfsproxy.e-tam.fr/COMMON/Alert.pb").await
            }
            "marseille" => {
                self.gtfs_rt_alerts(
                    "marseille_alerts",
                    "https://api-mobilite.rbgl.fr/api/v1/RTM/getServiceAlerts",
                )
                .await
            }
            "toulon" => {
                self.gtfs_rt_alerts(
                    "toulon_alerts",
                    "https://notify.ratpdev.com/api/networks/RD%20TPM/alerts/gtfsrt",
                )
                .await
            }
            "rennes" => {
                if self.quotas.try_acquire("rennes") {
                    self.fetch_rennes_alerts().await
                } else {
                    Vec::new()
                }
            }
            "lille" => {
                if self.quotas.try_acquire("lille") {
                    self.fetch_lille_alerts().await
                } else {
                    Vec::new()
                }
            }
            "strasbourg" => {
                if let Some(ref token) = self.keys.cts_api_key {
                    if self.quotas.try_acquire("strasbourg") {
                        self.fetch_cts_alerts(token).await
                    } else {
                        Vec::new()
                    }
                } else {
                    Vec::new()
                }
            }
            "lyon" => {
                if let Some(ref creds) = self.keys.tcl_api_key {
                    if self.quotas.try_acquire("lyon") {
                        self.fetch_lyon_alerts(creds).await
                    } else {
                        Vec::new()
                    }
                } else {
                    Vec::new()
                }
            }
            "nice" => Vec::new(),
            other => return Err(format!("Ville non supportée: {}", other)),
        };

        {
            let mut guard = self.alerts_cache.write().await;
            guard.insert(
                city_lc,
                CachedAlerts {
                    fetched_at: Instant::now(),
                    items: items.clone(),
                },
            );
        }
        Ok(items)
    }

    async fn gtfs_rt_alerts(&self, cache_key: &str, url: &str) -> Vec<ServerRegionalAlert> {
        let Some(feed) = self.fetch_gtfs_rt(cache_key, url).await else {
            return Vec::new();
        };
        feed.alerts
            .iter()
            .map(|al| {
                let is_blocked = al.effect == 1;
                let line_codes: Vec<String> = al.route_ids.iter().map(|r| clean_route_code(r)).collect();
                let title = if al.header_text.is_empty() {
                    "Perturbation en cours".to_string()
                } else {
                    al.header_text.clone()
                };
                let message = if al.description_text.is_empty() {
                    title.clone()
                } else {
                    al.description_text.clone()
                };
                ServerRegionalAlert {
                    id: al.entity_id.clone(),
                    route_ids: al.route_ids.clone(),
                    line_codes,
                    title,
                    message,
                    severity: if is_blocked { "blocked".into() } else { "warning".into() },
                    effect: if is_blocked { "NO_SERVICE".into() } else { "SIGNIFICANT_DELAYS".into() },
                    source: "gtfs-rt".into(),
                }
            })
            .collect()
    }

    async fn fetch_rennes_alerts(&self) -> Vec<ServerRegionalAlert> {
        let mut url = "https://data.explore.star.fr/api/explore/v2.1/catalog/datasets/tco-busmetro-trafic-alertes-tr/records?limit=50".to_string();
        if let Some(ref key) = self.keys.star_api_key {
            url.push_str(&format!("&apikey={}", urlencoding(key)));
        }
        let Ok(resp) = self.http.get(&url).header("User-Agent", FLOW_SERVER_UA).timeout(Duration::from_secs(8)).send().await else {
            return Vec::new();
        };
        let Ok(json) = resp.json::<Value>().await else { return Vec::new() };
        let Some(results) = json.get("results").and_then(|v| v.as_array()) else { return Vec::new() };

        results
            .iter()
            .enumerate()
            .filter_map(|(idx, r)| {
                let code = r.get("nomcourtligne").and_then(|v| v.as_str())?.to_string();
                let title = r.get("titre").and_then(|v| v.as_str()).unwrap_or("Perturbation STAR").to_string();
                let msg = r.get("description").and_then(|v| v.as_str()).unwrap_or(&title).to_string();
                let niv = r.get("niveau").and_then(|v| v.as_str()).unwrap_or("").to_lowercase();
                let is_blocked = niv.contains("bloqu") || niv.contains("interromp");
                Some(ServerRegionalAlert {
                    id: format!("star_al_{}", idx),
                    route_ids: vec![code.clone()],
                    line_codes: vec![code],
                    title,
                    message: msg,
                    severity: if is_blocked { "blocked".into() } else { "warning".into() },
                    effect: if is_blocked { "NO_SERVICE".into() } else { "SIGNIFICANT_DELAYS".into() },
                    source: "star-explore".into(),
                })
            })
            .collect()
    }

    async fn fetch_lille_alerts(&self) -> Vec<ServerRegionalAlert> {
        let url = "https://data.lillemetropole.fr/geoserver/ogc/features/v1/collections/dsp_ilevia:perturbations/items?f=json&limit=60";
        let Ok(resp) = self.http.get(url).header("User-Agent", FLOW_SERVER_UA).timeout(Duration::from_secs(8)).send().await else {
            return Vec::new();
        };
        let Ok(json) = resp.json::<Value>().await else { return Vec::new() };
        let Some(features) = json.get("features").and_then(|v| v.as_array()) else { return Vec::new() };

        features
            .iter()
            .enumerate()
            .filter_map(|(idx, f)| {
                let p = f.get("properties")?;
                let code = p.get("code_ligne").and_then(|v| v.as_str())?.to_string();
                let title = p.get("titre").and_then(|v| v.as_str()).unwrap_or("Perturbation ilévia").to_string();
                let msg = p.get("description").and_then(|v| v.as_str()).unwrap_or(&title).to_string();
                Some(ServerRegionalAlert {
                    id: format!("ilevia_al_{}", idx),
                    route_ids: vec![code.clone()],
                    line_codes: vec![code],
                    title,
                    message: msg,
                    severity: "warning".into(),
                    effect: "SIGNIFICANT_DELAYS".into(),
                    source: "ilevia-ogc".into(),
                })
            })
            .collect()
    }

    async fn fetch_cts_alerts(&self, token: &str) -> Vec<ServerRegionalAlert> {
        let auth = format!("Basic {}", BASE64.encode(format!("{}:", token)));
        let Ok(resp) = self.http
            .get("https://api.cts-strasbourg.eu/v1/siri/2.0/general-message")
            .header("Authorization", &auth)
            .header("User-Agent", FLOW_SERVER_UA)
            .timeout(Duration::from_secs(8))
            .send()
            .await
        else {
            return Vec::new();
        };
        let Ok(json) = resp.json::<Value>().await else { return Vec::new() };
        let mut out = Vec::new();
        let Some(deliveries) = json.pointer("/ServiceDelivery/GeneralMessageDelivery").and_then(|v| v.as_array()) else {
            return out;
        };
        for del in deliveries {
            let Some(infos) = del.get("InfoMessage").and_then(|v| v.as_array()) else { continue };
            for (idx, info) in infos.iter().enumerate() {
                let msg = info.pointer("/Content/Message/0/MessageText/value")
                    .and_then(|v| v.as_str())
                    .unwrap_or("Information trafic CTS")
                    .to_string();
                let line = info.pointer("/Content/LineRef/0/value")
                    .and_then(|v| v.as_str())
                    .map(clean_route_code)
                    .unwrap_or_default();
                let codes = if line.is_empty() { Vec::new() } else { vec![line.clone()] };
                out.push(ServerRegionalAlert {
                    id: format!("cts_al_{}", idx),
                    route_ids: codes.clone(),
                    line_codes: codes,
                    title: "Info trafic CTS".into(),
                    message: msg,
                    severity: "warning".into(),
                    effect: "SIGNIFICANT_DELAYS".into(),
                    source: "cts-siri".into(),
                });
            }
        }
        out
    }

    async fn fetch_lyon_alerts(&self, credentials: &str) -> Vec<ServerRegionalAlert> {
        let auth = format!("Basic {}", BASE64.encode(credentials));
        let Ok(resp) = self.http
            .get("https://data.grandlyon.com/fr/datapusher/ws/rdata/tcl_sytral.tclalertetrafic_2/all.json?maxfeatures=100")
            .header("Authorization", &auth)
            .header("User-Agent", FLOW_SERVER_UA)
            .timeout(Duration::from_secs(8))
            .send()
            .await
        else {
            return Vec::new();
        };
        let Ok(json) = resp.json::<Value>().await else { return Vec::new() };
        let Some(values) = json.get("values").and_then(|v| v.as_array()) else { return Vec::new() };

        values
            .iter()
            .enumerate()
            .filter_map(|(idx, v)| {
                let line = v.get("ligne_com").and_then(|x| x.as_str()).unwrap_or("").to_string();
                if line.is_empty() {
                    return None;
                }
                let title = v.get("titre").and_then(|x| x.as_str()).unwrap_or("Perturbation TCL").to_string();
                let msg = v.get("message").and_then(|x| x.as_str()).unwrap_or(&title).to_string();
                Some(ServerRegionalAlert {
                    id: format!("tcl_al_{}", idx),
                    route_ids: vec![line.clone()],
                    line_codes: vec![line],
                    title,
                    message: msg,
                    severity: "warning".into(),
                    effect: "SIGNIFICANT_DELAYS".into(),
                    source: "tcl-grandlyon".into(),
                })
            })
            .collect()
    }

    // ============================================================
    // SNCF TER / TGV INOUI / OUIGO / Intercités + Quais
    // ============================================================

    pub async fn fetch_sncf_departures(&self, uic: &str) -> Vec<ServerRegionalDeparture> {
        let clean_uic = expanded_uic(uic);
        {
            let guard = self.sncf_cache.read().await;
            if let Some(entry) = guard.get(&clean_uic) {
                if entry.fetched_at.elapsed() < SNCF_CACHE_TTL {
                    return entry.items.clone();
                }
            }
        }

        let mut items = if self.quotas.try_acquire("sncf") {
            self.fetch_trainnomade(&clean_uic).await
        } else {
            Vec::new()
        };
        let gtfs_rt_items = self.fetch_sncf_gtfs_rt_departures(&clean_uic).await;
        if items.is_empty() {
            if !gtfs_rt_items.is_empty() {
                items = gtfs_rt_items;
            } else if let Some(ref key) = self.keys.sncf_api_key {
                if self.quotas.try_acquire("sncf") {
                    items = self.fetch_sncf_navitia(&clean_uic, key).await;
                }
            }
        } else if !gtfs_rt_items.is_empty() {
            // Enrichir les trains existants avec les retards GTFS-RT officiels par numéro de train
            for item in &mut items {
                if let Some(ref tnum) = item.train_number {
                    if let Some(rt) = gtfs_rt_items.iter().find(|g| g.train_number.as_deref() == Some(tnum.as_str())) {
                        if item.delay_minutes.is_none() && rt.delay_minutes.is_some() {
                            item.delay_minutes = rt.delay_minutes;
                            if let Some(d) = rt.delay_minutes {
                                item.realtime_status = Some(format!("Retard +{} min", d));
                            }
                        }
                        if rt.is_cancelled {
                            item.is_cancelled = true;
                            item.realtime_status = Some("Supprimé".into());
                        }
                    }
                }
            }
        }

        if !items.is_empty() {
            let mut guard = self.sncf_cache.write().await;
            if guard.len() >= MAX_CACHE_ENTRIES {
                guard.retain(|_, v| v.fetched_at.elapsed() < SNCF_CACHE_TTL);
            }
            guard.insert(
                clean_uic,
                CachedDepartures {
                    fetched_at: Instant::now(),
                    items: items.clone(),
                },
            );
        }
        items
    }

    async fn fetch_trainnomade(&self, uic: &str) -> Vec<ServerRegionalDeparture> {
        let url = format!("https://api.trainnomade.fr/gare/{}.json", urlencoding(uic));
        let Ok(resp) = self
            .http
            .get(&url)
            .header("User-Agent", FLOW_SERVER_UA)
            .timeout(Duration::from_secs(10))
            .send()
            .await
        else {
            return Vec::new();
        };
        if !resp.status().is_success() {
            return Vec::new();
        }
        let Ok(json) = resp.json::<Value>().await else { return Vec::new() };
        let Some(trains) = json.get("trains").and_then(|v| v.as_array()) else { return Vec::new() };

        let mut out = Vec::new();
        for t in trains {
            let raw_dt = t.get("heure")
                .or_else(|| t.get("dateHeure"))
                .and_then(|v| v.as_str());
            let Some(raw_dt) = raw_dt else { continue };
            let Some(dep_navitia) = parse_any_paris_datetime_to_navitia(raw_dt) else { continue };

            let raw_type = t.get("type")
                .or_else(|| t.get("mode"))
                .and_then(|v| v.as_str())
                .unwrap_or("TER");
            let code = normalize_sncf_code(raw_type);
            let (color, text_color) = sncf_colors(&code);
            let direction = t.get("destination")
                .or_else(|| t.get("gare"))
                .and_then(|v| v.as_str())
                .unwrap_or("SNCF")
                .to_string();
            let train_number = t.get("numero")
                .and_then(|v| v.as_str().map(|s| s.to_string()).or_else(|| v.as_i64().map(|n| n.to_string())));
            let platform = t.get("voie")
                .and_then(|v| v.as_str())
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty() && s != "-" && s != "?");
            let delay_min = t.get("retard")
                .and_then(|v| v.as_i64())
                .map(|d| d as i32)
                .filter(|&d| d > 0);
            let etat = t.get("etat")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let is_cancelled = etat.to_lowercase().contains("supprim")
                || t.get("supprime").and_then(|v| v.as_bool()).unwrap_or(false);
            let realtime_status = if is_cancelled {
                Some("Supprimé".into())
            } else if let Some(d) = delay_min {
                Some(format!("Retard +{} min", d))
            } else if !etat.is_empty() {
                Some(etat.to_string())
            } else {
                Some("À l'heure".into())
            };

            out.push(ServerRegionalDeparture {
                id: format!("sncf_{}_{}", train_number.as_deref().unwrap_or("tr"), dep_navitia),
                route_id: code.clone(),
                line_code: code.clone(),
                direction,
                departure_time: dep_navitia,
                base_departure_time: None,
                delay_minutes: delay_min,
                is_cancelled,
                realtime_status,
                platform,
                train_number,
                network: "SNCF".into(),
                mode: code,
                color_hex: Some(color.into()),
                text_color_hex: Some(text_color.into()),
                source: "trainnomade".into(),
            });
        }
        out.sort_by(|a, b| a.departure_time.cmp(&b.departure_time));
        out
    }

    async fn fetch_sncf_navitia(&self, uic: &str, api_key: &str) -> Vec<ServerRegionalDeparture> {
        let auth = format!("Basic {}", BASE64.encode(format!("{}:", api_key)));
        let url = format!(
            "https://api.sncf.com/v1/coverage/sncf/stop_areas/stop_area:SNCF:{}/departures?count=25",
            urlencoding(uic)
        );
        let Ok(resp) = self
            .http
            .get(&url)
            .header("Authorization", &auth)
            .header("User-Agent", FLOW_SERVER_UA)
            .timeout(Duration::from_secs(10))
            .send()
            .await
        else {
            return Vec::new();
        };
        if !resp.status().is_success() {
            return Vec::new();
        }
        let Ok(json) = resp.json::<Value>().await else { return Vec::new() };
        let Some(deps) = json.get("departures").and_then(|v| v.as_array()) else { return Vec::new() };

        deps.iter()
            .filter_map(|d| {
                let di = d.get("display_informations")?;
                let sdt = d.get("stop_date_time")?;
                let dep_dt = sdt.get("departure_date_time")?.as_str()?.to_string();
                let base_dt = sdt.get("base_departure_date_time").and_then(|v| v.as_str()).map(|s| s.to_string());
                let raw_mode = di.get("commercial_mode").and_then(|v| v.as_str()).unwrap_or("TER");
                let code = normalize_sncf_code(raw_mode);
                let (color, text_color) = sncf_colors(&code);
                let dir = di.get("direction").and_then(|v| v.as_str()).unwrap_or("SNCF").to_string();
                let train_num = di.get("headsign").and_then(|v| v.as_str()).map(|s| s.to_string());
                Some(ServerRegionalDeparture {
                    id: format!("sncf_nav_{}_{}", train_num.as_deref().unwrap_or("tr"), dep_dt),
                    route_id: code.clone(),
                    line_code: code.clone(),
                    direction: dir,
                    departure_time: dep_dt,
                    base_departure_time: base_dt,
                    delay_minutes: None,
                    is_cancelled: false,
                    realtime_status: Some("Temps réel".into()),
                    platform: None,
                    train_number: train_num,
                    network: "SNCF".into(),
                    mode: code,
                    color_hex: Some(color.into()),
                    text_color_hex: Some(text_color.into()),
                    source: "sncf-navitia".into(),
                })
            })
            .collect()
    }

    async fn fetch_sncf_gtfs_rt_departures(&self, uic: &str) -> Vec<ServerRegionalDeparture> {
        let Some(feed) = self
            .fetch_gtfs_rt(
                "sncf_gtfs_rt_tu",
                "https://proxy.transport.data.gouv.fr/resource/sncf-gtfs-rt-trip-updates",
            )
            .await
        else {
            return Vec::new();
        };

        let uic8 = if uic.len() > 8 { &uic[uic.len() - 8..] } else { uic };
        let now_epoch = Utc::now().timestamp();
        let max_epoch = now_epoch + 4 * 3600;
        let mut out = Vec::new();

        for tu in &feed.trip_updates {
            let train_num = extract_sncf_train_number(&tu.trip_id);
            let mode_code = detect_sncf_mode(&tu.trip_id, &tu.route_id);
            let (color, text_color) = sncf_colors(&mode_code);

            for stu in &tu.stop_time_updates {
                if !stu.stop_id.contains(uic8) {
                    continue;
                }
                let is_cancelled = stu.schedule_relationship == 1;
                let epoch = match stu.departure_time.or(stu.arrival_time) {
                    Some(t) => t,
                    None => match stu.departure_delay.or(stu.arrival_delay) {
                        Some(d) => now_epoch + (d.max(60) as i64),
                        None => continue,
                    },
                };
                if !is_cancelled && (epoch < now_epoch - 60 || epoch > max_epoch) {
                    continue;
                }
                let delay_sec = stu.departure_delay.or(stu.arrival_delay).unwrap_or(0);
                let delay_min = if delay_sec >= 60 { Some(delay_sec / 60) } else { None };
                let dep_navitia = epoch_to_navitia(epoch);
                let rt_status = if is_cancelled {
                    Some("Supprimé".into())
                } else if let Some(d) = delay_min {
                    Some(format!("Retard +{} min", d))
                } else {
                    Some("À l'heure".into())
                };

                out.push(ServerRegionalDeparture {
                    id: format!("sncf_rt_{}_{}", train_num.as_deref().unwrap_or("tr"), dep_navitia),
                    route_id: mode_code.clone(),
                    line_code: mode_code.clone(),
                    direction: train_num
                        .as_ref()
                        .map(|n| format!("{} {}", mode_code, n))
                        .unwrap_or_else(|| mode_code.clone()),
                    departure_time: dep_navitia,
                    base_departure_time: None,
                    delay_minutes: delay_min,
                    is_cancelled,
                    realtime_status: rt_status,
                    platform: None,
                    train_number: train_num.clone(),
                    network: "SNCF".into(),
                    mode: mode_code.clone(),
                    color_hex: Some(color.into()),
                    text_color_hex: Some(text_color.into()),
                    source: "sncf-gtfs-rt".into(),
                });
            }
        }
        out.sort_by(|a, b| a.departure_time.cmp(&b.departure_time));
        out.truncate(30);
        out
    }

    pub async fn fetch_sncf_traffic(&self) -> Vec<ServerRegionalAlert> {
        {
            let guard = self.alerts_cache.read().await;
            if let Some(entry) = guard.get("sncf_national") {
                if entry.fetched_at.elapsed() < SNCF_CACHE_TTL {
                    return entry.items.clone();
                }
            }
        }
        let items = self
            .gtfs_rt_alerts(
                "sncf_gtfs_rt_alerts",
                "https://proxy.transport.data.gouv.fr/resource/sncf-gtfs-rt-service-alerts",
            )
            .await;
        {
            let mut guard = self.alerts_cache.write().await;
            guard.insert(
                "sncf_national".to_string(),
                CachedAlerts {
                    fetched_at: Instant::now(),
                    items: items.clone(),
                },
            );
        }
        items
    }

    pub async fn fetch_sncf_elevators(&self, uic: &str) -> Value {
        let uic8: String = uic.chars().filter(|c| c.is_ascii_digit()).collect();
        let uic_short = if uic8.len() > 8 { &uic8[uic8.len() - 8..] } else { &uic8 };
        let gare_url = format!(
            "https://ressources.data.sncf.com/api/explore/v2.1/catalog/datasets/gares-de-voyageurs/records?where=codes_uic%20like%20%22%25{}%25%22&limit=1",
            urlencoding(uic_short)
        );
        let Ok(resp) = self.http.get(&gare_url).header("User-Agent", FLOW_SERVER_UA).timeout(Duration::from_secs(8)).send().await else {
            return serde_json::json!({ "uic": uic, "hasEquipments": false, "elevators": { "functional": 0, "total": 0, "details": [] } });
        };
        let Ok(gare_json) = resp.json::<Value>().await else {
            return serde_json::json!({ "uic": uic, "hasEquipments": false, "elevators": { "functional": 0, "total": 0, "details": [] } });
        };
        let Some(gare_id) = gare_json.pointer("/results/0/id").and_then(|v| v.as_str()) else {
            return serde_json::json!({ "uic": uic, "hasEquipments": false, "elevators": { "functional": 0, "total": 0, "details": [] } });
        };

        let elev_url = format!(
            "https://ressources.data.sncf.com/api/explore/v2.1/catalog/datasets/etat-fonctionnement-elevatique-gare/records?where=gareid%3D%22{}%22&limit=100",
            urlencoding(gare_id)
        );
        let Ok(eresp) = self.http.get(&elev_url).header("User-Agent", FLOW_SERVER_UA).timeout(Duration::from_secs(8)).send().await else {
            return serde_json::json!({ "uic": uic, "gareid": gare_id, "hasEquipments": false, "elevators": { "functional": 0, "total": 0, "details": [] } });
        };
        let Ok(ejson) = eresp.json::<Value>().await else {
            return serde_json::json!({ "uic": uic, "gareid": gare_id, "hasEquipments": false, "elevators": { "functional": 0, "total": 0, "details": [] } });
        };
        let results = ejson.get("results").and_then(|v| v.as_array()).cloned().unwrap_or_default();
        let mut functional = 0usize;
        let mut details = Vec::new();
        for r in &results {
            let state = r.get("etat_de_fonctionnement").and_then(|v| v.as_str()).unwrap_or("INCONNU");
            let is_ok = state.eq_ignore_ascii_case("OK");
            if is_ok {
                functional += 1;
            }
            details.push(serde_json::json!({
                "id": r.get("id").and_then(|v| v.as_str()).unwrap_or(""),
                "name": r.get("libelle").and_then(|v| v.as_str()).unwrap_or(""),
                "location": r.get("localisationdescriptive").and_then(|v| v.as_str()).unwrap_or(""),
                "state": state,
                "functional": is_ok,
            }));
        }
        serde_json::json!({
            "uic": uic,
            "gareid": gare_id,
            "hasEquipments": !details.is_empty(),
            "elevators": {
                "functional": functional,
                "total": details.len(),
                "details": details,
            }
        })
    }

    // ============================================================
    // Véhicules temps réel multi-villes & SNCF (TER / TGV / IC)
    // ============================================================

    pub async fn fetch_city_live_trains(&self, city: &str) -> Result<ServerLiveTrainsPayload, String> {
        let city_lower = city.to_lowercase();
        let cache_key = format!("city_live_{}", city_lower);
        {
            let guard = self.live_trains_cache.read().await;
            if let Some(entry) = guard.get(&cache_key) {
                if entry.fetched_at.elapsed() < LIVE_TRAINS_TTL {
                    return Ok(entry.payload.clone());
                }
            }
        }

        let trains = match city_lower.as_str() {
            "bordeaux" => {
                self.gtfs_rt_live_trains(
                    "bordeaux_tu",
                    "https://bdx.mecatran.com/utw/ws/gtfsfeed/realtime/bordeaux?apiKey=opendata-bordeaux-metropole-flux-gtfs-rt",
                    "bordeaux",
                    "tram",
                    160,
                )
                .await
            }
            "toulouse" => {
                self.gtfs_rt_live_trains(
                    "toulouse_tu",
                    "https://api.tisseo.fr/opendata/gtfsrt/GtfsRt.pb",
                    "toulouse",
                    "tram",
                    160,
                )
                .await
            }
            "nantes" => {
                self.gtfs_rt_live_trains(
                    "nantes_tu",
                    "https://proxy.transport.data.gouv.fr/resource/naolib-nantes-gtfs-rt-trip-update",
                    "nantes",
                    "tram",
                    160,
                )
                .await
            }
            "montpellier" => {
                self.gtfs_rt_live_trains(
                    "montpellier_tu",
                    "https://gtfsproxy.e-tam.fr/COMMON/TripUpdate.pb",
                    "montpellier",
                    "tram",
                    160,
                )
                .await
            }
            "nice" => {
                self.gtfs_rt_live_trains(
                    "nice_tu",
                    "https://ara-api.enroute.mobi/rla/gtfs/trip-updates",
                    "nice",
                    "tram",
                    160,
                )
                .await
            }
            "lille" => {
                self.gtfs_rt_live_trains(
                    "lille_tu",
                    "https://proxy.transport.data.gouv.fr/resource/ilevia-lille-gtfs-rt",
                    "lille",
                    "metro",
                    160,
                )
                .await
            }
            "rennes" => {
                if self.quotas.try_acquire("rennes") {
                    self.fetch_rennes_live_trains().await
                } else {
                    Vec::new()
                }
            }
            "lyon" => {
                if let Some(ref creds) = self.keys.tcl_api_key {
                    if self.quotas.try_acquire("lyon") {
                        self.fetch_lyon_live_trains(creds).await
                    } else {
                        Vec::new()
                    }
                } else {
                    Vec::new()
                }
            }
            "marseille" | "strasbourg" | "toulon" => Vec::new(),
            other => return Err(format!("Ville non supportée: {}", other)),
        };

        let now_ms = Utc::now().timestamp_millis().max(0) as u64;
        let payload = ServerLiveTrainsPayload {
            mode: "full".into(),
            version: now_ms / 1000,
            updated_at: now_ms,
            trains,
        };
        {
            let mut guard = self.live_trains_cache.write().await;
            if guard.len() >= MAX_CACHE_ENTRIES {
                guard.retain(|_, v| v.fetched_at.elapsed() < LIVE_TRAINS_TTL);
            }
            guard.insert(
                cache_key,
                CachedLiveTrains {
                    fetched_at: Instant::now(),
                    payload: payload.clone(),
                },
            );
        }
        Ok(payload)
    }

    pub async fn fetch_sncf_live_trains(&self) -> ServerLiveTrainsPayload {
        let cache_key = "sncf_live_trains".to_string();
        {
            let guard = self.live_trains_cache.read().await;
            if let Some(entry) = guard.get(&cache_key) {
                if entry.fetched_at.elapsed() < LIVE_TRAINS_TTL {
                    return entry.payload.clone();
                }
            }
        }

        let mut trains = Vec::new();
        if let Some(feed) = self
            .fetch_gtfs_rt(
                "sncf_gtfs_rt_tu",
                "https://proxy.transport.data.gouv.fr/resource/sncf-gtfs-rt-trip-updates",
            )
            .await
        {
            let now_epoch = Utc::now().timestamp();
            let now_ms = Utc::now().timestamp_millis().max(0) as u64;

            for tu in &feed.trip_updates {
                if tu.stop_time_updates.len() < 2 {
                    continue;
                }
                let mut stops = Vec::with_capacity(tu.stop_time_updates.len());
                let mut first_epoch: Option<i64> = None;
                let mut last_epoch: Option<i64> = None;

                for stu in &tu.stop_time_updates {
                    let uic = stu
                        .stop_id
                        .rsplit(':')
                        .next()
                        .unwrap_or(&stu.stop_id)
                        .trim()
                        .to_string();
                    let arr_ep = stu.arrival_time.or(stu.departure_time);
                    let dep_ep = stu.departure_time.or(stu.arrival_time);
                    let Some(eff_ep) = dep_ep.or(arr_ep) else {
                        continue;
                    };
                    if first_epoch.is_none() {
                        first_epoch = arr_ep.or(Some(eff_ep));
                    }
                    last_epoch = Some(eff_ep);

                    let arr_delay = stu.arrival_delay.unwrap_or(0) as i64;
                    let dep_delay = stu.departure_delay.unwrap_or(0) as i64;

                    let arrival_time = arr_ep.map(epoch_to_navitia);
                    let departure_time = dep_ep.map(epoch_to_navitia);
                    let base_arrival_time = arr_ep.map(|e| epoch_to_navitia(e - arr_delay));
                    let base_departure_time = dep_ep.map(|e| epoch_to_navitia(e - dep_delay));

                    stops.push(ServerLiveStop {
                        id: uic.clone(),
                        stop_area_id: Some(uic.clone()),
                        name: uic,
                        lat: None,
                        lon: None,
                        arrival_time,
                        departure_time,
                        base_arrival_time,
                        base_departure_time,
                        skipped_stop: if stu.schedule_relationship == 1 { Some(true) } else { None },
                        deleted_stop: None,
                    });
                }

                let (Some(f_ep), Some(l_ep)) = (first_epoch, last_epoch) else {
                    continue;
                };
                if stops.len() < 2 || now_epoch < f_ep - 2700 || now_epoch > l_ep + 120 {
                    continue;
                }

                let brand = detect_sncf_mode(&tu.trip_id, &tu.route_id);
                let (color_hex, _) = sncf_colors(&brand);
                let mission_code = extract_sncf_train_number(&tu.trip_id);
                let origin_name = stops.first().map(|s| s.name.clone()).unwrap_or_default();
                let terminus_name = stops.last().map(|s| s.name.clone()).unwrap_or_default();

                trains.push(ServerLiveTrain {
                    id: format!("sncf_live_{}", tu.trip_id),
                    vehicle_journey_id: tu.trip_id.clone(),
                    line_code: brand,
                    transport_type: "train".into(),
                    color_hex: color_hex.into(),
                    mission_code,
                    origin_name,
                    terminus_name,
                    departure_time: stops.first().and_then(|s| s.departure_time.clone()),
                    arrival_time: stops.last().and_then(|s| s.arrival_time.clone()),
                    theoretical_arrival_time: stops.last().and_then(|s| s.base_arrival_time.clone()),
                    expires_at_ms: Some(now_ms + 90_000),
                    stops,
                });

                if trains.len() >= 250 {
                    break;
                }
            }
        }

        let now_ms = Utc::now().timestamp_millis().max(0) as u64;
        let payload = ServerLiveTrainsPayload {
            mode: "full".into(),
            version: now_ms / 1000,
            updated_at: now_ms,
            trains,
        };
        {
            let mut guard = self.live_trains_cache.write().await;
            if guard.len() >= MAX_CACHE_ENTRIES {
                guard.retain(|_, v| v.fetched_at.elapsed() < LIVE_TRAINS_TTL);
            }
            guard.insert(
                cache_key,
                CachedLiveTrains {
                    fetched_at: Instant::now(),
                    payload: payload.clone(),
                },
            );
        }
        payload
    }

    async fn gtfs_rt_live_trains(
        &self,
        cache_key: &str,
        url: &str,
        city_id: &str,
        default_mode: &str,
        limit: usize,
    ) -> Vec<ServerLiveTrain> {
        let Some(feed) = self.fetch_gtfs_rt(cache_key, url).await else {
            return Vec::new();
        };
        let now_epoch = Utc::now().timestamp();
        let now_ms = Utc::now().timestamp_millis().max(0) as u64;
        let mut out = Vec::new();

        for tu in &feed.trip_updates {
            if tu.stop_time_updates.len() < 2 {
                continue;
            }
            let mut stops = Vec::with_capacity(tu.stop_time_updates.len());
            let mut first_ep: Option<i64> = None;
            let mut last_ep: Option<i64> = None;

            for stu in &tu.stop_time_updates {
                let arr_ep = stu.arrival_time.or(stu.departure_time);
                let dep_ep = stu.departure_time.or(stu.arrival_time);
                let Some(eff_ep) = dep_ep.or(arr_ep) else {
                    continue;
                };
                if first_ep.is_none() {
                    first_ep = arr_ep.or(Some(eff_ep));
                }
                last_ep = Some(eff_ep);

                let arr_delay = stu.arrival_delay.unwrap_or(0) as i64;
                let dep_delay = stu.departure_delay.unwrap_or(0) as i64;
                let sid = normalize_stop_id(&stu.stop_id);

                stops.push(ServerLiveStop {
                    id: sid.clone(),
                    stop_area_id: Some(stu.stop_id.clone()),
                    name: sid,
                    lat: None,
                    lon: None,
                    arrival_time: arr_ep.map(epoch_to_navitia),
                    departure_time: dep_ep.map(epoch_to_navitia),
                    base_arrival_time: arr_ep.map(|e| epoch_to_navitia(e - arr_delay)),
                    base_departure_time: dep_ep.map(|e| epoch_to_navitia(e - dep_delay)),
                    skipped_stop: if stu.schedule_relationship == 1 { Some(true) } else { None },
                    deleted_stop: None,
                });
            }

            let (Some(f_ep), Some(l_ep)) = (first_ep, last_ep) else {
                continue;
            };
            if stops.len() < 2 || now_epoch < f_ep - 900 || now_epoch > l_ep + 120 {
                continue;
            }

            let code = clean_route_code(&tu.route_id);
            let origin_name = stops.first().map(|s| s.name.clone()).unwrap_or_default();
            let terminus_name = stops.last().map(|s| s.name.clone()).unwrap_or_default();

            out.push(ServerLiveTrain {
                id: format!("reg_{}_{}", city_id, tu.trip_id),
                vehicle_journey_id: tu.trip_id.clone(),
                line_code: code,
                transport_type: default_mode.to_string(),
                color_hex: "007AFF".to_string(),
                mission_code: None,
                origin_name,
                terminus_name,
                departure_time: stops.first().and_then(|s| s.departure_time.clone()),
                arrival_time: stops.last().and_then(|s| s.arrival_time.clone()),
                theoretical_arrival_time: stops.last().and_then(|s| s.base_arrival_time.clone()),
                expires_at_ms: Some(now_ms + 90_000),
                stops,
            });

            if out.len() >= limit {
                break;
            }
        }
        out
    }

    async fn fetch_rennes_live_trains(&self) -> Vec<ServerLiveTrain> {
        let mut url = "https://data.explore.star.fr/api/explore/v2.1/catalog/datasets/tco-metro-circulation-passages-tr/records?order_by=depart%20ASC&limit=100".to_string();
        if let Some(ref key) = self.keys.star_api_key {
            url.push_str(&format!("&apikey={}", urlencoding(key)));
        }
        let Ok(resp) = self
            .http
            .get(&url)
            .header("User-Agent", FLOW_SERVER_UA)
            .timeout(Duration::from_secs(8))
            .send()
            .await
        else {
            return Vec::new();
        };
        if !resp.status().is_success() {
            return Vec::new();
        }
        let Ok(json) = resp.json::<Value>().await else {
            return Vec::new();
        };
        let Some(results) = json.get("results").and_then(|v| v.as_array()) else {
            return Vec::new();
        };

        let mut by_trip: HashMap<String, (String, String, Vec<(String, String, String, Option<f64>, Option<f64>)>)> = HashMap::new();
        for r in results {
            let Some(course_id) = r.get("idcourse").and_then(|v| v.as_str()).map(|s| s.to_string()) else {
                continue;
            };
            let code = r.get("nomcourtligne").and_then(|v| v.as_str()).unwrap_or("a").to_string();
            let dir = r.get("destination").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let raw_dt = r.get("depart").or_else(|| r.get("arrivee")).and_then(|v| v.as_str());
            let Some(dt_str) = raw_dt.and_then(parse_any_paris_datetime_to_navitia) else {
                continue;
            };
            let stop_id = r.get("idarret").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let stop_name = r.get("nomarret").and_then(|v| v.as_str()).unwrap_or(&stop_id).to_string();
            let lat = r.pointer("/coordonnees/lat").and_then(|v| v.as_f64());
            let lon = r.pointer("/coordonnees/lon").and_then(|v| v.as_f64());
            let entry = by_trip.entry(course_id).or_insert_with(|| (code, dir, Vec::new()));
            entry.2.push((stop_id, stop_name, dt_str, lat, lon));
        }

        let now_ms = Utc::now().timestamp_millis().max(0) as u64;
        let mut out = Vec::new();
        for (course_id, (code, dir, mut items)) in by_trip {
            if items.len() < 2 {
                continue;
            }
            items.sort_by(|a, b| a.2.cmp(&b.2));
            let color = if code.eq_ignore_ascii_case("b") { "00893E" } else { "EE1D23" };
            let stops: Vec<ServerLiveStop> = items
                .iter()
                .map(|(sid, sname, dt, lat, lon)| ServerLiveStop {
                    id: sid.clone(),
                    stop_area_id: Some(sid.clone()),
                    name: sname.clone(),
                    lat: *lat,
                    lon: *lon,
                    arrival_time: Some(dt.clone()),
                    departure_time: Some(dt.clone()),
                    base_arrival_time: Some(dt.clone()),
                    base_departure_time: Some(dt.clone()),
                    skipped_stop: None,
                    deleted_stop: None,
                })
                .collect();
            let origin_name = stops.first().map(|s| s.name.clone()).unwrap_or_default();
            let terminus_name = if dir.is_empty() {
                stops.last().map(|s| s.name.clone()).unwrap_or_default()
            } else {
                dir
            };
            out.push(ServerLiveTrain {
                id: format!("reg_rennes_{}", course_id),
                vehicle_journey_id: course_id,
                line_code: code,
                transport_type: "metro".into(),
                color_hex: color.into(),
                mission_code: None,
                origin_name,
                terminus_name,
                departure_time: stops.first().and_then(|s| s.departure_time.clone()),
                arrival_time: stops.last().and_then(|s| s.arrival_time.clone()),
                theoretical_arrival_time: stops.last().and_then(|s| s.base_arrival_time.clone()),
                expires_at_ms: Some(now_ms + 90_000),
                stops,
            });
        }
        out
    }

    async fn fetch_lyon_live_trains(&self, creds: &str) -> Vec<ServerLiveTrain> {
        let auth = if creds.contains(':') {
            format!("Basic {}", BASE64.encode(creds))
        } else {
            format!("Basic {}", BASE64.encode(format!("{}:", creds)))
        };
        let url = "https://data.grandlyon.com/fr/datapusher/ws/rdata/tcl_sytral.tclpassagearret/all.json?maxfeatures=300";
        let Ok(resp) = self
            .http
            .get(url)
            .header("Authorization", &auth)
            .header("User-Agent", FLOW_SERVER_UA)
            .timeout(Duration::from_secs(10))
            .send()
            .await
        else {
            return Vec::new();
        };
        if !resp.status().is_success() {
            return Vec::new();
        }
        let Ok(json) = resp.json::<Value>().await else {
            return Vec::new();
        };
        let Some(values) = json.get("values").and_then(|v| v.as_array()) else {
            return Vec::new();
        };

        let mut by_trip: HashMap<String, (String, String, Vec<(String, String)>)> = HashMap::new();
        for row in values {
            let Some(course) = row.get("idtarret").or_else(|| row.get("course")).and_then(|v| v.as_str()).map(|s| s.to_string()) else {
                continue;
            };
            let line = row.get("ligne").and_then(|v| v.as_str()).unwrap_or("").trim().to_string();
            if line.is_empty() {
                continue;
            }
            let raw_dt = row.get("heurepassage").and_then(|v| v.as_str());
            let Some(dt_str) = raw_dt.and_then(parse_any_paris_datetime_to_navitia) else {
                continue;
            };
            let stop_id = row.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let dir = row.get("direction").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let entry = by_trip.entry(course).or_insert_with(|| (line, dir, Vec::new()));
            entry.2.push((stop_id, dt_str));
        }

        let now_ms = Utc::now().timestamp_millis().max(0) as u64;
        let mut out = Vec::new();
        for (course_id, (code, dir, mut items)) in by_trip {
            if items.len() < 2 {
                continue;
            }
            items.sort_by(|a, b| a.1.cmp(&b.1));
            let upper = code.to_uppercase();
            let ttype = if ["A", "B", "C", "D"].contains(&upper.as_str()) {
                "metro"
            } else if upper.starts_with('F') {
                "cable"
            } else if upper.starts_with('T') || upper == "RX" {
                "tram"
            } else {
                continue;
            };
            let stops: Vec<ServerLiveStop> = items
                .iter()
                .map(|(sid, dt)| ServerLiveStop {
                    id: sid.clone(),
                    stop_area_id: Some(sid.clone()),
                    name: sid.clone(),
                    lat: None,
                    lon: None,
                    arrival_time: Some(dt.clone()),
                    departure_time: Some(dt.clone()),
                    base_arrival_time: Some(dt.clone()),
                    base_departure_time: Some(dt.clone()),
                    skipped_stop: None,
                    deleted_stop: None,
                })
                .collect();
            let origin_name = stops.first().map(|s| s.name.clone()).unwrap_or_default();
            let terminus_name = if dir.is_empty() {
                stops.last().map(|s| s.name.clone()).unwrap_or_default()
            } else {
                dir
            };
            out.push(ServerLiveTrain {
                id: format!("reg_lyon_{}", course_id),
                vehicle_journey_id: course_id,
                line_code: code,
                transport_type: ttype.into(),
                color_hex: "007AFF".into(),
                mission_code: None,
                origin_name,
                terminus_name,
                departure_time: stops.first().and_then(|s| s.departure_time.clone()),
                arrival_time: stops.last().and_then(|s| s.arrival_time.clone()),
                theoretical_arrival_time: stops.last().and_then(|s| s.base_arrival_time.clone()),
                expires_at_ms: Some(now_ms + 90_000),
                stops,
            });
            if out.len() >= 160 {
                break;
            }
        }
        out
    }
}

// ============================================================
// Helpers
// ============================================================

fn strip_regional_prefix(s: &str) -> String {
    if let Some(rest) = s.strip_prefix("regional:") {
        if let Some(idx) = rest.find(':') {
            return rest[idx + 1..].to_string();
        }
    }
    s.to_string()
}

fn normalize_stop_id(s: &str) -> String {
    let base = s.rsplit(':').next().unwrap_or(s);
    base.strip_prefix("7-").unwrap_or(base).to_string()
}

fn clean_route_code(route_id: &str) -> String {
    let base = route_id.rsplit(':').next().unwrap_or(route_id);
    if base.chars().all(|c| c.is_ascii_digit()) && base.len() > 2 {
        let trimmed = base.trim_start_matches('0');
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    base.to_string()
}

fn epoch_to_navitia(epoch: i64) -> String {
    DateTime::<Utc>::from_timestamp(epoch, 0)
        .map(|dt| dt.with_timezone(&Paris).format("%Y%m%dT%H%M%S").to_string())
        .unwrap_or_default()
}

fn parse_any_paris_datetime_to_navitia(raw: &str) -> Option<String> {
    let s = raw.trim();
    if s.len() == 15 && s.chars().nth(8) == Some('T') && s.chars().all(|c| c.is_ascii_alphanumeric()) {
        return Some(s.to_string());
    }
    if let Ok(dt) = DateTime::parse_from_rfc3339(s) {
        return Some(dt.with_timezone(&Paris).format("%Y%m%dT%H%M%S").to_string());
    }
    for fmt in ["%Y-%m-%d %H:%M:%S", "%Y-%m-%d %H:%M", "%Y-%m-%dT%H:%M:%S"] {
        if let Ok(naive) = NaiveDateTime::parse_from_str(s, fmt) {
            if let Some(local) = Paris
                .from_local_datetime(&naive)
                .earliest()
                .or_else(|| Paris.from_local_datetime(&naive).latest())
            {
                return Some(local.format("%Y%m%dT%H%M%S").to_string());
            }
        }
    }
    None
}

fn expanded_uic(uic: &str) -> String {
    let digits: String = uic.chars().filter(|c| c.is_ascii_digit()).collect();
    if digits.len() == 8 {
        format!("00{}", digits)
    } else {
        uic.to_string()
    }
}

fn normalize_sncf_code(raw: &str) -> String {
    let u = raw.to_uppercase();
    if u.contains("OUIGO") {
        "OUIGO".into()
    } else if u.contains("TGV") || u.contains("INOUI") {
        "TGV".into()
    } else if u.contains("INTERCIT") {
        "IC".into()
    } else if u.contains("TRANSILIEN") {
        "Transilien".into()
    } else if u.contains("RER") {
        "RER".into()
    } else {
        "TER".into()
    }
}

fn sncf_colors(code: &str) -> (&'static str, &'static str) {
    match code {
        "TGV" => ("8C1D40", "FFFFFF"),
        "OUIGO" => ("009AD8", "FFFFFF"),
        "IC" => ("D9272E", "FFFFFF"),
        _ => ("006B9E", "FFFFFF"),
    }
}

fn extract_sncf_train_number(trip_id: &str) -> Option<String> {
    // Ex: "OCESN6201F123456:2026-12-14..." -> "6201"
    let head = trip_id.split(':').next().unwrap_or(trip_id);
    let mut digits = String::new();
    for ch in head.chars() {
        if ch.is_ascii_digit() {
            digits.push(ch);
        } else if !digits.is_empty() {
            break;
        }
    }
    if (3..=6).contains(&digits.len()) {
        Some(digits)
    } else {
        None
    }
}

fn detect_sncf_mode(trip_id: &str, route_id: &str) -> String {
    let up = format!("{} {}", trip_id, route_id).to_uppercase();
    if up.contains("OUIGO") {
        "OUIGO".into()
    } else if up.contains("TGV") || up.contains("INOUI") {
        "TGV".into()
    } else if up.contains("INTERCIT") || up.contains("IC") {
        "IC".into()
    } else {
        "TER".into()
    }
}

fn urlencoding(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => out.push(b as char),
            _ => out.push_str(&format!("%{:02X}", b)),
        }
    }
    out
}

// ============================================================
// Fallback horaires théoriques GTFS (Réseau Mistral Toulon)
// ============================================================

#[derive(Deserialize)]
struct StaticScheduleFile {
    services: HashMap<String, (u8, String, String)>,
    #[serde(default)]
    added: HashMap<String, Vec<String>>,
    #[serde(default)]
    removed: HashMap<String, Vec<String>>,
    /// [route_id, line_code, mode, headsign, service_id]
    patterns: Vec<[String; 5]>,
    /// stop_id -> [(pattern_index, sorted minutes since service midnight)]
    stops: HashMap<String, Vec<(usize, Vec<i32>)>>,
}

static TOULON_STATIC_SCHEDULE: OnceLock<Option<StaticScheduleFile>> = OnceLock::new();

fn toulon_static_schedule() -> Option<&'static StaticScheduleFile> {
    TOULON_STATIC_SCHEDULE
        .get_or_init(|| {
            let candidates = [
                "data/toulon_schedule.json",
                "FlowServerRust/data/toulon_schedule.json",
            ];
            for path in candidates {
                if let Ok(raw) = std::fs::read_to_string(path) {
                    if let Ok(parsed) = serde_json::from_str::<StaticScheduleFile>(&raw) {
                        println!(
                            "✅ [Regional] Horaires théoriques Toulon chargés: {} arrêts, {} patterns",
                            parsed.stops.len(),
                            parsed.patterns.len()
                        );
                        return Some(parsed);
                    }
                }
            }
            None
        })
        .as_ref()
}

fn is_service_active_on(
    sched: &StaticScheduleFile,
    service_id: &str,
    yyyymmdd: &str,
    weekday_bit: u8,
) -> bool {
    if sched
        .removed
        .get(service_id)
        .map_or(false, |list| list.iter().any(|d| d == yyyymmdd))
    {
        return false;
    }
    if sched
        .added
        .get(service_id)
        .map_or(false, |list| list.iter().any(|d| d == yyyymmdd))
    {
        return true;
    }
    let Some((mask, start, end)) = sched.services.get(service_id) else {
        return false;
    };
    (mask & weekday_bit) != 0 && yyyymmdd >= start.as_str() && yyyymmdd <= end.as_str()
}

fn lookup_toulon_static_departures(
    stop_ids: &[String],
    covered_routes: &HashSet<String>,
) -> Vec<ServerRegionalDeparture> {
    let Some(sched) = toulon_static_schedule() else {
        return Vec::new();
    };

    let now_paris = Utc::now().with_timezone(&Paris);
    let today_str = format!(
        "{:04}{:02}{:02}",
        now_paris.year(),
        now_paris.month(),
        now_paris.day()
    );
    let weekday_bit = 1u8 << now_paris.weekday().num_days_from_monday();
    let now_min = (now_paris.hour() * 60 + now_paris.minute()) as i32;
    let max_min = now_min + 240; // fenêtre de 4h

    let mut active_cache: HashMap<&str, bool> = HashMap::new();
    let mut seen_keys: HashSet<String> = HashSet::new();
    let mut out = Vec::new();

    for sid in stop_ids {
        let Some(entries) = sched.stops.get(sid) else {
            continue;
        };
        for (pat_idx, minutes_list) in entries {
            let Some(pat) = sched.patterns.get(*pat_idx) else {
                continue;
            };
            let route_id = &pat[0];
            let line_code = &pat[1];
            let mode = &pat[2];
            let headsign = &pat[3];
            let service_id = pat[4].as_str();

            // Ne compléter que les lignes absentes du flux GTFS-RT temps réel
            if covered_routes.contains(&route_id.to_uppercase())
                || covered_routes.contains(&line_code.to_uppercase())
            {
                continue;
            }

            let is_active = *active_cache
                .entry(service_id)
                .or_insert_with(|| is_service_active_on(sched, service_id, &today_str, weekday_bit));
            if !is_active {
                continue;
            }

            let mut added_for_pat = 0;
            for &m in minutes_list {
                if m < now_min - 1 || m > max_min {
                    continue;
                }
                let day_offset = m / 1440;
                let hh = (m % 1440) / 60;
                let mm = m % 60;
                let date = now_paris.date_naive() + chrono::Duration::days(day_offset as i64);
                let dep_str = format!(
                    "{:04}{:02}{:02}T{:02}{:02}00",
                    date.year(),
                    date.month(),
                    date.day(),
                    hh,
                    mm
                );
                let dedup_key = format!("{}|{}|{}", line_code, headsign, dep_str);
                if !seen_keys.insert(dedup_key) {
                    continue;
                }
                out.push(ServerRegionalDeparture {
                    id: format!("static_toulon_{}_{}_{}", line_code, sid, dep_str),
                    route_id: route_id.clone(),
                    line_code: line_code.clone(),
                    direction: if headsign.is_empty() {
                        format!("Ligne {}", line_code)
                    } else {
                        headsign.clone()
                    },
                    departure_time: dep_str,
                    base_departure_time: None,
                    delay_minutes: None,
                    is_cancelled: false,
                    realtime_status: Some("Théorique".into()),
                    platform: None,
                    train_number: None,
                    network: "Réseau Mistral".to_string(),
                    mode: mode.clone(),
                    color_hex: None,
                    text_color_hex: None,
                    source: "gtfs-static".to_string(),
                });
                added_for_pat += 1;
                if added_for_pat >= 3 {
                    break;
                }
            }
        }
    }

    out.sort_by(|a, b| a.departure_time.cmp(&b.departure_time));
    out.truncate(24);
    out
}
