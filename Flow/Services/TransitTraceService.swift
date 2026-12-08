//
//  TransitTraceService.swift
//  Flow
//
//  Service d'extraction et de correspondance des tracés précis du réseau ferré IDF
//  (Métro, RER, Transilien H, J, K, L, N, P, R, U, V, Tramway) issus de traces-du-reseau-ferre-idf.geojson.
//  Permet de recalculer et d'enrichir les géométries des itinéraires pour afficher
//  les vraies courbes ferroviaires (notamment la ligne R et tous les Transiliens)
//  au lieu de segments droits lorsque l'API Navitia/IDFM ne fournit que les coordonnées des gares.
//

import CoreLocation
import Foundation
import MapKit

final class TransitTraceService: @unchecked Sendable {
    nonisolated static let shared = TransitTraceService()

    private nonisolated struct TrackSegment: Sendable {
        let coordinates: [CLLocationCoordinate2D]
        let startNode: Int
        let endNode: Int
        let cost: Double
    }

    private nonisolated struct LineGraph: Sendable {
        let lineKey: String
        let lineName: String
        let type: TransportType
        let nodes: [CLLocationCoordinate2D]
        let segments: [TrackSegment]
        // nodeIndex -> [(neighborNode, segmentIndex, isReversed, cost)]
        let adjacency: [Int: [(neighborNode: Int, segmentIndex: Int, isReversed: Bool, cost: Double)]]
    }

    private nonisolated(unsafe) var lineGraphs: [String: LineGraph] = [:]
    private nonisolated(unsafe) var aliasToKey: [String: String] = [:]
    private nonisolated let lock = NSLock()
    private nonisolated(unsafe) var isLoaded = false

    private nonisolated init() {
        loadGraphsIfNeeded()
    }

    // MARK: - Initialisation & Parsing

    nonisolated func loadGraphsIfNeeded() {
        lock.lock()
        defer { lock.unlock() }

        guard !isLoaded else { return }

        // Essai via Bundle.main pour traces-du-reseau-ferre-idf.geojson
        guard let url = Bundle.main.url(forResource: "traces-du-reseau-ferre-idf", withExtension: "geojson") ??
                Bundle.main.url(forResource: "traces-du-reseau-ferre-idf", withExtension: "geojson", subdirectory: "Data") ??
                Bundle.main.url(forResource: "traces-du-reseau-ferre-idf", withExtension: "geojson", subdirectory: "Flow/Data") else {
            print("⚠️ [TransitTraceService] traces-du-reseau-ferre-idf.geojson introuvable dans le Bundle")
            return
        }

        do {
            let data = try Data(contentsOf: url)
            buildGraphs(from: data)
            loadGPEGraphs()
            isLoaded = true
            print("✅ [TransitTraceService] \(lineGraphs.count) graphes de lignes ferrées chargés avec succès")
        } catch {
            print("❌ [TransitTraceService] Erreur lors du chargement des traces: \(error)")
        }
    }

    private nonisolated struct FeatureCollectionDTO: Decodable {
        let features: [FeatureDTO]
    }

    private nonisolated struct FeatureDTO: Decodable {
        let properties: PropertiesDTO
        let geometry: GeometryDTO
    }

    private nonisolated struct PropertiesDTO: Decodable {
        let res_com: String?
    }

    private nonisolated struct GeometryDTO: Decodable {
        let type: String?
        let coordinates: [[Double]]?
    }

    private nonisolated func buildGraphs(from data: Data) {
        guard let collection = try? JSONDecoder().decode(FeatureCollectionDTO.self, from: data) else {
            print("❌ [TransitTraceService] Impossible de décoder FeatureCollection")
            return
        }

        // Regrouper les segments par clé de ligne normalisée (ex: "TRAIN_R", "METRO_1", "RER_A", "TRAM_1")
        var rawSegmentsByLine: [String: [[CLLocationCoordinate2D]]] = [:]

        for feature in collection.features {
            guard let fullName = feature.properties.res_com,
                  let rawCoords = feature.geometry.coordinates,
                  rawCoords.count >= 2 else { continue }

            let components = fullName.components(separatedBy: " ")
            guard components.count >= 2 else { continue }

            let lineType = components[0].uppercased()
            let lineName = components[1...].joined(separator: " ")

            if fullName.contains("CDGVAL") || fullName.contains("ORLYVAL") || lineType.hasPrefix("TER") {
                continue
            }

            let allowedTransiliens = ["H", "J", "K", "L", "N", "P", "R", "U", "V"]
            if (lineType == "TRAIN" || lineType == "TER") && !allowedTransiliens.contains(lineName) {
                continue
            }

            let groupKey = "\(lineType)_\(lineName)"

            var segCoords: [CLLocationCoordinate2D] = []
            segCoords.reserveCapacity(rawCoords.count)
            for pt in rawCoords where pt.count >= 2 {
                segCoords.append(CLLocationCoordinate2D(latitude: pt[1], longitude: pt[0]))
            }

            guard segCoords.count >= 2 else { continue }
            rawSegmentsByLine[groupKey, default: []].append(segCoords)
        }

        // Construire les graphes pour chaque ligne
        buildLineGraphs(from: rawSegmentsByLine)
    }

    /// Charge les tracés du Grand Paris Express (15, 16, 17, 18) depuis `projets_lignes_idf.geojson`
    private nonisolated func loadGPEGraphs() {
        guard let url = Bundle.main.url(forResource: "projets_lignes_idf", withExtension: "geojson") ??
                Bundle.main.url(forResource: "projets_lignes_idf", withExtension: "geojson", subdirectory: "Data") ??
                Bundle.main.url(forResource: "projets_lignes_idf", withExtension: "geojson", subdirectory: "Flow/Data"),
              let data = try? Data(contentsOf: url) else {
            return
        }

        nonisolated struct GPEProjGeometry: Decodable {
            let type: String
            let lineCoordinates: [[[Double]]]

            enum CodingKeys: String, CodingKey { case type, coordinates }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                self.type = try container.decode(String.self, forKey: .type)
                if self.type == "LineString" {
                    let coords = try container.decode([[Double]].self, forKey: .coordinates)
                    self.lineCoordinates = [coords]
                } else if self.type == "MultiLineString" {
                    let coords = try container.decode([[[Double]]].self, forKey: .coordinates)
                    self.lineCoordinates = coords
                } else {
                    self.lineCoordinates = []
                }
            }
        }

        nonisolated struct GPEProjProperties: Decodable { let indice: String? }
        nonisolated struct GPEProjFeature: Decodable {
            let properties: GPEProjProperties
            let geometry: GPEProjGeometry
        }
        nonisolated struct GPEProjCollection: Decodable { let features: [GPEProjFeature] }

        guard let collection = try? JSONDecoder().decode(GPEProjCollection.self, from: data) else { return }

        var rawSegmentsByLine: [String: [[CLLocationCoordinate2D]]] = [:]
        for feature in collection.features {
            guard let indice = feature.properties.indice,
                  ["15", "16", "17", "18"].contains(indice) else { continue }
            let groupKey = "METRO_\(indice)"
            for lineCoords in feature.geometry.lineCoordinates {
                let segCoords = lineCoords.compactMap { pt -> CLLocationCoordinate2D? in
                    guard pt.count >= 2 else { return nil }
                    return CLLocationCoordinate2D(latitude: pt[1], longitude: pt[0])
                }
                if segCoords.count >= 2 {
                    rawSegmentsByLine[groupKey, default: []].append(segCoords)
                }
            }
        }

        buildLineGraphs(from: rawSegmentsByLine)
    }

    private nonisolated func buildLineGraphs(from rawSegmentsByLine: [String: [[CLLocationCoordinate2D]]]) {
        let entries = Array(rawSegmentsByLine)
        guard !entries.isEmpty else { return }

        let builtGraphs = Array<(groupKey: String, lineType: String, lineName: String, graph: LineGraph)?>(
            unsafeUninitializedCapacity: entries.count
        ) { buffer, initializedCount in
            DispatchQueue.concurrentPerform(iterations: entries.count) { idx in
                let (groupKey, segments) = entries[idx]
                let built = self.buildSingleLineGraph(groupKey: groupKey, segments: segments)
                buffer.initializeElement(at: idx, to: built)
            }
            initializedCount = entries.count
        }

        for item in builtGraphs.compactMap({ $0 }) {
            lineGraphs[item.groupKey] = item.graph
            registerAliases(groupKey: item.groupKey, lineType: item.lineType, lineName: item.lineName)
        }
    }

    private nonisolated func buildSingleLineGraph(
        groupKey: String,
        segments: [[CLLocationCoordinate2D]]
    ) -> (groupKey: String, lineType: String, lineName: String, graph: LineGraph) {
        let components = groupKey.components(separatedBy: "_")
        let lineTypeStr = components[0]
        let lineName = components.count > 1 ? components[1...].joined(separator: "_") : ""

        let transportType: TransportType
        switch lineTypeStr {
        case "METRO": transportType = .metro
        case "RER": transportType = .rer
        case "TRAIN": transportType = .transilien
        case "TRAM": transportType = .tram
        default: transportType = .metro
        }

        var nodes: [CLLocationCoordinate2D] = []
        let nodeEpsilonDegrees = 0.001 // ~70-100m pour fusionner les aiguillages et stations
        var spatialGrid: [Int64: [Int]] = [:]
        spatialGrid.reserveCapacity(segments.count * 2)

        func cellKey(latCell: Int32, lonCell: Int32) -> Int64 {
            (Int64(latCell) << 32) ^ Int64(UInt32(bitPattern: lonCell))
        }

        func getOrCreateNode(for coord: CLLocationCoordinate2D) -> Int {
            let latCell = Int32(floor(coord.latitude / nodeEpsilonDegrees))
            let lonCell = Int32(floor(coord.longitude / nodeEpsilonDegrees))

            for dLatCell: Int32 in -1...1 {
                for dLonCell: Int32 in -1...1 {
                    let key = cellKey(latCell: latCell + dLatCell, lonCell: lonCell + dLonCell)
                    if let bucket = spatialGrid[key] {
                        for idx in bucket {
                            let node = nodes[idx]
                            if abs(node.longitude - coord.longitude) < nodeEpsilonDegrees &&
                               abs(node.latitude - coord.latitude) < nodeEpsilonDegrees {
                                return idx
                            }
                        }
                    }
                }
            }

            let newIdx = nodes.count
            nodes.append(coord)
            let ownKey = cellKey(latCell: latCell, lonCell: lonCell)
            spatialGrid[ownKey, default: []].append(newIdx)
            return newIdx
        }

        var trackSegments: [TrackSegment] = []
        trackSegments.reserveCapacity(segments.count)
        var adjacency: [Int: [(neighborNode: Int, segmentIndex: Int, isReversed: Bool, cost: Double)]] = [:]

        for segCoords in segments {
            guard let first = segCoords.first, let last = segCoords.last else { continue }
            let startNode = getOrCreateNode(for: first)
            let endNode = getOrCreateNode(for: last)

            var cost: Double = 0
            for i in 0..<(segCoords.count - 1) {
                cost += distanceMeters(from: segCoords[i], to: segCoords[i+1])
            }
            if cost <= 0 { cost = 1.0 }

            let segIndex = trackSegments.count
            trackSegments.append(TrackSegment(
                coordinates: segCoords,
                startNode: startNode,
                endNode: endNode,
                cost: cost
            ))

            adjacency[startNode, default: []].append((endNode, segIndex, false, cost))
            adjacency[endNode, default: []].append((startNode, segIndex, true, cost))
        }

        let graph = LineGraph(
            lineKey: groupKey,
            lineName: lineName,
            type: transportType,
            nodes: nodes,
            segments: trackSegments,
            adjacency: adjacency
        )
        return (groupKey, lineTypeStr, lineName, graph)
    }

    private nonisolated func registerAliases(groupKey: String, lineType: String, lineName: String) {
        let nameUpper = lineName.uppercased()

        // Alias direct avec type
        aliasToKey[groupKey.uppercased()] = groupKey
        aliasToKey["\(lineType) \(nameUpper)"] = groupKey

        switch lineType {
        case "TRAIN":
            aliasToKey[nameUpper] = groupKey
            aliasToKey["TRAIN_\(nameUpper)"] = groupKey
            aliasToKey["TRAIN \(nameUpper)"] = groupKey
            aliasToKey["TRANSILIEN_\(nameUpper)"] = groupKey
            aliasToKey["TRANSILIEN \(nameUpper)"] = groupKey
            aliasToKey["LIGNE \(nameUpper)"] = groupKey
        case "RER":
            aliasToKey[nameUpper] = groupKey
            aliasToKey["RER_\(nameUpper)"] = groupKey
            aliasToKey["RER \(nameUpper)"] = groupKey
            aliasToKey["RER\(nameUpper)"] = groupKey
        case "METRO":
            aliasToKey[nameUpper] = groupKey
            aliasToKey["M\(nameUpper)"] = groupKey
            aliasToKey["METRO_\(nameUpper)"] = groupKey
            aliasToKey["METRO \(nameUpper)"] = groupKey
        case "TRAM":
            let cleanTram = nameUpper.hasPrefix("T") ? String(nameUpper.dropFirst()) : nameUpper
            aliasToKey["T\(cleanTram)"] = groupKey
            aliasToKey["TRAM_\(cleanTram)"] = groupKey
            aliasToKey["TRAM \(cleanTram)"] = groupKey
            aliasToKey["TRAMWAY \(cleanTram)"] = groupKey
        default:
            aliasToKey[nameUpper] = groupKey
        }
    }

    // MARK: - Résolution de la clé de ligne

    nonisolated func resolveLineKey(
        lineCode: String,
        commercialMode: String? = nil,
        physicalMode: String? = nil
    ) -> String? {
        let clean = lineCode.uppercased()
            .replacingOccurrences(of: "LIGNE", with: "")
            .replacingOccurrences(of: "LINE", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let mode = (commercialMode ?? physicalMode ?? "")
            .folding(options: .diacriticInsensitive, locale: nil)
            .lowercased()

        if mode.contains("tram") {
            let tramCode = clean.hasPrefix("T") ? String(clean.dropFirst()) : clean
            if let key = aliasToKey["T\(tramCode)"] ?? aliasToKey["TRAM_\(tramCode)"] {
                return key
            }
        }

        if mode.contains("train") || mode.contains("transilien") {
            if let key = aliasToKey["TRAIN_\(clean)"] ?? aliasToKey[clean] {
                return key
            }
        }

        if mode.contains("rer") {
            if let key = aliasToKey["RER_\(clean)"] ?? aliasToKey[clean] {
                return key
            }
        }

        if mode.contains("metro") || mode.contains("subway") {
            if let key = aliasToKey["METRO_\(clean)"] ?? aliasToKey[clean] {
                return key
            }
        }

        // Vérification par alias direct
        if let key = aliasToKey[clean] {
            return key
        }

        // Essais avec préfixes courants
        if let key = aliasToKey["TRAIN_\(clean)"] ??
                     aliasToKey["RER_\(clean)"] ??
                     aliasToKey["METRO_\(clean)"] ??
                     aliasToKey["TRAM_\(clean)"] {
            return key
        }

        return nil
    }

    // MARK: - Recherche de Tracé Précis

    private nonisolated struct SegmentProjection {
        let segmentIndex: Int
        let pointIndex: Int
        let t: Double
        let coordinate: CLLocationCoordinate2D
        let distanceFromQuery: Double
    }

    nonisolated func getPreciseCoordinates(
        forLine lineCode: String,
        commercialMode: String? = nil,
        physicalMode: String? = nil,
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D,
        intermediates: [CLLocationCoordinate2D] = []
    ) -> [CLLocationCoordinate2D]? {
        loadGraphsIfNeeded()

        guard let lineKey = resolveLineKey(
            lineCode: lineCode,
            commercialMode: commercialMode,
            physicalMode: physicalMode
        ), let graph = lineGraphs[lineKey] else {
            return nil
        }

        // 1. Essayer le chemin direct par projection exacte sur les segments de la carte
        let cachedDirect = findPath(in: graph, from: from, to: to)
        if let direct = cachedDirect {
            let intermediatesMatch = intermediates.allSatisfy { mid in
                direct.contains { distanceMeters(from: $0, to: mid) <= 650 }
            }
            if intermediates.isEmpty || intermediatesMatch {
                return MapDataService.smoothCoordinates(direct, passes: 3, maxCornerOffsetMeters: 28.0)
            }
        }

        // 2. Si des arrêts intermédiaires imposent une branche précise, découper étape par étape
        if !intermediates.isEmpty {
            var waypoints = [from]
            waypoints.append(contentsOf: intermediates)
            waypoints.append(to)

            var stitched: [CLLocationCoordinate2D] = []
            var allSucceeded = true

            for i in 0..<(waypoints.count - 1) {
                if let leg = findPath(in: graph, from: waypoints[i], to: waypoints[i + 1]) {
                    if stitched.isEmpty {
                        stitched.append(contentsOf: leg)
                    } else {
                        for pt in leg {
                            if let last = stitched.last, distanceMeters(from: last, to: pt) < 5 {
                                continue
                            }
                            stitched.append(pt)
                        }
                    }
                } else {
                    allSucceeded = false
                    break
                }
            }

            if allSucceeded && stitched.count >= 2 {
                return MapDataService.smoothCoordinates(stitched, passes: 3, maxCornerOffsetMeters: 28.0)
            }
        }

        // 3. Dernier recours sur le chemin direct si le découpage par étapes a échoué
        if let direct = cachedDirect {
            return MapDataService.smoothCoordinates(direct, passes: 3, maxCornerOffsetMeters: 28.0)
        }
        return nil
    }

    private nonisolated func projectOntoGraph(coord: CLLocationCoordinate2D, in graph: LineGraph) -> SegmentProjection? {
        let cosLat = max(0.01, cos(coord.latitude * .pi / 180.0))
        let metersPerLat = 111_319.5
        let metersPerLon = 111_319.5 * cosLat

        var best: SegmentProjection?
        for (segIdx, seg) in graph.segments.enumerated() {
            let coords = seg.coordinates
            guard coords.count >= 2 else { continue }
            for i in 0..<(coords.count - 1) {
                let a = coords[i]
                let b = coords[i + 1]
                let ax = (a.longitude - coord.longitude) * metersPerLon
                let ay = (a.latitude - coord.latitude) * metersPerLat
                let bx = (b.longitude - coord.longitude) * metersPerLon
                let by = (b.latitude - coord.latitude) * metersPerLat

                let dx = bx - ax
                let dy = by - ay
                let lenSq = dx * dx + dy * dy
                let t: Double
                if lenSq < 1e-6 {
                    t = 0
                } else {
                    t = max(0.0, min(1.0, -(ax * dx + ay * dy) / lenSq))
                }
                let px = ax + t * dx
                let py = ay + t * dy
                let dist = hypot(px, py)
                if best == nil || dist < best!.distanceFromQuery {
                    let projCoord = CLLocationCoordinate2D(
                        latitude: a.latitude + t * (b.latitude - a.latitude),
                        longitude: a.longitude + t * (b.longitude - a.longitude)
                    )
                    best = SegmentProjection(
                        segmentIndex: segIdx,
                        pointIndex: i,
                        t: t,
                        coordinate: projCoord,
                        distanceFromQuery: dist
                    )
                }
            }
        }
        return best
    }

    private nonisolated func sliceSegment(
        _ coords: [CLLocationCoordinate2D],
        fromIdx: Int,
        fromT: Double,
        fromCoord: CLLocationCoordinate2D,
        toIdx: Int,
        toT: Double,
        toCoord: CLLocationCoordinate2D
    ) -> [CLLocationCoordinate2D] {
        let isForward = (fromIdx < toIdx) || (fromIdx == toIdx && fromT <= toT)
        var result: [CLLocationCoordinate2D] = [fromCoord]
        if isForward {
            if fromIdx < toIdx {
                for idx in (fromIdx + 1)...toIdx {
                    let pt = coords[idx]
                    if let last = result.last, distanceMeters(from: last, to: pt) >= 2 {
                        result.append(pt)
                    }
                }
            }
        } else {
            if fromIdx > toIdx {
                for idx in stride(from: fromIdx, through: toIdx + 1, by: -1) {
                    let pt = coords[idx]
                    if let last = result.last, distanceMeters(from: last, to: pt) >= 2 {
                        result.append(pt)
                    }
                }
            }
        }
        if let last = result.last, distanceMeters(from: last, to: toCoord) >= 2 {
            result.append(toCoord)
        } else if result.count == 1 {
            result.append(toCoord)
        }
        return result
    }

    private nonisolated func distanceAlongSegment(
        _ coords: [CLLocationCoordinate2D],
        fromIdx: Int,
        fromCoord: CLLocationCoordinate2D,
        toEnd: Bool
    ) -> Double {
        var total = 0.0
        if toEnd {
            var prev = fromCoord
            for idx in (fromIdx + 1)..<coords.count {
                total += distanceMeters(from: prev, to: coords[idx])
                prev = coords[idx]
            }
        } else {
            var prev = fromCoord
            for idx in stride(from: fromIdx, through: 0, by: -1) {
                total += distanceMeters(from: prev, to: coords[idx])
                prev = coords[idx]
            }
        }
        return total
    }

    private nonisolated func findPath(
        in graph: LineGraph,
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D
    ) -> [CLLocationCoordinate2D]? {
        guard !graph.segments.isEmpty else { return nil }
        guard let startProj = projectOntoGraph(coord: from, in: graph),
              let endProj = projectOntoGraph(coord: to, in: graph) else {
            return nil
        }

        // Cas 1 : Départ et arrivée sur le même segment -> découpe exacte sans détour ni retour en arrière
        if startProj.segmentIndex == endProj.segmentIndex {
            let coords = graph.segments[startProj.segmentIndex].coordinates
            return sliceSegment(
                coords,
                fromIdx: startProj.pointIndex,
                fromT: startProj.t,
                fromCoord: startProj.coordinate,
                toIdx: endProj.pointIndex,
                toT: endProj.t,
                toCoord: endProj.coordinate
            )
        }

        // Cas 2 : Segments différents -> Dijkstra pondéré depuis les deux extrémités du segment de départ
        let startSeg = graph.segments[startProj.segmentIndex]
        let endSeg = graph.segments[endProj.segmentIndex]

        let distToStartSegStart = distanceAlongSegment(startSeg.coordinates, fromIdx: startProj.pointIndex, fromCoord: startProj.coordinate, toEnd: false)
        let distToStartSegEnd = distanceAlongSegment(startSeg.coordinates, fromIdx: startProj.pointIndex, fromCoord: startProj.coordinate, toEnd: true)

        var distances: [Int: Double] = [:]
        var previous: [Int: (prevNode: Int, segmentIndex: Int, isReversed: Bool)] = [:]
        var originExitToEnd: [Int: Bool] = [:]
        var pq = PriorityQueue<(node: Int, cost: Double)>(sort: { $0.cost < $1.cost })

        distances[startSeg.startNode] = distToStartSegStart
        originExitToEnd[startSeg.startNode] = false
        pq.push((node: startSeg.startNode, cost: distToStartSegStart))

        if distToStartSegEnd < (distances[startSeg.endNode] ?? .infinity) {
            distances[startSeg.endNode] = distToStartSegEnd
            originExitToEnd[startSeg.endNode] = true
            pq.push((node: startSeg.endNode, cost: distToStartSegEnd))
        }

        while let current = pq.pop() {
            if current.cost > (distances[current.node] ?? .infinity) {
                continue
            }
            guard let edges = graph.adjacency[current.node] else { continue }
            for edge in edges {
                let newCost = current.cost + edge.cost
                if newCost < (distances[edge.neighborNode] ?? .infinity) {
                    distances[edge.neighborNode] = newCost
                    previous[edge.neighborNode] = (current.node, edge.segmentIndex, edge.isReversed)
                    pq.push((node: edge.neighborNode, cost: newCost))
                }
            }
        }

        let distFromEndSegStart = distanceAlongSegment(endSeg.coordinates, fromIdx: endProj.pointIndex, fromCoord: endProj.coordinate, toEnd: false)
        let distFromEndSegEnd = distanceAlongSegment(endSeg.coordinates, fromIdx: endProj.pointIndex, fromCoord: endProj.coordinate, toEnd: true)

        let totalViaEndStart = (distances[endSeg.startNode] ?? .infinity) + distFromEndSegStart
        let totalViaEndEnd = (distances[endSeg.endNode] ?? .infinity) + distFromEndSegEnd

        let chosenEndNode: Int
        let enterEndFromEndNode: Bool
        if totalViaEndStart <= totalViaEndEnd {
            guard totalViaEndStart.isFinite else { return nil }
            chosenEndNode = endSeg.startNode
            enterEndFromEndNode = false
        } else {
            guard totalViaEndEnd.isFinite else { return nil }
            chosenEndNode = endSeg.endNode
            enterEndFromEndNode = true
        }

        // Reconstruire les segments intermédiaires jusqu'au nœud de départ choisi
        var segmentsInOrder: [(segmentIndex: Int, isReversed: Bool)] = []
        var curr = chosenEndNode
        while let step = previous[curr] {
            segmentsInOrder.append((step.segmentIndex, step.isReversed))
            curr = step.prevNode
        }
        segmentsInOrder.reverse()

        let exitStartToEnd = originExitToEnd[curr] ?? true

        // 1. Tranche du segment de départ (projStart -> nœud de sortie)
        var result = sliceSegment(
            startSeg.coordinates,
            fromIdx: startProj.pointIndex,
            fromT: startProj.t,
            fromCoord: startProj.coordinate,
            toIdx: exitStartToEnd ? (startSeg.coordinates.count - 2) : 0,
            toT: exitStartToEnd ? 1.0 : 0.0,
            toCoord: exitStartToEnd ? startSeg.coordinates.last! : startSeg.coordinates.first!
        )

        // 2. Segments intermédiaires complets
        for step in segmentsInOrder {
            let seg = graph.segments[step.segmentIndex]
            let coords = step.isReversed ? seg.coordinates.reversed() : seg.coordinates
            for pt in coords {
                if let last = result.last, distanceMeters(from: last, to: pt) < 2 {
                    continue
                }
                result.append(pt)
            }
        }

        // 3. Tranche du segment d'arrivée (nœud d'entrée -> projEnd)
        let endSlice = sliceSegment(
            endSeg.coordinates,
            fromIdx: enterEndFromEndNode ? (endSeg.coordinates.count - 2) : 0,
            fromT: enterEndFromEndNode ? 1.0 : 0.0,
            fromCoord: enterEndFromEndNode ? endSeg.coordinates.last! : endSeg.coordinates.first!,
            toIdx: endProj.pointIndex,
            toT: endProj.t,
            toCoord: endProj.coordinate
        )
        for pt in endSlice {
            if let last = result.last, distanceMeters(from: last, to: pt) < 2 {
                continue
            }
            result.append(pt)
        }

        return result
    }

    private nonisolated func findClosestNodeIndex(to target: CLLocationCoordinate2D, in nodes: [CLLocationCoordinate2D]) -> Int {
        var bestIndex = 0
        var bestDist = Double.infinity

        for (idx, node) in nodes.enumerated() {
            let d = distanceMeters(from: target, to: node)
            if d < bestDist {
                bestDist = d
                bestIndex = idx
            }
        }
        return bestIndex
    }

    private nonisolated func distanceMeters(from c1: CLLocationCoordinate2D, to c2: CLLocationCoordinate2D) -> Double {
        let latMid = (c1.latitude + c2.latitude) * 0.5 * .pi / 180.0
        let dLon = (c2.longitude - c1.longitude) * cos(latMid) * 111319.5
        let dLat = (c2.latitude - c1.latitude) * 111319.5
        return sqrt(dLon * dLon + dLat * dLat)
    }

    // MARK: - Détection de géométrie aberrante

    nonisolated func orderedWaypoints(
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D,
        intermediates: [CLLocationCoordinate2D]
    ) -> [CLLocationCoordinate2D] {
        var raw = [from]
        raw.append(contentsOf: intermediates)
        raw.append(to)

        var deduplicated: [CLLocationCoordinate2D] = []
        deduplicated.reserveCapacity(raw.count)
        for pt in raw {
            if let last = deduplicated.last, distanceMeters(from: last, to: pt) < 5.0 {
                continue
            }
            deduplicated.append(pt)
        }
        return deduplicated
    }

    nonisolated func isGeometryAberrant(
        _ coordinates: [CLLocationCoordinate2D],
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D,
        intermediates: [CLLocationCoordinate2D]
    ) -> Bool {
        guard coordinates.count >= 2 else { return false }

        let waypoints = orderedWaypoints(from: from, to: to, intermediates: intermediates)
        guard waypoints.count >= 2 else { return false }

        var polylineLength: Double = 0
        for i in 0..<(coordinates.count - 1) {
            polylineLength += distanceMeters(from: coordinates[i], to: coordinates[i + 1])
        }

        var stopsLength: Double = 0
        var maxInterStopDist: Double = 500.0
        for i in 0..<(waypoints.count - 1) {
            let d = distanceMeters(from: waypoints[i], to: waypoints[i + 1])
            stopsLength += d
            if d > maxInterStopDist {
                maxInterStopDist = d
            }
        }

        if stopsLength > 200.0 && polylineLength > max(stopsLength * 2.2, stopsLength + 1500.0) {
            return true
        }

        let offCorridorLimit = max(1800.0, maxInterStopDist * 1.25)
        for pt in coordinates {
            var minDist = Double.infinity
            for wp in waypoints {
                let d = distanceMeters(from: pt, to: wp)
                if d < minDist {
                    minDist = d
                }
            }
            if minDist > offCorridorLimit {
                return true
            }
        }

        return false
    }

    // MARK: - Enrichissement de Voyage (Itinéraire)

    nonisolated func preloadAsync() {
        Task.detached(priority: .utility) {
            self.loadGraphsIfNeeded()
        }
    }

    nonisolated func enrichJourneysParallel(_ journeys: [Journey]) -> [Journey] {
        guard journeys.count > 1 else {
            return journeys.map { enrichJourney($0) }
        }
        loadGraphsIfNeeded()
        return Array<Journey>(unsafeUninitializedCapacity: journeys.count) { buffer, initializedCount in
            DispatchQueue.concurrentPerform(iterations: journeys.count) { idx in
                buffer.initializeElement(at: idx, to: self.enrichJourney(journeys[idx]))
            }
            initializedCount = journeys.count
        }
    }

    nonisolated func enrichJourney(_ journey: Journey) -> Journey {
        guard let sections = journey.sections, !sections.isEmpty else { return journey }

        var enrichedSections: [ItinerarySection] = []
        var didEnrich = false

        for section in sections {
            guard section.type == "public_transport",
                  let display = section.display_informations,
                  let fromCoord = section.from?.coordinate,
                  let toCoord = section.to?.coordinate else {
                enrichedSections.append(section)
                continue
            }

            let lineCode = display.code ?? display.label ?? ""
            let intermediates = section.stop_date_times?.compactMap { $0.stop_point.coordinate } ?? []
            let existingCoords: [CLLocationCoordinate2D] = (section.geojson?.coordinates ?? []).compactMap { pt in
                guard pt.count >= 2 else { return nil }
                return CLLocationCoordinate2D(latitude: pt[1], longitude: pt[0])
            }
            let existingCoordsCount = existingCoords.count
            let isAberrant = isGeometryAberrant(
                existingCoords,
                from: fromCoord,
                to: toCoord,
                intermediates: intermediates
            )

            // Vérifier si cette ligne ferrée est connue dans traces-du-reseau-ferre-idf
            if let trackCoords = getPreciseCoordinates(
                forLine: lineCode,
                commercialMode: display.commercial_mode,
                physicalMode: display.physical_mode,
                from: fromCoord,
                to: toCoord,
                intermediates: intermediates
            ), !isGeometryAberrant(trackCoords, from: fromCoord, to: toCoord, intermediates: intermediates) {
                // Enrichir si:
                // 1. Le tracé reçu de l'API est aberrant (boucle/détour hors corridor)
                // 2. Coordonnées actuelles <= 2 (ex: ligne R, N, J où Navitia ne donne que départ et arrivée)
                // 3. Ou coordonnées actuelles <= arrêts + 2 (segments droits entre gares)
                // 4. Ou le tracé ferré officiel possède une résolution nettement supérieure
                let shouldReplace = isAberrant ||
                                    existingCoordsCount <= max(2, intermediates.count + 2) ||
                                    trackCoords.count > (existingCoordsCount * 2)

                if shouldReplace && trackCoords.count >= 2 {
                    let coordArrays = trackCoords.map { [$0.longitude, $0.latitude] }
                    let enrichedGeoJSON = GeoJSON(type: "LineString", coordinates: coordArrays)
                    var updatedSection = section
                    updatedSection.geojson = enrichedGeoJSON
                    enrichedSections.append(updatedSection)
                    didEnrich = true
                    if isAberrant {
                        print("⚠️ [TransitTraceService] Tracé aberrant remplacé pour \(lineCode) (\(existingCoordsCount) pts -> \(trackCoords.count) pts)")
                    } else {
                        print("🚆 [TransitTraceService] Section \(lineCode) enrichie avec \(trackCoords.count) points de tracé précis (auparavant: \(existingCoordsCount))")
                    }
                    continue
                }
            } else if isAberrant {
                let fallbackWaypoints = orderedWaypoints(
                    from: fromCoord,
                    to: toCoord,
                    intermediates: intermediates
                )
                if fallbackWaypoints.count >= 2 {
                    let coordArrays = fallbackWaypoints.map { [$0.longitude, $0.latitude] }
                    var updatedSection = section
                    updatedSection.geojson = GeoJSON(type: "LineString", coordinates: coordArrays)
                    enrichedSections.append(updatedSection)
                    didEnrich = true
                    print("⚠️ [TransitTraceService] Tracé aberrant remplacé par les arrêts ordonnés pour \(lineCode) (\(existingCoordsCount) pts -> \(fallbackWaypoints.count) pts)")
                    continue
                }
            }

            enrichedSections.append(section)
        }

        if didEnrich {
            var updatedJourney = journey
            updatedJourney.sections = enrichedSections
            return updatedJourney
        }

        return journey
    }

    // Helper pour un segment de transport public individuel
    nonisolated func getPreciseCoordinates(for section: ItinerarySection) -> [CLLocationCoordinate2D]? {
        guard section.type == "public_transport",
              let display = section.display_informations,
              let fromCoord = section.from?.coordinate,
              let toCoord = section.to?.coordinate else {
            return nil
        }

        let lineCode = display.code ?? display.label ?? ""
        let intermediates = section.stop_date_times?.compactMap { $0.stop_point.coordinate } ?? []

        return getPreciseCoordinates(
            forLine: lineCode,
            commercialMode: display.commercial_mode,
            physicalMode: display.physical_mode,
            from: fromCoord,
            to: toCoord,
            intermediates: intermediates
        )
    }

    // MARK: - File de priorité pour Dijkstra

    private nonisolated struct PriorityQueue<T> {
        private var elements: [T] = []
        private let areInIncreasingOrder: (T, T) -> Bool

        init(sort: @escaping (T, T) -> Bool) {
            self.areInIncreasingOrder = sort
        }

        var isEmpty: Bool { elements.isEmpty }

        mutating func push(_ element: T) {
            elements.append(element)
            siftUp(elements.count - 1)
        }

        mutating func pop() -> T? {
            guard !elements.isEmpty else { return nil }
            if elements.count == 1 { return elements.removeLast() }
            let first = elements[0]
            elements[0] = elements.removeLast()
            siftDown(0)
            return first
        }

        private mutating func siftUp(_ index: Int) {
            var child = index
            var parent = (child - 1) / 2
            while child > 0 && areInIncreasingOrder(elements[child], elements[parent]) {
                elements.swapAt(child, parent)
                child = parent
                parent = (child - 1) / 2
            }
        }

        private mutating func siftDown(_ index: Int) {
            var parent = index
            while true {
                let left = 2 * parent + 1
                let right = left + 1
                var candidate = parent

                if left < elements.count && areInIncreasingOrder(elements[left], elements[candidate]) {
                    candidate = left
                }
                if right < elements.count && areInIncreasingOrder(elements[right], elements[candidate]) {
                    candidate = right
                }
                if candidate == parent { return }
                elements.swapAt(parent, candidate)
                parent = candidate
            }
        }
    }
}
