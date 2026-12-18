import Combine
import CoreLocation
import Foundation

final class RegionalTransitService {
    static let shared = RegionalTransitService()

    private let lock = NSLock()
    nonisolated(unsafe) private var cityPayloads: [FlowCityId: CityNetworkPayload] = [:]
    nonisolated(unsafe) private var gtfsFeedCache: [String: (date: Date, feed: GTFSRealtimeParser.FeedMessage)] = [:]
    private let feedCacheTTL: TimeInterval = 25.0

    private init() {}

    nonisolated func loadPayload(for city: FlowCityId) -> CityNetworkPayload? {
        guard let resourceName = city.resourceFileName else { return nil }
        lock.lock()
        if let existing = cityPayloads[city] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let candidates: [URL?] = [
            Bundle.main.url(forResource: resourceName, withExtension: "json"),
            Bundle.main.url(forResource: resourceName, withExtension: "json", subdirectory: "Cities"),
            Bundle.main.url(forResource: resourceName, withExtension: "json", subdirectory: "Data/Cities"),
            Bundle.main.url(forResource: resourceName, withExtension: "json", subdirectory: "Flow/Data/Cities")
        ]

        guard let url = candidates.compactMap({ $0 }).first,
              let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(CityNetworkPayload.self, from: data) else {
            print("⚠️ [RegionalTransitService] Impossible de charger \(resourceName).json")
            return nil
        }

        lock.lock()
        cityPayloads[city] = payload
        lock.unlock()
        return payload
    }

    nonisolated static func mapMode(_ raw: String) -> TransportType {
        switch raw.lowercased() {
        case "metro": return .metro
        case "tram": return .tram
        case "rer": return .rer
        case "transilien": return .transilien
        case "train": return .train
        case "cable": return .cable
        default: return .bus
        }
    }

    nonisolated func baseTrafficLines(for city: FlowCityId) -> [TransportLine] {
        guard let payload = loadPayload(for: city) else { return [] }
        return payload.lines.map { dto in
            let type = Self.mapMode(dto.mode)
            return TransportLine(
                type: type,
                lineId: dto.code,
                navitiaId: dto.id,
                status: .normal,
                trafficInfos: [],
                colorHex: dto.colorHex.replacingOccurrences(of: "#", with: ""),
                textColorHex: (dto.textColorHex ?? "FFFFFF").replacingOccurrences(of: "#", with: ""),
                cityId: city
            )
        }
    }

    func fetchDepartures(
        city: FlowCityId,
        stopIds: [String],
        stationName: String? = nil
    ) async -> [Departure] {
        let payload = loadPayload(for: city)
        let cleanStopIds = stopIds.map { Self.stripRegionalPrefix($0) }
        let stopSet = Set(cleanStopIds)

        if city != .paris,
           let serverDeps = await FlowServerService.shared.fetchRegionalDepartures(
               city: city,
               stopIds: cleanStopIds,
               stationName: stationName
           ),
           !serverDeps.isEmpty {
            let lineLookup = Self.buildLineLookup(payload)
            return serverDeps.map { dto in
                let matchedLine = Self.resolveLine(routeId: dto.routeId, lookup: lineLookup)
                    ?? lineLookup[dto.lineCode.uppercased()]
                let code = matchedLine?.code ?? dto.lineCode
                let modeStr = Self.navitiaModeName(for: matchedLine?.mode ?? dto.mode)
                let colorHex = (matchedLine?.colorHex ?? dto.colorHex ?? "008B5E").replacingOccurrences(of: "#", with: "")
                let textHex = (matchedLine?.textColorHex ?? dto.textColorHex ?? "FFFFFF").replacingOccurrences(of: "#", with: "")
                let dirLabel = dto.direction.isEmpty ? (matchedLine?.name ?? "Ligne \(code)") : dto.direction
                return Departure(
                    displayInformations: DisplayInformations(
                        direction: dirLabel,
                        label: code,
                        code: code,
                        color: colorHex,
                        commercial_mode: modeStr,
                        network: dto.network.isEmpty ? city.shortNetworkBadge : dto.network,
                        textColor: textHex,
                        name: matchedLine?.name ?? code
                    ),
                    stopDateTime: StopDateTime(
                        departureDateTime: dto.departureTime,
                        stopPoint: nil,
                        platform: dto.platform,
                        trainNumber: dto.trainNumber,
                        delayMinutes: dto.delayMinutes,
                        isCancelled: dto.isCancelled ? true : nil,
                        realtimeStatus: dto.realtimeStatus
                    )
                )
            }
        }

        switch city {
        case .paris:
            return []
        case .rennes:
            return await fetchRennesDepartures(stopIds: cleanStopIds, payload: payload)
        case .bordeaux:
            return await fetchGTFSRTDepartures(
                cacheKey: "bordeaux_tu",
                url: "https://bdx.mecatran.com/utw/ws/gtfsfeed/realtime/bordeaux?apiKey=opendata-bordeaux-metropole-flux-gtfs-rt",
                stopIds: stopSet,
                payload: payload,
                networkName: "TBM"
            )
        case .toulouse:
            let tisseoKey = APIKeyStore.shared.key(for: .tisseo)
            if !tisseoKey.isEmpty, let apiDeps = await fetchTisseoAPIv2Departures(stopIds: cleanStopIds, apiKey: tisseoKey, payload: payload), !apiDeps.isEmpty {
                return apiDeps
            }
            return await fetchGTFSRTDepartures(
                cacheKey: "toulouse_tu",
                url: "https://api.tisseo.fr/opendata/gtfsrt/GtfsRt.pb",
                stopIds: stopSet,
                payload: payload,
                networkName: "Tisséo"
            )
        case .nantes:
            return await fetchGTFSRTDepartures(
                cacheKey: "nantes_tu",
                url: "https://proxy.transport.data.gouv.fr/resource/naolib-nantes-gtfs-rt-trip-update",
                stopIds: stopSet,
                payload: payload,
                networkName: "Naolib"
            )
        case .montpellier:
            return await fetchGTFSRTDepartures(
                cacheKey: "montpellier_tu",
                url: "https://gtfsproxy.e-tam.fr/COMMON/TripUpdate.pb",
                stopIds: stopSet,
                payload: payload,
                networkName: "TaM"
            )
        case .nice:
            return await fetchGTFSRTDepartures(
                cacheKey: "nice_tu",
                url: "https://ara-api.enroute.mobi/rla/gtfs/trip-updates",
                stopIds: stopSet,
                payload: payload,
                networkName: "Lignes d'Azur"
            )
        case .toulon:
            return await fetchGTFSRTDepartures(
                cacheKey: "toulon_tu",
                url: "https://feed-rdtpm-toulon.ratpdev.com/TripUpdate/GTFS-RT",
                stopIds: stopSet,
                payload: payload,
                networkName: "Réseau Mistral"
            )
        case .lille:
            let ogcDeps = await fetchLilleOGCDepartures(stopIds: stopSet, stationName: stationName, payload: payload)
            if !ogcDeps.isEmpty { return ogcDeps }
            return await fetchGTFSRTDepartures(
                cacheKey: "lille_tu",
                url: "https://proxy.transport.data.gouv.fr/resource/ilevia-lille-gtfs-rt",
                stopIds: stopSet,
                payload: payload,
                networkName: "ilévia"
            )
        case .marseille:
            return await fetchMarseilleDepartures(stopIds: cleanStopIds, payload: payload)
        case .strasbourg:
            let ctsToken = APIKeyStore.shared.key(for: .cts)
            guard !ctsToken.isEmpty else { return [] }
            return await fetchCTSSIRIDepartures(stopIds: cleanStopIds, token: ctsToken, payload: payload)
        case .lyon:
            let tclCreds = APIKeyStore.shared.key(for: .tcl)
            guard !tclCreds.isEmpty else { return [] }
            return await fetchLyonSIRIDepartures(stopIds: cleanStopIds, credentials: tclCreds, payload: payload)
        }
    }

    func fetchTrafficLines(for city: FlowCityId) async -> [TransportLine] {
        var lines = baseTrafficLines(for: city)
        guard !lines.isEmpty else { return [] }
        let payload = loadPayload(for: city)

        if city != .paris,
           let serverAlerts = await FlowServerService.shared.fetchRegionalTraffic(city: city) {
            let lineLookup = Self.buildLineLookup(payload)
            for al in serverAlerts {
                let status: LineStatus = al.severity == "blocked" ? .interrupted : .disrupted
                let info = TrafficInfo(
                    id: al.id.isEmpty ? UUID().uuidString : al.id,
                    title: al.title.isEmpty ? "Info Trafic" : al.title,
                    message: al.message.isEmpty ? al.title : al.message,
                    period: .active,
                    severity: status,
                    startTime: nil,
                    endTime: nil,
                    impactedStops: nil,
                    impactedSection: nil
                )
                let candidates = al.routeIds + al.lineCodes
                for rawId in candidates {
                    let matchedCode = Self.resolveLine(routeId: rawId, lookup: lineLookup)?.code ?? Self.cleanRouteCode(rawId)
                    for idx in lines.indices where lines[idx].lineId.caseInsensitiveCompare(matchedCode) == .orderedSame {
                        if status < lines[idx].status {
                            lines[idx].status = status
                        }
                        if !lines[idx].trafficInfos.contains(where: { $0.id == info.id }) {
                            lines[idx].trafficInfos.append(info)
                        }
                    }
                }
            }
            return lines
        }

        switch city {
        case .paris:
            return []
        case .rennes:
            await applyRennesAlerts(to: &lines, payload: payload)
        case .bordeaux:
            await applyGTFSRTAlerts(
                to: &lines,
                cacheKey: "bordeaux_alerts",
                url: "https://bdx.mecatran.com/utw/ws/gtfsfeed/alerts/bordeaux?apiKey=opendata-bordeaux-metropole-flux-gtfs-rt",
                payload: payload
            )
        case .toulouse:
            await applyGTFSRTAlerts(
                to: &lines,
                cacheKey: "toulouse_alerts",
                url: "https://api.tisseo.fr/opendata/gtfsrt/Alert.pb",
                payload: payload
            )
        case .nantes:
            await applyGTFSRTAlerts(
                to: &lines,
                cacheKey: "nantes_alerts",
                url: "https://proxy.transport.data.gouv.fr/resource/naolib-nantes-gtfs-rt-alerts",
                payload: payload
            )
        case .montpellier:
            await applyGTFSRTAlerts(
                to: &lines,
                cacheKey: "montpellier_alerts",
                url: "https://gtfsproxy.e-tam.fr/COMMON/Alert.pb",
                payload: payload
            )
        case .marseille:
            await applyGTFSRTAlerts(
                to: &lines,
                cacheKey: "marseille_alerts",
                url: "https://api-mobilite.rbgl.fr/api/v1/RTM/getServiceAlerts",
                payload: payload
            )
        case .lille:
            await applyLilleAlerts(to: &lines)
        case .strasbourg:
            let ctsToken = APIKeyStore.shared.key(for: .cts)
            if !ctsToken.isEmpty {
                await applyCTSSIRIAlerts(to: &lines, token: ctsToken)
            }
        case .lyon:
            let tclCreds = APIKeyStore.shared.key(for: .tcl)
            if !tclCreds.isEmpty {
                await applyLyonSIRIAlerts(to: &lines, credentials: tclCreds)
            }
        case .nice:
            break
        case .toulon:
            await applyGTFSRTAlerts(
                to: &lines,
                cacheKey: "toulon_alerts",
                url: "https://notify.ratpdev.com/api/networks/RD%20TPM/alerts/gtfsrt",
                payload: payload
            )
        }

        return lines
    }

    // MARK: - Véhicules temps réel régionaux (métro / tram / câble)

    /// Enrichit les courses temps réel régionales avec les noms/coordonnées exactes des stations et les couleurs officielles de la ville.
    /// Exclut les lignes bus pour n'afficher que métro, tram, câble et trains.
    nonisolated func enrichRegionalLiveTrains(_ trains: [ServerLiveTrainDTO], for city: FlowCityId) -> [ServerLiveTrainDTO] {
        guard city != .paris, let payload = loadPayload(for: city) else { return trains }

        let lineLookup = Self.buildLineLookup(payload)
        var stationByStopId: [String: CityStationDTO] = [:]
        stationByStopId.reserveCapacity(payload.stations.count * 2)
        for st in payload.stations {
            stationByStopId[st.id] = st
            stationByStopId[Self.normalizeStopId(st.id)] = st
            for sid in st.stopIds {
                let clean = Self.stripRegionalPrefix(sid)
                stationByStopId[clean] = st
                stationByStopId[Self.normalizeStopId(clean)] = st
            }
        }

        var enriched: [ServerLiveTrainDTO] = []
        enriched.reserveCapacity(trains.count)

        for train in trains {
            let matchedLine = Self.resolveLine(routeId: train.lineCode, lookup: lineLookup)
            let resolvedCode = matchedLine?.code ?? train.lineCode
            let resolvedType: TransportType = matchedLine.map { Self.mapMode($0.mode) } ?? {
                switch train.transportType.lowercased() {
                case "metro": return .metro
                case "tram": return .tram
                case "cable": return .cable
                case "rer": return .rer
                case "train", "tgv", "ter", "ouigo", "ic": return .train
                default: return .bus
                }
            }()

            // Ne garder que métro / tram / câble / ferré (hors bus)
            guard resolvedType != .bus else { continue }

            let serverTypeStr: String = {
                switch resolvedType {
                case .metro: return "metro"
                case .tram: return "tram"
                case .cable: return "cable"
                case .rer: return "rer"
                case .train, .transilien: return "train"
                case .bus: return "bus"
                }
            }()

            let resolvedHex = CityCharter.resolveColors(name: resolvedCode, type: resolvedType, city: city).bgHex

            var mappedStops: [VehicleJourneyStop] = []
            mappedStops.reserveCapacity(train.stops.count)
            for st in train.stops {
                let stMatch = stationByStopId[st.id]
                    ?? stationByStopId[Self.normalizeStopId(st.id)]
                    ?? st.stopAreaId.flatMap { stationByStopId[$0] ?? stationByStopId[Self.normalizeStopId($0)] }
                if let stMatch {
                    mappedStops.append(
                        VehicleJourneyStop(
                            id: st.id,
                            stopAreaId: st.stopAreaId ?? stMatch.id,
                            name: stMatch.name,
                            lat: st.lat ?? stMatch.lat,
                            lon: st.lon ?? stMatch.lon,
                            arrivalTime: st.arrivalTime,
                            departureTime: st.departureTime,
                            baseArrivalTime: st.baseArrivalTime,
                            baseDepartureTime: st.baseDepartureTime,
                            skippedStop: st.skippedStop,
                            deletedStop: st.deletedStop
                        )
                    )
                } else if st.lat != nil && st.lon != nil {
                    mappedStops.append(st)
                }
            }

            guard mappedStops.count >= 2 else { continue }
            let origin = mappedStops.first?.name ?? train.originName
            let terminus = (train.terminusName.isEmpty || train.terminusName == train.stops.last?.id)
                ? (mappedStops.last?.name ?? train.terminusName)
                : train.terminusName

            enriched.append(
                ServerLiveTrainDTO(
                    id: train.id,
                    vehicleJourneyId: train.vehicleJourneyId,
                    lineCode: resolvedCode,
                    transportType: serverTypeStr,
                    colorHex: resolvedHex,
                    missionCode: train.missionCode,
                    originName: origin,
                    terminusName: terminus,
                    departureTime: train.departureTime ?? mappedStops.first?.departureTime,
                    arrivalTime: train.arrivalTime ?? mappedStops.last?.arrivalTime,
                    theoreticalArrivalTime: train.theoreticalArrivalTime ?? mappedStops.last?.baseArrivalTime,
                    expiresAtMs: train.expiresAtMs,
                    stops: mappedStops
                )
            )
        }
        return enriched
    }

    /// Fallback direct iOS (GTFS-RT / STAR Rennes) lorsque le serveur FlowServerRust n'est pas joignable.
    func fetchDirectLiveTrains(for city: FlowCityId) async -> [ServerLiveTrainDTO] {
        let gtfsConfig: (cacheKey: String, url: String)? = {
            switch city {
            case .bordeaux:
                return ("bordeaux_tu", "https://bdx.mecatran.com/utw/ws/gtfsfeed/realtime/bordeaux?apiKey=opendata-bordeaux-metropole-flux-gtfs-rt")
            case .toulouse:
                return ("toulouse_tu", "https://api.tisseo.fr/opendata/gtfsrt/GtfsRt.pb")
            case .nantes:
                return ("nantes_tu", "https://proxy.transport.data.gouv.fr/resource/naolib-nantes-gtfs-rt-trip-update")
            case .montpellier:
                return ("montpellier_tu", "https://gtfsproxy.e-tam.fr/COMMON/TripUpdate.pb")
            case .nice:
                return ("nice_tu", "https://ara-api.enroute.mobi/rla/gtfs/trip-updates")
            case .lille:
                return ("lille_tu", "https://proxy.transport.data.gouv.fr/resource/ilevia-lille-gtfs-rt")
            default:
                return nil
            }
        }()

        if let cfg = gtfsConfig {
            guard let feed = await fetchGTFSRTFeed(cacheKey: cfg.cacheKey, url: cfg.url) else { return [] }
            let payload = loadPayload(for: city)
            let lineLookup = Self.buildLineLookup(payload)
            let nowEpoch = Int64(Date().timeIntervalSince1970)
            let nowMs = UInt64(max(0, Date().timeIntervalSince1970 * 1000.0))

            let fmt = DateFormatter()
            fmt.dateFormat = "yyyyMMdd'T'HHmmss"
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.timeZone = TimeZone(identifier: "Europe/Paris")

            var out: [ServerLiveTrainDTO] = []
            for tu in feed.tripUpdates {
                guard tu.stopTimeUpdates.count >= 2 else { continue }
                let matched = Self.resolveLine(routeId: tu.routeId, lookup: lineLookup)
                if let matched, Self.mapMode(matched.mode) == .bus {
                    continue
                }
                let code = matched?.code ?? Self.cleanRouteCode(tu.routeId)
                let modeStr = matched?.mode ?? "tram"

                var stops: [VehicleJourneyStop] = []
                var firstEp: Int64?
                var lastEp: Int64?

                for stu in tu.stopTimeUpdates {
                    let arrEp = stu.arrivalTime ?? stu.departureTime
                    let depEp = stu.departureTime ?? stu.arrivalTime
                    guard let eff = depEp ?? arrEp else { continue }
                    if firstEp == nil { firstEp = arrEp ?? eff }
                    lastEp = eff

                    let arrDelay = Int64(stu.arrivalDelay ?? 0)
                    let depDelay = Int64(stu.departureDelay ?? 0)
                    let sid = Self.normalizeStopId(stu.stopId)
                    stops.append(
                        VehicleJourneyStop(
                            id: sid,
                            stopAreaId: stu.stopId,
                            name: sid,
                            arrivalTime: arrEp.map { fmt.string(from: Date(timeIntervalSince1970: TimeInterval($0))) },
                            departureTime: depEp.map { fmt.string(from: Date(timeIntervalSince1970: TimeInterval($0))) },
                            baseArrivalTime: arrEp.map { fmt.string(from: Date(timeIntervalSince1970: TimeInterval($0 - arrDelay))) },
                            baseDepartureTime: depEp.map { fmt.string(from: Date(timeIntervalSince1970: TimeInterval($0 - depDelay))) },
                            skippedStop: stu.scheduleRelationship == 1 ? true : nil,
                            deletedStop: nil
                        )
                    )
                }

                guard let fEp = firstEp, let lEp = lastEp, stops.count >= 2,
                      nowEpoch >= fEp - 120 && nowEpoch <= lEp + 120 else {
                    continue
                }
                out.append(
                    ServerLiveTrainDTO(
                        id: "reg_\(city.rawValue)_\(tu.tripId)",
                        vehicleJourneyId: tu.tripId,
                        lineCode: code,
                        transportType: modeStr,
                        colorHex: matched?.colorHex.replacingOccurrences(of: "#", with: "") ?? "007AFF",
                        missionCode: nil,
                        originName: stops.first?.name ?? "",
                        terminusName: stops.last?.name ?? "",
                        departureTime: stops.first?.departureTime,
                        arrivalTime: stops.last?.arrivalTime,
                        theoreticalArrivalTime: stops.last?.baseArrivalTime,
                        expiresAtMs: nowMs + 90_000,
                        stops: stops
                    )
                )
                if out.count >= 160 { break }
            }
            return enrichRegionalLiveTrains(out, for: city)
        }

        return []
    }

    private func fetchGTFSRTFeed(cacheKey: String, url urlString: String) async -> GTFSRealtimeParser.FeedMessage? {
        lock.lock()
        if let entry = gtfsFeedCache[cacheKey], Date().timeIntervalSince(entry.date) < feedCacheTTL {
            lock.unlock()
            return entry.feed
        }
        lock.unlock()

        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12.0
        req.setValue("FlowApp/1.0 (iOS)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty else {
                return nil
            }
            let feed = await Task.detached(priority: .userInitiated) {
                GTFSRealtimeParser.parse(data: data)
            }.value
            lock.lock()
            gtfsFeedCache[cacheKey] = (Date(), feed)
            lock.unlock()
            return feed
        } catch {
            print("⚠️ [RegionalTransitService] GTFS-RT \(cacheKey) erreur: \(error.localizedDescription)")
            return nil
        }
    }

    private func fetchGTFSRTDepartures(
        cacheKey: String,
        url: String,
        stopIds: Set<String>,
        payload: CityNetworkPayload?,
        networkName: String
    ) async -> [Departure] {
        guard let feed = await fetchGTFSRTFeed(cacheKey: cacheKey, url: url) else { return [] }
        return await Task.detached(priority: .userInitiated) {
            let nowEpoch = Int64(Date().timeIntervalSince1970)
            let maxEpoch = nowEpoch + 4 * 3600

            let lineLookup = Self.buildLineLookup(payload)
            let normalizedStopIds = Set(stopIds.map(Self.normalizeStopId))
            let navitiaFormatter = DateFormatter()
            navitiaFormatter.dateFormat = "yyyyMMdd'T'HHmmss"
            navitiaFormatter.locale = Locale(identifier: "en_US_POSIX")
            navitiaFormatter.timeZone = TimeZone(identifier: "Europe/Paris")

            var departures: [Departure] = []

            for tu in feed.tripUpdates {
                let matchedLine = Self.resolveLine(routeId: tu.routeId, lookup: lineLookup)
                for stu in tu.stopTimeUpdates {
                    guard stu.scheduleRelationship != 1 else { continue }
                    let isMatch = stopIds.contains(stu.stopId) || normalizedStopIds.contains(Self.normalizeStopId(stu.stopId))
                    guard isMatch else { continue }

                    let rawEpoch = stu.departureTime ?? stu.arrivalTime
                    let epoch: Int64
                    if let rawEpoch {
                        epoch = rawEpoch
                    } else if let delay = stu.departureDelay ?? stu.arrivalDelay {
                        epoch = nowEpoch + Int64(max(60, delay))
                    } else {
                        continue
                    }
                    guard epoch >= nowEpoch - 60 && epoch <= maxEpoch else { continue }

                    let date = Date(timeIntervalSince1970: TimeInterval(epoch))
                    let navitiaStr = navitiaFormatter.string(from: date)
                    let delaySec = stu.departureDelay ?? stu.arrivalDelay ?? 0
                    let delayMin = delaySec >= 60 ? Int(delaySec / 60) : nil

                    let code = matchedLine?.code ?? Self.cleanRouteCode(tu.routeId)
                    let modeStr = Self.navitiaModeName(for: matchedLine?.mode ?? "bus")
                    let colorHex = (matchedLine?.colorHex ?? "008B5E").replacingOccurrences(of: "#", with: "")
                    let textHex = (matchedLine?.textColorHex ?? "FFFFFF").replacingOccurrences(of: "#", with: "")
                    let dirLabel = matchedLine?.name ?? "Ligne \(code)"

                    departures.append(
                        Departure(
                            displayInformations: DisplayInformations(
                                direction: dirLabel,
                                label: code,
                                code: code,
                                color: colorHex,
                                commercial_mode: modeStr,
                                network: networkName,
                                textColor: textHex,
                                name: matchedLine?.name ?? code
                            ),
                            stopDateTime: StopDateTime(
                                departureDateTime: navitiaStr,
                                stopPoint: StopPointRef(id: stu.stopId, name: nil),
                                delayMinutes: delayMin
                            )
                        )
                    )
                }
            }

            return departures.sorted { $0.stopDateTime.departureDateTime < $1.stopDateTime.departureDateTime }
        }.value
    }

    private func applyGTFSRTAlerts(
        to lines: inout [TransportLine],
        cacheKey: String,
        url: String,
        payload: CityNetworkPayload?
    ) async {
        guard let feed = await fetchGTFSRTFeed(cacheKey: cacheKey, url: url), !feed.alerts.isEmpty else { return }
        let lineLookup = Self.buildLineLookup(payload)
        let nowEpoch = Int64(Date().timeIntervalSince1970)

        for alert in feed.alerts {
            if !alert.activePeriods.isEmpty {
                let isActiveNow = alert.activePeriods.contains { period in
                    let startOk = period.start.map { nowEpoch >= $0 } ?? true
                    let endOk = period.end.map { nowEpoch <= $0 } ?? true
                    return startOk && endOk
                }
                if !isActiveNow { continue }
            }

            let status = Self.statusFromGTFSAlert(effect: alert.effect, title: alert.headerText, body: alert.descriptionText)
            let message = alert.descriptionText.isEmpty ? alert.headerText : "\(alert.headerText)\n\n\(alert.descriptionText)"
            guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

            let info = TrafficInfo(
                id: alert.entityId.isEmpty ? UUID().uuidString : alert.entityId,
                title: alert.headerText.isEmpty ? "Info Trafic" : alert.headerText,
                message: message,
                period: .active,
                severity: status,
                startTime: alert.activePeriods.first?.start.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                endTime: alert.activePeriods.first?.end.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                impactedStops: nil,
                impactedSection: nil
            )

            for rId in alert.routeIds {
                let matchedCode = Self.resolveLine(routeId: rId, lookup: lineLookup)?.code ?? Self.cleanRouteCode(rId)
                for idx in lines.indices where lines[idx].lineId.caseInsensitiveCompare(matchedCode) == .orderedSame {
                    if status < lines[idx].status {
                        lines[idx].status = status
                    }
                    if !lines[idx].trafficInfos.contains(where: { $0.id == info.id }) {
                        lines[idx].trafficInfos.append(info)
                    }
                }
            }
        }
    }

    private func fetchRennesDepartures(stopIds: [String], payload: CityNetworkPayload?) async -> [Departure] {
        let rawIds = stopIds.map { id -> String in
            id.hasPrefix("7-") ? String(id.dropFirst(2)) : id
        }.filter { !$0.isEmpty }
        guard !rawIds.isEmpty else { return [] }

        let quoted = rawIds.prefix(12).map { "\"\($0)\"" }.joined(separator: ",")
        let whereClause = "idarret in (\(quoted))"
        guard let encodedWhere = whereClause.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return [] }

        let starKey = APIKeyStore.shared.key(for: .star)
        let keyParam = starKey.isEmpty ? "" : "&apikey=\(starKey)"
        let metroURL = "https://data.explore.star.fr/api/explore/v2.1/catalog/datasets/tco-metro-circulation-passages-tr/records?where=\(encodedWhere)&limit=40\(keyParam)"
        let busURL = "https://data.explore.star.fr/api/explore/v2.1/catalog/datasets/tco-bus-circulation-passages-tr/records?where=\(encodedWhere)&limit=40\(keyParam)"

        async let metroRecords = fetchExploreRecords(urlString: metroURL, type: RennesPassageRecord.self)
        async let busRecords = fetchExploreRecords(urlString: busURL, type: RennesPassageRecord.self)
        let combined = await metroRecords + busRecords

        let lookup = Self.buildLineLookup(payload)
        var results: [Departure] = []
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoBasic = ISO8601DateFormatter()

        for rec in combined {
            guard let depIso = rec.depart ?? rec.arrivee,
                  let depDate = iso.date(from: depIso) ?? isoBasic.date(from: depIso) else { continue }
            guard depDate.timeIntervalSinceNow > -90 else { continue }

            let code = rec.nomcourtligne ?? "a"
            let lineDTO = lookup[code.uppercased()] ?? lookup[code]
            let mode = lineDTO?.mode ?? (["a", "b"].contains(code.lowercased()) ? "metro" : "bus")
            let color = (lineDTO?.colorHex ?? "00893E").replacingOccurrences(of: "#", with: "")
            let textColor = (lineDTO?.textColorHex ?? "FFFFFF").replacingOccurrences(of: "#", with: "")

            results.append(
                Departure(
                    displayInformations: DisplayInformations(
                        direction: rec.destination ?? lineDTO?.name ?? code,
                        label: code,
                        code: code,
                        color: color,
                        commercial_mode: Self.navitiaModeName(for: mode),
                        network: "STAR",
                        textColor: textColor,
                        name: lineDTO?.name ?? code
                    ),
                    stopDateTime: StopDateTime(
                        departureDateTime: DateFormat.navitia.string(from: depDate),
                        stopPoint: StopPointRef(id: rec.idarret ?? "", name: rec.nomarret)
                    )
                )
            )
        }

        return results.sorted { $0.stopDateTime.departureDateTime < $1.stopDateTime.departureDateTime }
    }

    private func applyRennesAlerts(to lines: inout [TransportLine], payload: CityNetworkPayload?) async {
        let starKey = APIKeyStore.shared.key(for: .star)
        let keyParam = starKey.isEmpty ? "" : "&apikey=\(starKey)"
        let url = "https://data.explore.star.fr/api/explore/v2.1/catalog/datasets/tco-busmetro-trafic-alertes-tr/records?limit=50\(keyParam)"
        let records = await fetchExploreRecords(urlString: url, type: RennesAlertRecord.self)
        for rec in records {
            let title = rec.titre ?? "Info Trafic STAR"
            let desc = rec.description ?? title
            let level = (rec.niveau ?? "").lowercased()
            let status: LineStatus = level.contains("majeur") || level.contains("interromp") ? .interrupted : (level.contains("travaux") ? .works : .disrupted)
            let info = TrafficInfo(
                id: rec.idperturbation ?? UUID().uuidString,
                title: title,
                message: desc,
                period: .active,
                severity: status,
                startTime: nil,
                endTime: nil,
                impactedStops: nil,
                impactedSection: nil
            )
            if let code = rec.nomcourtligne {
                for idx in lines.indices where lines[idx].lineId.caseInsensitiveCompare(code) == .orderedSame {
                    if status < lines[idx].status { lines[idx].status = status }
                    lines[idx].trafficInfos.append(info)
                }
            }
        }
    }

    private func fetchExploreRecords<T: Decodable>(urlString: String, type: T.Type) async -> [T] {
        guard let url = URL(string: urlString) else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10.0
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return [] }
            let wrapper = try JSONDecoder().decode(ODSExploreResponse<T>.self, from: data)
            return wrapper.results
        } catch {
            return []
        }
    }

    private func fetchLilleOGCDepartures(stopIds: Set<String>, stationName: String?, payload: CityNetworkPayload?) async -> [Departure] {
        var urls: [String] = []
        if let stationName, let encoded = stationName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            urls.append("https://data.lillemetropole.fr/geoserver/ogc/features/v1/collections/dsp_ilevia:prochains_passages/items?f=json&limit=40&nom_station=\(encoded)")
        }
        for sid in stopIds.prefix(4) {
            if let encoded = sid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                urls.append("https://data.lillemetropole.fr/geoserver/ogc/features/v1/collections/dsp_ilevia:prochains_passages/items?f=json&limit=20&code_arret_physique=\(encoded)")
            }
        }

        let targetUrls = Array(urls.prefix(3))
        return await Task.detached(priority: .userInitiated) {
            let lookup = Self.buildLineLookup(payload)
            let out: [Departure] = await withTaskGroup(of: [Departure].self) { group in
                for urlStr in targetUrls {
                    guard let url = URL(string: urlStr) else { continue }
                    group.addTask {
                        let iso = ISO8601DateFormatter()
                        let navitiaFmt = DateFormatter()
                        navitiaFmt.dateFormat = "yyyyMMdd'T'HHmmss"
                        navitiaFmt.locale = Locale(identifier: "en_US_POSIX")
                        navitiaFmt.timeZone = TimeZone(identifier: "Europe/Paris")
                        var batch: [Departure] = []
                        do {
                            let (data, resp) = try await URLSession.shared.data(from: url)
                            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return [] }
                            let fc = try JSONDecoder().decode(OGCFeatureCollection<LillePassageProps>.self, from: data)
                            for feat in fc.features {
                                let p = feat.properties
                                guard let dateStr = p.heure_estimee_depart,
                                      let date = iso.date(from: dateStr),
                                      date.timeIntervalSinceNow > -90 else { continue }
                                let code = p.code_ligne ?? "?"
                                let lineDTO = lookup[code.uppercased()]
                                batch.append(
                                    Departure(
                                        displayInformations: DisplayInformations(
                                            direction: p.sens_ligne ?? lineDTO?.name ?? code,
                                            label: code,
                                            code: code,
                                            color: (lineDTO?.colorHex ?? "009FE3").replacingOccurrences(of: "#", with: ""),
                                            commercial_mode: Self.navitiaModeName(for: lineDTO?.mode ?? "tram"),
                                            network: "ilévia",
                                            textColor: (lineDTO?.textColorHex ?? "FFFFFF").replacingOccurrences(of: "#", with: ""),
                                            name: lineDTO?.name ?? code
                                        ),
                                        stopDateTime: StopDateTime(
                                            departureDateTime: navitiaFmt.string(from: date),
                                            stopPoint: StopPointRef(id: p.code_arret_physique ?? "", name: p.nom_station)
                                        )
                                    )
                                )
                            }
                        } catch {}
                        return batch
                    }
                }
                var merged: [Departure] = []
                for await batch in group {
                    merged.append(contentsOf: batch)
                }
                return merged
            }
            return out.sorted { $0.stopDateTime.departureDateTime < $1.stopDateTime.departureDateTime }
        }.value
    }

    private func applyLilleAlerts(to lines: inout [TransportLine]) async {
        guard let url = URL(string: "https://data.lillemetropole.fr/geoserver/ogc/features/v1/collections/dsp_ilevia:perturbations/items?f=json&limit=40") else { return }
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return }
            let fc = try JSONDecoder().decode(OGCFeatureCollection<LillePerturbationProps>.self, from: data)
            for feat in fc.features {
                let p = feat.properties
                guard let msg = p.message, !msg.isEmpty else { continue }
                let target = (p.cible ?? "").uppercased()
                let status: LineStatus = msg.lowercased().contains("interromp") ? .interrupted : .disrupted
                let info = TrafficInfo(
                    id: feat.id ?? UUID().uuidString,
                    title: p.type_perturbation ?? "Perturbation ilévia",
                    message: msg,
                    period: .active,
                    severity: status,
                    startTime: nil,
                    endTime: nil,
                    impactedStops: nil,
                    impactedSection: nil
                )
                for idx in lines.indices where target.contains(lines[idx].lineId.uppercased()) {
                    if status < lines[idx].status { lines[idx].status = status }
                    lines[idx].trafficInfos.append(info)
                }
            }
        } catch {}
    }

    private func fetchMarseilleDepartures(stopIds: [String], payload: CityNetworkPayload?) async -> [Departure] {
        let targetStops = Array(stopIds.prefix(4))
        return await Task.detached(priority: .userInitiated) {
            let lookup = Self.buildLineLookup(payload)
            let results: [Departure] = await withTaskGroup(of: [Departure].self) { group in
                for sid in targetStops {
                    guard let encoded = sid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                          let url = URL(string: "https://api-mobilite.rbgl.fr/api/v1/RTM/getStopMonitoring?stop_id=\(encoded)") else { continue }
                    group.addTask {
                        var req = URLRequest(url: url)
                        req.timeoutInterval = 8.0
                        req.setValue("FlowApp/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
                        let iso = ISO8601DateFormatter()
                        let navitiaFmt = DateFormatter()
                        navitiaFmt.dateFormat = "yyyyMMdd'T'HHmmss"
                        navitiaFmt.locale = Locale(identifier: "en_US_POSIX")
                        navitiaFmt.timeZone = TimeZone(identifier: "Europe/Paris")
                        var batch: [Departure] = []
                        do {
                            let (data, resp) = try await URLSession.shared.data(for: req)
                            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return [] }
                            if let items = try? JSONDecoder().decode([RBGLStopVisit].self, from: data) {
                                for item in items {
                                    guard let rawDate = item.expectedDepartureTime ?? item.aimedDepartureTime,
                                          let date = iso.date(from: rawDate),
                                          date.timeIntervalSinceNow > -90 else { continue }
                                    let code = item.lineRef ?? "?"
                                    let lineDTO = lookup[code.uppercased()]
                                    batch.append(
                                        Departure(
                                            displayInformations: DisplayInformations(
                                                direction: item.destinationName ?? lineDTO?.name ?? code,
                                                label: code,
                                                code: code,
                                                color: (lineDTO?.colorHex ?? "009FE3").replacingOccurrences(of: "#", with: ""),
                                                commercial_mode: Self.navitiaModeName(for: lineDTO?.mode ?? "metro"),
                                                network: "RTM",
                                                textColor: (lineDTO?.textColorHex ?? "FFFFFF").replacingOccurrences(of: "#", with: ""),
                                                name: lineDTO?.name ?? code
                                            ),
                                            stopDateTime: StopDateTime(
                                                departureDateTime: navitiaFmt.string(from: date),
                                                stopPoint: StopPointRef(id: sid, name: nil)
                                            )
                                        )
                                    )
                                }
                            }
                        } catch {}
                        return batch
                    }
                }
                var merged: [Departure] = []
                for await batch in group {
                    merged.append(contentsOf: batch)
                }
                return merged
            }
            return results.sorted { $0.stopDateTime.departureDateTime < $1.stopDateTime.departureDateTime }
        }.value
    }

    private func fetchTisseoAPIv2Departures(stopIds: [String], apiKey: String, payload: CityNetworkPayload?) async -> [Departure]? {
        guard let firstStop = stopIds.first,
              let encodedStop = firstStop.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://api.tisseo.fr/v2/stops_schedules.json?stopAreaId=\(encodedStop)&key=\(apiKey)") else {
            return nil
        }
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
            let decoded = try JSONDecoder().decode(TisseoSchedulesResponse.self, from: data)
            let lookup = Self.buildLineLookup(payload)
            let df = DateFormatter()
            df.dateFormat = "yyyy-MM-dd HH:mm:ss"
            df.timeZone = TimeZone(identifier: "Europe/Paris")
            var out: [Departure] = []
            for dep in decoded.departures?.departure ?? [] {
                guard let dtStr = dep.dateTime, let date = df.date(from: dtStr) else { continue }
                let code = dep.line?.shortName ?? "?"
                let lineDTO = lookup[code.uppercased()]
                out.append(
                    Departure(
                        displayInformations: DisplayInformations(
                            direction: dep.destination?.first?.name ?? lineDTO?.name ?? code,
                            label: code,
                            code: code,
                            color: (dep.line?.color ?? lineDTO?.colorHex ?? "E2001A").replacingOccurrences(of: "#", with: ""),
                            commercial_mode: Self.navitiaModeName(for: lineDTO?.mode ?? "bus"),
                            network: "Tisséo",
                            textColor: (lineDTO?.textColorHex ?? "FFFFFF").replacingOccurrences(of: "#", with: ""),
                            name: lineDTO?.name ?? code
                        ),
                        stopDateTime: StopDateTime(departureDateTime: DateFormat.navitia.string(from: date))
                    )
                )
            }
            return out
        } catch {
            return nil
        }
    }

    private func fetchCTSSIRIDepartures(stopIds: [String], token: String, payload: CityNetworkPayload?) async -> [Departure] {
        let targetStops = Array(stopIds.prefix(4))
        return await Task.detached(priority: .userInitiated) {
            let lookup = Self.buildLineLookup(payload)
            let authHeader = "Basic " + Data("\(token):".utf8).base64EncodedString()
            let out: [Departure] = await withTaskGroup(of: [Departure].self) { group in
                for code in targetStops {
                    guard let enc = code.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                          let url = URL(string: "https://api.cts-strasbourg.eu/v1/siri/2.0/stop-monitoring?MonitoringRef=\(enc)") else { continue }
                    group.addTask {
                        var req = URLRequest(url: url)
                        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
                        req.timeoutInterval = 10.0
                        let iso = ISO8601DateFormatter()
                        let navitiaFmt = DateFormatter()
                        navitiaFmt.dateFormat = "yyyyMMdd'T'HHmmss"
                        navitiaFmt.locale = Locale(identifier: "en_US_POSIX")
                        navitiaFmt.timeZone = TimeZone(identifier: "Europe/Paris")
                        var batch: [Departure] = []
                        do {
                            let (data, resp) = try await URLSession.shared.data(for: req)
                            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return [] }
                            if let siri = try? JSONDecoder().decode(SIRIStopMonitoringWrapper.self, from: data) {
                                let visits = siri.ServiceDelivery?.StopMonitoringDelivery?.first?.MonitoredStopVisit ?? []
                                for visit in visits {
                                    guard let mvj = visit.MonitoredVehicleJourney,
                                          let call = mvj.MonitoredCall,
                                          let dtStr = call.ExpectedDepartureTime ?? call.AimedDepartureTime,
                                          let date = iso.date(from: dtStr) else { continue }
                                    let lineCode = Self.cleanRouteCode(mvj.PublishedLineName ?? mvj.LineRef ?? "?")
                                    let lineDTO = lookup[lineCode.uppercased()]
                                    batch.append(
                                        Departure(
                                            displayInformations: DisplayInformations(
                                                direction: mvj.DestinationName ?? lineDTO?.name ?? lineCode,
                                                label: lineCode,
                                                code: lineCode,
                                                color: (lineDTO?.colorHex ?? "0095D9").replacingOccurrences(of: "#", with: ""),
                                                commercial_mode: Self.navitiaModeName(for: lineDTO?.mode ?? "tram"),
                                                network: "CTS",
                                                textColor: (lineDTO?.textColorHex ?? "FFFFFF").replacingOccurrences(of: "#", with: ""),
                                                name: lineDTO?.name ?? lineCode
                                            ),
                                            stopDateTime: StopDateTime(departureDateTime: navitiaFmt.string(from: date))
                                        )
                                    )
                                }
                            }
                        } catch {}
                        return batch
                    }
                }
                var merged: [Departure] = []
                for await batch in group {
                    merged.append(contentsOf: batch)
                }
                return merged
            }
            return out.sorted { $0.stopDateTime.departureDateTime < $1.stopDateTime.departureDateTime }
        }.value
    }

    private func applyCTSSIRIAlerts(to lines: inout [TransportLine], token: String) async {
        guard let url = URL(string: "https://api.cts-strasbourg.eu/v1/siri/2.0/general-message") else { return }
        var req = URLRequest(url: url)
        req.setValue("Basic " + Data("\(token):".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 10.0
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return }
            if let siri = try? JSONDecoder().decode(SIRIGeneralMessageWrapper.self, from: data) {
                let messages = siri.ServiceDelivery?.GeneralMessageDelivery?.first?.InfoMessage ?? []
                for msg in messages {
                    let text = msg.Content?.Message?.first?.MessageText?.Value ?? ""
                    guard !text.isEmpty else { continue }
                    let info = TrafficInfo(
                        id: msg.InfoMessageIdentifier ?? UUID().uuidString,
                        title: "Info Trafic CTS",
                        message: text,
                        period: .active,
                        severity: .disrupted,
                        startTime: nil,
                        endTime: nil,
                        impactedStops: nil,
                        impactedSection: nil
                    )
                    for idx in lines.indices where text.localizedCaseInsensitiveContains("Ligne \(lines[idx].lineId)") || text.localizedCaseInsensitiveContains("Tram \(lines[idx].lineId)") {
                        if lines[idx].status > .disrupted { lines[idx].status = .disrupted }
                        lines[idx].trafficInfos.append(info)
                    }
                }
            }
        } catch {}
    }

    private func fetchLyonSIRIDepartures(stopIds: [String], credentials: String, payload: CityNetworkPayload?) async -> [Departure] {
        let targetStops = Array(stopIds.prefix(3))
        return await Task.detached(priority: .userInitiated) {
            let authHeader = "Basic " + Data(credentials.utf8).base64EncodedString()
            let lookup = Self.buildLineLookup(payload)
            let out: [Departure] = await withTaskGroup(of: [Departure].self) { group in
                for sid in targetStops {
                    let cleanId = sid.replacingOccurrences(of: "S", with: "")
                    guard let enc = cleanId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                          let url = URL(string: "https://data.grandlyon.com/siri-lite/2.0/stop-monitoring.json?MonitoringRef=\(enc)") else { continue }
                    group.addTask {
                        var req = URLRequest(url: url)
                        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
                        req.timeoutInterval = 10.0
                        let iso = ISO8601DateFormatter()
                        let navitiaFmt = DateFormatter()
                        navitiaFmt.dateFormat = "yyyyMMdd'T'HHmmss"
                        navitiaFmt.locale = Locale(identifier: "en_US_POSIX")
                        navitiaFmt.timeZone = TimeZone(identifier: "Europe/Paris")
                        var batch: [Departure] = []
                        do {
                            let (data, resp) = try await URLSession.shared.data(for: req)
                            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return [] }
                            if let siri = try? JSONDecoder().decode(SIRIStopMonitoringWrapper.self, from: data) {
                                let visits = siri.ServiceDelivery?.StopMonitoringDelivery?.first?.MonitoredStopVisit ?? []
                                for visit in visits {
                                    guard let mvj = visit.MonitoredVehicleJourney,
                                          let call = mvj.MonitoredCall,
                                          let dtStr = call.ExpectedDepartureTime ?? call.AimedDepartureTime,
                                          let date = iso.date(from: dtStr) else { continue }
                                    let lineCode = Self.cleanRouteCode(mvj.PublishedLineName ?? mvj.LineRef ?? "?")
                                    let lineDTO = lookup[lineCode.uppercased()]
                                    batch.append(
                                        Departure(
                                            displayInformations: DisplayInformations(
                                                direction: mvj.DestinationName ?? lineDTO?.name ?? lineCode,
                                                label: lineCode,
                                                code: lineCode,
                                                color: (lineDTO?.colorHex ?? "E8308A").replacingOccurrences(of: "#", with: ""),
                                                commercial_mode: Self.navitiaModeName(for: lineDTO?.mode ?? "metro"),
                                                network: "TCL",
                                                textColor: (lineDTO?.textColorHex ?? "FFFFFF").replacingOccurrences(of: "#", with: ""),
                                                name: lineDTO?.name ?? lineCode
                                            ),
                                            stopDateTime: StopDateTime(departureDateTime: navitiaFmt.string(from: date))
                                        )
                                    )
                                }
                            }
                        } catch {}
                        return batch
                    }
                }
                var merged: [Departure] = []
                for await batch in group {
                    merged.append(contentsOf: batch)
                }
                return merged
            }
            return out.sorted { $0.stopDateTime.departureDateTime < $1.stopDateTime.departureDateTime }
        }.value
    }

    private func applyLyonSIRIAlerts(to lines: inout [TransportLine], credentials: String) async {
        guard let url = URL(string: "https://data.grandlyon.com/fr/datapusher/ws/rdata/tcl_sytral.tclalertetrafic_2/all.json?maxfeatures=80") else { return }
        var req = URLRequest(url: url)
        req.setValue("Basic " + Data(credentials.utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 10.0
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return }
            if let decoded = try? JSONDecoder().decode(LyonAlertsDatapusherResponse.self, from: data) {
                for row in decoded.values ?? [] {
                    let msg = row.message ?? row.titre ?? ""
                    guard !msg.isEmpty else { continue }
                    let lineCode = (row.ligne_cli ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let status: LineStatus = msg.lowercased().contains("interromp") ? .interrupted : .disrupted
                    let info = TrafficInfo(
                        id: row.n ?? UUID().uuidString,
                        title: row.titre ?? "Info Trafic TCL",
                        message: msg,
                        period: .active,
                        severity: status,
                        startTime: nil,
                        endTime: nil,
                        impactedStops: nil,
                        impactedSection: nil
                    )
                    for idx in lines.indices where lines[idx].lineId.caseInsensitiveCompare(lineCode) == .orderedSame {
                        if status < lines[idx].status { lines[idx].status = status }
                        lines[idx].trafficInfos.append(info)
                    }
                }
            }
        } catch {}
    }

    nonisolated static func stripRegionalPrefix(_ stopId: String) -> String {
        guard stopId.hasPrefix("regional:") else { return stopId }
        let parts = stopId.split(separator: ":", maxSplits: 2)
        return parts.count == 3 ? String(parts[2]) : stopId
    }

    nonisolated private static func normalizeStopId(_ raw: String) -> String {
        if let lastColon = raw.lastIndex(of: ":") {
            return String(raw[raw.index(after: lastColon)...])
        }
        return raw
    }

    nonisolated private static func buildLineLookup(_ payload: CityNetworkPayload?) -> [String: CityLineDTO] {
        var map: [String: CityLineDTO] = [:]
        guard let payload else { return map }
        for line in payload.lines {
            map[line.code.uppercased()] = line
            map[line.code] = line
            map[line.id] = line
            if let tail = line.id.split(separator: ":").last {
                map[String(tail)] = line
            }
        }
        return map
    }

    nonisolated private static func resolveLine(routeId: String, lookup: [String: CityLineDTO]) -> CityLineDTO? {
        if let direct = lookup[routeId] ?? lookup[routeId.uppercased()] { return direct }
        let clean = cleanRouteCode(routeId)
        return lookup[clean] ?? lookup[clean.uppercased()]
    }

    nonisolated private static func cleanRouteCode(_ routeId: String) -> String {
        var s = routeId
        if let colon = s.lastIndex(of: ":") {
            s = String(s[s.index(after: colon)...])
        }
        if s.hasPrefix("7-") { s = String(s.dropFirst(2)) }
        if s.hasPrefix("line_") { s = String(s.dropFirst(5)) }
        return s
    }

    nonisolated private static func navitiaModeName(for mode: String) -> String {
        switch mode.lowercased() {
        case "metro": return "Métro"
        case "tram": return "Tramway"
        case "rer": return "RER"
        case "cable": return "Câble"
        case "train", "transilien": return "Train"
        default: return "Bus"
        }
    }

    nonisolated private static func statusFromGTFSAlert(effect: Int32, title: String, body: String) -> LineStatus {
        if effect == 1 { return .interrupted }
        let combined = (title + " " + body).lowercased()
        if combined.contains("interromp") || combined.contains("arrêté") || combined.contains("supprim") {
            return .interrupted
        }
        if combined.contains("travaux") || combined.contains("déviation") {
            return .works
        }
        return .disrupted
    }
}

nonisolated private struct ODSExploreResponse<T: Decodable>: Decodable, Sendable {
    let results: [T]
}

nonisolated private struct RennesPassageRecord: Decodable, Sendable {
    let idligne: String?
    let nomcourtligne: String?
    let destination: String?
    let idarret: String?
    let nomarret: String?
    let arrivee: String?
    let depart: String?
}

nonisolated private struct RennesAlertRecord: Decodable, Sendable {
    let idperturbation: String?
    let titre: String?
    let description: String?
    let niveau: String?
    let nomcourtligne: String?
}

nonisolated private struct OGCFeatureCollection<P: Decodable>: Decodable, Sendable {
    let features: [OGCFeature<P>]
}

nonisolated private struct OGCFeature<P: Decodable>: Decodable, Sendable {
    let id: String?
    let properties: P
}

nonisolated private struct LillePassageProps: Decodable, Sendable {
    let code_arret_physique: String?
    let nom_station: String?
    let code_ligne: String?
    let sens_ligne: String?
    let heure_estimee_depart: String?
}

nonisolated private struct LillePerturbationProps: Decodable, Sendable {
    let type_perturbation: String?
    let cible: String?
    let message: String?
}

nonisolated private struct RBGLStopVisit: Decodable, Sendable {
    let lineRef: String?
    let destinationName: String?
    let aimedDepartureTime: String?
    let expectedDepartureTime: String?
}

nonisolated private struct TisseoSchedulesResponse: Decodable, Sendable {
    let departures: TisseoDeparturesContainer?
    struct TisseoDeparturesContainer: Decodable, Sendable {
        let departure: [TisseoDepartureItem]?
    }
    struct TisseoDepartureItem: Decodable, Sendable {
        let dateTime: String?
        let line: TisseoLine?
        let destination: [TisseoDest]?
    }
    struct TisseoLine: Decodable, Sendable {
        let shortName: String?
        let color: String?
    }
    struct TisseoDest: Decodable, Sendable {
        let name: String?
    }
}

nonisolated private struct SIRIStopMonitoringWrapper: Decodable, Sendable {
    let ServiceDelivery: ServiceDeliveryBody?
    struct ServiceDeliveryBody: Decodable, Sendable {
        let StopMonitoringDelivery: [Delivery]?
    }
    struct Delivery: Decodable, Sendable {
        let MonitoredStopVisit: [Visit]?
    }
    struct Visit: Decodable, Sendable {
        let MonitoredVehicleJourney: MVJ?
    }
    struct MVJ: Decodable, Sendable {
        let LineRef: String?
        let PublishedLineName: String?
        let DestinationName: String?
        let MonitoredCall: Call?
    }
    struct Call: Decodable, Sendable {
        let AimedDepartureTime: String?
        let ExpectedDepartureTime: String?
    }
}

nonisolated private struct SIRIGeneralMessageWrapper: Decodable, Sendable {
    let ServiceDelivery: GMDeliveryBody?
    struct GMDeliveryBody: Decodable, Sendable {
        let GeneralMessageDelivery: [GMDelivery]?
    }
    struct GMDelivery: Decodable, Sendable {
        let InfoMessage: [InfoMsg]?
    }
    struct InfoMsg: Decodable, Sendable {
        let InfoMessageIdentifier: String?
        let Content: GMContent?
    }
    struct GMContent: Decodable, Sendable {
        let Message: [GMTextItem]?
    }
    struct GMTextItem: Decodable, Sendable {
        let MessageText: GMTextValue?
    }
    struct GMTextValue: Decodable, Sendable {
        let Value: String?
    }
}

nonisolated private struct LyonAlertsDatapusherResponse: Decodable, Sendable {
    let values: [LyonAlertRow]?
    struct LyonAlertRow: Decodable, Sendable {
        let n: String?
        let titre: String?
        let message: String?
        let ligne_cli: String?
    }
}
