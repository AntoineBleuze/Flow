//! Décodeur Protobuf wire-format léger et sans dépendance pour GTFS-Realtime.
//! Conçu pour rester très économe en RAM (contrainte Docker 512 MB).

#[derive(Debug, Clone, Default)]
pub struct FeedMessage {
    pub timestamp: Option<u64>,
    pub trip_updates: Vec<TripUpdate>,
    pub vehicle_positions: Vec<VehiclePosition>,
    pub alerts: Vec<ServiceAlert>,
}

#[derive(Debug, Clone, Default)]
pub struct VehiclePosition {
    pub entity_id: String,
    pub trip_id: String,
    pub route_id: String,
    pub latitude: Option<f64>,
    pub longitude: Option<f64>,
    pub bearing: Option<f32>,
    pub speed: Option<f32>,
    pub stop_id: Option<String>,
    pub timestamp: Option<u64>,
}

#[derive(Debug, Clone, Default)]
pub struct TripUpdate {
    pub entity_id: String,
    pub trip_id: String,
    pub route_id: String,
    pub direction_id: Option<u32>,
    pub stop_time_updates: Vec<StopTimeUpdate>,
}

#[derive(Debug, Clone, Default)]
pub struct StopTimeUpdate {
    pub stop_id: String,
    pub stop_sequence: Option<u32>,
    pub arrival_time: Option<i64>,
    pub arrival_delay: Option<i32>,
    pub departure_time: Option<i64>,
    pub departure_delay: Option<i32>,
    pub schedule_relationship: u32,
}

#[derive(Debug, Clone, Default)]
pub struct ServiceAlert {
    pub entity_id: String,
    pub route_ids: Vec<String>,
    pub stop_ids: Vec<String>,
    pub cause: u32,
    pub effect: u32,
    pub header_text: String,
    pub description_text: String,
}

struct Reader<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self { data, pos: 0 }
    }

    fn is_eof(&self) -> bool {
        self.pos >= self.data.len()
    }

    fn read_varint(&mut self) -> Option<u64> {
        let mut result: u64 = 0;
        let mut shift: u32 = 0;
        while self.pos < self.data.len() {
            let b = self.data[self.pos];
            self.pos += 1;
            result |= ((b & 0x7F) as u64) << shift;
            if b & 0x80 == 0 {
                return Some(result);
            }
            shift += 7;
            if shift >= 64 {
                return None;
            }
        }
        None
    }

    fn read_bytes(&mut self) -> Option<&'a [u8]> {
        let len = self.read_varint()? as usize;
        if self.pos.checked_add(len)? > self.data.len() {
            return None;
        }
        let slice = &self.data[self.pos..self.pos + len];
        self.pos += len;
        Some(slice)
    }

    fn read_string(&mut self) -> Option<String> {
        let slice = self.read_bytes()?;
        Some(String::from_utf8_lossy(slice).into_owned())
    }

    fn read_f32(&mut self) -> Option<f32> {
        if self.pos + 4 > self.data.len() {
            return None;
        }
        let bytes = [
            self.data[self.pos],
            self.data[self.pos + 1],
            self.data[self.pos + 2],
            self.data[self.pos + 3],
        ];
        self.pos += 4;
        Some(f32::from_le_bytes(bytes))
    }

    fn skip_field(&mut self, wire_type: u64) -> bool {
        match wire_type {
            0 => self.read_varint().is_some(),
            1 => {
                if self.pos + 8 > self.data.len() {
                    return false;
                }
                self.pos += 8;
                true
            }
            2 => self.read_bytes().is_some(),
            5 => {
                if self.pos + 4 > self.data.len() {
                    return false;
                }
                self.pos += 4;
                true
            }
            _ => false,
        }
    }
}

pub fn parse_feed(data: &[u8]) -> FeedMessage {
    let mut feed = FeedMessage::default();
    let mut reader = Reader::new(data);

    while !reader.is_eof() {
        let Some(tag) = reader.read_varint() else { break };
        let field = tag >> 3;
        let wire = tag & 0x07;

        match (field, wire) {
            (1, 2) => {
                // FeedHeader
                let Some(slice) = reader.read_bytes() else { break };
                let mut hr = Reader::new(slice);
                while !hr.is_eof() {
                    let Some(htag) = hr.read_varint() else { break };
                    let hf = htag >> 3;
                    let hw = htag & 0x07;
                    if hf == 3 && hw == 0 {
                        feed.timestamp = hr.read_varint();
                    } else if !hr.skip_field(hw) {
                        break;
                    }
                }
            }
            (2, 2) => {
                // FeedEntity
                let Some(slice) = reader.read_bytes() else { break };
                parse_entity(slice, &mut feed);
            }
            _ => {
                if !reader.skip_field(wire) {
                    break;
                }
            }
        }
    }

    feed
}

fn parse_entity(slice: &[u8], feed: &mut FeedMessage) {
    let mut r = Reader::new(slice);
    let mut entity_id = String::new();
    let mut is_deleted = false;
    let mut trip_update: Option<TripUpdate> = None;
    let mut vehicle_position: Option<VehiclePosition> = None;
    let mut alert: Option<ServiceAlert> = None;

    while !r.is_eof() {
        let Some(tag) = r.read_varint() else { break };
        let field = tag >> 3;
        let wire = tag & 0x07;

        match (field, wire) {
            (1, 2) => {
                if let Some(s) = r.read_string() {
                    entity_id = s;
                }
            }
            (2, 0) => {
                if let Some(v) = r.read_varint() {
                    is_deleted = v != 0;
                }
            }
            (3, 2) => {
                if let Some(b) = r.read_bytes() {
                    trip_update = Some(parse_trip_update(b));
                }
            }
            (4, 2) => {
                if let Some(b) = r.read_bytes() {
                    vehicle_position = Some(parse_vehicle_position(b));
                }
            }
            (5, 2) => {
                if let Some(b) = r.read_bytes() {
                    alert = Some(parse_alert(b));
                }
            }
            _ => {
                if !r.skip_field(wire) {
                    break;
                }
            }
        }
    }

    if is_deleted {
        return;
    }
    if let Some(mut tu) = trip_update {
        tu.entity_id = entity_id.clone();
        feed.trip_updates.push(tu);
    }
    if let Some(mut vp) = vehicle_position {
        vp.entity_id = entity_id.clone();
        feed.vehicle_positions.push(vp);
    }
    if let Some(mut al) = alert {
        al.entity_id = entity_id;
        feed.alerts.push(al);
    }
}

fn parse_position(slice: &[u8]) -> (Option<f64>, Option<f64>, Option<f32>, Option<f32>) {
    let mut r = Reader::new(slice);
    let mut lat = None;
    let mut lon = None;
    let mut bearing = None;
    let mut speed = None;

    while !r.is_eof() {
        let Some(tag) = r.read_varint() else { break };
        let field = tag >> 3;
        let wire = tag & 0x07;
        match (field, wire) {
            (1, 5) => lat = r.read_f32().map(|v| v as f64),
            (2, 5) => lon = r.read_f32().map(|v| v as f64),
            (3, 5) => bearing = r.read_f32(),
            (5, 5) => speed = r.read_f32(),
            _ => {
                if !r.skip_field(wire) {
                    break;
                }
            }
        }
    }
    (lat, lon, bearing, speed)
}

fn parse_vehicle_position(slice: &[u8]) -> VehiclePosition {
    let mut r = Reader::new(slice);
    let mut vp = VehiclePosition::default();

    while !r.is_eof() {
        let Some(tag) = r.read_varint() else { break };
        let field = tag >> 3;
        let wire = tag & 0x07;
        match (field, wire) {
            (1, 2) => {
                if let Some(b) = r.read_bytes() {
                    let (tid, rid, _) = parse_trip_descriptor(b);
                    vp.trip_id = tid;
                    vp.route_id = rid;
                }
            }
            (2, 2) => {
                if let Some(b) = r.read_bytes() {
                    let (lat, lon, bearing, speed) = parse_position(b);
                    vp.latitude = lat;
                    vp.longitude = lon;
                    vp.bearing = bearing;
                    vp.speed = speed;
                }
            }
            (5, 0) => vp.timestamp = r.read_varint(),
            (7, 2) => vp.stop_id = r.read_string(),
            _ => {
                if !r.skip_field(wire) {
                    break;
                }
            }
        }
    }
    vp
}

fn parse_trip_descriptor(slice: &[u8]) -> (String, String, Option<u32>) {
    let mut r = Reader::new(slice);
    let mut trip_id = String::new();
    let mut route_id = String::new();
    let mut direction_id = None;

    while !r.is_eof() {
        let Some(tag) = r.read_varint() else { break };
        let field = tag >> 3;
        let wire = tag & 0x07;
        match (field, wire) {
            (1, 2) => {
                if let Some(s) = r.read_string() {
                    trip_id = s;
                }
            }
            (5, 2) => {
                if let Some(s) = r.read_string() {
                    route_id = s;
                }
            }
            (6, 0) => {
                direction_id = r.read_varint().map(|v| v as u32);
            }
            _ => {
                if !r.skip_field(wire) {
                    break;
                }
            }
        }
    }
    (trip_id, route_id, direction_id)
}

fn parse_stop_time_event(slice: &[u8]) -> (Option<i32>, Option<i64>) {
    let mut r = Reader::new(slice);
    let mut delay = None;
    let mut time = None;
    while !r.is_eof() {
        let Some(tag) = r.read_varint() else { break };
        let field = tag >> 3;
        let wire = tag & 0x07;
        match (field, wire) {
            (1, 0) => {
                delay = r.read_varint().map(|v| v as i32);
            }
            (2, 0) => {
                time = r.read_varint().map(|v| v as i64);
            }
            _ => {
                if !r.skip_field(wire) {
                    break;
                }
            }
        }
    }
    (delay, time)
}

fn parse_stop_time_update(slice: &[u8]) -> StopTimeUpdate {
    let mut r = Reader::new(slice);
    let mut stu = StopTimeUpdate::default();

    while !r.is_eof() {
        let Some(tag) = r.read_varint() else { break };
        let field = tag >> 3;
        let wire = tag & 0x07;
        match (field, wire) {
            (1, 0) => {
                stu.stop_sequence = r.read_varint().map(|v| v as u32);
            }
            (4, 2) => {
                if let Some(s) = r.read_string() {
                    stu.stop_id = s;
                }
            }
            (2, 2) => {
                if let Some(b) = r.read_bytes() {
                    let (d, t) = parse_stop_time_event(b);
                    stu.arrival_delay = d;
                    stu.arrival_time = t;
                }
            }
            (3, 2) => {
                if let Some(b) = r.read_bytes() {
                    let (d, t) = parse_stop_time_event(b);
                    stu.departure_delay = d;
                    stu.departure_time = t;
                }
            }
            (5, 0) => {
                if let Some(v) = r.read_varint() {
                    stu.schedule_relationship = v as u32;
                }
            }
            _ => {
                if !r.skip_field(wire) {
                    break;
                }
            }
        }
    }

    stu
}

fn parse_trip_update(slice: &[u8]) -> TripUpdate {
    let mut r = Reader::new(slice);
    let mut tu = TripUpdate::default();

    while !r.is_eof() {
        let Some(tag) = r.read_varint() else { break };
        let field = tag >> 3;
        let wire = tag & 0x07;
        match (field, wire) {
            (1, 2) => {
                if let Some(b) = r.read_bytes() {
                    let (tid, rid, dir) = parse_trip_descriptor(b);
                    tu.trip_id = tid;
                    tu.route_id = rid;
                    tu.direction_id = dir;
                }
            }
            (2, 2) => {
                if let Some(b) = r.read_bytes() {
                    tu.stop_time_updates.push(parse_stop_time_update(b));
                }
            }
            _ => {
                if !r.skip_field(wire) {
                    break;
                }
            }
        }
    }

    tu
}

fn parse_entity_selector(slice: &[u8]) -> (Option<String>, Option<String>) {
    let mut r = Reader::new(slice);
    let mut route_id = None;
    let mut stop_id = None;

    while !r.is_eof() {
        let Some(tag) = r.read_varint() else { break };
        let field = tag >> 3;
        let wire = tag & 0x07;
        match (field, wire) {
            (2, 2) => {
                route_id = r.read_string();
            }
            (4, 2) => {
                if let Some(b) = r.read_bytes() {
                    let (_, rid, _) = parse_trip_descriptor(b);
                    if !rid.is_empty() {
                        route_id = Some(rid);
                    }
                }
            }
            (5, 2) => {
                stop_id = r.read_string();
            }
            _ => {
                if !r.skip_field(wire) {
                    break;
                }
            }
        }
    }

    (route_id, stop_id)
}

fn parse_translated_string(slice: &[u8]) -> String {
    let mut r = Reader::new(slice);
    let mut fr_text = None;
    let mut first_text = None;

    while !r.is_eof() {
        let Some(tag) = r.read_varint() else { break };
        let field = tag >> 3;
        let wire = tag & 0x07;
        if field == 1 && wire == 2 {
            let Some(tb) = r.read_bytes() else { break };
            let mut tr = Reader::new(tb);
            let mut text = None;
            let mut lang = None;
            while !tr.is_eof() {
                let Some(ttag) = tr.read_varint() else { break };
                let tf = ttag >> 3;
                let tw = ttag & 0x07;
                match (tf, tw) {
                    (1, 2) => text = tr.read_string(),
                    (2, 2) => lang = tr.read_string(),
                    _ => {
                        if !tr.skip_field(tw) {
                            break;
                        }
                    }
                }
            }
            if let Some(t) = text {
                if first_text.is_none() {
                    first_text = Some(t.clone());
                }
                if lang.as_deref().map(|l| l.starts_with("fr")).unwrap_or(false) {
                    fr_text = Some(t);
                }
            }
        } else if !r.skip_field(wire) {
            break;
        }
    }

    fr_text.or(first_text).unwrap_or_default()
}

fn parse_alert(slice: &[u8]) -> ServiceAlert {
    let mut r = Reader::new(slice);
    let mut al = ServiceAlert::default();

    while !r.is_eof() {
        let Some(tag) = r.read_varint() else { break };
        let field = tag >> 3;
        let wire = tag & 0x07;
        match (field, wire) {
            (5, 2) => {
                if let Some(b) = r.read_bytes() {
                    let (rid, sid) = parse_entity_selector(b);
                    if let Some(r_id) = rid {
                        if !r_id.is_empty() && !al.route_ids.contains(&r_id) {
                            al.route_ids.push(r_id);
                        }
                    }
                    if let Some(s_id) = sid {
                        if !s_id.is_empty() && !al.stop_ids.contains(&s_id) {
                            al.stop_ids.push(s_id);
                        }
                    }
                }
            }
            (6, 0) => {
                if let Some(v) = r.read_varint() {
                    al.cause = v as u32;
                }
            }
            (7, 0) => {
                if let Some(v) = r.read_varint() {
                    al.effect = v as u32;
                }
            }
            (10, 2) => {
                if let Some(b) = r.read_bytes() {
                    al.header_text = parse_translated_string(b);
                }
            }
            (11, 2) => {
                if let Some(b) = r.read_bytes() {
                    al.description_text = parse_translated_string(b);
                }
            }
            _ => {
                if !r.skip_field(wire) {
                    break;
                }
            }
        }
    }

    al
}

#[cfg(test)]
mod tests {
    use super::*;

    fn encode_varint(mut v: u64, out: &mut Vec<u8>) {
        loop {
            let b = (v & 0x7F) as u8;
            v >>= 7;
            if v == 0 {
                out.push(b);
                break;
            } else {
                out.push(b | 0x80);
            }
        }
    }

    fn encode_bytes_field(field: u64, payload: &[u8], out: &mut Vec<u8>) {
        encode_varint((field << 3) | 2, out);
        encode_varint(payload.len() as u64, out);
        out.extend_from_slice(payload);
    }

    fn encode_varint_field(field: u64, val: u64, out: &mut Vec<u8>) {
        encode_varint((field << 3) | 0, out);
        encode_varint(val, out);
    }

    #[test]
    fn decodes_trip_update_and_alert() {
        let mut trip_desc = Vec::new();
        encode_bytes_field(1, b"TRIP_1", &mut trip_desc);
        encode_bytes_field(5, b"ROUTE_A", &mut trip_desc);

        let mut dep_ev = Vec::new();
        encode_varint_field(1, 120, &mut dep_ev);
        encode_varint_field(2, 1_750_000_000, &mut dep_ev);

        let mut stu = Vec::new();
        encode_bytes_field(4, b"STOP_42", &mut stu);
        encode_bytes_field(3, &dep_ev, &mut stu);

        let mut tu = Vec::new();
        encode_bytes_field(1, &trip_desc, &mut tu);
        encode_bytes_field(2, &stu, &mut tu);

        let mut ent1 = Vec::new();
        encode_bytes_field(1, b"e1", &mut ent1);
        encode_bytes_field(3, &tu, &mut ent1);

        let mut sel = Vec::new();
        encode_bytes_field(2, b"ROUTE_A", &mut sel);

        let mut tr = Vec::new();
        encode_bytes_field(1, b"Travaux Ligne A", &mut tr);
        encode_bytes_field(2, b"fr", &mut tr);

        let mut hdr = Vec::new();
        encode_bytes_field(1, &tr, &mut hdr);

        let mut alert = Vec::new();
        encode_bytes_field(5, &sel, &mut alert);
        encode_varint_field(7, 3, &mut alert);
        encode_bytes_field(10, &hdr, &mut alert);

        let mut ent2 = Vec::new();
        encode_bytes_field(1, b"e2", &mut ent2);
        encode_bytes_field(5, &alert, &mut ent2);

        let mut feed_bytes = Vec::new();
        encode_bytes_field(2, &ent1, &mut feed_bytes);
        encode_bytes_field(2, &ent2, &mut feed_bytes);

        let parsed = parse_feed(&feed_bytes);
        assert_eq!(parsed.trip_updates.len(), 1);
        assert_eq!(parsed.trip_updates[0].route_id, "ROUTE_A");
        assert_eq!(parsed.trip_updates[0].stop_time_updates[0].stop_id, "STOP_42");
        assert_eq!(parsed.trip_updates[0].stop_time_updates[0].departure_delay, Some(120));
        assert_eq!(parsed.alerts.len(), 1);
        assert_eq!(parsed.alerts[0].route_ids, vec!["ROUTE_A"]);
        assert_eq!(parsed.alerts[0].header_text, "Travaux Ligne A");
    }
}
