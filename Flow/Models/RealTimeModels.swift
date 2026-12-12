import Foundation

// MARK: - API Response
nonisolated struct DepartureResponse: Decodable, Sendable {
    let departures: [Departure]
}

nonisolated struct Departure: Decodable, Identifiable, Sendable {
    var id: String {
        let trainPart = stopDateTime.trainNumber.map { "-\($0)" } ?? ""
        return "\(displayInformations.label ?? "?")-\(stopDateTime.departureDateTime)-\(displayInformations.direction ?? "?")\(trainPart)"
    }

    let displayInformations: DisplayInformations
    let stopDateTime: StopDateTime
    let vehicleJourneyId: String?

    enum CodingKeys: String, CodingKey {
        case displayInformations = "display_informations"
        case stopDateTime = "stop_date_time"
        case vehicleJourneyId = "vehicle_journey_id"
        case links
    }

    private struct NavitiaLink: Decodable {
        let id: String?
        let type: String?
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.displayInformations = try container.decode(DisplayInformations.self, forKey: .displayInformations)
        self.stopDateTime = try container.decode(StopDateTime.self, forKey: .stopDateTime)
        if let directId = try container.decodeIfPresent(String.self, forKey: .vehicleJourneyId), !directId.isEmpty {
            self.vehicleJourneyId = directId
        } else if let links = try container.decodeIfPresent([NavitiaLink].self, forKey: .links) {
            self.vehicleJourneyId = links.first(where: { $0.type == "vehicle_journey" })?.id
        } else {
            self.vehicleJourneyId = nil
        }
    }

    init(displayInformations: DisplayInformations, stopDateTime: StopDateTime, vehicleJourneyId: String? = nil) {
        self.displayInformations = displayInformations
        self.stopDateTime = stopDateTime
        self.vehicleJourneyId = vehicleJourneyId
    }
}

nonisolated struct DisplayInformations: Decodable, Sendable {
    let direction: String?
    let label: String?
    let code: String?
    let color: String?
    let commercial_mode: String?
    let network: String?
    let textColor: String?
    let name: String?
    let headsign: String?

    enum CodingKeys: String, CodingKey {
        case direction
        case label
        case code
        case color
        case commercial_mode
        case network
        case textColor = "text_color"
        case name
        case headsign
    }

    init(
        direction: String?,
        label: String?,
        code: String?,
        color: String?,
        commercial_mode: String?,
        network: String?,
        textColor: String?,
        name: String?,
        headsign: String? = nil
    ) {
        self.direction = direction
        self.label = label
        self.code = code
        self.color = color
        self.commercial_mode = commercial_mode
        self.network = network
        self.textColor = textColor
        self.name = name
        self.headsign = headsign
    }
}

nonisolated struct StopDateTime: Decodable, Sendable {
    let departureDateTime: String
    let stopPoint: StopPointRef?
    let platform: String?
    let trainNumber: String?
    let delayMinutes: Int?
    let isCancelled: Bool?
    let realtimeStatus: String?

    enum CodingKeys: String, CodingKey {
        case departureDateTime = "departure_date_time"
        case stopPoint = "stop_point"
        case platform
        case trainNumber = "train_number"
        case delayMinutes = "delay_minutes"
        case isCancelled = "is_cancelled"
        case realtimeStatus = "realtime_status"
    }

    init(
        departureDateTime: String,
        stopPoint: StopPointRef? = nil,
        platform: String? = nil,
        trainNumber: String? = nil,
        delayMinutes: Int? = nil,
        isCancelled: Bool? = nil,
        realtimeStatus: String? = nil
    ) {
        self.departureDateTime = departureDateTime
        self.stopPoint = stopPoint
        self.platform = platform
        self.trainNumber = trainNumber
        self.delayMinutes = delayMinutes
        self.isCancelled = isCancelled
        self.realtimeStatus = realtimeStatus
    }
}

nonisolated struct StopPointRef: Decodable, Sendable {
    let id: String
    let name: String?

    init(id: String, name: String? = nil) {
        self.id = id
        self.name = name
    }
}

// MARK: - Vehicle Journey (Desserte complète d'un train)
nonisolated struct VehicleJourneyResponse: Decodable, Sendable {
    let id: String
    let name: String?
    let headsign: String?
    let stops: [VehicleJourneyStop]
}

nonisolated struct VehicleJourneyStop: Decodable, Sendable, Equatable {
    let id: String
    let stopAreaId: String?
    let name: String
    let lat: Double?
    let lon: Double?
    let arrivalTime: String?
    let departureTime: String?
    let baseArrivalTime: String?
    let baseDepartureTime: String?
    let skippedStop: Bool?
    let deletedStop: Bool?

    init(
        id: String,
        stopAreaId: String? = nil,
        name: String,
        lat: Double? = nil,
        lon: Double? = nil,
        arrivalTime: String? = nil,
        departureTime: String? = nil,
        baseArrivalTime: String? = nil,
        baseDepartureTime: String? = nil,
        skippedStop: Bool? = nil,
        deletedStop: Bool? = nil
    ) {
        self.id = id
        self.stopAreaId = stopAreaId
        self.name = name
        self.lat = lat
        self.lon = lon
        self.arrivalTime = arrivalTime
        self.departureTime = departureTime
        self.baseArrivalTime = baseArrivalTime
        self.baseDepartureTime = baseDepartureTime
        self.skippedStop = skippedStop
        self.deletedStop = deletedStop
    }

    enum CodingKeys: String, CodingKey {
        case id
        case stopAreaId = "stop_area_id"
        case name
        case lat
        case lon
        case arrivalTime = "arrival_time"
        case departureTime = "departure_time"
        case baseArrivalTime = "base_arrival_time"
        case baseDepartureTime = "base_departure_time"
        case skippedStop = "skipped_stop"
        case deletedStop = "deleted_stop"
    }
}

// MARK: - Station Real-Time Reserve
public struct StationRealTimeReserve: Sendable, Equatable {
    public var estimatedDeparture: Date?
    public var estimatedArrival: Date?

    public init(estimatedDeparture: Date? = nil, estimatedArrival: Date? = nil) {
        self.estimatedDeparture = estimatedDeparture
        self.estimatedArrival = estimatedArrival
    }
}
