import Combine
import CoreLocation
import Foundation
import SwiftUI
import SwiftData

class NearbyStationsViewModel: ObservableObject {
    @Published var nearbyStations: [MapStation] = []
    @Published var isLoading = false
    @Published var userLocation: CLLocationCoordinate2D?
    @Published var permissionDenied = false

    // Rayons disponibles en mètres
    let availableRadii: [Double] = [50, 100, 250, 500, 750, 1000]
    @Published var selectedRadius: Double = 500 {
        didSet {
            // Rafraîchir quand le rayon change
            if let loc = userLocation {
                refreshStations(userLocation: loc, force: true)
            }
        }
    }

    private var cancellables = Set<AnyCancellable>()
    private let locationManager = LocationManager.shared
    private let mapDataService = MapDataService.shared
    private var refreshTask: Task<Void, Never>?
    private var lastRefreshedLocation: CLLocationCoordinate2D?
    private var lastRefreshedRadius: Double?

    init() {
        // Observer la localisation
        locationManager.$userLocation
            .receive(on: DispatchQueue.main)
            .sink { [weak self] location in
                self?.userLocation = location
                self?.refreshStations(userLocation: location)
            }
            .store(in: &cancellables)

        // Observer les changements dans les stations (chargement initial)
        mapDataService.$allStations
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                // Si on a déjà une localisation, on rafraîchit
                if let loc = self?.userLocation {
                    self?.refreshStations(userLocation: loc, force: true)
                }
            }
            .store(in: &cancellables)
    }

    func requestLocation() {
        locationManager.requestLocation()
    }

    private nonisolated static func approxMetersDistance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let latMid = (a.latitude + b.latitude) * 0.5 * .pi / 180.0
        let dLon = (b.longitude - a.longitude) * cos(latMid) * 111_319.5
        let dLat = (b.latitude - a.latitude) * 111_319.5
        return sqrt(dLon * dLon + dLat * dLat)
    }

    private func refreshStations(userLocation: CLLocationCoordinate2D?, force: Bool = false) {
        guard let location = userLocation else { return }

        let radius = self.selectedRadius
        if !force,
           !nearbyStations.isEmpty,
           lastRefreshedRadius == radius,
           let prevLoc = lastRefreshedLocation,
           Self.approxMetersDistance(prevLoc, location) < 25.0 {
            return
        }

        lastRefreshedLocation = location
        lastRefreshedRadius = radius
        refreshTask?.cancel()

        let allRailStations = mapDataService.getAllStationsSync()
        if nearbyStations.isEmpty {
            self.isLoading = true
        }
        let container = SwiftDataStack.shared.container

        refreshTask = Task { [weak self] in
            let merged = await Task.detached(priority: .userInitiated) { () -> [MapStation]? in
                guard !Task.isCancelled else { return nil }

                // 1. Filter rail stations in memory
                let filteredStations = allRailStations.compactMap { station -> (MapStation, Double)? in
                    let distance = Self.approxMetersDistance(location, station.coordinate)
                    if distance <= radius {
                        return (station, distance)
                    }
                    return nil
                }

                guard !Task.isCancelled else { return nil }

                // 2. Fetch nearby bus stops from SwiftData using a bounding box
                let context = ModelContext(container)
                let deltaLat = radius / 111111.0
                let latRad = location.latitude * .pi / 180.0
                let deltaLon = radius / (111111.0 * max(0.01, cos(latRad)))

                let minLat = location.latitude - deltaLat
                let maxLat = location.latitude + deltaLat
                let minLon = location.longitude - deltaLon
                let maxLon = location.longitude + deltaLon

                let descriptor = FetchDescriptor<StopPointModel>(
                    predicate: #Predicate<StopPointModel> { stop in
                        stop.type == "Bus" &&
                        stop.latitude >= minLat && stop.latitude <= maxLat &&
                        stop.longitude >= minLon && stop.longitude <= maxLon
                    }
                )

                var busStations: [(MapStation, Double)] = []

                do {
                    let busStops = try context.fetch(descriptor)
                    guard !Task.isCancelled else { return nil }

                    // Group bus stops by name and city to form "Bus stations"
                    let grouped = Dictionary(grouping: busStops) { "\($0.name)_\($0.city)" }

                    for (_, stops) in grouped {
                        guard !Task.isCancelled else { return nil }
                        guard let first = stops.first else { continue }
                        let name = first.name

                        let totalLat = stops.reduce(0.0) { $0 + $1.latitude }
                        let totalLon = stops.reduce(0.0) { $0 + $1.longitude }
                        let count = Double(stops.count)
                        let center = CLLocationCoordinate2D(latitude: totalLat / count, longitude: totalLon / count)

                        let distance = Self.approxMetersDistance(location, center)

                        if distance <= radius {
                            let platforms = stops.compactMap { entity -> StopPoint? in
                                let coordinate = CLLocationCoordinate2D(latitude: entity.latitude, longitude: entity.longitude)

                                // Map string to enum
                                let type: TransportType = {
                                    let typeLower = entity.type.lowercased()
                                    if typeLower.contains("metro") { return .metro }
                                    if typeLower.contains("rer") { return .rer }
                                    if typeLower.contains("tram") { return .tram }
                                    if typeLower.contains("transilien") || typeLower.contains("train") { return .transilien }
                                    return .bus
                                }()

                                return StopPoint(
                                    id: entity.physicalStopId,
                                    stopAreaId: entity.stopAreaId,
                                    name: name,
                                    coordinate: coordinate,
                                    type: type,
                                    lineName: entity.lineName
                                )
                            }

                            // Extract lines
                            let lines = Array(Set(platforms.map { $0.lineName })).map { lineName in
                                StationLine(name: lineName, type: .bus)
                            }

                            let busStation = MapStation(
                                id: first.stopAreaId.isEmpty ? first.physicalStopId : first.stopAreaId,
                                name: name,
                                coordinate: center,
                                platforms: platforms,
                                isHub: false,
                                mainType: .bus,
                                lines: lines,
                                city: first.city.isEmpty ? "Paris" : first.city
                            )

                            busStations.append((busStation, distance))
                        }
                    }
                } catch {
                    print("⚠️ CoreData fetch bus stations error: \(error)")
                }

                guard !Task.isCancelled else { return nil }

                // 3. Merge and sort all by distance
                return (filteredStations + busStations).sorted { $0.1 < $1.1 }.map { $0.0 }
            }.value

            guard let self, let merged, !Task.isCancelled else { return }
            self.nearbyStations = merged
            self.isLoading = false
        }
    }
}
