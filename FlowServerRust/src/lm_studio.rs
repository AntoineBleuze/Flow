use futures_util::future::join_all;
use reqwest::Client;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::sync::{Notify, RwLock, Semaphore};

const DEFAULT_LM_URL: &str = "http://localhost:1235/v1";
const DEFAULT_LM_MODEL: &str = "google/gemma-4-e4b";
const DEFAULT_MAX_CONCURRENCY: usize = 10;
const DEFAULT_TIMEOUT_SECS: u64 = 45;
const REGIONAL_BATCH_SIZE: usize = 5;

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

fn sha256_hex(s: &str) -> String {
    let mut h = Sha256::new();
    h.update(s.as_bytes());
    let digest = h.finalize();
    digest.iter().map(|b| format!("{:02x}", b)).collect()
}

#[derive(Clone, Debug)]
pub struct LmConfig {
    pub enabled: bool,
    pub base_url: String,
    pub model: String,
    pub max_concurrency: usize,
    pub timeout_secs: u64,
    pub interval_secs: u64,
}

impl LmConfig {
    pub fn from_env() -> Self {
        let enabled = std::env::var("LM_STUDIO_ENABLED")
            .ok()
            .map(|v| !matches!(v.trim().to_ascii_lowercase().as_str(), "0" | "false" | "no"))
            .unwrap_or(true);
        let base_url = std::env::var("LM_STUDIO_URL")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| DEFAULT_LM_URL.to_string())
            .trim_end_matches('/')
            .to_string();
        let model = std::env::var("LM_STUDIO_MODEL")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| DEFAULT_LM_MODEL.to_string());
        let max_concurrency = std::env::var("LM_STUDIO_MAX_CONCURRENCY")
            .ok()
            .and_then(|v| v.parse::<usize>().ok())
            .filter(|&v| v >= 1 && v <= 16)
            .unwrap_or(DEFAULT_MAX_CONCURRENCY);
        let timeout_secs = std::env::var("LM_STUDIO_TIMEOUT_SECS")
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .filter(|&v| v >= 5 && v <= 180)
            .unwrap_or(DEFAULT_TIMEOUT_SECS);
        let interval_secs = std::env::var("LM_STUDIO_INTERVAL_SECS")
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .filter(|&v| v >= 10 && v <= 600)
            .unwrap_or(45);
        Self {
            enabled,
            base_url,
            model,
            max_concurrency,
            timeout_secs,
            interval_secs,
        }
    }
}

fn null_to_empty<'de, D>(d: D) -> Result<String, D::Error>
where
    D: serde::Deserializer<'de>,
{
    Ok(Option::<String>::deserialize(d)?.unwrap_or_default())
}

fn null_to_vec<'de, D>(d: D) -> Result<Vec<String>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    Ok(Option::<Vec<String>>::deserialize(d)?.unwrap_or_default())
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct LlmTrafficItem {
    #[serde(default, deserialize_with = "null_to_empty")]
    pub id: String,
    #[serde(default, deserialize_with = "null_to_empty")]
    pub line_code: String,
    #[serde(default, deserialize_with = "null_to_empty")]
    pub titre_court: String,
    #[serde(default, deserialize_with = "null_to_empty")]
    pub gravite: String,
    #[serde(default, deserialize_with = "null_to_empty")]
    pub cause_normee: String,
    #[serde(default, deserialize_with = "null_to_vec")]
    pub troncons_touches: Vec<String>,
    #[serde(default, deserialize_with = "null_to_vec")]
    pub arrets_fermes: Vec<String>,
    #[serde(default)]
    pub duree_estimee: Option<String>,
    #[serde(default)]
    pub temps_perdu_estime_min: Option<i32>,
    #[serde(default, deserialize_with = "null_to_empty")]
    pub conseil_voyageur: String,
    #[serde(default, deserialize_with = "null_to_empty")]
    pub resume_1_ligne: String,
    #[serde(default)]
    pub confidence: f32,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct LlmTrainStop {
    #[serde(default, deserialize_with = "null_to_empty")]
    pub name: String,
    #[serde(default)]
    pub eta: Option<String>,
    #[serde(default)]
    pub theoretical_eta: Option<String>,
    #[serde(default)]
    pub delay_seconds: i32,
    #[serde(default)]
    pub estimated: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct LlmTrainItem {
    #[serde(default, deserialize_with = "null_to_empty")]
    pub id: String,
    #[serde(default, deserialize_with = "null_to_empty")]
    pub line_code: String,
    #[serde(default, deserialize_with = "null_to_empty")]
    pub mission_code: String,
    #[serde(default, deserialize_with = "null_to_empty")]
    pub origin_name: String,
    #[serde(default, deserialize_with = "null_to_empty")]
    pub terminus_name: String,
    #[serde(default)]
    pub direction: Option<String>,
    #[serde(default, deserialize_with = "null_to_empty")]
    pub transport_type: String,
    #[serde(default)]
    pub delay_seconds: i32,
    #[serde(default, deserialize_with = "null_to_empty")]
    pub status: String,
    #[serde(default)]
    pub current_stop: Option<String>,
    #[serde(default)]
    pub next_stop: Option<String>,
    #[serde(default)]
    pub eta: Option<String>,
    #[serde(default)]
    pub eta_next_stop_secs: Option<i32>,
    #[serde(default)]
    pub estimated_from_theoretical: bool,
    #[serde(default)]
    pub stations_crosschecked: usize,
    #[serde(default)]
    pub stops: Vec<LlmTrainStop>,
    #[serde(default)]
    pub anomaly_note: Option<String>,
    #[serde(default)]
    pub confidence: f32,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct LlmBatchOutput {
    #[serde(default)]
    pub trains: Vec<LlmTrainItem>,
    #[serde(default)]
    pub traffic: Vec<LlmTrafficItem>,
}

#[derive(Clone, Debug, Serialize)]
pub struct LlmBatchRecord {
    pub batch_id: String,
    pub region: String,
    pub priority: u8,
    pub priority_label: String,
    pub lines: Vec<String>,
    pub input_hash: String,
    pub status: String, // "ok" | "hash_hit" | "fallback" | "running" | "error"
    pub latency_ms: u64,
    pub updated_at_ms: u64,
    pub train_count: usize,
    pub traffic_count: usize,
    pub error: Option<String>,
    pub raw_input_json: String,
    pub llm_output_json: String,
    pub output: LlmBatchOutput,
}

#[derive(Clone, Debug)]
pub struct RawBatchJob {
    pub batch_id: String,
    pub region: String,
    pub priority: u8,
    pub priority_label: String,
    pub lines: Vec<String>,
    pub trains_raw: Vec<Value>,
    pub traffic_raw: Vec<Value>,
    pub station_realtime: Vec<Value>,
    pub theoretical_stops: Vec<String>,
}

pub struct LmStudioState {
    pub config: LmConfig,
    http: Client,
    sem: Arc<Semaphore>,
    batches: RwLock<BTreeMap<String, LlmBatchRecord>>,
    pub trigger_notify: Notify,
    is_running_cycle: AtomicBool,
    in_flight: AtomicUsize,
    queue_size: AtomicUsize,
    total_ok: AtomicU64,
    total_hash_hits: AtomicU64,
    total_fallbacks: AtomicU64,
    total_errors: AtomicU64,
    last_cycle_ms: AtomicU64,
    last_cycle_duration_ms: AtomicU64,
}

impl LmStudioState {
    pub fn new(http: Client) -> Self {
        let config = LmConfig::from_env();
        let sem = Arc::new(Semaphore::new(config.max_concurrency));
        Self {
            config,
            http,
            sem,
            batches: RwLock::new(BTreeMap::new()),
            trigger_notify: Notify::new(),
            is_running_cycle: AtomicBool::new(false),
            in_flight: AtomicUsize::new(0),
            queue_size: AtomicUsize::new(0),
            total_ok: AtomicU64::new(0),
            total_hash_hits: AtomicU64::new(0),
            total_fallbacks: AtomicU64::new(0),
            total_errors: AtomicU64::new(0),
            last_cycle_ms: AtomicU64::new(0),
            last_cycle_duration_ms: AtomicU64::new(0),
        }
    }

    pub fn trigger_cycle(&self) {
        self.trigger_notify.notify_one();
    }

    /// Construit la liste des lots :
    /// - IDF : 1 ligne par lot, priorité P0 (métro/RER), P1 (transilien), P2 (tram)
    /// - Régions : lots de 5 lignes max strictement à l'intérieur de chaque région (P3)
    pub fn build_jobs(
        idf_trains: &[Value],
        idf_traffic: &[Value],
        station_realtime_by_line: &HashMap<String, Vec<Value>>,
        regional_feeds: Vec<(String, Vec<Value>, Vec<Value>)>,
    ) -> Vec<RawBatchJob> {
        let mut idf_lines: BTreeMap<String, (u8, String, Vec<Value>, Vec<Value>)> = BTreeMap::new();

        for t in idf_trains {
            let line = extract_line_code(t).unwrap_or_else(|| "IDF".to_string());
            let mode = t
                .get("transport_type")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            let (prio, plabel) = idf_priority(&mode, &line);
            let entry = idf_lines
                .entry(line)
                .or_insert_with(|| (prio, plabel.to_string(), Vec::new(), Vec::new()));
            if prio < entry.0 {
                entry.0 = prio;
                entry.1 = plabel.to_string();
            }
            entry.2.push(compact_train_raw(t));
        }

        for d in idf_traffic {
            let line = extract_traffic_line(d).unwrap_or_else(|| "IDF".to_string());
            let (prio, plabel) = idf_priority("", &line);
            let entry = idf_lines
                .entry(line)
                .or_insert_with(|| (prio, plabel.to_string(), Vec::new(), Vec::new()));
            entry.3.push(compact_traffic_raw(d));
        }

        let mut jobs: Vec<RawBatchJob> = Vec::new();
        for (line, (prio, plabel, trains_raw, traffic_raw)) in idf_lines {
            if trains_raw.is_empty() && traffic_raw.is_empty() {
                continue;
            }
            if trains_raw.is_empty() && !is_rail_idf_line(&line) {
                continue;
            }
            let st_rt: Vec<Value> = station_realtime_by_line
                .get(&line)
                .map(|v| v.iter().take(10).cloned().collect())
                .unwrap_or_default();
            let theo_stops: Vec<String> = crate::topology::idf_topology()
                .line_skeleton(&line)
                .map(|sk| {
                    sk.ordered_stops
                        .iter()
                        .take(24)
                        .map(|s| format!("{} (+{}s)", s.name, s.travel_secs_from_prev))
                        .collect()
                })
                .unwrap_or_default();

            // Sous-lots de 4 trains max pour rester en 2-5s par appel Gemma 4 E4B (zéro timeout 45s)
            let traffic_capped: Vec<Value> = traffic_raw.into_iter().take(4).collect();
            if trains_raw.is_empty() {
                jobs.push(RawBatchJob {
                    batch_id: format!("idf:{}", line),
                    region: "idf".to_string(),
                    priority: prio,
                    priority_label: plabel,
                    lines: vec![line],
                    trains_raw: Vec::new(),
                    traffic_raw: traffic_capped,
                    station_realtime: st_rt,
                    theoretical_stops: theo_stops,
                });
            } else {
                let chunks: Vec<&[Value]> = trains_raw.chunks(4).collect();
                for (ci, chunk) in chunks.iter().enumerate() {
                    let bid = if chunks.len() == 1 {
                        format!("idf:{}", line)
                    } else {
                        format!("idf:{}#{}", line, ci + 1)
                    };
                    jobs.push(RawBatchJob {
                        batch_id: bid,
                        region: "idf".to_string(),
                        priority: prio,
                        priority_label: plabel.clone(),
                        lines: vec![line.clone()],
                        trains_raw: chunk.to_vec(),
                        traffic_raw: if ci == 0 { traffic_capped.clone() } else { Vec::new() },
                        station_realtime: st_rt.clone(),
                        theoretical_stops: theo_stops.clone(),
                    });
                }
            }
        }

        // Régions : strictement isolées par région, batch de 5 lignes max
        for (region, r_trains, r_traffic) in regional_feeds {
            let mut by_line: BTreeMap<String, (Vec<Value>, Vec<Value>)> = BTreeMap::new();
            for t in r_trains {
                let line = extract_line_code(&t).unwrap_or_else(|| region.to_uppercase());
                by_line
                    .entry(line)
                    .or_insert_with(|| (Vec::new(), Vec::new()))
                    .0
                    .push(compact_train_raw(&t));
            }
            for d in r_traffic {
                let line = extract_traffic_line(&d).unwrap_or_else(|| region.to_uppercase());
                by_line
                    .entry(line)
                    .or_insert_with(|| (Vec::new(), Vec::new()))
                    .1
                    .push(compact_traffic_raw(&d));
            }

            let lines_vec: Vec<(String, Vec<Value>, Vec<Value>)> = by_line
                .into_iter()
                .map(|(l, (tr, tf))| (l, tr, tf))
                .collect();

            for (idx, chunk) in lines_vec.chunks(REGIONAL_BATCH_SIZE).enumerate() {
                let mut lines = Vec::new();
                let mut trains_raw = Vec::new();
                let mut traffic_raw = Vec::new();
                for (l, tr, tf) in chunk {
                    lines.push(l.clone());
                    trains_raw.extend(tr.iter().take(4).cloned());
                    traffic_raw.extend(tf.iter().take(3).cloned());
                }
                if trains_raw.is_empty() && traffic_raw.is_empty() {
                    continue;
                }
                jobs.push(RawBatchJob {
                    batch_id: format!("{}:batch-{}", region, idx + 1),
                    region: region.clone(),
                    priority: 3,
                    priority_label: "P3 Régions (lot de 5)".to_string(),
                    lines,
                    trains_raw,
                    traffic_raw,
                    station_realtime: Vec::new(),
                    theoretical_stops: Vec::new(),
                });
            }
        }

        // Trie par priorité : Métro/RER (0) -> Transilien (1) -> Tram (2) -> Régions (3)
        jobs.sort_by(|a, b| a.priority.cmp(&b.priority).then_with(|| a.batch_id.cmp(&b.batch_id)));
        jobs
    }

    pub async fn run_cycle(self: &Arc<Self>, jobs: Vec<RawBatchJob>) {
        if !self.config.enabled {
            return;
        }
        if self
            .is_running_cycle
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_err()
        {
            return;
        }

        let cycle_start = Instant::now();
        self.queue_size.store(jobs.len(), Ordering::Relaxed);

        let futures: Vec<_> = jobs
            .into_iter()
            .map(|job| {
                let me = Arc::clone(self);
                async move {
                    me.process_one_job(job).await;
                }
            })
            .collect();

        join_all(futures).await;

        self.last_cycle_ms.store(now_ms(), Ordering::Relaxed);
        self.last_cycle_duration_ms
            .store(cycle_start.elapsed().as_millis() as u64, Ordering::Relaxed);
        self.queue_size.store(0, Ordering::Relaxed);
        self.is_running_cycle.store(false, Ordering::SeqCst);
    }

    async fn process_one_job(&self, job: RawBatchJob) {
        let raw_payload = json!({
            "region": job.region,
            "lines": job.lines,
            "trains": job.trains_raw,
            "traffic": job.traffic_raw,
            "station_realtime_all_directions": job.station_realtime,
            "theoretical_line_stops": job.theoretical_stops
        });
        let raw_input_json = serde_json::to_string_pretty(&raw_payload).unwrap_or_default();
        let input_hash = sha256_hex(&raw_input_json);

        // Hash cache : évite tout appel LM Studio si le lot n'a pas changé
        {
            let guard = self.batches.read().await;
            if let Some(prev) = guard.get(&job.batch_id) {
                if prev.input_hash == input_hash && (prev.status == "ok" || prev.status == "hash_hit") {
                    drop(guard);
                    let mut w = self.batches.write().await;
                    if let Some(rec) = w.get_mut(&job.batch_id) {
                        rec.status = "hash_hit".to_string();
                    }
                    self.total_hash_hits.fetch_add(1, Ordering::Relaxed);
                    return;
                }
            }
        }

        let _permit = match self.sem.acquire().await {
            Ok(p) => p,
            Err(_) => return,
        };
        self.in_flight.fetch_add(1, Ordering::Relaxed);
        let t0 = Instant::now();

        let call_res = self.call_lm_studio(&job, &raw_payload).await;
        let latency_ms = t0.elapsed().as_millis() as u64;
        self.in_flight.fetch_sub(1, Ordering::Relaxed);

        let record = match call_res {
            Ok((output, llm_json)) => {
                self.total_ok.fetch_add(1, Ordering::Relaxed);
                LlmBatchRecord {
                    batch_id: job.batch_id.clone(),
                    region: job.region,
                    priority: job.priority,
                    priority_label: job.priority_label,
                    lines: job.lines,
                    input_hash,
                    status: "ok".to_string(),
                    latency_ms,
                    updated_at_ms: now_ms(),
                    train_count: output.trains.len(),
                    traffic_count: output.traffic.len(),
                    error: None,
                    raw_input_json,
                    llm_output_json: llm_json,
                    output,
                }
            }
            Err(err_msg) => {
                self.total_errors.fetch_add(1, Ordering::Relaxed);
                self.total_fallbacks.fetch_add(1, Ordering::Relaxed);
                let fb = build_rust_fallback(&job);
                let fb_json = serde_json::to_string_pretty(&fb).unwrap_or_default();
                LlmBatchRecord {
                    batch_id: job.batch_id.clone(),
                    region: job.region,
                    priority: job.priority,
                    priority_label: job.priority_label,
                    lines: job.lines,
                    input_hash,
                    status: "fallback".to_string(),
                    latency_ms,
                    updated_at_ms: now_ms(),
                    train_count: fb.trains.len(),
                    traffic_count: fb.traffic.len(),
                    error: Some(err_msg),
                    raw_input_json,
                    llm_output_json: fb_json,
                    output: fb,
                }
            }
        };

        let mut w = self.batches.write().await;
        w.insert(job.batch_id, record);
    }

    async fn call_lm_studio(
        &self,
        job: &RawBatchJob,
        raw_payload: &Value,
    ) -> Result<(LlmBatchOutput, String), String> {
        let url = format!("{}/chat/completions", self.config.base_url);
        let compact_input = serde_json::to_string(raw_payload).unwrap_or_default();

        let system_prompt = "Tu es un moteur PCC ferroviaire ultra-rapide. \
MODE DELTA STRICT : NE RECOPIE PAS le tableau stops[] (Rust le fusionne). \
Croise station_realtime_all_directions, trains.stops et theoretical_line_stops pour calculer next_stop, eta_next_stop_secs, status, delay_seconds et estimated_from_theoretical. \
Reponds DIRECTEMENT et UNIQUEMENT avec un objet JSON valide (sans markdown, sans texte autour) : \
{\"trains\":[{\"id\":\"...\",\"line_code\":\"...\",\"mission_code\":\"...\",\"origin_name\":\"...\",\"terminus_name\":\"...\",\"direction\":\"...\",\"transport_type\":\"...\",\"delay_seconds\":0,\"status\":\"a_l_heure|en_retard|supprime|a_quai|en_ligne\",\"current_stop\":null,\"next_stop\":null,\"eta\":null,\"eta_next_stop_secs\":null,\"estimated_from_theoretical\":false,\"stations_crosschecked\":0,\"anomaly_note\":null,\"confidence\":0.9}],\
\"traffic\":[{\"id\":\"...\",\"line_code\":\"...\",\"titre_court\":\"...\",\"gravite\":\"critique|majeure|moderee|info\",\"cause_normee\":\"panne_signalisation|incident_voyageur|travaux|malaise|colis_suspect|conditions_meteo|autre\",\"troncons_touches\":[],\"arrets_fermes\":[],\"duree_estimee\":null,\"temps_perdu_estime_min\":null,\"conseil_voyageur\":\"1 phrase concise\",\"resume_1_ligne\":\"ultra court\",\"confidence\":0.9}]}.";

        let user_prompt = format!(
            "Lot {} (region={}, lignes={:?}). JSON strict en francais, sans recopier stops[].\n{}",
            job.batch_id, job.region, job.lines, compact_input
        );

        let body = json!({
            "model": self.config.model,
            "temperature": 0.1,
            "max_tokens": 1100,
            "reasoning_effort": "none",
            "messages": [
                { "role": "system", "content": system_prompt },
                { "role": "user", "content": user_prompt }
            ]
        });

        let resp = self
            .http
            .post(&url)
            .json(&body)
            .timeout(Duration::from_secs(self.config.timeout_secs))
            .send()
            .await
            .map_err(|e| format!("HTTP LM Studio: {}", e))?;

        if !resp.status().is_success() {
            return Err(format!("HTTP {} depuis LM Studio", resp.status().as_u16()));
        }

        let val: Value = resp
            .json()
            .await
            .map_err(|e| format!("JSON response invalide: {}", e))?;

        let content = val
            .get("choices")
            .and_then(|c| c.as_array())
            .and_then(|a| a.first())
            .and_then(|f| f.get("message"))
            .and_then(|m| m.get("content"))
            .and_then(|s| s.as_str())
            .ok_or_else(|| "Champ choices[0].message.content manquant".to_string())?;

        let cleaned = extract_json_object(content)
            .ok_or_else(|| format!("Impossible d'extraire le JSON de la sortie LLM ({} chars)", content.len()))?;

        let mut parsed: LlmBatchOutput = serde_json::from_str(cleaned)
            .map_err(|e| format!("Schema JSON invalide: {}", e))?;

        // Mode Delta : Rust ré-attache les stops[] déterministes exacts à chaque train
        for tr in &mut parsed.trains {
            if tr.stops.is_empty() {
                if let Some(raw_t) = job
                    .trains_raw
                    .iter()
                    .find(|rt| rt.get("id").and_then(|v| v.as_str()) == Some(tr.id.as_str()))
                {
                    if let Some(arr) = raw_t.get("stops").and_then(|v| v.as_array()) {
                        tr.stops = arr
                            .iter()
                            .map(|s| LlmTrainStop {
                                name: s.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                                eta: s.get("arr").or_else(|| s.get("dep")).and_then(|v| v.as_str()).map(|x| x.to_string()),
                                theoretical_eta: s.get("base_arr").or_else(|| s.get("base_dep")).and_then(|v| v.as_str()).map(|x| x.to_string()),
                                delay_seconds: 0,
                                estimated: s.get("arr").is_none() && s.get("dep").is_none(),
                            })
                            .collect();
                    }
                }
            }
        }

        let pretty = serde_json::to_string_pretty(&parsed).unwrap_or_else(|_| cleaned.to_string());
        Ok((parsed, pretty))
    }

    pub async fn status_json(&self) -> Value {
        let guard = self.batches.read().await;
        let mut avg_latency: u64 = 0;
        let mut lat_count: u64 = 0;
        let mut summaries: Vec<Value> = Vec::with_capacity(guard.len());

        for rec in guard.values() {
            if rec.latency_ms > 0 {
                avg_latency += rec.latency_ms;
                lat_count += 1;
            }
            summaries.push(json!({
                "batch_id": rec.batch_id,
                "region": rec.region,
                "priority": rec.priority,
                "priority_label": rec.priority_label,
                "lines": rec.lines,
                "status": rec.status,
                "latency_ms": rec.latency_ms,
                "updated_at_ms": rec.updated_at_ms,
                "train_count": rec.train_count,
                "traffic_count": rec.traffic_count,
                "error": rec.error
            }));
        }
        summaries.sort_by(|a, b| {
            let pa = a.get("priority").and_then(|v| v.as_u64()).unwrap_or(9);
            let pb = b.get("priority").and_then(|v| v.as_u64()).unwrap_or(9);
            pa.cmp(&pb)
        });

        let avg = if lat_count > 0 { avg_latency / lat_count } else { 0 };
        json!({
            "enabled": self.config.enabled,
            "base_url": self.config.base_url,
            "model": self.config.model,
            "max_concurrency": self.config.max_concurrency,
            "timeout_secs": self.config.timeout_secs,
            "interval_secs": self.config.interval_secs,
            "cycle_running": self.is_running_cycle.load(Ordering::Relaxed),
            "in_flight": self.in_flight.load(Ordering::Relaxed),
            "queue_size": self.queue_size.load(Ordering::Relaxed),
            "batch_count": guard.len(),
            "avg_latency_ms": avg,
            "total_ok": self.total_ok.load(Ordering::Relaxed),
            "total_hash_hits": self.total_hash_hits.load(Ordering::Relaxed),
            "total_fallbacks": self.total_fallbacks.load(Ordering::Relaxed),
            "total_errors": self.total_errors.load(Ordering::Relaxed),
            "last_cycle_ms": self.last_cycle_ms.load(Ordering::Relaxed),
            "last_cycle_duration_ms": self.last_cycle_duration_ms.load(Ordering::Relaxed),
            "batches": summaries
        })
    }

    pub async fn traffic_json(&self) -> Value {
        let guard = self.batches.read().await;
        let mut items: Vec<Value> = Vec::new();
        for rec in guard.values() {
            for t in &rec.output.traffic {
                items.push(json!({
                    "batch_id": rec.batch_id,
                    "region": rec.region,
                    "source_status": rec.status,
                    "item": t
                }));
            }
        }
        json!({
            "model": self.config.model,
            "count": items.len(),
            "items": items
        })
    }

    pub async fn trains_json(&self) -> Value {
        let guard = self.batches.read().await;
        let mut items: Vec<Value> = Vec::new();
        for rec in guard.values() {
            for t in &rec.output.trains {
                items.push(json!({
                    "batch_id": rec.batch_id,
                    "region": rec.region,
                    "source_status": rec.status,
                    "item": t
                }));
            }
        }
        json!({
            "model": self.config.model,
            "count": items.len(),
            "trains": items
        })
    }

    pub async fn compare_json(&self) -> Value {
        let guard = self.batches.read().await;
        let mut list: Vec<&LlmBatchRecord> = guard.values().collect();
        list.sort_by(|a, b| a.priority.cmp(&b.priority).then_with(|| a.batch_id.cmp(&b.batch_id)));
        json!({
            "model": self.config.model,
            "base_url": self.config.base_url,
            "count": list.len(),
            "batches": list
        })
    }
}

fn is_rail_idf_line(line: &str) -> bool {
    let l = line.to_ascii_uppercase();
    matches!(
        l.as_str(),
        "1" | "2" | "3" | "3BIS" | "3B" | "4" | "5" | "6" | "7" | "7BIS" | "7B" | "8" | "9" | "10" | "11" | "12" | "13" | "14"
            | "A" | "B" | "C" | "D" | "E"
            | "H" | "J" | "K" | "L" | "N" | "P" | "R" | "U" | "V"
            | "T1" | "T2" | "T3A" | "T3B" | "T4" | "T5" | "T6" | "T7" | "T8" | "T9" | "T10" | "T11" | "T12" | "T13" | "T14"
    )
}

fn idf_priority(mode: &str, line: &str) -> (u8, &'static str) {
    let l = line.to_ascii_uppercase();
    if mode == "metro" || mode == "rer" || matches!(l.as_str(), "A" | "B" | "C" | "D" | "E") || l.chars().all(|c| c.is_ascii_digit()) || l == "3BIS" || l == "7BIS" {
        (0, "P0 Métro / RER")
    } else if mode == "transilien" || matches!(l.as_str(), "H" | "J" | "K" | "L" | "N" | "P" | "R" | "U" | "V") {
        (1, "P1 Transilien")
    } else if mode == "tram" || l.starts_with('T') {
        (2, "P2 Tram")
    } else {
        (1, "P1 Autre IDF")
    }
}

fn extract_line_code(v: &Value) -> Option<String> {
    v.get("line_code")
        .or_else(|| v.get("line"))
        .and_then(|x| x.as_str())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

fn extract_traffic_line(v: &Value) -> Option<String> {
    if let Some(s) = v.get("line_code").or_else(|| v.get("line")).and_then(|x| x.as_str()) {
        if !s.trim().is_empty() {
            return Some(s.trim().to_string());
        }
    }
    v.get("impacted_objects")
        .and_then(|x| x.as_array())
        .and_then(|a| a.first())
        .and_then(|o| o.get("pt_object"))
        .and_then(|pt| pt.get("name"))
        .and_then(|n| n.as_str())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

fn compact_train_raw(t: &Value) -> Value {
    let stops: Vec<Value> = t
        .get("stops")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .take(8)
                .map(|s| {
                    json!({
                        "name": s.get("name"),
                        "arr": s.get("arrival_time"),
                        "dep": s.get("departure_time"),
                        "base_arr": s.get("base_arrival_time"),
                        "base_dep": s.get("base_departure_time"),
                        "skipped": s.get("skipped_stop"),
                        "deleted": s.get("deleted_stop")
                    })
                })
                .collect()
        })
        .unwrap_or_default();
    json!({
        "id": t.get("id"),
        "line_code": extract_line_code(t),
        "mission_code": t.get("mission_code"),
        "origin_name": t.get("origin_name"),
        "terminus_name": t.get("terminus_name"),
        "transport_type": t.get("transport_type"),
        "departure_time": t.get("departure_time"),
        "arrival_time": t.get("arrival_time"),
        "theoretical_arrival_time": t.get("theoretical_arrival_time"),
        "skipped_stops": t.get("skipped_stops"),
        "stops": stops
    })
}

fn compact_traffic_raw(d: &Value) -> Value {
    let msg = d
        .get("message")
        .or_else(|| d.get("text"))
        .and_then(|v| v.as_str())
        .or_else(|| {
            d.get("messages")
                .and_then(|m| m.as_array())
                .and_then(|a| a.first())
                .and_then(|o| o.get("text"))
                .and_then(|s| s.as_str())
        })
        .unwrap_or("");
    let truncated: String = msg.chars().take(280).collect();
    json!({
        "id": d.get("id"),
        "line": extract_traffic_line(d),
        "severity": d.get("severity"),
        "title": d.get("title").or_else(|| d.get("cause")),
        "message": truncated
    })
}

fn extract_json_object(raw: &str) -> Option<&str> {
    let trimmed = raw.trim();
    let start = trimmed.find('{')?;
    let end = trimmed.rfind('}')?;
    if end > start {
        Some(&trimmed[start..=end])
    } else {
        None
    }
}

fn build_rust_fallback(job: &RawBatchJob) -> LlmBatchOutput {
    let mut trains = Vec::with_capacity(job.trains_raw.len());
    for t in &job.trains_raw {
        trains.push(LlmTrainItem {
            id: t.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            line_code: t.get("line_code").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            mission_code: t.get("mission_code").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            origin_name: t.get("origin_name").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            terminus_name: t.get("terminus_name").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            direction: t.get("terminus_name").and_then(|v| v.as_str()).map(|s| s.to_string()),
            transport_type: t.get("transport_type").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            delay_seconds: 0,
            status: "fallback_rust".to_string(),
            current_stop: None,
            next_stop: None,
            eta: t.get("arrival_time").and_then(|v| v.as_str()).map(|s| s.to_string()),
            eta_next_stop_secs: None,
            estimated_from_theoretical: !job.theoretical_stops.is_empty(),
            stations_crosschecked: job.station_realtime.len(),
            stops: Vec::new(),
            anomaly_note: Some("Fallback Rust (LM Studio indisponible ou timeout)".to_string()),
            confidence: 0.5,
        });
    }

    let mut traffic = Vec::with_capacity(job.traffic_raw.len());
    for d in &job.traffic_raw {
        let title = d
            .get("title")
            .and_then(|v| v.as_str())
            .unwrap_or("Perturbation")
            .to_string();
        let line = d
            .get("line")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let msg = d
            .get("message")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let short: String = msg.chars().take(120).collect();
        traffic.push(LlmTrafficItem {
            id: d.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            line_code: line.clone(),
            titre_court: title.clone(),
            gravite: "moderee".to_string(),
            cause_normee: "autre".to_string(),
            troncons_touches: Vec::new(),
            arrets_fermes: Vec::new(),
            duree_estimee: None,
            temps_perdu_estime_min: None,
            conseil_voyageur: if short.is_empty() { "Consultez l'info trafic.".to_string() } else { short.clone() },
            resume_1_ligne: format!("{} : {}", if line.is_empty() { "Réseau" } else { &line }, title),
            confidence: 0.4,
        });
    }

    LlmBatchOutput { trains, traffic }
}

/// Helper utilisé par la boucle async de main.rs
#[allow(dead_code)]
pub fn _keep_map_used(_: HashMap<String, Value>) {}
