import Combine
import Foundation

class IDFMService {
    static let shared = IDFMService()

    // Clé API sécurisée (chargée depuis les variables d'environnement Xcode,
    // un fichier local non-versionné Secrets.plist, ou UserDefaults).
    var apiKey: String = {
        // 1. Variable d'environnement (ex: Scheme Xcode)
        if let envKey = ProcessInfo.processInfo.environment["IDFM_API_KEY"], !envKey.isEmpty {
            return envKey
        }
        // 2. Fichier Secrets.plist local (ignoré par Git)
        if let path = Bundle.main.path(forResource: "Secrets", ofType: "plist"),
           let dict = NSDictionary(contentsOfFile: path) as? [String: Any],
           let secretKey = dict["IDFM_API_KEY"] as? String, !secretKey.isEmpty {
            return secretKey
        }
        // 3. UserDefaults (App Group ou standard)
        if let groupDefaults = UserDefaults(suiteName: "group.AntoineBleuze.Flow"),
           let storedKey = groupDefaults.string(forKey: "idfm_api_key"), !storedKey.isEmpty {
            return storedKey
        }
        return UserDefaults.standard.string(forKey: "idfm_api_key") ?? ""
    }()

    private let baseURL = "https://prim.iledefrance-mobilites.fr/marketplace/v2/navitia"

    func fetchDepartures(for stationId: String, force: Bool = false) -> AnyPublisher<[Departure], Error> {
        if stationId.hasPrefix("regional:") {
            let parts = stationId.split(separator: ":", maxSplits: 2)
            if parts.count == 3, let city = FlowCityId(rawValue: String(parts[1])) {
                let rawStopId = String(parts[2])
                return Future<[Departure], Error> { promise in
                    Task {
                        let deps = await RegionalTransitService.shared.fetchDepartures(city: city, stopIds: [rawStopId])
                        promise(.success(deps))
                    }
                }
                .receive(on: DispatchQueue.main)
                .eraseToAnyPublisher()
            }
        }

        // Mode serveur : passer par FlowServer si activé
        if FlowServerService.shared.isEnabled {
            print("📡 [Server Mode] Departures via FlowServer for \(stationId) (force: \(force))")
            return FlowServerService.shared.fetchDepartures(for: stationId, force: force)
        }

        print("📡 [Direct Mode] Departures direct from IDFM for \(stationId)")
        return fetchDirectDepartures(for: stationId)
    }

    private func fetchDirectDepartures(for stationId: String) -> AnyPublisher<[Departure], Error> {
        guard !apiKey.isEmpty else {
            return Fail(error: URLError(.userAuthenticationRequired)).eraseToAnyPublisher()
        }

        let endpoint = stationId.contains("stop_area") ? "stop_areas" : "stop_points"
        
        // Ensure the ID has the proper prefix in the path for the IDFM Marketplace API
        let cleanId: String
        if stationId.contains("stop_area:") || stationId.contains("stop_point:") {
            cleanId = stationId
        } else {
            let prefix = endpoint == "stop_areas" ? "stop_area:" : "stop_point:"
            cleanId = "\(prefix)\(stationId)"
        }

        guard let encodedId = cleanId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(baseURL)/\(endpoint)/\(encodedId)/departures") else {
            return Fail(error: URLError(.badURL)).eraseToAnyPublisher()
        }

        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "apiKey")

        print("📡 Requesting Direct Departures: \(url.absoluteString)")

        return URLSession.shared.dataTaskPublisher(for: request)
            .map { $0.data }
            .decode(type: DepartureResponse.self, decoder: JSONDecoder())
            .map { $0.departures }
            .handleEvents(receiveOutput: { departures in
                Task { @MainActor in
                    MapDataService.shared.cacheColors(from: departures)
                }
            })
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    func fetchLineRoute(for navitiaId: String) -> AnyPublisher<[LineStation], Error> {
        // Mode serveur : interdire les requêtes directes à IDFM
        if FlowServerService.shared.isEnabled {
            print("⚠️ [Server Mode] Direct line route fetch blocked")
            return Fail(error: URLError(.cannotConnectToHost)).eraseToAnyPublisher()
        }

        guard !apiKey.isEmpty else {
            return Fail(error: URLError(.userAuthenticationRequired)).eraseToAnyPublisher()
        }

        // Utilisation de route_schedules pour avoir les arrêts en ordre
        // On prend le premier calendrier/route disponible pour simplifier
        guard let encodedId = navitiaId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(baseURL)/lines/\(encodedId)/route_schedules?count=1") else {
            return Fail(error: URLError(.badURL)).eraseToAnyPublisher()
        }

        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "apiKey")

        print("📡 Requesting Route: \(url.absoluteString)")

        return URLSession.shared.dataTaskPublisher(for: request)
            .map { $0.data }
            .decode(type: RouteScheduleResponse.self, decoder: JSONDecoder())
            .map { response in
                guard let schedule = response.route_schedules?.first,
                      let rows = schedule.table?.rows else {
                    return []
                }
                
                return rows.enumerated().map { index, row in
                    LineStation(
                        id: row.stop_point?.id ?? UUID().uuidString,
                        name: row.stop_point?.name ?? "Station inconnue",
                        order: index,
                        commercialModes: row.stop_point?.commercial_modes?.map { $0.name } ?? []
                    )
                }
            }
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    func fetchVehicleJourney(id: String) async -> VehicleJourneyResponse? {
        if FlowServerService.shared.isEnabled {
            return await FlowServerService.shared.fetchVehicleJourney(id: id)
        }

        guard !apiKey.isEmpty else { return nil }
        guard let encodedId = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(baseURL)/vehicle_journeys/\(encodedId)?disable_geojson=true") else {
            return nil
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8.0
        request.setValue(apiKey, forHTTPHeaderField: "apiKey")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            let raw = try JSONDecoder().decode(NavitiaVehicleJourneysRawResponse.self, from: data)
            guard let vj = raw.vehicle_journeys?.first else { return nil }
            let vjDisruptionIds = Set((vj.disruptions ?? []).compactMap(\.id))

            struct ImpactedOverride {
                var baseArrivalTime: String?
                var baseDepartureTime: String?
                var amendedArrivalTime: String?
                var amendedDepartureTime: String?
                var isDeleted: Bool = false
            }
            var overridesById: [String: ImpactedOverride] = [:]
            var overridesByName: [String: ImpactedOverride] = [:]
            for d in raw.disruptions ?? [] {
                let matchesId = !vjDisruptionIds.isEmpty && (d.id.map { vjDisruptionIds.contains($0) } ?? false)
                for io in d.impacted_objects ?? [] {
                    let ptId = io.pt_object?.id
                    let matchesPt = (ptId == vj.id || ptId == id)
                    if !matchesId && !matchesPt && !vjDisruptionIds.isEmpty { continue }
                    for imp in io.impacted_stops ?? [] {
                        let deleted = (imp.stop_time_effect?.lowercased() == "deleted")
                            || (imp.arrival_status?.lowercased() == "deleted")
                            || (imp.departure_status?.lowercased() == "deleted")
                        if let spId = imp.stop_point?.id {
                            var ov = overridesById[spId] ?? ImpactedOverride()
                            if let v = imp.base_arrival_time { ov.baseArrivalTime = v }
                            if let v = imp.base_departure_time { ov.baseDepartureTime = v }
                            if let v = imp.amended_arrival_time { ov.amendedArrivalTime = v }
                            if let v = imp.amended_departure_time { ov.amendedDepartureTime = v }
                            if deleted { ov.isDeleted = true }
                            overridesById[spId] = ov
                        }
                        if let spName = imp.stop_point?.name?.lowercased() {
                            var ov = overridesByName[spName] ?? ImpactedOverride()
                            if let v = imp.base_arrival_time { ov.baseArrivalTime = v }
                            if let v = imp.base_departure_time { ov.baseDepartureTime = v }
                            if let v = imp.amended_arrival_time { ov.amendedArrivalTime = v }
                            if let v = imp.amended_departure_time { ov.amendedDepartureTime = v }
                            if deleted { ov.isDeleted = true }
                            overridesByName[spName] = ov
                        }
                    }
                }
            }

            let stops: [VehicleJourneyStop] = (vj.stop_times ?? []).compactMap { st in
                guard let sp = st.stop_point, let spId = sp.id, let spName = sp.name else { return nil }
                let ov = overridesById[spId] ?? overridesByName[spName.lowercased()]
                return VehicleJourneyStop(
                    id: spId,
                    stopAreaId: sp.stop_area?.id,
                    name: spName,
                    lat: sp.coord?.lat.flatMap(Double.init),
                    lon: sp.coord?.lon.flatMap(Double.init),
                    arrivalTime: ov?.amendedArrivalTime ?? st.arrival_time,
                    departureTime: ov?.amendedDepartureTime ?? st.departure_time,
                    baseArrivalTime: ov?.baseArrivalTime ?? st.base_arrival_time ?? st.arrival_time,
                    baseDepartureTime: ov?.baseDepartureTime ?? st.base_departure_time ?? st.departure_time,
                    skippedStop: st.skipped_stop,
                    deletedStop: ov?.isDeleted ?? false
                )
            }
            return VehicleJourneyResponse(
                id: vj.id ?? id,
                name: vj.name,
                headsign: vj.headsign,
                stops: stops
            )
        } catch {
            return nil
        }
    }
}

private nonisolated struct NavitiaVehicleJourneysRawResponse: Decodable {
    let vehicle_journeys: [NavitiaVehicleJourneyRaw]?
    let disruptions: [NavitiaVJDisruptionRaw]?
}

private nonisolated struct NavitiaVehicleJourneyRaw: Decodable {
    let id: String?
    let name: String?
    let headsign: String?
    let stop_times: [NavitiaStopTimeRaw]?
    let disruptions: [NavitiaVJDisruptionRefRaw]?
}

private nonisolated struct NavitiaVJDisruptionRefRaw: Decodable {
    let id: String?
}

private nonisolated struct NavitiaVJDisruptionRaw: Decodable {
    let id: String?
    let impacted_objects: [NavitiaVJImpactedObjectRaw]?
}

private nonisolated struct NavitiaVJImpactedObjectRaw: Decodable {
    let pt_object: NavitiaVJDisruptionRefRaw?
    let impacted_stops: [NavitiaVJImpactedStopRaw]?
}

private nonisolated struct NavitiaVJImpactedStopRaw: Decodable {
    let stop_point: NavitiaVJStopPointRaw?
    let stop_time_effect: String?
    let arrival_status: String?
    let departure_status: String?
    let base_arrival_time: String?
    let base_departure_time: String?
    let amended_arrival_time: String?
    let amended_departure_time: String?
}

private nonisolated struct NavitiaStopTimeRaw: Decodable {
    let stop_point: NavitiaVJStopPointRaw?
    let arrival_time: String?
    let departure_time: String?
    let base_arrival_time: String?
    let base_departure_time: String?
    let skipped_stop: Bool?
}

private nonisolated struct NavitiaVJStopPointRaw: Decodable {
    let id: String?
    let name: String?
    let stop_area: NavitiaVJStopAreaRaw?
    let coord: NavitiaVJCoordRaw?
}

private nonisolated struct NavitiaVJStopAreaRaw: Decodable {
    let id: String?
}

private nonisolated struct NavitiaVJCoordRaw: Decodable {
    let lat: String?
    let lon: String?
}
