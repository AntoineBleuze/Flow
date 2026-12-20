use crate::live_trains::model::LiveStop;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use tokio::sync::{Mutex, RwLock};

const HOT_LRU_CAP: usize = 32;
const EXPIRY_GRACE_MS: u64 = 120_000;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct StoredTimetable {
    pub id: String,
    pub live_id: String,
    pub line_code: String,
    pub transport_type: String,
    pub name: Option<String>,
    pub headsign: Option<String>,
    pub origin_name: String,
    pub terminus_name: String,
    pub expires_at_ms: u64,
    pub updated_at_ms: u64,
    pub fingerprint: u64,
    pub stops: Vec<LiveStop>,
}

impl StoredTimetable {
    pub fn to_vehicle_journey_json(&self) -> Value {
        json!({
            "id": self.id,
            "name": self.name,
            "headsign": self.headsign,
            "stops": self.stops,
        })
    }
}

#[derive(Clone, Debug)]
struct MetaEntry {
    fingerprint: u64,
    expires_at_ms: u64,
    path: PathBuf,
}

/// Cache disque sharde (16 dossiers hex) pour stocker la fiche horaire complète de chaque train
/// en circulation tout en gardant un index minimal (~48 o/train) et un mini-LRU (32 entrées max) en RAM.
pub struct TimetableDiskCache {
    base_dir: PathBuf,
    meta_index: RwLock<HashMap<String, MetaEntry>>,
    hot_lru: Mutex<VecDeque<(String, Arc<Value>)>>,
}

fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

pub fn normalize_vj_key(raw_id: &str) -> String {
    let trimmed = raw_id.trim();
    if let Some(rest) = trimmed.strip_prefix("live_") {
        rest.to_string()
    } else {
        trimmed.to_string()
    }
}

impl TimetableDiskCache {
    pub fn new(base_dir: PathBuf) -> Self {
        Self {
            base_dir,
            meta_index: RwLock::new(HashMap::new()),
            hot_lru: Mutex::new(VecDeque::with_capacity(HOT_LRU_CAP)),
        }
    }

    fn path_for_key(&self, key: &str) -> PathBuf {
        let h = fnv1a_64(key.as_bytes());
        let shard = format!("{:x}", h & 0x0F);
        self.base_dir.join(shard).join(format!("{:016x}.json", h))
    }

    pub async fn init_from_disk(&self, now_ms: u64) -> usize {
        if tokio::fs::create_dir_all(&self.base_dir).await.is_err() {
            return 0;
        }
        let mut loaded = 0usize;
        let mut entries_to_insert: Vec<(String, MetaEntry)> = Vec::new();

        for shard_idx in 0..16 {
            let shard_dir = self.base_dir.join(format!("{:x}", shard_idx));
            let Ok(mut rd) = tokio::fs::read_dir(&shard_dir).await else {
                continue;
            };
            while let Ok(Some(entry)) = rd.next_entry().await {
                let path = entry.path();
                if path.extension().and_then(|e| e.to_str()) != Some("json") {
                    continue;
                }
                match tokio::fs::read(&path).await {
                    Ok(bytes) => {
                        if let Ok(tt) = serde_json::from_slice::<StoredTimetable>(&bytes) {
                            if now_ms >= tt.expires_at_ms.saturating_add(EXPIRY_GRACE_MS) {
                                let _ = tokio::fs::remove_file(&path).await;
                            } else {
                                let key = normalize_vj_key(&tt.id);
                                entries_to_insert.push((
                                    key,
                                    MetaEntry {
                                        fingerprint: tt.fingerprint,
                                        expires_at_ms: tt.expires_at_ms,
                                        path,
                                    },
                                ));
                                loaded += 1;
                            }
                        } else {
                            let _ = tokio::fs::remove_file(&path).await;
                        }
                    }
                    Err(_) => {
                        let _ = tokio::fs::remove_file(&path).await;
                    }
                }
            }
        }

        if !entries_to_insert.is_empty() {
            let mut idx = self.meta_index.write().await;
            for (k, v) in entries_to_insert {
                idx.insert(k, v);
            }
        }
        loaded
    }

    pub async fn count(&self) -> usize {
        self.meta_index.read().await.len()
    }

    async fn touch_lru(&self, key: &str, val: Arc<Value>) {
        let mut lru = self.hot_lru.lock().await;
        if let Some(pos) = lru.iter().position(|(k, _)| k == key) {
            lru.remove(pos);
        }
        if lru.len() >= HOT_LRU_CAP {
            lru.pop_front();
        }
        lru.push_back((key.to_string(), val));
    }

    async fn get_from_lru(&self, key: &str) -> Option<Arc<Value>> {
        let mut lru = self.hot_lru.lock().await;
        if let Some(pos) = lru.iter().position(|(k, _)| k == key) {
            let item = lru.remove(pos)?;
            let val = Arc::clone(&item.1);
            lru.push_back(item);
            return Some(val);
        }
        None
    }

    async fn invalidate_lru(&self, key: &str) {
        let mut lru = self.hot_lru.lock().await;
        if let Some(pos) = lru.iter().position(|(k, _)| k == key) {
            lru.remove(pos);
        }
    }

    /// Lit les arrêts complets déjà stockés sur disque pour un train (utile pour fusionner
    /// les arrêts déjà desservis lors des snapshots SIRI incrémentaux).
    pub async fn get_stops(&self, raw_id: &str, now_ms: u64) -> Option<Vec<LiveStop>> {
        let key = normalize_vj_key(raw_id);
        let path = {
            let idx = self.meta_index.read().await;
            let meta = idx.get(&key)?;
            if now_ms >= meta.expires_at_ms.saturating_add(EXPIRY_GRACE_MS) {
                return None;
            }
            meta.path.clone()
        };
        let bytes = tokio::fs::read(&path).await.ok()?;
        let tt: StoredTimetable = serde_json::from_slice(&bytes).ok()?;
        Some(tt.stops)
    }

    /// Décale les horaires temps réel d'une fiche horaire complète sur disque (calibration SIRI)
    /// tout en préservant `base_arrival_time` et `base_departure_time`.
    pub async fn shift_timetable_times(&self, raw_id: &str, delay_s: i32, now_ms: u64) -> bool {
        use crate::live_trains::validator::{
            compute_schedule_bounds, compute_train_fingerprint, hhmmss_to_secs, secs_to_hhmmss,
        };
        let key = normalize_vj_key(raw_id);
        let path = {
            let idx = self.meta_index.read().await;
            let Some(meta) = idx.get(&key) else {
                return false;
            };
            meta.path.clone()
        };
        let Ok(bytes) = tokio::fs::read(&path).await else {
            return false;
        };
        let Ok(mut tt) = serde_json::from_slice::<StoredTimetable>(&bytes) else {
            return false;
        };
        for st in tt.stops.iter_mut() {
            if let Some(b_arr) = st.base_arrival_time.as_deref().and_then(hhmmss_to_secs) {
                st.arrival_time = Some(secs_to_hhmmss(b_arr + delay_s));
            }
            if let Some(b_dep) = st.base_departure_time.as_deref().and_then(hhmmss_to_secs) {
                st.departure_time = Some(secs_to_hhmmss(b_dep + delay_s));
            }
        }
        if let Some(bounds) = compute_schedule_bounds(&tt.stops, now_ms) {
            tt.expires_at_ms = bounds.expires_at_ms;
        }
        tt.updated_at_ms = now_ms;
        tt.fingerprint = compute_train_fingerprint(tt.headsign.as_deref(), &tt.stops);
        self.put_batch(vec![tt]).await > 0
    }

    /// Retourne la fiche horaire complète au format attendu par `/api/vehicle-journey/:id`.
    pub async fn get_json(&self, raw_id: &str, now_ms: u64) -> Option<Arc<Value>> {
        let key = normalize_vj_key(raw_id);
        if let Some(cached) = self.get_from_lru(&key).await {
            return Some(cached);
        }
        let path = {
            let idx = self.meta_index.read().await;
            if let Some(meta) = idx.get(&key) {
                if now_ms >= meta.expires_at_ms.saturating_add(EXPIRY_GRACE_MS) {
                    return None;
                }
                meta.path.clone()
            } else {
                self.path_for_key(&key)
            }
        };
        let bytes = tokio::fs::read(&path).await.ok()?;
        let tt: StoredTimetable = serde_json::from_slice(&bytes).ok()?;
        if now_ms >= tt.expires_at_ms.saturating_add(EXPIRY_GRACE_MS) {
            return None;
        }
        let arc_json = Arc::new(tt.to_vehicle_journey_json());
        self.touch_lru(&key, Arc::clone(&arc_json)).await;
        Some(arc_json)
    }

    /// Persiste un lot de fiches horaires sur disque en ne réécrivant que celles dont le `fingerprint` a changé.
    pub async fn put_batch(&self, entries: Vec<StoredTimetable>) -> usize {
        if entries.is_empty() {
            return 0;
        }

        let to_write: Vec<(String, StoredTimetable, PathBuf)> = {
            let idx = self.meta_index.read().await;
            let mut list = Vec::new();
            for tt in entries {
                let key = normalize_vj_key(&tt.id);
                let unchanged = idx
                    .get(&key)
                    .map(|m| m.fingerprint == tt.fingerprint && m.expires_at_ms == tt.expires_at_ms)
                    .unwrap_or(false);
                if !unchanged {
                    let path = self.path_for_key(&key);
                    list.push((key, tt, path));
                }
            }
            list
        };

        if to_write.is_empty() {
            return 0;
        }

        let mut written_meta: Vec<(String, MetaEntry)> = Vec::with_capacity(to_write.len());
        let mut invalidated_keys: Vec<String> = Vec::with_capacity(to_write.len());

        for (key, tt, path) in to_write {
            if let Some(parent) = path.parent() {
                if tokio::fs::create_dir_all(parent).await.is_err() {
                    continue;
                }
            }
            let Ok(bytes) = serde_json::to_vec(&tt) else {
                continue;
            };
            let tmp = path.with_extension("json.tmp");
            if tokio::fs::write(&tmp, &bytes).await.is_ok()
                && tokio::fs::rename(&tmp, &path).await.is_ok()
            {
                written_meta.push((
                    key.clone(),
                    MetaEntry {
                        fingerprint: tt.fingerprint,
                        expires_at_ms: tt.expires_at_ms,
                        path,
                    },
                ));
                invalidated_keys.push(key);
            }
        }

        let written_count = written_meta.len();
        if written_count > 0 {
            {
                let mut idx = self.meta_index.write().await;
                for (k, v) in written_meta {
                    idx.insert(k, v);
                }
            }
            for k in invalidated_keys {
                self.invalidate_lru(&k).await;
            }
        }
        written_count
    }

    pub async fn remove_expired(&self, now_ms: u64) -> usize {
        let expired: Vec<(String, PathBuf)> = {
            let idx = self.meta_index.read().await;
            idx.iter()
                .filter(|(_, m)| now_ms >= m.expires_at_ms.saturating_add(EXPIRY_GRACE_MS))
                .map(|(k, m)| (k.clone(), m.path.clone()))
                .collect()
        };
        if expired.is_empty() {
            return 0;
        }
        let mut removed = 0usize;
        {
            let mut idx = self.meta_index.write().await;
            for (k, p) in &expired {
                idx.remove(k);
                let _ = remove_file_if_exists(p).await;
                removed += 1;
            }
        }
        for (k, _) in expired {
            self.invalidate_lru(&k).await;
        }
        removed
    }
}

async fn remove_file_if_exists(path: &Path) -> std::io::Result<()> {
    match tokio::fs::remove_file(path).await {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_stop(name: &str, time: &str) -> LiveStop {
        LiveStop {
            id: format!("id_{}", name),
            stop_area_id: None,
            name: name.to_string(),
            lat: Some(48.85),
            lon: Some(2.35),
            arrival_time: Some(time.to_string()),
            departure_time: Some(time.to_string()),
            base_arrival_time: Some(time.to_string()),
            base_departure_time: Some(time.to_string()),
            skipped_stop: false,
            deleted_stop: false,
        }
    }

    #[tokio::test]
    async fn test_disk_cache_put_get_dedup_lru_and_expiry() {
        let dir = std::env::temp_dir().join(format!(
            "flow_tt_test_{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let cache = TimetableDiskCache::new(dir.clone());
        let now = 1_796_727_600_000u64;

        let tt = StoredTimetable {
            id: "VJ_123".to_string(),
            live_id: "live_VJ_123".to_string(),
            line_code: "1".to_string(),
            transport_type: "metro".to_string(),
            name: Some("M1".to_string()),
            headsign: Some("La Défense".to_string()),
            origin_name: "Château de Vincennes".to_string(),
            terminus_name: "La Défense".to_string(),
            expires_at_ms: now + 60_000,
            updated_at_ms: now,
            fingerprint: 42,
            stops: vec![sample_stop("Nation", "120000"), sample_stop("Châtelet", "120800")],
        };

        assert_eq!(cache.put_batch(vec![tt.clone()]).await, 1);
        // Même fingerprint => pas de réécriture disque
        assert_eq!(cache.put_batch(vec![tt.clone()]).await, 0);

        let json_via_vj = cache.get_json("VJ_123", now).await.expect("vj found");
        assert_eq!(json_via_vj["stops"].as_array().unwrap().len(), 2);

        let json_via_live = cache.get_json("live_VJ_123", now).await.expect("live_ prefix works");
        assert_eq!(json_via_live["headsign"], "La Défense");

        // Purge après expiration + grâce
        let removed = cache.remove_expired(now + 60_000 + EXPIRY_GRACE_MS + 1).await;
        assert_eq!(removed, 1);
        assert!(cache.get_json("VJ_123", now + 60_000 + EXPIRY_GRACE_MS + 1).await.is_none());

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }
}
