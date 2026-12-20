use crate::disruptions::DisruptionOverlay;
use crate::live_trains::model::{DataSource, DeltaOp, LiveStop, LiveTrainRecord, LiveTrainsDelta, TrainSource};
use crate::live_trains::validator::{
    compact_window_stops, compute_schedule_bounds, compute_train_fingerprint, hhmmss_to_secs,
    merge_past_and_future_stops, paris_secs_from_epoch_ms, secs_to_hhmmss,
};
use crate::topology::{normalize_stop_name, IdfTopology};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet, VecDeque};

pub const MAX_STALE_MS: u64 = 600_000; // 10 min (évite les trous entre cycles)
const MAX_REMOVED_HISTORY: usize = 2000;
const RECENTLY_EXPIRED_TTL_MS: u64 = 600_000;

pub struct LiveTrainsRegistry {
    pub epoch: String,
    pub version: u64,
    pub min_delta_version: u64,
    pub trains: HashMap<String, LiveTrainRecord>,
    pub removed_history: VecDeque<(u64, String)>,
    pub recently_expired: HashMap<String, u64>,
}

impl LiveTrainsRegistry {
    pub fn new(now_epoch_ms: u64) -> Self {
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

    pub fn active_count(&self, now_epoch_ms: u64) -> usize {
        self.trains
            .values()
            .filter(|rec| {
                now_epoch_ms < rec.expires_at_ms
                    && now_epoch_ms.saturating_sub(rec.last_seen_ms) <= MAX_STALE_MS
            })
            .count()
    }

    pub fn active_records(&self, now_epoch_ms: u64) -> Vec<LiveTrainRecord> {
        self.trains
            .values()
            .filter(|rec| {
                now_epoch_ms < rec.expires_at_ms
                    && now_epoch_ms.saturating_sub(rec.last_seen_ms) <= MAX_STALE_MS
            })
            .cloned()
            .collect()
    }

    pub fn prune_expired(&mut self, now_epoch_ms: u64) -> Option<LiveTrainsDelta> {
        self.recently_expired
            .retain(|_, ts| now_epoch_ms.saturating_sub(*ts) <= RECENTLY_EXPIRED_TTL_MS);

        let expired_ids: Vec<(String, String)> = self
            .trains
            .iter()
            .filter(|(_, rec)| {
                now_epoch_ms >= rec.expires_at_ms
                    || now_epoch_ms.saturating_sub(rec.last_seen_ms) > MAX_STALE_MS
            })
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

    fn spans_blocked_segment(
        existing: &LiveTrainRecord,
        incoming: &LiveTrainRecord,
        topo: &IdfTopology,
        overlay: &DisruptionOverlay,
    ) -> bool {
        let existing_indices: Vec<usize> = existing
            .stops
            .iter()
            .filter_map(|s| topo.stop_index_on_line(&existing.line_code, &s.id, &s.name))
            .collect();
        let incoming_indices: Vec<usize> = incoming
            .stops
            .iter()
            .filter_map(|s| topo.stop_index_on_line(&incoming.line_code, &s.id, &s.name))
            .collect();

        let (Some(&e_min), Some(&e_max)) = (existing_indices.iter().min(), existing_indices.iter().max()) else {
            return false;
        };
        let (Some(&i_min), Some(&i_max)) = (incoming_indices.iter().min(), incoming_indices.iter().max()) else {
            return false;
        };

        if e_max < i_min && overlay.crosses_blocked_segment(&incoming.line_code, e_max, i_min) {
            return true;
        }
        if i_max < e_min && overlay.crosses_blocked_segment(&incoming.line_code, i_max, e_min) {
            return true;
        }
        // Vérifier également entre les ancres extrêmes si l'un déborde de l'autre côté d'une coupure
        if overlay.crosses_blocked_segment(&incoming.line_code, e_min, i_max)
            || overlay.crosses_blocked_segment(&incoming.line_code, i_min, e_max)
        {
            return true;
        }
        false
    }

    pub fn upsert_train(
        &mut self,
        rec: LiveTrainRecord,
        now_epoch_ms: u64,
    ) -> Option<DeltaOp> {
        self.upsert_train_inner(rec, now_epoch_ms, None)
    }

    pub fn upsert_train_with_overlay(
        &mut self,
        rec: LiveTrainRecord,
        now_epoch_ms: u64,
        topo: &IdfTopology,
        overlay: &DisruptionOverlay,
    ) -> Option<DeltaOp> {
        self.upsert_train_inner(rec, now_epoch_ms, Some((topo, overlay)))
    }

    fn upsert_train_inner(
        &mut self,
        mut rec: LiveTrainRecord,
        now_epoch_ms: u64,
        overlay_ctx: Option<(&IdfTopology, &DisruptionOverlay)>,
    ) -> Option<DeltaOp> {
        if now_epoch_ms >= rec.expires_at_ms {
            return None;
        }
        if let Some(&expired_ts) = self.recently_expired.get(&rec.vehicle_journey_id) {
            if now_epoch_ms.saturating_sub(expired_ts) <= RECENTLY_EXPIRED_TTL_MS {
                return None;
            }
        }

        if let Some(existing) = self.trains.get_mut(&rec.id) {
            if let Some((topo, overlay)) = overlay_ctx {
                if Self::spans_blocked_segment(existing, &rec, topo, overlay) {
                    return None;
                }
            }

            // Préserver les horaires théoriques d'origine par correspondance stop_id ou nom normalisé (JAMAIS par index)
            for new_stop in rec.stops.iter_mut() {
                let new_norm = normalize_stop_name(&new_stop.name);
                if let Some(old_stop) = existing.stops.iter().find(|old| {
                    (!new_stop.id.is_empty() && old.id == new_stop.id)
                        || normalize_stop_name(&old.name) == new_norm
                }) {
                    if new_stop.base_arrival_time.is_none() {
                        new_stop.base_arrival_time = old_stop.base_arrival_time.clone();
                    }
                    if new_stop.base_departure_time.is_none() {
                        new_stop.base_departure_time = old_stop.base_departure_time.clone();
                    }
                }
            }
            // Conserver le dernier arrêt déjà dépassé pour garder l'ancre d'interpolation, puis compacter à <= 5 arrêts en RAM
            let merged = merge_past_and_future_stops(&existing.stops, std::mem::take(&mut rec.stops));
            rec.stops = compact_window_stops(&merged, now_epoch_ms);
            rec.fingerprint = compute_train_fingerprint(rec.mission_code.as_deref(), &rec.stops);

            let meta_changed = rec.data_source != existing.data_source
                || rec.skipped_stops != existing.skipped_stops
                || rec.interrupted_segments != existing.interrupted_segments;

            if rec.fingerprint != existing.fingerprint
                || rec.expires_at_ms != existing.expires_at_ms
                || meta_changed
            {
                self.version += 1;
                rec.created_version = existing.created_version;
                rec.updated_version = self.version;
                let json_val = rec.to_client_json();
                *existing = rec;
                Some(DeltaOp::Updated(json_val))
            } else {
                existing.last_seen_ms = rec.last_seen_ms;
                existing.last_live_update = rec.last_live_update;
                None
            }
        } else {
            self.version += 1;
            rec.created_version = self.version;
            rec.updated_version = self.version;
            let json_val = rec.to_client_json();
            self.trains.insert(rec.id.clone(), rec);
            Some(DeltaOp::Added(json_val))
        }
    }

    /// Réconciliation autoritaire : applique un snapshot complet pour une source donnée,
    /// puis supprime immédiatement tout train de cette source absent du nouveau snapshot.
    pub fn reconcile_source(
        &mut self,
        source: TrainSource,
        fresh_trains: Vec<LiveTrainRecord>,
        now_epoch_ms: u64,
    ) -> LiveTrainsDelta {
        self.reconcile_source_inner(source, fresh_trains, now_epoch_ms, None)
    }

    pub fn reconcile_source_with_overlay(
        &mut self,
        source: TrainSource,
        fresh_trains: Vec<LiveTrainRecord>,
        now_epoch_ms: u64,
        topo: &IdfTopology,
        overlay: &DisruptionOverlay,
    ) -> LiveTrainsDelta {
        self.reconcile_source_inner(source, fresh_trains, now_epoch_ms, Some((topo, overlay)))
    }

    fn reconcile_source_inner(
        &mut self,
        source: TrainSource,
        fresh_trains: Vec<LiveTrainRecord>,
        now_epoch_ms: u64,
        overlay_ctx: Option<(&IdfTopology, &DisruptionOverlay)>,
    ) -> LiveTrainsDelta {
        let base_version = self.version;
        let mut added = Vec::new();
        let mut updated = Vec::new();
        let mut removed = Vec::new();

        if let Some(prune_delta) = self.prune_expired(now_epoch_ms) {
            removed.extend(prune_delta.removed);
        }

        let mut seen_ids = HashSet::with_capacity(fresh_trains.len());
        for mut rec in fresh_trains {
            if source == TrainSource::Theoretical
                && self.has_matching_realtime_train(&rec, now_epoch_ms)
            {
                continue;
            }
            if source == TrainSource::SiriGlobal {
                if let Some(theo) = self.find_and_remove_matching_theoretical(&rec, now_epoch_ms, &mut removed) {
                    // Préserver les horaires théoriques de référence sur les arrêts communs
                    for st in rec.stops.iter_mut() {
                        let st_norm = normalize_stop_name(&st.name);
                        if let Some(t_st) = theo.stops.iter().find(|ts| normalize_stop_name(&ts.name) == st_norm) {
                            if st.base_arrival_time.is_none() {
                                st.base_arrival_time = t_st.base_arrival_time.clone();
                            }
                            if st.base_departure_time.is_none() {
                                st.base_departure_time = t_st.base_departure_time.clone();
                            }
                        }
                    }
                    rec.fingerprint = compute_train_fingerprint(rec.mission_code.as_deref(), &rec.stops);
                }
            }
            seen_ids.insert(rec.id.clone());
            match self.upsert_train_inner(rec, now_epoch_ms, overlay_ctx) {
                Some(DeltaOp::Added(v)) => added.push(v),
                Some(DeltaOp::Updated(v)) => updated.push(v),
                None => {}
            }
        }

        let vanished: Vec<String> = self
            .trains
            .iter()
            .filter(|(id, rec)| {
                if source == TrainSource::Theoretical {
                    let is_closed = overlay_ctx
                        .map(|(_, ov)| ov.is_line_closed(&rec.line_code))
                        .unwrap_or(false);
                    if is_closed && rec.source == TrainSource::Theoretical {
                        return true;
                    }
                    // Ne pas supprimer un train théorique déjà calibré en temps réel
                    rec.source == TrainSource::Theoretical
                        && rec.data_source == DataSource::TheoreticalOnly
                        && !seen_ids.contains(*id)
                } else {
                    rec.source == source && !seen_ids.contains(*id)
                }
            })
            .map(|(id, _)| id.clone())
            .collect();

        if !vanished.is_empty() {
            self.version += 1;
            let new_ver = self.version;
            for id in vanished {
                self.trains.remove(&id);
                // Ne pas bloquer dans recently_expired : un train disparu d'un cycle SIRI peut revenir au cycle suivant
                self.push_removed_history(new_ver, id.clone());
                removed.push(id);
            }
        }

        LiveTrainsDelta {
            epoch: self.epoch.clone(),
            base_version,
            version: self.version,
            updated_at: now_epoch_ms,
            added,
            updated,
            removed,
        }
    }

    fn stop_time_secs_with_midnight(st: &LiveStop, eval_now_s: i32) -> Option<i32> {
        let raw = st
            .departure_time
            .as_deref()
            .or(st.arrival_time.as_deref())
            .and_then(hhmmss_to_secs)?;
        if eval_now_s >= 86_400 && raw < 6 * 3600 {
            Some(raw + 86_400)
        } else {
            Some(raw)
        }
    }

    fn eval_now_secs(now_epoch_ms: u64) -> i32 {
        let s = paris_secs_from_epoch_ms(now_epoch_ms);
        if s < 4 * 3600 { s + 86_400 } else { s }
    }

    fn has_matching_realtime_train(&self, theo: &LiveTrainRecord, now_epoch_ms: u64) -> bool {
        let eval_now = Self::eval_now_secs(now_epoch_ms);
        let theo_line = theo.line_code.to_uppercase();
        let theo_term = normalize_stop_name(&theo.terminus_name);
        let Some(theo_ref_stop) = theo.stops.first() else {
            return false;
        };
        let theo_ref_norm = normalize_stop_name(&theo_ref_stop.name);
        let Some(theo_ref_s) = Self::stop_time_secs_with_midnight(theo_ref_stop, eval_now) else {
            return false;
        };

        self.trains.values().any(|rt| {
            if rt.source == TrainSource::Theoretical && rt.data_source == DataSource::TheoreticalOnly {
                return false;
            }
            if rt.line_code.to_uppercase() != theo_line {
                return false;
            }
            let rt_term = normalize_stop_name(&rt.terminus_name);
            if !rt_term.is_empty() && !theo_term.is_empty() && rt_term != theo_term {
                return false;
            }
            if let Some(rt_stop) = rt.stops.iter().find(|s| normalize_stop_name(&s.name) == theo_ref_norm) {
                if let Some(rt_s) = Self::stop_time_secs_with_midnight(rt_stop, eval_now) {
                    return (rt_s - theo_ref_s).abs() <= 360;
                }
            }
            false
        })
    }

    fn find_and_remove_matching_theoretical(
        &mut self,
        rt: &LiveTrainRecord,
        now_epoch_ms: u64,
        removed_out: &mut Vec<String>,
    ) -> Option<LiveTrainRecord> {
        let eval_now = Self::eval_now_secs(now_epoch_ms);
        let rt_line = rt.line_code.to_uppercase();
        let rt_term = normalize_stop_name(&rt.terminus_name);
        let ref_stop = rt.stops.first()?;
        let ref_norm = normalize_stop_name(&ref_stop.name);
        let rt_s = Self::stop_time_secs_with_midnight(ref_stop, eval_now)?;

        let best_id = self
            .trains
            .iter()
            .filter(|(_, t)| {
                t.source == TrainSource::Theoretical
                    && t.line_code.to_uppercase() == rt_line
                    && (rt_term.is_empty() || normalize_stop_name(&t.terminus_name) == rt_term)
            })
            .filter_map(|(id, t)| {
                let ts = t
                    .stops
                    .iter()
                    .find(|s| normalize_stop_name(&s.name) == ref_norm)
                    .and_then(|s| Self::stop_time_secs_with_midnight(s, eval_now))?;
                let diff = (rt_s - ts).abs();
                (diff <= 360).then_some((id.clone(), diff))
            })
            .min_by_key(|(_, d)| *d)
            .map(|(id, _)| id)?;

        let removed_rec = self.trains.remove(&best_id)?;
        self.version += 1;
        let ver = self.version;
        self.push_removed_history(ver, best_id.clone());
        removed_out.push(best_id);
        Some(removed_rec)
    }

    /// Calibre un train théorique (ou déjà calibré) à partir d'un passage SIRI StopMonitoring :
    /// décale ses horaires de `delay_s = rt_secs - base_s` en conservant `base_*`.
    pub fn calibrate_theoretical_train_from_stop(
        &mut self,
        line_code: &str,
        dest_name: &str,
        obs_stop_name: &str,
        rt_secs: i32,
        now_epoch_ms: u64,
    ) -> Option<(String, i32, Value)> {
        let eval_now = Self::eval_now_secs(now_epoch_ms);
        let line_up = line_code.trim().to_uppercase();
        let dest_norm = normalize_stop_name(dest_name);
        let obs_norm = normalize_stop_name(obs_stop_name);
        if line_up.is_empty() || obs_norm.is_empty() {
            return None;
        }

        let best = self
            .trains
            .iter()
            .filter(|(_, t)| {
                t.source == TrainSource::Theoretical
                    && t.line_code.to_uppercase() == line_up
                    && (dest_norm.is_empty() || normalize_stop_name(&t.terminus_name) == dest_norm)
            })
            .filter_map(|(id, t)| {
                let st = t.stops.iter().find(|s| normalize_stop_name(&s.name) == obs_norm)?;
                let base_s = st
                    .base_departure_time
                    .as_deref()
                    .or(st.base_arrival_time.as_deref())
                    .or(st.departure_time.as_deref())
                    .and_then(hhmmss_to_secs)?;
                let base_adj = if eval_now >= 86_400 && base_s < 6 * 3600 {
                    base_s + 86_400
                } else {
                    base_s
                };
                let diff = (rt_secs - base_adj).abs();
                (diff <= 360).then_some((id.clone(), rt_secs - base_adj, diff))
            })
            .min_by_key(|(_, _, diff)| *diff)?;

        let (train_id, delay_s, _) = best;
        self.version += 1;
        let new_ver = self.version;
        let rec = self.trains.get_mut(&train_id)?;

        for st in rec.stops.iter_mut() {
            if let Some(base_arr) = st.base_arrival_time.as_deref().and_then(hhmmss_to_secs) {
                st.arrival_time = Some(secs_to_hhmmss(base_arr + delay_s));
            }
            if let Some(base_dep) = st.base_departure_time.as_deref().and_then(hhmmss_to_secs) {
                st.departure_time = Some(secs_to_hhmmss(base_dep + delay_s));
            }
        }
        if let Some(bounds) = compute_schedule_bounds(&rec.stops, now_epoch_ms) {
            rec.departure_time = bounds.departure_time;
            rec.arrival_time = bounds.arrival_time;
            rec.theoretical_arrival_time = bounds.theoretical_arrival_time;
            rec.expires_at_ms = bounds.expires_at_ms;
        }
        rec.data_source = DataSource::InterpolatedFromLive;
        rec.last_live_update = Some(now_epoch_ms);
        rec.last_seen_ms = now_epoch_ms;
        rec.updated_version = new_ver;
        rec.fingerprint = compute_train_fingerprint(rec.mission_code.as_deref(), &rec.stops);

        Some((rec.vehicle_journey_id.clone(), delay_s, rec.to_client_json()))
    }

    pub fn build_response(&self, since: Option<u64>, epoch: Option<&str>, now_epoch_ms: u64) -> Value {
        if let (Some(s), Some(req_epoch)) = (since, epoch) {
            if req_epoch == self.epoch && s >= self.min_delta_version && s <= self.version {
                let added: Vec<Value> = self
                    .trains
                    .values()
                    .filter(|rec| {
                        now_epoch_ms < rec.expires_at_ms
                            && now_epoch_ms.saturating_sub(rec.last_seen_ms) <= MAX_STALE_MS
                            && rec.created_version > s
                    })
                    .map(|rec| rec.to_client_json())
                    .collect();
                let updated: Vec<Value> = self
                    .trains
                    .values()
                    .filter(|rec| {
                        now_epoch_ms < rec.expires_at_ms
                            && now_epoch_ms.saturating_sub(rec.last_seen_ms) <= MAX_STALE_MS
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
            .filter(|rec| {
                now_epoch_ms < rec.expires_at_ms
                    && now_epoch_ms.saturating_sub(rec.last_seen_ms) <= MAX_STALE_MS
            })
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::live_trains::model::{DataSource, LiveStop};

    fn make_rec(source: TrainSource, id: &str, expires_at_ms: u64, arr: &str, now_ms: u64) -> LiveTrainRecord {
        let stops = vec![LiveStop {
            id: format!("{}_s1", id),
            stop_area_id: None,
            name: "Châtelet".to_string(),
            lat: Some(48.8584),
            lon: Some(2.3470),
            arrival_time: Some(arr.to_string()),
            departure_time: Some(arr.to_string()),
            base_arrival_time: None,
            base_departure_time: None,
            skipped_stop: false,
            deleted_stop: false,
        }];
        let fp = compute_train_fingerprint(None, &stops);
        LiveTrainRecord {
            source,
            id: id.to_string(),
            vehicle_journey_id: id.trim_start_matches("live_").to_string(),
            line_code: "1".to_string(),
            transport_type: "metro".to_string(),
            color_hex: "FFBE00".to_string(),
            mission_code: None,
            origin_name: "Châtelet".to_string(),
            terminus_name: "La Défense".to_string(),
            departure_time: Some(arr.to_string()),
            arrival_time: Some(arr.to_string()),
            theoretical_arrival_time: Some(arr.to_string()),
            expires_at_ms,
            stops,
            created_version: 0,
            updated_version: 0,
            fingerprint: fp,
            last_seen_ms: now_ms,
            data_source: DataSource::LiveSiri,
            last_live_update: Some(now_ms),
            skipped_stops: Vec::new(),
            interrupted_segments: Vec::new(),
        }
    }

    #[test]
    fn test_reconcile_source_removes_vanished_without_touching_other_source() {
        let t0 = 1_796_727_600_000;
        let mut reg = LiveTrainsRegistry::new(t0);

        let siri1 = make_rec(TrainSource::SiriGlobal, "live_s1", t0 + 600_000, "120500", t0);
        let siri2 = make_rec(TrainSource::SiriGlobal, "live_s2", t0 + 600_000, "120600", t0);
        let nav1 = make_rec(TrainSource::Navitia, "live_n1", t0 + 600_000, "120700", t0);

        reg.upsert_train(nav1, t0);
        let d1 = reg.reconcile_source(TrainSource::SiriGlobal, vec![siri1.clone(), siri2], t0);
        assert_eq!(d1.added.len(), 2);
        assert_eq!(reg.active_count(t0), 3);

        // Snapshot suivant SIRI sans live_s2 : live_s2 doit passer dans removed, live_n1 reste intact
        let t1 = t0 + 60_000;
        let d2 = reg.reconcile_source(TrainSource::SiriGlobal, vec![make_rec(TrainSource::SiriGlobal, "live_s1", t0 + 600_000, "120500", t1)], t1);
        assert_eq!(d2.removed, vec!["live_s2".to_string()]);
        assert_eq!(reg.active_count(t1), 2);
        assert!(reg.trains.contains_key("live_n1"));
    }

    #[test]
    fn test_5min_staleness_eviction_in_full_delta_and_prune() {
        let t0 = 1_796_727_600_000;
        let mut reg = LiveTrainsRegistry::new(t0);
        reg.upsert_train(make_rec(TrainSource::SiriGlobal, "live_stale", t0 + 3_600_000, "123000", t0), t0);

        let after_6min = t0 + 360_000;
        let full = reg.build_response(None, None, after_6min);
        assert_eq!(full["trains"].as_array().unwrap().len(), 0);

        let pruned = reg.prune_expired(after_6min).expect("stale train must be pruned");
        assert_eq!(pruned.removed, vec!["live_stale".to_string()]);
    }

    #[test]
    fn test_upsert_blocks_resurrection_and_prune_cleans_recently_expired_even_when_empty() {
        let t0 = 1_796_727_600_000;
        let mut reg = LiveTrainsRegistry::new(t0);
        let rec = make_rec(TrainSource::SiriGlobal, "live_ghost", t0 + 60_000, "120500", t0);
        reg.upsert_train(rec.clone(), t0);

        // Expire à t0 + 60_000
        let t_exp = t0 + 60_000;
        let pruned = reg.prune_expired(t_exp).unwrap();
        assert_eq!(pruned.removed, vec!["live_ghost".to_string()]);

        // Tentative de résurrection juste après : doit être bloquée
        let resurrect = make_rec(TrainSource::SiriGlobal, "live_ghost", t0 + 300_000, "120600", t_exp + 5_000);
        assert!(reg.upsert_train(resurrect, t_exp + 5_000).is_none());

        // Après expiration de RECENTLY_EXPIRED_TTL_MS, prune_expired nettoie même si aucun train actif n'expire
        let t_after_ttl = t_exp + RECENTLY_EXPIRED_TTL_MS + 1_000;
        assert!(reg.prune_expired(t_after_ttl).is_none());
        assert!(reg.recently_expired.is_empty());
    }

    #[test]
    fn test_upsert_preserves_base_times_by_stop_name_not_index() {
        let t0 = 1_796_727_600_000;
        let mut reg = LiveTrainsRegistry::new(t0);

        let mut rec1 = make_rec(TrainSource::SiriGlobal, "live_base", t0 + 600_000, "120000", t0);
        rec1.stops = vec![
            LiveStop {
                id: "s1".to_string(),
                stop_area_id: None,
                name: "Gare du Nord".to_string(),
                lat: Some(48.88),
                lon: Some(2.35),
                arrival_time: Some("120000".to_string()),
                departure_time: Some("120000".to_string()),
                base_arrival_time: Some("120000".to_string()),
                base_departure_time: Some("120000".to_string()),
                skipped_stop: false,
                deleted_stop: false,
            },
            LiveStop {
                id: "s2".to_string(),
                stop_area_id: None,
                name: "Châtelet".to_string(),
                lat: Some(48.86),
                lon: Some(2.34),
                arrival_time: Some("120500".to_string()),
                departure_time: Some("120500".to_string()),
                base_arrival_time: Some("120400".to_string()),
                base_departure_time: Some("120400".to_string()),
                skipped_stop: false,
                deleted_stop: false,
            },
        ];
        reg.upsert_train(rec1, t0);

        // Nouveau snapshot : Gare du Nord est passé, Châtelet est maintenant à l'index 0 sans base_*
        let mut rec2 = make_rec(TrainSource::SiriGlobal, "live_base", t0 + 600_000, "120530", t0 + 30_000);
        rec2.stops = vec![LiveStop {
            id: "".to_string(),
            stop_area_id: None,
            name: "Châtelet".to_string(),
            lat: Some(48.86),
            lon: Some(2.34),
            arrival_time: Some("120530".to_string()),
            departure_time: Some("120530".to_string()),
            base_arrival_time: None,
            base_departure_time: None,
            skipped_stop: false,
            deleted_stop: false,
        }];
        reg.upsert_train(rec2, t0 + 30_000);

        let stored = reg.trains.get("live_base").unwrap();
        let chatelet = stored.stops.iter().find(|s| s.name == "Châtelet").unwrap();
        assert_eq!(chatelet.base_arrival_time.as_deref(), Some("120400"));
    }

    #[test]
    fn test_upsert_with_overlay_forbids_merge_across_blocked_segment() {
        let topo = crate::topology::idf_topology();
        if !topo.is_omnibus_line("4", "metro") {
            return;
        }
        let idx_chatelet = topo.stop_index_on_line("4", "", "Châtelet");
        let idx_montparnasse = topo.stop_index_on_line("4", "", "Montparnasse-Bienvenüe");
        let (Some(a), Some(b)) = (idx_chatelet, idx_montparnasse) else {
            return;
        };

        let mut overlay = DisruptionOverlay::default();
        overlay.lines.insert(
            "4".to_string(),
            crate::disruptions::LineDisruptionState {
                line_code: "4".to_string(),
                blocked_segments: vec![crate::disruptions::BlockedSegment {
                    from_stop_norm: "chatelet".to_string(),
                    to_stop_norm: "montparnasse bienvenue".to_string(),
                    from_idx: Some(a),
                    to_idx: Some(b),
                    reason: "Coupure".to_string(),
                }],
                ..Default::default()
            },
        );

        let t0 = 1_796_727_600_000;
        let mut reg = LiveTrainsRegistry::new(t0);
        let mut rec_north = make_rec(TrainSource::SiriGlobal, "live_m4_split", t0 + 600_000, "120000", t0);
        rec_north.line_code = "4".to_string();
        rec_north.stops[0].name = "Gare du Nord".to_string();
        assert!(reg.upsert_train_with_overlay(rec_north, t0, topo, &overlay).is_some());

        let mut rec_south = make_rec(TrainSource::SiriGlobal, "live_m4_split", t0 + 600_000, "122000", t0 + 30_000);
        rec_south.line_code = "4".to_string();
        rec_south.stops[0].name = "Alésia".to_string();
        assert!(reg.upsert_train_with_overlay(rec_south, t0 + 30_000, topo, &overlay).is_none());
    }

    #[test]
    fn test_siri_global_replaces_theoretical_twin_and_unitary_calibrates_it() {
        let t0 = 1_796_727_600_000u64; // 12:00:00 Paris
        let mut reg = LiveTrainsRegistry::new(t0);

        let mut theo1 = make_rec(TrainSource::Theoretical, "theo_101", t0 + 900_000, "120500", t0);
        theo1.data_source = DataSource::TheoreticalOnly;
        theo1.stops[0].base_arrival_time = Some("120500".to_string());
        theo1.stops[0].base_departure_time = Some("120500".to_string());

        let mut theo2 = make_rec(TrainSource::Theoretical, "theo_102", t0 + 900_000, "121000", t0);
        theo2.data_source = DataSource::TheoreticalOnly;
        theo2.stops[0].base_arrival_time = Some("121000".to_string());
        theo2.stops[0].base_departure_time = Some("121000".to_string());

        reg.reconcile_source(TrainSource::Theoretical, vec![theo1, theo2], t0);
        assert_eq!(reg.active_count(t0), 2);

        // SIRI Global arrive pour theo_101 avec 2 min de retard -> doit remplacer theo_101 sans doublon
        let siri1 = make_rec(TrainSource::SiriGlobal, "live_siri_101", t0 + 900_000, "120700", t0);
        let d_siri = reg.reconcile_source(TrainSource::SiriGlobal, vec![siri1], t0);
        assert!(d_siri.removed.contains(&"theo_101".to_string()));
        assert!(!reg.trains.contains_key("theo_101"));
        assert!(reg.trains.contains_key("live_siri_101"));

        // SIRI Unitary calibre theo_102 avec +90s de retard (12:11:30 au lieu de 12:10:00)
        let cal = reg.calibrate_theoretical_train_from_stop(
            "1",
            "La Défense",
            "Châtelet",
            12 * 3600 + 11 * 60 + 30,
            t0,
        );
        let (_, delay_s, _) = cal.expect("theo_102 calibrated");
        assert_eq!(delay_s, 90);
        let t2 = reg.trains.get("theo_102").unwrap();
        assert_eq!(t2.data_source, DataSource::InterpolatedFromLive);
        assert_eq!(t2.stops[0].departure_time.as_deref(), Some("121130"));
        assert_eq!(t2.stops[0].base_departure_time.as_deref(), Some("121000"));
    }
}
