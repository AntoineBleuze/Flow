use crate::disruptions::BlockedSegment;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum TrainSource {
    SiriGlobal,
    SiriUnitary,
    Theoretical,
    Navitia,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DataSource {
    LiveSiri,
    InterpolatedFromLive,
    TheoreticalOnly,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct LiveStop {
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stop_area_id: Option<String>,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lat: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lon: Option<f64>,
    pub arrival_time: Option<String>,
    pub departure_time: Option<String>,
    pub base_arrival_time: Option<String>,
    pub base_departure_time: Option<String>,
    pub skipped_stop: bool,
    pub deleted_stop: bool,
}

#[derive(Clone, Debug)]
pub struct ScheduleBounds {
    pub departure_time: Option<String>,
    pub arrival_time: Option<String>,
    pub theoretical_arrival_time: Option<String>,
    pub first_s: i32,
    pub eval_now_s: i32,
    pub expires_at_ms: u64,
}

#[derive(Clone, Debug)]
pub struct LiveTrainRecord {
    pub source: TrainSource,
    pub id: String,
    pub vehicle_journey_id: String,
    pub line_code: String,
    pub transport_type: String,
    pub color_hex: String,
    pub mission_code: Option<String>,
    pub origin_name: String,
    pub terminus_name: String,
    pub departure_time: Option<String>,
    pub arrival_time: Option<String>,
    pub theoretical_arrival_time: Option<String>,
    pub expires_at_ms: u64,
    pub stops: Vec<LiveStop>,
    pub created_version: u64,
    pub updated_version: u64,
    pub fingerprint: u64,
    pub last_seen_ms: u64,
    pub data_source: DataSource,
    pub last_live_update: Option<u64>,
    pub skipped_stops: Vec<String>,
    pub interrupted_segments: Vec<BlockedSegment>,
}

impl LiveTrainRecord {
    pub fn to_client_json(&self) -> Value {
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
            "data_source": self.data_source,
            "last_live_update": self.last_live_update,
            "skipped_stops": self.skipped_stops,
            "interrupted_segments": self.interrupted_segments,
        })
    }
}

pub struct LiveTrainsDelta {
    pub epoch: String,
    pub base_version: u64,
    pub version: u64,
    pub updated_at: u64,
    pub added: Vec<Value>,
    pub updated: Vec<Value>,
    pub removed: Vec<String>,
}

impl LiveTrainsDelta {
    pub fn is_empty(&self) -> bool {
        self.added.is_empty() && self.updated.is_empty() && self.removed.is_empty()
    }

    pub fn to_ws_payload(&self) -> String {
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

pub enum DeltaOp {
    Added(Value),
    Updated(Value),
}
