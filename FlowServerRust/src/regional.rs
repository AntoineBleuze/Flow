//! Agrégateur temps réel multi-villes (11 métropoles françaises) et SNCF (TER / TGV / OUIGO / Intercités).
//! Centralise les appels GTFS-RT, SIRI, OpenDataSoft, OGC GeoJSON et TrainNomade/Navitia avec cache TTL.

use crate::gtfs_rt::{self, FeedMessage};
use base64::{engine::general_purpose::STANDARD as BASE64, Engine};
use chrono::{DateTime, NaiveDateTime, TimeZone, Utc};
use chrono_tz::Europe::Paris;
use reqwest::Client;
use serde::Serialize;
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
    time::{Duration, Instant},
};
use tokio::sync::{RwLock, Semaphore};

const GTFS_FEED_TTL: Duration = Duration::from_secs(25);
const JSON_QUERY_TTL: Duration = Duration::from_secs(25);
const SNCF_CACHE_TTL: Duration = Duration::from_secs(45);
const MAX_CACHE_ENTRIES: usize = 250;
const FLOW_SERVER_UA: &str = "FlowServer/1.0 (contact: apiflow)";

#[derive(Clone, Default)]
pub struct RegionalKeys {
    pub sncf_api_key: Option<String>,
    pub tisseo_api_key: Option<String>,
    pub cts_api_key: Option<String>,
    pub tcl_api_key: Option<String>,
    pub star_api_key: Option<String>,
    pub datagouv_api_key: Option<String>,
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
    sncf_cache: RwLock<HashMap<String, CachedDepartures>>,
    alerts_cache: RwLock<HashMap<String, CachedAlerts>>,
}

impl RegionalState {
    pub fn new(http: Client, keys: RegionalKeys) -> Self {
        Self {
            http,
            keys,
            sem: Arc::new(Semaphore::new(8)),
            gtfs_cache: RwLock::new(HashMap::new()),
            sncf_cache: RwLock::new(HashMap::new()),
            alerts_cache: RwLock::new(HashMap::new()),
        }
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

        let _permit = self.sem.acquire().await.ok()?;
        let resp = self
            .http
            .get(url)
            .header("User-Agent", FLOW_SERVER_UA)
            .timeout(Duration::from_secs(12))
            .send()
            .await
            .ok()?;
        if !resp.status().is_success() {
            return None;
        }
        let bytes = resp.bytes().await.ok()?;
        if bytes.is_empty() {
            return None;
        }

        let feed = Arc::new(tokio::task::spawn_blocking(move || gtfs_rt::parse_feed(&bytes)).await.ok()?);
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

    // ============================================================
    // Départs régionaux
    // ============================================================

    pub async fn fetch_city_departures(
        &self,
        city: &str,
        stop_ids: &[String],
        station_name: Option<&str>,
    ) -> Result<Vec<ServerRegionalDeparture>, String> {
        let clean_stops: Vec<String> = stop_ids
            .iter()
            .map(|s| strip_regional_prefix(s))
            .filter(|s| !s.is_empty())
            .collect();

        match city.to_lowercase().as_str() {
            "bordeaux" => Ok(self
                .gtfs_rt_departures(
                    "bordeaux_tu",
                    "https://bdx.mecatran.com/utw/ws/gtfsfeed/realtime/bordeaux?apiKey=opendata-bordeaux-metropole-flux-gtfs-rt",
                    &clean_stops,
                    "TBM",
                    "bus",
                )
                .await),
            "toulouse" => {
                if let Some(ref key) = self.keys.tisseo_api_key {
                    let deps = self.fetch_tisseo_v2_departures(&clean_stops, key).await;
                    if !deps.is_empty() {
                        return Ok(deps);
                    }
                }
                Ok(self
                    .gtfs_rt_departures(
                        "toulouse_tu",
                        "https://api.tisseo.fr/opendata/gtfsrt/GtfsRt.pb",
                        &clean_stops,
                        "Tisséo",
                        "bus",
                    )
                    .await)
            }
            "nantes" => Ok(self
                .gtfs_rt_departures(
                    "nantes_tu",
                    "https://proxy.transport.data.gouv.fr/resource/naolib-nantes-gtfs-rt-trip-update",
                    &clean_stops,
                    "Naolib",
                    "bus",
                )
                .await),
            "montpellier" => Ok(self
                .gtfs_rt_departures(
                    "montpellier_tu",
                    "https://gtfsproxy.e-tam.fr/COMMON/TripUpdate.pb",
                    &clean_stops,
                    "TaM",
                    "tram",
                )
                .await),
            "nice" => Ok(self
                .gtfs_rt_departures(
                    "nice_tu",
                    "https://ara-api.enroute.mobi/rla/gtfs/trip-updates",
                    &clean_stops,
                    "Lignes d'Azur",
                    "tram",
                )
                .await),
            "toulon" => Ok(self
                .gtfs_rt_departures(
                    "toulon_tu",
                    "https://feed-rdtpm-toulon.ratpdev.com/TripUpdate/GTFS-RT",
                    &clean_stops,
                    "Réseau Mistral",
                    "bus",
                )
                .await),
            "lille" => {
                let ogc = self.fetch_lille_ogc_departures(&clean_stops, station_name).await;
                if !ogc.is_empty() {
                    return Ok(ogc);
                }
                Ok(self
                    .gtfs_rt_departures(
                        "lille_tu",
                        "https://proxy.transport.data.gouv.fr/resource/ilevia-lille-gtfs-rt",
                        &clean_stops,
                        "ilévia",
                        "bus",
                    )
                    .await)
            }
            "rennes" => Ok(self.fetch_rennes_departures(&clean_stops).await),
            "marseille" => Ok(self.fetch_marseille_departures(&clean_stops).await),
            "strasbourg" => {
                let Some(ref token) = self.keys.cts_api_key else {
                    return Ok(Vec::new());
                };
                Ok(self.fetch_cts_siri_departures(&clean_stops, token).await)
            }
            "lyon" => {
                let Some(ref creds) = self.keys.tcl_api_key else {
                    return Ok(Vec::new());
                };
                Ok(self.fetch_lyon_siri_departures(&clean_stops, creds).await)
            }
            other => Err(format!("Ville non supportée: {}", other)),
        }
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
            "rennes" => self.fetch_rennes_alerts().await,
            "lille" => self.fetch_lille_alerts().await,
            "strasbourg" => {
                if let Some(ref token) = self.keys.cts_api_key {
                    self.fetch_cts_alerts(token).await
                } else {
                    Vec::new()
                }
            }
            "lyon" => {
                if let Some(ref creds) = self.keys.tcl_api_key {
                    self.fetch_lyon_alerts(creds).await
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

        let mut items = self.fetch_trainnomade(&clean_uic).await;
        if items.is_empty() {
            if let Some(ref key) = self.keys.sncf_api_key {
                items = self.fetch_sncf_navitia(&clean_uic, key).await;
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
            if let Some(local) = Paris.from_local_datetime(&naive).single() {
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
