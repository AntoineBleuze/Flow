use crate::quota::{bucket, PrimBucket};
use chrono::{DateTime, Datelike, Timelike, Utc};
use chrono_tz::Europe::Paris;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

#[derive(Clone, Debug, Default)]
struct RefSyncStatus {
    last_slot_key: Option<String>,
    last_sync_ms: Option<u64>,
    last_bytes: usize,
    last_error: Option<String>,
}

pub struct ReferentialsState {
    cache_dir: PathBuf,
    iboo: Mutex<RefSyncStatus>,
    icar: Mutex<RefSyncStatus>,
    ilico: Mutex<RefSyncStatus>,
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

fn due_slot_key(paris_dt: DateTime<chrono_tz::Tz>, slots: &[(u32, u32)]) -> Option<String> {
    let cur = (paris_dt.hour(), paris_dt.minute());
    let mut latest: Option<(u32, u32)> = None;
    for &(h, m) in slots {
        if cur >= (h, m) {
            latest = Some((h, m));
        }
    }
    latest.map(|(h, m)| {
        format!(
            "{:04}-{:02}-{:02}T{:02}:{:02}",
            paris_dt.year(),
            paris_dt.month(),
            paris_dt.day(),
            h,
            m
        )
    })
}

async fn atomic_write_file(dest: &Path, bytes: &[u8]) -> Result<(), String> {
    if let Some(parent) = dest.parent() {
        tokio::fs::create_dir_all(parent)
            .await
            .map_err(|e| format!("create_dir_all {}: {}", parent.display(), e))?;
    }
    let tmp_path = dest.with_extension("json.tmp");
    tokio::fs::write(&tmp_path, bytes)
        .await
        .map_err(|e| format!("write {}: {}", tmp_path.display(), e))?;
    tokio::fs::rename(&tmp_path, dest)
        .await
        .map_err(|e| format!("rename {} -> {}: {}", tmp_path.display(), dest.display(), e))?;
    Ok(())
}

impl ReferentialsState {
    pub fn new(cache_dir: PathBuf) -> Self {
        Self {
            cache_dir,
            iboo: Mutex::new(RefSyncStatus::default()),
            icar: Mutex::new(RefSyncStatus::default()),
            ilico: Mutex::new(RefSyncStatus::default()),
        }
    }

    async fn sync_one(
        &self,
        http: &reqwest::Client,
        api_key: &str,
        name: &str,
        kind: PrimBucket,
        url: &str,
        slots: &[(u32, u32)],
        status_lock: &Mutex<RefSyncStatus>,
    ) {
        let paris_now = Utc::now().with_timezone(&Paris);
        let Some(slot_key) = due_slot_key(paris_now, slots) else {
            return;
        };

        {
            let guard = status_lock.lock().unwrap_or_else(|e| e.into_inner());
            if guard.last_slot_key.as_deref() == Some(slot_key.as_str()) {
                return;
            }
        }

        let ts_ms = now_ms();
        let b = bucket(kind);
        if let Err(err) = b.try_acquire(ts_ms) {
            let mut guard = status_lock.lock().unwrap_or_else(|e| e.into_inner());
            guard.last_error = Some(err);
            return;
        }

        let resp = match http
            .get(url)
            .header("apikey", api_key)
            .timeout(Duration::from_secs(30))
            .send()
            .await
        {
            Ok(r) => r,
            Err(e) => {
                b.record_failure(0, now_ms());
                let mut guard = status_lock.lock().unwrap_or_else(|e| e.into_inner());
                guard.last_error = Some(format!("HTTP error: {}", e));
                return;
            }
        };

        let status_code = resp.status().as_u16();
        b.record_headers(resp.headers(), now_ms());

        if !resp.status().is_success() {
            b.record_failure(status_code, now_ms());
            let mut guard = status_lock.lock().unwrap_or_else(|e| e.into_inner());
            guard.last_error = Some(format!("HTTP {}", status_code));
            return;
        }

        let bytes = match resp.bytes().await {
            Ok(bytes) => bytes,
            Err(e) => {
                b.record_failure(0, now_ms());
                let mut guard = status_lock.lock().unwrap_or_else(|e| e.into_inner());
                guard.last_error = Some(format!("Body read error: {}", e));
                return;
            }
        };

        let dest = self.cache_dir.join(format!("{}.json", name));
        if let Err(e) = atomic_write_file(&dest, &bytes).await {
            let mut guard = status_lock.lock().unwrap_or_else(|e| e.into_inner());
            guard.last_error = Some(e);
            return;
        }

        b.record_success();
        let mut guard = status_lock.lock().unwrap_or_else(|e| e.into_inner());
        guard.last_slot_key = Some(slot_key);
        guard.last_sync_ms = Some(now_ms());
        guard.last_bytes = bytes.len();
        guard.last_error = None;
    }

    pub async fn sync_if_due(&self, http: &reqwest::Client, api_key: &str) {
        if api_key.trim().is_empty() {
            return;
        }
        let iboo_url = std::env::var("PRIM_IBOO_URL").unwrap_or_else(|_| {
            "https://prim.iledefrance-mobilites.fr/marketplace/ilico/getData?method=getIboo"
                .to_string()
        });
        let icar_url = std::env::var("PRIM_ICAR_URL").unwrap_or_else(|_| {
            "https://prim.iledefrance-mobilites.fr/marketplace/ilico/getData?method=getStops"
                .to_string()
        });
        let ilico_url = std::env::var("PRIM_ILICO_URL").unwrap_or_else(|_| {
            "https://prim.iledefrance-mobilites.fr/marketplace/ilico/getData?method=getLines"
                .to_string()
        });

        // IBOO: 3x/jour à 08h30, 13h30, 17h30 (Paris)
        self.sync_one(
            http,
            api_key,
            "iboo",
            PrimBucket::Iboo,
            &iboo_url,
            &[(8, 30), (13, 30), (17, 30)],
            &self.iboo,
        )
        .await;

        // ICAR: 1x/jour à 04h15 (Paris)
        self.sync_one(
            http,
            api_key,
            "icar",
            PrimBucket::Icar,
            &icar_url,
            &[(4, 15)],
            &self.icar,
        )
        .await;

        // ILICO: 1x/jour à 04h00 (Paris)
        self.sync_one(
            http,
            api_key,
            "ilico",
            PrimBucket::Ilico,
            &ilico_url,
            &[(4, 0)],
            &self.ilico,
        )
        .await;
    }

    pub fn status_snapshot(&self) -> Value {
        let format_entry = |name: &str, lock: &Mutex<RefSyncStatus>| -> Value {
            let st = lock.lock().unwrap_or_else(|e| e.into_inner());
            let file_exists = self.cache_dir.join(format!("{}.json", name)).exists();
            json!({
                "lastSlotKey": st.last_slot_key,
                "lastSyncMs": st.last_sync_ms,
                "lastBytes": st.last_bytes,
                "lastError": st.last_error,
                "cachedOnDisk": file_exists,
            })
        };

        json!({
            "cacheDir": self.cache_dir.display().to_string(),
            "iboo": format_entry("iboo", &self.iboo),
            "icar": format_entry("icar", &self.icar),
            "ilico": format_entry("ilico", &self.ilico),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;

    #[test]
    fn test_due_slot_key_paris_schedule() {
        let iboo_slots = [(8, 30), (13, 30), (17, 30)];

        let dt_0800 = Paris.with_ymd_and_hms(2026, 5, 10, 8, 0, 0).unwrap();
        assert_eq!(due_slot_key(dt_0800, &iboo_slots), None);

        let dt_0830 = Paris.with_ymd_and_hms(2026, 5, 10, 8, 30, 0).unwrap();
        assert_eq!(
            due_slot_key(dt_0830, &iboo_slots),
            Some("2026-05-10T08:30".to_string())
        );

        let dt_1400 = Paris.with_ymd_and_hms(2026, 5, 10, 14, 0, 0).unwrap();
        assert_eq!(
            due_slot_key(dt_1400, &iboo_slots),
            Some("2026-05-10T13:30".to_string())
        );

        let dt_2000 = Paris.with_ymd_and_hms(2026, 5, 10, 20, 0, 0).unwrap();
        assert_eq!(
            due_slot_key(dt_2000, &iboo_slots),
            Some("2026-05-10T17:30".to_string())
        );
    }

    #[tokio::test]
    async fn test_atomic_write_and_status_snapshot() {
        let dir = std::env::temp_dir().join(format!("flow_ref_test_{}", now_ms()));
        let state = ReferentialsState::new(dir.clone());
        let target = dir.join("ilico.json");
        atomic_write_file(&target, b"{\"ok\":true}").await.unwrap();
        assert!(target.exists());
        assert!(!dir.join("ilico.json.tmp").exists());

        let snap = state.status_snapshot();
        assert_eq!(snap["ilico"]["cachedOnDisk"], true);
        assert_eq!(snap["iboo"]["cachedOnDisk"], false);

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }
}
