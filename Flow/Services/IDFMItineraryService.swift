import Combine
import CoreLocation
import Foundation
import MapKit

class IDFMItineraryService: ObservableObject {
    static let shared = IDFMItineraryService()
    private let baseURL = "https://prim.iledefrance-mobilites.fr/marketplace/v2/navitia"

    func searchItinerary(
        from: CLLocationCoordinate2D,
        to: MapStation,
        date: Date = Date(),
        isArrival: Bool = false,
        forbiddenUris: [String] = [],
        isAccessible: Bool = false
    ) -> AnyPublisher<[Journey], Error> {
        if CityManager.shared.activeCity != .paris {
            return searchRegionalItinerary(from: from, to: to, date: date, isArrival: isArrival)
        }

        // Moteur local CSA (si activé, hors mode PMR et recherche par heure d'arrivée)
        if LocalCSARoutingService.shared.isEnabled && !isAccessible && !isArrival {
            return Deferred {
                Future<[Journey], Error> { promise in
                    DispatchQueue.global(qos: .userInitiated).async {
                        let journeys = LocalCSARoutingService.shared.searchItinerary(
                            from: from,
                            to: to,
                            date: date,
                            forbiddenUris: forbiddenUris
                        )
                        promise(.success(journeys))
                    }
                }
            }
            .flatMap { [weak self] localJourneys -> AnyPublisher<[Journey], Error> in
                if !localJourneys.isEmpty {
                    print("⚡ [Local CSA] \(localJourneys.count) itinéraires calculés localement")
                    return Just(localJourneys)
                        .setFailureType(to: Error.self)
                        .receive(on: DispatchQueue.main)
                        .eraseToAnyPublisher()
                }
                print("⚠️ [Local CSA] Aucun trajet local trouvé, bascule sur le réseau.")
                guard let self else {
                    return Just([]).setFailureType(to: Error.self).eraseToAnyPublisher()
                }
                return self.searchNetworkItinerary(
                    from: from,
                    to: to,
                    date: date,
                    isArrival: isArrival,
                    forbiddenUris: forbiddenUris,
                    isAccessible: isAccessible
                )
            }
            .eraseToAnyPublisher()
        }

        return searchNetworkItinerary(
            from: from,
            to: to,
            date: date,
            isArrival: isArrival,
            forbiddenUris: forbiddenUris,
            isAccessible: isAccessible
        )
    }

    private func searchNetworkItinerary(
        from: CLLocationCoordinate2D,
        to: MapStation,
        date: Date,
        isArrival: Bool,
        forbiddenUris: [String],
        isAccessible: Bool
    ) -> AnyPublisher<[Journey], Error> {
        // Mode serveur : passer par FlowServer si activé
        if FlowServerService.shared.isEnabled {
            print("📡 [Server Mode] Itinerary via FlowServer")
            return FlowServerService.shared.searchItinerary(
                from: from,
                to: to.coordinate,
                date: date,
                isArrival: isArrival,
                forbiddenUris: forbiddenUris,
                isAccessible: isAccessible
            )
            .receive(on: DispatchQueue.global(qos: .userInitiated))
            .map { journeys in
                TransitTraceService.shared.enrichJourneysParallel(journeys)
            }
            .receive(on: DispatchQueue.main)
            .catch { [weak self] error -> AnyPublisher<[Journey], Error> in
                print("⚠️ [Server Mode] FlowServer failed: \(error.localizedDescription). Falling back to direct Navitia.")
                guard let self = self else {
                    return Fail(error: error).eraseToAnyPublisher()
                }
                return self.searchDirectItinerary(
                    from: from,
                    to: to,
                    date: date,
                    isArrival: isArrival,
                    forbiddenUris: forbiddenUris,
                    isAccessible: isAccessible
                )
            }
            .eraseToAnyPublisher()
        }

        print("📡 [Direct Mode] Itinerary direct from IDFM/Navitia")
        return searchDirectItinerary(
            from: from,
            to: to,
            date: date,
            isArrival: isArrival,
            forbiddenUris: forbiddenUris,
            isAccessible: isAccessible
        )
    }

    func searchItineraryAsync(
        from: CLLocationCoordinate2D,
        to: MapStation,
        date: Date = Date(),
        isArrival: Bool = false,
        forbiddenUris: [String] = [],
        isAccessible: Bool = false
    ) async throws -> [Journey] {
        try await withCheckedThrowingContinuation { continuation in
            var cancellable: AnyCancellable?
            var hasResumed = false
            cancellable = self.searchItinerary(
                from: from,
                to: to,
                date: date,
                isArrival: isArrival,
                forbiddenUris: forbiddenUris,
                isAccessible: isAccessible
            )
            .first()
            .sink(
                receiveCompletion: { completion in
                    guard !hasResumed else { return }
                    if case .failure(let error) = completion {
                        hasResumed = true
                        continuation.resume(throwing: error)
                    }
                    _ = cancellable
                },
                receiveValue: { journeys in
                    guard !hasResumed else { return }
                    hasResumed = true
                    continuation.resume(returning: journeys)
                    _ = cancellable
                }
            )
        }
    }

    private func searchDirectItinerary(
        from: CLLocationCoordinate2D,
        to: MapStation,
        date: Date = Date(),
        isArrival: Bool = false,
        forbiddenUris: [String] = [],
        isAccessible: Bool = false
    ) -> AnyPublisher<[Journey], Error> {
        let fromCoord = "\(from.longitude);\(from.latitude)"
        let toCoord = "\(to.longitude);\(to.latitude)"

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        let dateStr = formatter.string(from: date)

        var components = URLComponents(string: "\(baseURL)/journeys")!
        var queryItems = [
            URLQueryItem(name: "from", value: fromCoord),
            URLQueryItem(name: "to", value: toCoord),
            URLQueryItem(name: "datetime", value: dateStr),
            URLQueryItem(name: "datetime_represents", value: isArrival ? "arrival" : "departure"),
            URLQueryItem(name: "count", value: "5"),
            URLQueryItem(name: "depth", value: "3"),
        ]

        if isAccessible {
            queryItems.append(URLQueryItem(name: "traveler_type", value: "wheelchair"))
        }

        for uri in forbiddenUris {
            queryItems.append(URLQueryItem(name: "forbidden_uris[]", value: uri))
        }

        components.queryItems = queryItems

        guard let url = components.url else {
            return Fail(error: URLError(.badURL)).eraseToAnyPublisher()
        }

        var request = URLRequest(url: url)
        request.addValue(IDFMService.shared.apiKey, forHTTPHeaderField: "apikey")

        print("🚀 Searching Itinerary (Direct): \(url.absoluteString)")

        return URLSession.shared.dataTaskPublisher(for: request)
            .map(\.data)
            .handleEvents(receiveOutput: { data in
                // Debug: print json string if needed
                if let str = String(data: data, encoding: .utf8) {
                    print("📥 Itinerary Data (Direct): \(str)")
                }
            })
            .decode(type: ItineraryResponse.self, decoder: JSONDecoder())
            .receive(on: DispatchQueue.global(qos: .userInitiated))
            .map { response in
                TransitTraceService.shared.enrichJourneysParallel(response.journeys)
            }
            .receive(on: DispatchQueue.main)
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    private func searchRegionalItinerary(
        from: CLLocationCoordinate2D,
        to: MapStation,
        date: Date,
        isArrival: Bool
    ) -> AnyPublisher<[Journey], Error> {
        Future<[Journey], Error> { promise in
            Task {
                let sncfKey = APIKeyStore.shared.key(for: .sncf)
                if !sncfKey.isEmpty,
                   let sncfJourneys = await self.fetchSNCFNavitiaJourneys(from: from, to: to, date: date, isArrival: isArrival, apiKey: sncfKey),
                   !sncfJourneys.isEmpty {
                    promise(.success(sncfJourneys))
                    return
                }

                let mkJourneys = await self.fetchMapKitRegionalJourneys(from: from, to: to, date: date, isArrival: isArrival)
                promise(.success(mkJourneys))
            }
        }
        .receive(on: DispatchQueue.main)
        .eraseToAnyPublisher()
    }

    private func fetchSNCFNavitiaJourneys(
        from: CLLocationCoordinate2D,
        to: MapStation,
        date: Date,
        isArrival: Bool,
        apiKey: String
    ) async -> [Journey]? {
        let dateStr = DateFormat.navitia.string(from: date)
        var components = URLComponents(string: "https://api.sncf.com/v1/coverage/sncf/journeys")
        components?.queryItems = [
            URLQueryItem(name: "from", value: "\(from.longitude);\(from.latitude)"),
            URLQueryItem(name: "to", value: "\(to.longitude);\(to.latitude)"),
            URLQueryItem(name: "datetime", value: dateStr),
            URLQueryItem(name: "datetime_represents", value: isArrival ? "arrival" : "departure"),
            URLQueryItem(name: "count", value: "5")
        ]
        guard let url = components?.url else { return nil }
        var req = URLRequest(url: url)
        let auth = Data("\(apiKey):".utf8).base64EncodedString()
        req.setValue("Basic \(auth)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 12.0

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
            let decoded = try JSONDecoder().decode(ItineraryResponse.self, from: data)
            return decoded.journeys
        } catch {
            return nil
        }
    }

    private func fetchMapKitRegionalJourneys(
        from: CLLocationCoordinate2D,
        to: MapStation,
        date: Date,
        isArrival: Bool
    ) async -> [Journey] {
        let req = MKDirections.Request()
        req.source = MKMapItem(placemark: MKPlacemark(coordinate: from))
        req.destination = MKMapItem(placemark: MKPlacemark(coordinate: to.coordinate))
        req.transportType = .transit
        req.requestsAlternateRoutes = true
        if isArrival {
            req.arrivalDate = date
        } else {
            req.departureDate = date
        }

        do {
            let resp = try await MKDirections(request: req).calculate()
            let routes = resp.routes
            if !routes.isEmpty {
                return routes.prefix(4).map { Self.convertMKRoute($0, from: from, to: to, startDate: date) }
            }
        } catch {}

        let walkReq = MKDirections.Request()
        walkReq.source = req.source
        walkReq.destination = req.destination
        walkReq.transportType = .walking
        if let walkResp = try? await MKDirections(request: walkReq).calculate(),
           let first = walkResp.routes.first {
            return [Self.convertMKRoute(first, from: from, to: to, startDate: date)]
        }
        return []
    }

    private static func convertMKRoute(
        _ route: MKRoute,
        from: CLLocationCoordinate2D,
        to: MapStation,
        startDate: Date
    ) -> Journey {
        let depDate = startDate
        let arrDate = startDate.addingTimeInterval(route.expectedTravelTime)
        let count = route.polyline.pointCount
        let pts = route.polyline.points()
        let coords: [[Double]] = (0..<count).map { idx in
            let c = pts[idx].coordinate
            return [c.longitude, c.latitude]
        }

        let isTransit = route.transportType == .transit
        let section = ItinerarySection(
            id: UUID().uuidString,
            type: isTransit ? "public_transport" : "street_network",
            mode: isTransit ? nil : "walking",
            duration: Int(route.expectedTravelTime),
            from: ItineraryPlace(
                name: "Départ",
                id: nil,
                coord: ItineraryCoord(lat: "\(from.latitude)", lon: "\(from.longitude)"),
                stop_point: nil
            ),
            to: ItineraryPlace(
                name: to.name,
                id: to.id,
                coord: ItineraryCoord(lat: "\(to.latitude)", lon: "\(to.longitude)"),
                stop_point: nil
            ),
            departure_date_time: DateFormat.navitia.string(from: depDate),
            arrival_date_time: DateFormat.navitia.string(from: arrDate),
            display_informations: isTransit ? DisplayInformation(
                network: CityManager.shared.activeCity.shortNetworkBadge,
                code: route.name.isEmpty ? "TC" : route.name,
                label: route.name.isEmpty ? "Transports" : route.name,
                color: CityManager.shared.activeCity.accentHex,
                text_color: "FFFFFF",
                commercial_mode: "Tramway",
                direction: to.name,
                physical_mode: nil,
                line: nil
            ) : nil,
            geojson: GeoJSON(type: "LineString", coordinates: coords),
            stop_date_times: nil
        )

        return Journey(
            departure_date_time: DateFormat.navitia.string(from: depDate),
            arrival_date_time: DateFormat.navitia.string(from: arrDate),
            duration: Int(route.expectedTravelTime),
            nb_transfers: 0,
            sections: [section]
        )
    }
}
