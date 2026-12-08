import Foundation
import MapKit

nonisolated struct StationExit: Codable, Identifiable, Sendable {
    var id: String { exit_id }
    let exit_id: String
    let exit_number: Int?
    let exit_name: String?
    let is_entry: Bool
    let is_exit: Bool
    let operatorName: String?
    let coordinates: ExitCoordinates?
    let stations: [ExitStation]?
    
    struct ExitCoordinates: Codable, Sendable {
        let lat: Double
        let lon: Double
    }
    
    struct ExitStation: Codable, Sendable {
        let id: String
        let name: String
        let town: String?
        let postal_code: String?
        let type: String?
    }
    
    enum CodingKeys: String, CodingKey {
        case exit_id
        case exit_number
        case exit_name
        case is_entry
        case is_exit
        case operatorName = "operator"
        case coordinates
        case stations
    }
}

class ExitMarkerAnnotation: NSObject, MKAnnotation {
    let coordinate: CLLocationCoordinate2D
    let title: String?
    let subtitle: String?
    let isEntry: Bool
    let exitId: String?
    let exitNumber: Int?
    let exitName: String?
    let isJourneyExit: Bool
    
    init(
        coordinate: CLLocationCoordinate2D,
        title: String?,
        subtitle: String?,
        isEntry: Bool,
        exitId: String? = nil,
        exitNumber: Int? = nil,
        exitName: String? = nil,
        isJourneyExit: Bool = false
    ) {
        self.coordinate = coordinate
        self.title = title
        self.subtitle = subtitle
        self.isEntry = isEntry
        self.exitId = exitId
        self.exitNumber = exitNumber
        self.exitName = exitName
        self.isJourneyExit = isJourneyExit
    }
}

nonisolated final class StationExitsService: @unchecked Sendable {
    static let shared = StationExitsService()

    private let lock = NSLock()
    private var isLoaded = false
    private(set) var allExits: [StationExit] = []
    private var exitsByStationId: [String: [StationExit]] = [:]

    private init() {}

    func preloadAsync() {
        Task.detached(priority: .utility) {
            self.loadExitsIfNeeded()
        }
    }

    private func loadExitsIfNeeded() {
        lock.lock()
        let alreadyLoaded = isLoaded
        lock.unlock()
        if alreadyLoaded { return }

        var loadedExits: [StationExit] = []
        var loadedMap: [String: [StationExit]] = [:]
        var foundData: Data? = nil

        // 1. Try Bundle main
        if let bundleUrl = Bundle.main.url(forResource: "station_exits_registry", withExtension: "json") {
            foundData = try? Data(contentsOf: bundleUrl)
        }

        // 2. Fallback path for Simulator / Previews
        if foundData == nil {
            let fallbackPaths = [
                "/Users/antoinebleuze/Documents/projet xcode/Flow/Flow/Data/station_exits_registry.json",
                "/Users/antoinebleuze/Documents/projet xcode/Flow/Flow/station_exits_registry.json",
                "/Users/antoinebleuze/Documents/projet xcode/Flow/station_exits_registry.json"
            ]
            for path in fallbackPaths where FileManager.default.fileExists(atPath: path) {
                foundData = try? Data(contentsOf: URL(fileURLWithPath: path))
                if foundData != nil { break }
            }
        }

        if let data = foundData {
            do {
                let exits = try JSONDecoder().decode([StationExit].self, from: data)
                var map: [String: [StationExit]] = [:]
                map.reserveCapacity(exits.count / 2)
                for exit in exits {
                    if let stations = exit.stations {
                        for station in stations {
                            map[station.id, default: []].append(exit)
                        }
                    }
                }
                loadedExits = exits
                loadedMap = map
                print("✅ Loaded \(exits.count) exits, mapped to \(map.count) station IDs.")
            } catch {
                print("❌ Error decoding station_exits_registry.json: \(error)")
            }
        } else {
            print("❌ station_exits_registry.json NOT found anywhere!")
        }

        lock.lock()
        if !isLoaded {
            self.allExits = loadedExits
            self.exitsByStationId = loadedMap
            self.isLoaded = true
        }
        lock.unlock()
    }

    private func snapshot() -> (all: [StationExit], byStation: [String: [StationExit]]) {
        loadExitsIfNeeded()
        lock.lock()
        let result = (allExits, exitsByStationId)
        lock.unlock()
        return result
    }

    func exitsForStation(id: String) -> [StationExit] {
        let (_, map) = snapshot()
        let cleanId = id.replacingOccurrences(of: "stop_area:IDFM:", with: "")
                        .replacingOccurrences(of: "stop_area:", with: "")
                        .replacingOccurrences(of: "stop_point:IDFM:", with: "")
                        .replacingOccurrences(of: "stop_point:", with: "")
                        .replacingOccurrences(of: "stop:IDFM:", with: "")
                        .replacingOccurrences(of: "stop:", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
        return map[cleanId] ?? []
    }

    func exits(for station: MapStation) -> [StationExit] {
        var candidateIds = Set<String>()
        candidateIds.insert(station.id)
        for platform in station.platforms where !platform.stopAreaId.isEmpty {
            candidateIds.insert(platform.stopAreaId)
        }

        var seenExitIds = Set<String>()
        var result: [StationExit] = []
        for rawId in candidateIds {
            for exit in exitsForStation(id: rawId) where seenExitIds.insert(exit.exit_id).inserted {
                result.append(exit)
            }
        }
        return result
    }

    func exits(in region: MKCoordinateRegion) -> [StationExit] {
        let (all, _) = snapshot()
        let minLat = region.center.latitude - region.span.latitudeDelta / 2
        let maxLat = region.center.latitude + region.span.latitudeDelta / 2
        let minLon = region.center.longitude - region.span.longitudeDelta / 2
        let maxLon = region.center.longitude + region.span.longitudeDelta / 2

        return all.filter { exit in
            guard let coords = exit.coordinates else { return false }
            return coords.lat >= minLat && coords.lat <= maxLat &&
                   coords.lon >= minLon && coords.lon <= maxLon
        }
    }

    private static func approxSquaredMeters(
        lat1: Double, lon1: Double,
        lat2: Double, lon2: Double,
        cosLat: Double
    ) -> Double {
        let dLat = (lat1 - lat2) * 111_319.5
        let dLon = (lon1 - lon2) * 111_319.5 * cosLat
        return dLat * dLat + dLon * dLon
    }

    func closestExit(to coordinate: CLLocationCoordinate2D, stationId: String? = nil, stationName: String? = nil) -> StationExit? {
        let candidates: [StationExit] = if let stationId {
            exitsForStation(id: stationId)
        } else {
            snapshot().all
        }
        let cosLat = max(0.01, cos(coordinate.latitude * .pi / 180.0))
        var best: StationExit?
        var bestDistSq = Double.infinity
        for candidate in candidates where candidate.is_exit {
            guard let c = candidate.coordinates else { continue }
            let dSq = Self.approxSquaredMeters(lat1: coordinate.latitude, lon1: coordinate.longitude, lat2: c.lat, lon2: c.lon, cosLat: cosLat)
            if dSq < bestDistSq {
                bestDistSq = dSq
                best = candidate
            }
        }
        return best
    }

    func closestEntry(to coordinate: CLLocationCoordinate2D, stationId: String? = nil, stationName: String? = nil) -> StationExit? {
        let candidates: [StationExit] = if let stationId {
            exitsForStation(id: stationId)
        } else {
            snapshot().all
        }
        let cosLat = max(0.01, cos(coordinate.latitude * .pi / 180.0))
        var best: StationExit?
        var bestDistSq = Double.infinity
        for candidate in candidates where candidate.is_entry {
            guard let c = candidate.coordinates else { continue }
            let dSq = Self.approxSquaredMeters(lat1: coordinate.latitude, lon1: coordinate.longitude, lat2: c.lat, lon2: c.lon, cosLat: cosLat)
            if dSq < bestDistSq {
                bestDistSq = dSq
                best = candidate
            }
        }
        return best
    }
}
