import Combine
import CoreLocation
import Foundation

final class SNCFTrainService: ObservableObject {
    static let shared = SNCFTrainService()

    nonisolated(unsafe) private var stationsByUIC: [String: SNCFStationInfo] = [:]
    nonisolated(unsafe) private var allStationsList: [SNCFStationInfo] = []
    private let registryLock = NSLock()
    private var hasLoadedRegistry = false

    private struct TrainCacheEntry {
        let fetchedAt: Date
        let departures: [Departure]
    }
    private var departureCache: [String: TrainCacheEntry] = [:]
    private let cacheTTL: TimeInterval = 45.0

    private init() {
        loadRegistryIfNeeded()
    }

    nonisolated func loadRegistryIfNeeded() {
        registryLock.lock()
        defer { registryLock.unlock() }
        guard !hasLoadedRegistry else { return }

        let candidateURLs: [URL?] = [
            Bundle.main.url(forResource: "sncf_stations_registry", withExtension: "json"),
            Bundle.main.url(forResource: "sncf_stations_registry", withExtension: "json", subdirectory: "Data"),
            Bundle.main.url(forResource: "sncf_stations_registry", withExtension: "json", subdirectory: "Flow/Data")
        ]

        guard let url = candidateURLs.compactMap({ $0 }).first,
              let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(SNCFStationsRegistryPayload.self, from: data) else {
            print("⚠️ [SNCFTrainService] sncf_stations_registry.json introuvable ou invalide")
            return
        }

        allStationsList = payload.stations
        var byUIC: [String: SNCFStationInfo] = [:]
        for st in payload.stations {
            byUIC[st.uicCode] = st
        }
        stationsByUIC = byUIC
        hasLoadedRegistry = true
        print("✅ [SNCFTrainService] \(payload.stations.count) gares SNCF chargées")
    }

    nonisolated var allStations: [SNCFStationInfo] {
        loadRegistryIfNeeded()
        registryLock.lock()
        defer { registryLock.unlock() }
        return allStationsList
    }

    nonisolated func station(forUIC uic: String) -> SNCFStationInfo? {
        loadRegistryIfNeeded()
        registryLock.lock()
        defer { registryLock.unlock() }
        return stationsByUIC[uic]
    }

    nonisolated func matchingStation(for station: MapStation) -> SNCFStationInfo? {
        loadRegistryIfNeeded()
        if let uic = station.uicCode, !uic.isEmpty, let direct = self.station(forUIC: uic) {
            return direct
        }

        let normName = Self.normalizeName(station.name)
        let stationLoc = CLLocation(latitude: station.latitude, longitude: station.longitude)
        let hasRailOrHub = station.isHub
            || station.lines.contains { [.rer, .transilien, .train, .metro, .tram].contains($0.type) }
            || normName.contains("gare")
            || normName.contains("sncf")
            || normName.contains("montparnasse")
            || normName.contains("saint lazare")
            || normName.contains("austerlitz")
            || normName.contains("saint charles")
            || normName.contains("part dieu")
            || normName.contains("matabiau")
            || normName.contains("marengo")
            || normName.contains("perrache")
            || normName.contains("blancarde")

        let stations = self.allStations
        var bestMatch: (info: SNCFStationInfo, score: Double)?

        for info in stations {
            let infoLoc = CLLocation(latitude: info.lat, longitude: info.lon)
            let dist = stationLoc.distance(from: infoLoc)
            guard dist <= 450.0 else { continue }

            let infoNorm = Self.normalizeName(info.name)
            let aliasMatch = info.aliases?.contains(where: { Self.normalizeName($0) == normName || normName.contains(Self.normalizeName($0)) }) ?? false
            let nameMatch = infoNorm == normName || normName.contains(infoNorm) || infoNorm.contains(normName)

            if nameMatch || aliasMatch {
                let score = dist - 200.0
                if bestMatch == nil || score < bestMatch!.score {
                    bestMatch = (info, score)
                }
            } else if hasRailOrHub && dist <= 240.0 {
                if bestMatch == nil || dist < bestMatch!.score {
                    bestMatch = (info, dist)
                }
            }
        }

        return bestMatch?.info
    }

    func fetchTrainDepartures(for station: SNCFStationInfo, force: Bool = false) async -> [Departure] {
        let queryUICs = Self.expandedUICs(for: station.uicCode)
        let cacheKey = queryUICs

        if !force, let cached = departureCache[cacheKey], Date().timeIntervalSince(cached.fetchedAt) < cacheTTL {
            return cached.departures
        }

        if let serverDeps = await FlowServerService.shared.fetchSNCFDepartures(uic: queryUICs), !serverDeps.isEmpty {
            let mapped = serverDeps.map { dto in
                Departure(
                    displayInformations: DisplayInformations(
                        direction: dto.direction,
                        label: dto.lineCode,
                        code: dto.lineCode,
                        color: (dto.colorHex ?? "006B9E").replacingOccurrences(of: "#", with: ""),
                        commercial_mode: dto.mode,
                        network: dto.network,
                        textColor: (dto.textColorHex ?? "FFFFFF").replacingOccurrences(of: "#", with: ""),
                        name: dto.trainNumber.map { "\(dto.lineCode) \($0)" } ?? dto.lineCode
                    ),
                    stopDateTime: StopDateTime(
                        departureDateTime: dto.departureTime,
                        stopPoint: StopPointRef(id: station.uicCode, name: station.name),
                        platform: dto.platform,
                        trainNumber: dto.trainNumber,
                        delayMinutes: dto.delayMinutes,
                        isCancelled: dto.isCancelled ? true : nil,
                        realtimeStatus: dto.realtimeStatus
                    )
                )
            }
            departureCache[cacheKey] = TrainCacheEntry(fetchedAt: Date(), departures: mapped)
            return mapped
        }

        if let departures = await fetchFromTrainNomade(uics: queryUICs, fallbackStation: station), !departures.isEmpty {
            departureCache[cacheKey] = TrainCacheEntry(fetchedAt: Date(), departures: departures)
            return departures
        }

        let sncfKey = APIKeyStore.shared.key(for: .sncf)
        if !sncfKey.isEmpty, let navitiaDeps = await fetchFromOfficialSNCFNavitia(uic: station.uicCode, apiKey: sncfKey) {
            departureCache[cacheKey] = TrainCacheEntry(fetchedAt: Date(), departures: navitiaDeps)
            return navitiaDeps
        }

        return []
    }

    private func fetchFromTrainNomade(uics: String, fallbackStation: SNCFStationInfo) async -> [Departure]? {
        guard let url = URL(string: "https://api.trainnomade.fr/gare/\(uics).json") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12.0
        request.setValue("FlowApp/1.0 (iOS; Transport)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            let decoded = try JSONDecoder().decode(TrainNomadeStationResponse.self, from: data)
            return Self.mapTrainNomadeResponse(decoded, requestedStation: fallbackStation)
        } catch {
            print("⚠️ [SNCFTrainService] Erreur TrainNomade (\(uics)): \(error.localizedDescription)")
            return nil
        }
    }

    private func fetchFromOfficialSNCFNavitia(uic: String, apiKey: String) async -> [Departure]? {
        guard let url = URL(string: "https://api.sncf.com/v1/coverage/sncf/stop_areas/stop_area:SNCF:\(uic)/departures?data_freshness=realtime&count=30") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12.0
        let authData = Data("\(apiKey):".utf8).base64EncodedString()
        request.setValue("Basic \(authData)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            let decoded = try JSONDecoder().decode(DepartureResponse.self, from: data)
            return decoded.departures
        } catch {
            print("⚠️ [SNCFTrainService] Erreur api.sncf.com (\(uic)): \(error.localizedDescription)")
            return nil
        }
    }

    nonisolated private static func mapTrainNomadeResponse(
        _ payload: TrainNomadeStationResponse,
        requestedStation: SNCFStationInfo
    ) -> [Departure] {
        guard let passages = payload.passages, !passages.isEmpty else { return [] }

        let dayStr = payload.jour ?? DateFormat.parisDayString(from: Date())
        let dayMidnight = DateFormat.parisMidnight(fromDayString: dayStr) ?? Calendar.current.startOfDay(for: Date())
        let nowSecs = Int(Date().timeIntervalSince(dayMidnight))
        let namesByUIC = payload.noms ?? [:]

        var results: [Departure] = []
        for p in passages {
            guard let aimedDep = p.d else { continue }
            let delaySecs = p.rd ?? 0
            let expectedDep = aimedDep + delaySecs
            if expectedDep < (nowSecs - 120) {
                continue
            }

            let trainNum = p.n ?? ""
            let brand = resolveTrainBrand(pr: p.pr, trainNumber: trainNum)
            let destName = (p.de.flatMap { namesByUIC[$0] }) ?? "Terminus"
            let originName = (p.o.flatMap { namesByUIC[$0] }) ?? ""
            let directionText = destName

            let depDate = dayMidnight.addingTimeInterval(TimeInterval(expectedDep))
            let navitiaTime = DateFormat.navitia.string(from: depDate)
            let delayMin: Int? = delaySecs >= 60 ? (delaySecs / 60) : nil
            let isCancelled = (p.an == 1 || p.x == 1)
            let cleanTrack = p.v?.trimmingCharacters(in: .whitespacesAndNewlines)

            let info = DisplayInformations(
                direction: directionText,
                label: brand.badgeLabel,
                code: brand.badgeLabel,
                color: brand.colorHex,
                commercial_mode: brand.commercialMode,
                network: originName.isEmpty ? "SNCF" : "SNCF • \(originName)",
                textColor: brand.textColorHex,
                name: trainNum.isEmpty ? brand.commercialMode : "\(brand.commercialMode) \(trainNum)",
                headsign: trainNum.isEmpty ? nil : trainNum
            )

            let stopDateTime = StopDateTime(
                departureDateTime: navitiaTime,
                stopPoint: StopPointRef(
                    id: "stop_area:SNCF:\(p.s ?? requestedStation.uicCode)",
                    name: requestedStation.name
                ),
                platform: cleanTrack?.isEmpty == false ? cleanTrack : nil,
                trainNumber: trainNum.isEmpty ? nil : trainNum,
                delayMinutes: delayMin,
                isCancelled: isCancelled,
                realtimeStatus: isCancelled ? "Supprimé" : (delayMin != nil ? "Retard +\(delayMin!) min" : (p.p == 1 ? "À l'heure" : nil))
            )

            results.append(Departure(displayInformations: info, stopDateTime: stopDateTime))
        }

        return results.sorted { $0.stopDateTime.departureDateTime < $1.stopDateTime.departureDateTime }
    }

    nonisolated private static func resolveTrainBrand(pr: String?, trainNumber: String) -> (badgeLabel: String, commercialMode: String, colorHex: String, textColorHex: String) {
        let numInt = Int(trainNumber) ?? 0
        switch pr {
        case "highSpeedRail":
            if (7600...7999).contains(numInt) || (4200...4299).contains(numInt) {
                return ("OUIGO", "OUIGO", "E60075", "FFFFFF")
            }
            if (9200...9299).contains(numInt) {
                return ("LYRIA", "TGV Lyria", "D11D47", "FFFFFF")
            }
            return ("TGV", "TGV INOUI", "930C38", "FFFFFF")
        case "interregionalRail", "longDistance":
            return ("IC", "Intercités", "82BE00", "FFFFFF")
        case "suburbanRailway":
            return ("TER", "TER", "004494", "FFFFFF")
        case "tramTrain":
            return ("TT", "Tram-Train", "0055A4", "FFFFFF")
        default:
            return ("TER", "TER", "004494", "FFFFFF")
        }
    }

    nonisolated private static func expandedUICs(for uic: String) -> String {
        switch uic {
        case "87686006": return "87686006"
        case "87271007": return "87271007"
        default: return uic
        }
    }

    nonisolated private static func normalizeName(_ raw: String) -> String {
        raw.lowercased()
            .folding(options: .diacriticInsensitive, locale: .current)
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "'", with: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

nonisolated private struct TrainNomadeStationResponse: Decodable, Sendable {
    let jour: String?
    let noms: [String: String]?
    let passages: [TrainNomadePassage]?
}

nonisolated private struct TrainNomadePassage: Decodable, Sendable {
    let n: String?
    let d: Int?
    let a: Int?
    let rd: Int?
    let ra: Int?
    let v: String?
    let p: Int?
    let pr: String?
    let an: Int?
    let x: Int?
    let o: String?
    let de: String?
    let s: String?
}
