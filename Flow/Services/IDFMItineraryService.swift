import Combine
import CoreLocation
import Foundation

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
            .map { journeys in
                journeys.map { TransitTraceService.shared.enrichJourney($0) }
            }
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
            .map { response in
                response.journeys.map { TransitTraceService.shared.enrichJourney($0) }
            }
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }
}
