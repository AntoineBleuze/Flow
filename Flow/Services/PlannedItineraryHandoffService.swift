import Combine
import CoreLocation
import Foundation

/// Représente un itinéraire planifié sur Mac prêt à être transféré sur iPhone
/// via Apple Handoff (`NSUserActivity`), AirDrop, QR Code ou lien profond `flow://`.
public struct PlannedItineraryPayload: Identifiable, Equatable {
    public let id: UUID
    public let fromName: String?
    public let fromLatitude: Double?
    public let fromLongitude: Double?
    public let fromId: String?
    public let toName: String
    public let toLatitude: Double
    public let toLongitude: Double
    public let toId: String?
    public let plannedDate: Date?
    public let isArrivalTime: Bool
    public let isAccessible: Bool
    public let summaryLines: [String]
    public let durationMinutes: Int?
    public let departureTimeLabel: String?
    public let arrivalTimeLabel: String?

    public init(
        id: UUID = UUID(),
        fromName: String? = nil,
        fromLatitude: Double? = nil,
        fromLongitude: Double? = nil,
        fromId: String? = nil,
        toName: String,
        toLatitude: Double,
        toLongitude: Double,
        toId: String? = nil,
        plannedDate: Date? = nil,
        isArrivalTime: Bool = false,
        isAccessible: Bool = false,
        summaryLines: [String] = [],
        durationMinutes: Int? = nil,
        departureTimeLabel: String? = nil,
        arrivalTimeLabel: String? = nil
    ) {
        self.id = id
        self.fromName = fromName
        self.fromLatitude = fromLatitude
        self.fromLongitude = fromLongitude
        self.fromId = fromId
        self.toName = toName
        self.toLatitude = toLatitude
        self.toLongitude = toLongitude
        self.toId = toId
        self.plannedDate = plannedDate
        self.isArrivalTime = isArrivalTime
        self.isAccessible = isAccessible
        self.summaryLines = summaryLines
        self.durationMinutes = durationMinutes
        self.departureTimeLabel = departureTimeLabel
        self.arrivalTimeLabel = arrivalTimeLabel
    }

    // MARK: - Construction depuis un Journey

    static func from(
        journey: Journey,
        startStation: MapStation? = nil,
        endStation: MapStation? = nil,
        plannedDate: Date? = nil,
        isArrivalTime: Bool = false,
        isAccessible: Bool = false
    ) -> PlannedItineraryPayload? {
        let sections = journey.sections ?? []
        let firstPlace = sections.first?.from
        let lastPlace = sections.last?.to

        let resolvedToName = endStation?.name
            ?? lastPlace?.name
            ?? lastPlace?.stop_point?.name
            ?? "Destination"
        let resolvedToCoord = endStation?.coordinate ?? lastPlace?.coordinate
        guard let toCoord = resolvedToCoord,
              CLLocationCoordinate2DIsValid(toCoord),
              (toCoord.latitude != 0 || toCoord.longitude != 0) else {
            return nil
        }

        let resolvedFromName = startStation?.name ?? firstPlace?.name ?? firstPlace?.stop_point?.name
        let resolvedFromCoord: CLLocationCoordinate2D? = {
            if let start = startStation, start.id != "MY_POSITION" {
                return start.coordinate
            }
            return firstPlace?.coordinate
        }()
        let resolvedFromId = (startStation?.id == "MY_POSITION") ? nil : (startStation?.id ?? firstPlace?.id)

        let lines = sections
            .filter { $0.type == "public_transport" }
            .compactMap { sec -> String? in
                let code = sec.display_informations?.code ?? sec.display_informations?.label
                return code?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }

        let durationMin = journey.duration.map { max(1, $0 / 60) }

        let resolvedPlannedDate: Date? = {
            if let plannedDate { return plannedDate }
            if isArrivalTime, let arrStr = journey.arrival_date_time {
                return DateFormat.navitia.date(from: arrStr)
            }
            if let depStr = journey.departure_date_time {
                return DateFormat.navitia.date(from: depStr)
            }
            return nil
        }()

        return PlannedItineraryPayload(
            fromName: (startStation?.id == "MY_POSITION") ? "Ma position" : resolvedFromName,
            fromLatitude: resolvedFromCoord?.latitude,
            fromLongitude: resolvedFromCoord?.longitude,
            fromId: resolvedFromId,
            toName: resolvedToName,
            toLatitude: toCoord.latitude,
            toLongitude: toCoord.longitude,
            toId: endStation?.id ?? lastPlace?.id,
            plannedDate: resolvedPlannedDate,
            isArrivalTime: isArrivalTime,
            isAccessible: isAccessible,
            summaryLines: lines,
            durationMinutes: durationMin,
            departureTimeLabel: journey.departure_date_time.map { DateFormat.formatTime(from: $0) },
            arrivalTimeLabel: journey.arrival_date_time.map { DateFormat.formatTime(from: $0) }
        )
    }

    // MARK: - Deep Link `flow://itinerary?...`

    public func makeDeepLinkURL() -> URL? {
        var components = URLComponents()
        components.scheme = "flow"
        components.host = "itinerary"

        var items: [URLQueryItem] = [
            URLQueryItem(name: "toName", value: toName),
            URLQueryItem(name: "toLat", value: String(format: "%.6f", toLatitude)),
            URLQueryItem(name: "toLon", value: String(format: "%.6f", toLongitude))
        ]
        if let toId, !toId.isEmpty {
            items.append(URLQueryItem(name: "toId", value: toId))
        }
        if let fromName, !fromName.isEmpty {
            items.append(URLQueryItem(name: "fromName", value: fromName))
        }
        if let fromLatitude, let fromLongitude {
            items.append(URLQueryItem(name: "fromLat", value: String(format: "%.6f", fromLatitude)))
            items.append(URLQueryItem(name: "fromLon", value: String(format: "%.6f", fromLongitude)))
        }
        if let fromId, !fromId.isEmpty {
            items.append(URLQueryItem(name: "fromId", value: fromId))
        }
        if let plannedDate {
            items.append(URLQueryItem(name: "time", value: String(Int(plannedDate.timeIntervalSince1970))))
        }
        if isArrivalTime {
            items.append(URLQueryItem(name: "isArrival", value: "1"))
        }
        if isAccessible {
            items.append(URLQueryItem(name: "accessible", value: "1"))
        }
        if !summaryLines.isEmpty {
            items.append(URLQueryItem(name: "lines", value: summaryLines.joined(separator: ",")))
        }
        if let durationMinutes {
            items.append(URLQueryItem(name: "duration", value: String(durationMinutes)))
        }

        components.queryItems = items
        return components.url
    }

    public static func parse(url: URL) -> PlannedItineraryPayload? {
        guard url.scheme?.lowercased() == "flow",
              url.host?.lowercased() == "itinerary",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems else {
            return nil
        }

        var params: [String: String] = [:]
        for item in queryItems {
            if let value = item.value {
                params[item.name] = value
            }
        }

        guard let toName = params["toName"],
              let toLatStr = params["toLat"], let toLat = Double(toLatStr),
              let toLonStr = params["toLon"], let toLon = Double(toLonStr) else {
            return nil
        }

        let fromLat = params["fromLat"].flatMap(Double.init)
        let fromLon = params["fromLon"].flatMap(Double.init)
        let plannedDate = params["time"].flatMap(TimeInterval.init).map { Date(timeIntervalSince1970: $0) }
        let lines = params["lines"]?.split(separator: ",").map(String.init) ?? []
        let duration = params["duration"].flatMap(Int.init)

        return PlannedItineraryPayload(
            fromName: params["fromName"],
            fromLatitude: fromLat,
            fromLongitude: fromLon,
            fromId: params["fromId"],
            toName: toName,
            toLatitude: toLat,
            toLongitude: toLon,
            toId: params["toId"],
            plannedDate: plannedDate,
            isArrivalTime: params["isArrival"] == "1" || params["isArrival"] == "true",
            isAccessible: params["accessible"] == "1" || params["accessible"] == "true",
            summaryLines: lines,
            durationMinutes: duration
        )
    }

    // MARK: - Apple Handoff (`NSUserActivity`)

    public func populateUserActivity(_ activity: NSUserActivity) {
        activity.title = "Itinéraire vers \(toName)"
        activity.isEligibleForHandoff = true
        activity.isEligibleForSearch = false
        activity.webpageURL = nil

        var info: [AnyHashable: Any] = [
            "toName": toName,
            "toLat": toLatitude,
            "toLon": toLongitude,
            "isArrival": isArrivalTime,
            "accessible": isAccessible
        ]
        if let toId { info["toId"] = toId }
        if let fromName { info["fromName"] = fromName }
        if let fromLatitude, let fromLongitude {
            info["fromLat"] = fromLatitude
            info["fromLon"] = fromLongitude
        }
        if let fromId { info["fromId"] = fromId }
        if let plannedDate { info["time"] = plannedDate.timeIntervalSince1970 }
        if !summaryLines.isEmpty { info["lines"] = summaryLines }
        if let durationMinutes { info["duration"] = durationMinutes }

        activity.userInfo = info
        activity.requiredUserInfoKeys = ["toName", "toLat", "toLon"]
    }

    public static func parse(userActivity: NSUserActivity) -> PlannedItineraryPayload? {
        guard userActivity.activityType == PlannedItineraryHandoffManager.activityType,
              let info = userActivity.userInfo,
              let toName = info["toName"] as? String,
              let toLat = info["toLat"] as? Double,
              let toLon = info["toLon"] as? Double else {
            return nil
        }

        let plannedDate = (info["time"] as? TimeInterval).map { Date(timeIntervalSince1970: $0) }
        return PlannedItineraryPayload(
            fromName: info["fromName"] as? String,
            fromLatitude: info["fromLat"] as? Double,
            fromLongitude: info["fromLon"] as? Double,
            fromId: info["fromId"] as? String,
            toName: toName,
            toLatitude: toLat,
            toLongitude: toLon,
            toId: info["toId"] as? String,
            plannedDate: plannedDate,
            isArrivalTime: (info["isArrival"] as? Bool) ?? false,
            isAccessible: (info["accessible"] as? Bool) ?? false,
            summaryLines: (info["lines"] as? [String]) ?? [],
            durationMinutes: info["duration"] as? Int
        )
    }

    // MARK: - Conversion en MapStation

    func toStartMapStation() -> MapStation? {
        guard let fromLatitude, let fromLongitude else { return nil }
        let coord = CLLocationCoordinate2D(latitude: fromLatitude, longitude: fromLongitude)
        guard CLLocationCoordinate2DIsValid(coord) else { return nil }

        if let fromId,
           let matched = MapDataService.shared.allStations.first(where: { $0.id == fromId }) {
            return matched
        }
        return MapStation(
            id: fromId ?? "HANDOFF_START_\(UUID().uuidString)",
            name: fromName ?? "Départ",
            coordinate: coord,
            platforms: [],
            isHub: false,
            mainType: .metro,
            lines: []
        )
    }

    func toDestinationMapStation() -> MapStation {
        if let toId,
           let matched = MapDataService.shared.allStations.first(where: { $0.id == toId }) {
            return matched
        }
        let coord = CLLocationCoordinate2D(latitude: toLatitude, longitude: toLongitude)
        if let closest = MapDataService.shared.allStations.first(where: {
            $0.name.caseInsensitiveCompare(toName) == .orderedSame
                && abs($0.latitude - toLatitude) < 0.01
                && abs($0.longitude - toLongitude) < 0.01
        }) {
            return closest
        }
        return MapStation(
            id: toId ?? "address:HANDOFF_DEST_\(UUID().uuidString)",
            name: toName,
            coordinate: coord,
            platforms: [],
            isHub: false,
            mainType: .metro,
            lines: []
        )
    }
}

@MainActor
public final class PlannedItineraryHandoffManager: ObservableObject {
    public static let shared = PlannedItineraryHandoffManager()
    public static let activityType = "com.antoinebleuze.flow.planItinerary"

    @Published public private(set) var activePayload: PlannedItineraryPayload?
    private var currentActivity: NSUserActivity?

    private init() {}

    public func publishHandoff(for payload: PlannedItineraryPayload) {
        currentActivity?.invalidate()

        let activity = NSUserActivity(activityType: Self.activityType)
        payload.populateUserActivity(activity)
        activity.becomeCurrent()

        self.currentActivity = activity
        self.activePayload = payload
    }

    public func clearHandoff() {
        currentActivity?.invalidate()
        currentActivity = nil
        activePayload = nil
    }
}
