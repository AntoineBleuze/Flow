import CoreLocation
import Foundation

final class StationPlatformService {
    static let shared = StationPlatformService()

    nonisolated(unsafe) private var bundledByUIC: [String: StationPlatformsRecord] = [:]
    nonisolated(unsafe) private var runtimeCacheByUIC: [String: [StationPlatformGeometry]] = [:]
    private let lock = NSLock()
    private var hasLoadedBundle = false

    private init() {
        loadBundledPlatformsIfNeeded()
    }

    nonisolated private func loadBundledPlatformsIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        guard !hasLoadedBundle else { return }

        let candidates: [URL?] = [
            Bundle.main.url(forResource: "sncf_station_platforms", withExtension: "json"),
            Bundle.main.url(forResource: "sncf_station_platforms", withExtension: "json", subdirectory: "Data"),
            Bundle.main.url(forResource: "sncf_station_platforms", withExtension: "json", subdirectory: "Flow/Data")
        ]

        guard let url = candidates.compactMap({ $0 }).first,
              let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(StationPlatformsRegistryPayload.self, from: data) else {
            print("⚠️ [StationPlatformService] sncf_station_platforms.json introuvable")
            return
        }

        var map: [String: StationPlatformsRecord] = [:]
        for st in payload.stations {
            map[st.uicCode] = st
        }
        bundledByUIC = map
        hasLoadedBundle = true
        print("✅ [StationPlatformService] Plans des quais pré-chargés pour \(map.count) grandes gares")
    }

    nonisolated func cachedPlatforms(forUIC uic: String) -> [StationPlatformGeometry]? {
        loadBundledPlatformsIfNeeded()
        lock.lock()
        if let bundled = bundledByUIC[uic] {
            lock.unlock()
            return bundled.platforms
        }
        if let runtime = runtimeCacheByUIC[uic] {
            lock.unlock()
            return runtime
        }
        lock.unlock()

        if let diskCached = loadFromDiskCache(uic: uic) {
            lock.lock()
            runtimeCacheByUIC[uic] = diskCached
            lock.unlock()
            return diskCached
        }
        return nil
    }

    func platforms(for station: SNCFStationInfo) async -> [StationPlatformGeometry] {
        if let cached = cachedPlatforms(forUIC: station.uicCode), !cached.isEmpty {
            return cached
        }

        var fetched = await fetchFromOverpass(lat: station.lat, lon: station.lon, uic: station.uicCode)
        if fetched.isEmpty {
            fetched = await fetchFromSNCFListeDesQuais(lat: station.lat, lon: station.lon, uic: station.uicCode)
        }
        if !fetched.isEmpty {
            lock.lock()
            runtimeCacheByUIC[station.uicCode] = fetched
            lock.unlock()
            saveToDiskCache(fetched, uic: station.uicCode)
        }
        return fetched
    }

    nonisolated static func matchesTrackRef(_ platform: StationPlatformGeometry, queryRef: String?) -> Bool {
        guard let rawQuery = queryRef?.trimmingCharacters(in: .whitespacesAndNewlines), !rawQuery.isEmpty else {
            return false
        }
        let cleaned = normalizeTrackToken(rawQuery)
        guard !cleaned.isEmpty else { return false }

        for ref in platform.refs {
            if normalizeTrackToken(ref) == cleaned {
                return true
            }
        }
        if normalizeTrackToken(platform.label) == cleaned {
            return true
        }
        return false
    }

    nonisolated static func normalizeTrackToken(_ raw: String) -> String {
        raw.uppercased()
            .replacingOccurrences(of: "VOIE", with: "")
            .replacingOccurrences(of: "QUAI", with: "")
            .replacingOccurrences(of: "TRACK", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private func diskCacheURL(uic: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("sncf_platforms_\(uic).json")
    }

    nonisolated private func loadFromDiskCache(uic: String) -> [StationPlatformGeometry]? {
        let url = diskCacheURL(uic: uic)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([StationPlatformGeometry].self, from: data)
    }

    nonisolated private func saveToDiskCache(_ platforms: [StationPlatformGeometry], uic: String) {
        let url = diskCacheURL(uic: uic)
        if let data = try? JSONEncoder().encode(platforms) {
            try? data.write(to: url)
        }
    }

    private func fetchFromOverpass(lat: Double, lon: Double, uic: String) async -> [StationPlatformGeometry] {
        let query = """
        [out:json][timeout:12];
        (
          way["railway"="platform"](around:420,\(lat),\(lon));
          way["public_transport"="platform"]["train"="yes"](around:420,\(lat),\(lon));
          way["public_transport"="platform"]["railway"="platform"](around:420,\(lat),\(lon));
        );
        out center geom;
        """
        let endpoints = [
            "https://overpass-api.de/api/interpreter",
            "https://overpass.kumi.systems/api/interpreter"
        ]

        for endpoint in endpoints {
            guard let url = URL(string: endpoint),
                  let bodyData = ("data=" + (query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")).data(using: .utf8) else {
                continue
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = bodyData
            request.timeoutInterval = 12.0
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue("FlowApp/1.0 (iOS)", forHTTPHeaderField: "User-Agent")

            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    continue
                }
                let decoded = try JSONDecoder().decode(OverpassResponse.self, from: data)
                let parsed = Self.convertOverpassElements(decoded.elements)
                if !parsed.isEmpty {
                    print("✅ [StationPlatformService] Overpass: \(parsed.count) quais récupérés pour UIC \(uic)")
                    return parsed
                }
            } catch {
                continue
            }
        }
        return []
    }

    private func fetchFromSNCFListeDesQuais(lat: Double, lon: Double, uic: String) async -> [StationPlatformGeometry] {
        let query = "https://ressources.data.sncf.com/api/explore/v2.1/catalog/datasets/liste-des-quais/records?where=within_distance(geo_point_2d,geom'POINT(\(lon)%20\(lat))',700m)&limit=40"
        guard let url = URL(string: query) else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10.0
        req.setValue("FlowApp/1.0 (iOS)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return [] }
            let decoded = try JSONDecoder().decode(SNCFQuaisResponse.self, from: data)
            return decoded.results.enumerated().compactMap { idx, q in
                guard let center = q.geoPoint2d,
                      let coords = q.geoShape?.geometry?.firstLineString,
                      coords.count >= 2 else { return nil }
                let rawLabel = (q.libelle ?? q.codeVoie ?? "Quai SNCF").trimmingCharacters(in: .whitespacesAndNewlines)
                let cleaned = rawLabel.replacingOccurrences(of: "Quai ", with: "", options: .caseInsensitive)
                    .replacingOccurrences(of: "Voie ", with: "", options: .caseInsensitive)
                let refs = Self.parseRefs(cleaned)
                return StationPlatformGeometry(
                    id: "sncf_quai_\(uic)_\(idx)",
                    label: rawLabel,
                    refs: refs,
                    level: nil,
                    isPolygon: false,
                    center: CityCenterDTO(lat: center.lat, lon: center.lon),
                    coordinates: coords
                )
            }
        } catch {
            return []
        }
    }

    nonisolated private static func convertOverpassElements(_ elements: [OverpassElement]) -> [StationPlatformGeometry] {
        var result: [StationPlatformGeometry] = []
        for elem in elements {
            guard let geom = elem.geometry, geom.count >= 2 else { continue }
            let rawRef = elem.tags?["local_ref"] ?? elem.tags?["ref"] ?? elem.tags?["name"] ?? ""
            let refs = parseRefs(rawRef)
            let label = refs.isEmpty
                ? (elem.tags?["name"] ?? "Quai")
                : "Voie \(refs.joined(separator: " / "))"
            let coords = geom.map { [$0.lon, $0.lat] }
            let centerLat = elem.center?.lat ?? (geom.map(\.lat).reduce(0, +) / Double(geom.count))
            let centerLon = elem.center?.lon ?? (geom.map(\.lon).reduce(0, +) / Double(geom.count))
            let isClosed = geom.count >= 4 && abs(geom.first!.lat - geom.last!.lat) < 0.00001 && abs(geom.first!.lon - geom.last!.lon) < 0.00001
            let isPolygon = isClosed || elem.tags?["area"] == "yes"

            result.append(
                StationPlatformGeometry(
                    id: "osm_\(elem.type)_\(elem.id)",
                    label: label,
                    refs: refs,
                    level: elem.tags?["level"],
                    isPolygon: isPolygon,
                    center: CityCenterDTO(lat: centerLat, lon: centerLon),
                    coordinates: coords
                )
            )
        }
        return result
    }

    nonisolated private static func parseRefs(_ raw: String) -> [String] {
        guard !raw.isEmpty else { return [] }
        let separators = CharacterSet(charactersIn: ";,/|")
        return raw.components(separatedBy: separators)
            .map { normalizeTrackToken($0) }
            .filter { !$0.isEmpty && $0.count <= 8 }
    }
}

nonisolated private struct OverpassResponse: Decodable, Sendable {
    let elements: [OverpassElement]
}

nonisolated private struct OverpassElement: Decodable, Sendable {
    let type: String
    let id: Int64
    let center: OverpassPoint?
    let geometry: [OverpassPoint]?
    let tags: [String: String]?
}

nonisolated private struct OverpassPoint: Decodable, Sendable {
    let lat: Double
    let lon: Double
}

nonisolated private struct SNCFQuaisResponse: Decodable, Sendable {
    let results: [SNCFQuaiRecord]
}

nonisolated private struct SNCFQuaiRecord: Decodable, Sendable {
    let libelle: String?
    let codeVoie: String?
    let geoPoint2d: OverpassPoint?
    let geoShape: SNCFQuaiShape?

    enum CodingKeys: String, CodingKey {
        case libelle
        case codeVoie = "code_voie"
        case geoPoint2d = "geo_point_2d"
        case geoShape = "geo_shape"
    }
}

nonisolated private struct SNCFQuaiShape: Decodable, Sendable {
    let geometry: SNCFQuaiGeometry?
}

nonisolated private struct SNCFQuaiGeometry: Decodable, Sendable {
    let type: String?
    let coordinates: SNCFQuaiCoords?

    var firstLineString: [[Double]]? {
        coordinates?.firstLineString
    }
}

nonisolated private enum SNCFQuaiCoords: Decodable, Sendable {
    case line([[Double]])
    case multi([[[Double]]])

    var firstLineString: [[Double]]? {
        switch self {
        case .line(let pts): return pts
        case .multi(let lines): return lines.first
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let line = try? container.decode([[Double]].self) {
            self = .line(line)
        } else if let multi = try? container.decode([[[Double]]].self) {
            self = .multi(multi)
        } else {
            self = .line([])
        }
    }
}
