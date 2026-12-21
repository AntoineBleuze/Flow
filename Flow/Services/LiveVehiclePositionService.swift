import Combine
import CoreLocation
import Foundation
import MapKit
import SwiftUI

/// Service d'estimation et d'enrichissement temps réel de la position des trains, métros, tramways, câbles et bus.
nonisolated final class LiveVehiclePositionService: @unchecked Sendable {
    static let shared = LiveVehiclePositionService()

    private static let excludedFutureMetroCodes: Set<String> = ["15", "16", "17", "18"]

    // MARK: - Types internes

    private struct CachedSegmentGeometry: Sendable {
        let coordinates: [CLLocationCoordinate2D]
        let cumulativeMeters: [Double]
        let totalMeters: Double
        let preCoordinates: [CLLocationCoordinate2D]
        let preCumulativeMeters: [Double]
        let preTotalMeters: Double
        let postCoordinates: [CLLocationCoordinate2D]
        let postCumulativeMeters: [Double]
        let postTotalMeters: Double

        init(
            coordinates: [CLLocationCoordinate2D],
            preCoordinates: [CLLocationCoordinate2D] = [],
            postCoordinates: [CLLocationCoordinate2D] = []
        ) {
            self.coordinates = coordinates
            let mainBuilt = Self.buildCumulativeDistances(for: coordinates)
            self.cumulativeMeters = mainBuilt.cum
            self.totalMeters = max(1.0, mainBuilt.total)

            self.preCoordinates = preCoordinates
            let preBuilt = Self.buildCumulativeDistances(for: preCoordinates)
            self.preCumulativeMeters = preBuilt.cum
            self.preTotalMeters = preBuilt.total

            self.postCoordinates = postCoordinates
            let postBuilt = Self.buildCumulativeDistances(for: postCoordinates)
            self.postCumulativeMeters = postBuilt.cum
            self.postTotalMeters = postBuilt.total
        }

        private static func buildCumulativeDistances(for coords: [CLLocationCoordinate2D]) -> (cum: [Double], total: Double) {
            var cum: [Double] = [0.0]
            cum.reserveCapacity(coords.count)
            var total = 0.0
            if coords.count >= 2 {
                for i in 0..<(coords.count - 1) {
                    total += Self.distanceMeters(from: coords[i], to: coords[i + 1])
                    cum.append(total)
                }
            }
            return (cum, total)
        }

        func sample(atFraction fraction: Double) -> (coordinate: CLLocationCoordinate2D, bearing: Double) {
            let clamped = min(1.0, max(0.0, fraction))
            return sample(atDistanceMeters: clamped * totalMeters)
        }

        func sample(atDistanceMeters targetMeters: Double) -> (coordinate: CLLocationCoordinate2D, bearing: Double) {
            Self.sampleCoords(coordinates, cum: cumulativeMeters, total: totalMeters, at: targetMeters)
        }

        private static func sampleCoords(
            _ coords: [CLLocationCoordinate2D],
            cum: [Double],
            total: Double,
            at targetMeters: Double
        ) -> (coordinate: CLLocationCoordinate2D, bearing: Double) {
            guard coords.count >= 2, cum.count == coords.count else {
                return (coords.first ?? CLLocationCoordinate2D(latitude: 48.8566, longitude: 2.3522), 0.0)
            }
            let clampedDist = min(total, max(0.0, targetMeters))

            var low = 0
            var high = cum.count - 1
            while low + 1 < high {
                let mid = (low + high) / 2
                if cum[mid] <= clampedDist {
                    low = mid
                } else {
                    high = mid
                }
            }

            let segStartDist = cum[low]
            let segEndDist = cum[min(low + 1, cum.count - 1)]
            let segLen = max(0.001, segEndDist - segStartDist)
            let localT = min(1.0, max(0.0, (clampedDist - segStartDist) / segLen))

            let a = coords[low]
            let b = coords[min(low + 1, cum.count - 1)]
            let coord = CLLocationCoordinate2D(
                latitude: a.latitude + (b.latitude - a.latitude) * localT,
                longitude: a.longitude + (b.longitude - a.longitude) * localT
            )
            let bearing = Self.bearingDegrees(from: a, to: b)
            return (coord, bearing)
        }

        /// Extrait un tronçon de courbe entre `startDist` et `endDist` (jusqu'à 8 points) par recherche binaire O(log N).
        func slice(fromDistanceMeters rawStart: Double, toDistanceMeters rawEnd: Double) -> [CLLocationCoordinate2D] {
            Self.sliceCoords(coordinates, cum: cumulativeMeters, total: totalMeters, from: rawStart, to: rawEnd)
        }

        private static func sliceCoords(
            _ coords: [CLLocationCoordinate2D],
            cum: [Double],
            total: Double,
            from rawStart: Double,
            to rawEnd: Double
        ) -> [CLLocationCoordinate2D] {
            guard coords.count >= 2, cum.count == coords.count else { return coords }
            let startDist = min(total, max(0.0, rawStart))
            let endDist = min(total, max(0.0, rawEnd))
            guard endDist - startDist >= 1.0 else {
                return [sampleCoords(coords, cum: cum, total: total, at: startDist).coordinate]
            }

            let startCoord = sampleCoords(coords, cum: cum, total: total, at: startDist).coordinate
            let endCoord = sampleCoords(coords, cum: cum, total: total, at: endDist).coordinate

            var result: [CLLocationCoordinate2D] = []
            result.reserveCapacity(8)
            result.append(startCoord)

            if coords.count > 2 {
                let targetMin = startDist + 1.0
                let targetMax = endDist - 1.0

                // Recherche dichotomique du premier sommet > startDist + 1m
                var low = 1
                var high = coords.count - 1
                while low < high {
                    let mid = (low + high) >> 1
                    if cum[mid] <= targetMin {
                        low = mid + 1
                    } else {
                        high = mid
                    }
                }
                let firstIdx = low

                // Recherche dichotomique du dernier sommet < endDist - 1m
                low = firstIdx
                high = coords.count - 1
                while low < high {
                    let mid = (low + high) >> 1
                    if cum[mid] < targetMax {
                        low = mid + 1
                    } else {
                        high = mid
                    }
                }
                let lastExclusiveIdx = low // premier index >= targetMax
                let midCount = max(0, lastExclusiveIdx - firstIdx)

                if midCount > 0 {
                    if midCount <= 6 {
                        for idx in firstIdx..<lastExclusiveIdx {
                            result.append(coords[idx])
                        }
                    } else {
                        let step = Double(midCount - 1) / 5.0
                        for k in 0..<6 {
                            let idx = min(lastExclusiveIdx - 1, firstIdx + Int((Double(k) * step).rounded()))
                            result.append(coords[idx])
                        }
                    }
                }
            }

            result.append(endCoord)
            return result
        }

        /// Extrait un tronçon centré exactement sur `centerDist` en suivant la courbe réelle de la polyline aux extrémités.
        func sliceCentered(atDistanceMeters centerDist: Double, halfLengthMeters halfLen: Double) -> [CLLocationCoordinate2D] {
            guard coordinates.count >= 2, halfLen > 0 else { return coordinates }
            let rawStart = centerDist - halfLen
            let rawEnd = centerDist + halfLen

            var result: [CLLocationCoordinate2D] = []
            result.reserveCapacity(14)

            if rawStart < 0.0 {
                let neededPre = -rawStart
                if preCoordinates.count >= 2, preTotalMeters > 0.5 {
                    let preEnd = min(preTotalMeters, neededPre)
                    let preStart = max(0.0, rawEnd < 0.0 ? -rawEnd : 0.0)
                    if preEnd - preStart >= 0.5 {
                        let prePts = Self.sliceCoords(
                            preCoordinates,
                            cum: preCumulativeMeters,
                            total: preTotalMeters,
                            from: preStart,
                            to: preEnd
                        ).reversed()
                        for pt in prePts {
                            if let last = result.last, Self.distanceMeters(from: last, to: pt) < 0.5 { continue }
                            result.append(pt)
                        }
                    }
                } else {
                    let p0 = coordinates[0]
                    let p1 = coordinates[1]
                    let cosLat = max(0.01, cos(p0.latitude * .pi / 180.0))
                    let dx = (p1.longitude - p0.longitude) * 111_319.5 * cosLat
                    let dy = (p1.latitude - p0.latitude) * 111_319.5
                    let segLen = hypot(dx, dy)
                    if segLen > 0.05 {
                        let extPt = CLLocationCoordinate2D(
                            latitude: p0.latitude - (dy / segLen) * (neededPre / 111_319.5),
                            longitude: p0.longitude - (dx / segLen) * (neededPre / (111_319.5 * cosLat))
                        )
                        result.append(extPt)
                    }
                }
            }

            if rawEnd > 0.0, rawStart < totalMeters {
                let sliceStart = max(0.0, rawStart)
                let sliceEnd = min(totalMeters, rawEnd)
                let mainPts: [CLLocationCoordinate2D]
                if sliceEnd - sliceStart >= 1.0 {
                    mainPts = Self.sliceCoords(
                        coordinates,
                        cum: cumulativeMeters,
                        total: totalMeters,
                        from: sliceStart,
                        to: sliceEnd
                    )
                } else {
                    let clamped = min(totalMeters, max(0.0, centerDist))
                    mainPts = [sample(atDistanceMeters: clamped).coordinate]
                }
                for pt in mainPts {
                    if let last = result.last, Self.distanceMeters(from: last, to: pt) < 0.5 { continue }
                    result.append(pt)
                }
            }

            if rawEnd > totalMeters {
                let neededPost = rawEnd - totalMeters
                if postCoordinates.count >= 2, postTotalMeters > 0.5 {
                    let postStart = max(0.0, rawStart - totalMeters)
                    let postEnd = min(postTotalMeters, neededPost)
                    if postEnd - postStart >= 0.5 {
                        let postPts = Self.sliceCoords(
                            postCoordinates,
                            cum: postCumulativeMeters,
                            total: postTotalMeters,
                            from: postStart,
                            to: postEnd
                        )
                        for pt in postPts {
                            if let last = result.last, Self.distanceMeters(from: last, to: pt) < 0.5 { continue }
                            result.append(pt)
                        }
                    }
                } else {
                    let pPrev = coordinates[coordinates.count - 2]
                    let pLast = coordinates[coordinates.count - 1]
                    let cosLat = max(0.01, cos(pLast.latitude * .pi / 180.0))
                    let dx = (pLast.longitude - pPrev.longitude) * 111_319.5 * cosLat
                    let dy = (pLast.latitude - pPrev.latitude) * 111_319.5
                    let segLen = hypot(dx, dy)
                    if segLen > 0.05 {
                        let extPt = CLLocationCoordinate2D(
                            latitude: pLast.latitude + (dy / segLen) * (neededPost / 111_319.5),
                            longitude: pLast.longitude + (dx / segLen) * (neededPost / (111_319.5 * cosLat))
                        )
                        if let last = result.last, Self.distanceMeters(from: last, to: extPt) >= 0.5 {
                            result.append(extPt)
                        } else if result.isEmpty {
                            result.append(extPt)
                        }
                    }
                }
            }

            if result.count < 2, totalMeters >= 2.0 {
                let clamped = min(totalMeters, max(0.0, centerDist))
                let fallback = Self.sliceCoords(
                    coordinates,
                    cum: cumulativeMeters,
                    total: totalMeters,
                    from: max(0.0, clamped - min(halfLen, totalMeters * 0.25)),
                    to: min(totalMeters, clamped + min(halfLen, totalMeters * 0.25))
                )
                if fallback.count >= 2 { return fallback }
            }
            if result.isEmpty {
                let clamped = min(totalMeters, max(0.0, centerDist))
                return [sample(atDistanceMeters: clamped).coordinate]
            }
            return result
        }

        static func distanceMeters(from c1: CLLocationCoordinate2D, to c2: CLLocationCoordinate2D) -> Double {
            let latMid = (c1.latitude + c2.latitude) * 0.5 * .pi / 180.0
            let dLon = (c2.longitude - c1.longitude) * cos(latMid) * 111_319.5
            let dLat = (c2.latitude - c1.latitude) * 111_319.5
            return hypot(dLon, dLat)
        }

        private static func bearingDegrees(from c1: CLLocationCoordinate2D, to c2: CLLocationCoordinate2D) -> Double {
            let latMidRad = (c1.latitude + c2.latitude) * 0.5 * .pi / 180.0
            let dx = (c2.longitude - c1.longitude) * cos(latMidRad)
            let dy = c2.latitude - c1.latitude
            let deg = atan2(dx, dy) * 180.0 / .pi
            return deg.truncatingRemainder(dividingBy: 360.0)
        }
    }

    private struct SIRIEnrichmentEntry: Sendable {
        let composition: VehicleComposition
        let missionCode: String?
        let platformName: String?
        let delaySeconds: Int?
        let expectedArrivalSeconds: Double?
        let expectedDepartureSeconds: Double?
        let isImminentZero: Bool
        let destinationNorm: String
        let fetchedAt: Date
    }

    private struct LineMetadata: Sendable {
        let normalizedCode: String
        let normalizedCodeUpper: String
        let displayName: String
        let transportType: TransportType
        let colorHex: String
        let rollingStockSummary: String?
        let mapLookupKey: String
    }

    private struct ActiveSlot: Sendable {
        let vehicleId: String
        let conn: Connection
        let timeBaseOffset: Double
        let meta: LineMetadata
        let depCoord: CLLocationCoordinate2D
        let arrCoord: CLLocationCoordinate2D
        let depStopName: String
        let arrStopName: String
        let originName: String
        let terminusName: String
        let segKey: String
        let siriKey: String
        let durationSeconds: Double
        let directMeters: Double
    }

    private struct FilterKey: Equatable, Hashable, Sendable {
        let zoomBucket: Int
        let activeCategories: Set<String>
        let favoriteLines: Set<String>
        let focusedLineId: String?
        let journeyId: UUID?
        let selectedVehicleId: String?
    }

    private struct CachedScanSnapshot: Sendable {
        let scannedAt: Date
        let filterKey: FilterKey
        let interruptedKeys: Set<String>
        let coveredRect: MKMapRect
        let slots: [ActiveSlot]
    }

    private final class PreparedStore: @unchecked Sendable {
        let network: CSANetworkData
        let lineMetadataById: [Int32: LineMetadata]
        let tripConnectionsByTripId: [Int32: [Connection]]
        let tripEndpointsByTripId: [Int32: (origin: String, terminus: String)]
        let resolvedCoordsByLineAndStop: [Int64: CLLocationCoordinate2D]
        let normalizedStopNames: [String]
        let stopIndexByNormalizedName: [String: Int]
        let maxSegmentDurationSeconds: Int32

        init(
            network: CSANetworkData,
            lineMetadataById: [Int32: LineMetadata],
            tripConnectionsByTripId: [Int32: [Connection]],
            tripEndpointsByTripId: [Int32: (origin: String, terminus: String)],
            resolvedCoordsByLineAndStop: [Int64: CLLocationCoordinate2D],
            normalizedStopNames: [String],
            stopIndexByNormalizedName: [String: Int],
            maxSegmentDurationSeconds: Int32
        ) {
            self.network = network
            self.lineMetadataById = lineMetadataById
            self.tripConnectionsByTripId = tripConnectionsByTripId
            self.tripEndpointsByTripId = tripEndpointsByTripId
            self.resolvedCoordsByLineAndStop = resolvedCoordsByLineAndStop
            self.normalizedStopNames = normalizedStopNames
            self.stopIndexByNormalizedName = stopIndexByNormalizedName
            self.maxSegmentDurationSeconds = maxSegmentDurationSeconds
        }
    }

    // MARK: - État & Caches protégés par verrou

    private let lock = NSLock()
    private var preparedStore: PreparedStore?
    private var isPrepared = false
    private var isPreparing = false

    /// Tracés exacts rendus sur la carte (`MapDataService.shared.lines`) indexés par `"TYPE|CODE"`.
    private var mapPolylinesByLineKey: [String: [[CLLocationCoordinate2D]]] = [:]
    private var mapLinesGeneration: Int = 0

    private var segmentGeometryCache: [String: CachedSegmentGeometry] = [:]
    private var segmentResolutionInFlight: Set<String> = []
    private let geometryQueue = DispatchQueue(label: "com.flow.liveVehicle.geometry", qos: .utility)
    private let scanQueue = DispatchQueue(label: "com.flow.liveVehicle.scan", qos: .userInitiated)
    private var isBackgroundScanInFlight = false

    private struct SmoothTripCalibration: Sendable {
        var currentDelay: Double
        var targetDelay: Double
        var lastStepTime: TimeInterval
        var fetchedAt: Date
    }

    private var cachedScan: CachedScanSnapshot?
    private var siriCache: [String: SIRIEnrichmentEntry] = [:]
    private var liveJourneyStopsCache: [String: (stops: [VehicleJourneyStop], fetchedAt: Date)] = [:]
    private var smoothTripCalibrations: [String: SmoothTripCalibration] = [:]
    private var lineDelayCache: [String: (delaySeconds: Int, fetchedAt: Date)] = [:]
    private var lineCompositionCache: [String: (composition: VehicleComposition, fetchedAt: Date)] = [:]
    private var siriFetchInFlight: Set<String> = []
    private var liveJourneyFetchInFlight: Set<String> = []
    private var lastProactiveSiriFetchAt: Date = .distantPast
    private var busVehiclesCache: [String: (vehicles: [LiveVehicle], fetchedAt: Date)] = [:]
    private var busFetchInFlight: Set<String> = []
    private var interruptedLineKeys: Set<String> = []
    private var serverLiveTrainsById: [String: ServerLiveTrainDTO] = [:]
    private var serverLiveTrainsVersion: UInt64 = 0
    private var serverLiveTrainsEpoch: String? = nil
    private var lastServerLiveTrainsFetchAt: Date = .distantPast
    private var lastServerLiveTrainsPruneAt: Date = .distantPast
    private var disableNetworkFetchForTesting: Bool = false
    private var isServerLiveTrainsFetchInFlight: Bool = false
    private var baselineRealTimeStopDates: [String: [String: Date]] = [:]
    private var regionalLiveTrainsByCity: [FlowCityId: [String: ServerLiveTrainDTO]] = [:]
    private var lastRegionalFetchAtByCity: [FlowCityId: Date] = [:]
    private var regionalFetchInFlight: Set<FlowCityId> = []
    private var sncfLiveTrainsById: [String: ServerLiveTrainDTO] = [:]
    private var lastSNCFFetchAt: Date = .distantPast
    private var isSNCFFetchInFlight: Bool = false

    private let parisCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
        return cal
    }()

    private init() {}

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: - Synchronisation avec les polylines de la carte

    /// Enregistre une copie thread-safe des polylines réellement affichées sur la carte (`MapDataService.lines`)
    /// pour que les blobs suivent exactement les courbes arrondies et décalages parallèles.
    @MainActor
    func syncMapLines(from lines: [LineTrace]) {
        var dict: [String: [[CLLocationCoordinate2D]]] = [:]
        dict.reserveCapacity(lines.count)
        for line in lines {
            let norm = Self.normalizeLineCode(line.name, type: line.type).uppercased()
            let key = Self.mapLineLookupKey(type: line.type, codeUpper: norm)
            let chains: [[CLLocationCoordinate2D]] = line.polylines.compactMap { poly in
                guard poly.pointCount >= 2 else { return nil }
                let pts = poly.points()
                return (0..<poly.pointCount).map { pts[$0].coordinate }
            }
            if !chains.isEmpty {
                dict[key, default: []].append(contentsOf: chains)
            }
        }
        withLock {
            self.mapPolylinesByLineKey = dict
            self.mapLinesGeneration += 1
            self.segmentGeometryCache.removeAll(keepingCapacity: true)
            self.segmentResolutionInFlight.removeAll(keepingCapacity: true)
        }
    }

    // MARK: - Préparation asynchrone & correction des coordonnées corrompues

    /// Lance le chargement du réseau CSA et de l'index des courses en arrière-plan (sans bloquer l'UI).
    func prepareIfNeeded() {
        let shouldStart = withLock { () -> Bool in
            if isPrepared || isPreparing { return false }
            isPreparing = true
            return true
        }
        guard shouldStart else { return }

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            TransitTraceService.shared.loadGraphsIfNeeded()
            let net = LocalCSARoutingService.shared.getLoadedNetwork()
            let existingMapLines: [LineTrace] = await MainActor.run {
                MapDataService.shared.lines
            }
            let hasSyncedLines = self.withLock { !self.mapPolylinesByLineKey.isEmpty }
            if !hasSyncedLines, !existingMapLines.isEmpty {
                await self.syncMapLines(from: existingMapLines)
            }
            guard let net else {
                self.withLock {
                    self.isPreparing = false
                }
                return
            }

            // Construire les index officiels par ligne (quais par ligne + gares généralisées) pour éviter les centroïdes de pôles décalés
            let platformByLine = Self.loadPlatformReferenceByLine()
            let refByLine = Self.loadReferenceStationsByLine()

            // Métadonnées par ligne (en excluant totalement les futures lignes GPE 15, 16, 17, 18)
            var metaMap: [Int32: LineMetadata] = [:]
            metaMap.reserveCapacity(net.lines.count)
            for line in net.lines {
                let type = Self.transportType(for: line.mode)
                let normCode = Self.normalizeLineCode(line.code, type: type)
                let normUpper = normCode.uppercased()
                if type == .metro && Self.excludedFutureMetroCodes.contains(normUpper) {
                    continue
                }
                let colorHex = Self.resolveColorHex(for: line, normalizedCode: normCode, type: type)
                let mapKey = Self.mapLineLookupKey(type: type, codeUpper: normUpper)
                metaMap[line.id] = LineMetadata(
                    normalizedCode: normCode,
                    normalizedCodeUpper: normUpper,
                    displayName: line.code,
                    transportType: type,
                    colorHex: colorHex,
                    rollingStockSummary: RollingStockCatalog.summary(forLineCode: normCode, type: type),
                    mapLookupKey: mapKey
                )
            }

            // Résoudre les coordonnées exactes par (lineId, stopId)
            var resolvedByPair: [Int64: CLLocationCoordinate2D] = [:]
            var byTrip: [Int32: [Connection]] = [:]
            byTrip.reserveCapacity(net.tripSlotCount)
            var maxDur: Int32 = 300

            for conn in net.connections {
                guard let meta = metaMap[conn.lineId] else { continue }
                byTrip[conn.tripId, default: []].append(conn)
                let dur = conn.arrivalTime - conn.departureTime
                if dur > maxDur && dur < 3600 {
                    maxDur = dur
                }

                for sid in [conn.departureStop, conn.arrivalStop] {
                    let pairKey = Self.lineStopPairKey(lineId: conn.lineId, stopId: sid)
                    if resolvedByPair[pairKey] == nil {
                        let sIdx = Int(sid)
                        if sIdx >= 0 && sIdx < net.stops.count {
                            let stop = net.stops[sIdx]
                            let origCoord = CLLocationCoordinate2D(latitude: stop.latitude, longitude: stop.longitude)
                            let fixed = Self.resolveStopCoordinate(
                                stopName: stop.name,
                                originalCoord: origCoord,
                                lineMeta: meta,
                                platformByLine: platformByLine,
                                referenceByLine: refByLine
                            )
                            resolvedByPair[pairKey] = fixed
                        }
                    }
                }
            }

            var endpoints: [Int32: (origin: String, terminus: String)] = [:]
            endpoints.reserveCapacity(byTrip.count)
            for (tripId, conns) in byTrip {
                if let first = conns.first, let last = conns.last,
                   Int(first.departureStop) < net.stops.count,
                   Int(last.arrivalStop) < net.stops.count {
                    endpoints[tripId] = (
                        origin: net.stops[Int(first.departureStop)].name,
                        terminus: net.stops[Int(last.arrivalStop)].name
                    )
                }
            }

            let normStops = net.stops.map { Self.normalizeStopName($0.name) }
            var stopIndexByNorm: [String: Int] = [:]
            stopIndexByNorm.reserveCapacity(normStops.count)
            for (idx, norm) in normStops.enumerated() where stopIndexByNorm[norm] == nil {
                stopIndexByNorm[norm] = idx
            }

            let readyStore = PreparedStore(
                network: net,
                lineMetadataById: metaMap,
                tripConnectionsByTripId: byTrip,
                tripEndpointsByTripId: endpoints,
                resolvedCoordsByLineAndStop: resolvedByPair,
                normalizedStopNames: normStops,
                stopIndexByNormalizedName: stopIndexByNorm,
                maxSegmentDurationSeconds: min(3600, max(600, maxDur))
            )

            self.withLock {
                self.preparedStore = readyStore
                self.isPrepared = true
                self.isPreparing = false
                self.cachedScan = nil
            }
        }
    }

    /// Met à jour le snapshot des lignes interrompues depuis `TrafficService`.
    @MainActor
    func syncTrafficStatuses(from lines: [TransportLine]) {
        var interrupted = Set<String>()
        for line in lines where line.status == .interrupted {
            let norm = Self.normalizeLineCode(line.lineId, type: line.type)
            interrupted.insert("\(line.type.rawValue)|\(norm.uppercased())")
        }
        withLock {
            if interruptedLineKeys != interrupted {
                interruptedLineKeys = interrupted
                cachedScan = nil
            }
        }
    }

    // MARK: - Calcul des véhicules actifs à l'instant t (sous-la-seconde, LOD, garde-fou vitesse)

    /// Calcule les véhicules visibles à l'instant `date` dans `visibleRect` selon le zoom (LOD) et les filtres actifs.
    func activeVehicles(
        at date: Date,
        visibleRect: MKMapRect,
        zoomLatitudeDelta: CLLocationDegrees,
        activeCategories: Set<String>,
        favoriteLines: Set<String>,
        focusedLine: FocusedLinePreview?,
        journey: Journey?,
        selectedVehicleId: String?,
        siriSpacingMeters: Double = 220.0,
        blobLengthMeters: Double = 260.0,
        allowSynchronousColdScan: Bool = true,
        includeEstimatedSchedule: Bool = true
    ) -> [LiveVehicle] {
        let activeCity = MapDataService.shared.currentActiveCityCode
        if activeCity == .paris {
            prepareIfNeeded()
        }

        // Level of Detail (LOD) : lorsque la carte est trop dézoomée (> 0.55°), masquer les trains en direct
        if focusedLine == nil && journey == nil && selectedVehicleId == nil && zoomLatitudeDelta > 0.55 {
            return []
        }

        if activeCity != .paris || !includeEstimatedSchedule {
            if activeCity == .paris {
                refreshServerLiveTrainsIfNeeded(at: date)
            } else {
                refreshRegionalLiveTrainsIfNeeded(for: activeCity, at: date)
            }
            refreshSNCFLiveTrainsIfNeeded(at: date)

            let combinedSnapshot: [ServerLiveTrainDTO] = withLock {
                var list: [ServerLiveTrainDTO] = []
                if activeCity == .paris {
                    if date.timeIntervalSince(self.lastServerLiveTrainsPruneAt) >= 1.0 {
                        self.pruneExpiredServerLiveTrainsLocked(at: date)
                    }
                    list.append(contentsOf: self.serverLiveTrainsById.values)
                } else if let regMap = self.regionalLiveTrainsByCity[activeCity] {
                    list.append(contentsOf: regMap.values)
                }
                list.append(contentsOf: self.sncfLiveTrainsById.values)
                return list
            }

            var liveVehicles = buildVehiclesFromServerLiveTrains(
                combinedSnapshot,
                cityId: activeCity,
                at: date,
                visibleRect: visibleRect,
                zoomLatitudeDelta: zoomLatitudeDelta,
                activeCategories: activeCategories,
                favoriteLines: favoriteLines,
                focusedLine: focusedLine,
                journey: journey,
                selectedVehicleId: selectedVehicleId,
                blobLengthMeters: blobLengthMeters
            )
            if activeCity == .paris, let focusedLine, focusedLine.type == .bus {
                liveVehicles.append(contentsOf: estimatedBusVehicles(for: focusedLine, at: date))
            }
            return liveVehicles
        }

        let (store, existingScan, interruptedKeys) = withLock {
            (self.preparedStore, self.cachedScan, self.interruptedLineKeys)
        }

        guard let store else {
            return []
        }

        let midnight = parisCalendar.startOfDay(for: date)
        let nowSecondsDouble = max(0.0, date.timeIntervalSince(midnight))
        let zoomBucket: Int = {
            if zoomLatitudeDelta > 0.34 { return 3 }
            if zoomLatitudeDelta > 0.15 { return 2 }
            if zoomLatitudeDelta > 0.065 { return 1 }
            return 0
        }()

        let filterKey = Self.makeFilterKey(
            zoomBucket: zoomBucket,
            activeCategories: activeCategories,
            favoriteLines: favoriteLines,
            focusedLine: focusedLine,
            journey: journey,
            selectedVehicleId: selectedVehicleId
        )

        let focusedFilter: (code: String, type: TransportType)? = focusedLine.map {
            (Self.normalizeLineCode($0.lineName, type: $0.type).uppercased(), $0.type)
        }
        let journeyLineKeys = Self.extractJourneyLineKeys(from: journey)

        let slots: [ActiveSlot]
        if let existingScan {
            // Avancer à la volée tout slot arrivé au terminus de son segment (zéro invalidation complète)
            var anyAdvancedOrExpired = false
            var advancedSlots: [ActiveSlot] = []
            advancedSlots.reserveCapacity(existingScan.slots.count)
            for slot in existingScan.slots {
                if (nowSecondsDouble + slot.timeBaseOffset) < Double(slot.conn.arrivalTime) {
                    advancedSlots.append(slot)
                } else if Self.shouldHoldSlotForImminentZero(slot: slot, at: date, nowSecondsDouble: nowSecondsDouble, siriEntry: withLock({ self.siriCache[slot.siriKey] })) {
                    // Attendre que le "0" (arrivée imminente) disparaisse des données temps réel avant de quitter la gare
                    advancedSlots.append(slot)
                } else {
                    anyAdvancedOrExpired = true
                    if let nextSlot = Self.advanceExpiredSlot(slot, at: nowSecondsDouble, store: store) {
                        advancedSlots.append(nextSlot)
                    }
                }
            }

            let filterMismatch = (existingScan.filterKey != filterKey)
            let timeOrRectStale = abs(date.timeIntervalSince(existingScan.scannedAt)) > 60.0
                || !Self.rectContains(existingScan.coveredRect, visibleRect)
            if (filterMismatch || timeOrRectStale) && allowSynchronousColdScan {
                let coveredRect = visibleRect.insetBy(dx: -visibleRect.size.width * 0.65, dy: -visibleRect.size.height * 0.65)
                let freshSlots = Self.scanActiveSlots(
                    store: store,
                    interruptedKeys: interruptedKeys,
                    nowSeconds: Int32(nowSecondsDouble),
                    coveredRect: coveredRect,
                    zoomBucket: zoomBucket,
                    activeCategories: activeCategories,
                    favoriteLines: favoriteLines,
                    focusedFilter: focusedFilter,
                    journeyLineKeys: journeyLineKeys,
                    selectedVehicleId: selectedVehicleId
                )
                let newScan = CachedScanSnapshot(
                    scannedAt: date,
                    filterKey: filterKey,
                    interruptedKeys: interruptedKeys,
                    coveredRect: coveredRect,
                    slots: freshSlots
                )
                withLock {
                    cachedScan = newScan
                }
                slots = freshSlots
            } else {
                slots = advancedSlots

                let needsBackgroundRefresh = filterMismatch
                    || anyAdvancedOrExpired
                    || date.timeIntervalSince(existingScan.scannedAt) >= 3.0
                    || !Self.rectContains(existingScan.coveredRect, visibleRect)
                    || existingScan.interruptedKeys != interruptedKeys

                if needsBackgroundRefresh {
                    scheduleBackgroundScan(
                        store: store,
                        interruptedKeys: interruptedKeys,
                        at: date,
                        nowSeconds: Int32(nowSecondsDouble),
                        visibleRect: visibleRect,
                        zoomBucket: zoomBucket,
                        filterKey: filterKey,
                        activeCategories: activeCategories,
                        favoriteLines: favoriteLines,
                        focusedFilter: focusedFilter,
                        journeyLineKeys: journeyLineKeys,
                        selectedVehicleId: selectedVehicleId
                    )
                }
            }
        } else {
            guard allowSynchronousColdScan else {
                scheduleBackgroundScan(
                    store: store,
                    interruptedKeys: interruptedKeys,
                    at: date,
                    nowSeconds: Int32(nowSecondsDouble),
                    visibleRect: visibleRect,
                    zoomBucket: zoomBucket,
                    filterKey: filterKey,
                    activeCategories: activeCategories,
                    favoriteLines: favoriteLines,
                    focusedFilter: focusedFilter,
                    journeyLineKeys: journeyLineKeys,
                    selectedVehicleId: selectedVehicleId
                )
                return []
            }
            // Cold miss : scan synchrone déterministe
            let coveredRect = visibleRect.insetBy(dx: -visibleRect.size.width * 0.65, dy: -visibleRect.size.height * 0.65)
            let freshSlots = Self.scanActiveSlots(
                store: store,
                interruptedKeys: interruptedKeys,
                nowSeconds: Int32(nowSecondsDouble),
                coveredRect: coveredRect,
                zoomBucket: zoomBucket,
                activeCategories: activeCategories,
                favoriteLines: favoriteLines,
                focusedFilter: focusedFilter,
                journeyLineKeys: journeyLineKeys,
                selectedVehicleId: selectedVehicleId
            )
            let newScan = CachedScanSnapshot(
                scannedAt: date,
                filterKey: filterKey,
                interruptedKeys: interruptedKeys,
                coveredRect: coveredRect,
                slots: freshSlots
            )
            withLock {
                cachedScan = newScan
            }
            slots = freshSlots
        }

        // Batch-lookup unique sous un seul verrou (évite 200+ lock/unlock par frame)
        var geoLookup: [CachedSegmentGeometry?] = []
        geoLookup.reserveCapacity(slots.count)
        var siriLookup: [SIRIEnrichmentEntry?] = []
        siriLookup.reserveCapacity(slots.count)
        var smoothedTripDelays: [Double?] = []
        smoothedTripDelays.reserveCapacity(slots.count)
        var lineDelayLookup: [(delaySeconds: Int, fetchedAt: Date)?] = []
        lineDelayLookup.reserveCapacity(slots.count)
        var lineCompositionLookup: [(composition: VehicleComposition, fetchedAt: Date)?] = []
        lineCompositionLookup.reserveCapacity(slots.count)
        var liveStopsLookup: [[VehicleJourneyStop]?] = []
        liveStopsLookup.reserveCapacity(slots.count)
        var pendingGeometryJobs: [(
            key: String,
            lineCode: String,
            type: TransportType,
            mapLookupKey: String,
            from: CLLocationCoordinate2D,
            to: CLLocationCoordinate2D,
            durationSeconds: Double,
            directMeters: Double
        )] = []
        var proactiveSiriTargets: [(lineCode: String, stopName: String, terminusName: String, siriKey: String)] = []
        var proactiveJourneyTargets: [(vehicle: LiveVehicle, stopName: String)] = []

        let stepTimestamp = date.timeIntervalSinceReferenceDate
        let canTriggerProactiveSiri: Bool = withLock {
            for slot in slots {
                let geo = self.segmentGeometryCache[slot.segKey]
                geoLookup.append(geo)
                if geo == nil && pendingGeometryJobs.count < 32 && !self.segmentResolutionInFlight.contains(slot.segKey) {
                    pendingGeometryJobs.append((
                        key: slot.segKey,
                        lineCode: slot.meta.normalizedCode,
                        type: slot.meta.transportType,
                        mapLookupKey: slot.meta.mapLookupKey,
                        from: slot.depCoord,
                        to: slot.arrCoord,
                        durationSeconds: slot.durationSeconds,
                        directMeters: slot.directMeters
                    ))
                }
                let cachedSiri = self.siriCache[slot.siriKey]
                siriLookup.append(cachedSiri)
                let lineDelayEntry = self.lineDelayCache[slot.meta.normalizedCodeUpper]
                lineDelayLookup.append(lineDelayEntry)
                lineCompositionLookup.append(self.lineCompositionCache[slot.meta.normalizedCodeUpper])
                if let cj = self.liveJourneyStopsCache[slot.vehicleId],
                   date.timeIntervalSince(cj.fetchedAt) < 300.0 {
                    liveStopsLookup.append(cj.stops)
                } else {
                    liveStopsLookup.append(nil)
                }

                if var cal = self.smoothTripCalibrations[slot.vehicleId] {
                    if date.timeIntervalSince(cal.fetchedAt) >= 150.0 {
                        cal.targetDelay = 0.0
                    }
                    let dt = max(0.0, stepTimestamp - cal.lastStepTime)
                    cal.currentDelay = Self.advanceSmoothedDelay(current: cal.currentDelay, target: cal.targetDelay, dt: dt)
                    cal.lastStepTime = stepTimestamp
                    if abs(cal.currentDelay) < 0.05 && abs(cal.targetDelay) < 0.05 {
                        self.smoothTripCalibrations.removeValue(forKey: slot.vehicleId)
                        smoothedTripDelays.append(nil)
                    } else {
                        self.smoothTripCalibrations[slot.vehicleId] = cal
                        smoothedTripDelays.append(cal.currentDelay)
                    }
                } else {
                    let isFreshSiriLocal = cachedSiri.map { date.timeIntervalSince($0.fetchedAt) < 90.0 } ?? false
                    let isFreshLineLocal = lineDelayEntry.map { date.timeIntervalSince($0.fetchedAt) < 90.0 } ?? false
                    if let seedDelay = Self.effectiveDelaySeconds(
                        scheduledArrival: Double(slot.conn.arrivalTime),
                        siriExpectedArrival: isFreshSiriLocal ? cachedSiri?.expectedArrivalSeconds : nil,
                        siriDelaySeconds: isFreshSiriLocal ? cachedSiri?.delaySeconds : nil,
                        lineDelaySeconds: isFreshLineLocal ? lineDelayEntry?.delaySeconds : nil
                    ) {
                        self.smoothTripCalibrations[slot.vehicleId] = SmoothTripCalibration(
                            currentDelay: 0.0,
                            targetDelay: Double(seedDelay),
                            lastStepTime: stepTimestamp,
                            fetchedAt: date
                        )
                        smoothedTripDelays.append(0.0)
                    } else {
                        smoothedTripDelays.append(nil)
                    }
                }
            }
            if zoomLatitudeDelta <= 0.14 && date.timeIntervalSince(self.lastProactiveSiriFetchAt) >= 4.0 {
                self.lastProactiveSiriFetchAt = date
                return true
            }
            return false
        }

        var vehicles: [LiveVehicle] = []
        vehicles.reserveCapacity(slots.count + 4)

        for (index, slot) in slots.enumerated() {
            let siriEntry = siriLookup[index]
            let isFreshSiri = siriEntry.map { date.timeIntervalSince($0.fetchedAt) < 90.0 } ?? false
            let lineDelayEntry = lineDelayLookup[index]
            let isFreshLineDelay = lineDelayEntry.map { date.timeIntervalSince($0.fetchedAt) < 90.0 } ?? false
            let smoothedDelay = smoothedTripDelays[index]
            let resolvedDelay: Int? = smoothedDelay.map { Int($0.rounded()) }
            let delayDouble = smoothedDelay ?? 0.0
            let delayInt = Int(delayDouble.rounded())
            let calibratedNow = (nowSecondsDouble + slot.timeBaseOffset) - delayDouble

            if canTriggerProactiveSiri && !isFreshSiri && proactiveSiriTargets.count < 2,
               !proactiveSiriTargets.contains(where: { $0.siriKey == slot.siriKey || $0.stopName == slot.arrStopName }) {
                let alreadyInFlight = withLock { self.siriFetchInFlight.contains(slot.siriKey) }
                if !alreadyInFlight {
                    proactiveSiriTargets.append((
                        lineCode: slot.meta.normalizedCode,
                        stopName: slot.arrStopName,
                        terminusName: slot.terminusName,
                        siriKey: slot.siriKey
                    ))
                }
            }

            var effectiveConn = slot.conn
            var effectiveOriginName = slot.originName
            var effectiveTerminusName = slot.terminusName
            var effectiveDepCoord = slot.depCoord
            var effectiveArrCoord = slot.arrCoord
            var effectiveDepName = slot.depStopName
            var effectiveArrName = slot.arrStopName
            var effectiveDuration = slot.durationSeconds
            var geometry = geoLookup[index] ?? CachedSegmentGeometry(coordinates: [slot.depCoord, slot.arrCoord])
            var liveElapsedOverride: Double? = nil
            var hasExplicitDwell = false
            var usedLiveJourneyStops = false

            if let liveStops = liveStopsLookup[index] {
                let served = liveStops.filter { $0.skippedStop != true }
                if served.count >= 2 {
                    if let firstServed = served.first?.name, !firstServed.isEmpty {
                        effectiveOriginName = firstServed
                    }
                    if let lastServed = served.last?.name, !lastServed.isEmpty {
                        effectiveTerminusName = lastServed
                    }

                    var arrSecs: [Double] = []
                    var depSecs: [Double] = []
                    arrSecs.reserveCapacity(served.count)
                    depSecs.reserveCapacity(served.count)
                    var lastT = 0.0
                    for (sIdx, st) in served.enumerated() {
                        var a = Double(Self.parseNavitiaHHmmss(st.arrivalTime ?? st.departureTime)
                            ?? Self.parseNavitiaHHmmss(st.baseArrivalTime ?? st.baseDepartureTime)
                            ?? Int32(lastT))
                        var d = Double(Self.parseNavitiaHHmmss(st.departureTime ?? st.arrivalTime)
                            ?? Self.parseNavitiaHHmmss(st.baseDepartureTime ?? st.baseArrivalTime)
                            ?? Int32(a))
                        if sIdx > 0 && a < lastT { a += 86400.0 }
                        if d < a { d = a }
                        lastT = d
                        arrSecs.append(a)
                        depSecs.append(d)
                    }

                    let liveNow = nowSecondsDouble + (depSecs.last ?? 0 >= 86400.0 && nowSecondsDouble < 4 * 3600 ? 86400.0 : 0.0)
                    var segIdx: Int? = nil
                    var atPlatformStopIdx: Int? = nil
                    if liveNow < arrSecs[0] {
                        atPlatformStopIdx = 0
                    } else if liveNow > depSecs[served.count - 1] {
                        atPlatformStopIdx = served.count - 1
                    } else {
                        for i in 0..<served.count {
                            if liveNow >= arrSecs[i] && liveNow < depSecs[i] {
                                atPlatformStopIdx = i
                                break
                            }
                            if i < served.count - 1 && liveNow >= depSecs[i] && liveNow <= arrSecs[i + 1] {
                                segIdx = i
                                break
                            }
                        }
                    }

                    func coordForLiveStop(_ st: VehicleJourneyStop) -> CLLocationCoordinate2D? {
                        if let lat = st.lat, let lon = st.lon {
                            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
                        }
                        let norm = Self.normalizeStopName(st.name)
                        if let idx = store.stopIndexByNormalizedName[norm], idx < store.network.stops.count {
                            let s = store.network.stops[idx]
                            return CLLocationCoordinate2D(latitude: s.latitude, longitude: s.longitude)
                        }
                        return nil
                    }

                    func resolveLiveGeometry(from c0: CLLocationCoordinate2D, to c1: CLLocationCoordinate2D, depName: String, arrName: String, duration: Double) -> CachedSegmentGeometry {
                        let directM = CachedSegmentGeometry.distanceMeters(from: c0, to: c1)
                        guard directM >= 20.0 else {
                            return CachedSegmentGeometry(coordinates: [c0, c1])
                        }
                        let liveSegKey = "live_\(slot.meta.normalizedCodeUpper)_\(Self.normalizeStopName(depName))_\(Self.normalizeStopName(arrName))"
                        let cachedLiveGeo = withLock { () -> CachedSegmentGeometry? in
                            if let g = self.segmentGeometryCache[liveSegKey] {
                                return g
                            }
                            if pendingGeometryJobs.count < 32 && !self.segmentResolutionInFlight.contains(liveSegKey) {
                                pendingGeometryJobs.append((
                                    key: liveSegKey,
                                    lineCode: slot.meta.normalizedCode,
                                    type: slot.meta.transportType,
                                    mapLookupKey: slot.meta.mapLookupKey,
                                    from: c0,
                                    to: c1,
                                    durationSeconds: duration,
                                    directMeters: directM
                                ))
                            }
                            return nil
                        }
                        return cachedLiveGeo ?? CachedSegmentGeometry(coordinates: [c0, c1])
                    }

                    if let stopIdx = atPlatformStopIdx {
                        if stopIdx == served.count - 1 {
                            let prevIdx = max(0, stopIdx - 1)
                            if let c0 = coordForLiveStop(served[prevIdx]), let c1 = coordForLiveStop(served[stopIdx]) {
                                effectiveDepCoord = c0
                                effectiveArrCoord = c1
                                effectiveDepName = served[prevIdx].name
                                effectiveArrName = served[stopIdx].name
                                effectiveDuration = max(15.0, arrSecs[stopIdx] - depSecs[prevIdx])
                                liveElapsedOverride = effectiveDuration
                                hasExplicitDwell = true
                                usedLiveJourneyStops = true
                                geometry = resolveLiveGeometry(from: c0, to: c1, depName: effectiveDepName, arrName: effectiveArrName, duration: effectiveDuration)
                            }
                        } else {
                            let nextIdx = min(served.count - 1, stopIdx + 1)
                            if let c0 = coordForLiveStop(served[stopIdx]), let c1 = coordForLiveStop(served[nextIdx]) {
                                effectiveDepCoord = c0
                                effectiveArrCoord = c1
                                effectiveDepName = served[stopIdx].name
                                effectiveArrName = served[nextIdx].name
                                effectiveDuration = max(15.0, arrSecs[nextIdx] - depSecs[stopIdx])
                                liveElapsedOverride = min(0.0, liveNow - depSecs[stopIdx])
                                hasExplicitDwell = true
                                usedLiveJourneyStops = true
                                geometry = resolveLiveGeometry(from: c0, to: c1, depName: effectiveDepName, arrName: effectiveArrName, duration: effectiveDuration)
                            }
                        }
                    } else if let i = segIdx,
                              let c0 = coordForLiveStop(served[i]),
                              let c1 = coordForLiveStop(served[i + 1]) {
                        let directM = CachedSegmentGeometry.distanceMeters(from: c0, to: c1)
                        if directM >= 20.0 {
                            effectiveDepCoord = c0
                            effectiveArrCoord = c1
                            effectiveDepName = served[i].name
                            effectiveArrName = served[i + 1].name
                            effectiveDuration = max(15.0, arrSecs[i + 1] - depSecs[i])
                            liveElapsedOverride = liveNow - depSecs[i]
                            hasExplicitDwell = (depSecs[i] > arrSecs[i]) || (depSecs[i + 1] > arrSecs[i + 1])
                            usedLiveJourneyStops = true
                            geometry = resolveLiveGeometry(from: c0, to: c1, depName: effectiveDepName, arrName: effectiveArrName, duration: effectiveDuration)
                        }
                    }
                }
            }

            if !usedLiveJourneyStops,
               delayInt != 0 && (calibratedNow < Double(slot.conn.departureTime) || calibratedNow >= Double(slot.conn.arrivalTime)),
               let tripConns = store.tripConnectionsByTripId[slot.conn.tripId],
               let matchedConn = tripConns.first(where: { Double($0.departureTime) <= calibratedNow && Double($0.arrivalTime) > calibratedNow }),
               let mcSlot = Self.makeActiveSlot(conn: matchedConn, timeBaseOffset: slot.timeBaseOffset, meta: slot.meta, store: store) {
                effectiveConn = mcSlot.conn
                effectiveDepCoord = mcSlot.depCoord
                effectiveArrCoord = mcSlot.arrCoord
                effectiveDepName = mcSlot.depStopName
                effectiveArrName = mcSlot.arrStopName
                effectiveDuration = mcSlot.durationSeconds
                let cachedMcGeo = withLock { () -> CachedSegmentGeometry? in
                    if let g = self.segmentGeometryCache[mcSlot.segKey] {
                        return g
                    }
                    if pendingGeometryJobs.count < 32 && !self.segmentResolutionInFlight.contains(mcSlot.segKey) {
                        pendingGeometryJobs.append((
                            key: mcSlot.segKey,
                            lineCode: mcSlot.meta.normalizedCode,
                            type: mcSlot.meta.transportType,
                            mapLookupKey: mcSlot.meta.mapLookupKey,
                            from: mcSlot.depCoord,
                            to: mcSlot.arrCoord,
                            durationSeconds: mcSlot.durationSeconds,
                            directMeters: mcSlot.directMeters
                        ))
                    }
                    return nil
                }
                geometry = cachedMcGeo ?? CachedSegmentGeometry(coordinates: [effectiveDepCoord, effectiveArrCoord])
            }

            // Adapter la durée de trajet (et donc la vitesse) à l'horaire d'arrivée temps réel SIRI pour éviter d'arriver en avance
            if !usedLiveJourneyStops,
               isFreshSiri,
               let siriExpArr = siriEntry?.expectedArrivalSeconds {
                let targetDur = siriExpArr - Double(effectiveConn.departureTime)
                let deltaFromSched = abs(siriExpArr - Double(effectiveConn.arrivalTime))
                if deltaFromSched <= 900.0 && targetDur >= 15.0 {
                    effectiveDuration = max(effectiveDuration * 0.65, min(effectiveDuration * 2.25, targetDur))
                }
            }

            // Vérification finale de vitesse physique sur la géométrie réelle (filtre tout segment anormal)
            let maxKmh = Self.maxRealisticKmh(for: slot.meta.transportType)
            let effectiveTravelSec = max(1.0, effectiveDuration * (effectiveDuration > 35.0 ? 0.84 : 1.0))
            let segKmh = (geometry.totalMeters / effectiveTravelSec) * 3.6
            if slot.vehicleId != selectedVehicleId && segKmh > maxKmh * 1.25 {
                continue
            }

            let depSiriKey = Self.siriCacheKey(lineCode: slot.meta.normalizedCodeUpper, stopName: effectiveDepName)
            let depSiriEntry = withLock { self.siriCache[depSiriKey] }
            let liveNowSec = nowSecondsDouble + slot.timeBaseOffset

            var state = Self.trapezoidalMotionState(
                segmentMeters: geometry.totalMeters,
                durationSeconds: effectiveDuration,
                elapsedSeconds: liveElapsedOverride ?? (calibratedNow - Double(effectiveConn.departureTime)),
                transportType: slot.meta.transportType,
                lineCode: slot.meta.normalizedCode,
                hasExplicitDwell: hasExplicitDwell,
                departureStationName: effectiveDepName,
                arrivalStationName: effectiveArrName,
                sinuosityRatio: Self.segmentSinuosityRatio(for: geometry)
            )

            // Retenir le train à quai tant que le "0" (arrivée imminente) est encore affiché en temps réel
            if let depHold = Self.imminentZeroHoldState(
                entry: depSiriEntry,
                terminusName: effectiveTerminusName,
                at: date,
                liveNowSeconds: liveNowSec
            ) {
                state = (
                    travelT: 0.0,
                    speedKmh: 0,
                    isAtStation: true,
                    remainingSeconds: max(1, Int(effectiveDuration.rounded())),
                    departureRemainingSeconds: depHold
                )
            } else if (state.travelT >= 0.99 || calibratedNow >= Double(effectiveConn.arrivalTime)),
                      let arrHold = Self.imminentZeroHoldState(
                          entry: siriEntry,
                          terminusName: effectiveTerminusName,
                          at: date,
                          liveNowSeconds: liveNowSec
                      ) {
                state = (
                    travelT: 1.0,
                    speedKmh: 0,
                    isAtStation: true,
                    remainingSeconds: 0,
                    departureRemainingSeconds: arrHold
                )
            }
            let travelT = state.travelT
            let isAtStation = state.isAtStation
            let remainingSecs = state.remainingSeconds
            let nextDwell = Self.expectedStationDwellSeconds(
                for: slot.meta.transportType,
                lineCode: slot.meta.normalizedCode,
                stationName: effectiveArrName
            )

            let headDist = travelT * geometry.totalMeters
            let headSample = geometry.sample(atDistanceMeters: headDist)

            let compEntry = lineCompositionLookup[index]
            let isFreshLineComp = compEntry.map { date.timeIntervalSince($0.fetchedAt) < 180.0 } ?? false
            let composition: VehicleComposition = {
                if isFreshSiri, let siriComp = siriEntry?.composition, siriComp != .unknown {
                    return siriComp
                }
                if isFreshLineComp, let cachedComp = compEntry?.composition, cachedComp != .unknown {
                    return cachedComp
                }
                return Self.defaultComposition(
                    for: slot.meta.transportType,
                    lineCode: slot.meta.normalizedCodeUpper,
                    at: date,
                    calendar: parisCalendar
                )
            }()
            let dataSource: LiveVehicleDataSource = (usedLiveJourneyStops || smoothedDelay != nil || isFreshSiri || isFreshLineDelay) ? .siriRealTimeCalibrated : .scheduleEstimated

            let effectiveLen = min(geometry.totalMeters * 0.85, blobLengthMeters)
            let curveCoords: [CLLocationCoordinate2D]
            var trailingCoord: CLLocationCoordinate2D? = nil
            var trailingBearing: Double? = nil
            var trailingCurveCoords: [CLLocationCoordinate2D] = []

            if composition == .doubleUnit {
                let unitLen = max(12.0, effectiveLen * 0.58)
                let gapLen = max(10.0, effectiveLen * 0.34)
                let unitHalf = unitLen * 0.5
                let centerShift = (unitLen + gapLen) * 0.5
                let frontCenter = headDist + centerShift
                let rearCenter = headDist - centerShift

                curveCoords = geometry.sliceCentered(atDistanceMeters: frontCenter, halfLengthMeters: unitHalf)
                trailingCurveCoords = geometry.sliceCentered(atDistanceMeters: rearCenter, halfLengthMeters: unitHalf)

                let tailSample = geometry.sample(atDistanceMeters: min(geometry.totalMeters, max(0.0, rearCenter)))
                if trailingCurveCoords.count >= 2,
                   let firstPt = trailingCurveCoords.first,
                   let lastPt = trailingCurveCoords.last {
                    trailingCoord = CLLocationCoordinate2D(
                        latitude: (firstPt.latitude + lastPt.latitude) * 0.5,
                        longitude: (firstPt.longitude + lastPt.longitude) * 0.5
                    )
                } else {
                    trailingCoord = tailSample.coordinate
                }
                trailingBearing = tailSample.bearing
            } else {
                curveCoords = geometry.sliceCentered(atDistanceMeters: headDist, halfLengthMeters: effectiveLen * 0.5)
            }

            let speedKmh: Int = state.speedKmh

            let vehicleObj = LiveVehicle(
                id: slot.vehicleId,
                tripId: effectiveConn.tripId,
                lineCode: slot.meta.normalizedCode,
                lineDisplayName: slot.meta.displayName,
                transportType: slot.meta.transportType,
                colorHex: slot.meta.colorHex,
                coordinate: headSample.coordinate,
                bearingDegrees: headSample.bearing,
                curveCoordinates: curveCoords,
                trailingCoordinate: trailingCoord,
                trailingBearingDegrees: trailingBearing,
                trailingCurveCoordinates: trailingCurveCoords,
                originName: effectiveOriginName,
                terminusName: effectiveTerminusName,
                previousStopName: effectiveDepName,
                nextStopName: effectiveArrName,
                segmentProgress: travelT,
                secondsToNextStop: remainingSecs,
                estimatedSpeedKmh: speedKmh,
                isAtStation: isAtStation,
                departureSecondsRemaining: state.departureRemainingSeconds,
                nextStopDwellSeconds: nextDwell,
                composition: composition,
                dataSource: dataSource,
                missionCode: (isFreshSiri ? siriEntry?.missionCode : nil)
                    ?? MissionCodeCatalog.missionCode(
                        forLine: slot.meta.normalizedCodeUpper,
                        type: slot.meta.transportType,
                        originName: effectiveOriginName,
                        terminusName: effectiveTerminusName
                    ),
                platformName: isFreshSiri ? siriEntry?.platformName : nil,
                delaySeconds: resolvedDelay,
                rollingStockSummary: slot.meta.rollingStockSummary,
                busLineHintId: nil
            )
            vehicles.append(vehicleObj)

            if canTriggerProactiveSiri,
               liveStopsLookup[index] == nil,
               proactiveJourneyTargets.count < 2,
               (slot.meta.transportType == .rer || slot.meta.transportType == .transilien || slot.meta.transportType == .train),
               !proactiveJourneyTargets.contains(where: { $0.vehicle.id == slot.vehicleId }) {
                let alreadyFetching = withLock { self.liveJourneyFetchInFlight.contains(slot.vehicleId) }
                if !alreadyFetching {
                    proactiveJourneyTargets.append((vehicle: vehicleObj, stopName: effectiveArrName))
                }
            }
        }

        if !pendingGeometryJobs.isEmpty {
            resolveGeometriesInBackground(pendingGeometryJobs, synchronous: allowSynchronousColdScan)
        }

        if !proactiveSiriTargets.isEmpty {
            triggerProactiveSIRICalibration(for: proactiveSiriTargets)
        }

        if !proactiveJourneyTargets.isEmpty {
            triggerProactiveLiveJourneyFetch(for: proactiveJourneyTargets)
        }

        if let focusedLine, focusedLine.type == .bus {
            let busVehicles = estimatedBusVehicles(for: focusedLine, at: date)
            vehicles.append(contentsOf: busVehicles)
        }

        return vehicles
    }

    private func scheduleBackgroundScan(
        store: PreparedStore,
        interruptedKeys: Set<String>,
        at date: Date,
        nowSeconds: Int32,
        visibleRect: MKMapRect,
        zoomBucket: Int,
        filterKey: FilterKey,
        activeCategories: Set<String>,
        favoriteLines: Set<String>,
        focusedFilter: (code: String, type: TransportType)?,
        journeyLineKeys: Set<String>?,
        selectedVehicleId: String?
    ) {
        let shouldLaunch = withLock { () -> Bool in
            if self.isBackgroundScanInFlight { return false }
            self.isBackgroundScanInFlight = true
            return true
        }
        guard shouldLaunch else { return }

        let coveredRect = visibleRect.insetBy(dx: -visibleRect.size.width * 0.65, dy: -visibleRect.size.height * 0.65)
        scanQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.withLock {
                    self.isBackgroundScanInFlight = false
                }
            }
            let slots = Self.scanActiveSlots(
                store: store,
                interruptedKeys: interruptedKeys,
                nowSeconds: nowSeconds,
                coveredRect: coveredRect,
                zoomBucket: zoomBucket,
                activeCategories: activeCategories,
                favoriteLines: favoriteLines,
                focusedFilter: focusedFilter,
                journeyLineKeys: journeyLineKeys,
                selectedVehicleId: selectedVehicleId
            )
            let newScan = CachedScanSnapshot(
                scannedAt: date,
                filterKey: filterKey,
                interruptedKeys: interruptedKeys,
                coveredRect: coveredRect,
                slots: slots
            )
            self.withLock {
                self.cachedScan = newScan
            }
        }
    }

    private static func makeActiveSlot(
        conn: Connection,
        timeBaseOffset: Double,
        meta: LineMetadata,
        store: PreparedStore
    ) -> ActiveSlot? {
        let net = store.network
        let depIdx = Int(conn.departureStop)
        let arrIdx = Int(conn.arrivalStop)
        guard depIdx >= 0, depIdx < net.stops.count, arrIdx >= 0, arrIdx < net.stops.count else { return nil }
        let depStop = net.stops[depIdx]
        let arrStop = net.stops[arrIdx]

        let depKey = lineStopPairKey(lineId: conn.lineId, stopId: conn.departureStop)
        let arrKey = lineStopPairKey(lineId: conn.lineId, stopId: conn.arrivalStop)
        let depCoord = store.resolvedCoordsByLineAndStop[depKey]
            ?? CLLocationCoordinate2D(latitude: depStop.latitude, longitude: depStop.longitude)
        let arrCoord = store.resolvedCoordsByLineAndStop[arrKey]
            ?? CLLocationCoordinate2D(latitude: arrStop.latitude, longitude: arrStop.longitude)

        // Garde-fou physique : filtrer les tronçons nuls (arrêts superposés) ou aux vitesses irréalistes
        let durationSec = max(1.0, Double(conn.arrivalTime - conn.departureTime))
        let directMeters = CachedSegmentGeometry.distanceMeters(from: depCoord, to: arrCoord)
        guard directMeters >= 20.0 else { return nil }
        let impliedKmh = (directMeters / durationSec) * 3.6
        guard impliedKmh <= maxRealisticKmh(for: meta.transportType) else { return nil }

        let endpoints = store.tripEndpointsByTripId[conn.tripId]
        let arrNorm = arrIdx < store.normalizedStopNames.count
            ? store.normalizedStopNames[arrIdx]
            : normalizeStopName(arrStop.name)

        return ActiveSlot(
            vehicleId: "trip_\(conn.tripId)",
            conn: conn,
            timeBaseOffset: timeBaseOffset,
            meta: meta,
            depCoord: depCoord,
            arrCoord: arrCoord,
            depStopName: depStop.name,
            arrStopName: arrStop.name,
            originName: endpoints?.origin ?? depStop.name,
            terminusName: endpoints?.terminus ?? arrStop.name,
            segKey: "\(conn.lineId)_\(conn.departureStop)_\(conn.arrivalStop)",
            siriKey: "\(meta.normalizedCodeUpper)|\(arrNorm)",
            durationSeconds: durationSec,
            directMeters: directMeters
        )
    }

    private static func advanceExpiredSlot(
        _ slot: ActiveSlot,
        at nowSecondsDouble: Double,
        store: PreparedStore
    ) -> ActiveSlot? {
        guard let conns = store.tripConnectionsByTripId[slot.conn.tripId] else { return nil }
        let targetTime = nowSecondsDouble + slot.timeBaseOffset
        if let activeConn = conns.first(where: {
            Double($0.departureTime) <= targetTime && Double($0.arrivalTime) > targetTime
        }) {
            return makeActiveSlot(conn: activeConn, timeBaseOffset: slot.timeBaseOffset, meta: slot.meta, store: store)
        }
        if let waitingIdx = conns.indices.dropLast().first(where: { idx in
            Double(conns[idx].arrivalTime) <= targetTime && Double(conns[idx + 1].departureTime) > targetTime
        }) {
            return makeActiveSlot(conn: conns[waitingIdx + 1], timeBaseOffset: slot.timeBaseOffset, meta: slot.meta, store: store)
        }
        return nil
    }

    private static func scanActiveSlots(
        store: PreparedStore,
        interruptedKeys: Set<String>,
        nowSeconds: Int32,
        coveredRect: MKMapRect,
        zoomBucket: Int,
        activeCategories: Set<String>,
        favoriteLines: Set<String>,
        focusedFilter: (code: String, type: TransportType)?,
        journeyLineKeys: Set<String>?,
        selectedVehicleId: String?
    ) -> [ActiveSlot] {
        let net = store.network
        let candidatePasses: [(searchTime: Int32, offset: Double)] = nowSeconds < 4 * 3600
            ? [(nowSeconds, 0.0), (nowSeconds + 86400, 86400.0)]
            : [(nowSeconds, 0.0)]

        var seenTrips = Set<Int32>()
        var result: [ActiveSlot] = []
        result.reserveCapacity(96)

        for pass in candidatePasses {
            let startIdx = firstConnectionIndex(in: net.connections, departingAtOrAfter: pass.searchTime - store.maxSegmentDurationSeconds)
            let count = net.connections.count
            guard startIdx < count else { continue }

            for idx in startIdx..<count {
                let conn = net.connections[idx]
                if conn.departureTime > pass.searchTime {
                    break
                }
                guard conn.arrivalTime > pass.searchTime else { continue }
                guard !seenTrips.contains(conn.tripId) else { continue }
                guard let meta = store.lineMetadataById[conn.lineId] else { continue }

                let lineLookup = "\(meta.transportType.rawValue)|\(meta.normalizedCodeUpper)"
                let vehicleId = "trip_\(conn.tripId)"
                let isSelectedTrip = (selectedVehicleId == vehicleId)

                if let focused = focusedFilter {
                    let matchesType = meta.transportType == focused.type
                        || (focused.type == .train && meta.transportType == .transilien)
                        || (focused.type == .transilien && meta.transportType == .train)
                    guard matchesType && meta.normalizedCodeUpper == focused.code else { continue }
                } else if let jKeys = journeyLineKeys {
                    guard jKeys.contains(lineLookup) else { continue }
                } else {
                    if interruptedKeys.contains(lineLookup) {
                        continue
                    }
                    if !isSelectedTrip {
                        if zoomBucket >= 3 {
                            continue
                        } else if zoomBucket == 2 {
                            guard meta.transportType == .rer || meta.transportType == .transilien else { continue }
                        } else if zoomBucket == 1 {
                            guard meta.transportType != .tram else { continue }
                        }
                    }

                    let isCategoryEnabled: Bool = {
                        switch meta.transportType {
                        case .metro: return activeCategories.contains("Métro")
                        case .rer, .transilien, .train: return activeCategories.contains("RER / Train")
                        case .tram: return activeCategories.contains("Tram")
                        case .bus: return activeCategories.contains("Bus")
                        case .cable: return true
                        }
                    }()
                    let isFavorite = favoriteLines.contains(meta.normalizedCode)
                    guard isCategoryEnabled || isFavorite || isSelectedTrip else { continue }
                }

                guard let slot = makeActiveSlot(conn: conn, timeBaseOffset: pass.offset, meta: meta, store: store) else {
                    continue
                }

                // Garde-fou runtime : éviter deux trains fantômes quasi superposés sur le même segment (< 20 s d'écart)
                if !isSelectedTrip,
                   result.contains(where: { existing in
                       existing.conn.lineId == conn.lineId
                           && existing.conn.departureStop == conn.departureStop
                           && existing.conn.arrivalStop == conn.arrivalStop
                           && abs(existing.conn.departureTime - conn.departureTime) < 20
                   }) {
                    continue
                }

                let depPoint = MKMapPoint(slot.depCoord)
                let arrPoint = MKMapPoint(slot.arrCoord)
                let segRect = MKMapRect(
                    x: min(depPoint.x, arrPoint.x),
                    y: min(depPoint.y, arrPoint.y),
                    width: max(1, abs(arrPoint.x - depPoint.x)),
                    height: max(1, abs(arrPoint.y - depPoint.y))
                )
                if !isSelectedTrip && !coveredRect.intersects(segRect) {
                    continue
                }

                seenTrips.insert(conn.tripId)
                result.append(slot)
            }
        }

        return result
    }

    // MARK: - Détail complet de course (Timeline)

    /// Reconstitue la liste complète des arrêts du train pour `LiveVehicleDetailSheet`.
    func tripDetail(for vehicle: LiveVehicle, at date: Date) -> LiveVehicleTripDetail? {
        if let cachedLive = withLock({ self.liveJourneyStopsCache[vehicle.id] }),
           date.timeIntervalSince(cachedLive.fetchedAt) < 300.0,
           let liveDetail = buildLiveTripDetail(for: vehicle, liveStops: cachedLive.stops, at: date) {
            return liveDetail
        }

        guard let tripId = vehicle.tripId else { return nil }

        let store = withLock { self.preparedStore }
        guard let store, let conns = store.tripConnectionsByTripId[tripId], !conns.isEmpty else { return nil }
        let net = store.network
        let resolvedMap = store.resolvedCoordsByLineAndStop

        let midnight = parisCalendar.startOfDay(for: date)
        let rawSec = Int32(max(0, Int(date.timeIntervalSince(midnight))))
        let dayShiftSeconds: Int32 = (conns.last?.arrivalTime ?? 0) >= 86400 && rawSec < 4 * 3600 ? 86400 : 0
        let nowSec = rawSec + dayShiftSeconds
        let serviceMidnight = midnight.addingTimeInterval(TimeInterval(-dayShiftSeconds))
        let delayOffset = Int32(vehicle.delaySeconds ?? 0)

        var stops: [LiveVehicleStopProgress] = []
        stops.reserveCapacity(conns.count + 1)

        var currentSegIdx = 0
        var foundActive = false

        for (index, conn) in conns.enumerated() {
            let depIdx = Int(conn.departureStop)
            guard depIdx >= 0, depIdx < net.stops.count else { continue }
            let stop = net.stops[depIdx]
            let coord = resolvedMap[Self.lineStopPairKey(lineId: conn.lineId, stopId: conn.departureStop)]
                ?? CLLocationCoordinate2D(latitude: stop.latitude, longitude: stop.longitude)

            let isPassed = conn.departureTime <= nowSec
            if !foundActive && conn.departureTime <= nowSec && conn.arrivalTime > nowSec {
                currentSegIdx = index
                foundActive = true
            }
            let estDate = serviceMidnight.addingTimeInterval(TimeInterval(conn.departureTime + delayOffset))
            stops.append(
                LiveVehicleStopProgress(
                    id: stop.id,
                    stopName: stop.name,
                    coordinate: coord,
                    scheduledTimeSeconds: conn.departureTime,
                    estimatedDate: estDate,
                    isPassed: isPassed,
                    isNextStop: false
                )
            )
        }

        if let lastConn = conns.last {
            let arrIdx = Int(lastConn.arrivalStop)
            if arrIdx >= 0, arrIdx < net.stops.count {
                let lastStop = net.stops[arrIdx]
                let coord = resolvedMap[Self.lineStopPairKey(lineId: lastConn.lineId, stopId: lastConn.arrivalStop)]
                    ?? CLLocationCoordinate2D(latitude: lastStop.latitude, longitude: lastStop.longitude)
                let isPassed = lastConn.arrivalTime <= nowSec
                let estDate = serviceMidnight.addingTimeInterval(TimeInterval(lastConn.arrivalTime + delayOffset))
                stops.append(
                    LiveVehicleStopProgress(
                        id: lastStop.id,
                        stopName: lastStop.name,
                        coordinate: coord,
                        scheduledTimeSeconds: lastConn.arrivalTime,
                        estimatedDate: estDate,
                        isPassed: isPassed,
                        isNextStop: false
                    )
                )
            }
        }

        let nextIdx = min(stops.count - 1, currentSegIdx + 1)
        if nextIdx >= 0 && nextIdx < stops.count {
            let s = stops[nextIdx]
            stops[nextIdx] = LiveVehicleStopProgress(
                id: s.id,
                stopName: s.stopName,
                coordinate: s.coordinate,
                scheduledTimeSeconds: s.scheduledTimeSeconds,
                estimatedDate: s.estimatedDate,
                isPassed: false,
                isNextStop: true
            )
        }

        let remainingStops = max(0, stops.count - 1 - currentSegIdx)
        let lastTime = conns.last?.arrivalTime ?? nowSec
        let remainingMinutes = max(0, Int(ceil(Double(lastTime + delayOffset - nowSec) / 60.0)))

        return LiveVehicleTripDetail(
            vehicle: vehicle,
            stops: stops,
            currentSegmentIndex: currentSegIdx,
            remainingStopsCount: remainingStops,
            remainingMinutesToTerminus: remainingMinutes
        )
    }

    private static func parseNavitiaHHmmss(_ raw: String?) -> Int32? {
        guard let raw, raw.count >= 6 else { return nil }
        let digits = raw.filter(\.isNumber)
        guard digits.count >= 6 else { return nil }
        let start = digits.startIndex
        let hStr = digits[start..<digits.index(start, offsetBy: 2)]
        let mStr = digits[digits.index(start, offsetBy: 2)..<digits.index(start, offsetBy: 4)]
        let sStr = digits[digits.index(start, offsetBy: 4)..<digits.index(start, offsetBy: 6)]
        guard let h = Int32(hStr), let m = Int32(mStr), let s = Int32(sStr) else { return nil }
        return h * 3600 + m * 60 + s
    }

    private func buildLiveTripDetail(
        for vehicle: LiveVehicle,
        liveStops rawLiveStops: [VehicleJourneyStop],
        at date: Date
    ) -> LiveVehicleTripDetail? {
        // Exclure les arrêts volontairement sautés par une mission express/semi-directe (skipped_stop == true && deleted_stop != true),
        // tout en conservant les arrêts réellement supprimés en temps réel (deleted_stop == true).
        let liveStops = rawLiveStops.filter { !($0.skippedStop == true && $0.deletedStop != true) }
        guard liveStops.count >= 2 else { return nil }

        let midnight = parisCalendar.startOfDay(for: date)
        let rawSec = Int32(max(0, Int(date.timeIntervalSince(midnight))))

        var arrSeconds: [Int32] = []
        var stopSeconds: [Int32] = []
        var baseStopSeconds: [Int32?] = []
        arrSeconds.reserveCapacity(liveStops.count)
        stopSeconds.reserveCapacity(liveStops.count)
        baseStopSeconds.reserveCapacity(liveStops.count)
        var lastSec: Int32 = 0
        var lastBaseSec: Int32 = 0
        for (idx, st) in liveStops.enumerated() {
            var aSec = Self.parseNavitiaHHmmss(st.arrivalTime ?? st.departureTime)
                ?? Self.parseNavitiaHHmmss(st.baseArrivalTime ?? st.baseDepartureTime)
                ?? lastSec
            var sec = Self.parseNavitiaHHmmss(st.departureTime ?? st.arrivalTime)
                ?? Self.parseNavitiaHHmmss(st.baseDepartureTime ?? st.baseArrivalTime)
                ?? aSec
            if idx > 0 && aSec < lastSec {
                aSec += 86400
            }
            if sec < aSec {
                sec = aSec
            }
            lastSec = sec
            arrSeconds.append(aSec)
            stopSeconds.append(sec)

            if var bSec = Self.parseNavitiaHHmmss(st.baseDepartureTime ?? st.baseArrivalTime) {
                if idx > 0 && bSec < lastBaseSec {
                    bSec += 86400
                }
                lastBaseSec = bSec
                baseStopSeconds.append(bSec)
            } else {
                baseStopSeconds.append(nil)
            }
        }

        let maxSec = max(stopSeconds.last ?? 0, baseStopSeconds.compactMap { $0 }.last ?? 0)
        let dayShiftSeconds: Int32 = maxSec >= 86400 && rawSec < 4 * 3600 ? 86400 : 0
        let nowSec = rawSec + dayShiftSeconds
        let serviceMidnight = midnight.addingTimeInterval(TimeInterval(-dayShiftSeconds))

        let activeIndices = liveStops.indices.filter { liveStops[$0].deletedStop != true }
        var currentSegIdx = activeIndices.first ?? 0
        if let lastActive = activeIndices.last, nowSec >= stopSeconds[lastActive] {
            currentSegIdx = activeIndices.count >= 2 ? activeIndices[activeIndices.count - 2] : lastActive
        } else if activeIndices.count >= 2 {
            for pos in 0..<(activeIndices.count - 1) {
                let i0 = activeIndices[pos]
                let i1 = activeIndices[pos + 1]
                if nowSec >= stopSeconds[i0] && nowSec < stopSeconds[i1] {
                    currentSegIdx = i0
                    break
                }
            }
        }
        let nextActiveIdx = activeIndices.first(where: { $0 > currentSegIdx })

        let store = withLock { self.preparedStore }
        var stops: [LiveVehicleStopProgress] = []
        stops.reserveCapacity(liveStops.count)

        var baselineMap = withLock { self.baselineRealTimeStopDates[vehicle.id] ?? [:] }
        var baselineUpdated = false

        for (index, st) in liveStops.enumerated() {
            let sec = stopSeconds[index]
            let currentDate = serviceMidnight.addingTimeInterval(TimeInterval(sec))
            let stopKey = "\(index)|\(Self.normalizeStopName(st.name))"

            if baselineMap[stopKey] == nil {
                baselineMap[stopKey] = currentDate
                baselineUpdated = true
            }

            let navitiaBaseDate = baseStopSeconds[index].map { serviceMidnight.addingTimeInterval(TimeInterval($0)) }
            let previousBaselineDate = baselineMap[stopKey]
            let referenceDate: Date? = {
                switch (navitiaBaseDate, previousBaselineDate) {
                case let (a?, b?): return min(a, b)
                case let (a?, nil): return a
                case let (nil, b?): return b
                case (nil, nil): return nil
                }
            }()

            let delayMins: Int
            let baseDateForUI: Date?
            if let ref = referenceDate, currentDate.timeIntervalSince(ref) >= 55.0 {
                delayMins = max(1, Int((currentDate.timeIntervalSince(ref) / 60.0).rounded()))
                baseDateForUI = ref
            } else {
                delayMins = 0
                baseDateForUI = nil
            }

            let matchedNetStop = store?.network.stops.first(where: {
                Self.normalizeStopName($0.name) == Self.normalizeStopName(st.name)
            })
            let coord: CLLocationCoordinate2D
            if let lat = st.lat, let lon = st.lon {
                coord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            } else if let netStop = matchedNetStop {
                coord = CLLocationCoordinate2D(latitude: netStop.latitude, longitude: netStop.longitude)
            } else {
                coord = vehicle.coordinate
            }

            let isCancelled = (st.deletedStop == true)
            let isPassed = !isCancelled && sec <= nowSec && index <= currentSegIdx
            let isNext = !isCancelled && (index == nextActiveIdx) && nowSec < (stopSeconds.last ?? 0)
            let arrDate = serviceMidnight.addingTimeInterval(TimeInterval(arrSeconds[index]))
            stops.append(
                LiveVehicleStopProgress(
                    id: matchedNetStop?.id ?? Int32(index),
                    stopName: st.name,
                    coordinate: coord,
                    scheduledTimeSeconds: sec,
                    arrivalDate: arrDate,
                    estimatedDate: currentDate,
                    isPassed: isPassed,
                    isNextStop: isNext,
                    baseScheduledDate: baseDateForUI,
                    delayMinutes: delayMins,
                    isCancelled: isCancelled,
                    isRealTime: vehicle.dataSource == .siriRealTimeCalibrated
                )
            )
        }

        if baselineUpdated {
            withLock {
                self.baselineRealTimeStopDates[vehicle.id] = baselineMap
            }
        }

        let remainingStops = activeIndices.filter { $0 > currentSegIdx }.count
        let lastTime = activeIndices.last.map { stopSeconds[$0] } ?? nowSec
        let remainingMinutes = max(0, Int(ceil(Double(lastTime - nowSec) / 60.0)))

        return LiveVehicleTripDetail(
            vehicle: vehicle,
            stops: stops,
            currentSegmentIndex: currentSegIdx,
            remainingStopsCount: remainingStops,
            remainingMinutesToTerminus: remainingMinutes
        )
    }

    // MARK: - Trains réels depuis FlowServerRust (/api/live-trains)

    func applyServerLiveTrainsForTesting(_ trains: [ServerLiveTrainDTO], fetchedAt: Date = Date()) {
        withLock {
            self.disableNetworkFetchForTesting = true
            self.serverLiveTrainsById = Dictionary(uniqueKeysWithValues: trains.map { ($0.id, $0) })
            self.serverLiveTrainsVersion = 1
            self.serverLiveTrainsEpoch = "test"
            self.lastServerLiveTrainsFetchAt = fetchedAt
            self.lastServerLiveTrainsPruneAt = fetchedAt
            for t in trains {
                self.liveJourneyStopsCache[t.id] = (stops: t.stops, fetchedAt: fetchedAt)
            }
        }
    }

    func applyServerLiveTrainsResponseForTesting(_ response: ServerLiveTrainsResponse, at date: Date = Date()) {
        withLock {
            self.disableNetworkFetchForTesting = true
            self.applyServerLiveTrainsResponseLocked(response, at: date)
            self.lastServerLiveTrainsFetchAt = date
        }
    }

    func clearServerLiveTrainsForTesting() {
        withLock {
            self.disableNetworkFetchForTesting = false
            self.serverLiveTrainsById.removeAll()
            self.serverLiveTrainsVersion = 0
            self.serverLiveTrainsEpoch = nil
            self.lastServerLiveTrainsFetchAt = .distantPast
            self.lastServerLiveTrainsPruneAt = .distantPast
            self.baselineRealTimeStopDates.removeAll()
        }
    }

    func resetServerLiveTrainsCache() {
        withLock {
            self.serverLiveTrainsById.removeAll()
            self.serverLiveTrainsVersion = 0
            self.serverLiveTrainsEpoch = nil
            self.lastServerLiveTrainsFetchAt = .distantPast
            self.lastServerLiveTrainsPruneAt = .distantPast
            self.baselineRealTimeStopDates.removeAll()
        }
    }

    /// Purge immédiatement les tracés en cache et l'état de scan lors d'un changement de ville
    /// afin d'éviter tout affichage résiduel d'un véhicule ou d'une polyline de l'ancienne ville.
    func resetForCitySwitch(to city: FlowCityId) {
        withLock {
            self.mapPolylinesByLineKey.removeAll(keepingCapacity: true)
            self.mapLinesGeneration &+= 1
            self.segmentGeometryCache.removeAll(keepingCapacity: true)
            self.segmentResolutionInFlight.removeAll(keepingCapacity: true)
            self.cachedScan = nil
        }
        prefetchLiveTrainsIfNeeded(for: city)
    }

    func prefetchServerLiveTrainsIfNeeded() {
        refreshServerLiveTrainsIfNeeded(at: Date())
    }

    func applyServerLiveTrainsPushDelta(_ delta: ServerLiveTrainsResponse, at now: Date = Date()) {
        let needsResync = withLock { () -> Bool in
            guard let deltaEpoch = delta.epoch,
                  deltaEpoch == self.serverLiveTrainsEpoch,
                  (delta.baseVersion ?? 0) <= self.serverLiveTrainsVersion else {
                return true
            }
            self.applyDeltaLocked(
                added: delta.added ?? [],
                updated: delta.updated ?? [],
                removed: delta.removed ?? [],
                newVersion: max(self.serverLiveTrainsVersion, delta.version ?? self.serverLiveTrainsVersion),
                at: now
            )
            self.pruneExpiredServerLiveTrainsLocked(at: now)
            self.lastServerLiveTrainsFetchAt = now
            return false
        }
        if needsResync {
            withLock {
                self.lastServerLiveTrainsFetchAt = .distantPast
            }
            refreshServerLiveTrainsIfNeeded(at: now)
        }
    }

    private func applyDeltaLocked(
        added: [ServerLiveTrainDTO],
        updated: [ServerLiveTrainDTO],
        removed: [String],
        newVersion: UInt64,
        at now: Date
    ) {
        for t in added {
            self.serverLiveTrainsById[t.id] = t
            self.liveJourneyStopsCache[t.id] = (stops: t.stops, fetchedAt: now)
        }
        for t in updated {
            self.serverLiveTrainsById[t.id] = t
            self.liveJourneyStopsCache[t.id] = (stops: t.stops, fetchedAt: now)
        }
        for id in removed {
            self.serverLiveTrainsById.removeValue(forKey: id)
            self.liveJourneyStopsCache.removeValue(forKey: id)
            self.baselineRealTimeStopDates.removeValue(forKey: id)
        }
        self.serverLiveTrainsVersion = newVersion
    }

    private func applyServerLiveTrainsResponseLocked(_ response: ServerLiveTrainsResponse, at now: Date) {
        if let updatedAt = response.updatedAt {
            let nowMs = UInt64(max(0, now.timeIntervalSince1970 * 1000.0))
            if nowMs > updatedAt && (nowMs - updatedAt) > 300_000 {
                self.serverLiveTrainsById.removeAll()
                self.liveJourneyStopsCache.removeAll()
                self.baselineRealTimeStopDates.removeAll()
                self.serverLiveTrainsVersion = 0
                self.serverLiveTrainsEpoch = nil
                return
            }
        }

        let canApplyDelta = (response.mode == "delta")
            && (response.epoch != nil)
            && (response.epoch == self.serverLiveTrainsEpoch)

        if canApplyDelta {
            self.applyDeltaLocked(
                added: response.added ?? [],
                updated: response.updated ?? [],
                removed: response.removed ?? [],
                newVersion: response.version ?? self.serverLiveTrainsVersion,
                at: now
            )
        } else {
            let incoming = response.trains ?? []
            var nextMap: [String: ServerLiveTrainDTO] = [:]
            nextMap.reserveCapacity(incoming.count)
            for t in incoming {
                nextMap[t.id] = t
                self.liveJourneyStopsCache[t.id] = (stops: t.stops, fetchedAt: now)
            }
            for oldId in self.serverLiveTrainsById.keys where nextMap[oldId] == nil {
                self.liveJourneyStopsCache.removeValue(forKey: oldId)
                self.baselineRealTimeStopDates.removeValue(forKey: oldId)
            }
            self.serverLiveTrainsById = nextMap
            self.serverLiveTrainsVersion = response.version ?? 0
            self.serverLiveTrainsEpoch = response.epoch
        }
        self.pruneExpiredServerLiveTrainsLocked(at: now)
    }

    private func pruneExpiredServerLiveTrainsLocked(at date: Date) {
        self.lastServerLiveTrainsPruneAt = date
        guard !self.serverLiveTrainsById.isEmpty else { return }
        let nowMs = UInt64(max(0, date.timeIntervalSince1970 * 1000.0))
        let midnight = parisCalendar.startOfDay(for: date)
        let rawSec = date.timeIntervalSince(midnight)

        var expiredIds: [String] = []
        for (id, train) in self.serverLiveTrainsById {
            if let exp = train.expiresAtMs {
                if nowMs >= exp {
                    expiredIds.append(id)
                }
                continue
            }
            // Fallback local : max(arrivée théorique, arrivée temps réel) + 120s
            let served = train.stops.filter { $0.skippedStop != true && $0.deletedStop != true }
            guard !served.isEmpty else {
                expiredIds.append(id)
                continue
            }
            var lastRt = 0.0
            var lastBase = 0.0
            for (idx, st) in served.enumerated() {
                var rt = Double(Self.parseNavitiaHHmmss(st.arrivalTime ?? st.departureTime)
                    ?? Self.parseNavitiaHHmmss(st.baseArrivalTime ?? st.baseDepartureTime)
                    ?? Int32(lastRt))
                if idx > 0 && rt < lastRt {
                    if lastRt - rt > 6 * 3600 { rt += 86400.0 } else { rt = lastRt }
                }
                lastRt = rt

                var b = Double(Self.parseNavitiaHHmmss(st.baseArrivalTime ?? st.baseDepartureTime) ?? Int32(rt))
                if idx > 0 && b < lastBase {
                    if lastBase - b > 6 * 3600 { b += 86400.0 } else { b = lastBase }
                }
                lastBase = b
            }
            let effectiveLast = max(lastRt, lastBase)
            let liveNow = rawSec + (effectiveLast >= 86400.0 && rawSec < 4 * 3600 ? 86400.0 : 0.0)
            if liveNow >= effectiveLast + 30.0 {
                expiredIds.append(id)
            }
        }

        for id in expiredIds {
            self.serverLiveTrainsById.removeValue(forKey: id)
            self.liveJourneyStopsCache.removeValue(forKey: id)
            self.baselineRealTimeStopDates.removeValue(forKey: id)
        }
    }

    private func refreshServerLiveTrainsIfNeeded(at date: Date) {
        let syncParams = withLock { () -> (since: UInt64?, epoch: String?)? in
            if self.disableNetworkFetchForTesting { return nil }
            if self.lastServerLiveTrainsFetchAt != .distantPast && date.timeIntervalSince(self.lastServerLiveTrainsFetchAt) > 300.0 {
                self.serverLiveTrainsById.removeAll()
                self.serverLiveTrainsVersion = 0
                self.serverLiveTrainsEpoch = nil
            }
            guard FlowServerService.shared.isEnabled else { return nil }
            if self.isServerLiveTrainsFetchInFlight { return nil }
            guard date.timeIntervalSince(self.lastServerLiveTrainsFetchAt) >= 20.0 else { return nil }
            self.isServerLiveTrainsFetchInFlight = true
            let since: UInt64? = (self.serverLiveTrainsVersion > 0 && self.serverLiveTrainsEpoch != nil)
                ? self.serverLiveTrainsVersion
                : nil
            return (since, self.serverLiveTrainsEpoch)
        }
        guard let syncParams else { return }

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                self.withLock {
                    self.isServerLiveTrainsFetchInFlight = false
                }
            }
            let simulate = await MainActor.run { UserPreferencesManager.shared.simulateLiveTrains }
            guard let response = await FlowServerService.shared.fetchLiveTrains(
                simulate: simulate,
                since: syncParams.since,
                epoch: syncParams.epoch
            ) else {
                // Backoff de 10s en cas d'échec réseau/HTTP 502 pour éviter de spammer le serveur
                self.withLock {
                    self.lastServerLiveTrainsFetchAt = Date().addingTimeInterval(-10.0)
                }
                return
            }
            let now = Date()
            self.withLock {
                guard !self.disableNetworkFetchForTesting else { return }
                self.applyServerLiveTrainsResponseLocked(response, at: now)
                self.lastServerLiveTrainsFetchAt = now
            }
        }
    }

    func prefetchLiveTrainsIfNeeded(for city: FlowCityId) {
        let now = Date()
        if city == .paris {
            refreshServerLiveTrainsIfNeeded(at: now)
        } else {
            refreshRegionalLiveTrainsIfNeeded(for: city, at: now)
        }
        refreshSNCFLiveTrainsIfNeeded(at: now)
    }

    private func refreshRegionalLiveTrainsIfNeeded(for city: FlowCityId, at date: Date, force: Bool = false) {
        guard city != .paris else { return }
        let shouldStart = withLock { () -> Bool in
            if self.disableNetworkFetchForTesting { return false }
            if self.regionalFetchInFlight.contains(city) { return false }
            if !force, let last = self.lastRegionalFetchAtByCity[city], date.timeIntervalSince(last) < 25.0 {
                return false
            }
            self.regionalFetchInFlight.insert(city)
            return true
        }
        guard shouldStart else { return }

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                self.withLock {
                    _ = self.regionalFetchInFlight.remove(city)
                }
            }
            var rawTrains: [ServerLiveTrainDTO] = []
            if let resp = await FlowServerService.shared.fetchRegionalLiveTrains(city: city),
               let trains = resp.trains, !trains.isEmpty {
                rawTrains = trains
            } else {
                rawTrains = await RegionalTransitService.shared.fetchDirectLiveTrains(for: city)
            }
            let enriched = RegionalTransitService.shared.enrichRegionalLiveTrains(rawTrains, for: city)
            let now = Date()
            self.withLock {
                var map: [String: ServerLiveTrainDTO] = [:]
                map.reserveCapacity(enriched.count)
                for t in enriched {
                    map[t.id] = t
                    self.liveJourneyStopsCache[t.id] = (stops: t.stops, fetchedAt: now)
                }
                self.regionalLiveTrainsByCity[city] = map
                self.lastRegionalFetchAtByCity[city] = now
            }
        }
    }

    private func refreshSNCFLiveTrainsIfNeeded(at date: Date, force: Bool = false) {
        let shouldStart = withLock { () -> Bool in
            if self.disableNetworkFetchForTesting { return false }
            guard FlowServerService.shared.isEnabled else { return false }
            if self.isSNCFFetchInFlight { return false }
            if !force, date.timeIntervalSince(self.lastSNCFFetchAt) < 25.0 {
                return false
            }
            self.isSNCFFetchInFlight = true
            return true
        }
        guard shouldStart else { return }

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                self.withLock {
                    self.isSNCFFetchInFlight = false
                }
            }
            guard let resp = await FlowServerService.shared.fetchSNCFLiveTrains(),
                  let rawTrains = resp.trains else {
                // Backoff de 10s en cas d'échec réseau/HTTP 502 pour éviter de spammer le serveur
                self.withLock {
                    self.lastSNCFFetchAt = Date().addingTimeInterval(-15.0)
                }
                return
            }

            var resolvedTrains: [ServerLiveTrainDTO] = []
            resolvedTrains.reserveCapacity(rawTrains.count)
            for train in rawTrains {
                var mappedStops: [VehicleJourneyStop] = []
                mappedStops.reserveCapacity(train.stops.count)
                for st in train.stops {
                    if let info = SNCFTrainService.shared.station(forUIC: st.id) {
                        mappedStops.append(
                            VehicleJourneyStop(
                                id: st.id,
                                stopAreaId: info.uicCode,
                                name: info.name,
                                lat: info.lat,
                                lon: info.lon,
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
                resolvedTrains.append(
                    ServerLiveTrainDTO(
                        id: train.id,
                        vehicleJourneyId: train.vehicleJourneyId,
                        lineCode: train.lineCode,
                        transportType: "train",
                        colorHex: train.colorHex,
                        missionCode: train.missionCode,
                        originName: mappedStops.first?.name ?? train.originName,
                        terminusName: mappedStops.last?.name ?? train.terminusName,
                        departureTime: train.departureTime ?? mappedStops.first?.departureTime,
                        arrivalTime: train.arrivalTime ?? mappedStops.last?.arrivalTime,
                        theoreticalArrivalTime: train.theoreticalArrivalTime ?? mappedStops.last?.baseArrivalTime,
                        expiresAtMs: train.expiresAtMs,
                        stops: mappedStops
                    )
                )
            }

            let now = Date()
            self.withLock {
                var map: [String: ServerLiveTrainDTO] = [:]
                map.reserveCapacity(resolvedTrains.count)
                for t in resolvedTrains {
                    map[t.id] = t
                    self.liveJourneyStopsCache[t.id] = (stops: t.stops, fetchedAt: now)
                }
                self.sncfLiveTrainsById = map
                self.lastSNCFFetchAt = now
            }
        }
    }

    private static func transportTypeFromServer(_ raw: String) -> TransportType {
        switch raw.lowercased() {
        case "metro": return .metro
        case "rer": return .rer
        case "tram": return .tram
        case "transilien": return .transilien
        case "train", "tgv", "ter", "ouigo", "ic", "intercites", "intercités", "lyria": return .train
        case "cable": return .cable
        default: return .transilien
        }
    }

    private func buildVehiclesFromServerLiveTrains(
        _ trains: [ServerLiveTrainDTO],
        cityId: FlowCityId = .paris,
        at date: Date,
        visibleRect: MKMapRect,
        zoomLatitudeDelta: CLLocationDegrees,
        activeCategories: Set<String>,
        favoriteLines: Set<String>,
        focusedLine: FocusedLinePreview?,
        journey: Journey?,
        selectedVehicleId: String?,
        blobLengthMeters: Double
    ) -> [LiveVehicle] {
        guard !trains.isEmpty else { return [] }

        let zoomBucket: Int = {
            if zoomLatitudeDelta > 0.34 { return 3 }
            if zoomLatitudeDelta > 0.15 { return 2 }
            if zoomLatitudeDelta > 0.065 { return 1 }
            return 0
        }()
        let focusedFilter: (code: String, type: TransportType)? = focusedLine.map {
            (Self.normalizeLineCode($0.lineName, type: $0.type).uppercased(), $0.type)
        }
        let journeyLineKeys = Self.extractJourneyLineKeys(from: journey)
        let interruptedKeys = withLock { self.interruptedLineKeys }
        let store = withLock { self.preparedStore }

        let midnight = parisCalendar.startOfDay(for: date)
        let rawSec = date.timeIntervalSince(midnight)

        var vehicles: [LiveVehicle] = []
        vehicles.reserveCapacity(trains.count)
        var pendingGeometryJobs: [(
            key: String,
            lineCode: String,
            type: TransportType,
            mapLookupKey: String,
            from: CLLocationCoordinate2D,
            to: CLLocationCoordinate2D,
            durationSeconds: Double,
            directMeters: Double
        )] = []

        for train in trains {
            let tType = Self.transportTypeFromServer(train.transportType)
            let normCode = Self.normalizeLineCode(train.lineCode, type: tType)
            let normUpper = normCode.uppercased()
            if cityId == .paris && tType == .metro && Self.excludedFutureMetroCodes.contains(normUpper) {
                continue
            }

            let isSelectedTrip = (selectedVehicleId == train.id)
            let lineLookup = "\(tType.rawValue)|\(normUpper)"

            if let focused = focusedFilter {
                let matchesType = tType == focused.type
                    || (focused.type == .train && tType == .transilien)
                    || (focused.type == .transilien && tType == .train)
                guard matchesType && normUpper == focused.code else { continue }
            } else if let jKeys = journeyLineKeys {
                guard jKeys.contains(lineLookup) else { continue }
            } else {
                if interruptedKeys.contains(lineLookup) {
                    continue
                }
                if !isSelectedTrip {
                    if zoomLatitudeDelta > 0.55 {
                        continue
                    } else if zoomBucket >= 3 {
                        guard tType == .train else { continue }
                    } else if zoomBucket == 2 {
                        guard tType == .rer || tType == .transilien || tType == .train else { continue }
                    } else if zoomBucket == 1 && cityId == .paris {
                        guard tType != .tram else { continue }
                    }
                }
                let isCategoryEnabled: Bool = {
                    switch tType {
                    case .metro: return activeCategories.contains("Métro")
                    case .rer, .transilien, .train: return activeCategories.contains("RER / Train")
                    case .tram: return activeCategories.contains("Tram")
                    case .bus: return activeCategories.contains("Bus")
                    case .cable: return true
                    }
                }()
                let isFavorite = favoriteLines.contains(normCode)
                guard isCategoryEnabled || isFavorite || isSelectedTrip else { continue }
            }

            let served = train.stops.filter { $0.skippedStop != true && $0.deletedStop != true }
            guard served.count >= 2 else { continue }

            var arrSecs: [Double] = []
            var depSecs: [Double] = []
            arrSecs.reserveCapacity(served.count)
            depSecs.reserveCapacity(served.count)
            var lastT = 0.0
            for (sIdx, st) in served.enumerated() {
                var a = Double(Self.parseNavitiaHHmmss(st.arrivalTime ?? st.departureTime)
                    ?? Self.parseNavitiaHHmmss(st.baseArrivalTime ?? st.baseDepartureTime)
                    ?? Int32(lastT))
                var d = Double(Self.parseNavitiaHHmmss(st.departureTime ?? st.arrivalTime)
                    ?? Self.parseNavitiaHHmmss(st.baseDepartureTime ?? st.baseArrivalTime)
                    ?? Int32(a))
                if sIdx > 0 && a < lastT {
                    if lastT - a > 6 * 3600 { a += 86400.0 } else { a = lastT }
                }
                if d < a { d = a }
                lastT = d
                arrSecs.append(a)
                depSecs.append(d)
            }

            let maxT = depSecs.last ?? 0.0
            let liveNow = rawSec + (maxT >= 86400.0 && rawSec < 4 * 3600 ? 86400.0 : 0.0)
            guard liveNow >= (arrSecs.first ?? 0.0) - 30.0 && liveNow <= maxT + 30.0 else {
                continue
            }

            var segIdx = 0
            var atPlatformIdx: Int? = nil
            if liveNow < arrSecs[0] {
                atPlatformIdx = 0
            } else if liveNow >= depSecs[served.count - 1] {
                atPlatformIdx = served.count - 1
            } else {
                for i in 0..<served.count {
                    if liveNow >= arrSecs[i] && liveNow < depSecs[i] {
                        atPlatformIdx = i
                        break
                    }
                    if i < served.count - 1 && liveNow >= depSecs[i] && liveNow <= arrSecs[i + 1] {
                        segIdx = i
                        break
                    }
                }
            }

            func coordFor(_ st: VehicleJourneyStop) -> CLLocationCoordinate2D? {
                if let lat = st.lat, let lon = st.lon {
                    return CLLocationCoordinate2D(latitude: lat, longitude: lon)
                }
                if let store {
                    let norm = Self.normalizeStopName(st.name)
                    if let idx = store.stopIndexByNormalizedName[norm], idx < store.network.stops.count {
                        let s = store.network.stops[idx]
                        return CLLocationCoordinate2D(latitude: s.latitude, longitude: s.longitude)
                    }
                }
                return nil
            }

            let servedCoords = served.map(coordFor)
            let maxAvgKmh: Double = (tType == .metro) ? 80.0 : (tType == .tram ? 65.0 : (tType == .train ? 350.0 : 160.0))
            var isGeographicallyCoherent = true
            for i in 0..<(served.count - 1) {
                guard let cA = servedCoords[i], let cB = servedCoords[i + 1] else { continue }
                let segDist = CachedSegmentGeometry.distanceMeters(from: cA, to: cB)
                let segDt = arrSecs[i + 1] - depSecs[i]
                if segDist > 80.0 && segDt <= 0.0 {
                    isGeographicallyCoherent = false
                    break
                }
                let avgSpeedKmh = (segDist / max(1.0, segDt)) * 3.6
                if avgSpeedKmh > maxAvgKmh {
                    isGeographicallyCoherent = false
                    break
                }
                if (tType == .metro && segDist > 3500.0) || (tType == .tram && segDist > 2500.0) {
                    isGeographicallyCoherent = false
                    break
                }
            }
            if isGeographicallyCoherent && served.count >= 3 {
                for i in 1..<(served.count - 1) {
                    guard let cPrev = servedCoords[i - 1],
                          let cMid = servedCoords[i],
                          let cNext = servedCoords[i + 1] else { continue }
                    let d1 = CachedSegmentGeometry.distanceMeters(from: cPrev, to: cMid)
                    let d2 = CachedSegmentGeometry.distanceMeters(from: cMid, to: cNext)
                    if d1 > 400.0 && d2 > 400.0 {
                        let cosLat = cos(cMid.latitude * .pi / 180.0)
                        let v1x = (cMid.longitude - cPrev.longitude) * cosLat
                        let v1y = cMid.latitude - cPrev.latitude
                        let v2x = (cNext.longitude - cMid.longitude) * cosLat
                        let v2y = cNext.latitude - cMid.latitude
                        let len1 = hypot(v1x, v1y)
                        let len2 = hypot(v2x, v2y)
                        if len1 > 0.0 && len2 > 0.0 {
                            let dot = (v1x * v2x + v1y * v2y) / (len1 * len2)
                            if dot < -0.5 {
                                isGeographicallyCoherent = false
                                break
                            }
                        }
                    }
                }
            }
            guard isGeographicallyCoherent else {
                continue
            }

            let depIdx: Int
            let arrIdx: Int
            let elapsed: Double
            let dur: Double
            let hasExplicitDwell: Bool

            if let stopIdx = atPlatformIdx {
                if stopIdx == served.count - 1 {
                    depIdx = max(0, stopIdx - 1)
                    arrIdx = stopIdx
                    dur = max(15.0, arrSecs[arrIdx] - depSecs[depIdx])
                    elapsed = dur
                    hasExplicitDwell = true
                } else {
                    depIdx = stopIdx
                    arrIdx = min(served.count - 1, stopIdx + 1)
                    dur = max(15.0, arrSecs[arrIdx] - depSecs[depIdx])
                    elapsed = min(0.0, liveNow - depSecs[depIdx])
                    hasExplicitDwell = true
                }
            } else {
                depIdx = segIdx
                arrIdx = min(served.count - 1, segIdx + 1)
                dur = max(15.0, arrSecs[arrIdx] - depSecs[depIdx])
                elapsed = liveNow - depSecs[depIdx]
                hasExplicitDwell = (depSecs[depIdx] > arrSecs[depIdx]) || (depSecs[arrIdx] > arrSecs[arrIdx])
            }

            guard let c0 = coordFor(served[depIdx]), let c1 = coordFor(served[arrIdx]) else {
                continue
            }

            let p0 = MKMapPoint(c0)
            let p1 = MKMapPoint(c1)
            let segRect = MKMapRect(
                x: min(p0.x, p1.x),
                y: min(p0.y, p1.y),
                width: max(1, abs(p1.x - p0.x)),
                height: max(1, abs(p1.y - p0.y))
            )
            if !isSelectedTrip && !visibleRect.insetBy(dx: -visibleRect.size.width * 0.65, dy: -visibleRect.size.height * 0.65).intersects(segRect) {
                continue
            }

            let depName = served[depIdx].name
            let arrName = served[arrIdx].name
            let maxSegDur: Double = (tType == .metro) ? 420.0 : (tType == .tram ? 480.0 : (tType == .train ? 14400.0 : 3600.0))
            if dur > maxSegDur {
                continue
            }
            if atPlatformIdx == nil && arrSecs[arrIdx] <= depSecs[depIdx] && depName != arrName {
                continue
            }

            let mapLookupKey = (tType == .train)
                ? Self.mapLineLookupKey(type: .train, codeUpper: "TER/TGV")
                : Self.mapLineLookupKey(type: tType, codeUpper: normUpper)
            let directM = CachedSegmentGeometry.distanceMeters(from: c0, to: c1)
            if (tType == .metro && directM > 4500.0) || (tType == .tram && directM > 3500.0) {
                continue
            }
            let liveSegKey = "live_\(normUpper)_\(Self.normalizeStopName(depName))_\(Self.normalizeStopName(arrName))"
            let geo: CachedSegmentGeometry = withLock {
                if let g = self.segmentGeometryCache[liveSegKey] {
                    return g
                }
                if pendingGeometryJobs.count < 32 && !self.segmentResolutionInFlight.contains(liveSegKey) && directM >= 20.0 {
                    pendingGeometryJobs.append((
                        key: liveSegKey,
                        lineCode: normCode,
                        type: tType,
                        mapLookupKey: mapLookupKey,
                        from: c0,
                        to: c1,
                        durationSeconds: dur,
                        directMeters: directM
                    ))
                }
                return CachedSegmentGeometry(coordinates: [c0, c1])
            }

            let state = Self.trapezoidalMotionState(
                segmentMeters: geo.totalMeters,
                durationSeconds: dur,
                elapsedSeconds: elapsed,
                transportType: tType,
                lineCode: normCode,
                hasExplicitDwell: hasExplicitDwell,
                departureStationName: depName,
                arrivalStationName: arrName,
                sinuosityRatio: Self.segmentSinuosityRatio(for: geo)
            )
            let headDist = state.travelT * geo.totalMeters
            let headSample = geo.sample(atDistanceMeters: headDist)
            let effectiveLen = min(geo.totalMeters * 0.85, blobLengthMeters)
            let curveCoords = geo.sliceCentered(atDistanceMeters: headDist, halfLengthMeters: effectiveLen * 0.5)
            let colorHex: String = {
                if tType == .train || CityCharter.isNationalRailBrand(normCode) {
                    return CityCharter.resolveColors(name: normCode, type: .train, city: cityId).bgHex
                }
                if cityId != .paris {
                    return CityCharter.resolveColors(name: normCode, type: tType, city: cityId).bgHex
                }
                return resolveLineColor(normCode, type: tType, cityId: cityId).toHex() ?? train.colorHex
            }()
            let resolvedMission = train.missionCode ?? (cityId == .paris ? MissionCodeCatalog.missionCode(
                forLine: normUpper,
                type: tType,
                originName: train.originName,
                terminusName: train.terminusName
            ) : nil)
            let comp = Self.defaultComposition(for: tType, lineCode: normUpper, at: date, calendar: parisCalendar)

            let isTheoretical = train.dataSource == "theoretical_only"
                || train.id.hasPrefix("theo_")
                || train.vehicleJourneyId.hasPrefix("theo_")
            vehicles.append(
                LiveVehicle(
                    id: train.id,
                    tripId: nil,
                    lineCode: normCode,
                    lineDisplayName: train.lineCode,
                    transportType: tType,
                    colorHex: colorHex,
                    coordinate: headSample.coordinate,
                    bearingDegrees: headSample.bearing,
                    curveCoordinates: curveCoords,
                    originName: train.originName,
                    terminusName: train.terminusName,
                    previousStopName: depName,
                    nextStopName: arrName,
                    segmentProgress: state.travelT,
                    secondsToNextStop: state.remainingSeconds,
                    estimatedSpeedKmh: state.speedKmh,
                    isAtStation: state.isAtStation,
                    departureSecondsRemaining: state.departureRemainingSeconds,
                    nextStopDwellSeconds: Self.expectedStationDwellSeconds(for: tType, lineCode: normCode, stationName: arrName),
                    composition: comp,
                    dataSource: isTheoretical ? .scheduleEstimated : .siriRealTimeCalibrated,
                    missionCode: resolvedMission,
                    rollingStockSummary: RollingStockCatalog.summary(forLineCode: normCode, type: tType),
                    vehicleJourneyId: train.vehicleJourneyId,
                    cityId: cityId
                )
            )
        }

        if !pendingGeometryJobs.isEmpty {
            resolveGeometriesInBackground(pendingGeometryJobs, synchronous: false)
        }

        return vehicles
    }

    // MARK: - Enrichissement et calibration temps réel SIRI Lite

    /// Calcule la progression normalisée d'un véhicule entre deux arrêts selon une courbe
    /// trapézoïdale serrée (accélération franche, croisière, freinage franc).
    static func calibratedScheduleState(
        nowSeconds: Double,
        departureTime: Double,
        arrivalTime: Double
    ) -> (travelT: Double, isAtStation: Bool, remainingSeconds: Int) {
        let rawDuration = max(1.0, arrivalTime - departureTime)
        let elapsed = nowSeconds - departureTime
        let linearT = min(1.0, max(0.0, elapsed / rawDuration))

        let dwellSeconds = rawDuration > 35.0 ? min(3.5, rawDuration * 0.04) : 0.0
        let dwellFraction = dwellSeconds / rawDuration
        let travelT: Double
        let isAtStation: Bool
        if linearT < dwellFraction {
            travelT = 0.0
            isAtStation = true
        } else if linearT > (1.0 - dwellFraction) {
            travelT = 1.0
            isAtStation = true
        } else {
            let norm = (linearT - dwellFraction) / max(0.001, 1.0 - 2.0 * dwellFraction)
            let ramp = 0.26
            let denom = 1.0 - ramp // 0.74
            if norm < ramp {
                travelT = (0.5 * norm * norm / ramp) / denom
            } else if norm <= (1.0 - ramp) {
                travelT = (norm - 0.5 * ramp) / denom
            } else {
                let tail = 1.0 - norm
                travelT = 1.0 - (0.5 * tail * tail / ramp) / denom
            }
            isAtStation = false
        }
        let remaining = max(0, Int((arrivalTime - nowSeconds).rounded()))
        return (travelT, isAtStation, remaining)
    }

    /// Version directe prenant `delaySeconds` explicite pour vérification et tests unitaires.
    static func calibratedScheduleState(
        nowSeconds: Double,
        departureTime: Double,
        arrivalTime: Double,
        delaySeconds: Int
    ) -> (travelT: Double, isAtStation: Bool, remainingSeconds: Int) {
        let clampedDelay = Double(max(-120, min(900, delaySeconds)))
        return calibratedScheduleState(
            nowSeconds: nowSeconds - clampedDelay,
            departureTime: departureTime,
            arrivalTime: arrivalTime
        )
    }

    /// Paramètres cinématiques moyens de service RATP/IDFM (accélération / freinage en m/s²).
    /// Calibrés sur la conduite nominale confortable (pas les pics d'urgence).
    static func kinematicParameters(for transportType: TransportType, lineCode: String) -> (accel: Double, decel: Double) {
        let codeUpper = lineCode.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        switch transportType {
        case .metro:
            // Métros sur pneus (MP14, MP05, MP89) : vifs mais progressifs en service
            if ["1", "4", "6", "11", "14"].contains(codeUpper) {
                return (0.95, 0.90)
            }
            // Métros fer (MF01, MF77, MF67)
            return (0.75, 0.80)
        case .rer:
            // MI09 / RER NG / Z2N : accélérations et freinages progressifs
            return (0.68, 0.72)
        case .transilien, .train:
            // Regio 2N / Francilien / grandes lignes : longues rampes douces
            return (0.55, 0.62)
        case .tram:
            return (0.80, 0.85)
        case .bus, .cable:
            return (0.80, 0.95)
        }
    }

    /// Indique si des horaires temps réel par arrêt (`VehicleJourney`) sont disponibles en cache pour ce train.
    func hasLiveJourneyStops(forVehicleId vehicleId: String, at date: Date) -> Bool {
        withLock {
            guard let cached = self.liveJourneyStopsCache[vehicleId] else { return false }
            return date.timeIntervalSince(cached.fetchedAt) < 300.0 && cached.stops.count >= 2
        }
    }

    /// Retourne la longueur réelle de tunnel/voie mise en cache entre deux gares et son ratio de sinuosité.
    func estimatedSegmentMetrics(
        lineCode: String,
        transportType: TransportType,
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D
    ) -> (meters: Double, sinuosity: Double) {
        let direct = CachedSegmentGeometry.distanceMeters(from: from, to: to)
        let matched = withLock { () -> Double? in
            for (_, geo) in self.segmentGeometryCache {
                guard let first = geo.coordinates.first, let last = geo.coordinates.last else { continue }
                let d0 = CachedSegmentGeometry.distanceMeters(from: first, to: from)
                let d1 = CachedSegmentGeometry.distanceMeters(from: last, to: to)
                if d0 < 120.0 && d1 < 120.0 {
                    return geo.totalMeters
                }
            }
            return nil
        }
        if let matched {
            let sinuosity = direct > 10.0 ? max(1.0, matched / direct) : 1.0
            return (matched, sinuosity)
        }
        return (direct * 1.12, 1.12)
    }

    /// Retourne la longueur réelle de tunnel/voie mise en cache entre deux gares, ou une estimation courbée fiable.
    func estimatedSegmentMeters(
        lineCode: String,
        transportType: TransportType,
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D
    ) -> Double {
        estimatedSegmentMetrics(lineCode: lineCode, transportType: transportType, from: from, to: to).meters
    }

    /// Ratio de sinuosité d'un segment (`longueur réelle / distance à vol d'oiseau`).
    /// Une valeur proche de 1.0 indique un alignement droit ; > 1.15 indique des courbes marquées.
    private static func segmentSinuosityRatio(for geometry: CachedSegmentGeometry) -> Double {
        guard let first = geometry.coordinates.first,
              let last = geometry.coordinates.last,
              geometry.totalMeters > 10.0 else {
            return 1.0
        }
        let direct = CachedSegmentGeometry.distanceMeters(from: first, to: last)
        guard direct > 10.0 else { return 1.0 }
        return max(1.0, geometry.totalMeters / direct)
    }

    /// Coefficient de réduction de vitesse lié aux courbes (sinuosité de la voie).
    /// Tolère les légères courbes/fallbacks (≤ 1.10) pour permettre d'atteindre la Vmax réelle.
    static func curvatureSpeedFactor(forSinuosity sinuosityRatio: Double) -> Double {
        let s = max(1.0, sinuosityRatio)
        if s <= 1.10 {
            return 1.0
        } else if s <= 1.25 {
            // 1.00 -> 0.92 sur courbes modérées
            let t = (s - 1.10) / (1.25 - 1.10)
            return 1.0 - 0.08 * t
        } else if s <= 1.45 {
            // 0.92 -> 0.80 sur courbes serrées / tunnel sinueux
            let t = (s - 1.25) / (1.45 - 1.25)
            return 0.92 - 0.12 * t
        } else {
            return 0.75
        }
    }

    /// Vitesse maximale d'exploitation effective par mode/ligne, longueur d'interstation et sinuosité des courbes (en km/h).
    /// Référence : vitesses d'exploitation Île-de-France (Métro 1–13, 14, GPE 15–18, RER A–E, Transilien H–V).
    static func maxOperatingSpeedKmh(
        for transportType: TransportType,
        lineCode: String,
        segmentMeters: Double = 2000.0,
        sinuosityRatio: Double = 1.0
    ) -> Int {
        var codeUpper = lineCode.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if transportType == .metro, codeUpper.hasPrefix("M"), codeUpper.count > 1 {
            codeUpper = String(codeUpper.dropFirst())
        }
        if transportType == .rer, codeUpper.hasPrefix("RER") {
            codeUpper = String(codeUpper.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let baseKmh: Double
        let floorKmh: Double
        switch transportType {
        case .metro:
            floorKmh = 30.0
            if ["15", "16", "17"].contains(codeUpper) {
                // Grand Paris Express : Vmax 110 km/h
                if segmentMeters < 1200.0 { baseKmh = 85.0 }
                else if segmentMeters < 2200.0 { baseKmh = 100.0 }
                else { baseKmh = 110.0 }
            } else if codeUpper == "18" {
                // Grand Paris Express Ligne 18 : Vmax 100 km/h
                if segmentMeters < 1200.0 { baseKmh = 80.0 }
                else if segmentMeters < 2200.0 { baseKmh = 92.0 }
                else { baseKmh = 100.0 }
            } else if codeUpper == "14" {
                // Ligne 14 (MP14 8 voitures) : Vmax 80 km/h
                if segmentMeters < 600.0 { baseKmh = 60.0 }
                else if segmentMeters < 900.0 { baseKmh = 72.0 }
                else { baseKmh = 80.0 }
            } else {
                // Métro historique (lignes 1 à 13) : Vmax 70 km/h, croisière effective ~50–60 km/h sur interstations courtes
                if segmentMeters < 400.0 { baseKmh = 50.0 }
                else if segmentMeters < 550.0 { baseKmh = 55.0 }
                else if segmentMeters < 750.0 { baseKmh = 62.0 }
                else { baseKmh = 70.0 }
            }
        case .tram:
            floorKmh = 25.0
            if segmentMeters < 450.0 { baseKmh = 42.0 }
            else if segmentMeters < 700.0 { baseKmh = 52.0 }
            else { baseKmh = 65.0 }
        case .rer:
            floorKmh = 50.0
            switch codeUpper {
            case "A":
                // Tronçon central 100 km/h, banlieue 120 km/h
                if segmentMeters < 1400.0 { baseKmh = 80.0 }
                else if segmentMeters < 2800.0 { baseKmh = 100.0 }
                else { baseKmh = 120.0 }
            case "B":
                // Tronçon central 90–100 km/h, banlieue 120 km/h
                if segmentMeters < 1400.0 { baseKmh = 78.0 }
                else if segmentMeters < 2600.0 { baseKmh = 95.0 }
                else if segmentMeters < 3600.0 { baseKmh = 110.0 }
                else { baseKmh = 120.0 }
            case "C":
                // Tronçon central 60–90 km/h, branches sud 120–140 km/h
                if segmentMeters < 1300.0 { baseKmh = 60.0 }
                else if segmentMeters < 2400.0 { baseKmh = 85.0 }
                else if segmentMeters < 4500.0 { baseKmh = 120.0 }
                else { baseKmh = 140.0 }
            case "D":
                // Tronçon central 90–100 km/h, banlieue 140 km/h
                if segmentMeters < 1400.0 { baseKmh = 78.0 }
                else if segmentMeters < 2800.0 { baseKmh = 100.0 }
                else if segmentMeters < 4200.0 { baseKmh = 120.0 }
                else { baseKmh = 140.0 }
            case "E":
                // Tronçon central 120 km/h (RER le plus rapide dans Paris), banlieue 140 km/h
                if segmentMeters < 1400.0 { baseKmh = 92.0 }
                else if segmentMeters < 3000.0 { baseKmh = 120.0 }
                else { baseKmh = 140.0 }
            default:
                if segmentMeters < 1500.0 { baseKmh = 85.0 }
                else if segmentMeters < 3500.0 { baseKmh = 110.0 }
                else { baseKmh = 140.0 }
            }
        case .transilien, .train:
            floorKmh = 50.0
            switch codeUpper {
            case "H":
                if segmentMeters < 1500.0 { baseKmh = 95.0 }
                else if segmentMeters < 3200.0 { baseKmh = 120.0 }
                else { baseKmh = 140.0 }
            case "J", "K":
                if segmentMeters < 1500.0 { baseKmh = 95.0 }
                else if segmentMeters < 3500.0 { baseKmh = 125.0 }
                else { baseKmh = 140.0 }
            case "L":
                // Interstations courtes en petite couronne : 100–120 km/h
                if segmentMeters < 1400.0 { baseKmh = 82.0 }
                else if segmentMeters < 2800.0 { baseKmh = 100.0 }
                else { baseKmh = 120.0 }
            case "N":
                // Regio 2N : 140 km/h (160 km/h sur longues sections)
                if segmentMeters < 1600.0 { baseKmh = 100.0 }
                else if segmentMeters < 3500.0 { baseKmh = 130.0 }
                else if segmentMeters < 6000.0 { baseKmh = 140.0 }
                else { baseKmh = 160.0 }
            case "P":
                // Francilien / AGC : 140–160 km/h sur branches longues
                if segmentMeters < 1600.0 { baseKmh = 100.0 }
                else if segmentMeters < 3500.0 { baseKmh = 130.0 }
                else if segmentMeters < 6000.0 { baseKmh = 140.0 }
                else { baseKmh = 160.0 }
            case "R":
                // Regio 2N axe rapide Paris–Melun–Fontainebleau : jusqu'à 160 km/h
                if segmentMeters < 1800.0 { baseKmh = 110.0 }
                else if segmentMeters < 4500.0 { baseKmh = 140.0 }
                else { baseKmh = 160.0 }
            case "U":
                // 90–110 km/h petite couronne, 130–140 km/h grande couronne
                if segmentMeters < 2200.0 { baseKmh = 95.0 }
                else if segmentMeters < 4000.0 { baseKmh = 115.0 }
                else { baseKmh = 140.0 }
            case "V":
                // 80–90 km/h vers Versailles-Chantiers, 100 km/h Massy–Igny
                if segmentMeters < 1500.0 { baseKmh = 80.0 }
                else if segmentMeters < 2800.0 { baseKmh = 90.0 }
                else { baseKmh = 100.0 }
            default:
                if segmentMeters < 1500.0 { baseKmh = 85.0 }
                else if segmentMeters < 3500.0 { baseKmh = 110.0 }
                else { baseKmh = 140.0 }
            }
        case .bus, .cable:
            floorKmh = 20.0
            baseKmh = 50.0
        }

        let curveFactor = curvatureSpeedFactor(forSinuosity: sinuosityRatio)
        return max(Int(floorKmh), Int((baseKmh * curveFactor).rounded()))
    }

    private static let majorDwellHubKeywords: [String] = [
        "chatelet", "les halles", "gare de lyon", "saint-lazare", "saint lazare",
        "montparnasse", "gare du nord", "nation", "republique", "bastille",
        "opera", "la defense", "bibliotheque", "auber", "saint-michel",
        "saint michel", "magenta", "haussmann", "charles de gaulle", "etoile",
        "gare de l'est", "gare de l est"
    ]

    /// Temps d'arrêt moyen à quai (en secondes) selon le mode, la ligne et l'importance de la gare.
    static func expectedStationDwellSeconds(
        for transportType: TransportType,
        lineCode: String,
        stationName: String
    ) -> Int {
        let codeUpper = lineCode.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let normStation = normalizeStopName(stationName)
        let isMajorHub = !normStation.isEmpty && majorDwellHubKeywords.contains { normStation.contains($0) }

        switch transportType {
        case .metro:
            if ["1", "4", "14"].contains(codeUpper) {
                return isMajorHub ? 28 : 22
            }
            return isMajorHub ? 38 : 28
        case .rer:
            if codeUpper == "C" {
                return isMajorHub ? 50 : 32
            }
            return isMajorHub ? 50 : 38
        case .transilien, .train:
            return isMajorHub ? 65 : 45
        case .tram:
            return isMajorHub ? 24 : 20
        case .bus, .cable:
            return 16
        }
    }

    private static func effectiveHalfDwellSeconds(
        totalDuration: Double,
        transportType: TransportType,
        lineCode: String,
        stationName: String,
        hasExplicitDwell: Bool
    ) -> Double {
        if hasExplicitDwell || totalDuration <= 20.0 {
            return 0.0
        }
        let targetHalf = Double(expectedStationDwellSeconds(for: transportType, lineCode: lineCode, stationName: stationName)) * 0.5
        // Sur les interstations courtes (< 90 s), limiter le dwell à 18–24 % pour éviter
        // des rampes d'accélération/freinage trop violentes.
        let ratioCap: Double
        if totalDuration <= 50.0 {
            ratioCap = 0.18
        } else if totalDuration >= 90.0 {
            ratioCap = 0.24
        } else {
            let t = (totalDuration - 50.0) / 40.0
            ratioCap = 0.18 + 0.06 * t
        }
        return min(targetHalf, totalDuration * ratioCap)
    }

    /// Courbe de vitesse en S normalisée (0 → 1) avec accélération nulle aux bornes (jerk continu).
    private static func sCurveVelocity(_ u: Double) -> Double {
        let c = min(1.0, max(0.0, u))
        return c - sin(2.0 * .pi * c) / (2.0 * .pi)
    }

    /// Intégrale analytique exacte de `sCurveVelocity` sur [0, u] (0 → 0.5).
    private static func sCurveDistance(_ u: Double) -> Double {
        let c = min(1.0, max(0.0, u))
        return 0.5 * c * c - (1.0 - cos(2.0 * .pi * c)) / (4.0 * .pi * .pi)
    }

    /// Résout un profil 4 phases réaliste (accélération S → palier proche de Vmax → marche sur l'erre → freinage S)
    /// lorsque l'horaire dispose d'une marge (`vMin < vMax`).
    private static func solveCoastingProfile(
        distanceL: Double,
        totalT: Double,
        a: Double,
        d: Double,
        vMax: Double,
        vMin: Double
    ) -> (vPeak: Double, vBrake: Double, tA: Double, tCruise: Double, tCoast: Double, tD: Double)? {
        let k = 0.5 / a + 0.5 / d
        let vReachable = sqrt(distanceL / k) * 0.995
        let baseTarget = min(vMax, vReachable)
        guard baseTarget > vMin * 1.03 else { return nil }

        // On n'active la marche sur l'erre (coasting) que sur les interstations suffisamment
        // longues pour préserver un vrai palier de croisière stable sur les métros courts.
        guard distanceL >= 1_500.0 else { return nil }

        // On tente d'abord d'atteindre la Vmax complète, puis légèrement moins si la détente horaire est très large.
        for scale in [1.0, 0.94, 0.88, 0.82] {
            let vPeak = baseTarget * scale
            if vPeak <= vMin * 1.02 { break }
            let tA = vPeak / a
            let dA = 0.5 * vPeak * tA

            for u in [0.68, 0.56, 0.45] {
                let vBrake = vPeak * u
                let tD = vBrake / d
                let dD = 0.5 * vBrake * tD
                let tMid = totalT - tA - tD
                let dMid = distanceL - dA - dD
                if tMid <= 0.5 || dMid <= 0.0 { continue }

                let tCoast = 2.0 * (tMid - dMid / vPeak) / (1.0 - u)
                let tCruise = tMid - tCoast
                if tCoast >= 0.0 && tCruise >= 0.0 {
                    return (vPeak, vBrake, tA, tCruise, tCoast, tD)
                }
            }
        }
        return nil
    }

    /// Évalue la cinématique ferroviaire réaliste (courbe en S limitée en jerk + marche sur l'erre si marge horaire)
    /// entre deux stations, tout en respectant exactement la durée et la distance du segment.
    static func trapezoidalMotionState(
        segmentMeters: Double,
        durationSeconds: Double,
        elapsedSeconds: Double,
        transportType: TransportType,
        lineCode: String = "",
        hasExplicitDwell: Bool = false,
        departureStationName: String = "",
        arrivalStationName: String = "",
        sinuosityRatio: Double = 1.0
    ) -> (travelT: Double, isAtStation: Bool, speedKmh: Int, remainingSeconds: Int, departureRemainingSeconds: Int?) {
        let rawDuration = max(1.0, durationSeconds)
        let dwellStart = effectiveHalfDwellSeconds(
            totalDuration: rawDuration,
            transportType: transportType,
            lineCode: lineCode,
            stationName: departureStationName,
            hasExplicitDwell: hasExplicitDwell
        )
        let dwellEnd = effectiveHalfDwellSeconds(
            totalDuration: rawDuration,
            transportType: transportType,
            lineCode: lineCode,
            stationName: arrivalStationName,
            hasExplicitDwell: hasExplicitDwell
        )
        let remaining = max(0, Int((rawDuration - elapsedSeconds).rounded()))

        if elapsedSeconds <= dwellStart {
            let depRem = max(0, Int((dwellStart - elapsedSeconds).rounded()))
            return (0.0, true, 0, remaining, depRem)
        }
        if elapsedSeconds >= (rawDuration - dwellEnd) {
            return (1.0, true, 0, remaining, nil)
        }

        let totalT = max(1.0, rawDuration - dwellStart - dwellEnd)
        let t = max(0.0, min(totalT, elapsedSeconds - dwellStart))
        let distanceL = max(1.0, segmentMeters)

        let maxKmh = maxOperatingSpeedKmh(
            for: transportType,
            lineCode: lineCode,
            segmentMeters: distanceL,
            sinuosityRatio: sinuosityRatio
        )
        let vMax = Double(maxKmh) / 3.6

        let (a, d) = kinematicParameters(for: transportType, lineCode: lineCode)
        let k = 0.5 / a + 0.5 / d
        let disc = totalT * totalT - 4.0 * k * distanceL

        let pos: Double
        let speedMs: Double
        if disc >= 0 {
            let vMin = (totalT - sqrt(disc)) / (2.0 * k)
            if vMin < vMax * 0.985,
               let p = solveCoastingProfile(distanceL: distanceL, totalT: totalT, a: a, d: d, vMax: vMax, vMin: vMin) {
                let dA = 0.5 * p.vPeak * p.tA
                let dCruise = p.vPeak * p.tCruise
                let tEndCruise = p.tA + p.tCruise
                let tEndCoast = tEndCruise + p.tCoast
                if t < p.tA {
                    let u = t / max(0.001, p.tA)
                    pos = p.vPeak * p.tA * sCurveDistance(u)
                    speedMs = p.vPeak * sCurveVelocity(u)
                } else if t <= tEndCruise {
                    pos = dA + p.vPeak * (t - p.tA)
                    speedMs = p.vPeak
                } else if t <= tEndCoast {
                    let tc = t - tEndCruise
                    let coastFrac = tc / max(0.001, p.tCoast)
                    let vNow = p.vPeak + (p.vBrake - p.vPeak) * coastFrac
                    pos = dA + dCruise + 0.5 * (p.vPeak + vNow) * tc
                    speedMs = vNow
                } else {
                    let tau = max(0.0, totalT - t)
                    let u = tau / max(0.001, p.tD)
                    pos = distanceL - p.vBrake * p.tD * sCurveDistance(u)
                    speedMs = p.vBrake * sCurveVelocity(u)
                }
            } else {
                // Horaire tendu : profil 3 phases lissé en S à vitesse minimale requise
                let tA = vMin / a
                let tD = vMin / d
                if t < tA {
                    let u = t / max(0.001, tA)
                    pos = vMin * tA * sCurveDistance(u)
                    speedMs = vMin * sCurveVelocity(u)
                } else if t <= (totalT - tD) {
                    pos = 0.5 * vMin * tA + vMin * (t - tA)
                    speedMs = vMin
                } else {
                    let tau = max(0.0, totalT - t)
                    let u = tau / max(0.001, tD)
                    pos = distanceL - vMin * tD * sCurveDistance(u)
                    speedMs = vMin * sCurveVelocity(u)
                }
            }
        } else {
            // Interstation courte : profil triangulaire lissé en S (accélération/freinage continus)
            let vPeak = (2.0 * distanceL) / totalT
            let tA = totalT * (d / (a + d))
            let tD = totalT - tA
            if t < tA {
                let u = t / max(0.001, tA)
                pos = vPeak * tA * sCurveDistance(u)
                speedMs = vPeak * sCurveVelocity(u)
            } else {
                let tau = max(0.0, totalT - t)
                let u = tau / max(0.001, tD)
                pos = distanceL - vPeak * tD * sCurveDistance(u)
                speedMs = vPeak * sCurveVelocity(u)
            }
        }

        let travelT = min(1.0, max(0.0, pos / distanceL))
        let speedKmh = min(maxKmh, max(0, Int((speedMs * 3.6).rounded())))
        return (travelT, false, speedKmh, remaining, nil)
    }

    /// Calcule la vitesse instantanée estimée (en km/h) le long d'un tronçon selon la cinématique trapézoïdale RATP.
    static func instantaneousSpeedKmh(
        segmentMeters: Double,
        durationSeconds: Double,
        elapsedSeconds: Double,
        transportType: TransportType,
        lineCode: String = ""
    ) -> Int {
        trapezoidalMotionState(
            segmentMeters: segmentMeters,
            durationSeconds: durationSeconds,
            elapsedSeconds: elapsedSeconds,
            transportType: transportType,
            lineCode: lineCode
        ).speedKmh
    }

    /// Découpe une géométrie centrée sur `centerDistanceMeters` pour tests unitaires.
    static func centeredSliceForTesting(
        _ coordinates: [CLLocationCoordinate2D],
        centerDistanceMeters: Double,
        halfLengthMeters: Double
    ) -> [CLLocationCoordinate2D] {
        CachedSegmentGeometry(coordinates: coordinates).sliceCentered(
            atDistanceMeters: centerDistanceMeters,
            halfLengthMeters: halfLengthMeters
        )
    }

    /// Estime la composition par défaut (train long = 2 rames reliées, train court = 1 rame) selon la ligne et l'heure.
    static func defaultComposition(
        for transportType: TransportType,
        lineCode: String,
        at date: Date,
        calendar: Calendar = {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
            return cal
        }()
    ) -> VehicleComposition {
        let codeUpper = lineCode.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let hour = calendar.component(.hour, from: date)
        let isDaytime = (6..<22).contains(hour)

        switch transportType {
        case .rer:
            if ["A", "B", "C", "D", "E"].contains(codeUpper) {
                return isDaytime ? .doubleUnit : .singleUnit
            }
            return .singleUnit
        case .transilien, .train:
            if ["H", "J", "L", "N", "P", "R"].contains(codeUpper) {
                return isDaytime ? .doubleUnit : .singleUnit
            }
            return .singleUnit
        case .metro, .tram, .cable, .bus:
            return .singleUnit
        }
    }

    /// Calcule le décalage effectif (en secondes) en privilégiant l'horaire attendu SIRI même sans AimedTime.
    static func effectiveDelaySeconds(
        scheduledArrival: Double,
        siriExpectedArrival: Double?,
        siriDelaySeconds: Int?,
        lineDelaySeconds: Int?
    ) -> Int? {
        if let exp = siriExpectedArrival {
            let delta = Int((exp - scheduledArrival).rounded())
            if (-120...900).contains(delta) {
                return delta
            }
        }
        if let delay = siriDelaySeconds ?? lineDelaySeconds {
            return max(-120, min(900, delay))
        }
        return nil
    }

    /// Injecte un retard ou état imminent ("0") temps réel en cache (tests unitaires).
    func applyRealTimeDelayForTesting(
        lineCode: String,
        stopName: String,
        delaySeconds: Int,
        expectedArrivalSeconds: Double? = nil,
        expectedDepartureSeconds: Double? = nil,
        isImminentZero: Bool = false,
        fetchedAt: Date = Date()
    ) {
        let siriKey = Self.siriCacheKey(lineCode: lineCode, stopName: stopName)
        let lineUpper = lineCode.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        withLock {
            siriCache[siriKey] = SIRIEnrichmentEntry(
                composition: .unknown,
                missionCode: nil,
                platformName: nil,
                delaySeconds: delaySeconds,
                expectedArrivalSeconds: expectedArrivalSeconds,
                expectedDepartureSeconds: expectedDepartureSeconds,
                isImminentZero: isImminentZero,
                destinationNorm: "",
                fetchedAt: fetchedAt
            )
            lineDelayCache[lineUpper] = (delaySeconds: delaySeconds, fetchedAt: fetchedAt)
        }
    }

    private static func imminentZeroHoldState(
        entry: SIRIEnrichmentEntry?,
        terminusName: String,
        at date: Date,
        liveNowSeconds: Double
    ) -> Int? {
        guard let entry, entry.isImminentZero else { return nil }
        let age = date.timeIntervalSince(entry.fetchedAt)
        guard age >= 0 && age < 75.0 else { return nil }
        let termNorm = normalizeStopName(terminusName)
        if !entry.destinationNorm.isEmpty && !termNorm.isEmpty {
            let matches = entry.destinationNorm == termNorm
                || entry.destinationNorm.contains(termNorm)
                || termNorm.contains(entry.destinationNorm)
            if !matches { return nil }
        }
        if let expDep = entry.expectedDepartureSeconds ?? entry.expectedArrivalSeconds {
            let maxWait = expDep + 15.0
            guard liveNowSeconds <= maxWait else { return nil }
            return max(1, Int((expDep - liveNowSeconds).rounded()))
        }
        return max(5, Int((60.0 - age).rounded()))
    }

    private static func shouldHoldSlotForImminentZero(
        slot: ActiveSlot,
        at date: Date,
        nowSecondsDouble: Double,
        siriEntry: SIRIEnrichmentEntry?
    ) -> Bool {
        let liveNow = nowSecondsDouble + slot.timeBaseOffset
        guard liveNow <= Double(slot.conn.arrivalTime) + 90.0 else { return false }
        return imminentZeroHoldState(
            entry: siriEntry,
            terminusName: slot.terminusName,
            at: date,
            liveNowSeconds: liveNow
        ) != nil
    }

    /// Injecte une desserte temps réel (`vehicle_journeys`) en cache (tests unitaires).
    func applyLiveJourneyStopsForTesting(vehicleId: String, stops: [VehicleJourneyStop], fetchedAt: Date = Date()) {
        withLock {
            liveJourneyStopsCache[vehicleId] = (stops: stops, fetchedAt: fetchedAt)
        }
    }

    func clearLiveJourneyStopsForTesting(vehicleId: String) {
        withLock {
            liveJourneyStopsCache.removeValue(forKey: vehicleId)
        }
    }

    private func triggerProactiveLiveJourneyFetch(
        for targets: [(vehicle: LiveVehicle, stopName: String)]
    ) {
        withLock {
            for target in targets {
                liveJourneyFetchInFlight.insert(target.vehicle.id)
            }
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            defer {
                self.withLock {
                    for target in targets {
                        self.liveJourneyFetchInFlight.remove(target.vehicle.id)
                    }
                }
            }

            for target in targets {
                _ = await self.calibrateFromLiveDepartures(
                    for: target.vehicle,
                    targetStopName: target.stopName,
                    forceRefresh: false
                )
            }
        }
    }

    private func triggerProactiveSIRICalibration(
        for targets: [(lineCode: String, stopName: String, terminusName: String, siriKey: String)]
    ) {
        withLock {
            for target in targets {
                siriFetchInFlight.insert(target.siriKey)
            }
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            defer {
                self.withLock {
                    for target in targets {
                        self.siriFetchInFlight.remove(target.siriKey)
                    }
                }
            }

            let apiKey = await MainActor.run { IDFMService.shared.apiKey }
            guard !apiKey.isEmpty else { return }

            for target in targets {
                let refs = await self.resolveMonitoringRefs(forStopNamed: target.stopName, lineCode: target.lineCode)
                guard let ref = refs.first else { continue }
                _ = await self.fetchSIRIStopMonitoringAllLines(
                    monitoringRef: ref,
                    preferredLineCode: target.lineCode,
                    preferredStopName: target.stopName,
                    preferredTerminusName: target.terminusName,
                    apiKey: apiKey
                )
            }
        }
    }

    /// Filtre les valeurs aberrantes de recalage (ex: saut sur le train suivant en haute fréquence)
    /// et borne l'écart maximal d'une mise à jour.
    static func sanitizeTargetDelay(
        newDelay: Int,
        existingDelay: Double?,
        transportType: TransportType
    ) -> Double? {
        let clamped = Double(max(-120, min(900, newDelay)))
        guard let existingDelay else {
            return clamped
        }
        let delta = clamped - existingDelay
        switch transportType {
        case .metro, .tram:
            // En haute fréquence, un écart > 75 s correspond presque toujours au train suivant sur le tableau
            if abs(delta) > 75.0 {
                return nil
            }
            return clamped
        case .rer, .transilien, .train, .bus, .cable:
            let cappedDelta = max(-90.0, min(90.0, delta))
            return existingDelay + cappedDelta
        }
    }

    /// Fait converger `current` vers `target` sans jamais dépasser le taux monotone
    /// (+0.35 s/s en ralentissement -> d(t_eff)/dt >= 0.65 ; -0.30 s/s en rattrapage -> d(t_eff)/dt <= 1.30).
    static func advanceSmoothedDelay(current: Double, target: Double, dt: Double) -> Double {
        let clampedDt = max(0.0, min(5.0, dt))
        guard clampedDt > 0 else { return current }
        let diff = target - current
        if abs(diff) < 0.05 {
            return target
        }
        if diff > 0 {
            return min(target, current + 0.35 * clampedDt)
        } else {
            return max(target, current - 0.30 * clampedDt)
        }
    }

    /// Enregistre un nouveau décalage temps réel cible pour une course sans saut instantané.
    @discardableResult
    private func recordRealTimeDelay(
        forVehicleId vehicleId: String,
        delaySeconds: Int,
        transportType: TransportType,
        at now: Date
    ) -> Int? {
        let stepTime = now.timeIntervalSinceReferenceDate
        return withLock {
            let existing = self.smoothTripCalibrations[vehicleId]
            let reference = existing?.currentDelay
            guard let sanitized = Self.sanitizeTargetDelay(
                newDelay: delaySeconds,
                existingDelay: reference,
                transportType: transportType
            ) else {
                return existing.map { Int($0.currentDelay.rounded()) }
            }
            if var cal = existing {
                cal.targetDelay = sanitized
                cal.fetchedAt = now
                self.smoothTripCalibrations[vehicleId] = cal
                return Int(cal.currentDelay.rounded())
            } else {
                self.smoothTripCalibrations[vehicleId] = SmoothTripCalibration(
                    currentDelay: 0.0,
                    targetDelay: sanitized,
                    lastStepTime: stepTime,
                    fetchedAt: now
                )
                return 0
            }
        }
    }

    /// Retourne le décalage lissé courant d'une course suivie à l'instant `date`.
    func currentSmoothedDelay(forVehicleId vehicleId: String, at date: Date) -> Double? {
        withLock {
            guard let cal = self.smoothTripCalibrations[vehicleId] else {
                return nil
            }
            let target = date.timeIntervalSince(cal.fetchedAt) >= 150.0 ? 0.0 : cal.targetDelay
            let dt = max(0.0, date.timeIntervalSinceReferenceDate - cal.lastStepTime)
            let val = Self.advanceSmoothedDelay(current: cal.currentDelay, target: target, dt: dt)
            if abs(val) < 0.05 && abs(target) < 0.05 {
                return nil
            }
            return val
        }
    }

    /// Injecte un décalage cible temps réel sur une course donnée (tests unitaires).
    func applyRealTimeTripTargetDelayForTesting(
        vehicleId: String,
        transportType: TransportType,
        delaySeconds: Int,
        at date: Date
    ) {
        _ = recordRealTimeDelay(
            forVehicleId: vehicleId,
            delaySeconds: delaySeconds,
            transportType: transportType,
            at: date
        )
    }

    /// Calcule le décalage (en secondes) entre l'horaire théorique au prochain arrêt et le départ temps réel le plus proche.
    static func matchedLiveDepartureDelaySeconds(
        scheduledArrival: Date,
        liveDepartureDates: [Date],
        maxWindowSeconds: Int = 900
    ) -> Int? {
        var bestDelta: Int? = nil
        var bestAbs = Int.max
        for liveDate in liveDepartureDates {
            let delta = Int(liveDate.timeIntervalSince(scheduledArrival).rounded())
            guard (-120...maxWindowSeconds).contains(delta) else { continue }
            let absDelta = abs(delta)
            if absDelta < bestAbs {
                bestAbs = absDelta
                bestDelta = delta
            }
        }
        return bestDelta
    }

    /// Sélectionne le départ live correspondant à la ligne, à la direction (obligatoire pour RER/Transilien/Train afin d'éviter
    /// les faux matchs sur les arrêts sautés) et le plus proche de l'horaire théorique.
    static func matchLiveDepartureForCalibration(
        departures: [Departure],
        lineCode: String,
        terminusName: String,
        transportType: TransportType,
        scheduledArrival: Date,
        maxWindowSeconds: Int
    ) -> (departure: Departure, delaySeconds: Int)? {
        let targetCodeUpper = lineCode.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let lineMatching = departures.filter { dep in
            let lbl = (dep.displayInformations.label ?? dep.displayInformations.code ?? "")
                .uppercased()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return lbl == targetCodeUpper
                || lbl == "T\(targetCodeUpper)"
                || "T\(lbl)" == targetCodeUpper
        }
        guard !lineMatching.isEmpty else { return nil }

        let termNorm = normalizeStopName(terminusName)
        let dirMatching = lineMatching.filter { dep in
            guard let dir = dep.displayInformations.direction else { return false }
            let dNorm = normalizeStopName(dir)
            return !dNorm.isEmpty && !termNorm.isEmpty && (dNorm.contains(termNorm) || termNorm.contains(dNorm))
        }

        let candidates: [Departure]
        if !dirMatching.isEmpty {
            candidates = dirMatching
        } else if transportType == .rer || transportType == .transilien || transportType == .train {
            return nil
        } else {
            candidates = lineMatching
        }

        let datedCandidates: [(departure: Departure, date: Date)] = candidates.compactMap { dep in
            guard let d = parseNavitiaDate(dep.stopDateTime.departureDateTime) else { return nil }
            return (dep, d)
        }
        guard !datedCandidates.isEmpty else { return nil }

        guard let delaySeconds = matchedLiveDepartureDelaySeconds(
            scheduledArrival: scheduledArrival,
            liveDepartureDates: datedCandidates.map(\.date),
            maxWindowSeconds: maxWindowSeconds
        ) else {
            return nil
        }

        guard let matched = datedCandidates.min(by: {
            abs($0.date.timeIntervalSince(scheduledArrival) - TimeInterval(delaySeconds))
                < abs($1.date.timeIntervalSince(scheduledArrival) - TimeInterval(delaySeconds))
        })?.departure else {
            return nil
        }

        return (matched, delaySeconds)
    }

    private func scheduledArrivalDate(for vehicle: LiveVehicle, targetStopName: String, at now: Date) -> Date? {
        guard let tripId = vehicle.tripId,
              let store = withLock({ self.preparedStore }),
              let conns = store.tripConnectionsByTripId[tripId],
              !conns.isEmpty else {
            return nil
        }

        let targetNorm = Self.normalizeStopName(targetStopName)
        let midnight = parisCalendar.startOfDay(for: now)
        let rawSec = Int32(max(0, Int(now.timeIntervalSince(midnight))))
        let nowSec: Int32 = (conns.last?.arrivalTime ?? 0) >= 86400 && rawSec < 4 * 3600
            ? rawSec + 86400
            : rawSec

        let matchedConn = conns.first(where: { conn in
            let arrIdx = Int(conn.arrivalStop)
            guard arrIdx >= 0, arrIdx < store.normalizedStopNames.count else { return false }
            return store.normalizedStopNames[arrIdx] == targetNorm && conn.arrivalTime >= nowSec - 300
        }) ?? conns.first(where: { conn in
            conn.departureTime <= nowSec && conn.arrivalTime > nowSec
        })

        guard let conn = matchedConn else { return nil }
        return midnight.addingTimeInterval(TimeInterval(conn.arrivalTime))
    }

    /// Enrichit un véhicule ferré (Métro, RER, Transilien, Tram) avec SIRI Lite (`stop-monitoring`)
    /// puis, en complément (ou en mode `FlowServer`), avec les prochains départs temps réel de l'arrêt.
    func enrichWithSIRI(
        for vehicle: LiveVehicle,
        overrideNextStopName: String? = nil,
        forceRefresh: Bool = false
    ) async -> LiveVehicle {
        guard vehicle.transportType != .bus else {
            return vehicle
        }

        if vehicle.cityId != .paris || vehicle.transportType == .train {
            if forceRefresh {
                if vehicle.transportType == .train {
                    refreshSNCFLiveTrainsIfNeeded(at: Date(), force: true)
                } else {
                    refreshRegionalLiveTrainsIfNeeded(for: vehicle.cityId, at: Date(), force: true)
                }
                try? await Task.sleep(for: .milliseconds(350))
            }
            let refreshedDTO: ServerLiveTrainDTO? = withLock {
                if vehicle.transportType == .train {
                    return self.sncfLiveTrainsById[vehicle.id]
                }
                return self.regionalLiveTrainsByCity[vehicle.cityId]?[vehicle.id]
            }
            var updated = vehicle
            if let dto = refreshedDTO {
                let active = dto.stops.filter { $0.skippedStop != true && $0.deletedStop != true }
                if let first = active.first?.name, !first.isEmpty { updated.originName = first }
                if let last = active.last?.name, !last.isEmpty { updated.terminusName = last }
                if let mission = dto.missionCode, !mission.isEmpty { updated.missionCode = mission }
            }
            updated.dataSource = .siriRealTimeCalibrated
            return updated
        }

        if let vjId = vehicle.vehicleJourneyId, !vjId.isEmpty {
            var resolvedVj = await FlowServerService.shared.fetchVehicleJourney(id: vjId, force: forceRefresh)
            if resolvedVj == nil {
                resolvedVj = await IDFMService.shared.fetchVehicleJourney(id: vjId)
            }
            if let resolvedVj, resolvedVj.stops.count >= 2 {
                let now = Date()
                withLock {
                    self.liveJourneyStopsCache[vehicle.id] = (stops: resolvedVj.stops, fetchedAt: now)
                }
                var updated = vehicle
                let active = resolvedVj.stops.filter { $0.skippedStop != true }
                if let first = active.first?.name, !first.isEmpty { updated.originName = first }
                if let last = active.last?.name, !last.isEmpty { updated.terminusName = last }
                if let hs = resolvedVj.headsign, !hs.isEmpty { updated.missionCode = hs }
                if !vjId.hasPrefix("theo_") && !vehicle.id.hasPrefix("theo_") {
                    updated.dataSource = .siriRealTimeCalibrated
                }
                return updated
            }
        }

        let targetStopName = (overrideNextStopName?.isEmpty == false ? overrideNextStopName! : vehicle.nextStopName)
        let cacheKey = Self.siriCacheKey(lineCode: vehicle.lineCode, stopName: targetStopName)
        let lineUpper = vehicle.lineCode.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)

        if !forceRefresh,
           let cached = withLock({ siriCache[cacheKey] }),
           Date().timeIntervalSince(cached.fetchedAt) < 60.0 {
            var updated = vehicle
            if cached.composition != .unknown {
                updated.composition = cached.composition
            }
            updated.missionCode = cached.missionCode
            updated.platformName = cached.platformName
            let now = Date()
            let scheduledArr = scheduledArrivalDate(for: vehicle, targetStopName: targetStopName, at: now)
                ?? now.addingTimeInterval(TimeInterval(vehicle.secondsToNextStop))
            let midnight = parisCalendar.startOfDay(for: scheduledArr)
            var schedSec = scheduledArr.timeIntervalSince(midnight)
            if parisCalendar.component(.hour, from: scheduledArr) < 4 {
                schedSec += 86400.0
            }
            if let resolved = Self.effectiveDelaySeconds(
                scheduledArrival: schedSec,
                siriExpectedArrival: cached.expectedArrivalSeconds,
                siriDelaySeconds: cached.delaySeconds,
                lineDelaySeconds: nil
            ) {
                let applied = recordRealTimeDelay(
                    forVehicleId: vehicle.id,
                    delaySeconds: resolved,
                    transportType: vehicle.transportType,
                    at: now
                )
                updated.delaySeconds = applied ?? resolved
            } else {
                updated.delaySeconds = cached.delaySeconds
            }
            updated.dataSource = .siriRealTimeCalibrated
            let needsLiveStops = withLock {
                guard let cachedVj = self.liveJourneyStopsCache[vehicle.id] else { return true }
                return now.timeIntervalSince(cachedVj.fetchedAt) >= 45.0
            }
            if needsLiveStops,
               let depCal = await calibrateFromLiveDepartures(
                   for: updated,
                   targetStopName: targetStopName,
                   forceRefresh: false
               ) {
                updated.originName = depCal.originName
                updated.terminusName = depCal.terminusName
                if updated.missionCode == nil {
                    updated.missionCode = depCal.missionCode
                }
            }
            return updated
        }

        let apiKey = await MainActor.run { IDFMService.shared.apiKey }
        if !apiKey.isEmpty {
            let monitoringRefs = await resolveMonitoringRefs(forStopNamed: targetStopName, lineCode: vehicle.lineCode)
            for ref in monitoringRefs.prefix(2) {
                if let entry = await fetchSIRIStopMonitoringAllLines(
                    monitoringRef: ref,
                    preferredLineCode: vehicle.lineCode,
                    preferredStopName: targetStopName,
                    preferredTerminusName: vehicle.terminusName,
                    apiKey: apiKey
                ) {
                    var updated = vehicle
                    if entry.composition != .unknown {
                        updated.composition = entry.composition
                    }
                    updated.missionCode = entry.missionCode
                    updated.platformName = entry.platformName
                    let now = Date()
                    let scheduledArr = scheduledArrivalDate(for: vehicle, targetStopName: targetStopName, at: now)
                        ?? now.addingTimeInterval(TimeInterval(vehicle.secondsToNextStop))
                    let midnight = parisCalendar.startOfDay(for: scheduledArr)
                    var schedSec = scheduledArr.timeIntervalSince(midnight)
                    if parisCalendar.component(.hour, from: scheduledArr) < 4 {
                        schedSec += 86400.0
                    }
                    let effectiveDelay = Self.effectiveDelaySeconds(
                        scheduledArrival: schedSec,
                        siriExpectedArrival: entry.expectedArrivalSeconds,
                        siriDelaySeconds: entry.delaySeconds,
                        lineDelaySeconds: nil
                    )
                    updated.delaySeconds = effectiveDelay ?? entry.delaySeconds
                    updated.dataSource = .siriRealTimeCalibrated
                    if let delay = updated.delaySeconds {
                        let smoothed = recordRealTimeDelay(
                            forVehicleId: vehicle.id,
                            delaySeconds: delay,
                            transportType: vehicle.transportType,
                            at: now
                        )
                        updated.delaySeconds = smoothed ?? delay
                        withLock {
                            self.lineDelayCache[lineUpper] = (delaySeconds: delay, fetchedAt: now)
                        }
                    }
                    let needsLiveStops = forceRefresh || withLock {
                        guard let cached = self.liveJourneyStopsCache[vehicle.id] else { return true }
                        return now.timeIntervalSince(cached.fetchedAt) >= 45.0
                    }
                    if needsLiveStops,
                       let depCal = await calibrateFromLiveDepartures(
                           for: updated,
                           targetStopName: targetStopName,
                           forceRefresh: forceRefresh
                       ) {
                        updated.originName = depCal.originName
                        updated.terminusName = depCal.terminusName
                        if updated.missionCode == nil {
                            updated.missionCode = depCal.missionCode
                        }
                    }
                    return updated
                }
            }
        }

        // Chemin B : recalage via les prochains départs temps réel (FlowServer / Navitia)
        if let depCalibrated = await calibrateFromLiveDepartures(
            for: vehicle,
            targetStopName: targetStopName,
            forceRefresh: forceRefresh
        ) {
            return depCalibrated
        }

        return vehicle
    }

    private func calibrateFromLiveDepartures(
        for vehicle: LiveVehicle,
        targetStopName: String,
        forceRefresh: Bool
    ) async -> LiveVehicle? {
        let stations = await MainActor.run { MapDataService.shared.allStations }
        let targetNorm = Self.normalizeStopName(targetStopName)
        guard !targetNorm.isEmpty else { return nil }

        // Pour les RER/Transilien/Train semi-directs, le prochain arrêt statique peut être sauté en réalité :
        // on prépare jusqu'à 3 gares de repli (pôles majeurs à venir avant le terminus).
        var candidateStopNames: [String] = [targetStopName]
        if (vehicle.transportType == .rer || vehicle.transportType == .transilien || vehicle.transportType == .train),
           let tripId = vehicle.tripId,
           let store = withLock({ self.preparedStore }),
           let conns = store.tripConnectionsByTripId[tripId],
           conns.count >= 2 {
            let now = Date()
            let midnight = parisCalendar.startOfDay(for: now)
            let rawSec = Int32(max(0, Int(now.timeIntervalSince(midnight))))
            let nowSec: Int32 = (conns.last?.arrivalTime ?? 0) >= 86400 && rawSec < 4 * 3600 ? rawSec + 86400 : rawSec
            let startIdx = conns.firstIndex(where: { $0.arrivalTime >= nowSec - 300 }) ?? 0

            var hubStops: [String] = []
            var midFallback: String? = nil
            let upperBound = max(startIdx, conns.count - 1)
            for idx in startIdx..<upperBound {
                let stopIdx = Int(conns[idx].arrivalStop)
                guard stopIdx >= 0, stopIdx < store.network.stops.count else { continue }
                let stopName = store.network.stops[stopIdx].name
                let sNorm = Self.normalizeStopName(stopName)
                if sNorm == targetNorm || candidateStopNames.contains(where: { Self.normalizeStopName($0) == sNorm }) {
                    continue
                }
                if let matched = stations.first(where: { Self.normalizeStopName($0.name) == sNorm }),
                   matched.lines.count >= 2 || matched.platforms.count >= 3 {
                    if !hubStops.contains(where: { Self.normalizeStopName($0) == sNorm }) {
                        hubStops.append(stopName)
                    }
                }
                if idx == startIdx + (upperBound - startIdx) / 2 {
                    midFallback = stopName
                }
            }
            for hub in hubStops.prefix(3) {
                candidateStopNames.append(hub)
            }
            if hubStops.isEmpty, let midFallback {
                candidateStopNames.append(midFallback)
            }
        }

        let now = Date()
        let maxWin = (vehicle.transportType == .metro || vehicle.transportType == .tram) ? 180 : 900

        for (stopIdx, queryStopName) in candidateStopNames.enumerated() {
            let qNorm = Self.normalizeStopName(queryStopName)
            let matchingStation = stations.first(where: { Self.normalizeStopName($0.name) == qNorm })
                ?? stations.first(where: {
                    let sNorm = Self.normalizeStopName($0.name)
                    return sNorm.contains(qNorm) || qNorm.contains(sNorm)
                })
            guard let station = matchingStation else { continue }

            let queryIds = station.departureQueryIds(forLine: vehicle.lineCode)
            guard let qid = queryIds.first else { continue }

            let departures = await Self.fetchDeparturesAsync(for: qid, force: forceRefresh && stopIdx == 0)
            guard !departures.isEmpty else { continue }

            let scheduledArr: Date
            if let sDate = scheduledArrivalDate(for: vehicle, targetStopName: queryStopName, at: now) {
                scheduledArr = sDate
            } else if stopIdx == 0 {
                scheduledArr = now.addingTimeInterval(TimeInterval(vehicle.secondsToNextStop))
            } else {
                continue
            }

            guard let match = Self.matchLiveDepartureForCalibration(
                departures: departures,
                lineCode: vehicle.lineCode,
                terminusName: vehicle.terminusName,
                transportType: vehicle.transportType,
                scheduledArrival: scheduledArr,
                maxWindowSeconds: maxWin
            ) else {
                continue
            }

            let matchedDeparture = match.departure
            let delaySeconds = match.delaySeconds

            var updated = vehicle
            if let vjId = matchedDeparture.vehicleJourneyId, !vjId.isEmpty {
                let needsJourneyFetch = forceRefresh || withLock {
                    guard let cached = self.liveJourneyStopsCache[vehicle.id] else { return true }
                    return now.timeIntervalSince(cached.fetchedAt) >= 45.0
                }
                if needsJourneyFetch, let vj = await IDFMService.shared.fetchVehicleJourney(id: vjId) {
                    let served = vj.stops.filter { $0.skippedStop != true }
                    if served.count >= 2 {
                        withLock {
                            self.liveJourneyStopsCache[vehicle.id] = (stops: vj.stops, fetchedAt: now)
                        }
                        if let first = served.first?.name, !first.isEmpty {
                            updated.originName = first
                        }
                        if let last = served.last?.name, !last.isEmpty {
                            updated.terminusName = last
                        }
                        if updated.missionCode == nil, let hs = vj.headsign, !hs.isEmpty {
                            updated.missionCode = hs
                        }
                    }
                }
            }

            let cacheKey = Self.siriCacheKey(lineCode: vehicle.lineCode, stopName: queryStopName)
            let lineUpper = vehicle.lineCode.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
            let termNorm = Self.normalizeStopName(updated.terminusName)
            let smoothed = recordRealTimeDelay(
                forVehicleId: vehicle.id,
                delaySeconds: delaySeconds,
                transportType: vehicle.transportType,
                at: now
            )
            let expDate = Self.parseNavitiaDate(match.departure.stopDateTime.departureDateTime)
            let expSec: Double? = expDate.map { d in
                let mid = parisCalendar.startOfDay(for: d)
                var s = d.timeIntervalSince(mid)
                if parisCalendar.component(.hour, from: d) < 4 { s += 86400.0 }
                return s
            }
            let isZero = expDate.map {
                let delta = $0.timeIntervalSince(now)
                return delta <= 50.0 && delta >= -15.0
            } ?? false
            withLock {
                self.lineDelayCache[lineUpper] = (delaySeconds: delaySeconds, fetchedAt: now)
                if self.siriCache[cacheKey] == nil || forceRefresh {
                    self.siriCache[cacheKey] = SIRIEnrichmentEntry(
                        composition: updated.composition,
                        missionCode: updated.missionCode,
                        platformName: updated.platformName,
                        delaySeconds: delaySeconds,
                        expectedArrivalSeconds: expSec,
                        expectedDepartureSeconds: expSec,
                        isImminentZero: isZero,
                        destinationNorm: termNorm,
                        fetchedAt: now
                    )
                }
            }

            updated.delaySeconds = smoothed ?? delaySeconds
            updated.dataSource = .siriRealTimeCalibrated
            return updated
        }

        return nil
    }

    private func resolveMonitoringRefs(forStopNamed stopName: String, lineCode: String) async -> [String] {
        let stations = await MainActor.run { MapDataService.shared.allStations }
        let normalizedTarget = Self.normalizeStopName(stopName)
        let matchingStations = stations.filter { station in
            let stationNorm = Self.normalizeStopName(station.name)
            return stationNorm == normalizedTarget || stationNorm.contains(normalizedTarget) || normalizedTarget.contains(stationNorm)
        }

        var refs: [String] = []
        var seen = Set<String>()

        for station in matchingStations {
            for platform in station.platforms {
                let rawStopArea = platform.stopAreaId
                if let extracted = extractNumericOrIdfmToken(from: rawStopArea) {
                    let siriRef = "STIF:StopArea:SP:\(extracted):"
                    if seen.insert(siriRef).inserted {
                        refs.append(siriRef)
                    }
                }
                if let extractedPoint = extractNumericOrIdfmToken(from: platform.id) {
                    let siriRef = "STIF:StopPoint:Q:\(extractedPoint):"
                    if seen.insert(siriRef).inserted {
                        refs.append(siriRef)
                    }
                }
            }
        }
        return refs
    }

    private func extractNumericOrIdfmToken(from raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        let stripped = raw
            .replacingOccurrences(of: "stop_area:", with: "")
            .replacingOccurrences(of: "stop_point:", with: "")
            .replacingOccurrences(of: "IDFM:monomodalStopPlace:", with: "")
            .replacingOccurrences(of: "IDFM:", with: "")
            .components(separatedBy: "_").first ?? ""
        let digits = stripped.filter(\.isNumber)
        return digits.count >= 4 ? digits : nil
    }

    private func fetchSIRIStopMonitoringAllLines(
        monitoringRef: String,
        preferredLineCode: String,
        preferredStopName: String,
        preferredTerminusName: String,
        apiKey: String
    ) async -> SIRIEnrichmentEntry? {
        var components = URLComponents(string: "https://prim.iledefrance-mobilites.fr/marketplace/stop-monitoring")
        components?.queryItems = [
            URLQueryItem(name: "MonitoringRef", value: monitoringRef)
        ]
        guard let url = components?.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 5.0
        request.setValue(apiKey, forHTTPHeaderField: "apiKey")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            let decoded = try JSONDecoder().decode(SIRIResponseDTO.self, from: data)
            let visits = decoded.Siri?.ServiceDelivery?.StopMonitoringDelivery?.flatMap { $0.MonitoredStopVisit ?? [] } ?? []
            guard !visits.isEmpty else { return nil }

            let stopNorm = Self.normalizeStopName(preferredStopName)
            let now = Date()
            var entriesByLineUpper: [String: (entry: SIRIEnrichmentEntry, destNorm: String, expectedDate: Date?)] = [:]
            var bestPreferredEntry: SIRIEnrichmentEntry? = nil
            let targetLineNorm = preferredLineCode.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
            let targetTermNorm = Self.normalizeStopName(preferredTerminusName)

            for visit in visits {
                guard let mvj = visit.MonitoredVehicleJourney else { continue }
                let published = mvj.PublishedLineName?.first?.value?
                    .uppercased()
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let cleanCode: String = {
                    if !published.isEmpty {
                        return published
                            .replacingOccurrences(of: "RER ", with: "")
                            .replacingOccurrences(of: "MÉTRO ", with: "")
                            .replacingOccurrences(of: "METRO ", with: "")
                            .replacingOccurrences(of: "TRAM ", with: "")
                            .replacingOccurrences(of: "TRAIN ", with: "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    return targetLineNorm
                }()
                guard !cleanCode.isEmpty else { continue }

                let features = mvj.VehicleFeatureRef ?? []
                let composition: VehicleComposition
                if features.contains(where: { $0.localizedCaseInsensitiveContains("longTrain") }) {
                    composition = .doubleUnit
                } else if features.contains(where: { $0.localizedCaseInsensitiveContains("shortTrain") }) {
                    composition = .singleUnit
                } else {
                    composition = .unknown
                }

                let mission = mvj.JourneyNote?.first?.value
                    ?? mvj.VehicleJourneyName?.first?.value
                let platform = mvj.MonitoredCall?.ArrivalPlatformName?.value

                let expectedStr = mvj.MonitoredCall?.ExpectedArrivalTime ?? mvj.MonitoredCall?.ExpectedDepartureTime
                let expectedDate = expectedStr.flatMap { Self.parseISO8601Date($0) }
                let expectedDepStr = mvj.MonitoredCall?.ExpectedDepartureTime ?? mvj.MonitoredCall?.ExpectedArrivalTime
                let expectedDepDate = expectedDepStr.flatMap { Self.parseISO8601Date($0) }
                let expectedArrivalSeconds: Double? = expectedDate.map { exp in
                    let midnight = parisCalendar.startOfDay(for: exp)
                    var sec = exp.timeIntervalSince(midnight)
                    if parisCalendar.component(.hour, from: exp) < 4 {
                        sec += 86400.0
                    }
                    return sec
                }
                let expectedDepartureSeconds: Double? = expectedDepDate.map { exp in
                    let midnight = parisCalendar.startOfDay(for: exp)
                    var sec = exp.timeIntervalSince(midnight)
                    if parisCalendar.component(.hour, from: exp) < 4 {
                        sec += 86400.0
                    }
                    return sec
                }
                let refZeroDate = expectedDepDate ?? expectedDate
                let isImminentZero = refZeroDate.map {
                    let delta = $0.timeIntervalSince(now)
                    return delta <= 50.0 && delta >= -15.0
                } ?? false

                var delaySeconds: Int? = nil
                if let aimedStr = mvj.MonitoredCall?.AimedDepartureTime ?? mvj.MonitoredCall?.AimedArrivalTime,
                   let aimed = Self.parseISO8601Date(aimedStr),
                   let expectedDate {
                    delaySeconds = Int(expectedDate.timeIntervalSince(aimed).rounded())
                }

                let destNorm = Self.normalizeStopName(mvj.DestinationName?.first?.value ?? "")
                let entry = SIRIEnrichmentEntry(
                    composition: composition,
                    missionCode: mission,
                    platformName: platform,
                    delaySeconds: delaySeconds,
                    expectedArrivalSeconds: expectedArrivalSeconds,
                    expectedDepartureSeconds: expectedDepartureSeconds,
                    isImminentZero: isImminentZero,
                    destinationNorm: destNorm,
                    fetchedAt: now
                )

                let isUpcoming = expectedDate.map { $0.timeIntervalSince(now) >= -30.0 } ?? true
                if let existing = entriesByLineUpper[cleanCode] {
                    let existingUpcoming = existing.expectedDate.map { $0.timeIntervalSince(now) >= -30.0 } ?? false
                    if isUpcoming && (!existingUpcoming || (expectedDate ?? .distantFuture) < (existing.expectedDate ?? .distantFuture)) {
                        entriesByLineUpper[cleanCode] = (entry, destNorm, expectedDate)
                    }
                } else {
                    entriesByLineUpper[cleanCode] = (entry, destNorm, expectedDate)
                }

                let refUpper = mvj.LineRef?.value?.uppercased() ?? ""
                let matchesPreferred = cleanCode == targetLineNorm
                    || refUpper.contains(":\(targetLineNorm):")
                    || published.contains(targetLineNorm)
                if matchesPreferred {
                    if bestPreferredEntry == nil || (isUpcoming && (destNorm.isEmpty || destNorm.contains(targetTermNorm) || targetTermNorm.contains(destNorm))) {
                        bestPreferredEntry = entry
                    }
                }
            }

            withLock {
                for (lineUpper, item) in entriesByLineUpper {
                    let sKey = "\(lineUpper)|\(stopNorm)"
                    self.siriCache[sKey] = item.entry
                    if let delay = item.entry.delaySeconds {
                        self.lineDelayCache[lineUpper] = (delaySeconds: delay, fetchedAt: now)
                    }
                    if item.entry.composition != .unknown {
                        self.lineCompositionCache[lineUpper] = (composition: item.entry.composition, fetchedAt: now)
                    }
                }
                if let preferred = bestPreferredEntry {
                    let targetKey = Self.siriCacheKey(lineCode: preferredLineCode, stopName: preferredStopName)
                    self.siriCache[targetKey] = preferred
                    if let delay = preferred.delaySeconds {
                        self.lineDelayCache[targetLineNorm] = (delaySeconds: delay, fetchedAt: now)
                    }
                    if preferred.composition != .unknown {
                        self.lineCompositionCache[targetLineNorm] = (composition: preferred.composition, fetchedAt: now)
                    }
                }
            }

            return bestPreferredEntry
        } catch {
            return nil
        }
    }

    // MARK: - Estimation Bus sur ligne focalisée

    private func estimatedBusVehicles(for preview: FocusedLinePreview, at date: Date) -> [LiveVehicle] {
        let key = "bus|\(preview.lineName)"
        let (cached, inFlight) = withLock {
            (busVehiclesCache[key], busFetchInFlight.contains(key))
        }

        if let cached, date.timeIntervalSince(cached.fetchedAt) < 45.0 {
            return cached.vehicles
        }

        if !inFlight {
            DispatchQueue.main.async { [weak self] in
                self?.triggerBusPositionFetch(for: preview, cacheKey: key)
            }
        }
        return cached?.vehicles ?? []
    }

    @MainActor
    private func triggerBusPositionFetch(for preview: FocusedLinePreview, cacheKey: String) {
        guard !preview.stops.isEmpty, let mainPoly = preview.polylines.first, mainPoly.pointCount >= 2 else { return }

        withLock {
            _ = busFetchInFlight.insert(cacheKey)
        }

        let pts = mainPoly.points()
        let polyCoords = (0..<mainPoly.pointCount).map { pts[$0].coordinate }
        let geometry = CachedSegmentGeometry(coordinates: polyCoords)
        let sampleStops = stride(from: 0, to: preview.stops.count, by: max(1, preview.stops.count / 3)).prefix(3).map { preview.stops[$0] }
        let lineColorHex = preview.color.toHex() ?? "008B5E"
        let lineName = preview.lineName

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            defer {
                self.withLock {
                    _ = self.busFetchInFlight.remove(cacheKey)
                }
            }

            var collected: [LiveVehicle] = []
            for (idx, stop) in sampleStops.enumerated() {
                let queryIds = stop.departureQueryIds(forLine: lineName)
                guard let qid = queryIds.first else { continue }

                let departures = await Self.fetchDeparturesAsync(for: qid)
                let matching = departures.filter {
                    let lbl = ($0.displayInformations.label ?? $0.displayInformations.code ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    return lbl.caseInsensitiveCompare(lineName) == .orderedSame
                }

                if let nextDep = matching.first,
                   let depDate = Self.parseNavitiaDate(nextDep.stopDateTime.departureDateTime) {
                    let secondsAway = max(10, Int(depDate.timeIntervalSinceNow))
                    if secondsAway <= 900 {
                        let baseFraction = Double(idx + 1) / Double(sampleStops.count + 1)
                        let approachFraction = max(0.02, min(0.98, baseFraction - min(0.18, Double(secondsAway) / 2400.0)))
                        let sample = geometry.sample(atFraction: approachFraction)
                        let slice = geometry.slice(
                            fromDistanceMeters: max(0, approachFraction * geometry.totalMeters - 90.0),
                            toDistanceMeters: min(geometry.totalMeters, approachFraction * geometry.totalMeters + 90.0)
                        )
                        collected.append(
                            LiveVehicle(
                                id: "bus_\(lineName)_\(idx)",
                                tripId: nil,
                                lineCode: lineName,
                                lineDisplayName: "Bus \(lineName)",
                                transportType: .bus,
                                colorHex: lineColorHex,
                                coordinate: sample.coordinate,
                                bearingDegrees: sample.bearing,
                                curveCoordinates: slice,
                                originName: preview.stops.first?.name ?? lineName,
                                terminusName: nextDep.displayInformations.direction ?? (preview.stops.last?.name ?? lineName),
                                previousStopName: stop.name,
                                nextStopName: stop.name,
                                segmentProgress: 0.6,
                                secondsToNextStop: secondsAway,
                                estimatedSpeedKmh: nil,
                                isAtStation: false,
                                composition: .singleUnit,
                                dataSource: .siriRealTimeCalibrated,
                                rollingStockSummary: RollingStockCatalog.summary(forLineCode: lineName, type: .bus),
                                busLineHintId: lineName
                            )
                        )
                    }
                }
            }

            self.withLock {
                self.busVehiclesCache[cacheKey] = (vehicles: collected, fetchedAt: Date())
            }
        }
    }

    @MainActor
    private static func fetchDeparturesAsync(for stationId: String, force: Bool = false) async -> [Departure] {
        await withCheckedContinuation { cont in
            var cancellable: AnyCancellable?
            var resumed = false
            cancellable = IDFMService.shared.fetchDepartures(for: stationId, force: force)
                .sink(
                    receiveCompletion: { _ in
                        if !resumed {
                            resumed = true
                            cont.resume(returning: [])
                        }
                        _ = cancellable
                    },
                    receiveValue: { deps in
                        if !resumed {
                            resumed = true
                            cont.resume(returning: deps)
                        }
                    }
                )
        }
    }

    // MARK: - Calcul en arrière-plan des tracés courbes exacts sur les polylines de la carte

    private func resolveGeometriesInBackground(
        _ jobs: [(
            key: String,
            lineCode: String,
            type: TransportType,
            mapLookupKey: String,
            from: CLLocationCoordinate2D,
            to: CLLocationCoordinate2D,
            durationSeconds: Double,
            directMeters: Double
        )],
        synchronous: Bool = false
    ) {
        withLock {
            for job in jobs {
                segmentResolutionInFlight.insert(job.key)
            }
        }

        let work: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            let (mapPolylines, generation) = self.withLock {
                (self.mapPolylinesByLineKey, self.mapLinesGeneration)
            }

            let results = Array<(key: String, geometry: CachedSegmentGeometry, resolved: Bool)>(
                unsafeUninitializedCapacity: jobs.count
            ) { buffer, initializedCount in
                DispatchQueue.concurrentPerform(iterations: jobs.count) { idx in
                    let job = jobs[idx]
                    var chosenGeometry: CachedSegmentGeometry? = nil

                    // 1. Priorité absolue : découper la polyline exacte affichée sur la carte (`MapDataService.lines`)
                    if let chains = mapPolylines[job.mapLookupKey], !chains.isEmpty {
                        chosenGeometry = Self.sliceRenderedPolyline(
                            chains: chains,
                            from: job.from,
                            to: job.to,
                            directMeters: job.directMeters
                        )
                    }

                    // 2. Repli : graphe ferroviaire `TransitTraceService` lissé avec les mêmes paramètres si le segment chevauche 2 tronçons
                    if chosenGeometry == nil {
                        let commercialMode: String
                        switch job.type {
                        case .metro: commercialMode = "Metro"
                        case .rer: commercialMode = "RER"
                        case .transilien, .train: commercialMode = "Transilien"
                        case .tram: commercialMode = "Tramway"
                        case .cable: commercialMode = "Cable"
                        case .bus: commercialMode = "Bus"
                        }

                        if let precise = TransitTraceService.shared.getPreciseCoordinates(
                            forLine: job.lineCode,
                            commercialMode: commercialMode,
                            physicalMode: nil,
                            from: job.from,
                            to: job.to
                        ), precise.count >= 2,
                           !TransitTraceService.shared.isGeometryAberrant(precise, from: job.from, to: job.to, intermediates: []) {
                            let sigma: Double
                            let step: Double
                            switch job.type {
                            case .tram, .cable:
                                sigma = 55.0
                                step = 12.0
                            case .rer, .transilien, .train:
                                sigma = 85.0
                                step = 18.0
                            default:
                                sigma = 80.0
                                step = 12.0
                            }
                            let smoothed = MapDataService.gaussianSmoothArcLength(
                                precise,
                                sigmaMeters: sigma,
                                stepMeters: step,
                                simplifyToleranceMeters: 0.25
                            )
                            chosenGeometry = CachedSegmentGeometry(coordinates: smoothed)
                        }
                    }

                    let geometry = chosenGeometry ?? CachedSegmentGeometry(coordinates: [job.from, job.to])
                    buffer.initializeElement(at: idx, to: (job.key, geometry, chosenGeometry != nil))
                }
                initializedCount = jobs.count
            }

            self.withLock {
                guard self.mapLinesGeneration == generation else { return }
                for item in results {
                    if !mapPolylines.isEmpty || item.resolved {
                        if self.segmentGeometryCache.count > 4500 {
                            self.segmentGeometryCache.removeAll(keepingCapacity: true)
                        }
                        self.segmentGeometryCache[item.key] = item.geometry
                    }
                    self.segmentResolutionInFlight.remove(item.key)
                }
            }
        }

        if synchronous {
            work()
        } else {
            geometryQueue.async(execute: work)
        }
    }

    /// Projette `from` et `to` sur les polylines réellement dessinées de la ligne et retourne le tronçon + prolongations courbes exactes.
    private static func sliceRenderedPolyline(
        chains: [[CLLocationCoordinate2D]],
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D,
        directMeters: Double
    ) -> CachedSegmentGeometry? {
        var bestGeometry: CachedSegmentGeometry? = nil
        var bestScore = Double.infinity

        let maxPathMeters = max(directMeters * 2.25, directMeters + 1400.0)

        for chain in chains where chain.count >= 2 {
            guard let pFrom = project(coord: from, onto: chain), pFrom.distance <= 750.0,
                  let pTo = project(coord: to, onto: chain), pTo.distance <= 750.0 else {
                continue
            }

            let sliced = extractSlice(from: pFrom, to: pTo, in: chain)
            guard sliced.count >= 2 else { continue }

            var len = 0.0
            for i in 0..<(sliced.count - 1) {
                len += CachedSegmentGeometry.distanceMeters(from: sliced[i], to: sliced[i + 1])
            }
            guard len <= maxPathMeters else { continue }

            let score = pFrom.distance + pTo.distance + abs(len - directMeters) * 0.15
            if score < bestScore {
                bestScore = score
                let forward = (pFrom.segIndex < pTo.segIndex) || (pFrom.segIndex == pTo.segIndex && pFrom.t <= pTo.t)
                let pre = extractChainLeadOut(from: pFrom, stepForward: !forward, maxMeters: 160.0, in: chain)
                let post = extractChainLeadOut(from: pTo, stepForward: forward, maxMeters: 160.0, in: chain)
                bestGeometry = CachedSegmentGeometry(
                    coordinates: sliced,
                    preCoordinates: pre,
                    postCoordinates: post
                )
            }
        }

        return bestGeometry
    }

    private static func extractChainLeadOut(
        from proj: ChainProjection,
        stepForward: Bool,
        maxMeters: Double,
        in chain: [CLLocationCoordinate2D]
    ) -> [CLLocationCoordinate2D] {
        guard chain.count >= 2 else { return [] }
        var out: [CLLocationCoordinate2D] = [proj.coord]
        var accum = 0.0
        var prev = proj.coord

        func advance(to vertex: CLLocationCoordinate2D) -> Bool {
            let segLen = CachedSegmentGeometry.distanceMeters(from: prev, to: vertex)
            guard segLen >= 0.05 else { return false }
            if accum + segLen >= maxMeters {
                let ratio = max(0.0, min(1.0, (maxMeters - accum) / segLen))
                let endPt = CLLocationCoordinate2D(
                    latitude: prev.latitude + (vertex.latitude - prev.latitude) * ratio,
                    longitude: prev.longitude + (vertex.longitude - prev.longitude) * ratio
                )
                out.append(endPt)
                return true
            }
            out.append(vertex)
            accum += segLen
            prev = vertex
            return false
        }

        if stepForward {
            if proj.segIndex + 1 < chain.count {
                for idx in (proj.segIndex + 1)..<chain.count {
                    if advance(to: chain[idx]) { break }
                }
            }
        } else {
            for idx in stride(from: proj.segIndex, through: 0, by: -1) {
                if advance(to: chain[idx]) { break }
            }
        }
        return out
    }

    private struct ChainProjection {
        let segIndex: Int
        let t: Double
        let coord: CLLocationCoordinate2D
        let distance: Double
    }

    private static func project(coord: CLLocationCoordinate2D, onto chain: [CLLocationCoordinate2D]) -> ChainProjection? {
        let cosLat = max(0.01, cos(coord.latitude * .pi / 180.0))
        let metersPerLat = 111_319.5
        let metersPerLon = 111_319.5 * cosLat

        var best: ChainProjection?
        for i in 0..<(chain.count - 1) {
            let a = chain[i]
            let b = chain[i + 1]
            let ax = (a.longitude - coord.longitude) * metersPerLon
            let ay = (a.latitude - coord.latitude) * metersPerLat
            let bx = (b.longitude - coord.longitude) * metersPerLon
            let by = (b.latitude - coord.latitude) * metersPerLat

            let dx = bx - ax
            let dy = by - ay
            let lenSq = dx * dx + dy * dy
            let t = lenSq < 1e-6 ? 0.0 : max(0.0, min(1.0, -(ax * dx + ay * dy) / lenSq))
            let px = ax + t * dx
            let py = ay + t * dy
            let dist = hypot(px, py)
            if best == nil || dist < best!.distance {
                best = ChainProjection(
                    segIndex: i,
                    t: t,
                    coord: CLLocationCoordinate2D(
                        latitude: a.latitude + t * (b.latitude - a.latitude),
                        longitude: a.longitude + t * (b.longitude - a.longitude)
                    ),
                    distance: dist
                )
            }
        }
        return best
    }

    private static func extractSlice(
        from: ChainProjection,
        to: ChainProjection,
        in chain: [CLLocationCoordinate2D]
    ) -> [CLLocationCoordinate2D] {
        let forward = (from.segIndex < to.segIndex) || (from.segIndex == to.segIndex && from.t <= to.t)
        var out: [CLLocationCoordinate2D] = [from.coord]
        if forward {
            if from.segIndex < to.segIndex {
                for idx in (from.segIndex + 1)...to.segIndex {
                    let pt = chain[idx]
                    if let last = out.last, CachedSegmentGeometry.distanceMeters(from: last, to: pt) >= 2.0 {
                        out.append(pt)
                    }
                }
            }
        } else {
            if from.segIndex > to.segIndex {
                for idx in stride(from: from.segIndex, through: to.segIndex + 1, by: -1) {
                    let pt = chain[idx]
                    if let last = out.last, CachedSegmentGeometry.distanceMeters(from: last, to: pt) >= 2.0 {
                        out.append(pt)
                    }
                }
            }
        }
        if let last = out.last, CachedSegmentGeometry.distanceMeters(from: last, to: to.coord) >= 2.0 {
            out.append(to.coord)
        } else if out.count == 1 {
            out.append(to.coord)
        }
        return out
    }

    // MARK: - Référentiel officiel des gares (réparation coordonnées corrompues)

    private struct ReferenceStationEntry {
        let canonicalName: String
        let coordinate: CLLocationCoordinate2D
    }

    private struct GeneralStationRefDTO: Decodable {
        struct GeoPointDTO: Decodable {
            let lat: Double
            let lon: Double
        }
        let nom_long: String?
        let nom_zdc: String?
        let res_com: String?
        let geo_point_2d: GeoPointDTO?
    }

    private static func loadReferenceStationsByLine() -> [String: [ReferenceStationEntry]] {
        let resourceName = "gares-et-stations-du-reseau-ferre-dile-de-france-donnee-generalisee"
        var url = Bundle.main.url(forResource: resourceName, withExtension: "json")
            ?? Bundle.main.url(forResource: resourceName, withExtension: "json", subdirectory: "Data")
        if url == nil {
            let fallback = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent() // Services
                .deletingLastPathComponent() // Flow
                .appendingPathComponent("Data/\(resourceName).json")
            if FileManager.default.fileExists(atPath: fallback.path) {
                url = fallback
            }
        }
        guard let url,
              let data = try? Data(contentsOf: url),
              let items = try? JSONDecoder().decode([GeneralStationRefDTO].self, from: data) else {
            return [:]
        }

        var map: [String: [ReferenceStationEntry]] = [:]
        for item in items {
            guard let resCom = item.res_com,
                  let geo = item.geo_point_2d,
                  let rawName = item.nom_long ?? item.nom_zdc else { continue }
            let canonical = canonicalStationName(rawName)
            guard !canonical.isEmpty else { continue }
            let coord = CLLocationCoordinate2D(latitude: geo.lat, longitude: geo.lon)
            let entry = ReferenceStationEntry(canonicalName: canonical, coordinate: coord)

            for part in resCom.split(separator: "/").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) {
                if let key = referenceLineKey(fromResComPart: part) {
                    map[key, default: []].append(entry)
                }
            }
        }
        return map
    }

    private static func referenceLineKey(fromResComPart part: String) -> String? {
        let upper = part.uppercased()
        if upper.hasPrefix("METRO ") {
            let code = upper.replacingOccurrences(of: "METRO ", with: "").trimmingCharacters(in: .whitespaces)
            return mapLineLookupKey(type: .metro, codeUpper: code)
        } else if upper.hasPrefix("RER ") {
            let code = upper.replacingOccurrences(of: "RER ", with: "").trimmingCharacters(in: .whitespaces)
            return mapLineLookupKey(type: .rer, codeUpper: code)
        } else if upper.hasPrefix("TRAIN ") {
            let code = upper.replacingOccurrences(of: "TRAIN ", with: "").trimmingCharacters(in: .whitespaces)
            return mapLineLookupKey(type: .transilien, codeUpper: code)
        } else if upper.hasPrefix("TRAM ") {
            let code = upper.replacingOccurrences(of: "TRAM ", with: "").trimmingCharacters(in: .whitespaces)
            return mapLineLookupKey(type: .tram, codeUpper: code)
        } else if upper.hasPrefix("CABLE ") {
            let code = upper.replacingOccurrences(of: "CABLE ", with: "").trimmingCharacters(in: .whitespaces)
            return mapLineLookupKey(type: .cable, codeUpper: code)
        }
        return nil
    }

    /// Charge les quais spécifiques par ligne depuis `arrets-lignes.csv` (hors bus) pour éviter les décalages de centroïde sur les grands pôles.
    private static func loadPlatformReferenceByLine() -> [String: [ReferenceStationEntry]] {
        var url = Bundle.main.url(forResource: "arrets-lignes", withExtension: "csv")
            ?? Bundle.main.url(forResource: "arrets-lignes", withExtension: "csv", subdirectory: "Data")
        if url == nil {
            let fallback = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Data/arrets-lignes.csv")
            if FileManager.default.fileExists(atPath: fallback.path) {
                url = fallback
            }
        }
        guard let url, let content = try? String(contentsOf: url, encoding: .utf8) else {
            return [:]
        }

        var map: [String: [ReferenceStationEntry]] = [:]
        let rows = content.components(separatedBy: .newlines)
        for (index, row) in rows.enumerated() where index > 0 {
            guard !row.isEmpty else { continue }
            let cols = row.components(separatedBy: ";")
            guard cols.count > 8 else { continue }
            let modeStr = cols[8].trimmingCharacters(in: .whitespacesAndNewlines)
            if modeStr == "Bus" { continue }
            guard let lat = Double(cols[5].trimmingCharacters(in: .whitespacesAndNewlines)),
                  let lon = Double(cols[4].trimmingCharacters(in: .whitespacesAndNewlines)) else {
                continue
            }

            let rawLine = cols[7]
                .replacingOccurrences(of: "RER", with: "", options: .caseInsensitive)
                .replacingOccurrences(of: "TRANSILIEN", with: "", options: .caseInsensitive)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let lineType: TransportType
            switch modeStr {
            case "Metro": lineType = .metro
            case "RapidTransit": lineType = .rer
            case "LocalTrain", "RailShuttle": lineType = .transilien
            case "Tramway": lineType = .tram
            case "Cableway": lineType = .cable
            default: continue
            }

            let normCode = normalizeLineCode(rawLine, type: lineType).uppercased()
            let key = mapLineLookupKey(type: lineType, codeUpper: normCode)
            let canonical = canonicalStationName(cols[3])
            guard !canonical.isEmpty else { continue }
            map[key, default: []].append(
                ReferenceStationEntry(
                    canonicalName: canonical,
                    coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon)
                )
            )
        }
        return map
    }

    private static func resolveStopCoordinate(
        stopName: String,
        originalCoord: CLLocationCoordinate2D,
        lineMeta: LineMetadata,
        platformByLine: [String: [ReferenceStationEntry]],
        referenceByLine: [String: [ReferenceStationEntry]]
    ) -> CLLocationCoordinate2D {
        let targetCanonical = canonicalStationName(stopName)

        // Détecter les coordonnées sentinelles corrompues du binaire CSA (Paris repli & Us Val-d'Oise)
        let nearFallbackParis = CachedSegmentGeometry.distanceMeters(
            from: originalCoord,
            to: CLLocationCoordinate2D(latitude: 48.8566, longitude: 2.3522)
        ) < 180.0
        let nearUsCorrupt = CachedSegmentGeometry.distanceMeters(
            from: originalCoord,
            to: CLLocationCoordinate2D(latitude: 49.0997, longitude: 1.9705)
        ) < 250.0 && targetCanonical != "us"

        let lineEntries = referenceByLine[lineMeta.mapLookupKey] ?? []
        let nearestLineStationDist = lineEntries
            .map { CachedSegmentGeometry.distanceMeters(from: originalCoord, to: $0.coordinate) }
            .min() ?? .infinity

        let isSuspect = nearFallbackParis || nearUsCorrupt || (!lineEntries.isEmpty && nearestLineStationDist > 1500.0)

        // 0. Priorité au quai exact de la ligne dans arrets-lignes.csv (ex: Montparnasse M4 vs Gare SNCF)
        if let platformEntries = platformByLine[lineMeta.mapLookupKey], !platformEntries.isEmpty {
            let platformMatches = platformEntries.filter { $0.canonicalName == targetCanonical }
            if let bestPlatform = platformMatches.min(by: {
                CachedSegmentGeometry.distanceMeters(from: originalCoord, to: $0.coordinate)
                    < CachedSegmentGeometry.distanceMeters(from: originalCoord, to: $1.coordinate)
            }) {
                let delta = CachedSegmentGeometry.distanceMeters(from: originalCoord, to: bestPlatform.coordinate)
                if isSuspect || delta <= 1500.0 {
                    return bestPlatform.coordinate
                }
            }
        }

        guard !lineEntries.isEmpty else {
            return originalCoord
        }

        // 1. Correspondance exacte sur le nom canonique de cette ligne : remplacer si > 400 m ou suspect
        let exactMatches = lineEntries.filter { $0.canonicalName == targetCanonical }
        if let bestExact = exactMatches.min(by: {
            CachedSegmentGeometry.distanceMeters(from: originalCoord, to: $0.coordinate)
                < CachedSegmentGeometry.distanceMeters(from: originalCoord, to: $1.coordinate)
        }) {
            let delta = CachedSegmentGeometry.distanceMeters(from: originalCoord, to: bestExact.coordinate)
            if isSuspect || delta > 400.0 {
                return bestExact.coordinate
            }
            return originalCoord
        }

        // 2. Si coordonnée suspecte, autoriser un matching par inclusion stricte (>= 6 caractères, ex. "haussmann saint lazare" -> "saint lazare")
        if isSuspect && targetCanonical.count >= 6 {
            let fuzzyMatches = lineEntries.filter { entry in
                guard entry.canonicalName.count >= 6 else { return false }
                return entry.canonicalName.contains(targetCanonical) || targetCanonical.contains(entry.canonicalName)
            }
            if let bestFuzzy = fuzzyMatches.min(by: {
                abs($0.canonicalName.count - targetCanonical.count) < abs($1.canonicalName.count - targetCanonical.count)
            }) {
                return bestFuzzy.coordinate
            }
        }

        return originalCoord
    }

    private static func canonicalStationName(_ name: String) -> String {
        let folded = name
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
        let words = folded
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .map { token -> String in
                if token == "st" { return "saint" }
                if token == "ste" { return "sainte" }
                return token
            }
        return words.joined(separator: " ")
    }

    // MARK: - Utilitaires

    private static func lineStopPairKey(lineId: Int32, stopId: Int32) -> Int64 {
        (Int64(lineId) << 32) | Int64(UInt32(bitPattern: stopId))
    }

    private static func mapLineLookupKey(type: TransportType, codeUpper: String) -> String {
        switch type {
        case .tram:
            let stripped = codeUpper.hasPrefix("T") ? String(codeUpper.dropFirst()) : codeUpper
            return "TRAM|T\(stripped)"
        case .metro:
            let stripped = codeUpper.hasPrefix("M") && codeUpper.count > 1 ? String(codeUpper.dropFirst()) : codeUpper
            return "METRO|\(stripped)"
        case .rer:
            return "RER|\(codeUpper)"
        case .transilien, .train:
            return "TRANSILIEN|\(codeUpper)"
        case .cable:
            return "CABLE|\(codeUpper)"
        case .bus:
            return "BUS|\(codeUpper)"
        }
    }

    private static func maxRealisticKmh(for type: TransportType) -> Double {
        switch type {
        case .metro, .cable: return 125.0
        case .tram: return 85.0
        case .rer, .transilien, .train: return 170.0
        case .bus: return 80.0
        }
    }

    private static func makeFilterKey(
        zoomBucket: Int,
        activeCategories: Set<String>,
        favoriteLines: Set<String>,
        focusedLine: FocusedLinePreview?,
        journey: Journey?,
        selectedVehicleId: String?
    ) -> FilterKey {
        FilterKey(
            zoomBucket: zoomBucket,
            activeCategories: activeCategories,
            favoriteLines: favoriteLines,
            focusedLineId: focusedLine?.id,
            journeyId: journey?.id,
            selectedVehicleId: selectedVehicleId
        )
    }

    private static func extractJourneyLineKeys(from journey: Journey?) -> Set<String>? {
        guard let journey, let sections = journey.sections else { return nil }
        var keys = Set<String>()
        for section in sections where section.type == "public_transport" {
            if let info = section.display_informations {
                let type = info.transportType
                let raw = info.code ?? info.label ?? ""
                let norm = normalizeLineCode(raw, type: type).uppercased()
                if !norm.isEmpty {
                    keys.insert("\(type.rawValue)|\(norm)")
                }
            }
        }
        return keys.isEmpty ? nil : keys
    }

    private static func rectContains(_ outer: MKMapRect, _ inner: MKMapRect) -> Bool {
        outer.minX <= inner.minX
            && outer.maxX >= inner.maxX
            && outer.minY <= inner.minY
            && outer.maxY >= inner.maxY
    }

    private static func firstConnectionIndex(in connections: ContiguousArray<Connection>, departingAtOrAfter time: Int32) -> Int {
        var low = 0
        var high = connections.count
        while low < high {
            let mid = low + (high - low) / 2
            if connections[mid].departureTime < time {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private static func transportType(for mode: CSATransportMode) -> TransportType {
        switch mode {
        case .tram: return .tram
        case .metro: return .metro
        case .rer: return .rer
        case .transilien: return .transilien
        case .cable: return .cable
        case .bus: return .bus
        }
    }

    private static func normalizeLineCode(_ rawCode: String, type: TransportType) -> String {
        var clean = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = ["MÉTRO ", "METRO ", "RER ", "TRAMWAY ", "TRAM ", "TRANSILIEN ", "TRAIN "]
        for prefix in prefixes {
            if clean.uppercased().hasPrefix(prefix) {
                clean = String(clean.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        if type == .metro && clean.uppercased().hasPrefix("M") && clean.count > 1 {
            clean = String(clean.dropFirst())
        }
        return clean
    }

    private static func resolveColorHex(for line: CSALine, normalizedCode: String, type: TransportType) -> String {
        if let officialHex = resolveLineColor(normalizedCode, type: type).toHex() {
            return officialHex
        }
        let trimmed = line.colorHex.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 6 {
            return trimmed
        }
        return "007AFF"
    }

    private static func normalizeStopName(_ name: String) -> String {
        name
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func siriCacheKey(lineCode: String, stopName: String) -> String {
        "\(lineCode.uppercased())|\(normalizeStopName(stopName))"
    }

    private static func parseNavitiaDate(_ string: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Europe/Paris")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        return formatter.date(from: string)
    }

    private static func parseISO8601Date(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = formatter.date(from: string) { return d }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }
}

// MARK: - DTO SIRI Lite (`stop-monitoring`)

nonisolated private struct SIRIResponseDTO: Decodable {
    let Siri: SIRIEnvelopeDTO?
}

nonisolated private struct SIRIEnvelopeDTO: Decodable {
    let ServiceDelivery: SIRIServiceDeliveryDTO?
}

nonisolated private struct SIRIServiceDeliveryDTO: Decodable {
    let StopMonitoringDelivery: [SIRIStopMonitoringDeliveryDTO]?
}

nonisolated private struct SIRIStopMonitoringDeliveryDTO: Decodable {
    let MonitoredStopVisit: [SIRIMonitoredStopVisitDTO]?
}

nonisolated private struct SIRIMonitoredStopVisitDTO: Decodable {
    let MonitoredVehicleJourney: SIRIMonitoredVehicleJourneyDTO?
}

nonisolated private struct SIRIMonitoredVehicleJourneyDTO: Decodable {
    let LineRef: SIRIValueDTO?
    let PublishedLineName: [SIRIValueDTO]?
    let DestinationName: [SIRIValueDTO]?
    let JourneyNote: [SIRIValueDTO]?
    let VehicleJourneyName: [SIRIValueDTO]?
    let VehicleFeatureRef: [String]?
    let MonitoredCall: SIRIMonitoredCallDTO?
}

nonisolated private struct SIRIMonitoredCallDTO: Decodable {
    let ArrivalPlatformName: SIRIValueDTO?
    let AimedArrivalTime: String?
    let ExpectedArrivalTime: String?
    let AimedDepartureTime: String?
    let ExpectedDepartureTime: String?
}

nonisolated private struct SIRIValueDTO: Decodable {
    let value: String?
}
