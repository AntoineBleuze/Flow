import CoreLocation
import Foundation

/// Service d'itinéraires local basé sur le moteur CSA (`TransitRouter`) et le binaire horaire `transit_schedule.bin`.
final class LocalCSARoutingService: @unchecked Sendable {
    nonisolated static let shared = LocalCSARoutingService()

    private nonisolated static let appGroupSuite = "group.AntoineBleuze.Flow"
    private nonisolated static let enabledKey = "pref_useLocalCSARouter"
    private nonisolated static let walkingSpeedKey = "pref_walkingSpeed"

    private nonisolated let lock = NSLock()
    private nonisolated(unsafe) var cachedRouter: TransitRouter?
    private nonisolated(unsafe) var loadFailed = false
    private nonisolated(unsafe) var _isEnabled: Bool

    nonisolated var isEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isEnabled
        }
        set {
            lock.lock()
            _isEnabled = newValue
            lock.unlock()
        }
    }

    private nonisolated init() {
        let defaults = UserDefaults(suiteName: Self.appGroupSuite) ?? .standard
        if defaults.object(forKey: Self.enabledKey) != nil {
            _isEnabled = defaults.bool(forKey: Self.enabledKey)
        } else {
            _isEnabled = true
        }
    }

    // MARK: - Chargement paresseux du routeur CSA

    nonisolated func preloadAsync() {
        Task.detached(priority: .utility) {
            _ = self.getRouter()
        }
    }

    /// Expose le réseau CSA déjà chargé (ou le charge si besoin) sans dupliquer `transit_schedule.bin` en mémoire.
    nonisolated func getLoadedNetwork() -> CSANetworkData? {
        getRouter()?.network
    }

    private nonisolated func getRouter() -> TransitRouter? {
        lock.lock()
        defer { lock.unlock() }

        if let cachedRouter {
            return cachedRouter
        }
        if loadFailed {
            return nil
        }

        do {
            let baseNetwork = try CSADataLoader.loadBundledNetwork(resourceName: "transit_schedule")
            let matrix = TransferMatrix.makeIleDeFrance(for: baseNetwork)
            let effectiveFootpaths = matrix.buildEffectiveFootpaths(for: baseNetwork)
            let enrichedNetwork = CSANetworkData(
                copying: baseNetwork,
                replacingOutgoingFootpaths: effectiveFootpaths
            )
            let router = TransitRouter(network: enrichedNetwork)
            self.cachedRouter = router
            print("⚡ [LocalCSARoutingService] Réseau CSA chargé (\(enrichedNetwork.stops.count) arrêts, \(enrichedNetwork.connections.count) connexions)")
            return router
        } catch {
            loadFailed = true
            print("❌ [LocalCSARoutingService] Échec chargement transit_schedule.bin: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Recherche d'itinéraires

    nonisolated func searchItinerary(
        from: CLLocationCoordinate2D,
        to: MapStation,
        date: Date = Date(),
        forbiddenUris: [String] = []
    ) -> [Journey] {
        guard let router = getRouter() else { return [] }

        let network = router.network
        let walkSpeedMps = resolveWalkingSpeedMetersPerSecond()
        let forbiddenSet = Set(forbiddenUris)

        let originCandidates = nearestConnectedPoles(
            to: from,
            in: network,
            maxDistanceMeters: 1800.0,
            limit: 4
        )
        let destCandidates = nearestConnectedPoles(
            to: to.coordinate,
            in: network,
            maxDistanceMeters: 1800.0,
            limit: 4
        )

        guard !originCandidates.isEmpty, !destCandidates.isEmpty else {
            return []
        }

        var parisCalendar = Calendar(identifier: .gregorian)
        parisCalendar.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
        let midnight = parisCalendar.startOfDay(for: date)
        let baseDepartureSeconds = Int32(max(0, Int(date.timeIntervalSince(midnight))))

        struct CandidateResult: Sendable {
            let csaJourney: CSAJourney
            let originWalkMeters: Double
            let originWalkSeconds: Int32
            let destWalkMeters: Double
            let destWalkSeconds: Int32
            let totalScore: Double
        }

        let scorer = GeneralizedCostScorer()

        // Parallélisation des scans CSA sur les pôles d'origine (jusqu'à 4 threads en parallèle)
        let perOriginResults = Array<[CandidateResult]>(unsafeUninitializedCapacity: originCandidates.count) { buffer, initializedCount in
            DispatchQueue.concurrentPerform(iterations: originCandidates.count) { idx in
                let orig = originCandidates[idx]
                let walkInSec: Int32 = orig.distanceMeters > 40.0
                    ? Int32(ceil((orig.distanceMeters * 1.25) / walkSpeedMps))
                    : 0
                let scanResult = router.scanConnections(
                    from: orig.poleId,
                    departureTime: baseDepartureSeconds + walkInSec
                )

                var localResults: [CandidateResult] = []
                localResults.reserveCapacity(destCandidates.count)

                for dest in destCandidates {
                    guard orig.poleId != dest.poleId,
                          let csaJourney = router.reconstructJourney(to: dest.poleId, from: scanResult),
                          !csaJourney.rideLegs.isEmpty else {
                        continue
                    }

                    // Filtrer les lignes GPE non opérationnelles (15, 16, 17, 18)
                    let usesInactiveGPE = csaJourney.rideLegs.contains { leg in
                        let line = network.lines[Int(leg.lineId)]
                        guard line.mode == .metro else { return false }
                        let rawCode = line.code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                        let normalizedCode = rawCode.hasPrefix("M") ? String(rawCode.dropFirst()) : rawCode
                        return ["15", "16", "17", "18"].contains(normalizedCode)
                    }
                    if usesInactiveGPE {
                        continue
                    }

                    // Filtrer les modes évités par l'utilisateur
                    if !forbiddenSet.isEmpty {
                        let usesForbiddenMode = csaJourney.rideLegs.contains { leg in
                            let line = network.lines[Int(leg.lineId)]
                            return forbiddenSet.contains(self.physicalModeURI(for: line.mode))
                        }
                        if usesForbiddenMode {
                            continue
                        }
                    }

                    let walkOutSec: Int32 = dest.distanceMeters > 40.0
                        ? Int32(ceil((dest.distanceMeters * 1.25) / walkSpeedMps))
                        : 0
                    let scored = scorer.evaluate(csaJourney)
                    let totalScore = scored.score + 1.6 * Double(walkInSec + walkOutSec)

                    localResults.append(CandidateResult(
                        csaJourney: csaJourney,
                        originWalkMeters: orig.distanceMeters,
                        originWalkSeconds: walkInSec,
                        destWalkMeters: dest.distanceMeters,
                        destWalkSeconds: walkOutSec,
                        totalScore: totalScore
                    ))
                }

                buffer.initializeElement(at: idx, to: localResults)
            }
            initializedCount = originCandidates.count
        }

        var bestBySignature: [String: CandidateResult] = [:]
        for batch in perOriginResults {
            for candidate in batch {
                let sig = GeneralizedCostScorer.routeSignature(for: candidate.csaJourney)
                if let existing = bestBySignature[sig] {
                    if candidate.totalScore < existing.totalScore {
                        bestBySignature[sig] = candidate
                    }
                } else {
                    bestBySignature[sig] = candidate
                }
            }
        }

        let topCandidates = Array(
            bestBySignature.values
                .sorted { $0.totalScore < $1.totalScore }
                .prefix(5)
        )
        guard !topCandidates.isEmpty else { return [] }

        let tz = parisCalendar.timeZone
        TransitTraceService.shared.loadGraphsIfNeeded()

        return Array<Journey>(unsafeUninitializedCapacity: topCandidates.count) { buffer, initializedCount in
            DispatchQueue.concurrentPerform(iterations: topCandidates.count) { idx in
                let candidate = topCandidates[idx]
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyyMMdd'T'HHmmss"
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = tz

                let journey = self.convertToJourney(
                    candidate.csaJourney,
                    network: network,
                    fromCoord: from,
                    toStation: to,
                    originWalkSeconds: candidate.originWalkSeconds,
                    destWalkSeconds: candidate.destWalkSeconds,
                    midnight: midnight,
                    formatter: formatter
                )
                buffer.initializeElement(at: idx, to: TransitTraceService.shared.enrichJourney(journey))
            }
            initializedCount = topCandidates.count
        }
    }

    // MARK: - Conversion vers les modèles UI (Journey / ItinerarySection)

    private nonisolated func convertToJourney(
        _ csaJourney: CSAJourney,
        network: CSANetworkData,
        fromCoord: CLLocationCoordinate2D,
        toStation: MapStation,
        originWalkSeconds: Int32,
        destWalkSeconds: Int32,
        midnight: Date,
        formatter: DateFormatter
    ) -> Journey {
        var sections: [ItinerarySection] = []

        let originPole = network.stops[Int(csaJourney.originStop)]
        let destPole = network.stops[Int(csaJourney.destinationStop)]

        let startSeconds = max(csaJourney.queryDepartureTime - originWalkSeconds, csaJourney.departureTime - originWalkSeconds)
        let endSeconds = csaJourney.arrivalTime + destWalkSeconds

        func formatTime(_ secondsFromMidnight: Int32) -> String {
            let date = midnight.addingTimeInterval(TimeInterval(secondsFromMidnight))
            return formatter.string(from: date)
        }

        if originWalkSeconds > 0 {
            let walkStart = csaJourney.departureTime - originWalkSeconds
            let walkEnd = csaJourney.departureTime
            sections.append(
                ItinerarySection(
                    id: UUID().uuidString,
                    type: "street_network",
                    mode: "walking",
                    duration: Int(originWalkSeconds),
                    from: ItineraryPlace(
                        name: "Votre position",
                        id: nil,
                        coord: ItineraryCoord(lat: "\(fromCoord.latitude)", lon: "\(fromCoord.longitude)"),
                        stop_point: nil
                    ),
                    to: ItineraryPlace(
                        name: originPole.name,
                        id: nil,
                        coord: ItineraryCoord(lat: "\(originPole.latitude)", lon: "\(originPole.longitude)"),
                        stop_point: nil
                    ),
                    departure_date_time: formatTime(walkStart),
                    arrival_date_time: formatTime(walkEnd),
                    display_informations: nil,
                    geojson: GeoJSON(
                        type: "LineString",
                        coordinates: [
                            [fromCoord.longitude, fromCoord.latitude],
                            [originPole.longitude, originPole.latitude]
                        ]
                    ),
                    stop_date_times: nil
                )
            )
        }

        for step in csaJourney.steps {
            switch step {
            case .ride(let leg):
                let line = network.lines[Int(leg.lineId)]
                let depStop = displayStop(for: leg.departureStop, in: network)
                let arrStop = displayStop(for: leg.arrivalStop, in: network)

                var stopDateTimes: [ItineraryStopDateTime] = []
                var rawCoords: [[Double]] = []

                if let firstConn = leg.connections.first {
                    let firstStop = displayStop(for: firstConn.departureStop, in: network)
                    let tStr = formatTime(firstConn.departureTime)
                    stopDateTimes.append(
                        ItineraryStopDateTime(
                            stop_point: ItineraryPlace.StopPoint(
                                name: firstStop.name,
                                id: nil,
                                coord: ItineraryCoord(lat: "\(firstStop.latitude)", lon: "\(firstStop.longitude)")
                            ),
                            arrival_date_time: tStr,
                            departure_date_time: tStr
                        )
                    )
                    rawCoords.append([firstStop.longitude, firstStop.latitude])

                    for conn in leg.connections {
                        let st = displayStop(for: conn.arrivalStop, in: network)
                        let arrStr = formatTime(conn.arrivalTime)
                        stopDateTimes.append(
                            ItineraryStopDateTime(
                                stop_point: ItineraryPlace.StopPoint(
                                    name: st.name,
                                    id: nil,
                                    coord: ItineraryCoord(lat: "\(st.latitude)", lon: "\(st.longitude)")
                                ),
                                arrival_date_time: arrStr,
                                departure_date_time: arrStr
                            )
                        )
                        rawCoords.append([st.longitude, st.latitude])
                    }
                }

                let normalizedCode = normalizeDisplayCode(line.code, mode: line.mode)
                let cleanHex = line.colorHex.replacingOccurrences(of: "#", with: "")
                let textHex = (normalizedCode == "17" || cleanHex.uppercased() == "FFCD00") ? "000000" : "FFFFFF"

                sections.append(
                    ItinerarySection(
                        id: UUID().uuidString,
                        type: "public_transport",
                        mode: line.mode.transportType.rawValue.lowercased(),
                        duration: Int(max(0, leg.durationSeconds)),
                        from: ItineraryPlace(
                            name: depStop.name,
                            id: nil,
                            coord: ItineraryCoord(lat: "\(depStop.latitude)", lon: "\(depStop.longitude)"),
                            stop_point: nil
                        ),
                        to: ItineraryPlace(
                            name: arrStop.name,
                            id: nil,
                            coord: ItineraryCoord(lat: "\(arrStop.latitude)", lon: "\(arrStop.longitude)"),
                            stop_point: nil
                        ),
                        departure_date_time: formatTime(leg.departureTime),
                        arrival_date_time: formatTime(leg.arrivalTime),
                        display_informations: DisplayInformation(
                            network: "IDFM",
                            code: normalizedCode,
                            label: normalizedCode,
                            color: cleanHex.isEmpty ? "0055A5" : cleanHex,
                            text_color: textHex,
                            commercial_mode: commercialModeName(for: line.mode),
                            direction: arrStop.name,
                            physical_mode: physicalModeURI(for: line.mode),
                            line: nil
                        ),
                        geojson: GeoJSON(type: "LineString", coordinates: rawCoords),
                        stop_date_times: stopDateTimes
                    )
                )

            case .transfer(let fp):
                let fromStop = displayStop(for: fp.fromStop, in: network)
                let toStop = displayStop(for: fp.toStop, in: network)
                sections.append(
                    ItinerarySection(
                        id: UUID().uuidString,
                        type: "transfer",
                        mode: "walking",
                        duration: Int(max(0, fp.durationSeconds)),
                        from: ItineraryPlace(
                            name: fromStop.name,
                            id: nil,
                            coord: ItineraryCoord(lat: "\(fromStop.latitude)", lon: "\(fromStop.longitude)"),
                            stop_point: nil
                        ),
                        to: ItineraryPlace(
                            name: toStop.name,
                            id: nil,
                            coord: ItineraryCoord(lat: "\(toStop.latitude)", lon: "\(toStop.longitude)"),
                            stop_point: nil
                        ),
                        departure_date_time: formatTime(fp.departureTime),
                        arrival_date_time: formatTime(fp.arrivalTime),
                        display_informations: nil,
                        geojson: GeoJSON(
                            type: "LineString",
                            coordinates: [
                                [fromStop.longitude, fromStop.latitude],
                                [toStop.longitude, toStop.latitude]
                            ]
                        ),
                        stop_date_times: nil
                    )
                )
            }
        }

        if destWalkSeconds > 0 {
            let walkStart = csaJourney.arrivalTime
            let walkEnd = walkStart + destWalkSeconds
            sections.append(
                ItinerarySection(
                    id: UUID().uuidString,
                    type: "street_network",
                    mode: "walking",
                    duration: Int(destWalkSeconds),
                    from: ItineraryPlace(
                        name: destPole.name,
                        id: nil,
                        coord: ItineraryCoord(lat: "\(destPole.latitude)", lon: "\(destPole.longitude)"),
                        stop_point: nil
                    ),
                    to: ItineraryPlace(
                        name: toStation.name,
                        id: toStation.id,
                        coord: ItineraryCoord(lat: "\(toStation.latitude)", lon: "\(toStation.longitude)"),
                        stop_point: nil
                    ),
                    departure_date_time: formatTime(walkStart),
                    arrival_date_time: formatTime(walkEnd),
                    display_informations: nil,
                    geojson: GeoJSON(
                        type: "LineString",
                        coordinates: [
                            [destPole.longitude, destPole.latitude],
                            [toStation.longitude, toStation.latitude]
                        ]
                    ),
                    stop_date_times: nil
                )
            )
        }

        return Journey(
            departure_date_time: formatTime(startSeconds),
            arrival_date_time: formatTime(endSeconds),
            duration: Int(max(0, endSeconds - startSeconds)),
            nb_transfers: csaJourney.transferCount,
            sections: sections
        )
    }

    // MARK: - Helpers réseau & normalisation

    private nonisolated func nearestConnectedPoles(
        to target: CLLocationCoordinate2D,
        in network: CSANetworkData,
        maxDistanceMeters: Double,
        limit: Int
    ) -> [(poleId: Int32, distanceMeters: Double)] {
        var bestByPole: [Int32: Double] = [:]

        for stop in network.stops {
            let idx = Int(stop.id)
            let hasDirectConnections = idx >= 0 && idx < network.primaryLineByStop.count && network.primaryLineByStop[idx] != -1
            let hasChildConnections = idx >= 0 && idx < network.childStopsByParent.count &&
                network.childStopsByParent[idx].contains { childId in
                    let cIdx = Int(childId)
                    return cIdx >= 0 && cIdx < network.primaryLineByStop.count && network.primaryLineByStop[cIdx] != -1
                }
            guard hasDirectConnections || hasChildConnections else { continue }

            let stopCoord = CLLocationCoordinate2D(latitude: stop.latitude, longitude: stop.longitude)
            let dist = approxMetersDistance(target, stopCoord)
            guard dist <= maxDistanceMeters else { continue }

            let poleId = stop.parentStationId ?? stop.id
            if let existing = bestByPole[poleId] {
                if dist < existing {
                    bestByPole[poleId] = dist
                }
            } else {
                bestByPole[poleId] = dist
            }
        }

        return bestByPole
            .map { (poleId: $0.key, distanceMeters: $0.value) }
            .sorted { $0.distanceMeters < $1.distanceMeters }
            .prefix(limit)
            .map { $0 }
    }

    private nonisolated func displayStop(for stopId: Int32, in network: CSANetworkData) -> Stop {
        let stop = network.stops[Int(stopId)]
        if let parentId = stop.parentStationId,
           parentId >= 0,
           Int(parentId) < network.stops.count {
            return network.stops[Int(parentId)]
        }
        return stop
    }

    private nonisolated func resolveWalkingSpeedMetersPerSecond() -> Double {
        let defaults = UserDefaults(suiteName: Self.appGroupSuite) ?? .standard
        switch defaults.string(forKey: Self.walkingSpeedKey) {
        case "slow": return 0.97
        case "fast": return 1.67
        default: return 1.33
        }
    }

    private nonisolated func normalizeDisplayCode(_ rawCode: String, mode: CSATransportMode) -> String {
        let trimmed = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = trimmed.uppercased()

        switch mode {
        case .metro:
            if upper.hasPrefix("M") && upper.count > 1 {
                let tail = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
                if let first = tail.first, first.isNumber {
                    return tail
                }
            }
            return trimmed
        case .rer:
            if upper.hasPrefix("RER") {
                let tail = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty {
                    return tail
                }
            }
            return trimmed
        case .transilien:
            if upper.hasPrefix("TRAIN ") {
                return String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if upper.hasPrefix("LIGNE ") {
                return String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return trimmed
        case .tram, .cable, .bus:
            return trimmed
        }
    }

    private nonisolated func commercialModeName(for mode: CSATransportMode) -> String {
        switch mode {
        case .tram: return "Tramway"
        case .metro: return "Métro"
        case .rer: return "RER"
        case .transilien: return "Transilien"
        case .cable: return "Câble"
        case .bus: return "Bus"
        }
    }

    private nonisolated func physicalModeURI(for mode: CSATransportMode) -> String {
        switch mode {
        case .metro: return "physical_mode:Metro"
        case .rer: return "physical_mode:RapidTransit"
        case .tram: return "physical_mode:Tramway"
        case .transilien: return "physical_mode:LocalTrain"
        case .cable: return "physical_mode:Cable"
        case .bus: return "physical_mode:Bus"
        }
    }

    private nonisolated func approxMetersDistance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let latMid = (a.latitude + b.latitude) * 0.5 * .pi / 180.0
        let dLon = (b.longitude - a.longitude) * cos(latMid) * 111319.5
        let dLat = (b.latitude - a.latitude) * 111319.5
        return sqrt(dLon * dLon + dLat * dLat)
    }
}
