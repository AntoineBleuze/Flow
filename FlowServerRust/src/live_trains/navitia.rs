use crate::live_trains::model::TrainSource;
use crate::{now_ms, AppState};
use std::sync::Arc;

/// Le polling Navitia en tâche de fond est désactivé (budget Navitia réservé aux itinéraires).
/// Cette fonction n'effectue aucun appel HTTP et purge uniquement d'éventuels trains `TrainSource::Navitia` obsolètes.
pub async fn refresh_navitia_live_trains(state: Arc<AppState>) {
    let now = now_ms();
    let delta = {
        let mut reg = state.live_trains.write().await;
        if !reg
            .trains
            .values()
            .any(|rec| rec.source == TrainSource::Navitia)
        {
            return;
        }
        reg.reconcile_source(TrainSource::Navitia, Vec::new(), now)
    };
    if !delta.is_empty() {
        let _ = state.live_trains_tx.send(delta.to_ws_payload());
    }
}
