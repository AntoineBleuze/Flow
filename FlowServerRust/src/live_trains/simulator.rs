use crate::live_trains::model::{DataSource, LiveStop};
use crate::live_trains::validator::{
    compute_schedule_bounds, paris_secs_from_epoch_ms, secs_to_hhmmss,
};
use crate::now_ms;
use crate::topology::idf_topology;
use serde_json::{json, Value};

pub fn build_simulated_live_trains(since: Option<u64>, epoch: Option<&str>) -> Value {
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
        fallback_color: &'static str,
        mission_code: Option<&'static str>,
        direction: &'static str,
        stops: &'static [SimStopSpec],
    }

    let now = now_ms();
    let now_sec = paris_secs_from_epoch_ms(now);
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
            fallback_color: "FFBE00",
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
            fallback_color: "662483",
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
            fallback_color: "EB2132",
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
            fallback_color: "5091CB",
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
            fallback_color: "FFCC30",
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
            fallback_color: "B6CE00",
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
            fallback_color: "C04191",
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

    let topo = idf_topology();
    let trains: Vec<Value> = specs
        .iter()
        .map(|spec| {
            let origin_name = spec.stops.first().map(|s| s.name).unwrap_or(spec.direction);
            let terminus_name = spec.stops.last().map(|s| s.name).unwrap_or(spec.direction);
            let first_offset = spec.stops.first().map(|s| s.offset_secs).unwrap_or(0);
            let color_hex = topo
                .line_color_hex(spec.line_code, spec.transport_type)
                .unwrap_or(spec.fallback_color);

            let stops: Vec<LiveStop> = spec
                .stops
                .iter()
                .enumerate()
                .map(|(idx, st)| {
                    let base_secs = cycle_anchor_sec + (st.offset_secs - first_offset);
                    let rt_secs = base_secs + st.delay_secs;
                    let base_str = secs_to_hhmmss(base_secs);
                    let rt_str = secs_to_hhmmss(rt_secs);
                    let is_deleted = st.skipped && spec.id == "sim_rerb_cdg2";
                    let is_skipped = st.skipped && spec.id != "sim_rerb_cdg2";
                    let (lat, lon) = topo
                        .lookup_stop("", spec.line_code, st.name)
                        .unwrap_or((st.lat, st.lon));
                    LiveStop {
                        id: format!("{}_s{}", spec.id, idx),
                        stop_area_id: None,
                        name: st.name.to_string(),
                        lat: Some(lat),
                        lon: Some(lon),
                        arrival_time: Some(rt_str.clone()),
                        departure_time: Some(rt_str),
                        base_arrival_time: Some(base_str.clone()),
                        base_departure_time: Some(base_str),
                        skipped_stop: is_skipped,
                        deleted_stop: is_deleted,
                    }
                })
                .collect();

            let bounds = compute_schedule_bounds(&stops, now);
            let departure_time = bounds.as_ref().and_then(|b| b.departure_time.clone());
            let arrival_time = bounds.as_ref().and_then(|b| b.arrival_time.clone());
            let theoretical_arrival_time = bounds
                .as_ref()
                .and_then(|b| b.theoretical_arrival_time.clone());
            let expires_at_ms = bounds.map(|b| b.expires_at_ms).unwrap_or(now + 1_800_000);

            json!({
                "id": spec.id,
                "vehicle_journey_id": spec.id,
                "line_code": spec.line_code,
                "transport_type": spec.transport_type,
                "color_hex": color_hex,
                "mission_code": spec.mission_code,
                "origin_name": origin_name,
                "terminus_name": terminus_name,
                "departure_time": departure_time,
                "arrival_time": arrival_time,
                "theoretical_arrival_time": theoretical_arrival_time,
                "expires_at_ms": expires_at_ms,
                "stops": stops,
                "data_source": DataSource::TheoreticalOnly,
                "last_live_update": Value::Null,
                "skipped_stops": Vec::<String>::new(),
                "interrupted_segments": Vec::<Value>::new(),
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_simulator_produces_valid_trains_with_coords_and_official_colors() {
        let resp = build_simulated_live_trains(None, None);
        assert_eq!(resp["simulated"], true);
        let trains = resp["trains"].as_array().unwrap();
        assert_eq!(trains.len(), 7);
        for t in trains {
            let color = t["color_hex"].as_str().unwrap();
            assert!(!color.is_empty() && !color.starts_with('#'));
            let stops = t["stops"].as_array().unwrap();
            assert!(stops.len() >= 6);
            assert!(stops.iter().all(|s| s["lat"].is_f64() && s["lon"].is_f64()));
        }
    }
}
