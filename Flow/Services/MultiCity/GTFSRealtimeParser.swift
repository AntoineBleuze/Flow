import Foundation

/// Décodeur binaire Protobuf zéro-dépendance pour les flux GTFS-RT (`FeedMessage`).
enum GTFSRealtimeParser {
    nonisolated struct FeedMessage: Sendable {
        var timestamp: UInt64 = 0
        var tripUpdates: [TripUpdate] = []
        var alerts: [ServiceAlert] = []
    }

    nonisolated struct TripUpdate: Sendable {
        var tripId: String = ""
        var routeId: String = ""
        var directionId: UInt32?
        var stopTimeUpdates: [StopTimeUpdate] = []
    }

    nonisolated struct StopTimeUpdate: Sendable {
        var stopSequence: UInt32?
        var stopId: String = ""
        var arrivalTime: Int64?
        var arrivalDelay: Int32?
        var departureTime: Int64?
        var departureDelay: Int32?
        var scheduleRelationship: Int32 = 0
    }

    nonisolated struct ServiceAlert: Sendable {
        var entityId: String = ""
        var activePeriods: [(start: Int64?, end: Int64?)] = []
        var routeIds: [String] = []
        var stopIds: [String] = []
        var cause: Int32 = 0
        var effect: Int32 = 0
        var headerText: String = ""
        var descriptionText: String = ""
    }

    nonisolated static func parse(data: Data) -> FeedMessage {
        var reader = ProtoReader(data: data)
        var message = FeedMessage()

        while let tag = reader.readTag() {
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2):
                if let sub = reader.readLengthDelimited() {
                    var h = ProtoReader(data: sub)
                    while let hTag = h.readTag() {
                        if hTag.fieldNumber == 4 && hTag.wireType == 0 {
                            message.timestamp = h.readVarint()
                        } else {
                            h.skip(wireType: hTag.wireType)
                        }
                    }
                }
            case (2, 2):
                if let sub = reader.readLengthDelimited() {
                    parseEntity(data: sub, into: &message)
                }
            default:
                reader.skip(wireType: tag.wireType)
            }
        }
        return message
    }

    nonisolated private static func parseEntity(data: Data, into message: inout FeedMessage) {
        var reader = ProtoReader(data: data)
        var entityId = ""
        var isDeleted = false

        while let tag = reader.readTag() {
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2):
                entityId = reader.readString()
            case (2, 0):
                isDeleted = reader.readVarint() != 0
            case (3, 2):
                if !isDeleted, let sub = reader.readLengthDelimited() {
                    message.tripUpdates.append(parseTripUpdate(data: sub))
                } else {
                    reader.skip(wireType: tag.wireType)
                }
            case (5, 2):
                if !isDeleted, let sub = reader.readLengthDelimited() {
                    var alert = parseAlert(data: sub)
                    alert.entityId = entityId
                    message.alerts.append(alert)
                } else {
                    reader.skip(wireType: tag.wireType)
                }
            default:
                reader.skip(wireType: tag.wireType)
            }
        }
    }

    nonisolated private static func parseTripUpdate(data: Data) -> TripUpdate {
        var reader = ProtoReader(data: data)
        var update = TripUpdate()

        while let tag = reader.readTag() {
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2):
                if let sub = reader.readLengthDelimited() {
                    var t = ProtoReader(data: sub)
                    while let tTag = t.readTag() {
                        switch (tTag.fieldNumber, tTag.wireType) {
                        case (1, 2): update.tripId = t.readString()
                        case (5, 2): update.routeId = t.readString()
                        case (6, 0): update.directionId = UInt32(truncatingIfNeeded: t.readVarint())
                        default: t.skip(wireType: tTag.wireType)
                        }
                    }
                }
            case (2, 2):
                if let sub = reader.readLengthDelimited() {
                    update.stopTimeUpdates.append(parseStopTimeUpdate(data: sub))
                }
            default:
                reader.skip(wireType: tag.wireType)
            }
        }
        return update
    }

    nonisolated private static func parseStopTimeUpdate(data: Data) -> StopTimeUpdate {
        var reader = ProtoReader(data: data)
        var stu = StopTimeUpdate()

        while let tag = reader.readTag() {
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 0):
                stu.stopSequence = UInt32(truncatingIfNeeded: reader.readVarint())
            case (2, 2):
                if let sub = reader.readLengthDelimited() {
                    let event = parseStopTimeEvent(data: sub)
                    stu.arrivalDelay = event.delay
                    stu.arrivalTime = event.time
                }
            case (3, 2):
                if let sub = reader.readLengthDelimited() {
                    let event = parseStopTimeEvent(data: sub)
                    stu.departureDelay = event.delay
                    stu.departureTime = event.time
                }
            case (4, 2):
                stu.stopId = reader.readString()
            case (5, 0):
                stu.scheduleRelationship = Int32(bitPattern: UInt32(truncatingIfNeeded: reader.readVarint()))
            default:
                reader.skip(wireType: tag.wireType)
            }
        }
        return stu
    }

    nonisolated private static func parseStopTimeEvent(data: Data) -> (delay: Int32?, time: Int64?) {
        var reader = ProtoReader(data: data)
        var delay: Int32?
        var time: Int64?

        while let tag = reader.readTag() {
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 0):
                delay = Int32(bitPattern: UInt32(truncatingIfNeeded: reader.readVarint()))
            case (2, 0):
                time = Int64(bitPattern: reader.readVarint())
            default:
                reader.skip(wireType: tag.wireType)
            }
        }
        return (delay, time)
    }

    nonisolated private static func parseAlert(data: Data) -> ServiceAlert {
        var reader = ProtoReader(data: data)
        var alert = ServiceAlert()

        while let tag = reader.readTag() {
            switch (tag.fieldNumber, tag.wireType) {
            case (1, 2):
                if let sub = reader.readLengthDelimited() {
                    var r = ProtoReader(data: sub)
                    var start: Int64?
                    var end: Int64?
                    while let rTag = r.readTag() {
                        switch (rTag.fieldNumber, rTag.wireType) {
                        case (1, 0): start = Int64(bitPattern: r.readVarint())
                        case (2, 0): end = Int64(bitPattern: r.readVarint())
                        default: r.skip(wireType: rTag.wireType)
                        }
                    }
                    alert.activePeriods.append((start, end))
                }
            case (5, 2):
                if let sub = reader.readLengthDelimited() {
                    var e = ProtoReader(data: sub)
                    while let eTag = e.readTag() {
                        switch (eTag.fieldNumber, eTag.wireType) {
                        case (2, 2):
                            let rId = e.readString()
                            if !rId.isEmpty { alert.routeIds.append(rId) }
                        case (5, 2):
                            let sId = e.readString()
                            if !sId.isEmpty { alert.stopIds.append(sId) }
                        default:
                            e.skip(wireType: eTag.wireType)
                        }
                    }
                }
            case (6, 0):
                alert.cause = Int32(bitPattern: UInt32(truncatingIfNeeded: reader.readVarint()))
            case (7, 0):
                alert.effect = Int32(bitPattern: UInt32(truncatingIfNeeded: reader.readVarint()))
            case (10, 2):
                if let sub = reader.readLengthDelimited() {
                    let txt = parseTranslatedString(data: sub)
                    if !txt.isEmpty { alert.headerText = txt }
                }
            case (11, 2):
                if let sub = reader.readLengthDelimited() {
                    let txt = parseTranslatedString(data: sub)
                    if !txt.isEmpty { alert.descriptionText = txt }
                }
            default:
                reader.skip(wireType: tag.wireType)
            }
        }
        return alert
    }

    nonisolated private static func parseTranslatedString(data: Data) -> String {
        var reader = ProtoReader(data: data)
        var fallback = ""
        var frenchText = ""

        while let tag = reader.readTag() {
            if tag.fieldNumber == 1 && tag.wireType == 2, let sub = reader.readLengthDelimited() {
                var t = ProtoReader(data: sub)
                var text = ""
                var lang = ""
                while let tTag = t.readTag() {
                    switch (tTag.fieldNumber, tTag.wireType) {
                    case (1, 2): text = t.readString()
                    case (2, 2): lang = t.readString().lowercased()
                    default: t.skip(wireType: tTag.wireType)
                    }
                }
                if !text.isEmpty {
                    if lang.hasPrefix("fr") {
                        frenchText = text
                    } else if fallback.isEmpty {
                        fallback = text
                    }
                }
            } else {
                reader.skip(wireType: tag.wireType)
            }
        }
        return frenchText.isEmpty ? fallback : frenchText
    }

    private nonisolated struct ProtoReader {
        let data: Data
        var offset: Int = 0

        mutating func readTag() -> (fieldNumber: Int, wireType: Int)? {
            guard offset < data.count else { return nil }
            let raw = readVarint()
            let fieldNumber = Int(raw >> 3)
            let wireType = Int(raw & 0x07)
            guard fieldNumber > 0 else { return nil }
            return (fieldNumber, wireType)
        }

        mutating func readVarint() -> UInt64 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while offset < data.count {
                let byte = data[offset]
                offset += 1
                result |= UInt64(byte & 0x7F) << shift
                if (byte & 0x80) == 0 {
                    break
                }
                shift += 7
                if shift >= 64 { break }
            }
            return result
        }

        mutating func readLengthDelimited() -> Data? {
            let length = Int(readVarint())
            guard length >= 0, offset + length <= data.count else {
                offset = data.count
                return nil
            }
            let slice = data.subdata(in: offset..<(offset + length))
            offset += length
            return slice
        }

        mutating func readString() -> String {
            guard let slice = readLengthDelimited() else { return "" }
            return String(data: slice, encoding: .utf8) ?? ""
        }

        mutating func skip(wireType: Int) {
            switch wireType {
            case 0:
                _ = readVarint()
            case 1:
                offset = min(data.count, offset + 8)
            case 2:
                let length = Int(readVarint())
                if length >= 0, offset + length <= data.count {
                    offset += length
                } else {
                    offset = data.count
                }
            case 5:
                offset = min(data.count, offset + 4)
            default:
                offset = data.count
            }
        }
    }
}
