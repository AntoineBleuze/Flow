use serde::Serialize;
use serde_json::{json, Value};
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::Mutex;

const MS_PER_DAY: u64 = 86_400_000;

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum PrimBucket {
    SiriUnitary,    // 1_000_000/j, local_limit=800_000, reserve=50_000
    InfoTraficV2,   //    30_000/j, local_limit= 25_000, reserve= 1_500
    NavitiaGeneric, //    20_000/j, local_limit= 16_500, reserve= 1_000 (ITINERARY ONLY)
    SiriGlobal,     //     1_500/j, local_limit=  1_320, reserve=    80
    SiriLine,       //     1_500/j, local_limit=  1_250, reserve=   100
    Iboo,           //        10/j, local_limit=      8, reserve=     1
    Icar,           //       100/j, local_limit=     80, reserve=     5
    Ilico,          //        10/j, local_limit=      8, reserve=     1
    SiriGeneralMessage, // 20_000/j, local_limit= 16_000, reserve= 1_000
}

impl PrimBucket {
    pub const fn label(self) -> &'static str {
        match self {
            Self::SiriUnitary => "SIRI Unitary",
            Self::InfoTraficV2 => "Info Trafic V2",
            Self::NavitiaGeneric => "Navitia Generic",
            Self::SiriGlobal => "SIRI Global",
            Self::SiriLine => "SIRI Line",
            Self::Iboo => "IBOO",
            Self::Icar => "ICAR",
            Self::Ilico => "ILICO",
            Self::SiriGeneralMessage => "SIRI GeneralMessage",
        }
    }

    pub const fn prim_ceiling(self) -> u64 {
        match self {
            Self::SiriUnitary => 1_000_000,
            Self::InfoTraficV2 => 30_000,
            Self::NavitiaGeneric => 20_000,
            Self::SiriGlobal => 1_500,
            Self::SiriLine => 1_500,
            Self::Iboo => 10,
            Self::Icar => 100,
            Self::Ilico => 10,
            Self::SiriGeneralMessage => 20_000,
        }
    }

    pub const fn local_limit(self) -> u64 {
        match self {
            Self::SiriUnitary => 800_000,
            Self::InfoTraficV2 => 25_000,
            Self::NavitiaGeneric => 16_500,
            Self::SiriGlobal => 1_320,
            Self::SiriLine => 1_250,
            Self::Iboo => 8,
            Self::Icar => 80,
            Self::Ilico => 8,
            Self::SiriGeneralMessage => 16_000,
        }
    }

    pub const fn reserve_margin(self) -> u64 {
        match self {
            Self::SiriUnitary => 50_000,
            Self::InfoTraficV2 => 1_500,
            Self::NavitiaGeneric => 1_000,
            Self::SiriGlobal => 80,
            Self::SiriLine => 100,
            Self::Iboo => 1,
            Self::Icar => 5,
            Self::Ilico => 1,
            Self::SiriGeneralMessage => 1_000,
        }
    }
}

pub struct QuotaBucket {
    kind: PrimBucket,
    reset_lock: Mutex<()>,
    day: AtomicU64,
    local_used: AtomicU64,
    local_limit: u64,
    reserve_margin: u64,
    remote_limit: AtomicU64,
    remote_remaining: AtomicU64,
    has_remote: AtomicU64,
    consecutive_failures: AtomicU32,
    circuit_open_until_ms: AtomicU64,
}

impl QuotaBucket {
    pub const fn new(kind: PrimBucket) -> Self {
        Self {
            kind,
            reset_lock: Mutex::new(()),
            day: AtomicU64::new(0),
            local_used: AtomicU64::new(0),
            local_limit: kind.local_limit(),
            reserve_margin: kind.reserve_margin(),
            remote_limit: AtomicU64::new(0),
            remote_remaining: AtomicU64::new(0),
            has_remote: AtomicU64::new(0),
            consecutive_failures: AtomicU32::new(0),
            circuit_open_until_ms: AtomicU64::new(0),
        }
    }

    fn maybe_reset_day(&self, now_ms: u64) {
        let today = now_ms / MS_PER_DAY;
        if self.day.load(Ordering::Acquire) == today {
            return;
        }
        let _guard = self.reset_lock.lock().unwrap_or_else(|e| e.into_inner());
        if self.day.load(Ordering::Relaxed) != today {
            self.local_used.store(0, Ordering::Release);
            self.has_remote.store(0, Ordering::Release);
            self.remote_remaining.store(0, Ordering::Release);
            self.consecutive_failures.store(0, Ordering::Release);
            self.circuit_open_until_ms.store(0, Ordering::Release);
            self.day.store(today, Ordering::Release);
        }
    }

    pub fn is_circuit_open(&self, now_ms: u64) -> bool {
        self.maybe_reset_day(now_ms);
        now_ms < self.circuit_open_until_ms.load(Ordering::Acquire)
    }

    pub fn try_acquire(&self, now_ms: u64) -> Result<(), String> {
        self.maybe_reset_day(now_ms);

        let open_until = self.circuit_open_until_ms.load(Ordering::Acquire);
        if now_ms < open_until {
            let wait_s = (open_until - now_ms + 999) / 1000;
            return Err(format!(
                "Circuit breaker {} ouvert (réessai dans {}s)",
                self.kind.label(),
                wait_s
            ));
        }

        if self.has_remote.load(Ordering::Acquire) == 1 {
            let rem = self.remote_remaining.load(Ordering::Acquire);
            if rem <= self.reserve_margin {
                return Err(format!(
                    "Quota IDFM {} proche de la limite (restant {} <= marge {})",
                    self.kind.label(),
                    rem,
                    self.reserve_margin
                ));
            }
        }

        match self.local_used.try_update(
            Ordering::AcqRel,
            Ordering::Acquire,
            |used| {
                if used < self.local_limit {
                    Some(used + 1)
                } else {
                    None
                }
            },
        ) {
            Ok(_) => Ok(()),
            Err(used) => Err(format!(
                "Quota journalier {} atteint ({}/{})",
                self.kind.label(),
                used,
                self.local_limit
            )),
        }
    }

    pub fn record_headers(&self, headers: &reqwest::header::HeaderMap, now_ms: u64) {
        self.maybe_reset_day(now_ms);
        let mut updated = false;
        if let Some(lim) = headers
            .get("x-ratelimit-limit-day")
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.trim().parse::<u64>().ok())
        {
            self.remote_limit.store(lim, Ordering::Release);
            updated = true;
        }
        if let Some(rem) = headers
            .get("x-ratelimit-remaining-day")
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.trim().parse::<u64>().ok())
        {
            self.remote_remaining.store(rem, Ordering::Release);
            updated = true;
        }
        if updated {
            self.has_remote.store(1, Ordering::Release);
        }
    }

    pub fn record_success(&self) {
        self.consecutive_failures.store(0, Ordering::Release);
        self.circuit_open_until_ms.store(0, Ordering::Release);
    }

    pub fn record_failure(&self, status_code: u16, now_ms: u64) {
        self.maybe_reset_day(now_ms);
        if status_code == 429 {
            let remote_exhausted = self.has_remote.load(Ordering::Acquire) == 1
                && self.remote_remaining.load(Ordering::Acquire) == 0;
            if remote_exhausted {
                let next_midnight_ms = ((now_ms / MS_PER_DAY) + 1) * MS_PER_DAY;
                self.circuit_open_until_ms
                    .store(next_midnight_ms, Ordering::Release);
                return;
            }
            let failures = self.consecutive_failures.fetch_add(1, Ordering::AcqRel) + 1;
            let shift = failures.saturating_sub(1).min(5);
            let backoff_ms = (5_000u64 << shift).min(300_000);
            self.circuit_open_until_ms
                .store(now_ms.saturating_add(backoff_ms), Ordering::Release);
        } else if (500..=599).contains(&status_code) || status_code == 0 {
            let failures = self.consecutive_failures.fetch_add(1, Ordering::AcqRel) + 1;
            let shift = failures.saturating_sub(1).min(5);
            let backoff_ms = (2_000u64 << shift).min(120_000);
            self.circuit_open_until_ms
                .store(now_ms.saturating_add(backoff_ms), Ordering::Release);
        }
    }

    pub fn snapshot(&self, now_ms: u64) -> Value {
        self.maybe_reset_day(now_ms);
        let has_remote = self.has_remote.load(Ordering::Acquire) == 1;
        let open_until = self.circuit_open_until_ms.load(Ordering::Acquire);
        json!({
            "label": self.kind.label(),
            "primCeiling": self.kind.prim_ceiling(),
            "localUsed": self.local_used.load(Ordering::Acquire),
            "localLimit": self.local_limit,
            "reserveMargin": self.reserve_margin,
            "remoteRemaining": if has_remote { json!(self.remote_remaining.load(Ordering::Acquire)) } else { Value::Null },
            "remoteLimit": if has_remote { json!(self.remote_limit.load(Ordering::Acquire)) } else { Value::Null },
            "circuitOpen": now_ms < open_until,
            "circuitOpenUntilMs": if open_until > 0 { json!(open_until) } else { Value::Null },
            "consecutiveFailures": self.consecutive_failures.load(Ordering::Acquire),
        })
    }
}

static BUCKET_SIRI_UNITARY: QuotaBucket = QuotaBucket::new(PrimBucket::SiriUnitary);
static BUCKET_INFO_TRAFIC_V2: QuotaBucket = QuotaBucket::new(PrimBucket::InfoTraficV2);
static BUCKET_NAVITIA_GENERIC: QuotaBucket = QuotaBucket::new(PrimBucket::NavitiaGeneric);
static BUCKET_SIRI_GLOBAL: QuotaBucket = QuotaBucket::new(PrimBucket::SiriGlobal);
static BUCKET_SIRI_LINE: QuotaBucket = QuotaBucket::new(PrimBucket::SiriLine);
static BUCKET_IBOO: QuotaBucket = QuotaBucket::new(PrimBucket::Iboo);
static BUCKET_ICAR: QuotaBucket = QuotaBucket::new(PrimBucket::Icar);
static BUCKET_ILICO: QuotaBucket = QuotaBucket::new(PrimBucket::Ilico);
static BUCKET_SIRI_GENERAL_MESSAGE: QuotaBucket = QuotaBucket::new(PrimBucket::SiriGeneralMessage);

pub fn bucket(kind: PrimBucket) -> &'static QuotaBucket {
    match kind {
        PrimBucket::SiriUnitary => &BUCKET_SIRI_UNITARY,
        PrimBucket::InfoTraficV2 => &BUCKET_INFO_TRAFIC_V2,
        PrimBucket::NavitiaGeneric => &BUCKET_NAVITIA_GENERIC,
        PrimBucket::SiriGlobal => &BUCKET_SIRI_GLOBAL,
        PrimBucket::SiriLine => &BUCKET_SIRI_LINE,
        PrimBucket::Iboo => &BUCKET_IBOO,
        PrimBucket::Icar => &BUCKET_ICAR,
        PrimBucket::Ilico => &BUCKET_ILICO,
        PrimBucket::SiriGeneralMessage => &BUCKET_SIRI_GENERAL_MESSAGE,
    }
}

pub fn all_quotas_snapshot(now_ms: u64) -> Value {
    let info_trafic_v2 = bucket(PrimBucket::InfoTraficV2).snapshot(now_ms);
    let navitia_generic = bucket(PrimBucket::NavitiaGeneric).snapshot(now_ms);
    json!({
        "siriUnitary": bucket(PrimBucket::SiriUnitary).snapshot(now_ms),
        "infoTraficV2": info_trafic_v2,
        "navitiaGeneric": navitia_generic,
        "siriGlobal": bucket(PrimBucket::SiriGlobal).snapshot(now_ms),
        "siriLine": bucket(PrimBucket::SiriLine).snapshot(now_ms),
        "iboo": bucket(PrimBucket::Iboo).snapshot(now_ms),
        "icar": bucket(PrimBucket::Icar).snapshot(now_ms),
        "ilico": bucket(PrimBucket::Ilico).snapshot(now_ms),
        "siriGeneralMessage": bucket(PrimBucket::SiriGeneralMessage).snapshot(now_ms),
        // Alias rétrocompatibles
        "navitiaTraffic": info_trafic_v2,
        "navitiaGeneral": navitia_generic,
    })
}

/// Retourne l'intervalle (en secondes) entre deux appels SIRI Global selon l'heure locale de Paris.
/// 62s entre 05h00 et 00h59, 180s la nuit entre 01h00 et 04h59 => ~1241 req/j (<85% de 1500).
pub fn siri_global_interval_secs_for_paris_hour(hour: u32) -> u64 {
    if (1..5).contains(&hour) {
        180
    } else {
        62
    }
}

/// Applique la config admin tout en garantissant le respect strict du plafond SIRI Global (1320/1500 req/j).
pub fn effective_siri_global_interval_secs(configured_secs: u64, paris_hour: u32) -> u64 {
    if (1..5).contains(&paris_hour) {
        configured_secs.max(180)
    } else {
        configured_secs.max(60)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Simulated24hBudget {
    pub siri_global: u64,
    pub siri_unitary: u64,
    pub info_trafic_v2: u64,
    pub navitia_generic_bg: u64,
    pub siri_line_bg: u64,
    pub iboo: u64,
    pub icar: u64,
    pub ilico: u64,
}

pub fn simulate_24h_budget() -> Simulated24hBudget {
    let mut day_secs = 0u64;
    let mut night_secs = 0u64;
    for h in 0..24 {
        if (1..5).contains(&h) {
            night_secs += 3600;
        } else {
            day_secs += 3600;
        }
    }
    let siri_global: u64 = (day_secs / siri_global_interval_secs_for_paris_hour(12))
        + (night_secs / siri_global_interval_secs_for_paris_hour(2));
    // 5 modes (Metro, RapidTransit, Tramway, LocalTrain, Bus) toutes les 60s
    let info_trafic_v2: u64 = 5 * (86_400 / 60);
    // ~40 stations clés toutes les 30s (ou 48 stations toutes les 36s)
    let siri_unitary: u64 = 40 * (86_400 / 30);

    Simulated24hBudget {
        siri_global,
        siri_unitary,
        info_trafic_v2,
        navitia_generic_bg: 0,
        siri_line_bg: 0,
        iboo: 3,
        icar: 1,
        ilico: 1,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use reqwest::header::{HeaderMap, HeaderValue};

    #[test]
    fn test_simulate_24h_budget_under_85_percent() {
        let sim = simulate_24h_budget();
        assert_eq!(sim.siri_global, 1241);
        assert!(sim.siri_global * 100 < PrimBucket::SiriGlobal.prim_ceiling() * 85);
        assert!(sim.siri_unitary * 100 < PrimBucket::SiriUnitary.prim_ceiling() * 85);
        assert!(sim.info_trafic_v2 * 100 < PrimBucket::InfoTraficV2.prim_ceiling() * 85);
        assert_eq!(sim.navitia_generic_bg, 0);
        assert_eq!(sim.siri_line_bg, 0);
        assert!(sim.iboo * 100 < PrimBucket::Iboo.prim_ceiling() * 85);
        assert!(sim.icar * 100 < PrimBucket::Icar.prim_ceiling() * 85);
        assert!(sim.ilico * 100 < PrimBucket::Ilico.prim_ceiling() * 85);
    }

    #[test]
    fn test_bucket_daily_reset_and_circuit_breaker() {
        let b = QuotaBucket::new(PrimBucket::Iboo); // local_limit=8, reserve=1
        let day1 = 1_700_000_000_000u64;
        for _ in 0..8 {
            assert!(b.try_acquire(day1).is_ok());
        }
        assert!(b.try_acquire(day1).is_err());

        // Reset le lendemain 00:00 UTC
        let day2 = ((day1 / MS_PER_DAY) + 1) * MS_PER_DAY + 1000;
        assert!(b.try_acquire(day2).is_ok());

        // 429 avec x-ratelimit-remaining-day == 0 -> ouvre jusqu'à minuit UTC
        let mut headers = HeaderMap::new();
        headers.insert("x-ratelimit-remaining-day", HeaderValue::from_static("0"));
        headers.insert("x-ratelimit-limit-day", HeaderValue::from_static("10"));
        b.record_headers(&headers, day2);
        b.record_failure(429, day2);
        assert!(b.is_circuit_open(day2 + 60_000));
        assert!(b.try_acquire(day2 + 60_000).is_err());

        let day3 = ((day2 / MS_PER_DAY) + 1) * MS_PER_DAY + 1000;
        assert!(!b.is_circuit_open(day3));
        assert!(b.try_acquire(day3).is_ok());
    }

    #[test]
    fn test_all_quotas_snapshot_keys() {
        let snap = all_quotas_snapshot(1_700_000_000_000);
        for key in [
            "siriUnitary",
            "infoTraficV2",
            "navitiaGeneric",
            "siriGlobal",
            "siriLine",
            "iboo",
            "icar",
            "ilico",
            "siriGeneralMessage",
            "navitiaTraffic",
            "navitiaGeneral",
        ] {
            assert!(snap.get(key).is_some(), "missing key {}", key);
        }
    }

    #[test]
    fn test_effective_siri_global_interval_enforces_safe_floor() {
        assert_eq!(effective_siri_global_interval_secs(15, 12), 60);
        assert_eq!(effective_siri_global_interval_secs(90, 12), 90);
        assert_eq!(effective_siri_global_interval_secs(60, 2), 180);
        assert_eq!(effective_siri_global_interval_secs(240, 3), 240);
    }
}
