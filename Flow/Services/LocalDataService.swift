import Foundation
import SwiftUI

// MARK: - Models for linesstops.json

/// Represents either a list of stations or a list of branches in directional fields.
/// Some lines (RER C, D, E) use branch objects {id, stations} in fields like `sud` or `est`.
nonisolated enum StationsOrBranches: Codable, Sendable {
    case stations([LocalStation])
    case branches([LocalBranch])
    
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        // Try branches first (more specific type)
        if let branches = try? container.decode([LocalBranch].self) {
            // Check if this is actually branches (has `id` + `stations` keys)
            // vs stations. If decoding as branches succeeded but they might
            // actually be stations, check if they have station-like fields.
            if branches.isEmpty {
                self = .branches(branches)
                return
            }
            self = .branches(branches)
            return
        }
        // Fall back to stations
        if let stations = try? container.decode([LocalStation].self) {
            self = .stations(stations)
            return
        }
        self = .stations([])
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .stations(let s): try container.encode(s)
        case .branches(let b): try container.encode(b)
        }
    }
    
    var allStations: [LocalStation] {
        switch self {
        case .stations(let s): return s
        case .branches(let b): return b.flatMap { $0.stations }
        }
    }
}

nonisolated struct LocalLineData: Codable, Sendable {
    let id: String
    let type: String
    let couleur: String
    let structure: String
    let stations: [LocalStation]?
    
    // For branched/complex lines
    let tronc_commun: [LocalStation]?
    let tronc_central: [LocalStation]?
    let stations_tronc: [LocalStation]?
    let branches: [LocalBranch]?
    
    // Directional fields — can be stations OR branches
    let ouest: StationsOrBranches?
    let est: StationsOrBranches?
    let nord: StationsOrBranches?
    let sud: StationsOrBranches?
    let nord_ouest: StationsOrBranches?
    let sud_ouest: StationsOrBranches?
    let nord_est: StationsOrBranches?
    let sud_est: StationsOrBranches?
    
    // Named branch groups (RER A, B)
    let branches_ouest: [LocalBranch]?
    let branches_est: [LocalBranch]?
    let branches_nord: [LocalBranch]?
    let branches_sud: [LocalBranch]?
    
    /// Flat list of all stations for simple uses
    var allStations: [LocalStation] {
        if hasJunctionBranches {
            return schematicLayout.nodes.map(\.station)
        }
        let sections = schematicSections
        var result = sections.leadIn
        for branch in sections.topBranches {
            result.append(contentsOf: branch.stations)
        }
        result.append(contentsOf: sections.trunk)
        for branch in sections.branches {
            result.append(contentsOf: branch.stations)
        }
        result.append(contentsOf: sections.leadOut)
        return result
    }
    
    /// Structured data for the schematic view
    struct SchematicSections {
        var topBranches: [SchematicBranch] = [] // Branches that merge into the trunk (e.g. CDG/Mitry on RER B)
        var leadIn: [LocalStation] = []   // Stations before the trunk (e.g. nord/ouest)
        var trunk: [LocalStation] = []     // Main trunk (tronc_commun / tronc_central)
        var branches: [SchematicBranch] = [] // Branches after the trunk
        var leadOut: [LocalStation] = []   // Stations after branches (rarely used)
    }
    
    struct SchematicBranch {
        let name: String
        let stations: [LocalStation]
    }
    
    struct SchematicNode: Identifiable {
        let id: String
        let station: LocalStation
        let col: Int
        let row: Int
        let isTerminus: Bool
        let isJunction: Bool
    }
    
    struct SchematicEdge {
        let fromIndex: Int
        let toIndex: Int
        let isDashed: Bool
    }
    
    struct SchematicLayout {
        let nodes: [SchematicNode]
        let edges: [SchematicEdge]
        let rowCount: Int
        let colCount: Int
    }
    
    var hasJunctionBranches: Bool {
        (branches ?? []).contains { $0.junction != nil }
    }
    
    var schematicLayout: SchematicLayout {
        struct RawNode {
            let station: LocalStation
            var col: Int
            var row: Int
        }
        
        var rawNodes: [RawNode] = []
        var edges: [SchematicEdge] = []
        
        if hasJunctionBranches {
            let mainStations = tronc_central ?? tronc_commun ?? stations ?? []
            var stationPos: [String: (index: Int, col: Int, row: Int)] = [:]
            
            for (idx, station) in mainStations.enumerated() {
                let nodeIdx = rawNodes.count
                rawNodes.append(RawNode(station: station, col: idx, row: 0))
                stationPos[station.nom] = (nodeIdx, idx, 0)
                if idx > 0 {
                    let prevStation = mainStations[idx - 1]
                    edges.append(SchematicEdge(
                        fromIndex: nodeIdx - 1,
                        toIndex: nodeIdx,
                        isDashed: prevStation.isUnderConstruction || station.isUnderConstruction
                    ))
                }
            }
            
            let allBranches = branches ?? []
            var placed = Array(repeating: false, count: allBranches.count)
            
            for _ in 0..<allBranches.count {
                var madeProgress = false
                for (bIdx, branch) in allBranches.enumerated() where !placed[bIdx] {
                    guard let junctionName = branch.junction,
                          let jPos = stationPos[junctionName] else {
                        continue
                    }
                    
                    placed[bIdx] = true
                    madeProgress = true
                    
                    let count = branch.stations.count
                    guard count > 0 else { continue }
                    
                    let targetRow = branch.row ?? (jPos.row + 1)
                    let isMerge = (branch.direction ?? "fork") == "merge"
                    let startCol = isMerge ? (jPos.col - count) : (jPos.col + 1)
                    let firstNodeIdx = rawNodes.count
                    
                    for (sIdx, station) in branch.stations.enumerated() {
                        let col = startCol + sIdx
                        let nodeIdx = rawNodes.count
                        rawNodes.append(RawNode(station: station, col: col, row: targetRow))
                        if stationPos[station.nom] == nil {
                            stationPos[station.nom] = (nodeIdx, col, targetRow)
                        }
                        if sIdx > 0 {
                            let prevStation = branch.stations[sIdx - 1]
                            edges.append(SchematicEdge(
                                fromIndex: nodeIdx - 1,
                                toIndex: nodeIdx,
                                isDashed: prevStation.isUnderConstruction || station.isUnderConstruction
                            ))
                        }
                    }
                    
                    let junctionStation = rawNodes[jPos.index].station
                    if isMerge {
                        let lastBranchIdx = firstNodeIdx + count - 1
                        let lastStation = branch.stations[count - 1]
                        edges.append(SchematicEdge(
                            fromIndex: lastBranchIdx,
                            toIndex: jPos.index,
                            isDashed: lastStation.isUnderConstruction || junctionStation.isUnderConstruction
                        ))
                    } else {
                        let firstStation = branch.stations[0]
                        edges.append(SchematicEdge(
                            fromIndex: jPos.index,
                            toIndex: firstNodeIdx,
                            isDashed: junctionStation.isUnderConstruction || firstStation.isUnderConstruction
                        ))
                    }
                }
                if !madeProgress { break }
            }
            
            if let minCol = rawNodes.map(\.col).min(), minCol < 0 {
                let shift = -minCol
                for idx in rawNodes.indices {
                    rawNodes[idx].col += shift
                }
            }
        } else {
            let sections = schematicSections
            let leftOffset = sections.topBranches.map(\.stations.count).max() ?? 0
            
            var central: [LocalStation] = []
            central.append(contentsOf: sections.leadIn)
            central.append(contentsOf: sections.trunk)
            if sections.branches.isEmpty {
                central.append(contentsOf: sections.leadOut)
            }
            
            var centralFirstIdx: Int?
            var centralLastIdx: Int?
            
            for (idx, station) in central.enumerated() {
                let nodeIdx = rawNodes.count
                rawNodes.append(RawNode(station: station, col: leftOffset + idx, row: 0))
                if idx == 0 { centralFirstIdx = nodeIdx }
                centralLastIdx = nodeIdx
                if idx > 0 {
                    let prevStation = central[idx - 1]
                    edges.append(SchematicEdge(
                        fromIndex: nodeIdx - 1,
                        toIndex: nodeIdx,
                        isDashed: prevStation.isUnderConstruction || station.isUnderConstruction
                    ))
                }
            }
            
            for (bIdx, branch) in sections.topBranches.enumerated() {
                let count = branch.stations.count
                guard count > 0 else { continue }
                let startCol = leftOffset - count
                let firstNodeIdx = rawNodes.count
                
                for (sIdx, station) in branch.stations.enumerated() {
                    let nodeIdx = rawNodes.count
                    rawNodes.append(RawNode(station: station, col: startCol + sIdx, row: bIdx))
                    if sIdx > 0 {
                        let prevStation = branch.stations[sIdx - 1]
                        edges.append(SchematicEdge(
                            fromIndex: nodeIdx - 1,
                            toIndex: nodeIdx,
                            isDashed: prevStation.isUnderConstruction || station.isUnderConstruction
                        ))
                    }
                }
                
                if let targetIdx = centralFirstIdx {
                    let lastIdx = firstNodeIdx + count - 1
                    let lastStation = branch.stations[count - 1]
                    let targetStation = rawNodes[targetIdx].station
                    edges.append(SchematicEdge(
                        fromIndex: lastIdx,
                        toIndex: targetIdx,
                        isDashed: lastStation.isUnderConstruction || targetStation.isUnderConstruction
                    ))
                }
            }
            
            let centralEndCol = central.isEmpty ? (leftOffset - 1) : (leftOffset + central.count - 1)
            for (bIdx, branch) in sections.branches.enumerated() {
                let count = branch.stations.count
                guard count > 0 else { continue }
                let firstNodeIdx = rawNodes.count
                
                for (sIdx, station) in branch.stations.enumerated() {
                    let nodeIdx = rawNodes.count
                    rawNodes.append(RawNode(station: station, col: centralEndCol + 1 + sIdx, row: bIdx))
                    if sIdx > 0 {
                        let prevStation = branch.stations[sIdx - 1]
                        edges.append(SchematicEdge(
                            fromIndex: nodeIdx - 1,
                            toIndex: nodeIdx,
                            isDashed: prevStation.isUnderConstruction || station.isUnderConstruction
                        ))
                    }
                }
                
                if let sourceIdx = centralLastIdx {
                    let sourceStation = rawNodes[sourceIdx].station
                    let firstStation = branch.stations[0]
                    edges.append(SchematicEdge(
                        fromIndex: sourceIdx,
                        toIndex: firstNodeIdx,
                        isDashed: sourceStation.isUnderConstruction || firstStation.isUnderConstruction
                    ))
                }
            }
        }
        
        var degrees = Array(repeating: 0, count: rawNodes.count)
        var hasLeftNeighbor = Array(repeating: false, count: rawNodes.count)
        var hasRightNeighbor = Array(repeating: false, count: rawNodes.count)
        
        for edge in edges {
            degrees[edge.fromIndex] += 1
            degrees[edge.toIndex] += 1
            let colA = rawNodes[edge.fromIndex].col
            let colB = rawNodes[edge.toIndex].col
            if colA < colB {
                hasRightNeighbor[edge.fromIndex] = true
                hasLeftNeighbor[edge.toIndex] = true
            } else if colB < colA {
                hasLeftNeighbor[edge.fromIndex] = true
                hasRightNeighbor[edge.toIndex] = true
            }
        }
        
        let nodes = rawNodes.enumerated().map { idx, raw in
            let degree = degrees[idx]
            let isTerminus = degree <= 1 || !hasLeftNeighbor[idx] || !hasRightNeighbor[idx]
            let isJunction = degree >= 3
            return SchematicNode(
                id: "\(idx)_\(raw.station.nom)",
                station: raw.station,
                col: raw.col,
                row: raw.row,
                isTerminus: isTerminus,
                isJunction: isJunction
            )
        }
        
        let rowCount = (nodes.map(\.row).max() ?? -1) + 1
        let colCount = (nodes.map(\.col).max() ?? -1) + 1
        return SchematicLayout(nodes: nodes, edges: edges, rowCount: rowCount, colCount: colCount)
    }
    
    var schematicSections: SchematicSections {
        // Linear: simple list
        if let s = stations {
            return SchematicSections(trunk: s)
        }
        
        var sections = SchematicSections()
        
        // Complex lines (RER): directional sections + tronc_central
        if structure == "complex" {
            // Trunk
            if let tc = tronc_central { sections.trunk = tc }
            
            // Lead-in: nord_ouest / ouest / nord (if not using top branches)
            if branches_nord == nil && branches_ouest == nil {
                if let no = nord_ouest { sections.leadIn.append(contentsOf: no.allStations) }
                if let o = ouest { sections.leadIn.append(contentsOf: o.allStations) }
                if let n = nord { sections.leadIn.append(contentsOf: n.allStations) }
            }
            
            // Branches at the end: sud / est can be branches
            if let s = sud {
                switch s {
                case .stations(let st): sections.leadOut = st
                case .branches(let br): sections.branches = br.map { SchematicBranch(name: $0.id, stations: $0.stations) }
                }
            }
            if let e = est {
                switch e {
                case .stations(let st): sections.leadOut.append(contentsOf: st)
                case .branches(let br): sections.branches.append(contentsOf: br.map { SchematicBranch(name: $0.id, stations: $0.stations) })
                }
            }
            if let se = sud_est { sections.leadOut.append(contentsOf: se.allStations) }
            
            // Handle branches_ouest / branches_est / branches_nord / branches_sud
            if let bOuest = branches_ouest {
                sections.topBranches = bOuest.map { SchematicBranch(name: $0.id, stations: $0.stations) }
            }
            if let bNord = branches_nord {
                sections.topBranches = bNord.map { SchematicBranch(name: $0.id, stations: $0.stations) }
            }
            if let bEst = branches_est {
                sections.branches.append(contentsOf: bEst.map { SchematicBranch(name: $0.id, stations: $0.stations) })
            }
            if let bSud = branches_sud {
                sections.branches.append(contentsOf: bSud.map { SchematicBranch(name: $0.id, stations: $0.stations) })
            }
            
            return sections
        }
        
        // Branched lines: tronc_commun + branches
        if let tc = tronc_commun {
            sections.trunk = tc
        }
        if let br = branches {
            sections.branches = br.map { SchematicBranch(name: $0.id, stations: $0.stations) }
        }
        
        return sections
    }
}

nonisolated struct LocalBranch: Codable, Sendable {
    let id: String
    let stations: [LocalStation]
    let junction: String?
    let direction: String?
    let row: Int?
}

nonisolated struct LocalStation: Codable, Identifiable, Sendable {
    var id: String { nom }
    let nom: String
    let correspondances: [String]
    var isUnderConstruction: Bool = false

    enum CodingKeys: String, CodingKey {
        case nom
        case correspondances
        case isUnderConstruction
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        nom = try container.decode(String.self, forKey: .nom)
        correspondances = try container.decodeIfPresent([String].self, forKey: .correspondances) ?? []
        isUnderConstruction = try container.decodeIfPresent(Bool.self, forKey: .isUnderConstruction) ?? false
    }

    init(nom: String, correspondances: [String], isUnderConstruction: Bool = false) {
        self.nom = nom
        self.correspondances = correspondances
        self.isUnderConstruction = isUnderConstruction
    }
}

nonisolated struct LocalNetworkData: Codable, Sendable {
    let reseau: String
    let version: String
    let description: String?
    let lignes: [LocalLineData]
}

// MARK: - Service

nonisolated class LocalDataService: @unchecked Sendable {
    static let shared = LocalDataService()
    
    private(set) var networkData: LocalNetworkData?
    
    private init() {
        loadData()
    }
    
    private func loadData() {
        // Try Bundle first
        if let bundleUrl = Bundle.main.url(forResource: "linesstops", withExtension: "json") {
            print("📂 Found linesstops.json in Bundle")
            do {
                let data = try Data(contentsOf: bundleUrl)
                decode(data)
                return
            } catch {
                print("❌ Error reading linesstops.json from bundle: \(error)")
            }
        } else {
            print("⚠️ linesstops.json NOT found in Bundle.main")
        }
        
        // Fallback: try source directories (for simulator / preview)
        let projectPaths = [
            "/Users/antoinebleuze/Documents/projet xcode/Flow/Flow/linesstops.json",
            "/Users/antoinebleuze/Documents/projet xcode/Flow/Flow/Data/linesstops.json",
            "/Users/antoinebleuze/Documents/projet xcode/Flow/linesstops.json"
        ]
        
        for path in projectPaths {
            if FileManager.default.fileExists(atPath: path) {
                print("📂 Found linesstops.json at: \(path)")
                do {
                    let data = try Data(contentsOf: URL(fileURLWithPath: path))
                    decode(data)
                    return
                } catch {
                    print("❌ Error reading linesstops.json from \(path): \(error)")
                }
            }
        }
        
        print("❌ linesstops.json NOT found anywhere!")
    }
    
    private func decode(_ data: Data) {
        do {
            let decoder = JSONDecoder()
            self.networkData = try decoder.decode(LocalNetworkData.self, from: data)
            print("✅ Loaded linesstops.json: \(networkData?.lignes.count ?? 0) lines")
        } catch {
            print("❌ Error decoding linesstops.json: \(error)")
        }
    }
    
    func getLineData(type: TransportType, lineId: String) -> LocalLineData? {
        guard let lines = networkData?.lignes else {
            print("⚠️ getLineData: networkData is nil")
            return nil
        }
        
        // Normalize search ID to match JSON format
        let searchId: String
        switch type {
        case .metro:
            searchId = "M\(lineId)"
        case .rer:
            searchId = "RER \(lineId)"
        case .tram:
            searchId = lineId.starts(with: "T") ? lineId : "T\(lineId)"
        case .transilien:
            searchId = lineId
        case .cable:
            searchId = "C\(lineId)"
        default:
            searchId = lineId
        }
        
        let result = lines.first { $0.id.uppercased() == searchId.uppercased() }
        
        if result == nil {
            print("⚠️ getLineData: '\(searchId)' not found. Available: \(lines.map { $0.id }.joined(separator: ", "))")
        }
        
        return result
    }
}
