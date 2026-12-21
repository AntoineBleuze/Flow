import Combine
import SwiftData
import CoreLocation
import Foundation
import MapKit
import SwiftUI

#if canImport(UIKit)
    import UIKit
    public typealias MapPlatformColor = UIColor
#elseif canImport(AppKit)
    import AppKit
    public typealias MapPlatformColor = NSColor
#endif

// Classe personnalisée pour les polylines avec couleur et nom
nonisolated public class ColoredPolyline: MKPolyline, @unchecked Sendable {
    var color: MapPlatformColor = .blue
    var lineName: String = ""
    var isDashed: Bool = false
    var isCasing: Bool = false
    var status: LineStatus = .normal
    var type: TransportType = .metro
    /// Décalage par sommet en unités de largeur de trait (ex. -1.5, -0.5, +0.5, +1.5).
    /// Utilisé par `BorderedPolylineRenderer` pour coller parfaitement les lignes parallèles à tous les zooms.
    var laneOffsets: [Float] = []
    /// Largeur de bande de référence (pour que la bordure/casing suive exactement le pas de la couleur).
    var stripeBaseWidthPts: CGFloat = 0
}

// Note: TransportType est déjà défini dans TransportModels.swift
// On utilise celui-là.

// Modèle pour un tracé de ligne
nonisolated struct LineTrace: Identifiable, @unchecked Sendable {
    let id: String
    let name: String
    let color: Color
    let polylines: [MKPolyline]  // Utilisation directe de MKPolyline
    let type: TransportType
    let isDashed: Bool
    let openingDate: String?
    /// Décalages de voie en espace écran (un tableau `[Float]` par polyline) pour le rendu en ruban multi-couleurs.
    let laneOffsets: [[Float]]

    nonisolated init(
        id: String,
        name: String,
        color: Color,
        polylines: [MKPolyline],
        type: TransportType,
        isDashed: Bool = false,
        openingDate: String? = nil,
        laneOffsets: [[Float]] = []
    ) {
        self.id = id
        self.name = name
        self.color = color
        self.polylines = polylines
        self.type = type
        self.isDashed = isDashed
        self.openingDate = openingDate
        self.laneOffsets = laneOffsets
    }
}

// Cache-friendly version of LineTrace (Codable)
nonisolated struct CacheableLineTrace: Codable, Sendable {
    let id: String
    let name: String
    let colorHex: String
    let typeRawValue: String
    let coordinates: [[[Double]]]  // Array of polylines, each polyline is array of [lon, lat]
    let isDashed: Bool?

    nonisolated init(from lineTrace: LineTrace) {
        self.id = lineTrace.id
        self.name = lineTrace.name
        self.colorHex = lineTrace.color.toHex() ?? "0000FF"
        self.typeRawValue = lineTrace.type.rawValue
        self.coordinates = lineTrace.polylines.map { polyline in
            (0..<polyline.pointCount).map { i in
                let coord = polyline.points()[i].coordinate
                return [coord.longitude, coord.latitude]
            }
        }
        self.isDashed = lineTrace.isDashed
    }

    nonisolated func toLineTrace() -> LineTrace {
        let polylines = coordinates.map { coords -> MKPolyline in
            let clCoords = coords.map { CLLocationCoordinate2D(latitude: $0[1], longitude: $0[0]) }
            return MKPolyline(coordinates: clCoords, count: clCoords.count)
        }
        return LineTrace(
            id: id,
            name: name,
            color: Color(hex: colorHex),
            polylines: polylines,
            type: TransportType(rawValue: typeRawValue) ?? .metro,
            isDashed: isDashed ?? false
        )
    }
}

// Modèle pour une ligne passant par une station
nonisolated struct StationLine: Hashable, Identifiable, Codable, Sendable {
    nonisolated var id: String { name + type.rawValue }
    let name: String
    let type: TransportType

    nonisolated init(name: String, type: TransportType) {
        self.name = name
        self.type = type
    }

    nonisolated var assetName: String {
        switch type {
        case .metro:
            var fixedId = name
            if name == "3B" || name == "3b" { fixedId = "3bis" }
            else if name == "7B" || name == "7b" { fixedId = "7bis" }
            return "metro\(fixedId)"
        case .tram:
            var fixedId = name
            if fixedId.uppercased() == "T3A" || fixedId.uppercased() == "3A" {
                fixedId = "3a"
            } else if fixedId.uppercased() == "T3B" || fixedId.uppercased() == "3B" {
                fixedId = "3b"
            }
            let cleanNumber = fixedId.replacingOccurrences(of: "T", with: "", options: .caseInsensitive)
            return "T\(cleanNumber)"
        case .rer:
            return "rer\(name.uppercased())"
        case .transilien, .train:
            return "transilien\(name.uppercased())"
        case .cable:
            if name.contains("1") {
                return "Cable1"
            }
            return "Cable"
        case .bus:
            return "bus\(name)"
        }
    }

    nonisolated private static func displaySortKey(for line: StationLine) -> String {
        let trimmed = line.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.type == .tram {
            let upper = trimmed.uppercased()
            if upper.hasPrefix("T") && upper.count > 1 {
                return String(trimmed.dropFirst())
            }
        }
        return trimmed
    }

    nonisolated static func isOrderedBeforeForDisplay(_ a: StationLine, _ b: StationLine) -> Bool {
        let rankA = a.type.displayOrderRank
        let rankB = b.type.displayOrderRank
        if rankA != rankB {
            return rankA < rankB
        }
        return displaySortKey(for: a).localizedStandardCompare(displaySortKey(for: b)) == .orderedAscending
    }
}

// Modèle pour un arrêt (Quai individuel)
struct StopPoint: Identifiable, Codable, Sendable {
    let id: String  // UUID (Généré pour l'arrêt physique)
    let stopAreaId: String  // ID de la zone d'arrêt (pour API)
    let name: String
    let latitude: Double
    let longitude: Double
    let type: TransportType
    let lineName: String  // Nom de la ligne (ex: "1", "A")

    nonisolated var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    nonisolated var isAddress: Bool {
        id.hasPrefix("address:")
    }

    nonisolated init(id: String, stopAreaId: String, name: String, coordinate: CLLocationCoordinate2D, type: TransportType, lineName: String) {
        self.id = id
        self.stopAreaId = stopAreaId
        self.name = name
        self.latitude = coordinate.latitude
        self.longitude = coordinate.longitude
        self.type = type
        self.lineName = lineName
    }
}

// Modèle pour une Station (Regroupement d'arrêts)
struct MapStation: Identifiable, Equatable, Codable, Sendable {
    let id: String  // ID de la zone d'arrêt (IDFM:Cxxxxx)
    let name: String
    let latitude: Double
    let longitude: Double
    let platforms: [StopPoint]  // Liste des quais
    let isHub: Bool
    let mainType: TransportType  // Type principal pour l'affichage (ex: Métro gagne sur Bus)
    let lines: [StationLine]  // Lignes desservant la station
    let city: String? // Ville de la station
    var prioritizedLine: StationLine? = nil  // Ligne cliquée à afficher en priorité
    let uicCode: String? // Code UIC SNCF optionnel (pour TER / TGV / plan des quais)
    var cityId: FlowCityId = .paris // Réseau/ville d'appartenance (strictement isolé)

    enum CodingKeys: String, CodingKey {
        case id, name, latitude, longitude, platforms, isHub, mainType, lines, city, prioritizedLine, uicCode, cityId
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        latitude = try container.decode(Double.self, forKey: .latitude)
        longitude = try container.decode(Double.self, forKey: .longitude)
        platforms = try container.decode([StopPoint].self, forKey: .platforms)
        isHub = try container.decode(Bool.self, forKey: .isHub)
        mainType = try container.decode(TransportType.self, forKey: .mainType)
        lines = try container.decode([StationLine].self, forKey: .lines)
        city = try container.decodeIfPresent(String.self, forKey: .city)
        prioritizedLine = try container.decodeIfPresent(StationLine.self, forKey: .prioritizedLine)
        uicCode = try container.decodeIfPresent(String.self, forKey: .uicCode)
        cityId = try container.decodeIfPresent(FlowCityId.self, forKey: .cityId) ?? .paris
    }

    nonisolated var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    nonisolated var isAddress: Bool {
        id.hasPrefix("address:")
    }

    nonisolated init(
        id: String,
        name: String,
        coordinate: CLLocationCoordinate2D,
        platforms: [StopPoint],
        isHub: Bool,
        mainType: TransportType,
        lines: [StationLine],
        city: String? = nil,
        prioritizedLine: StationLine? = nil,
        uicCode: String? = nil,
        cityId: FlowCityId = .paris
    ) {
        self.id = id
        self.name = name
        self.latitude = coordinate.latitude
        self.longitude = coordinate.longitude
        self.platforms = platforms
        self.isHub = isHub
        self.mainType = mainType
        self.lines = lines
        self.city = city
        self.prioritizedLine = prioritizedLine
        self.uicCode = uicCode
        self.cityId = cityId
    }

    nonisolated func departureQueryIds(forLine lineName: String? = nil) -> [String] {
        var result: [String] = []
        var seen = Set<String>()

        func appendUnique(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
            result.append(trimmed)
        }

        let targetNorm: String? = lineName.map { raw in
            let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower == "3b" { return "3bis" }
            if lower == "7b" { return "7bis" }
            return lower
        }

        let matchingPlatforms: [StopPoint]
        if let targetLower = targetNorm, !targetLower.isEmpty {
            let exact = platforms.filter {
                let pLower = $0.lineName.lowercased()
                let pNorm = (pLower == "3b") ? "3bis" : ((pLower == "7b") ? "7bis" : pLower)
                return pNorm.isEmpty
                    || pNorm == targetLower
                    || targetLower.contains(pNorm)
                    || pNorm.contains(targetLower)
            }
            matchingPlatforms = exact.isEmpty ? platforms : exact
        } else {
            matchingPlatforms = platforms
        }

        for platform in matchingPlatforms {
            if platform.id.hasPrefix("regional:") {
                appendUnique(platform.id)
                continue
            }
            if !platform.stopAreaId.isEmpty && !platform.stopAreaId.contains("IDFM:C") && !platform.stopAreaId.contains(":C") {
                let normalized = platform.stopAreaId.contains("stop_area:")
                    ? platform.stopAreaId
                    : "stop_area:\(platform.stopAreaId)"
                appendUnique(normalized)
            } else if platform.id.contains("IDFM:") {
                let normalized = platform.id.contains("stop_point:")
                    ? platform.id
                    : "stop_point:\(platform.id)"
                appendUnique(normalized)
            }
        }

        if result.isEmpty, !id.isEmpty {
            appendUnique(id)
        }
        return result
    }

    static func == (lhs: MapStation, rhs: MapStation) -> Bool {
        return lhs.id == rhs.id
            && lhs.cityId == rhs.cityId
            && lhs.prioritizedLine == rhs.prioritizedLine
    }
}

/// Règle de regroupement d'un grand pôle parisien multi-stations (ex: Châtelet–Les Halles, Saint-Lazare–Haussmann–Auber).
nonisolated struct MegaPoleRule: Sendable {
    let key: String
    let displayName: String
    let anchorLatitude: Double
    let anchorLongitude: Double
    let maxRadiusMeters: CLLocationDistance
    let keywords: [String]
    let excludedKeywords: [String]

    nonisolated func matches(_ station: MapStation) -> Bool {
        let hasNonBus = station.lines.contains { $0.type != .bus } || station.mainType != .bus
        guard hasNonBus else { return false }

        let normalizedName = station.name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        guard excludedKeywords.allSatisfy({ !normalizedName.contains($0) }) else { return false }
        guard keywords.contains(where: { normalizedName.contains($0) }) else { return false }

        let anchor = CLLocation(latitude: anchorLatitude, longitude: anchorLongitude)
        let stationLoc = CLLocation(latitude: station.coordinate.latitude, longitude: station.coordinate.longitude)
        return stationLoc.distance(from: anchor) <= maxRadiusMeters
    }
}

// Service de données pour la carte
@MainActor
class MapDataService: ObservableObject {
    nonisolated static let shared = MapDataService()
    private var remoteLinePolylinesCache: [String: [MKPolyline]] = [:]

    nonisolated static let megaPoleRules: [MegaPoleRule] = [
        MegaPoleRule(
            key: "chatelet_les_halles",
            displayName: "Châtelet - Les Halles",
            anchorLatitude: 48.8598,
            anchorLongitude: 2.3468,
            maxRadiusMeters: 650,
            keywords: ["chatelet", "les halles"],
            excludedKeywords: []
        ),
        MegaPoleRule(
            key: "saint_lazare_haussmann_auber",
            displayName: "Saint-Lazare - Haussmann - Auber",
            anchorLatitude: 48.8740,
            anchorLongitude: 2.3278,
            maxRadiusMeters: 750,
            keywords: ["saint-lazare", "haussmann", "auber", "havre-caumartin", "havre - caumartin", "opera"],
            excludedKeywords: []
        ),
        MegaPoleRule(
            key: "la_defense",
            displayName: "La Défense",
            anchorLatitude: 48.8919,
            anchorLongitude: 2.2382,
            maxRadiusMeters: 700,
            keywords: ["la defense"],
            excludedKeywords: ["esplanade"]
        ),
        MegaPoleRule(
            key: "cdg_etoile",
            displayName: "Charles de Gaulle - Étoile",
            anchorLatitude: 48.8738,
            anchorLongitude: 2.2950,
            maxRadiusMeters: 500,
            keywords: ["charles de gaulle", "etoile"],
            excludedKeywords: ["roissy", "aeroport", "cdg"]
        ),
        MegaPoleRule(
            key: "nation",
            displayName: "Nation",
            anchorLatitude: 48.8483,
            anchorLongitude: 2.3959,
            maxRadiusMeters: 500,
            keywords: ["nation"],
            excludedKeywords: ["assemblee", "nationale", "international"]
        ),
        MegaPoleRule(
            key: "gare_du_nord",
            displayName: "Gare du Nord",
            anchorLatitude: 48.8809,
            anchorLongitude: 2.3553,
            maxRadiusMeters: 600,
            keywords: ["gare du nord", "magenta", "la chapelle"],
            excludedKeywords: ["porte de la chapelle"]
        ),
        MegaPoleRule(
            key: "gare_de_lest",
            displayName: "Gare de l'Est",
            anchorLatitude: 48.8763,
            anchorLongitude: 2.3592,
            maxRadiusMeters: 500,
            keywords: ["gare de l'est", "chateau-landon"],
            excludedKeywords: ["souppes"]
        ),
        MegaPoleRule(
            key: "gare_de_lyon",
            displayName: "Gare de Lyon",
            anchorLatitude: 48.8448,
            anchorLongitude: 2.3735,
            maxRadiusMeters: 550,
            keywords: ["gare de lyon"],
            excludedKeywords: []
        ),
        MegaPoleRule(
            key: "montparnasse",
            displayName: "Montparnasse",
            anchorLatitude: 48.8422,
            anchorLongitude: 2.3219,
            maxRadiusMeters: 650,
            keywords: ["montparnasse"],
            excludedKeywords: []
        ),
        MegaPoleRule(
            key: "saint_michel_notre_dame",
            displayName: "Saint-Michel - Notre-Dame",
            anchorLatitude: 48.8534,
            anchorLongitude: 2.3442,
            maxRadiusMeters: 500,
            keywords: ["saint-michel", "cluny"],
            excludedKeywords: ["sur-orge"]
        ),
        MegaPoleRule(
            key: "porte_maillot",
            displayName: "Porte Maillot",
            anchorLatitude: 48.8780,
            anchorLongitude: 2.2825,
            maxRadiusMeters: 500,
            keywords: ["porte maillot"],
            excludedKeywords: []
        ),
        MegaPoleRule(
            key: "gare_dausterlitz",
            displayName: "Gare d'Austerlitz",
            anchorLatitude: 48.8423,
            anchorLongitude: 2.3652,
            maxRadiusMeters: 500,
            keywords: ["austerlitz"],
            excludedKeywords: []
        ),
        MegaPoleRule(
            key: "bercy",
            displayName: "Bercy",
            anchorLatitude: 48.8400,
            anchorLongitude: 2.3794,
            maxRadiusMeters: 500,
            keywords: ["bercy"],
            excludedKeywords: ["cour saint", "cour st"]
        ),
        MegaPoleRule(
            key: "republique",
            displayName: "République",
            anchorLatitude: 48.8675,
            anchorLongitude: 2.3638,
            maxRadiusMeters: 450,
            keywords: ["republique"],
            excludedKeywords: []
        )
    ]

    nonisolated static func matchingMegaPoleRule(for station: MapStation) -> MegaPoleRule? {
        megaPoleRules.first { $0.matches(station) }
    }

    @Published var lines: [LineTrace] = []
    @Published var visibleStations: [MapStation] = []  // Stations visibles sur la carte
    @Published var majorHubs: [MapStation] = []  // Pôles majeurs regroupés
    @Published var hasCenteredOnUser: Bool = false
    @Published var externalSelection: MapStation?  // Pour déclencher une sélection depuis l'extérieur (Recherche)
    @Published var loadingProgress: Double = 0.0

    @Published var activeCategories: Set<String> = ["Métro", "RER / Train", "Tram", "Bus"]

    func isLineTypeEnabled(_ type: TransportType) -> Bool {
        Self.isLineTypeEnabled(type, activeCategories: activeCategories)
    }

    nonisolated static func isLineTypeEnabled(_ type: TransportType, activeCategories: Set<String>) -> Bool {
        switch type {
        case .metro:
            return activeCategories.contains("Métro")
        case .rer, .transilien, .train:
            return activeCategories.contains("RER / Train")
        case .tram:
            return activeCategories.contains("Tram")
        case .bus:
            return activeCategories.contains("Bus")
        case .cable:
            return true
        }
    }

    func selectStation(_ station: MapStation) {
        DispatchQueue.main.async {
            self.externalSelection = station
        }
    }

    // Stockage de toutes les stations pour le filtrage
    @Published var allStations: [MapStation] = []
    
    // Stockage de toutes les stations non fusionnées (pour zoom élevé)
    @Published var unmergedStations: [MapStation] = []

    // Compteur incrémenté après chaque mise à jour / snap des stations
    @Published var stationsRevision: Int = 0

    // Compteur incrémenté dès que le référentiel des couleurs de bus est chargé
    @Published var colorsRevision: Int = 0

    // Cache des couleurs de lignes (Nom -> Couleur)
    var lineColorCache: [String: Color] = [:]

    private struct CityMapSnapshot {
        let lines: [LineTrace]
        let overlays: [ColoredPolyline]
        let allStations: [MapStation]
        let unmergedStations: [MapStation]
        let majorHubs: [MapStation]
    }

    private var parisSnapshot: CityMapSnapshot?
    private var regionalSnapshots: [FlowCityId: CityMapSnapshot] = [:]
    private var cityLoadGeneration: UInt64 = 0

    private var isLoadingData: Bool = false
    private let busColorsLock = NSLock()
    private let regionalColorsLock = NSLock()
    @Published var activeCityLoaded: FlowCityId = .paris
    nonisolated(unsafe) private var activeCityCode: FlowCityId = .paris
    nonisolated(unsafe) private var regionalColorHexByKey: [String: String] = [:]
    nonisolated(unsafe) private var hasPreloadedBusColors: Bool = false
    nonisolated(unsafe) private var hasLoadedBusReferentiel: Bool = false
    nonisolated(unsafe) private var busHexByLineId: [String: String] = [:]
    nonisolated(unsafe) private var busHexByNameUpper: [String: String] = [:]

    // Cache des overlays complets (Calculés une seule fois pour éviter le freeze au chargement)
    @Published var cachedOverlays: [ColoredPolyline] = []
    @Published var overlaysRevision: Int = 0
    private var busOverlayTraceCache: [String: (color: Color, polylines: [MKPolyline])] = [:]
    private var missingBusOverlayKeys: Set<String> = []

    nonisolated private var cacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("lineTraces.json")
    }

    nonisolated private var stationsCacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("stationsCache_SwiftData_v6.json")
    }

    nonisolated private var colorsCacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("parisLineColorsCache_v2.json")
    }

    nonisolated private var busColorsCacheV2URL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("busLineColors_v2.json")
    }

    private nonisolated struct BusColorsCachePayload: Codable, Sendable {
        let byId: [String: String]
        let byName: [String: String]
    }

    private nonisolated init() {
        // loadData() is called explicitly from the loading screen
    }

    // MARK: - Cache

    nonisolated struct CacheableStations: Codable {
        let unmergedStations: [MapStation]
        let allStations: [MapStation]
    }

    nonisolated private func loadStationsFromCache() -> Bool {
        guard FileManager.default.fileExists(atPath: stationsCacheURL.path) else { return false }
        let token = FlowPerformanceProfiler.beginInterval("LoadStationsCache")
        do {
            let data = try Data(contentsOf: stationsCacheURL)
            let cached = try JSONDecoder().decode(CacheableStations.self, from: data)
            print("✅ Loaded stations from cache: \(cached.allStations.count) stations, \(cached.unmergedStations.count) unmerged")
            
            _ = self.loadColorsFromCache()
            
            DispatchQueue.main.async {
                guard self.activeCityLoaded == .paris else { return }
                self.unmergedStations = cached.unmergedStations
                self.allStations = cached.allStations
                self.visibleStations = cached.allStations
                self.majorHubs = cached.allStations.filter { $0.isHub }
                self.stationsRevision += 1
                if !self.lines.isEmpty && !self.cachedOverlays.isEmpty {
                    self.parisSnapshot = CityMapSnapshot(
                        lines: self.lines,
                        overlays: self.cachedOverlays,
                        allStations: self.allStations,
                        unmergedStations: self.unmergedStations,
                        majorHubs: self.majorHubs
                    )
                }
            }
            FlowPerformanceProfiler.endInterval(token, detail: "stations=\(cached.allStations.count)")
            return true
        } catch {
            FlowPerformanceProfiler.endInterval(token, detail: "error")
            print("⚠️ Cache stations read error: \(error)")
            return false
        }
    }

    func cacheColors(from departures: [Departure]) {
        guard activeCityLoaded == .paris else { return }
        var changed = false
        for dep in departures {
            guard let label = dep.displayInformations.label ?? dep.displayInformations.code,
                  let colorHex = dep.displayInformations.color else { continue }
            
            let cleanHex = colorHex.replacingOccurrences(of: "#", with: "").uppercased()
            if cleanHex == "FFFFFF" || cleanHex == "000000" || cleanHex == "808080" || cleanHex == "CECECE" || cleanHex == "CCCCCC" {
                continue
            }
            let color = Color(hex: cleanHex)
            if self.lineColorCache[label] != color {
                self.lineColorCache[label] = color
                changed = true
            }
        }
        if changed {
            self.saveColorsToCache()
        }
    }

    func cacheColorsFromDisruptions(_ disruptions: [Disruption]) {
        guard activeCityLoaded == .paris else { return }
        var changed = false
        for disruption in disruptions {
            guard let impactedObjects = disruption.impactedObjects else { continue }
            for obj in impactedObjects {
                guard let line = obj.ptObject?.line,
                      let label = line.code ?? line.name,
                      let colorHex = line.color else { continue }
                
                let cleanHex = colorHex.replacingOccurrences(of: "#", with: "").uppercased()
                if cleanHex == "FFFFFF" || cleanHex == "000000" || cleanHex == "808080" || cleanHex == "CECECE" || cleanHex == "CCCCCC" {
                    continue
                }
                let color = Color(hex: cleanHex)
                if self.lineColorCache[label] != color {
                    self.lineColorCache[label] = color
                    changed = true
                }
            }
        }
        if changed {
            self.saveColorsToCache()
        }
    }

    nonisolated static func normalizeBusLineId(_ rawId: String?) -> String? {
        guard var clean = rawId?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(), !clean.isEmpty else {
            return nil
        }
        for prefix in ["IDFM:", "LINE:"] {
            if clean.hasPrefix(prefix) {
                clean = String(clean.dropFirst(prefix.count))
            }
        }
        if let firstPart = clean.components(separatedBy: "__").first {
            clean = firstPart
        }
        clean = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? nil : clean
    }

    /// Retourne la couleur hexadécimale d'une ligne régionale chargée (thread-safe).
    nonisolated func regionalLineColorHex(for name: String, type: TransportType) -> String? {
        regionalColorsLock.lock()
        defer { regionalColorsLock.unlock() }
        guard activeCityCode != .paris else { return nil }
        let upper = name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return regionalColorHexByKey["\(type.rawValue):\(upper)"] ?? regionalColorHexByKey[upper]
    }

    nonisolated var currentActiveCityCode: FlowCityId {
        regionalColorsLock.lock()
        defer { regionalColorsLock.unlock() }
        return activeCityCode
    }

    /// Retourne la couleur hexadécimale officielle IDFM d'une ligne de bus (thread-safe).
    nonisolated func busColorHex(forName name: String, lineIdHint: String? = nil) -> String? {
        ensureBusColorsLoadedIfNeeded()
        let normId = Self.normalizeBusLineId(lineIdHint)
        let normName = name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()

        busColorsLock.lock()
        defer { busColorsLock.unlock() }
        if let normId, let hex = busHexByLineId[normId] {
            return hex
        }
        if let hex = busHexByNameUpper[normName] {
            return hex
        }
        return nil
    }

    nonisolated private static func sanitizeBusHex(_ rawHex: String?) -> String? {
        guard let rawHex else { return nil }
        let clean = rawHex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).uppercased()
        guard clean.count == 6 || clean.count == 3 else { return nil }
        let expanded: String
        if clean.count == 3 {
            expanded = clean.map { "\($0)\($0)" }.joined()
        } else {
            expanded = clean
        }
        guard expanded != "FFFFFF", expanded != "CCCCCC", expanded != "CECECE" else {
            return nil
        }
        return expanded
    }

    nonisolated private static func busOperatorPriority(_ operatorName: String?) -> Int {
        let op = (operatorName ?? "").uppercased()
        if op.contains("RATP") { return 4 }
        if op.contains("ATM") || op.contains("MOBICIT") { return 3 }
        if op.contains("KEOLIS") || op.contains("TRANSDEV") { return 2 }
        return 1
    }

    nonisolated private func ensureBusColorsLoadedIfNeeded() {
        busColorsLock.lock()
        let alreadyReady = hasLoadedBusReferentiel && busHexByLineId.count >= 500
        busColorsLock.unlock()
        if alreadyReady { return }

        // 1. Repli rapide depuis le cache binaire/JSON v2 complet
        if FileManager.default.fileExists(atPath: busColorsCacheV2URL.path),
           let data = try? Data(contentsOf: busColorsCacheV2URL),
           let decoded = try? JSONDecoder().decode(BusColorsCachePayload.self, from: data),
           decoded.byId.count >= 500 {
            busColorsLock.lock()
            if !hasLoadedBusReferentiel {
                self.busHexByLineId = decoded.byId
                self.busHexByNameUpper = decoded.byName
                self.hasLoadedBusReferentiel = true
            }
            busColorsLock.unlock()
            return
        }

        // 2. Sinon parser referentiel-des-lignes.geojson avec les vraies couleurs officielles IDFM
        var url = Bundle.main.url(forResource: "referentiel-des-lignes", withExtension: "geojson")
            ?? Bundle.main.url(forResource: "referentiel-des-lignes", withExtension: "geojson", subdirectory: "Data")
        if url == nil {
            let fallback = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent() // Models
                .deletingLastPathComponent() // Flow
                .appendingPathComponent("Data/referentiel-des-lignes.geojson")
            if FileManager.default.fileExists(atPath: fallback.path) {
                url = fallback
            }
        }
        guard let url,
              let data = try? Data(contentsOf: url),
              let referentiel = try? JSONDecoder().decode(ReferentielLignes.self, from: data) else {
            return
        }

        var byId: [String: String] = [:]
        var byName: [String: String] = [:]
        var bestNamePrio: [String: Int] = [:]
        byId.reserveCapacity(referentiel.features.count)
        byName.reserveCapacity(referentiel.features.count)

        for feature in referentiel.features {
            let props = feature.properties
            guard let mode = props.transportmode, mode.lowercased() == "bus" else { continue }
            guard let cleanHex = Self.sanitizeBusHex(props.colourweb_hexa) else { continue }

            if let normId = Self.normalizeBusLineId(props.id_line) {
                byId[normId] = cleanHex
            }
            if let shortName = props.shortname_line?.trimmingCharacters(in: .whitespacesAndNewlines),
               !shortName.isEmpty {
                let key = shortName.uppercased()
                let prio = Self.busOperatorPriority(props.operatorname)
                if byName[key] == nil || prio > (bestNamePrio[key] ?? 0) {
                    byName[key] = cleanHex
                    bestNamePrio[key] = prio
                }
            }
        }

        busColorsLock.lock()
        self.busHexByLineId = byId
        self.busHexByNameUpper = byName
        self.hasLoadedBusReferentiel = true
        self.hasPreloadedBusColors = true
        busColorsLock.unlock()

        // Persister le cache v2 en tâche de fond
        let targetURL = self.busColorsCacheV2URL
        let payload = BusColorsCachePayload(byId: byId, byName: byName)
        DispatchQueue.global(qos: .utility).async {
            if let encoded = try? JSONEncoder().encode(payload) {
                try? encoded.write(to: targetURL)
                print("✅ Saved \(byId.count) official IDFM bus line colors to v2 cache")
            }
        }
    }

    @discardableResult
    nonisolated private func loadColorsFromCache() -> Int {
        var loadedCount = 0
        if FileManager.default.fileExists(atPath: colorsCacheURL.path) {
            do {
                let data = try Data(contentsOf: colorsCacheURL)
                let dict = try JSONDecoder().decode([String: String].self, from: data)
                loadedCount = dict.count
                var parsedColors: [String: Color] = [:]
                for (name, hex) in dict {
                    let cleanHex = hex.replacingOccurrences(of: "#", with: "").uppercased()
                    if cleanHex == "FFFFFF" || cleanHex == "000000" || cleanHex == "808080" || cleanHex == "CECECE" || cleanHex == "CCCCCC" {
                        continue
                    }
                    parsedColors[name] = Color(hex: hex)
                }
                DispatchQueue.main.async {
                    for (name, color) in parsedColors {
                        self.lineColorCache[name] = color
                    }
                    print("✅ Loaded \(dict.count) colors from cache")
                }
            } catch {
                print("⚠️ Colors cache read error: \(error)")
            }
        }

        // Toujours précharger le référentiel officiel complet des couleurs de bus (v2)
        self.preloadBusColors()
        return loadedCount
    }

    private func saveColorsToCache() {
        var dict: [String: String] = [:]
        for (name, color) in lineColorCache {
            if let hex = color.toHex() {
                dict[name] = hex
            }
        }
        let targetURL = self.colorsCacheURL
        DispatchQueue.global(qos: .utility).async {
            do {
                let data = try JSONEncoder().encode(dict)
                try data.write(to: targetURL)
                print("✅ Saved \(dict.count) colors to cache")
            } catch {
                print("⚠️ Colors cache write error: \(error)")
            }
        }
    }

    nonisolated private func preloadBusColors() {
        busColorsLock.lock()
        if hasPreloadedBusColors {
            busColorsLock.unlock()
            return
        }
        hasPreloadedBusColors = true
        busColorsLock.unlock()

        DispatchQueue.global(qos: .userInitiated).async {
            self.ensureBusColorsLoadedIfNeeded()

            let snapshotByName: [String: String]
            let countById: Int
            self.busColorsLock.lock()
            snapshotByName = self.busHexByNameUpper
            countById = self.busHexByLineId.count
            self.busColorsLock.unlock()

            var parsedByName: [String: Color] = [:]
            parsedByName.reserveCapacity(snapshotByName.count)
            for (nameUpper, hex) in snapshotByName {
                parsedByName[nameUpper] = Color(hex: hex)
            }

            DispatchQueue.main.async {
                var added = 0
                for (nameUpper, color) in parsedByName {
                    if self.lineColorCache[nameUpper] == nil {
                        self.lineColorCache[nameUpper] = color
                        added += 1
                    }
                }
                self.colorsRevision += 1
                print("🚌 [Preload Colors] \(countById) couleurs officielles IDFM chargées (+\(added) en cache principal).")
            }
        }
    }

    nonisolated static func clusterStops(_ stops: [StopPoint], maxDistance: CLLocationDistance) -> [[StopPoint]] {
        var clusters: [[StopPoint]] = []
        for stop in stops {
            var added = false
            for i in 0..<clusters.count {
                let clusterStops = clusters[i]
                let centroidLat = clusterStops.reduce(0.0) { $0 + $1.coordinate.latitude } / Double(clusterStops.count)
                let centroidLon = clusterStops.reduce(0.0) { $0 + $1.coordinate.longitude } / Double(clusterStops.count)
                
                let centroidLocation = CLLocation(latitude: centroidLat, longitude: centroidLon)
                let stopLocation = CLLocation(latitude: stop.coordinate.latitude, longitude: stop.coordinate.longitude)
                
                if stopLocation.distance(from: centroidLocation) < maxDistance {
                    clusters[i].append(stop)
                    added = true
                    break
                }
            }
            if !added {
                clusters.append([stop])
            }
        }
        return clusters
    }

    nonisolated private func loadTracesFromCache() -> Bool {
        guard FileManager.default.fileExists(atPath: cacheURL.path) else { return false }
        let token = FlowPerformanceProfiler.beginInterval("LoadTracesCache")
        do {
            let data = try Data(contentsOf: cacheURL)
            let cached = try JSONDecoder().decode([CacheableLineTrace].self, from: data)
            let traces = cached.map { $0.toLineTrace() }
            guard traces.count >= 25 && traces.contains(where: { $0.id == "GPE_T1" }) else {
                print("🔄 Cache obsolète ou incomplet (\(traces.count) lignes), rechargement...")
                return false
            }
            let overlays = Self.buildOverlays(from: traces, isParis: true)
            print("✅ Loaded \(traces.count) lines and \(overlays.count) overlays directly from cache")
            
            DispatchQueue.main.async {
                for line in traces {
                    self.lineColorCache[line.name] = line.color
                }
                // Inject hardcoded fallback colors
                for (name, hex) in self.hardcodedColors {
                    if self.lineColorCache[name] == nil {
                        self.lineColorCache[name] = Color(hex: hex)
                    }
                }
                LiveVehiclePositionService.shared.syncMapLines(from: traces)
                guard self.activeCityLoaded == .paris else { return }
                self.lines = traces
                self.cachedOverlays = overlays
                self.overlaysRevision += 1
                if !self.allStations.isEmpty {
                    self.parisSnapshot = CityMapSnapshot(
                        lines: self.lines,
                        overlays: self.cachedOverlays,
                        allStations: self.allStations,
                        unmergedStations: self.unmergedStations,
                        majorHubs: self.majorHubs
                    )
                }
            }
            FlowPerformanceProfiler.endInterval(token, detail: "lines=\(traces.count),overlays=\(overlays.count)")
            return true
        } catch {
            FlowPerformanceProfiler.endInterval(token, detail: "error")
            print("⚠️ Cache read error: \(error)")
            return false
        }
    }

    nonisolated private func saveTracesToCache(_ traces: [LineTrace]) {
        let cacheable = traces.map { CacheableLineTrace(from: $0) }
        do {
            let data = try JSONEncoder().encode(cacheable)
            try data.write(to: cacheURL)
            print("✅ Saved \(traces.count) lines to cache")
        } catch {
            print("⚠️ Cache write error: \(error)")
        }
    }

    func loadPreviewMockData() {
        guard ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" else { return }
        let metro1Color = Color(hex: "FFCD00")
        let metro4Color = Color(hex: "CF009E")
        let metro14Color = Color(hex: "662583")
        let rerAColor = Color(hex: "E3051C")
        
        self.lineColorCache["1"] = metro1Color
        self.lineColorCache["4"] = metro4Color
        self.lineColorCache["14"] = metro14Color
        self.lineColorCache["A"] = rerAColor
        
        let l1 = StationLine(name: "1", type: .metro)
        let l4 = StationLine(name: "4", type: .metro)
        let l14 = StationLine(name: "14", type: .metro)
        let rera = StationLine(name: "A", type: .rer)
        
        let sampleStations: [MapStation] = [
            MapStation(
                id: "mock_chatelet",
                name: "Châtelet - Les Halles",
                coordinate: CLLocationCoordinate2D(latitude: 48.8584, longitude: 2.3475),
                platforms: [],
                isHub: true,
                mainType: .metro,
                lines: [l1, l4, l14, rera],
                city: "Paris"
            ),
            MapStation(
                id: "mock_gdl",
                name: "Gare de Lyon",
                coordinate: CLLocationCoordinate2D(latitude: 48.8448, longitude: 2.3735),
                platforms: [],
                isHub: true,
                mainType: .metro,
                lines: [l1, l14, rera],
                city: "Paris"
            ),
            MapStation(
                id: "mock_bastille",
                name: "Bastille",
                coordinate: CLLocationCoordinate2D(latitude: 48.8531, longitude: 2.3698),
                platforms: [],
                isHub: true,
                mainType: .metro,
                lines: [l1],
                city: "Paris"
            ),
            MapStation(
                id: "mock_hotel_de_ville",
                name: "Hôtel de Ville",
                coordinate: CLLocationCoordinate2D(latitude: 48.8574, longitude: 2.3524),
                platforms: [],
                isHub: false,
                mainType: .metro,
                lines: [l1],
                city: "Paris"
            ),
            MapStation(
                id: "mock_palais_royal",
                name: "Palais Royal - Musée du Louvre",
                coordinate: CLLocationCoordinate2D(latitude: 48.8625, longitude: 2.3364),
                platforms: [],
                isHub: false,
                mainType: .metro,
                lines: [l1],
                city: "Paris"
            ),
            MapStation(
                id: "mock_concorde",
                name: "Concorde",
                coordinate: CLLocationCoordinate2D(latitude: 48.8656, longitude: 2.3212),
                platforms: [],
                isHub: true,
                mainType: .metro,
                lines: [l1],
                city: "Paris"
            ),
            MapStation(
                id: "mock_st_michel",
                name: "Saint-Michel Notre-Dame",
                coordinate: CLLocationCoordinate2D(latitude: 48.8534, longitude: 2.3444),
                platforms: [],
                isHub: true,
                mainType: .metro,
                lines: [l4],
                city: "Paris"
            ),
            MapStation(
                id: "mock_odeon",
                name: "Odéon",
                coordinate: CLLocationCoordinate2D(latitude: 48.8522, longitude: 2.3386),
                platforms: [],
                isHub: false,
                mainType: .metro,
                lines: [l4],
                city: "Paris"
            ),
            MapStation(
                id: "mock_st_germain",
                name: "Saint-Germain-des-Prés",
                coordinate: CLLocationCoordinate2D(latitude: 48.8538, longitude: 2.3333),
                platforms: [],
                isHub: false,
                mainType: .metro,
                lines: [l4],
                city: "Paris"
            ),
            MapStation(
                id: "mock_montparnasse",
                name: "Montparnasse - Bienvenüe",
                coordinate: CLLocationCoordinate2D(latitude: 48.8421, longitude: 2.3219),
                platforms: [],
                isHub: true,
                mainType: .metro,
                lines: [l4],
                city: "Paris"
            ),
            MapStation(
                id: "mock_st_lazare",
                name: "Gare Saint-Lazare",
                coordinate: CLLocationCoordinate2D(latitude: 48.8756, longitude: 2.3256),
                platforms: [],
                isHub: true,
                mainType: .metro,
                lines: [l14],
                city: "Paris"
            ),
            MapStation(
                id: "mock_etoile",
                name: "Charles de Gaulle - Étoile",
                coordinate: CLLocationCoordinate2D(latitude: 48.8738, longitude: 2.2950),
                platforms: [],
                isHub: true,
                mainType: .metro,
                lines: [l1, rera],
                city: "Paris"
            ),
            MapStation(
                id: "mock_defense",
                name: "La Défense",
                coordinate: CLLocationCoordinate2D(latitude: 48.8918, longitude: 2.2378),
                platforms: [],
                isHub: true,
                mainType: .rer,
                lines: [l1, rera],
                city: "Puteaux"
            ),
            MapStation(
                id: "mock_nation",
                name: "Nation",
                coordinate: CLLocationCoordinate2D(latitude: 48.8484, longitude: 2.3959),
                platforms: [],
                isHub: true,
                mainType: .metro,
                lines: [l1, rera],
                city: "Paris"
            )
        ]
        
        self.allStations = sampleStations
        self.unmergedStations = sampleStations
        self.visibleStations = sampleStations
        self.majorHubs = sampleStations.filter { $0.isHub }
        
        let m1Coords = [
            CLLocationCoordinate2D(latitude: 48.8918, longitude: 2.2378),
            CLLocationCoordinate2D(latitude: 48.8738, longitude: 2.2950),
            CLLocationCoordinate2D(latitude: 48.8656, longitude: 2.3212),
            CLLocationCoordinate2D(latitude: 48.8625, longitude: 2.3364),
            CLLocationCoordinate2D(latitude: 48.8584, longitude: 2.3475),
            CLLocationCoordinate2D(latitude: 48.8574, longitude: 2.3524),
            CLLocationCoordinate2D(latitude: 48.8531, longitude: 2.3698),
            CLLocationCoordinate2D(latitude: 48.8448, longitude: 2.3735),
            CLLocationCoordinate2D(latitude: 48.8484, longitude: 2.3959)
        ]
        let m4Coords = [
            CLLocationCoordinate2D(latitude: 48.8809, longitude: 2.3553),
            CLLocationCoordinate2D(latitude: 48.8697, longitude: 2.3537),
            CLLocationCoordinate2D(latitude: 48.8584, longitude: 2.3475),
            CLLocationCoordinate2D(latitude: 48.8534, longitude: 2.3444),
            CLLocationCoordinate2D(latitude: 48.8522, longitude: 2.3386),
            CLLocationCoordinate2D(latitude: 48.8538, longitude: 2.3333),
            CLLocationCoordinate2D(latitude: 48.8421, longitude: 2.3219)
        ]
        let m14Coords = [
            CLLocationCoordinate2D(latitude: 48.8756, longitude: 2.3256),
            CLLocationCoordinate2D(latitude: 48.8584, longitude: 2.3475),
            CLLocationCoordinate2D(latitude: 48.8448, longitude: 2.3735)
        ]
        let rerACoords = [
            CLLocationCoordinate2D(latitude: 48.8918, longitude: 2.2378),
            CLLocationCoordinate2D(latitude: 48.8738, longitude: 2.2950),
            CLLocationCoordinate2D(latitude: 48.8584, longitude: 2.3475),
            CLLocationCoordinate2D(latitude: 48.8448, longitude: 2.3735),
            CLLocationCoordinate2D(latitude: 48.8484, longitude: 2.3959)
        ]
        
        let p1 = ColoredPolyline(coordinates: m1Coords, count: m1Coords.count)
        p1.color = MapPlatformColor(metro1Color)
        p1.lineName = "1"
        p1.type = .metro
        
        let p4 = ColoredPolyline(coordinates: m4Coords, count: m4Coords.count)
        p4.color = MapPlatformColor(metro4Color)
        p4.lineName = "4"
        p4.type = .metro
        
        let p14 = ColoredPolyline(coordinates: m14Coords, count: m14Coords.count)
        p14.color = MapPlatformColor(metro14Color)
        p14.lineName = "14"
        p14.type = .metro
        
        let pra = ColoredPolyline(coordinates: rerACoords, count: rerACoords.count)
        pra.color = MapPlatformColor(rerAColor)
        pra.lineName = "A"
        pra.type = .rer
        
        self.cachedOverlays = [p1, p4, p14, pra]
        
        let t1 = LineTrace(id: "1", name: "1", color: metro1Color, polylines: [p1], type: .metro)
        let t4 = LineTrace(id: "4", name: "4", color: metro4Color, polylines: [p4], type: .metro)
        let t14 = LineTrace(id: "14", name: "14", color: metro14Color, polylines: [p14], type: .metro)
        let tra = LineTrace(id: "A", name: "A", color: rerAColor, polylines: [pra], type: .rer)
        self.lines = [t1, t4, t14, tra]
    }

    func loadData() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" {
            let tracesLoaded = self.loadTracesFromCache()
            let stationsLoaded = self.loadStationsFromCache()
            if !tracesLoaded || !stationsLoaded || self.allStations.isEmpty {
                self.loadPreviewMockData()
            }
            loadingProgress = 1.0
            return
        }
        #endif
        let targetCity = CityManager.shared.activeCity
        if targetCity != .paris {
            reloadForCity(targetCity)
            return
        }
        loadParisData()
    }

    /// Recharge complètement la carte pour une nouvelle ville française.
    func reloadForCity(_ city: FlowCityId) {
        if city == activeCityLoaded && !lines.isEmpty && !cachedOverlays.isEmpty && !allStations.isEmpty {
            return
        }

        cityLoadGeneration &+= 1
        let expectedGen = cityLoadGeneration

        regionalColorsLock.lock()
        activeCityCode = city
        if city == .paris {
            regionalColorHexByKey.removeAll()
        }
        regionalColorsLock.unlock()

        activeCityLoaded = city
        isLoadingData = false

        if city == .paris {
            if let snap = parisSnapshot, !snap.overlays.isEmpty, !snap.allStations.isEmpty {
                lines = snap.lines
                cachedOverlays = snap.overlays
                allStations = snap.allStations
                unmergedStations = snap.unmergedStations
                visibleStations = snap.allStations
                majorHubs = snap.majorHubs
                colorsRevision += 1
                overlaysRevision += 1
                stationsRevision += 1
                loadingProgress = 1.0
                isLoadingData = false
                LiveVehiclePositionService.shared.syncMapLines(from: snap.lines)
                LiveVehiclePositionService.shared.prefetchLiveTrainsIfNeeded(for: .paris)
                return
            }

            lines = []
            cachedOverlays = []
            allStations = []
            unmergedStations = []
            visibleStations = []
            majorHubs = []
            colorsRevision += 1
            overlaysRevision += 1
            stationsRevision += 1
            loadParisData()
            return
        }

        if let snap = regionalSnapshots[city], !snap.overlays.isEmpty, !snap.allStations.isEmpty {
            lines = snap.lines
            cachedOverlays = snap.overlays
            allStations = snap.allStations
            unmergedStations = snap.unmergedStations
            visibleStations = snap.allStations
            majorHubs = snap.majorHubs
            colorsRevision += 1
            overlaysRevision += 1
            stationsRevision += 1
            loadingProgress = 1.0
            isLoadingData = false
            LiveVehiclePositionService.shared.syncMapLines(from: snap.lines)
            LiveVehiclePositionService.shared.prefetchLiveTrainsIfNeeded(for: city)
            return
        }

        isLoadingData = true
        loadingProgress = 0.25

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            guard let payload = RegionalTransitService.shared.loadPayload(for: city) else {
                await MainActor.run {
                    guard self.cityLoadGeneration == expectedGen else { return }
                    self.isLoadingData = false
                    self.loadingProgress = 1.0
                }
                return
            }

            var colorMap: [String: String] = [:]
            var rawTraces: [LineTrace] = []
            for lineDTO in payload.lines {
                let type = RegionalTransitService.mapMode(lineDTO.mode)
                let cleanHex = lineDTO.colorHex.replacingOccurrences(of: "#", with: "").uppercased()
                let upperCode = lineDTO.code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                colorMap["\(type.rawValue):\(upperCode)"] = cleanHex
                colorMap[upperCode] = cleanHex

                let mkPolylines = lineDTO.polylines.compactMap { coords -> MKPolyline? in
                    let clCoords = coords.compactMap { pair -> CLLocationCoordinate2D? in
                        guard pair.count >= 2 else { return nil }
                        return CLLocationCoordinate2D(latitude: pair[1], longitude: pair[0])
                    }
                    guard clCoords.count >= 2 else { return nil }
                    return MKPolyline(coordinates: clCoords, count: clCoords.count)
                }
                guard !mkPolylines.isEmpty else { continue }
                rawTraces.append(
                    LineTrace(
                        id: lineDTO.id,
                        name: lineDTO.code,
                        color: Color(hex: cleanHex),
                        polylines: mkPolylines,
                        type: type
                    )
                )
            }

            self.regionalColorsLock.lock()
            if self.activeCityCode == city {
                self.regionalColorHexByKey = colorMap
            }
            self.regionalColorsLock.unlock()

            // Ajout des tracés ferroviaires SNCF RFN autour de la métropole
            let railTraces = Self.loadSNCFRailTraces(near: city.defaultCenter, radiusDeg: 0.45)
            rawTraces.append(contentsOf: railTraces)

            let sortedTraces = rawTraces.sorted { $0.type.priority < $1.type.priority }
            let offsetLines = MapDataService.applyParallelCorridorOffsets(
                to: sortedTraces,
                snapToCorridorCenter: true,
                useScreenSpaceLanes: true
            )
            let overlays = MapDataService.buildOverlays(from: offsetLines, isParis: false)

            var rawBuiltStations: [MapStation] = []
            rawBuiltStations.reserveCapacity(payload.stations.count)
            for stDTO in payload.stations {
                let stationLines: [StationLine] = stDTO.lines.map { ref in
                    StationLine(name: ref.code, type: RegionalTransitService.mapMode(ref.mode))
                }
                let mainType = stationLines.max(by: { $0.type.priority < $1.type.priority })?.type ?? .tram
                let coord = CLLocationCoordinate2D(latitude: stDTO.lat, longitude: stDTO.lon)
                let platforms: [StopPoint] = if !stDTO.stopIds.isEmpty {
                    stDTO.stopIds.enumerated().map { idx, sid in
                        let sLine = stationLines.isEmpty
                            ? StationLine(name: "", type: mainType)
                            : stationLines[idx % stationLines.count]
                        return StopPoint(
                            id: "regional:\(city.rawValue):\(sid)",
                            stopAreaId: stDTO.id,
                            name: stDTO.name,
                            coordinate: coord,
                            type: sLine.type,
                            lineName: sLine.name
                        )
                    }
                } else {
                    stationLines.map { sLine in
                        let sid = "\(stDTO.id)_\(sLine.type.rawValue)_\(sLine.name)"
                        return StopPoint(
                            id: "regional:\(city.rawValue):\(sid)",
                            stopAreaId: stDTO.id,
                            name: stDTO.name,
                            coordinate: coord,
                            type: sLine.type,
                            lineName: sLine.name
                        )
                    }
                }
                let isHub = stationLines.count >= 2 || (stDTO.uicCode != nil && !stDTO.uicCode!.isEmpty)
                rawBuiltStations.append(
                    MapStation(
                        id: stDTO.id,
                        name: stDTO.name,
                        coordinate: coord,
                        platforms: platforms,
                        isHub: isHub,
                        mainType: mainType,
                        lines: stationLines,
                        city: payload.name,
                        uicCode: stDTO.uicCode,
                        cityId: city
                    )
                )
            }
            let mergedRegionalStations = MapDataService.mergeNearbySameNameBusStations(
                rawBuiltStations,
                maxDistanceMeters: 160.0
            )
            let builtStations = MapDataService.snapStationsToPolylines(
                mergedRegionalStations,
                lines: offsetLines,
                platformLookup: [:],
                includeBusLines: true
            )

            await MainActor.run {
                let snapshot = CityMapSnapshot(
                    lines: offsetLines,
                    overlays: overlays,
                    allStations: builtStations,
                    unmergedStations: builtStations,
                    majorHubs: builtStations.filter { $0.isHub }
                )
                self.regionalSnapshots[city] = snapshot

                guard self.cityLoadGeneration == expectedGen, self.activeCityLoaded == city else {
                    return
                }

                self.lines = offsetLines
                self.cachedOverlays = overlays
                self.unmergedStations = builtStations
                self.allStations = builtStations
                self.visibleStations = builtStations
                self.majorHubs = snapshot.majorHubs
                self.colorsRevision += 1
                self.overlaysRevision += 1
                self.stationsRevision += 1
                self.loadingProgress = 1.0
                self.isLoadingData = false
                LiveVehiclePositionService.shared.syncMapLines(from: offsetLines)
                LiveVehiclePositionService.shared.prefetchLiveTrainsIfNeeded(for: city)
                print("✅ [MapDataService] Réseau \(city.displayName) chargé: \(offsetLines.count) lignes, \(builtStations.count) stations")
            }
        }
    }

    nonisolated private static func loadSNCFRailTraces(near center: CLLocationCoordinate2D, radiusDeg: Double) -> [LineTrace] {
        let candidates: [URL?] = [
            Bundle.main.url(forResource: "sncf_rail_lines", withExtension: "json"),
            Bundle.main.url(forResource: "sncf_rail_lines", withExtension: "json", subdirectory: "Data"),
            Bundle.main.url(forResource: "sncf_rail_lines", withExtension: "json", subdirectory: "Flow/Data")
        ]
        guard let url = candidates.compactMap({ $0 }).first,
              let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(SNCFRailLinesPayload.self, from: data) else {
            return []
        }

        let minLat = center.latitude - radiusDeg
        let maxLat = center.latitude + radiusDeg
        let minLon = center.longitude - radiusDeg
        let maxLon = center.longitude + radiusDeg

        var traces: [LineTrace] = []
        for line in payload.lines {
            guard line.bbox.count == 4 else { continue }
            let bMinLat = line.bbox[0], bMinLon = line.bbox[1], bMaxLat = line.bbox[2], bMaxLon = line.bbox[3]
            guard bMaxLat >= minLat && bMinLat <= maxLat && bMaxLon >= minLon && bMinLon <= maxLon else { continue }

            let mkPolylines = line.polylines.compactMap { coords -> MKPolyline? in
                let clCoords = coords.compactMap { pair -> CLLocationCoordinate2D? in
                    guard pair.count >= 2 else { return nil }
                    let lat = pair[1], lon = pair[0]
                    guard lat >= minLat - 0.15 && lat <= maxLat + 0.15 && lon >= minLon - 0.15 && lon <= maxLon + 0.15 else {
                        return nil
                    }
                    return CLLocationCoordinate2D(latitude: lat, longitude: lon)
                }
                guard clCoords.count >= 2 else { return nil }
                return MKPolyline(coordinates: clCoords, count: clCoords.count)
            }
            guard !mkPolylines.isEmpty else { continue }
            traces.append(
                LineTrace(
                    id: "sncf_rfn_\(line.code)",
                    name: "TER/TGV",
                    color: Color(hex: line.colorHex),
                    polylines: mkPolylines,
                    type: .train
                )
            )
        }
        return traces
    }

    private func loadParisData() {
        guard !isLoadingData && (allStations.isEmpty || cachedOverlays.isEmpty) else { return }
        isLoadingData = true
        loadingProgress = 0.0
        
        let container = SwiftDataStack.shared.container
        
        let appVersion = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        let cachedVersion = UserDefaults.standard.string(forKey: "cached_data_version")
        let tracesVersion = "v18_corridor_original_track_align"
        let cachedTracesVersion = UserDefaults.standard.string(forKey: "cached_traces_version")
        let buildStamp = Self.currentBuildFingerprint()
        let cachedBuildStamp = UserDefaults.standard.string(forKey: "cached_build_stamp")
        if cachedVersion != appVersion || cachedTracesVersion != tracesVersion || cachedBuildStamp != buildStamp {
            print("🔄 Nouvelle version de l'application, du build ou des tracés détectée (\(cachedVersion ?? "aucune") -> \(appVersion), \(cachedTracesVersion ?? "aucune") -> \(tracesVersion), \(cachedBuildStamp ?? "aucun") -> \(buildStamp)). Purge du cache...")
            try? FileManager.default.removeItem(at: cacheURL)
            try? FileManager.default.removeItem(at: stationsCacheURL)
            UserDefaults.standard.set(appVersion, forKey: "cached_data_version")
            UserDefaults.standard.set(tracesVersion, forKey: "cached_traces_version")
            UserDefaults.standard.set(buildStamp, forKey: "cached_build_stamp")
        }

        let loadToken = FlowPerformanceProfiler.beginInterval("MapDataLoad")
        DispatchQueue.global(qos: .userInitiated).async {
            // Tenter le chargement depuis le cache unifié
            let tracesLoaded = self.loadTracesFromCache()
            let stationsLoaded = self.loadStationsFromCache()
            
            if tracesLoaded && stationsLoaded {
                print("⚡️ Unified cache hit! Chargement instantané réussi.")
                FlowPerformanceProfiler.endInterval(loadToken, detail: "CacheHit")
                DispatchQueue.main.async {
                    self.loadingProgress = 1.0
                    self.isLoadingData = false
                }
                return
            }
            
            // Sinon, chargement froid complet
            print("⏳ Unified cache miss. Démarrage du chargement froid...")
            FlowPerformanceProfiler.endInterval(loadToken, detail: "ColdLoadStart")
            self.preloadBusColors()
            // S'assurer que les caches partiels sont nettoyés pour éviter des états incohérents
            try? FileManager.default.removeItem(at: self.cacheURL)
            try? FileManager.default.removeItem(at: self.stationsCacheURL)
            
            let baseTraces = self.loadTracesCold()
            DispatchQueue.main.async {
                MapDataService.shared.loadingProgress = 0.2
            }
            let additionalTraces = self.loadAdditionalTracesCold()  // Chargement du Câble 1 depuis le CSV
            let allBaseLines = baseTraces + additionalTraces
            DispatchQueue.main.async {
                self.lines = allBaseLines
                for line in allBaseLines {
                    self.lineColorCache[line.name] = line.color
                }
                for (name, hex) in self.hardcodedColors {
                    if self.lineColorCache[name] == nil {
                        self.lineColorCache[name] = Color(hex: hex)
                    }
                }
                MapDataService.shared.loadingProgress = 0.3
                print("✅ \(allBaseLines.count) lignes de base engagées sur le MainActor.")
            }
            self.loadStopsCold(container: container)
        }
    }

    private let hardcodedColors: [String: String] = [
        "A": "E3051C", "B": "5291CE", "C": "FFCE00", "D": "00814F", "E": "C04191",
        "H": "8D5E2A", "J": "D5C900", "K": "9F9825", "L": "CEADD2", "N": "00A88F",
        "P": "F28E42", "R": "F3A4BA", "U": "B90845", "V": "9F9825",
        "1": "FFCE00", "2": "0064B0", "3": "9F9825", "3bis": "98D4E2", "3BIS": "98D4E2", "4": "C04191",
        "5": "F28E42", "6": "83C491", "7": "F3A4BA", "7bis": "83C491", "7BIS": "83C491", "8": "CEADD2",
        "9": "D5C900", "10": "E3B32A", "11": "8D5E2A", "12": "00814F", "13": "98D4E2",
        "14": "662483", "15": "B90845", "16": "F3A4BA", "17": "D5C900", "18": "00A88F",
    ]

    nonisolated static func resourceURL(named name: String, withExtension ext: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: ext)
            ?? Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "Data") {
            return url
        }
        for bundle in Bundle.allBundles {
            if let url = bundle.url(forResource: name, withExtension: ext)
                ?? bundle.url(forResource: name, withExtension: ext, subdirectory: "Data") {
                return url
            }
        }
        let fallback = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Models
            .deletingLastPathComponent() // Flow
            .appendingPathComponent("Data/\(name).\(ext)")
        if FileManager.default.fileExists(atPath: fallback.path) {
            return fallback
        }
        return nil
    }

    nonisolated private func loadTracesCold(fromFile fileURL: URL? = nil) -> [LineTrace] {
        // Cache miss - parse from GeoJSON
        struct Feature: Codable {
            let geometry: Geometry
            let properties: Properties
        }

        struct Geometry: Codable {
            let coordinates: [[Double]]  // LineString: array de points [lon, lat]
            let type: String
        }

        struct Properties: Codable {
            let res_com: String  // Nom de la ligne (ex: "METRO 1", "RER A", "TRAM 3a")
            let colourweb_hexa: String?  // Couleur hex
            let mode: String?  // Type de transport
        }

        struct FeatureCollection: Codable {
            let features: [Feature]
        }

        // Charger le fichier réseau unifié
        guard let url = fileURL ?? Self.resourceURL(named: "traces-du-reseau-ferre-idf", withExtension: "geojson") else {
            print("⚠️ Fichier traces-du-reseau-ferre-idf.geojson non trouvé")
            return []
        }

        do {
            let data = try Data(contentsOf: url)
            let collection = try JSONDecoder().decode(FeatureCollection.self, from: data)

            print(
                "📊 Parsing traces-du-reseau-ferre-idf.geojson: \(collection.features.count) features"
            )

            // Dictionnaire pour regrouper par nom de ligne ET type
            // Clé: "TYPE_NOM" (ex: "METRO_7", "TRAM_7") pour éviter les conflits de couleur
            var lineGroups:
                [String: (color: String, type: String, lineName: String, polylines: [MKPolyline])] =
                    [:]

            for feature in collection.features {
                let fullName = feature.properties.res_com

                // Extraire le nom court de la ligne (ex: "METRO 1" -> "1", "RER A" -> "A")
                let components = fullName.components(separatedBy: " ")
                guard components.count >= 2 else { continue }

                let lineType = components[0]  // "METRO", "RER", "TRAM", "TRAIN"
                let lineName = components[1...].joined(separator: " ")  // "1", "A", "3a", etc.

                // Filtrer les lignes non IDF
                if fullName.contains("CDGVAL") || fullName.contains("ORLYVAL") {
                    continue
                }

                // Filtrer pour ne garder QUE Métro, RER, Tram et Transilien (H, J, K, L, N, P, R, U, V)
                // Tout ce qui est "TRAIN" ou "TER" générique non-Transilien dégage.
                let allowedTransiliens = ["H", "J", "K", "L", "N", "P", "R", "U", "V"]

                if lineType == "TRAIN" || lineType == "TER" {
                    if !allowedTransiliens.contains(lineName) {
                        continue
                    }
                }

                // Récupérer la couleur (priorité au hardcodé pour garantir les couleurs officielles)
                var hexColor = ""
                if lineType != "TRAM", let hardColor = hardcodedColors[lineName.uppercased()] {
                    hexColor = hardColor
                } else {
                    hexColor = feature.properties.colourweb_hexa ?? ""
                    hexColor = hexColor.replacingOccurrences(of: "#", with: "")
                }

                // Convertir le LineString en MKPolyline
                let coords = feature.geometry.coordinates.compactMap {
                    point -> CLLocationCoordinate2D? in
                    guard point.count >= 2 else { return nil }
                    return CLLocationCoordinate2D(latitude: point[1], longitude: point[0])
                }

                guard !coords.isEmpty else { continue }
                let polyline = MKPolyline(coordinates: coords, count: coords.count)

                // Clé unique par type ET nom pour éviter les conflits (TRAM 7 vs METRO 7)
                let groupKey = "\(lineType)_\(lineName)"

                // Regrouper par clé unique
                if var existing = lineGroups[groupKey] {
                    existing.polylines.append(polyline)
                    lineGroups[groupKey] = existing
                } else {
                    lineGroups[groupKey] = (
                        color: hexColor, type: lineType, lineName: lineName, polylines: [polyline]
                    )
                }
            }

            // Créer les LineTrace à partir des groupes
            var newLines: [LineTrace] = []

            for (_, group) in lineGroups {
                guard !group.polylines.isEmpty else { continue }

                let type = self.mapTransportType(group.type, lineName: group.lineName)
                let finalName = (type == .tram && !group.lineName.uppercased().hasPrefix("T")) ? "T\(group.lineName)" : group.lineName
                let color = resolveLineColor(finalName, type: type)

                let line = LineTrace(
                    id: UUID().uuidString, name: finalName, color: color,
                    polylines: Self.stitchAndSmoothPolylines(group.polylines, transportType: type), type: type)
                newLines.append(line)

                // Debug spécifique
                if ["1", "A", "B", "E", "N", "3a", "7"].contains(group.lineName) {
                    print(
                        "🎨 Loaded \(group.type) \(group.lineName): #\(group.color) avec \(group.polylines.count) segments"
                    )
                }
            }

            print(
                "✅ \(newLines.count) lignes chargées avec tracés réels détaillés (courbes du réseau ferré)"
            )
            return newLines

        } catch {
            print("❌ Erreur parsing réseau ferré: \(error)")
            return []
        }
    }

    private func importBusStopsViaActor() async {
        print("🚌 [Bus Import] Démarrage de l'import des arrêts de bus via ModelActor...")
        guard let url = Bundle.main.url(forResource: "arrets-lignes-2", withExtension: "csv") else {
            print("⚠️ [Bus Import] Fichier arrets-lignes-2.csv introuvable.")
            return
        }
        
        let container = SwiftDataStack.shared.container
        let importer = TransportDataImporter(modelContainer: container)
        
        do {
            try await importer.importBusStops(csvUrl: url)
            UserDefaults.standard.set(true, forKey: "didImportBusStops_SwiftData_v3")
            print("✅ [Bus Import] Importation via ModelActor terminée avec succès !")
        } catch {
            print("❌ [Bus Import] Erreur lors de l'import via ModelActor: \(error)")
        }
    }

    nonisolated private func loadStopsCold(container: ModelContainer) {
        let context = ModelContext(container)

        // Import des bus en arrière-plan si pas encore fait
        let didImportBus = UserDefaults.standard.bool(forKey: "didImportBusStops_SwiftData_v3")
        if !didImportBus {
            Task {
                await self.importBusStopsViaActor()
            }
        }

        // Migration de l'ancien CSV vers le nouveau JSON
        let didMigrate = UserDefaults.standard.bool(forKey: "didMigrateToJSONStations_SwiftData_v2")
        if !didMigrate {
            print("🔄 Première exécution avec JSON : purge de la base locale...")
            self.clearStopPoints(in: context)
            UserDefaults.standard.set(true, forKey: "didMigrateToJSONStations_SwiftData_v2")
        }

        do {
            let fetchDescriptor = FetchDescriptor<StopPointModel>(
                predicate: #Predicate<StopPointModel> { $0.type != "Bus" }
            )
            let count = try context.fetchCount(fetchDescriptor)
            if count > 0 {
                print("💾 Chargement des arrêts depuis SwiftData (\(count) entités)...")
                let models = try context.fetch(fetchDescriptor)
                if let first = models.first, !first.id.isEmpty, !first.name.isEmpty {
                    self.processEntities(models)
                } else {
                    print("⚠️ Données SwiftData invalides, rechargement JSON...")
                    self.clearStopPoints(in: context)
                    self.loadStopsFromJSON(container: container)
                }
            } else {
                print("📂 SwiftData vide. Chargement depuis JSON...")
                self.loadStopsFromJSON(container: container)
            }
        } catch {
            print("❌ Erreur SwiftData: \(error)")
            self.loadStopsFromJSON(container: container)
        }
    }

    struct GeneralStationItem: Codable {
        struct GeoPoint2D: Codable {
            let lon: Double
            let lat: Double
        }
        let geo_point_2d: GeoPoint2D
        let nom_zdc: String?
        let nom_long: String?
        let res_com: String?
        let mode: String?
        let codeunique: Int?
        let objectid_1: Int?
        let id_ref_zdc: Int?
    }

    nonisolated private static func parseGeneralStationsFromJSON(url: URL? = nil) -> [String: [StopPoint]]? {
        guard let resolvedURL = url ?? resourceURL(
            named: "gares-et-stations-du-reseau-ferre-dile-de-france-donnee-generalisee",
            withExtension: "json"
        ) else {
            return nil
        }

        do {
            let data = try Data(contentsOf: resolvedURL)
            let items = try JSONDecoder().decode([GeneralStationItem].self, from: data)
            var groupedStops: [String: [StopPoint]] = [:]

            for item in items {
                guard let rawName = item.nom_long ?? item.nom_zdc,
                      let res_com = item.res_com else { continue }
                let name = cleanStationNameStatic(rawName)

                let lat = item.geo_point_2d.lat
                let lon = item.geo_point_2d.lon
                let coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
                let codeVal = item.codeunique ?? item.objectid_1 ?? Int.random(in: 100000...999999)
                let code = String(codeVal)

                let lineParts = res_com.split(separator: "/").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                let stopAreaIdVal = item.id_ref_zdc != nil ? "IDFM:\(item.id_ref_zdc!)" : ""

                for part in lineParts {
                    let lineName: String
                    let type: TransportType

                    if part.hasPrefix("METRO ") {
                        lineName = part.replacingOccurrences(of: "METRO ", with: "")
                        type = .metro
                    } else if part.hasPrefix("RER ") {
                        lineName = part.replacingOccurrences(of: "RER ", with: "")
                        type = .rer
                    } else if part.hasPrefix("TRAM ") {
                        lineName = part.replacingOccurrences(of: "TRAM ", with: "")
                        type = .tram
                    } else if part.hasPrefix("TRAIN ") {
                        lineName = part.replacingOccurrences(of: "TRAIN ", with: "")
                        type = .transilien
                    } else if part == "FUNICULAIRE MONTMARTRE" {
                        lineName = "Funi"
                        type = .metro
                    } else if part.hasPrefix("CABLE ") {
                        lineName = part.replacingOccurrences(of: "CABLE ", with: "")
                        type = .cable
                    } else if part == "ORLYVAL" {
                        lineName = "Orlyval"
                        type = .metro
                    } else if part == "CDGVAL" {
                        lineName = "Cdgval"
                        type = .metro
                    } else {
                        lineName = part
                        type = .transilien
                    }

                    let allowedTransiliens = ["H", "J", "K", "L", "N", "P", "R", "U", "V"]
                    if type == .transilien || type == .train {
                        if !allowedTransiliens.contains(lineName) && lineName != "TER" {
                            continue
                        }
                    }

                    let stopId = "\(code)_\(lineName)"
                    let stop = StopPoint(
                        id: stopId,
                        stopAreaId: stopAreaIdVal,
                        name: name,
                        coordinate: coordinate,
                        type: type,
                        lineName: lineName
                    )

                    let key = "\(name)_"
                    groupedStops[key, default: []].append(stop)
                }
            }
            return groupedStops
        } catch {
            print("❌ Erreur de lecture/décodage du JSON des stations: \(error)")
            return nil
        }
    }

    nonisolated private func loadStopsFromJSON(container: ModelContainer) {
        guard let groupedStops = Self.parseGeneralStationsFromJSON() else {
            print("⚠️ Fichier gares-et-stations-du-reseau-ferre-dile-de-france-donnee-generalisee.json introuvable ou illisible.")
            self.loadStopsFromCSV(container: container)
            return
        }

        let context = ModelContext(container)
        let totalStops = groupedStops.values.reduce(0) { $0 + $1.count }
        print("📊 Parsing gares-et-stations-du-reseau-ferre-dile-de-france-donnee-generalisee.json: \(totalStops) arrêts")

        for stops in groupedStops.values {
            for stop in stops {
                let model = StopPointModel(
                    id: stop.id,
                    stopAreaId: stop.stopAreaId,
                    city: "",
                    name: stop.name,
                    latitude: stop.coordinate.latitude,
                    longitude: stop.coordinate.longitude,
                    type: stop.type.rawValue,
                    lineName: stop.lineName
                )
                context.insert(model)
            }
        }

        if context.hasChanges {
            do {
                try context.save()
                print("✅ Sauvegarde SwiftData JSON terminée (\(totalStops) arrêts).")
            } catch {
                print("❌ Erreur sauvegarde SwiftData JSON: \(error)")
            }
        }

        DispatchQueue.global(qos: .userInitiated).async {
            self.finalizeStations(groupedStops)
        }
    }

    nonisolated private func clearStopPoints(in context: ModelContext) {
        do {
            try context.delete(model: StopPointModel.self, where: #Predicate<StopPointModel> { $0.type != "Bus" })
            try context.save()
            print("✅ StopPointModel cleared.")
        } catch {
            print("❌ Error clearing StopPointModel: \(error)")
        }
    }

    nonisolated private func clearBusStopPoints(in context: ModelContext) {
        do {
            try context.delete(model: StopPointModel.self, where: #Predicate<StopPointModel> { $0.type == "Bus" })
            try context.save()
            print("✅ Bus StopPointModel cleared.")
        } catch {
            print("❌ Error clearing Bus StopPointModel: \(error)")
        }
    }

    nonisolated private func loadStopsFromCSV(container: ModelContainer) {
        guard let url = Bundle.main.url(forResource: "arrets-lignes", withExtension: "csv") else {
            print("⚠️ Fichier Arrêts CSV introuvable.")
            return
        }

        do {
            let data = try String(contentsOf: url, encoding: .utf8)
            let rows = data.components(separatedBy: .newlines)

            var groupedStops: [String: [StopPoint]] = [:]
            let context = ModelContext(container)

            let totalRows = rows.count
            for (index, row) in rows.enumerated() where index > 0 {
                if index % 1000 == 0 {
                    let progress = 0.3 + 0.5 * (Double(index) / Double(totalRows))
                    DispatchQueue.main.async {
                        MapDataService.shared.loadingProgress = progress
                    }
                }
                let columns = self.parseCSVLine(row)
                if columns.count > 10 {
                    let rawName = columns[3]
                    let name = self.cleanStationName(rawName)
                    let lonStr = columns[4]
                    let latStr = columns[5]
                    let modeStr = columns[8]
                    let city = columns[10]

                    if modeStr == "Bus" { continue }

                    if let lat = Double(latStr), let lon = Double(lonStr) {
                        let coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)

                        let stopId = columns[2]
                        let rawLineName = columns[7]
                        let lineName = rawLineName.uppercased()
                            .replacingOccurrences(of: "RER", with: "")
                            .replacingOccurrences(of: "TRANSILIEN", with: "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)

                        let type = self.mapTransportType(modeStr, lineName: lineName)

                        let allowedTransiliens = ["H", "J", "K", "L", "N", "P", "R", "U", "V"]
                        if type == .transilien || type == .train {
                            if !allowedTransiliens.contains(lineName) {
                                continue
                            }
                        }

                        let stop = StopPoint(
                            id: stopId, stopAreaId: "", name: name, coordinate: coordinate,
                            type: type, lineName: lineName)

                        let key = "\(name)_\(city)"
                        groupedStops[key, default: []].append(stop)

                        let model = StopPointModel(
                            id: stopId,
                            stopAreaId: "",
                            city: city,
                            name: name,
                            latitude: lat,
                            longitude: lon,
                            type: type.rawValue,
                            lineName: lineName
                        )
                        context.insert(model)
                    }
                }
            }

            if context.hasChanges {
                do {
                    try context.save()
                    print("✅ Sauvegarde SwiftData terminée.")
                } catch {
                    print("❌ Erreur sauvegarde SwiftData: \(error)")
                }
            }

            DispatchQueue.global(qos: .userInitiated).async {
                self.finalizeStations(groupedStops)
            }

        } catch {
            print("❌ Erreur chargement arrêts CSV: \(error)")
        }
    }

    nonisolated private func processEntities(_ entities: [StopPointModel]) {
        var groupedStops: [String: [StopPoint]] = [:]

        let totalEntities = entities.count
        for (index, entity) in entities.enumerated() {
            if index % 500 == 0 {
                let progress = 0.3 + 0.5 * (Double(index) / Double(totalEntities))
                DispatchQueue.main.async {
                    MapDataService.shared.loadingProgress = progress
                }
            }
            let id = entity.id
            let rawName = entity.name
            let typeStr = entity.type
            let rawLineName = entity.lineName
            let city = entity.city

            let name = self.cleanStationName(rawName)

            let lineName = rawLineName.uppercased()
                .replacingOccurrences(of: "RER", with: "")
                .replacingOccurrences(of: "TRANSILIEN", with: "")
                .replacingOccurrences(of: "TRAIN", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let type = self.mapTransportType(typeStr, lineName: lineName)

            let coordinate = CLLocationCoordinate2D(
                latitude: entity.latitude, longitude: entity.longitude)
            let stop = StopPoint(
                id: id, stopAreaId: entity.stopAreaId, name: name, coordinate: coordinate,
                type: type, lineName: lineName)

            let key = "\(name)_\(city)"
            groupedStops[key, default: []].append(stop)
        }

        DispatchQueue.global(qos: .userInitiated).async {
            self.finalizeStations(groupedStops)
        }
    }

    @MainActor
    private func updateStationsOnMainActor(initialStations: [MapStation], finalStations: [MapStation]) {
        self.unmergedStations = initialStations
        self.allStations = finalStations
        self.visibleStations = finalStations  // Initialement tout
        self.majorHubs = finalStations.filter { $0.isHub }
        self.stationsRevision += 1
        self.loadingProgress = 0.9
        print("✅ \(finalStations.count) stations finales (après fusion des pôles).")
        
        // Charger les données du Grand Paris Express une fois les stations de base prêtes
        self.loadGrandParisExpressCold()
    }

    nonisolated private func finalizeStations(_ groupedStops: [String: [StopPoint]]) {
        let (initialStations, finalStations) = Self.buildMergedStations(from: groupedStops)
        Task { @MainActor in
            self.updateStationsOnMainActor(initialStations: initialStations, finalStations: finalStations)
        }
    }

    nonisolated private static func buildMergedStations(from groupedStops: [String: [StopPoint]]) -> (initial: [MapStation], merged: [MapStation]) {
        var initialStations: [MapStation] = []

        for (key, stops) in groupedStops {
            // Regrouper par proximité de 20m minimum
            let clusters = MapDataService.clusterStops(stops, maxDistance: 20.0)
            
            // Extraire la ville à partir de la clé
            let components = key.components(separatedBy: "_")
            let city = components.count > 1 ? components.last : nil

            for (clusterIndex, clusterStops) in clusters.enumerated() {
                guard let first = clusterStops.first else { continue }

                let isRepublique = first.name == "République"
                let center: CLLocationCoordinate2D
                if isRepublique {
                    center = CLLocationCoordinate2D(latitude: 48.8674, longitude: 2.3631)
                } else {
                    let totalLat = clusterStops.reduce(0.0) { $0 + $1.coordinate.latitude }
                    let totalLon = clusterStops.reduce(0.0) { $0 + $1.coordinate.longitude }
                    center = CLLocationCoordinate2D(
                        latitude: totalLat / Double(clusterStops.count),
                        longitude: totalLon / Double(clusterStops.count)
                    )
                }

                let mainType =
                    clusterStops.first { $0.type == .rer }?.type ?? clusterStops.first { $0.type == .metro }?.type
                    ?? clusterStops.first { $0.type == .transilien }?.type ?? first.type

                let uniqueLines = Set(clusterStops.map { StationLine(name: $0.lineName, type: $0.type) })
                let sortedLines = Array(uniqueLines).sorted { $0.name < $1.name }

                // ID unique pour chaque cluster s'il y en a plusieurs
                let stationId = clusters.count > 1 ? "\(first.id)_\(clusterIndex)" : first.id

                let station = MapStation(
                    id: stationId,
                    name: first.name,
                    coordinate: center,
                    platforms: clusterStops,
                    isHub: false,
                    mainType: mainType,
                    lines: sortedLines,
                    city: city
                )

                initialStations.append(station)
            }
        }

        var finalStations = mergeHubsStatic(initialStations)
        
        // Specific user request: add RER A, B, D to Les Halles
        for i in 0..<finalStations.count {
            if finalStations[i].name == "Les Halles" {
                var updatedLines = finalStations[i].lines
                let rerA = StationLine(name: "A", type: .rer)
                let rerB = StationLine(name: "B", type: .rer)
                let rerD = StationLine(name: "D", type: .rer)
                if !updatedLines.contains(where: { $0.name == "A" && $0.type == .rer }) {
                    updatedLines.append(rerA)
                }
                if !updatedLines.contains(where: { $0.name == "B" && $0.type == .rer }) {
                    updatedLines.append(rerB)
                }
                if !updatedLines.contains(where: { $0.name == "D" && $0.type == .rer }) {
                    updatedLines.append(rerD)
                }
                updatedLines.sort { a, b in
                    let priorityA = a.type.priority
                    let priorityB = b.type.priority
                    if priorityA != priorityB {
                        return priorityA > priorityB
                    }
                    return a.name.localizedStandardCompare(b.name) == .orderedAscending
                }
                
                var updatedPlatforms = finalStations[i].platforms
                if let chatelet = finalStations.first(where: { $0.name == "Châtelet" }) {
                    let rerPlatforms = chatelet.platforms.filter { $0.type == .rer }
                    for plat in rerPlatforms {
                        if !updatedPlatforms.contains(where: { $0.id == plat.id }) {
                            updatedPlatforms.append(plat)
                        }
                    }
                }
                
                finalStations[i] = MapStation(
                    id: finalStations[i].id,
                    name: finalStations[i].name,
                    coordinate: finalStations[i].coordinate,
                    platforms: updatedPlatforms,
                    isHub: finalStations[i].isHub,
                    mainType: .rer,
                    lines: updatedLines,
                    city: finalStations[i].city
                )
            }
        }

        return (initialStations, finalStations)
    }

    // Helper to get normalized base name for clustering comparison (bus-to-rail matching)
    nonisolated private func getNormalizedBaseName(_ name: String) -> String {
        Self.getNormalizedBaseNameStatic(name)
    }

    nonisolated private static func getNormalizedBaseNameStatic(_ name: String) -> String {
        // Replace long dashes with standard hyphens
        let cleanName = name
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "—", with: "-")
            .replacingOccurrences(of: "–", with: "-")
        
        // Split by " - " or "-" or "("
        let separators = [" - ", "-", "("]
        var base = cleanName
        for sep in separators {
            if let first = base.components(separatedBy: sep).first {
                base = first
            }
        }
        
        // Remove punctuation (like apostrophes), lowercase, and trim
        let allowedChars = CharacterSet.letters.union(CharacterSet.whitespaces)
        let filtered = base.unicodeScalars.filter { allowedChars.contains($0) }
        var result = String(String.UnicodeScalarView(filtered))
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        
        // Strip common prefixes/suffixes for transit node matching (e.g. "issy rer" -> "issy", "gare de lyon" -> "lyon")
        if result.hasPrefix("gare de ") {
            result = String(result.dropFirst(8))
        } else if result.hasPrefix("gare d") {
            result = String(result.dropFirst(6))
        }
        
        result = result
            .replacingOccurrences(of: " rer", with: "")
            .replacingOccurrences(of: " gare", with: "")
            .replacingOccurrences(of: " sncf", with: "")
            .replacingOccurrences(of: " metro", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        
        return result
    }

    nonisolated private static let articleWordsForMatching: Set<String> = [
        "de", "du", "des", "la", "le", "les", "et", "en", "sur", "sous", "aux", "au", "d", "l"
    ]

    /// Normalisation stricte du nom complet d'une station ferrée (sans tronquer au premier tiret `-`)
    /// pour éviter de fusionner des gares distinctes partageant un préfixe (ex: Saint-Lazare / Saint-Augustin,
    /// Nanterre-Préfecture / Nanterre - La Folie, Michel-Ange - Molitor / Michel-Ange - Auteuil).
    nonisolated static func normalizedRailStationName(_ name: String) -> String {
        var folded = name
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "—", with: "-")
            .replacingOccurrences(of: "–", with: "-")
            .folding(options: .diacriticInsensitive, locale: .current)
            .lowercased()

        if let regex = try? NSRegularExpression(pattern: "\\([^)]*\\)", options: []) {
            let range = NSRange(folded.startIndex..., in: folded)
            folded = regex.stringByReplacingMatches(in: folded, options: [], range: range, withTemplate: " ")
        }

        let cleaned = folded.replacingOccurrences(of: "[^a-z0-9]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var tokens = cleaned.split(separator: " ").map(String.init)
        if tokens.count >= 2 && tokens[0] == "gare" {
            if tokens[1] == "de" || tokens[1] == "d" || tokens[1] == "du" || tokens[1] == "des" {
                tokens.removeFirst(2)
            } else {
                tokens.removeFirst()
            }
        }
        let stripTokens: Set<String> = ["rer", "gare", "sncf", "metro", "tram"]
        let filtered = tokens.filter { !stripTokens.contains($0) }
        return (filtered.isEmpty ? tokens : filtered).joined(separator: " ")
    }

    nonisolated static func distinctiveNameWords(_ name: String) -> Set<String> {
        let norm = normalizedRailStationName(name)
        return Set(norm.split(separator: " ").map(String.init).filter {
            $0.count >= 2 && !articleWordsForMatching.contains($0)
        })
    }


    // Helper to get clean name for a merged hub
    nonisolated private func cleanHubName(_ name: String) -> String {
        Self.cleanHubNameStatic(name)
    }

    nonisolated private static func cleanHubNameStatic(_ name: String) -> String {
        let cleanName = name
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "—", with: "-")
            .replacingOccurrences(of: "–", with: "-")
        
        let separators = [" - ", "("]
        var base = cleanName
        for sep in separators {
            if let first = base.components(separatedBy: sep).first {
                base = first
            }
        }
        return base.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Helper to clean and reduce station names to their shortest/cleanest form
    nonisolated private func cleanStationName(_ name: String) -> String {
        Self.cleanStationNameStatic(name)
    }

    nonisolated private static func cleanStationNameStatic(_ name: String) -> String {
        var clean = name
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "—", with: "-")
            .replacingOccurrences(of: "–", with: "-")
        
        // 1. Supprimer les arrondissements (ex: " - 4ème Arrondissement", " 4e Arrondissement", " - 4e")
        if let regex = try? NSRegularExpression(pattern: "\\s*-\\s*\\d+(?:er|e|ème)?\\s*arrondissement.*", options: .caseInsensitive) {
            let range = NSRange(clean.startIndex..., in: clean)
            clean = regex.stringByReplacingMatches(in: clean, options: [], range: range, withTemplate: "")
        }
        if let regex = try? NSRegularExpression(pattern: "\\s+\\d+(?:er|e|ème)?\\s*arrondissement.*", options: .caseInsensitive) {
            let range = NSRange(clean.startIndex..., in: clean)
            clean = regex.stringByReplacingMatches(in: clean, options: [], range: range, withTemplate: "")
        }
        
        // 2. Simplifier "Hôtel de Ville de Paris" -> "Hôtel de Ville"
        if clean.lowercased().hasPrefix("hôtel de ville de paris") {
            clean = "Hôtel de Ville"
        }
        
        // 3. Traiter les barres obliques " / " décrivant des sous-noms secondaires (ex: "Auguste Perret / Cimetière Parisien de Thiais" -> "Auguste Perret")
        if clean.contains(" / ") {
            let parts = clean.components(separatedBy: " / ")
            if let first = parts.first, !first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                clean = first
            }
        }
        
        // 4. Supprimer les parenthèses de description (ex: "Aéroport CDG 1 (Terminal 3)" -> "Aéroport CDG 1")
        if let regex = try? NSRegularExpression(pattern: "\\s*\\(.*\\)", options: []) {
            let range = NSRange(clean.startIndex..., in: clean)
            clean = regex.stringByReplacingMatches(in: clean, options: [], range: range, withTemplate: "")
        }
        
        return clean.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Helper to create a single merged hub from a list of stations
    nonisolated private func createHub(from stations: [MapStation], name: String) -> MapStation {
        Self.createHubStatic(from: stations, name: name)
    }

    nonisolated private static func createHubStatic(from stations: [MapStation], name: String) -> MapStation {
        let allPlatforms = stations.flatMap { $0.platforms }
        
        // Prioritize structured rail/metro/gare platforms for centroid calculation to avoid skew from surrounding bus/tram stops
        let railPlatforms = allPlatforms.filter { $0.type == .rer || $0.type == .metro || $0.type == .transilien || $0.type == .train }
        let centroidPlatforms: [StopPoint]
        if !railPlatforms.isEmpty {
            centroidPlatforms = railPlatforms
        } else {
            let tramPlatforms = allPlatforms.filter { $0.type == .tram }
            if !tramPlatforms.isEmpty {
                centroidPlatforms = tramPlatforms
            } else {
                centroidPlatforms = allPlatforms
            }
        }
        
        // Centroïde
        let totalLat = centroidPlatforms.reduce(0.0) { $0 + $1.coordinate.latitude }
        let totalLon = centroidPlatforms.reduce(0.0) { $0 + $1.coordinate.longitude }
        let count = Double(max(1, centroidPlatforms.count))
        let center = CLLocationCoordinate2D(
            latitude: totalLat / count,
            longitude: totalLon / count
        )
        
        // Type principal
        let mainType: TransportType
        if allPlatforms.contains(where: { $0.type == .rer }) {
            mainType = .rer
        } else if allPlatforms.contains(where: { $0.type == .transilien || $0.type == .train }) {
            mainType = .transilien
        } else if allPlatforms.contains(where: { $0.type == .metro }) {
            mainType = .metro
        } else if allPlatforms.contains(where: { $0.type == .tram }) {
            mainType = .tram
        } else {
            mainType = allPlatforms.first?.type ?? .bus
        }
        
        // Agrégation unique des lignes
        let uniqueLines = Set(allPlatforms.map { StationLine(name: $0.lineName, type: $0.type) })
        let sortedLines = Array(uniqueLines).sorted { $0.name < $1.name }

        let city = stations.first(where: { $0.city != nil && !$0.city!.isEmpty })?.city
        
        return MapStation(
            id: stations.first?.id ?? UUID().uuidString,
            name: name,
            coordinate: center,
            platforms: allPlatforms,
            isHub: true,
            mainType: mainType,
            lines: sortedLines,
            city: city
        )
    }

    // Logique de fusion des pôles
    nonisolated private func mergeHubs(_ stations: [MapStation]) -> [MapStation] {
        Self.mergeHubsStatic(stations)
    }

    nonisolated private static func mergeHubsStatic(_ stations: [MapStation]) -> [MapStation] {
        var remainingStations = stations

        // 1. Définition des règles de fusion spécifiques (Nom du pôle -> Mots clés à chercher)
        let hubRules: [String: [String]] = [
            "Saint-Lazare": ["Saint-Lazare", "Haussmann Saint-Lazare"],
            "La Défense": ["La Défense"],
            "Gare du Nord": ["Gare du Nord", "Magenta"],
            "Gare de l'Est": ["Gare de l'Est"],
            "Montparnasse": ["Montparnasse"],
            "Châtelet": ["Châtelet"],
            "Nation": ["Nation"],
            "République": ["République"],
            "Bastille": ["Bastille"],
            "Issy - Val de Seine": ["Issy - Val de Seine", "Issy-Val de Seine"],
        ]

        var stationsToRemove: Set<String> = []
        var mergedHubs: [MapStation] = []

        for (hubName, keywords) in hubRules {
            // Trouver toutes les stations qui matchent les mots-clés
            let candidates = remainingStations.filter { station in
                if hubName == "Nation" && (station.name.localizedCaseInsensitiveContains("Assemblée") || station.name.localizedCaseInsensitiveContains("Nationale")) {
                    return false
                }
                if hubName == "République" && station.name.localizedCompare("République") != .orderedSame {
                    return false
                }
                if hubName == "Bastille" && station.name.localizedCompare("Bastille") != .orderedSame {
                    return false
                }
                if hubName == "La Défense" && station.name.localizedCaseInsensitiveContains("Esplanade") {
                    return false
                }

                return keywords.contains { keyword in
                    station.name.localizedCaseInsensitiveContains(keyword)
                }
            }

            if candidates.count > 1 {
                let hub = createHubStatic(from: candidates, name: hubName)
                mergedHubs.append(hub)
                candidates.forEach { stationsToRemove.insert($0.id) }
            }
        }

        // Retirer les stations fusionnées spécifiquement
        remainingStations.removeAll { stationsToRemove.contains($0.id) }

        // 2. Fusion générique des autres pôles basés sur le nom complet normalisé et la proximité géographique
        var finalStations: [MapStation] = mergedHubs
        var visited = Set<String>()
        let maxMergeDistance: CLLocationDistance = 350.0 // 350 mètres max pour un pôle

        for station in remainingStations {
            if visited.contains(station.id) { continue }

            let stationNormName = normalizedRailStationName(station.name)
            visited.insert(station.id)

            // Trouver les autres stations non visitées avec le même nom complet normalisé et proches géographiquement
            var cluster = [station]
            let candidates = remainingStations.filter { other in
                if visited.contains(other.id) { return false }

                let otherNormName = normalizedRailStationName(other.name)
                guard otherNormName == stationNormName else { return false }

                return approxMetersDistance(station.coordinate, other.coordinate) < maxMergeDistance
            }

            cluster.append(contentsOf: candidates)
            candidates.forEach { visited.insert($0.id) }

            // Règle : ne pas fusionner si le pôle contient seulement 2 arrêts (ex: arrêts de bus opposés comme Roger Salengro)
            // SAUF si au moins l'un d'eux est un métro, RER, tram ou train (pour fusionner le bus et le rail au même pôle).
            let hasRailOrTram = cluster.contains { stat in
                stat.mainType == .metro || stat.mainType == .rer || stat.mainType == .tram || stat.mainType == .transilien || stat.mainType == .train
            }
            
            if cluster.count == 2 && !hasRailOrTram {
                finalStations.append(contentsOf: cluster)
            } else if cluster.count >= 3 || (cluster.count == 2 && hasRailOrTram) {
                let cleanName = cleanHubNameStatic(station.name)
                let mergedHub = createHubStatic(from: cluster, name: cleanName)
                finalStations.append(mergedHub)
            } else {
                finalStations.append(station)
            }
        }

        // Post-process to ensure all multi-line rail stations are marked as hubs
        let processedStations = finalStations.map { station in
            let railLineCount = station.lines.filter { $0.type != .bus && $0.type != .cable }.count
            if railLineCount >= 2 && !station.isHub {
                return MapStation(
                    id: station.id,
                    name: station.name,
                    coordinate: station.coordinate,
                    platforms: station.platforms,
                    isHub: true,
                    mainType: station.mainType,
                    lines: station.lines,
                    city: station.city
                )
            }
            return station
        }

        return processedStations
    }

    // Helper pour parser le CSV proprement
    nonisolated private func parseCSVLine(_ line: String) -> [String] {
        Self.parseCSVLineStatic(line)
    }

    nonisolated private static func parseCSVLineStatic(_ line: String) -> [String] {
        var result: [String] = []
        var current = ""
        var insideQuotes = false

        for char in line {
            if char == "\"" {
                insideQuotes.toggle()
            } else if char == ";" && !insideQuotes {
                result.append(current)
                current = ""
            } else {
                current.append(char)
            }
        }
        result.append(current)

        // Nettoyage des guillemets
        return result.map { field in
            var clean = field.trimmingCharacters(in: .whitespaces)
            if clean.hasPrefix("\"") && clean.hasSuffix("\"") && clean.count >= 2 {
                clean.removeFirst()
                clean.removeLast()
            }
            return clean.replacingOccurrences(of: "\"\"", with: "\"")
        }
    }

    // Parseur GeoJSON (MultiLineString ou LineString)
    nonisolated private func parseGeoJSON(_ json: String) -> [MKPolyline] {
        // Le JSON semble valide d'après les tests, mais on garde un nettoyage minimal au cas où
        let cleanJson = json.replacingOccurrences(of: "\"\"", with: "\"")

        guard let data = cleanJson.data(using: .utf8) else { return [] }

        // Structure pour décoder soit MultiLineString soit LineString
        struct GeometryMulti: Decodable {
            let coordinates: [[[Double]]]
        }
        struct GeometryLine: Decodable {
            let coordinates: [[Double]]
        }

        do {
            // Essai MultiLineString
            let geom = try JSONDecoder().decode(GeometryMulti.self, from: data)
            return geom.coordinates.compactMap { segment in
                let coords = segment.compactMap { point -> CLLocationCoordinate2D? in
                    if point.count >= 2 {
                        return CLLocationCoordinate2D(latitude: point[1], longitude: point[0])
                    }
                    return nil
                }
                if !coords.isEmpty {
                    return MKPolyline(coordinates: coords, count: coords.count)
                }
                return nil
            }
        } catch {
            // Essai LineString
            do {
                let geom = try JSONDecoder().decode(GeometryLine.self, from: data)
                let coords = geom.coordinates.compactMap { point -> CLLocationCoordinate2D? in
                    if point.count >= 2 {
                        return CLLocationCoordinate2D(latitude: point[1], longitude: point[0])
                    }
                    return nil
                }
                if !coords.isEmpty {
                    return [MKPolyline(coordinates: coords, count: coords.count)]
                }
                return []
            } catch {
                print("❌ Erreur parsing GeoJSON: \(error)")
                return []
            }
        }
    }

    // Mapping des strings CSV vers l'enum TransportType existant
    nonisolated private func mapTransportType(_ typeString: String, lineName: String) -> TransportType {
        Self.mapTransportTypeStatic(typeString, lineName: lineName)
    }

    nonisolated private static func mapTransportTypeStatic(_ typeString: String, lineName: String) -> TransportType {
        // Nettoyage du nom pour la détection
        let cleanName = lineName.uppercased()
            .replacingOccurrences(of: "RER", with: "")
            .replacingOccurrences(of: "TRANSILIEN", with: "")
            .replacingOccurrences(of: "TRAIN", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Priorité au nom de ligne pour RER et Transilien (car le CSV indique parfois "Bus" ou "Metro")
        if ["A", "B", "C", "D", "E"].contains(cleanName) {
            return .rer
        } else if ["H", "J", "K", "L", "N", "P", "R", "U", "V"].contains(cleanName) {
            return .transilien
        }

        // Priorité au nom pour les Tramways (ex: T1, T3a)
        // On vérifie si ça commence par T suivi d'un chiffre
        if cleanName.starts(with: "T") && cleanName.count > 1
            && cleanName.dropFirst().first?.isNumber == true
        {
            return .tram
        }

        let normalizedType = typeString
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()

        if normalizedType.contains("subway") || normalizedType.contains("metro") {
            return .metro
        } else if normalizedType.contains("tram") {
            return .tram
        } else if normalizedType.contains("rail") || normalizedType.contains("train")
            || normalizedType.contains("rer")
        {
            // Fallback si le nom n'a pas matché (ex: TER)
            return .transilien
        } else if normalizedType.contains("bus") {
            return .bus
        } else if normalizedType.contains("cable") || normalizedType.contains("funiculaire")
            || normalizedType.contains("suspendu")
        {
            return .cable
        }

        return .metro  // Fallback

    }

    // Chargement des tracés supplémentaires (ex: Câble 1) depuis le CSV
    nonisolated private func loadAdditionalTracesCold() -> [LineTrace] {
        guard
            let url = Self.resourceURL(
                named: "traces-des-lignes-de-transport-en-commun-idfm-2", withExtension: "csv"
            )
        else {
            print("⚠️ Fichier traces-des-lignes-de-transport-en-commun-idfm-2.csv non trouvé")
            return []
        }

        do {
            let data = try String(contentsOf: url, encoding: .utf8)
            let rows = data.components(separatedBy: .newlines)

            var newLines: [LineTrace] = []

            for (index, row) in rows.enumerated() where index > 0 {
                let columns = self.parseCSVLine(row)
                guard
                    let geoJsonIndex = columns.firstIndex(where: {
                        $0.contains("\"coordinates\"") || $0.contains("\"type\"")
                    })
                else {
                    continue
                }

                let lineName = columns.count > 1 ? columns[1] : "Inconnu"
                let mode = columns.count > 3 ? columns[3] : ""

                if mode == "Suspended cable car" || lineName == "C1" {
                    let geoJson = columns[geoJsonIndex]
                    let polylines = self.parseGeoJSON(geoJson)

                    if !polylines.isEmpty {
                        let type: TransportType = .cable
                        var color = Color.gray
                        if columns.count > 4, !columns[4].isEmpty {
                            color = Color(hex: columns[4])
                        }

                        let lineTrace = LineTrace(
                            id: UUID().uuidString,
                            name: lineName,
                            color: color,
                            polylines: Self.stitchAndSmoothPolylines(polylines, transportType: type),
                            type: type
                        )
                        newLines.append(lineTrace)
                        print("✅ Câble 1 chargé: \(polylines.count) segments")
                    }
                }
            }

            return newLines

        } catch {
            print("❌ Erreur chargement traces CSV supplémentaires: \(error)")
            return []
        }
    }

    func fetchBusStations(in minLat: Double, maxLat: Double, minLon: Double, maxLon: Double) async -> [MapStation] {
        let container = SwiftDataStack.shared.container
        return await TransportDataImporter.fetchBusStationsBackground(
            container: container,
            minLat: minLat,
            maxLat: maxLat,
            minLon: minLon,
            maxLon: maxLon
        )
    }

    nonisolated private static func lineLookupKey(_ name: String, type: TransportType) -> String {
        let upper = name.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if type == .tram && upper.hasPrefix("T") && upper.count > 1 {
            return String(upper.dropFirst())
        }
        return upper
    }

    nonisolated private static func normalizedStopGroupName(_ name: String) -> String {
        name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static func buildOrderedLinePolylines(from stops: [MapStation]) -> [MKPolyline] {
        guard stops.count >= 2 else { return [] }

        // 1. Regrouper les arrêts opposés (même nom normalisé et < 150 m) en nœuds canoniques
        var groupedByName: [String: [CLLocationCoordinate2D]] = [:]
        for stop in stops {
            let key = normalizedStopGroupName(stop.name)
            groupedByName[key, default: []].append(stop.coordinate)
        }

        var canonicalNodes: [CLLocationCoordinate2D] = []
        for (_, coords) in groupedByName {
            var remaining = coords
            while !remaining.isEmpty {
                let seed = remaining.removeFirst()
                let seedLoc = CLLocation(latitude: seed.latitude, longitude: seed.longitude)
                var cluster = [seed]
                var nextRemaining: [CLLocationCoordinate2D] = []
                for pt in remaining {
                    let ptLoc = CLLocation(latitude: pt.latitude, longitude: pt.longitude)
                    if seedLoc.distance(from: ptLoc) <= 150.0 {
                        cluster.append(pt)
                    } else {
                        nextRemaining.append(pt)
                    }
                }
                remaining = nextRemaining

                let avgLat = cluster.reduce(0.0) { $0 + $1.latitude } / Double(cluster.count)
                let avgLon = cluster.reduce(0.0) { $0 + $1.longitude } / Double(cluster.count)
                canonicalNodes.append(CLLocationCoordinate2D(latitude: avgLat, longitude: avgLon))
            }
        }

        let n = canonicalNodes.count
        guard n >= 2 else { return [] }

        // 2. Arbre couvrant minimal (Prim) sur les nœuds canoniques
        let locations = canonicalNodes.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
        var inTree = [Bool](repeating: false, count: n)
        var minDist = [Double](repeating: Double.greatestFiniteMagnitude, count: n)
        var parent = [Int](repeating: -1, count: n)
        minDist[0] = 0.0

        for _ in 0..<n {
            var u = -1
            var best = Double.greatestFiniteMagnitude
            for i in 0..<n where !inTree[i] && minDist[i] < best {
                best = minDist[i]
                u = i
            }
            guard u != -1 else { break }
            inTree[u] = true

            for v in 0..<n where !inTree[v] {
                let d = locations[u].distance(from: locations[v])
                if d < minDist[v] {
                    minDist[v] = d
                    parent[v] = u
                }
            }
        }

        // Ignorer les arêtes > 3000 m pour éviter les sauts aberrants
        var adj = [[(node: Int, dist: Double)]](repeating: [], count: n)
        for v in 1..<n {
            let u = parent[v]
            guard u >= 0 else { continue }
            let d = locations[u].distance(from: locations[v])
            if d <= 3000.0 {
                adj[u].append((v, d))
                adj[v].append((u, d))
            }
        }

        // Helper BFS pondéré dans un arbre pour trouver le nœud le plus éloigné et le chemin
        func farthestNode(from start: Int, blocked: Set<Int> = []) -> (node: Int, dist: Double, path: [Int], visitedCount: Int) {
            var dist = [Int: Double]()
            var prev = [Int: Int]()
            var queue: [Int] = [start]
            dist[start] = 0.0
            var idx = 0
            var farNode = start
            var farDist = 0.0

            while idx < queue.count {
                let curr = queue[idx]
                idx += 1
                let currD = dist[curr] ?? 0.0
                if currD > farDist {
                    farDist = currD
                    farNode = curr
                }
                for edge in adj[curr] where !blocked.contains(edge.node) && dist[edge.node] == nil {
                    dist[edge.node] = currD + edge.dist
                    prev[edge.node] = curr
                    queue.append(edge.node)
                }
            }

            var path: [Int] = []
            var cur: Int? = farNode
            while let c = cur {
                path.append(c)
                cur = prev[c]
            }
            path.reverse()
            return (farNode, farDist, path, queue.count)
        }

        // 3. Extraire le diamètre de chaque composante connexe et ses branches significatives
        var visitedComp = [Bool](repeating: false, count: n)
        var rawPaths: [[CLLocationCoordinate2D]] = []

        for root in 0..<n where !visitedComp[root] {
            let pass1 = farthestNode(from: root)
            let pass2 = farthestNode(from: pass1.node)

            // Marquer toute la composante comme visitée
            var markQueue = [root]
            visitedComp[root] = true
            var mIdx = 0
            while mIdx < markQueue.count {
                let c = markQueue[mIdx]
                mIdx += 1
                for edge in adj[c] where !visitedComp[edge.node] {
                    visitedComp[edge.node] = true
                    markQueue.append(edge.node)
                }
            }

            let trunk = pass2.path
            guard trunk.count >= 2 else { continue }
            rawPaths.append(trunk.map { canonicalNodes[$0] })

            // 4. Extraire les branches significatives (>= 2 nœuds hors tronc ou > 150 m)
            let onTrunk = Set(trunk)
            for junction in trunk {
                for edge in adj[junction] where !onTrunk.contains(edge.node) {
                    let sub = farthestNode(from: edge.node, blocked: onTrunk)
                    let distFromJunction = edge.dist + sub.dist
                    if sub.visitedCount >= 2 || distFromJunction > 150.0 {
                        let branch = [junction] + sub.path
                        if branch.count >= 2 {
                            rawPaths.append(branch.map { canonicalNodes[$0] })
                        }
                    }
                }
            }
        }

        // 5. Lissage léger pour rester fidèle aux points d'arrêt
        return rawPaths.compactMap { coords in
            let smoothed = Self.smoothCoordinates(coords, passes: 2, maxCornerOffsetMeters: 20.0)
            guard smoothed.count >= 2 else { return nil }
            return MKPolyline(coordinates: smoothed, count: smoothed.count)
        }
    }

    private struct IDFMTraceAPIResponse: Decodable {
        let results: [IDFMTraceRecord]
    }

    private struct IDFMTraceRecord: Decodable {
        let route_id: String?
        let route_short_name: String?
        let route_type: String?
        let shape: IDFMTraceShape?
    }

    private struct IDFMTraceShape: Decodable {
        let geometry: IDFMTraceGeometry?
    }

    private struct IDFMTraceGeometry: Decodable {
        let type: String?
        let lineArrays: [[[Double]]]

        enum CodingKeys: String, CodingKey {
            case type
            case coordinates
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.type = try container.decodeIfPresent(String.self, forKey: .type)
            if let multi = try? container.decode([[[Double]]].self, forKey: .coordinates) {
                self.lineArrays = multi
            } else if let single = try? container.decode([[Double]].self, forKey: .coordinates) {
                self.lineArrays = [single]
            } else {
                self.lineArrays = []
            }
        }
    }

    private func fetchOfficialBusPolylines(lineName: String, stops: [MapStation]) async -> [MKPolyline] {
        guard activeCityLoaded == .paris else { return [] }
        let cacheKey = ScopedLineID.make(cityId: .paris, key: Self.lineLookupKey(lineName, type: .bus))
        if let cached = remoteLinePolylinesCache[cacheKey], !cached.isEmpty {
            return cached
        }

        let escapedLine = lineName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        var components = URLComponents(string: "https://data.iledefrance-mobilites.fr/api/explore/v2.1/catalog/datasets/traces-des-lignes-de-transport-en-commun-idfm/records")
        components?.queryItems = [
            URLQueryItem(name: "where", value: "route_short_name=\"\(escapedLine)\" AND route_type=\"Bus\""),
            URLQueryItem(name: "limit", value: "20")
        ]
        guard let url = components?.url else { return [] }

        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 8.0
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return []
            }

            let decoded = try JSONDecoder().decode(IDFMTraceAPIResponse.self, from: data)
            let candidates = decoded.results.filter { record in
                !(record.shape?.geometry?.lineArrays.isEmpty ?? true)
            }
            guard !candidates.isEmpty else { return [] }

            let chosenRecord: IDFMTraceRecord
            if candidates.count > 1, !stops.isEmpty {
                let avgLat = stops.reduce(0.0) { $0 + $1.coordinate.latitude } / Double(stops.count)
                let avgLon = stops.reduce(0.0) { $0 + $1.coordinate.longitude } / Double(stops.count)
                let stopsCentroid = CLLocation(latitude: avgLat, longitude: avgLon)

                chosenRecord = candidates.min { a, b in
                    func centroidLocation(for rec: IDFMTraceRecord) -> CLLocation? {
                        let pts = (rec.shape?.geometry?.lineArrays ?? []).flatMap { $0 }.filter { $0.count >= 2 }
                        guard !pts.isEmpty else { return nil }
                        let lat = pts.reduce(0.0) { $0 + $1[1] } / Double(pts.count)
                        let lon = pts.reduce(0.0) { $0 + $1[0] } / Double(pts.count)
                        return CLLocation(latitude: lat, longitude: lon)
                    }
                    let dA = centroidLocation(for: a)?.distance(from: stopsCentroid) ?? Double.greatestFiniteMagnitude
                    let dB = centroidLocation(for: b)?.distance(from: stopsCentroid) ?? Double.greatestFiniteMagnitude
                    return dA < dB
                } ?? candidates[0]
            } else {
                chosenRecord = candidates[0]
            }

            let polylines: [MKPolyline] = (chosenRecord.shape?.geometry?.lineArrays ?? []).compactMap { segment in
                let coords = segment.compactMap { pt -> CLLocationCoordinate2D? in
                    guard pt.count >= 2 else { return nil }
                    return CLLocationCoordinate2D(latitude: pt[1], longitude: pt[0])
                }
                guard coords.count >= 2 else { return nil }
                return MKPolyline(coordinates: coords, count: coords.count)
            }

            if !polylines.isEmpty {
                remoteLinePolylinesCache[cacheKey] = polylines
            }
            return polylines
        } catch {
            print("⚠️ [Line Preview] Error fetching official bus trace for \(lineName): \(error)")
            return []
        }
    }

    /// Récupère (avec cache mémoire et requête groupée IDFM) les polylines officielles des lignes de bus visibles au zoom rapproché.
    func fetchVisibleBusOverlays(
        for lineNames: [String],
        near center: CLLocationCoordinate2D,
        laneSpacingMeters: Double = 1.0
    ) async -> [ColoredPolyline] {
        guard activeCityLoaded == .paris else { return [] }
        var orderedNames: [String] = []
        var seen = Set<String>()
        for raw in lineNames {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = ScopedLineID.make(cityId: .paris, key: trimmed)
            guard !trimmed.isEmpty, seen.insert(key).inserted else { continue }
            orderedNames.append(trimmed)
            if orderedNames.count >= 16 { break }
        }
        guard !orderedNames.isEmpty else { return [] }

        let uncached = orderedNames.filter { name in
            let key = ScopedLineID.make(cityId: .paris, key: name)
            return busOverlayTraceCache[key] == nil && !missingBusOverlayKeys.contains(key)
        }

        if !uncached.isEmpty {
            let inClause = uncached.map { name -> String in
                let escaped = name
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                return "\"\(escaped)\""
            }.joined(separator: ",")

            var components = URLComponents(string: "https://data.iledefrance-mobilites.fr/api/explore/v2.1/catalog/datasets/traces-des-lignes-de-transport-en-commun-idfm/records")
            components?.queryItems = [
                URLQueryItem(name: "where", value: "route_type=\"Bus\" AND route_short_name IN (\(inClause))"),
                URLQueryItem(name: "limit", value: "100")
            ]

            if let url = components?.url {
                do {
                    var request = URLRequest(url: url)
                    request.timeoutInterval = 8.0
                    let (data, response) = try await URLSession.shared.data(for: request)
                    if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                        let decoded = try JSONDecoder().decode(IDFMTraceAPIResponse.self, from: data)
                        let centerLoc = CLLocation(latitude: center.latitude, longitude: center.longitude)

                        var recordsByName: [String: [IDFMTraceRecord]] = [:]
                        for rec in decoded.results {
                            guard let shortName = rec.route_short_name?.trimmingCharacters(in: .whitespacesAndNewlines),
                                  !shortName.isEmpty,
                                  !(rec.shape?.geometry?.lineArrays.isEmpty ?? true) else { continue }
                            recordsByName[shortName.uppercased(), default: []].append(rec)
                        }

                        for name in uncached {
                            let key = ScopedLineID.make(cityId: .paris, key: name)
                            let shortKey = name.uppercased()
                            guard let candidates = recordsByName[shortKey], !candidates.isEmpty else {
                                missingBusOverlayKeys.insert(key)
                                continue
                            }

                            let chosen: IDFMTraceRecord
                            if candidates.count > 1 {
                                chosen = candidates.min { a, b in
                                    func centroid(of rec: IDFMTraceRecord) -> CLLocation? {
                                        let pts = (rec.shape?.geometry?.lineArrays ?? []).flatMap { $0 }.filter { $0.count >= 2 }
                                        guard !pts.isEmpty else { return nil }
                                        let lat = pts.reduce(0.0) { $0 + $1[1] } / Double(pts.count)
                                        let lon = pts.reduce(0.0) { $0 + $1[0] } / Double(pts.count)
                                        return CLLocation(latitude: lat, longitude: lon)
                                    }
                                    let dA = centroid(of: a)?.distance(from: centerLoc) ?? .greatestFiniteMagnitude
                                    let dB = centroid(of: b)?.distance(from: centerLoc) ?? .greatestFiniteMagnitude
                                    return dA < dB
                                } ?? candidates[0]
                            } else {
                                chosen = candidates[0]
                            }

                            let polylines: [MKPolyline] = (chosen.shape?.geometry?.lineArrays ?? []).compactMap { segment in
                                let coords = segment.compactMap { pt -> CLLocationCoordinate2D? in
                                    guard pt.count >= 2 else { return nil }
                                    return CLLocationCoordinate2D(latitude: pt[1], longitude: pt[0])
                                }
                                guard coords.count >= 2 else { return nil }
                                let smoothed = Self.smoothCoordinates(coords, passes: 2, maxCornerOffsetMeters: 14.0)
                                guard smoothed.count >= 2 else { return nil }
                                return MKPolyline(coordinates: smoothed, count: smoothed.count)
                            }

                            if !polylines.isEmpty {
                                let color = resolveLineColor(name, type: .bus, lineIdHint: chosen.route_id)
                                busOverlayTraceCache[key] = (color: color, polylines: polylines)
                            } else {
                                missingBusOverlayKeys.insert(key)
                            }
                        }
                    }
                } catch {
                    print("⚠️ [Bus Overlays] Erreur chargement tracés bus: \(error)")
                }
            }
        }

        let rawBusTraces: [LineTrace] = orderedNames.compactMap { name in
            let key = ScopedLineID.make(cityId: .paris, key: name)
            guard let entry = busOverlayTraceCache[key] else { return nil }
            return LineTrace(
                id: "BUS_OVERLAY_\(key)",
                name: name,
                color: entry.color,
                polylines: entry.polylines,
                type: .bus
            )
        }
        guard !rawBusTraces.isEmpty else { return [] }

        let offsetBusTraces = await Task.detached(priority: .userInitiated) {
            Self.applyParallelCorridorOffsets(
                to: rawBusTraces,
                laneSpacingMeters: laneSpacingMeters,
                snapToCorridorCenter: true
            )
        }.value

        var casings: [ColoredPolyline] = []
        var fills: [ColoredPolyline] = []
        for trace in offsetBusTraces {
            let platformColor = MapPlatformColor(trace.color)
            for poly in trace.polylines {
                let casing = ColoredPolyline(points: poly.points(), count: poly.pointCount)
                casing.color = platformColor
                casing.lineName = trace.name
                casing.type = .bus
                casing.isDashed = false
                casing.isCasing = true
                casings.append(casing)

                let fill = ColoredPolyline(points: poly.points(), count: poly.pointCount)
                fill.color = platformColor
                fill.lineName = trace.name
                fill.type = .bus
                fill.isDashed = false
                fill.isCasing = false
                fills.append(fill)
            }
        }
        return casings + fills
    }

    func buildFocusedLinePreview(
        lineName: String,
        type: TransportType,
        preferredColor: Color? = nil
    ) async -> FocusedLinePreview? {
        let activeCity = self.activeCityLoaded
        let targetKey = Self.lineLookupKey(lineName, type: type)

        let matchingTrace = self.lines.first { trace in
            let typeMatches = trace.type == type
                || (type == .transilien && trace.type == .train)
                || (type == .train && trace.type == .transilien)
            return typeMatches && Self.lineLookupKey(trace.name, type: trace.type) == targetKey
        }

        var stops: [MapStation] = []
        if activeCity != .paris || type != .bus {
            stops = self.allStations.filter { station in
                guard station.cityId == activeCity else { return false }
                return station.lines.contains { line in
                    let typeMatches = line.type == type
                        || (type == .transilien && line.type == .train)
                        || (type == .train && line.type == .transilien)
                    return typeMatches && Self.lineLookupKey(line.name, type: line.type) == targetKey
                }
            }
        }

        if stops.isEmpty && activeCity == .paris {
            let container = SwiftDataStack.shared.container
            let importer = TransportDataImporter(modelContainer: container)
            do {
                var entities = try await importer.fetchStops(lineName: lineName, typeRawValue: type.rawValue)
                if entities.isEmpty && type == .tram {
                    let altName = lineName.uppercased().hasPrefix("T")
                        ? String(lineName.dropFirst())
                        : "T\(lineName)"
                    entities = try await importer.fetchStops(lineName: altName, typeRawValue: type.rawValue)
                }

                var grouped: [String: [StopPoint]] = [:]
                for entity in entities {
                    let stop = StopPoint(
                        id: entity.id,
                        stopAreaId: entity.stopAreaId,
                        name: entity.name,
                        coordinate: CLLocationCoordinate2D(latitude: entity.latitude, longitude: entity.longitude),
                        type: type,
                        lineName: lineName
                    )
                    let key = "\(entity.name)_\(entity.city)"
                    grouped[key, default: []].append(stop)
                }

                let clusterRadius: CLLocationDistance = (type == .bus) ? 15.0 : 40.0
                for (_, groupStops) in grouped {
                    let clusters = MapDataService.clusterStops(groupStops, maxDistance: clusterRadius)
                    for (clusterIndex, clusterStops) in clusters.enumerated() {
                        guard let first = clusterStops.first else { continue }
                        let totalLat = clusterStops.reduce(0.0) { $0 + $1.coordinate.latitude }
                        let totalLon = clusterStops.reduce(0.0) { $0 + $1.coordinate.longitude }
                        let center = CLLocationCoordinate2D(
                            latitude: totalLat / Double(clusterStops.count),
                            longitude: totalLon / Double(clusterStops.count)
                        )
                        let baseId = first.stopAreaId.isEmpty ? first.id : first.stopAreaId
                        let stationId = clusters.count > 1 ? "\(baseId)_\(clusterIndex)" : baseId
                        stops.append(
                            MapStation(
                                id: stationId,
                                name: first.name,
                                coordinate: center,
                                platforms: clusterStops,
                                isHub: false,
                                mainType: type,
                                lines: [StationLine(name: lineName, type: type)]
                            )
                        )
                    }
                }
            } catch {
                print("❌ [Line Preview] Error fetching stops for \(lineName): \(error)")
            }
        }

        let polylines: [MKPolyline]
        let showDirectionArrows: Bool
        if let tracePolylines = matchingTrace?.polylines, !tracePolylines.isEmpty {
            polylines = tracePolylines
            showDirectionArrows = false
        } else if type == .bus && activeCity == .paris {
            let officialBusPolylines = await fetchOfficialBusPolylines(lineName: lineName, stops: stops)
            if !officialBusPolylines.isEmpty {
                polylines = officialBusPolylines
                showDirectionArrows = true
            } else {
                let capturedStops = stops
                polylines = await Task.detached(priority: .userInitiated) {
                    Self.buildOrderedLinePolylines(from: capturedStops)
                }.value
                showDirectionArrows = !polylines.isEmpty
            }
        } else {
            let capturedStops = stops
            polylines = await Task.detached(priority: .userInitiated) {
                Self.buildOrderedLinePolylines(from: capturedStops)
            }.value
            showDirectionArrows = !polylines.isEmpty
        }

        guard !stops.isEmpty || !polylines.isEmpty else { return nil }

        if type != .bus, !polylines.isEmpty {
            let capturedStops = stops
            stops = await Task.detached(priority: .userInitiated) {
                capturedStops.map { station in
                    var updatedPlatforms = station.platforms
                    var snappedCoord: CLLocationCoordinate2D?

                    for idx in updatedPlatforms.indices {
                        let plat = updatedPlatforms[idx]
                        let typeMatches = plat.type == type
                            || (type == .transilien && plat.type == .train)
                            || (type == .train && plat.type == .transilien)
                        guard typeMatches, Self.lineLookupKey(plat.lineName, type: plat.type) == targetKey else { continue }

                        if let match = Self.closestPointOnPolylines(plat.coordinate, polylines: polylines, maxDist: 1500.0) {
                            updatedPlatforms[idx] = StopPoint(
                                id: plat.id,
                                stopAreaId: plat.stopAreaId,
                                name: plat.name,
                                coordinate: match.coordinate,
                                type: plat.type,
                                lineName: plat.lineName
                            )
                            if snappedCoord == nil {
                                snappedCoord = match.coordinate
                            }
                        }
                    }

                    if snappedCoord == nil,
                       let match = Self.closestPointOnPolylines(station.coordinate, polylines: polylines, maxDist: 1500.0) {
                        snappedCoord = match.coordinate
                        updatedPlatforms.append(
                            StopPoint(
                                id: "\(station.id)__preview_\(lineName)",
                                stopAreaId: station.id,
                                name: station.name,
                                coordinate: match.coordinate,
                                type: type,
                                lineName: lineName
                            )
                        )
                    }

                    guard let resolved = snappedCoord else { return station }
                    return MapStation(
                        id: station.id,
                        name: station.name,
                        coordinate: resolved,
                        platforms: updatedPlatforms,
                        isHub: station.isHub,
                        mainType: station.mainType,
                        lines: station.lines,
                        city: station.city,
                        prioritizedLine: station.prioritizedLine,
                        uicCode: station.uicCode,
                        cityId: station.cityId
                    )
                }
            }.value
        }

        let resolvedColor = preferredColor ?? matchingTrace?.color ?? resolveLineColor(lineName, type: type, cityId: activeCity)
        return FocusedLinePreview(
            id: "\(activeCity.rawValue):\(type.rawValue)__\(lineName)",
            lineName: lineName,
            type: type,
            color: resolvedColor,
            polylines: polylines,
            stops: stops,
            showDirectionArrows: showDirectionArrows,
            cityId: activeCity
        )
    }

    // Méthode asynchrone pour récupérer les stations dans une région hors MainActor
    func fetchStations(in region: MKCoordinateRegion) async -> [MapStation] {
        let center = region.center
        let span = region.span

        let activeCity = self.activeCityLoaded
        let allStationsSnapshot = self.allStations
        let majorHubsSnapshot = self.majorHubs
        let activeCats = self.activeCategories
        let favoriteIds = FavoritesService.shared.favoriteStationIds
        let busEnabled = activeCats.contains("Bus")
        let container = SwiftDataStack.shared.container
        let isBusPrimaryNetwork = (activeCity == .toulon)

        return await Task.detached(priority: .userInitiated) {
            let margin = 0.006
            let minLat = center.latitude - span.latitudeDelta / 2 - margin
            let maxLat = center.latitude + span.latitudeDelta / 2 + margin
            let minLon = center.longitude - span.longitudeDelta / 2 - margin
            let maxLon = center.longitude + span.longitudeDelta / 2 + margin

            var filtered: [MapStation]
            let allStationsZoomThreshold: CLLocationDegrees = (activeCity == .paris) ? 0.05 : 0.22
            if span.latitudeDelta < allStationsZoomThreshold || majorHubsSnapshot.isEmpty || allStationsSnapshot.isEmpty {
                let source = (span.latitudeDelta < allStationsZoomThreshold || majorHubsSnapshot.isEmpty) ? allStationsSnapshot : majorHubsSnapshot
                filtered = source.filter { station in
                    let lat = station.coordinate.latitude
                    let lon = station.coordinate.longitude
                    return lat >= minLat && lat <= maxLat && lon >= minLon && lon <= maxLon
                }
            } else {
                filtered = allStationsSnapshot.filter { station in
                    let lat = station.coordinate.latitude
                    let lon = station.coordinate.longitude
                    guard lat >= minLat && lat <= maxLat && lon >= minLon && lon <= maxLon else { return false }
                    return station.isHub || (activeCity == .paris && Self.matchingMegaPoleRule(for: station) != nil)
                }
            }

            if activeCity == .paris && span.latitudeDelta < 0.012 && busEnabled {
                let busStations = await TransportDataImporter.fetchBusStationsBackground(
                    container: container,
                    minLat: minLat,
                    maxLat: maxLat,
                    minLon: minLon,
                    maxLon: maxLon
                )
                filtered = Self.mergeBusStationsIntoRailStationsStatic(railStations: filtered, busStations: busStations)
            }

            return filtered.filter { station in
                favoriteIds.contains(station.id) ||
                isBusPrimaryNetwork ||
                station.lines.contains { Self.isLineTypeEnabled($0.type, activeCategories: activeCats) }
            }
        }.value
    }

    // Méthode asynchrone pour mettre à jour les stations visibles
    func updateVisibleStations(in region: MKCoordinateRegion) {
        let center = region.center
        let span = region.span
        let delta = span.latitudeDelta
        let activeCity = self.activeCityLoaded
        let threshold: CLLocationDegrees = (activeCity == .paris) ? 0.05 : 0.22

        // On utilise une Task détachée pour ne pas bloquer le thread appelant
        Task.detached(priority: .userInitiated) {
            let source: [MapStation]
            if delta < threshold {
                source = await self.allStations
            } else {
                source = await self.majorHubs
            }

            let margin = 0.006
            let minLat = center.latitude - span.latitudeDelta / 2 - margin
            let maxLat = center.latitude + span.latitudeDelta / 2 + margin
            let minLon = center.longitude - span.longitudeDelta / 2 - margin
            let maxLon = center.longitude + span.longitudeDelta / 2 + margin

            var filtered = source.filter { station in
                let lat = station.coordinate.latitude
                let lon = station.coordinate.longitude
                return lat >= minLat && lat <= maxLat && lon >= minLon && lon <= maxLon
            }

            if activeCity == .paris && delta < 0.012 {
                let busStations = await self.fetchBusStations(in: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon)
                filtered = self.mergeBusStationsIntoRailStations(railStations: filtered, busStations: busStations)
            }

            let finalVisible = filtered
            await MainActor.run {
                self.visibleStations = finalVisible
            }
        }
    }

    /// Rattache les arrêts de bus proches (< 250 m) partageant le même nom de base aux stations ferrées
    /// en O(B + R) sans allocations `CLLocation`, tout en préservant les coordonnées exactes des quais ferrés.
    nonisolated private func mergeBusStationsIntoRailStations(railStations: [MapStation], busStations: [MapStation]) -> [MapStation] {
        Self.mergeBusStationsIntoRailStationsStatic(railStations: railStations, busStations: busStations)
    }

    nonisolated private static func mergeBusStationsIntoRailStationsStatic(
        railStations: [MapStation],
        busStations: [MapStation]
    ) -> [MapStation] {
        var result = railStations
        guard !busStations.isEmpty else { return result }

        var railIndicesByBaseName: [String: [Int]] = [:]
        railIndicesByBaseName.reserveCapacity(result.count)
        for (idx, rail) in result.enumerated() where rail.mainType != .bus {
            let base = getNormalizedBaseNameStatic(rail.name)
            railIndicesByBaseName[base, default: []].append(idx)
        }

        var unmergedBuses: [MapStation] = []
        unmergedBuses.reserveCapacity(busStations.count)

        for busStation in busStations {
            let busBase = getNormalizedBaseNameStatic(busStation.name)
            if let candidateIndices = railIndicesByBaseName[busBase] {
                let busLat = busStation.coordinate.latitude
                let busLon = busStation.coordinate.longitude
                let cosLat = max(0.01, cos(busLat * .pi / 180.0))

                if let idx = candidateIndices.first(where: { rIdx in
                    let railCoord = result[rIdx].coordinate
                    let dLat = (railCoord.latitude - busLat) * 111_319.5
                    let dLon = (railCoord.longitude - busLon) * cosLat * 111_319.5
                    return (dLat * dLat + dLon * dLon) < (250.0 * 250.0)
                }) {
                    let rail = result[idx]
                    let railNonBusCount = rail.lines.filter { $0.type != .bus }.count
                    let mergedPlatforms = rail.platforms + busStation.platforms
                    let mergedLines = Array(Set(rail.lines + busStation.lines)).sorted { $0.name < $1.name }
                    result[idx] = MapStation(
                        id: rail.id,
                        name: rail.name,
                        coordinate: rail.coordinate,
                        platforms: mergedPlatforms,
                        isHub: railNonBusCount >= 2 ? true : rail.isHub,
                        mainType: rail.mainType,
                        lines: mergedLines,
                        city: rail.city ?? busStation.city,
                        prioritizedLine: rail.prioritizedLine
                    )
                }
            }
            // Toujours conserver les marqueurs physiques de bus sur la carte, même autour des grands pôles multimodaux
            unmergedBuses.append(busStation)
        }

        result.append(contentsOf: unmergedBuses)
        return result
    }

    // Helper pour récupérer toutes les stations (pour le bridge si besoin)
    func getAllStations() async -> [MapStation] {
        return allStations
    }

    func getAllStationsSync() -> [MapStation] {
        return allStations
    }

    // MARK: - Overlay Precalculation (Anti-Freeze)

    nonisolated static func buildOverlays(from lines: [LineTrace], isParis: Bool = true) -> [ColoredPolyline] {
        let sortedLines = lines.sorted { $0.type.priority < $1.type.priority }
        var casingOverlays: [ColoredPolyline] = []
        var fillOverlays: [ColoredPolyline] = []

        for line in sortedLines {
            let isDashedLine = line.isDashed || (isParis && line.type == .metro && ["15", "16", "17", "18"].contains(line.name))
            let platformColor = MapPlatformColor(line.color)

            for (polyIdx, polyline) in line.polylines.enumerated() {
                let offsets = polyIdx < line.laneOffsets.count ? line.laneOffsets[polyIdx] : []
                if !isDashedLine {
                    let casing = ColoredPolyline(
                        points: polyline.points(), count: polyline.pointCount)
                    casing.color = platformColor
                    casing.lineName = line.name
                    casing.type = line.type
                    casing.isDashed = false
                    casing.isCasing = true
                    casing.laneOffsets = offsets
                    casingOverlays.append(casing)
                }

                let colored = ColoredPolyline(
                    points: polyline.points(), count: polyline.pointCount)
                colored.color = platformColor
                colored.lineName = line.name
                colored.type = line.type
                colored.isDashed = isDashedLine
                colored.isCasing = false
                colored.laneOffsets = offsets
                fillOverlays.append(colored)
            }
        }

        return casingOverlays + fillOverlays
    }

    func precalculateOverlays(shouldPersistCache: Bool = false) async {
        print("⚙️ Initialisation du calcul des overlays, décalages parallèles et lissage des tracés...")
        let token = FlowPerformanceProfiler.beginInterval("PrecalculateOverlays")
        let linesToProcess = self.lines
        let currentAllStations = self.allStations
        let currentUnmergedStations = self.unmergedStations
        let tracesURL = self.cacheURL
        let stationsURL = self.stationsCacheURL

        // Ce calcul est lourd, on le fait hors du MainActor
        let (offsetLines, calculatedOverlays, snappedAll, snappedUnmerged) = await Task.detached(priority: .userInitiated) {
            let sortedLines = linesToProcess.sorted { $0.type.priority < $1.type.priority }
            let offsetLines = MapDataService.applyParallelCorridorOffsets(to: sortedLines)
            let calculatedOverlays = MapDataService.buildOverlays(from: offsetLines)

            let lookup = MapDataService.loadPlatformCoordinatesLookup()
            let snappedAllStations = MapDataService.snapStationsToPolylines(
                currentAllStations,
                lines: offsetLines,
                platformLookup: lookup
            )
            let snappedUnmergedStations = MapDataService.snapStationsToPolylines(
                currentUnmergedStations,
                lines: offsetLines,
                platformLookup: lookup
            )

            if shouldPersistCache && offsetLines.count >= 25 && !snappedAllStations.isEmpty {
                let cacheableTraces = offsetLines.map { CacheableLineTrace(from: $0) }
                if let tracesData = try? JSONEncoder().encode(cacheableTraces) {
                    try? tracesData.write(to: tracesURL)
                    print("✅ [Cache Traces] \(offsetLines.count) lignes pré-calculées sauvegardées.")
                }

                let cacheObj = CacheableStations(
                    unmergedStations: snappedUnmergedStations,
                    allStations: snappedAllStations
                )
                if let stationsData = try? JSONEncoder().encode(cacheObj) {
                    do {
                        try stationsData.write(to: stationsURL)
                        print("✅ [Cache Stations] Enregistré après snap (\(snappedAllStations.count) gares).")
                    } catch {
                        print("⚠️ [Cache Stations] Erreur d'écriture: \(error)")
                    }
                }
            }

            return (offsetLines, calculatedOverlays, snappedAllStations, snappedUnmergedStations)
        }.value

        print("✅ Calcul des overlays terminé: \(calculatedOverlays.count) segments prêts.")
        FlowPerformanceProfiler.endInterval(token, detail: "overlays=\(calculatedOverlays.count),persisted=\(shouldPersistCache)")

        await MainActor.run {
            let snapshot = CityMapSnapshot(
                lines: offsetLines,
                overlays: calculatedOverlays,
                allStations: snappedAll,
                unmergedStations: snappedUnmerged,
                majorHubs: snappedAll.filter { $0.isHub }
            )
            self.parisSnapshot = snapshot
            LiveVehiclePositionService.shared.syncMapLines(from: offsetLines)
            LiveVehiclePositionService.shared.prefetchLiveTrainsIfNeeded(for: .paris)

            guard self.activeCityLoaded == .paris else {
                self.isLoadingData = false
                return
            }

            self.lines = offsetLines
            self.cachedOverlays = calculatedOverlays
            self.overlaysRevision += 1
            self.allStations = snappedAll
            self.unmergedStations = snappedUnmerged
            self.majorHubs = snapshot.majorHubs
            self.visibleStations = snappedAll
            self.stationsRevision += 1
            self.loadingProgress = 1.0
            self.isLoadingData = false
        }
    }

    // MARK: - Parallel Corridor Offsetting & Crossing Handling

    nonisolated private struct SpatialSeg: Sendable {
        let lineKey: String
        let lat1: Double
        let lon1: Double
        let lat2: Double
        let lon2: Double
        let tx: Double
        let ty: Double
    }

    nonisolated private struct GridKey: Hashable, Sendable {
        let ix: Int
        let iy: Int
    }

    nonisolated private static func subdivideLongSegments(_ coords: [CLLocationCoordinate2D], maxStepMeters: Double = 32.0) -> [CLLocationCoordinate2D] {
        guard coords.count >= 2 else { return coords }
        var out: [CLLocationCoordinate2D] = []
        out.reserveCapacity(coords.count * 2)
        out.append(coords[0])

        for i in 0..<(coords.count - 1) {
            let a = coords[i]
            let b = coords[i + 1]
            let dist = approxMetersDistance(a, b)
            if dist > maxStepMeters {
                let steps = min(32, Int(ceil(dist / maxStepMeters)))
                if steps > 1 {
                    for s in 1..<steps {
                        let t = Double(s) / Double(steps)
                        out.append(CLLocationCoordinate2D(
                            latitude: a.latitude + (b.latitude - a.latitude) * t,
                            longitude: a.longitude + (b.longitude - a.longitude) * t
                        ))
                    }
                }
            }
            out.append(b)
        }
        return out
    }

    nonisolated private static func pointToSegmentDistanceMeters(
        lat: Double, lon: Double,
        lat1: Double, lon1: Double,
        lat2: Double, lon2: Double,
        latScale: Double
    ) -> Double {
        let px = (lon - lon1) * latScale
        let py = lat - lat1
        let dx = (lon2 - lon1) * latScale
        let dy = lat2 - lat1
        let lenSq = dx * dx + dy * dy
        let projX: Double
        let projY: Double
        if lenSq > 0 {
            let t = max(0.0, min(1.0, (px * dx + py * dy) / lenSq))
            projX = t * dx
            projY = t * dy
        } else {
            projX = 0
            projY = 0
        }
        let dLonMeters = (px - projX) * 111319.5
        let dLatMeters = (py - projY) * 111319.5
        return sqrt(dLonMeters * dLonMeters + dLatMeters * dLatMeters)
    }

    /// Supprime les points intermédiaires quasi colinéaires (< `toleranceMeters`) pour accélérer le cache et le rendu Metal.
    nonisolated private static func simplifyCollinearPoints(
        _ coords: [CLLocationCoordinate2D],
        toleranceMeters: Double = 1.5
    ) -> [CLLocationCoordinate2D] {
        guard coords.count > 2 else { return coords }
        var out: [CLLocationCoordinate2D] = [coords[0]]
        out.reserveCapacity(coords.count)

        var anchor = coords[0]
        for i in 1..<(coords.count - 1) {
            let curr = coords[i]
            let next = coords[i + 1]
            let latScale = max(0.01, cos(curr.latitude * .pi / 180.0))
            let dist = pointToSegmentDistanceMeters(
                lat: curr.latitude, lon: curr.longitude,
                lat1: anchor.latitude, lon1: anchor.longitude,
                lat2: next.latitude, lon2: next.longitude,
                latScale: latScale
            )
            if dist >= toleranceMeters {
                out.append(curr)
                anchor = curr
            }
        }
        out.append(coords[coords.count - 1])
        return out
    }

    /// Fusionne les polylignes redondantes d'une même ligne (typiquement aller + retour sur la même route) :
    /// un seul tracé est conservé sur les tronçons communs et les branches divergentes (sens uniques, boucles)
    /// se détachent et se rattachent proprement sur le tracé principal.
    nonisolated private static func mergeRedundantSameLineChains(
        _ chains: [[CLLocationCoordinate2D]],
        mergeRadiusMeters: Double = 28.0,
        parallelCosThreshold: Double = 0.65
    ) -> [[CLLocationCoordinate2D]] {
        guard chains.count > 1 else { return chains }

        // Utiliser le tracé le plus long comme colonne vertébrale de la ligne
        let sorted = chains.filter { $0.count >= 2 }.sorted { $0.count > $1.count }
        guard let primary = sorted.first else { return [] }

        var keptChains: [[CLLocationCoordinate2D]] = [primary]

        let cellSize = 0.0005
        struct LocalSeg {
            let lat1, lon1, lat2, lon2: Double
            let tx, ty: Double
        }
        var localGrid: [GridKey: [LocalSeg]] = [:]

        func indexChain(_ chain: [CLLocationCoordinate2D]) {
            guard chain.count >= 2 else { return }
            for i in 0..<(chain.count - 1) {
                let a = chain[i]
                let b = chain[i + 1]
                let latMid = (a.latitude + b.latitude) * 0.5
                let latScale = max(0.01, cos(latMid * .pi / 180.0))
                let dx = (b.longitude - a.longitude) * latScale
                let dy = b.latitude - a.latitude
                let len = hypot(dx, dy)
                guard len > 1e-9 else { continue }
                let seg = LocalSeg(
                    lat1: a.latitude, lon1: a.longitude,
                    lat2: b.latitude, lon2: b.longitude,
                    tx: dx / len, ty: dy / len
                )
                let minIx = Int(floor(min(a.longitude, b.longitude) / cellSize))
                let maxIx = Int(floor(max(a.longitude, b.longitude) / cellSize))
                let minIy = Int(floor(min(a.latitude, b.latitude) / cellSize))
                let maxIy = Int(floor(max(a.latitude, b.latitude) / cellSize))
                for ix in minIx...maxIx {
                    for iy in minIy...maxIy {
                        localGrid[GridKey(ix: ix, iy: iy), default: []].append(seg)
                    }
                }
            }
        }

        indexChain(primary)

        for candidate in sorted.dropFirst() {
            let n = candidate.count
            var isShared = [Bool](repeating: false, count: n)
            var nearestProj = [CLLocationCoordinate2D](repeating: candidate[0], count: n)

            for i in 0..<n {
                let pt = candidate[i]
                let prevPt = candidate[max(0, i - 1)]
                let nextPt = candidate[min(n - 1, i + 1)]
                let latScale = max(0.01, cos(pt.latitude * .pi / 180.0))
                let vx = (nextPt.longitude - prevPt.longitude) * latScale
                let vy = nextPt.latitude - prevPt.latitude
                let vLen = hypot(vx, vy)
                guard vLen > 1e-9 else {
                    nearestProj[i] = pt
                    continue
                }
                let tx = vx / vLen
                let ty = vy / vLen

                let cx = Int(floor(pt.longitude / cellSize))
                let cy = Int(floor(pt.latitude / cellSize))
                var bestDist = Double.greatestFiniteMagnitude
                var bestCoord = pt

                for ix in (cx - 1)...(cx + 1) {
                    for iy in (cy - 1)...(cy + 1) {
                        guard let cellSegs = localGrid[GridKey(ix: ix, iy: iy)] else { continue }
                        for seg in cellSegs {
                            let dot = tx * seg.tx + ty * seg.ty
                            guard abs(dot) >= parallelCosThreshold else { continue }
                            let segDx = (seg.lon2 - seg.lon1) * latScale
                            let segDy = seg.lat2 - seg.lat1
                            let segPx = (pt.longitude - seg.lon1) * latScale
                            let segPy = pt.latitude - seg.lat1
                            let segLenSq = segDx * segDx + segDy * segDy
                            let t = segLenSq > 0 ? max(0.0, min(1.0, (segPx * segDx + segPy * segDy) / segLenSq)) : 0.0
                            let projLon = seg.lon1 + t * (seg.lon2 - seg.lon1)
                            let projLat = seg.lat1 + t * (seg.lat2 - seg.lat1)
                            let d = hypot((projLon - pt.longitude) * latScale * 111319.5, (projLat - pt.latitude) * 111319.5)
                            if d < bestDist {
                                bestDist = d
                                bestCoord = CLLocationCoordinate2D(latitude: projLat, longitude: projLon)
                            }
                        }
                    }
                }

                if bestDist <= mergeRadiusMeters {
                    isShared[i] = true
                    nearestProj[i] = bestCoord
                } else {
                    nearestProj[i] = pt
                }
            }

            // Extraire uniquement les sous-tronçons réellement divergents, ancrés sur le tracé principal
            var i = 0
            while i < n {
                if isShared[i] {
                    i += 1
                    continue
                }
                let start = i
                while i < n && !isShared[i] {
                    i += 1
                }
                let end = i // exclusif
                let runLength = end - start
                guard runLength >= 2 else { continue }

                var branch: [CLLocationCoordinate2D] = []
                branch.reserveCapacity(runLength + 2)
                if start > 0 && isShared[start - 1] {
                    branch.append(nearestProj[start - 1])
                }
                for j in start..<end {
                    branch.append(candidate[j])
                }
                if end < n && isShared[end] {
                    branch.append(nearestProj[end])
                }

                if branch.count >= 2 {
                    keptChains.append(branch)
                    indexChain(branch)
                }
            }
        }

        return keptChains
    }

    /// Clé de tri naturel pour ordonner les lignes parallèles de façon stable (1, 2, 3, 10, 11…).
    nonisolated private static func naturalCorridorSortKey(_ key: String) -> (Int, Int, String) {
        let parts = key.split(separator: "_", maxSplits: 1).map(String.init)
        let code = parts.count > 1 ? parts[1] : key
        var num = Int.max
        var digits = ""
        for ch in code {
            if ch.isNumber {
                digits.append(ch)
            } else if !digits.isEmpty {
                break
            }
        }
        if let parsed = Int(digits) {
            num = parsed
        }
        let typeRank: Int
        switch parts.first?.lowercased() {
        case "metro": typeRank = 0
        case "rer": typeRank = 1
        case "train": typeRank = 2
        case "transilien": typeRank = 3
        case "tram": typeRank = 4
        case "cable": typeRank = 5
        default: typeRank = 6
        }
        return (typeRank, num, key)
    }

    /// Applique un décalage parallèle propre et lissé aux tronçons partagés par plusieurs lignes,
    /// en fusionnant les doublons aller/retour sur la même route et en orientant la normale de façon
    /// continue pour éviter tout croisement ou retournement brutal en sortie de couloir.
    nonisolated static func applyParallelCorridorOffsets(
        to lines: [LineTrace],
        laneSpacingMeters: Double = 3.5,
        snapToCorridorCenter: Bool = false,
        useScreenSpaceLanes: Bool = false
    ) -> [LineTrace] {
        guard !lines.isEmpty else { return lines }

        let cellSize = 0.0005
        var preparedLines: [(line: LineTrace, key: String, chains: [[CLLocationCoordinate2D]])] = []
        preparedLines.reserveCapacity(lines.count)

        var grid: [GridKey: [SpatialSeg]] = [:]

        for line in lines {
            let lineKey = "\(line.type.rawValue)_\(normalizeLineKeyName(line.name, type: line.type))"
            let rawChains = line.polylines.map { subdivideLongSegments(extractCoordinates(from: $0), maxStepMeters: 40.0) }
            // Fusionner les tronçons aller/retour superposés d'une même ligne sur la même route
            let chains = mergeRedundantSameLineChains(rawChains)
            preparedLines.append((line: line, key: lineKey, chains: chains))

            for chain in chains where chain.count >= 2 {
                for i in 0..<(chain.count - 1) {
                    let a = chain[i]
                    let b = chain[i + 1]
                    let latMid = (a.latitude + b.latitude) * 0.5
                    let latScale = cos(latMid * .pi / 180.0)
                    let dx = (b.longitude - a.longitude) * latScale
                    let dy = b.latitude - a.latitude
                    let len = sqrt(dx * dx + dy * dy)
                    guard len > 1e-9 else { continue }
                    let tx = dx / len
                    let ty = dy / len

                    let seg = SpatialSeg(
                        lineKey: lineKey,
                        lat1: a.latitude, lon1: a.longitude,
                        lat2: b.latitude, lon2: b.longitude,
                        tx: tx, ty: ty
                    )

                    let minIx = Int(floor(min(a.longitude, b.longitude) / cellSize))
                    let maxIx = Int(floor(max(a.longitude, b.longitude) / cellSize))
                    let minIy = Int(floor(min(a.latitude, b.latitude) / cellSize))
                    let maxIy = Int(floor(max(a.latitude, b.latitude) / cellSize))

                    for ix in minIx...maxIx {
                        for iy in minIy...maxIy {
                            grid[GridKey(ix: ix, iy: iy), default: []].append(seg)
                        }
                    }
                }
            }
        }

        let parallelCosThreshold = 0.72
        let corridorRadiusMeters = 32.0

        return Array<LineTrace>(unsafeUninitializedCapacity: preparedLines.count) { buffer, initializedCount in
            DispatchQueue.concurrentPerform(iterations: preparedLines.count) { lineIdx in
                let entry = preparedLines[lineIdx]
                var newPolylines: [MKPolyline] = []
                newPolylines.reserveCapacity(entry.chains.count)
                var newLaneOffsets: [[Float]] = []
                newLaneOffsets.reserveCapacity(entry.chains.count)

                for (chainIdx, chain) in entry.chains.enumerated() {
                    guard chain.count >= 2 else { continue }

                    var dxMeters = [Double](repeating: 0.0, count: chain.count)
                    var dyMeters = [Double](repeating: 0.0, count: chain.count)
                    var laneScalars = [Double](repeating: 0.0, count: chain.count)
                    var hasAnyOffset = false
                    var prevRefTx: Double?
                    var prevRefTy: Double?

                    for i in 0..<chain.count {
                        let pt = chain[i]
                        let prevPt = chain[max(0, i - 1)]
                        let nextPt = chain[min(chain.count - 1, i + 1)]
                        let latScale = max(0.01, cos(pt.latitude * .pi / 180.0))

                        let vx = (nextPt.longitude - prevPt.longitude) * latScale
                        let vy = nextPt.latitude - prevPt.latitude
                        let vLen = sqrt(vx * vx + vy * vy)
                        guard vLen > 1e-9 else { continue }
                        let tx = vx / vLen
                        let ty = vy / vLen

                        let cx = Int(floor(pt.longitude / cellSize))
                        let cy = Int(floor(pt.latitude / cellSize))

                        var matchingLeaders: [String: (tx: Double, ty: Double, dist: Double, vecX: Double, vecY: Double)] = [:]

                        for ix in (cx - 1)...(cx + 1) {
                            for iy in (cy - 1)...(cy + 1) {
                                guard let cellSegs = grid[GridKey(ix: ix, iy: iy)] else { continue }
                                for seg in cellSegs {
                                    guard seg.lineKey != entry.key else { continue }
                                    let dot = tx * seg.tx + ty * seg.ty
                                    guard abs(dot) >= parallelCosThreshold else { continue }

                                    let segDx = (seg.lon2 - seg.lon1) * latScale
                                    let segDy = seg.lat2 - seg.lat1
                                    let segPx = (pt.longitude - seg.lon1) * latScale
                                    let segPy = pt.latitude - seg.lat1
                                    let segLenSq = segDx * segDx + segDy * segDy
                                    let projT = segLenSq > 0 ? max(0.0, min(1.0, (segPx * segDx + segPy * segDy) / segLenSq)) : 0.0
                                    let projLon = seg.lon1 + projT * (seg.lon2 - seg.lon1)
                                    let projLat = seg.lat1 + projT * (seg.lat2 - seg.lat1)
                                    let vecX = (projLon - pt.longitude) * latScale * 111319.5
                                    let vecY = (projLat - pt.latitude) * 111319.5
                                    let dist = hypot(vecX, vecY)
                                    if dist <= corridorRadiusMeters {
                                        if let existing = matchingLeaders[seg.lineKey] {
                                            if dist < existing.dist {
                                                matchingLeaders[seg.lineKey] = (seg.tx, seg.ty, dist, vecX, vecY)
                                            }
                                        } else {
                                            matchingLeaders[seg.lineKey] = (seg.tx, seg.ty, dist, vecX, vecY)
                                        }
                                    }
                                }
                            }
                        }

                        guard !matchingLeaders.isEmpty else {
                            prevRefTx = nil
                            prevRefTy = nil
                            continue
                        }

                        var sharedKeys = [entry.key]
                        sharedKeys.append(contentsOf: matchingLeaders.keys)
                        sharedKeys.sort { naturalCorridorSortKey($0) < naturalCorridorSortKey($1) }

                        guard let myRank = sharedKeys.firstIndex(of: entry.key) else { continue }

                        // Orientation canonique + continuité : on aligne toutes les tangentes dans le même
                        // demi-plan pour empêcher tout retournement brutal à 180° quand une ligne entre/sort.
                        func canonical(_ x: Double, _ y: Double) -> (Double, Double) {
                            if x < -1e-6 || (abs(x) <= 1e-6 && y < 0) {
                                return (-x, -y)
                            }
                            return (x, y)
                        }
                        var (sumTx, sumTy) = canonical(tx, ty)
                        for leader in matchingLeaders.values {
                            let (lx, ly) = canonical(leader.tx, leader.ty)
                            sumTx += lx
                            sumTy += ly
                        }
                        let sumLen = hypot(sumTx, sumTy)
                        var refTx = sumLen > 1e-9 ? sumTx / sumLen : tx
                        var refTy = sumLen > 1e-9 ? sumTy / sumLen : ty

                        if let ptx = prevRefTx, let pty = prevRefTy, (refTx * ptx + refTy * pty) < 0 {
                            refTx = -refTx
                            refTy = -refTy
                        }
                        prevRefTx = refTx
                        prevRefTy = refTy

                        // Normale perpendiculaire à la tangente continue du corridor
                        let nx = -refTy
                        let ny = refTx

                        var centerShift = 0.0
                        if snapToCorridorCenter {
                            var sumSigned = 0.0
                            for leader in matchingLeaders.values {
                                sumSigned += leader.vecX * nx + leader.vecY * ny
                            }
                            centerShift = sumSigned / Double(matchingLeaders.count + 1)
                        }

                        let count = sharedKeys.count
                        let scalarRank = Double(myRank) - Double(count - 1) / 2.0
                        if useScreenSpaceLanes {
                            // En espace écran, les coordonnées restent collées sur la ligne médiane commune
                            // et le rendu trace chaque bande exactement côte à côte (0 espace, 0 chevauchement).
                            dxMeters[i] = nx * centerShift
                            dyMeters[i] = ny * centerShift
                            laneScalars[i] = scalarRank
                        } else {
                            let effectiveSpacing = count <= 4
                                ? laneSpacingMeters
                                : min(laneSpacingMeters, max(1.8, 18.0 / Double(count - 1)))
                            let rankOffset = scalarRank * effectiveSpacing
                            let totalOffset = centerShift + rankOffset
                            dxMeters[i] = nx * totalOffset
                            dyMeters[i] = ny * totalOffset
                        }
                        hasAnyOffset = true
                    }

                    if hasAnyOffset {
                        // Lissage en 6 passes des vecteurs de décalage pour une transition fluide entrée/sortie de couloir
                        for _ in 0..<6 {
                            var smoothDx = dxMeters
                            var smoothDy = dyMeters
                            var smoothLane = laneScalars
                            for i in 1..<(chain.count - 1) {
                                smoothDx[i] = 0.25 * dxMeters[i - 1] + 0.50 * dxMeters[i] + 0.25 * dxMeters[i + 1]
                                smoothDy[i] = 0.25 * dyMeters[i - 1] + 0.50 * dyMeters[i] + 0.25 * dyMeters[i + 1]
                                smoothLane[i] = 0.25 * laneScalars[i - 1] + 0.50 * laneScalars[i] + 0.25 * laneScalars[i + 1]
                            }
                            dxMeters = smoothDx
                            dyMeters = smoothDy
                            laneScalars = smoothLane
                        }

                        var shiftedCoords: [CLLocationCoordinate2D] = []
                        shiftedCoords.reserveCapacity(chain.count)
                        for i in 0..<chain.count {
                            let pt = chain[i]
                            if abs(dxMeters[i]) < 0.01 && abs(dyMeters[i]) < 0.01 {
                                shiftedCoords.append(pt)
                            } else {
                                let latScale = max(0.01, cos(pt.latitude * .pi / 180.0))
                                let dLat = dyMeters[i] / 111319.5
                                let dLon = dxMeters[i] / (111319.5 * latScale)
                                shiftedCoords.append(CLLocationCoordinate2D(latitude: pt.latitude + dLat, longitude: pt.longitude + dLon))
                            }
                        }

                        if useScreenSpaceLanes {
                            // Conserver exactement le même nombre de sommets entre coordonnées et laneOffsets
                            if shiftedCoords.count >= 2 {
                                newPolylines.append(MKPolyline(coordinates: shiftedCoords, count: shiftedCoords.count))
                                newLaneOffsets.append(laneScalars.map { Float($0) })
                            }
                        } else {
                            let finalCoords = gaussianSmoothArcLength(shiftedCoords, sigmaMeters: 22.0, stepMeters: 12.0, simplifyToleranceMeters: 0.25)
                            if finalCoords.count >= 2 {
                                newPolylines.append(MKPolyline(coordinates: finalCoords, count: finalCoords.count))
                                newLaneOffsets.append([])
                            }
                        }
                    } else if chainIdx < entry.line.polylines.count {
                        newPolylines.append(entry.line.polylines[chainIdx])
                        newLaneOffsets.append([])
                    } else {
                        let simplified = simplifyCollinearPoints(chain, toleranceMeters: 0.25)
                        newPolylines.append(MKPolyline(coordinates: simplified, count: simplified.count))
                        newLaneOffsets.append([])
                    }
                }

                let trace = LineTrace(
                    id: entry.line.id,
                    name: entry.line.name,
                    color: entry.line.color,
                    polylines: newPolylines.isEmpty ? entry.line.polylines : newPolylines,
                    type: entry.line.type,
                    isDashed: entry.line.isDashed,
                    laneOffsets: newPolylines.isEmpty ? [] : newLaneOffsets
                )
                buffer.initializeElement(at: lineIdx, to: trace)
            }
            initializedCount = preparedLines.count
        }
    }

    // MARK: - Geometry Helpers (Chaînage, Lissage & Snap)

    nonisolated private static func approxMetersDistance(_ c1: CLLocationCoordinate2D, _ c2: CLLocationCoordinate2D) -> Double {
        let latMid = (c1.latitude + c2.latitude) * 0.5 * .pi / 180.0
        let dLon = (c2.longitude - c1.longitude) * cos(latMid) * 111319.5
        let dLat = (c2.latitude - c1.latitude) * 111319.5
        return sqrt(dLon * dLon + dLat * dLat)
    }

    nonisolated private static func extractCoordinates(from polyline: MKPolyline) -> [CLLocationCoordinate2D] {
        let ptr = polyline.points()
        let count = polyline.pointCount
        var coords: [CLLocationCoordinate2D] = []
        coords.reserveCapacity(count)
        for i in 0..<count {
            coords.append(ptr[i].coordinate)
        }
        return coords
    }

    /// Retourne true si les tangentes de jonction s'enchaînent dans le même sens (évite de fusionner un embranchement en Y / U-turn).
    nonisolated private static func canSmoothlyChain(
        from aPrev: CLLocationCoordinate2D,
        aEnd: CLLocationCoordinate2D,
        to bStart: CLLocationCoordinate2D,
        bNext: CLLocationCoordinate2D
    ) -> Bool {
        let latScale = max(0.01, cos(aEnd.latitude * .pi / 180.0))
        let v1x = (aEnd.longitude - aPrev.longitude) * latScale
        let v1y = aEnd.latitude - aPrev.latitude
        let v2x = (bNext.longitude - bStart.longitude) * latScale
        let v2y = bNext.latitude - bStart.latitude
        let n1 = hypot(v1x, v1y)
        let n2 = hypot(v2x, v2y)
        guard n1 > 1e-9, n2 > 1e-9 else { return true }
        let dot = (v1x * v2x + v1y * v2y) / (n1 * n2)
        return dot >= -0.15
    }

    /// Empreinte du binaire courant pour invalider automatiquement le cache cartographique à chaque nouveau build.
    nonisolated static func currentBuildFingerprint() -> String {
        guard let execPath = Bundle.main.executablePath,
              let attrs = try? FileManager.default.attributesOfItem(atPath: execPath) else {
            return "unknown"
        }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        return "\(Int(mtime))_\(size)"
    }

    /// Supprime les pics de numérisation en aller-retour (~180°) sur de courtes distances avant le lissage.
    nonisolated private static func removeBacktrackSpikes(_ coords: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        guard coords.count >= 3 else { return coords }
        var out: [CLLocationCoordinate2D] = []
        out.reserveCapacity(coords.count)
        out.append(coords[0])
        for pt in coords.dropFirst() {
            if let last = out.last, approxMetersDistance(last, pt) < 0.5 {
                continue
            }
            out.append(pt)
        }

        var changed = true
        while changed && out.count >= 3 {
            changed = false
            var cleaned: [CLLocationCoordinate2D] = [out[0]]
            cleaned.reserveCapacity(out.count)
            var i = 1
            while i < (out.count - 1) {
                let p = cleaned[cleaned.count - 1]
                let c = out[i]
                let a = out[i + 1]
                let latScale = max(0.01, cos(c.latitude * .pi / 180.0))
                let v1x = (c.longitude - p.longitude) * latScale
                let v1y = c.latitude - p.latitude
                let v2x = (a.longitude - c.longitude) * latScale
                let v2y = a.latitude - c.latitude
                let n1 = hypot(v1x, v1y)
                let n2 = hypot(v2x, v2y)
                if n1 > 1e-9 && n2 > 1e-9 {
                    let dot = (v1x * v2x + v1y * v2y) / (n1 * n2)
                    if dot < -0.92 && min(approxMetersDistance(p, c), approxMetersDistance(c, a)) < 120.0 {
                        changed = true
                        i += 1
                        continue
                    }
                }
                cleaned.append(c)
                i += 1
            }
            cleaned.append(out[out.count - 1])
            out = cleaned
        }
        return out
    }

    /// Rééchantillonne uniformément une polyline en abscisse curviligne en conservant exactement les deux extrémités.
    nonisolated private static func resampleUniformArcLength(
        _ coords: [CLLocationCoordinate2D],
        stepMeters: Double
    ) -> [CLLocationCoordinate2D] {
        guard coords.count >= 2, stepMeters > 0 else { return coords }
        var cum: [Double] = [0.0]
        cum.reserveCapacity(coords.count)
        for i in 1..<coords.count {
            cum.append(cum[i - 1] + approxMetersDistance(coords[i - 1], coords[i]))
        }
        let total = cum[coords.count - 1]
        guard total >= stepMeters * 1.5 else { return coords }

        let nSteps = max(2, Int((total / stepMeters).rounded()))
        let actualStep = total / Double(nSteps)
        var out: [CLLocationCoordinate2D] = [coords[0]]
        out.reserveCapacity(nSteps + 1)

        var seg = 0
        for k in 1..<nSteps {
            let target = Double(k) * actualStep
            while seg < coords.count - 2 && cum[seg + 1] < target {
                seg += 1
            }
            let segLen = cum[seg + 1] - cum[seg]
            let t = segLen > 1e-9 ? (target - cum[seg]) / segLen : 0.0
            let lat = coords[seg].latitude + (coords[seg + 1].latitude - coords[seg].latitude) * t
            let lon = coords[seg].longitude + (coords[seg + 1].longitude - coords[seg].longitude) * t
            out.append(CLLocationCoordinate2D(latitude: lat, longitude: lon))
        }
        out.append(coords[coords.count - 1])
        return out
    }

    /// Lissage gaussien en abscisse curviligne : transforme chaque virage (y compris les micro-arcs serrés)
    /// en courbe large et continue tout en verrouillant les extrémités des tronçons.
    nonisolated static func gaussianSmoothArcLength(
        _ coords: [CLLocationCoordinate2D],
        sigmaMeters: Double,
        stepMeters: Double = 12.0,
        simplifyToleranceMeters: Double = 0.25
    ) -> [CLLocationCoordinate2D] {
        let cleaned = removeBacktrackSpikes(coords)
        let res = resampleUniformArcLength(cleaned, stepMeters: stepMeters)
        let n = res.count
        guard n > 2, sigmaMeters > 0 else { return res }

        var totalLength = 0.0
        for i in 0..<(n - 1) {
            totalLength += approxMetersDistance(res[i], res[i + 1])
        }
        let ds = max(1e-3, totalLength / Double(max(1, n - 1)))
        let maxRadius = Int(ceil(2.8 * sigmaMeters / ds))
        let inv2Sigma2Main = 1.0 / (2.0 * sigmaMeters * sigmaMeters)

        var mainWeights = [Double](repeating: 0.0, count: maxRadius + 1)
        for k in 0...maxRadius {
            let d = Double(k) * ds
            mainWeights[k] = exp(-(d * d) * inv2Sigma2Main)
        }

        var smoothed: [CLLocationCoordinate2D] = []
        smoothed.reserveCapacity(n)
        smoothed.append(res[0])

        for i in 1..<(n - 1) {
            let edgeDist = Double(min(i, n - 1 - i)) * ds
            if edgeDist * 0.6 >= sigmaMeters && i >= maxRadius && (n - 1 - i) >= maxRadius {
                let w0 = mainWeights[0]
                var wSum = w0
                var latSum = res[i].latitude * w0
                var lonSum = res[i].longitude * w0
                for k in 1...maxRadius {
                    let w = mainWeights[k]
                    let p1 = res[i - k]
                    let p2 = res[i + k]
                    latSum += (p1.latitude + p2.latitude) * w
                    lonSum += (p1.longitude + p2.longitude) * w
                    wSum += 2.0 * w
                }
                smoothed.append(CLLocationCoordinate2D(latitude: latSum / wSum, longitude: lonSum / wSum))
            } else {
                let localSigma = max(ds * 0.75, min(sigmaMeters, edgeDist * 0.6))
                let r = max(1, min(maxRadius, i, n - 1 - i, Int(ceil(2.8 * localSigma / ds))))
                let inv2Sigma2 = 1.0 / (2.0 * localSigma * localSigma)
                var wSum = 1.0
                var latSum = res[i].latitude
                var lonSum = res[i].longitude
                for k in 1...r {
                    let d = Double(k) * ds
                    let w = exp(-(d * d) * inv2Sigma2)
                    let p1 = res[i - k]
                    let p2 = res[i + k]
                    latSum += (p1.latitude + p2.latitude) * w
                    lonSum += (p1.longitude + p2.longitude) * w
                    wSum += 2.0 * w
                }
                smoothed.append(CLLocationCoordinate2D(latitude: latSum / wSum, longitude: lonSum / wSum))
            }
        }

        smoothed.append(res[n - 1])
        return simplifyCollinearPoints(smoothed, toleranceMeters: simplifyToleranceMeters)
    }

    /// Fusionne les segments contigus dont les extrémités sont à moins de `stitchThresholdMeters` et lisse les courbes en abscisse curviligne.
    nonisolated static func stitchAndSmoothPolylines(
        _ polylines: [MKPolyline],
        isDashed: Bool = false,
        transportType: TransportType = .metro,
        stitchThresholdMeters: Double = 18.0
    ) -> [MKPolyline] {
        var chains = polylines.map { extractCoordinates(from: $0) }.filter { $0.count >= 2 }
        guard !chains.isEmpty else { return polylines }

        // Chaînage glouton des tronçons contigus pour éviter les cassures entre segments GeoJSON
        var didMerge = true
        while didMerge {
            didMerge = false
            var i = 0
            while i < chains.count {
                var current = chains[i]
                var j = i + 1
                var mergedCurrent = false

                while j < chains.count {
                    let other = chains[j]
                    guard current.count >= 2, other.count >= 2,
                          let cFirst = current.first, let cLast = current.last,
                          let oFirst = other.first, let oLast = other.last else {
                        j += 1
                        continue
                    }

                    if approxMetersDistance(cLast, oFirst) <= stitchThresholdMeters,
                       canSmoothlyChain(from: current[current.count - 2], aEnd: cLast, to: oFirst, bNext: other[1]) {
                        current.append(contentsOf: other.dropFirst())
                        chains[i] = current
                        chains.remove(at: j)
                        didMerge = true
                        mergedCurrent = true
                        break
                    } else if approxMetersDistance(cLast, oLast) <= stitchThresholdMeters,
                              canSmoothlyChain(from: current[current.count - 2], aEnd: cLast, to: oLast, bNext: other[other.count - 2]) {
                        current.append(contentsOf: other.reversed().dropFirst())
                        chains[i] = current
                        chains.remove(at: j)
                        didMerge = true
                        mergedCurrent = true
                        break
                    } else if approxMetersDistance(cFirst, oLast) <= stitchThresholdMeters,
                              canSmoothlyChain(from: other[other.count - 2], aEnd: oLast, to: cFirst, bNext: current[1]) {
                        current = Array(other) + Array(current.dropFirst())
                        chains[i] = current
                        chains.remove(at: j)
                        didMerge = true
                        mergedCurrent = true
                        break
                    } else if approxMetersDistance(cFirst, oFirst) <= stitchThresholdMeters,
                              canSmoothlyChain(from: other[1], aEnd: oFirst, to: cFirst, bNext: current[1]) {
                        current = Array(other.reversed()) + Array(current.dropFirst())
                        chains[i] = current
                        chains.remove(at: j)
                        didMerge = true
                        mergedCurrent = true
                        break
                    }
                    j += 1
                }

                if !mergedCurrent {
                    i += 1
                }
            }
        }

        let sigma: Double
        let step: Double
        switch transportType {
        case .tram, .cable:
            sigma = 55.0
            step = 12.0
        case .rer, .transilien, .train:
            sigma = 85.0
            step = 18.0
        default:
            sigma = isDashed ? 65.0 : 80.0
            step = 12.0
        }

        return chains.compactMap { coords -> MKPolyline? in
            let finalCoords = gaussianSmoothArcLength(coords, sigmaMeters: sigma, stepMeters: step, simplifyToleranceMeters: 0.25)
            guard finalCoords.count >= 2 else { return nil }
            return MKPolyline(coordinates: finalCoords, count: finalCoords.count)
        }
    }

    /// Lissage de Chaikin borné : arrondit les angles marqués tout en restant fidèle à la géométrie des voies.
    nonisolated static func smoothCoordinates(
        _ coordinates: [CLLocationCoordinate2D],
        passes: Int = 3,
        maxCornerOffsetMeters: Double = 28.0
    ) -> [CLLocationCoordinate2D] {
        guard coordinates.count > 2, passes > 0 else { return coordinates }

        // Déduplication préalable des points quasi confondus (< 1.5 m)
        var deduped: [CLLocationCoordinate2D] = []
        deduped.reserveCapacity(coordinates.count)
        for pt in coordinates {
            if let last = deduped.last, approxMetersDistance(last, pt) < 1.5 {
                continue
            }
            deduped.append(pt)
        }
        if deduped.count <= 2 { return deduped }

        let cosFlatThreshold = cos(1.2 * .pi / 180.0)
        var current = deduped

        for _ in 0..<passes {
            guard current.count > 2 else { break }
            var next: [CLLocationCoordinate2D] = []
            next.reserveCapacity(current.count * 2)
            next.append(current[0])

            for i in 1..<(current.count - 1) {
                let prev = current[i - 1]
                let curr = current[i]
                let after = current[i + 1]

                let len1 = approxMetersDistance(prev, curr)
                let len2 = approxMetersDistance(curr, after)

                guard len1 > 0.5 && len2 > 0.5 else {
                    next.append(curr)
                    continue
                }

                let latScale = cos(curr.latitude * .pi / 180.0)
                let v1x = (curr.longitude - prev.longitude) * latScale
                let v1y = curr.latitude - prev.latitude
                let v2x = (after.longitude - curr.longitude) * latScale
                let v2y = after.latitude - curr.latitude

                let n1 = sqrt(v1x * v1x + v1y * v1y)
                let n2 = sqrt(v2x * v2x + v2y * v2y)

                if n1 > 0 && n2 > 0 {
                    let dot = (v1x * v2x + v1y * v2y) / (n1 * n2)
                    // Angle quasi plat (< 2°) : conserver le sommet tel quel
                    if dot >= cosFlatThreshold {
                        next.append(curr)
                        continue
                    }
                }

                let d1 = min(0.25 * len1, maxCornerOffsetMeters)
                let d2 = min(0.25 * len2, maxCornerOffsetMeters)
                let t1 = d1 / len1
                let t2 = d2 / len2

                let q = CLLocationCoordinate2D(
                    latitude: curr.latitude + (prev.latitude - curr.latitude) * t1,
                    longitude: curr.longitude + (prev.longitude - curr.longitude) * t1
                )
                let r = CLLocationCoordinate2D(
                    latitude: curr.latitude + (after.latitude - curr.latitude) * t2,
                    longitude: curr.longitude + (after.longitude - curr.longitude) * t2
                )
                next.append(q)
                next.append(r)
            }

            if let last = current.last {
                next.append(last)
            }
            current = next
        }

        return current
    }

    nonisolated private static func normalizeLineKeyName(_ name: String, type: TransportType) -> String {
        let upper = name.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if type == .metro {
            if upper == "3B" { return "3BIS" }
            if upper == "7B" { return "7BIS" }
        }
        if type == .tram && upper.hasPrefix("T") && upper.count > 1 {
            return String(upper.dropFirst())
        }
        return upper
    }

    nonisolated private static let genericStationWords: Set<String> = [
        "saint", "sainte", "porte", "avenue", "place", "rue", "pont", "mairie", "gare", "parc", "hotel", "ville"
    ]

    nonisolated private static let stopWordsForMatching: Set<String> = [
        "de", "du", "des", "la", "le", "les", "et", "en", "sur", "sous",
        "aux", "au", "d", "l", "gare", "station", "rer", "metro", "train", "tram", "sncf", "paris"
    ]

    nonisolated private static func extractNormalizedWords(_ name: String) -> Set<String> {
        let folded = name
            .replacingOccurrences(of: "\u{200B}", with: "")
            .folding(options: .diacriticInsensitive, locale: .current)
            .lowercased()
        let cleaned = folded.replacingOccurrences(of: "[^a-z0-9]+", with: " ", options: .regularExpression)
        let parts = cleaned.split(separator: " ").map(String.init)
        return Set(parts.filter { $0.count >= 2 && !stopWordsForMatching.contains($0) })
    }

    nonisolated struct PlatformLookupEntry: Sendable {
        let normalizedName: String
        let words: Set<String>
        let coord: CLLocationCoordinate2D
    }

    /// Charge les coordonnées précises par ligne depuis `arrets-lignes.csv` (hors bus), indexées avec nom normalisé et mots distinctifs.
    nonisolated private static func loadPlatformCoordinatesLookup(csvFileURL: URL? = nil) -> [String: [PlatformLookupEntry]] {
        guard let url = csvFileURL ?? resourceURL(named: "arrets-lignes", withExtension: "csv"),
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            return [:]
        }

        var lookup: [String: [PlatformLookupEntry]] = [:]
        let rows = content.components(separatedBy: .newlines)

        for (index, row) in rows.enumerated() where index > 0 {
            guard !row.isEmpty else { continue }
            let columns = parseCSVLineStatic(row)
            guard columns.count > 8 else { continue }

            let modeStr = columns[8]
            if modeStr == "Bus" { continue }

            guard let lat = Double(columns[5]), let lon = Double(columns[4]) else { continue }

            let normName = normalizedRailStationName(columns[3])
            let words = distinctiveNameWords(columns[3])
            let lineName = columns[7].uppercased()
                .replacingOccurrences(of: "RER", with: "")
                .replacingOccurrences(of: "TRANSILIEN", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let type = mapTransportTypeStatic(modeStr, lineName: lineName)
            let normLine = normalizeLineKeyName(lineName, type: type)
            let key = "\(type.rawValue)_\(normLine)"
            lookup[key, default: []].append(PlatformLookupEntry(
                normalizedName: normName,
                words: words,
                coord: CLLocationCoordinate2D(latitude: lat, longitude: lon)
            ))
        }

        return lookup
    }

    /// Retourne le point projeté le plus proche sur un ensemble de polylines dans la limite `maxDist` (mètres).
    nonisolated static func closestPointOnPolylines(
        _ coord: CLLocationCoordinate2D,
        polylines: [MKPolyline],
        maxDist: Double
    ) -> (coordinate: CLLocationCoordinate2D, distance: Double)? {
        let mapPoint = MKMapPoint(coord)
        var bestPoint: MKMapPoint?
        var bestDistance = maxDist

        for polyline in polylines {
            let count = polyline.pointCount
            guard count >= 2 else { continue }
            let pts = polyline.points()

            for i in 0..<(count - 1) {
                let a = pts[i]
                let b = pts[i + 1]
                let dx = b.x - a.x
                let dy = b.y - a.y
                let lenSq = dx * dx + dy * dy
                let proj: MKMapPoint
                if lenSq > 0 {
                    let t = max(0.0, min(1.0, ((mapPoint.x - a.x) * dx + (mapPoint.y - a.y) * dy) / lenSq))
                    proj = MKMapPoint(x: a.x + t * dx, y: a.y + t * dy)
                } else {
                    proj = a
                }

                let dist = mapPoint.distance(to: proj)
                if dist < bestDistance {
                    bestDistance = dist
                    bestPoint = proj
                }
            }
        }
        guard let bestPoint else { return nil }
        return (bestPoint.coordinate, bestDistance)
    }

    /// Fait glisser une coordonnée projetée le long de sa propre polyline de `distanceMeters` (positif ou négatif).
    nonisolated private static func slideAlongPolyline(
        _ coord: CLLocationCoordinate2D,
        polylines: [MKPolyline],
        distanceMeters: Double
    ) -> CLLocationCoordinate2D {
        let targetPoint = MKMapPoint(coord)
        var bestPolyline: MKPolyline?
        var bestSegIndex = 0
        var bestT = 0.0
        var bestDistance = Double.infinity

        for polyline in polylines {
            let count = polyline.pointCount
            guard count >= 2 else { continue }
            let pts = polyline.points()

            for i in 0..<(count - 1) {
                let a = pts[i]
                let b = pts[i + 1]
                let dx = b.x - a.x
                let dy = b.y - a.y
                let lenSq = dx * dx + dy * dy
                let t = lenSq > 0 ? max(0.0, min(1.0, ((targetPoint.x - a.x) * dx + (targetPoint.y - a.y) * dy) / lenSq)) : 0.0
                let proj = MKMapPoint(x: a.x + t * dx, y: a.y + t * dy)
                let dist = targetPoint.distance(to: proj)
                if dist < bestDistance {
                    bestDistance = dist
                    bestPolyline = polyline
                    bestSegIndex = i
                    bestT = t
                }
            }
        }

        guard let poly = bestPolyline, poly.pointCount >= 2 else { return coord }
        let pts = poly.points()
        let count = poly.pointCount
        var remaining = abs(distanceMeters)

        if distanceMeters >= 0 {
            var segIdx = bestSegIndex
            var currentPt = MKMapPoint(
                x: pts[segIdx].x + bestT * (pts[segIdx + 1].x - pts[segIdx].x),
                y: pts[segIdx].y + bestT * (pts[segIdx + 1].y - pts[segIdx].y)
            )
            while segIdx < count - 1 {
                let nextPt = pts[segIdx + 1]
                let segDist = currentPt.distance(to: nextPt)
                if remaining <= segDist && segDist > 1e-6 {
                    let ratio = remaining / segDist
                    return MKMapPoint(
                        x: currentPt.x + (nextPt.x - currentPt.x) * ratio,
                        y: currentPt.y + (nextPt.y - currentPt.y) * ratio
                    ).coordinate
                }
                remaining -= segDist
                segIdx += 1
                currentPt = pts[segIdx]
            }
            return pts[count - 1].coordinate
        } else {
            var segIdx = bestSegIndex
            var currentPt = MKMapPoint(
                x: pts[segIdx].x + bestT * (pts[segIdx + 1].x - pts[segIdx].x),
                y: pts[segIdx].y + bestT * (pts[segIdx + 1].y - pts[segIdx].y)
            )
            while segIdx >= 0 {
                let prevPt = pts[segIdx]
                let segDist = currentPt.distance(to: prevPt)
                if remaining <= segDist && segDist > 1e-6 {
                    let ratio = remaining / segDist
                    return MKMapPoint(
                        x: currentPt.x + (prevPt.x - currentPt.x) * ratio,
                        y: currentPt.y + (prevPt.y - currentPt.y) * ratio
                    ).coordinate
                }
                remaining -= segDist
                segIdx -= 1
                if segIdx >= 0 {
                    currentPt = pts[segIdx + 1]
                }
            }
            return pts[0].coordinate
        }
    }

    nonisolated private static func bestCSVPlatformSeed(
        stationName: String,
        platformName: String,
        platformCoordinate: CLLocationCoordinate2D,
        entries: [PlatformLookupEntry]
    ) -> CLLocationCoordinate2D? {
        let nearby = entries.filter { approxMetersDistance($0.coord, platformCoordinate) <= 550.0 }
        guard !nearby.isEmpty else { return nil }

        let targetNames = [normalizedRailStationName(platformName), normalizedRailStationName(stationName)]
        let targetWordSets = [distinctiveNameWords(platformName), distinctiveNameWords(stationName)]
        let groups = Dictionary(grouping: nearby, by: \.normalizedName)

        var bestScore = 0.0
        var bestDist = Double.infinity
        var bestCoord: CLLocationCoordinate2D?

        for (csvNormName, groupEntries) in groups {
            let csvWords = groupEntries[0].words
            let avgLat = groupEntries.reduce(0.0) { $0 + $1.coord.latitude } / Double(groupEntries.count)
            let avgLon = groupEntries.reduce(0.0) { $0 + $1.coord.longitude } / Double(groupEntries.count)
            let avgCoord = CLLocationCoordinate2D(latitude: avgLat, longitude: avgLon)
            let dist = approxMetersDistance(avgCoord, platformCoordinate)

            var score = 0.0
            for idx in 0..<2 {
                let targetNorm = targetNames[idx]
                let targetWords = targetWordSets[idx]
                if csvNormName == targetNorm && !targetNorm.isEmpty {
                    score = max(score, 1.0)
                    continue
                }
                guard !targetWords.isEmpty, !csvWords.isEmpty else { continue }
                let inter = targetWords.intersection(csvWords)
                guard !inter.isEmpty else { continue }

                if targetWords.isSubset(of: csvWords) || csvWords.isSubset(of: targetWords) {
                    let minCount = min(targetWords.count, csvWords.count)
                    let onlyGeneric = (minCount == 1) && inter.isSubset(of: genericStationWords)
                    if !onlyGeneric {
                        score = max(score, 0.90)
                    }
                }
                let f1 = (2.0 * Double(inter.count)) / Double(targetWords.count + csvWords.count)
                score = max(score, f1)
            }

            guard score >= 0.65 else { continue }
            if score > bestScore + 0.05 || (abs(score - bestScore) <= 0.05 && dist < bestDist) {
                bestScore = score
                bestDist = dist
                bestCoord = avgCoord
            }
        }

        return bestCoord
    }

    /// Projette chaque quai ferré sur le tracé de sa propre ligne (enrichi par les coordonnées réelles de quais CSV).
    /// Fusionne les arrêts de bus régionaux portant le même nom lorsqu'ils sont proches (ex. aller/retour
    /// de part et d'autre d'un boulevard) en un seul marqueur centré sur la moyenne des positions.
    nonisolated static func mergeNearbySameNameBusStations(
        _ stations: [MapStation],
        maxDistanceMeters: Double = 160.0
    ) -> [MapStation] {
        guard stations.count > 1 else { return stations }

        func normalizeStopName(_ raw: String) -> String {
            raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Ne fusionner que les arrêts dont le nom normalisé est identique et qui sont dans le rayon
        var bucketsByName: [String: [[MapStation]]] = [:]
        var orderedKeys: [String] = []

        for station in stations {
            let key = normalizeStopName(station.name)
            if bucketsByName[key] == nil {
                orderedKeys.append(key)
                bucketsByName[key] = [[station]]
                continue
            }
            var clusters = bucketsByName[key]!
            if let matchIdx = clusters.firstIndex(where: { cluster in
                let ref = cluster[0].coordinate
                let latScale = max(0.01, cos(ref.latitude * .pi / 180.0))
                let dLon = (station.coordinate.longitude - ref.longitude) * latScale * 111319.5
                let dLat = (station.coordinate.latitude - ref.latitude) * 111319.5
                return hypot(dLon, dLat) <= maxDistanceMeters
            }) {
                clusters[matchIdx].append(station)
            } else {
                clusters.append([station])
            }
            bucketsByName[key] = clusters
        }

        var merged: [MapStation] = []
        merged.reserveCapacity(stations.count)

        for key in orderedKeys {
            guard let clusters = bucketsByName[key] else { continue }
            for cluster in clusters {
                if cluster.count == 1 {
                    merged.append(cluster[0])
                    continue
                }

                let first = cluster[0]
                let avgLat = cluster.reduce(0.0) { $0 + $1.coordinate.latitude } / Double(cluster.count)
                let avgLon = cluster.reduce(0.0) { $0 + $1.coordinate.longitude } / Double(cluster.count)
                let centerCoord = CLLocationCoordinate2D(latitude: avgLat, longitude: avgLon)

                var seenLineKeys = Set<String>()
                var mergedLines: [StationLine] = []
                var seenPlatformIds = Set<String>()
                var mergedPlatforms: [StopPoint] = []
                var uicCode: String? = first.uicCode

                for st in cluster {
                    if (uicCode == nil || uicCode?.isEmpty == true),
                       let code = st.uicCode, !code.isEmpty {
                        uicCode = code
                    }
                    for line in st.lines {
                        let lk = "\(line.type.rawValue)_\(line.name.uppercased())"
                        if seenLineKeys.insert(lk).inserted {
                            mergedLines.append(line)
                        }
                    }
                    for p in st.platforms {
                        if seenPlatformIds.insert(p.id).inserted {
                            mergedPlatforms.append(p)
                        }
                    }
                }

                let mainType = mergedLines.max(by: { $0.type.priority < $1.type.priority })?.type ?? first.mainType
                let isHub = mergedLines.count >= 2 || (uicCode != nil && !uicCode!.isEmpty)

                merged.append(
                    MapStation(
                        id: first.id,
                        name: first.name,
                        coordinate: centerCoord,
                        platforms: mergedPlatforms,
                        isHub: isHub,
                        mainType: mainType,
                        lines: mergedLines,
                        city: first.city,
                        uicCode: uicCode,
                        cityId: first.cityId
                    )
                )
            }
        }

        return merged
    }

    nonisolated static func snapStationsToPolylines(
        _ stations: [MapStation],
        lines: [LineTrace],
        platformLookup providedLookup: [String: [PlatformLookupEntry]]? = nil,
        includeBusLines: Bool = false
    ) -> [MapStation] {
        guard !stations.isEmpty, !lines.isEmpty else { return stations }

        let maxSnapDistance: Double = 700.0
        let railMaxSnapDistance: Double = 1500.0
        var polylinesByKey: [String: [MKPolyline]] = [:]
        for line in lines {
            let normName = normalizeLineKeyName(line.name, type: line.type)
            let key = "\(line.type.rawValue)_\(normName)"
            polylinesByKey[key, default: []].append(contentsOf: line.polylines)
        }

        let platformLookup = providedLookup ?? loadPlatformCoordinatesLookup()

        return Array<MapStation>(unsafeUninitializedCapacity: stations.count) { buffer, initializedCount in
            DispatchQueue.concurrentPerform(iterations: stations.count) { stationIdx in
                let station = stations[stationIdx]
                let railLines = station.lines.filter {
                    $0.type == .metro || $0.type == .rer || $0.type == .tram || $0.type == .transilien || $0.type == .cable || (includeBusLines && $0.type == .bus)
                }
                guard !railLines.isEmpty else {
                    buffer.initializeElement(at: stationIdx, to: station)
                    return
                }

                var updatedPlatforms: [StopPoint] = []
                updatedPlatforms.reserveCapacity(station.platforms.count)
                var placedByLineKey: [String: CLLocationCoordinate2D] = [:]
                var snappedLineKeys: Set<String> = []

                for platform in station.platforms {
                    guard includeBusLines || platform.type != .bus else {
                        updatedPlatforms.append(platform)
                        continue
                    }

                    let normLine = normalizeLineKeyName(platform.lineName, type: platform.type)
                    let lineKey = "\(platform.type.rawValue)_\(normLine)"

                    if let alreadyPlaced = placedByLineKey[lineKey] {
                        updatedPlatforms.append(StopPoint(
                            id: platform.id,
                            stopAreaId: platform.stopAreaId,
                            name: platform.name,
                            coordinate: alreadyPlaced,
                            type: platform.type,
                            lineName: platform.lineName
                        ))
                        continue
                    }

                    let matchingPolylines = polylinesByKey[lineKey] ?? []
                    var seedCoord = platform.coordinate

                    if let entries = platformLookup[lineKey],
                       let csvCoord = bestCSVPlatformSeed(
                           stationName: station.name,
                           platformName: platform.name,
                           platformCoordinate: platform.coordinate,
                           entries: entries
                       ) {
                        if !matchingPolylines.isEmpty,
                           let origSnap = closestPointOnPolylines(platform.coordinate, polylines: matchingPolylines, maxDist: 100.0),
                           origSnap.distance <= 35.0 {
                            let csvDist = closestPointOnPolylines(csvCoord, polylines: matchingPolylines, maxDist: 1000.0)?.distance ?? .infinity
                            if csvDist <= 80.0 {
                                seedCoord = csvCoord
                            }
                        } else {
                            seedCoord = csvCoord
                        }
                    }

                    let snapLimit = (platform.type == .metro || platform.type == .rer) ? railMaxSnapDistance : maxSnapDistance
                    var finalCoord: CLLocationCoordinate2D
                    if !matchingPolylines.isEmpty,
                       let snapped = closestPointOnPolylines(seedCoord, polylines: matchingPolylines, maxDist: snapLimit) {
                        finalCoord = snapped.coordinate
                        snappedLineKeys.insert(lineKey)
                    } else {
                        finalCoord = seedCoord
                    }

                    // Si ce point est à < 18 m d'un autre quai déjà placé sur une autre ligne de cette station,
                    // faire glisser le marqueur le long de sa propre polyline pour éviter la collision aux croisements.
                    let placedCoords = Array(placedByLineKey.values)
                    if placedCoords.contains(where: { approxMetersDistance($0, finalCoord) < 18.0 }),
                       !matchingPolylines.isEmpty {
                        let baseSnapped = finalCoord
                        let candidateOffsets: [Double] = [18, -18, 36, -36, 54, -54, 72, -72, 90, -90]
                        var bestCandidate = baseSnapped
                        var bestMinDist = placedCoords.map { approxMetersDistance($0, baseSnapped) }.min() ?? 0.0

                        for offset in candidateOffsets {
                            let candidate = slideAlongPolyline(baseSnapped, polylines: matchingPolylines, distanceMeters: offset)
                            let minDist = placedCoords.map { approxMetersDistance($0, candidate) }.min() ?? .infinity
                            if minDist >= 16.0 {
                                bestCandidate = candidate
                                break
                            }
                            if minDist > bestMinDist {
                                bestMinDist = minDist
                                bestCandidate = candidate
                            }
                        }
                        finalCoord = bestCandidate
                    }

                    placedByLineKey[lineKey] = finalCoord
                    updatedPlatforms.append(StopPoint(
                        id: platform.id,
                        stopAreaId: platform.stopAreaId,
                        name: platform.name,
                        coordinate: finalCoord,
                        type: platform.type,
                        lineName: platform.lineName
                    ))
                }

                // Garantir qu'aucune ligne ferrée présente dans station.lines ne reste sans quai projeté sur sa polyline
                for railLine in railLines {
                    let normLine = normalizeLineKeyName(railLine.name, type: railLine.type)
                    let lineKey = "\(railLine.type.rawValue)_\(normLine)"
                    guard placedByLineKey[lineKey] == nil else { continue }
                    let matchingPolylines = polylinesByKey[lineKey] ?? []
                    guard !matchingPolylines.isEmpty else { continue }

                    let snapLimit = (railLine.type == .metro || railLine.type == .rer) ? railMaxSnapDistance : maxSnapDistance
                    guard let snapped = closestPointOnPolylines(station.coordinate, polylines: matchingPolylines, maxDist: snapLimit) else {
                        continue
                    }

                    var finalCoord = snapped.coordinate
                    let placedCoords = Array(placedByLineKey.values)
                    if placedCoords.contains(where: { approxMetersDistance($0, finalCoord) < 18.0 }) {
                        let baseSnapped = finalCoord
                        let candidateOffsets: [Double] = [18, -18, 36, -36, 54, -54, 72, -72, 90, -90]
                        var bestCandidate = baseSnapped
                        var bestMinDist = placedCoords.map { approxMetersDistance($0, baseSnapped) }.min() ?? 0.0

                        for offset in candidateOffsets {
                            let candidate = slideAlongPolyline(baseSnapped, polylines: matchingPolylines, distanceMeters: offset)
                            let minDist = placedCoords.map { approxMetersDistance($0, candidate) }.min() ?? .infinity
                            if minDist >= 16.0 {
                                bestCandidate = candidate
                                break
                            }
                            if minDist > bestMinDist {
                                bestMinDist = minDist
                                bestCandidate = candidate
                            }
                        }
                        finalCoord = bestCandidate
                    }

                    placedByLineKey[lineKey] = finalCoord
                    snappedLineKeys.insert(lineKey)
                    updatedPlatforms.append(StopPoint(
                        id: "snapped_\(station.id)_\(lineKey)",
                        stopAreaId: station.id,
                        name: station.name,
                        coordinate: finalCoord,
                        type: railLine.type,
                        lineName: railLine.name
                    ))
                }

                let primaryCoord: CLLocationCoordinate2D
                if let primaryPlatform = updatedPlatforms.first(where: {
                    $0.type == station.mainType &&
                    snappedLineKeys.contains("\($0.type.rawValue)_\(normalizeLineKeyName($0.lineName, type: $0.type))")
                }) ?? updatedPlatforms.first(where: {
                    $0.type != .bus &&
                    snappedLineKeys.contains("\($0.type.rawValue)_\(normalizeLineKeyName($0.lineName, type: $0.type))")
                }) ?? updatedPlatforms.first(where: { $0.type == station.mainType }) ?? updatedPlatforms.first(where: { $0.type != .bus }) {
                    primaryCoord = primaryPlatform.coordinate
                } else {
                    primaryCoord = station.coordinate
                }

                buffer.initializeElement(at: stationIdx, to: MapStation(
                    id: station.id,
                    name: station.name,
                    coordinate: primaryCoord,
                    platforms: updatedPlatforms,
                    isHub: station.isHub,
                    mainType: station.mainType,
                    lines: station.lines,
                    city: station.city,
                    prioritizedLine: station.prioritizedLine,
                    uicCode: station.uicCode,
                    cityId: station.cityId
                ))
            }
            initializedCount = stations.count
        }
    }

    // MARK: - Grand Paris Express Loader

    struct GPEStationFeature: Codable {
        struct Geometry: Codable {
            let coordinates: [Double]
            let type: String
        }
        struct Properties: Codable {
            let libelle: String?
            let code: String?
            let ligne: String?
        }
        let geometry: Geometry
        let properties: Properties
    }

    struct GPEFeatureCollection: Codable {
        let features: [GPEStationFeature]
    }

    nonisolated private static func findGPEMergeTargetIndex(for newStat: MapStation, in list: [MapStation]) -> Int? {
        let newNorm = normalizedRailStationName(newStat.name)
        let newWords = distinctiveNameWords(newStat.name)

        var bestIdx: Int?
        var bestDist = Double.infinity

        for (idx, existing) in list.enumerated() {
            let d = approxMetersDistance(existing.coordinate, newStat.coordinate)
            guard d < 350.0 else { continue }

            let exNorm = normalizedRailStationName(existing.name)
            let exWords = distinctiveNameWords(existing.name)

            let matchesName = (exNorm == newNorm) && !newNorm.isEmpty
            let matchesWords: Bool = {
                guard d < 250.0, !newWords.isEmpty, !exWords.isEmpty else { return false }
                let inter = newWords.intersection(exWords)
                guard !inter.isEmpty else { return false }
                if newWords.isSubset(of: exWords) || exWords.isSubset(of: newWords) {
                    let minCount = min(newWords.count, exWords.count)
                    let onlyGeneric = (minCount == 1) && inter.isSubset(of: genericStationWords)
                    if !onlyGeneric { return true }
                }
                let f1 = (2.0 * Double(inter.count)) / Double(newWords.count + exWords.count)
                return f1 >= 0.65
            }()
            let isRailCoLocated = (d < 90.0) && (newStat.mainType != .tram) && !exNorm.isEmpty && exNorm != "nc" && (
                existing.mainType == .metro || existing.mainType == .rer
                || existing.mainType == .transilien || existing.mainType == .train
            )

            if (matchesName || matchesWords || isRailCoLocated) && d < bestDist {
                bestDist = d
                bestIdx = idx
            }
        }
        return bestIdx
    }

    nonisolated private static func parseGPEStationsAndLines(
        gpeURL: URL? = nil,
        projetsLignesURL: URL? = nil,
        projetsArretsURL: URL? = nil,
        ligne15SudURL: URL? = nil,
        colorResolver: (String, TransportType) -> Color
    ) -> (stations: [MapStation], lines: [LineTrace])? {
        guard let url = gpeURL ?? resourceURL(named: "point-de-localisation-des-gares-du-grand-paris-express", withExtension: "geojson") else {
            return nil
        }

        do {
            let data = try Data(contentsOf: url)
            let collection = try JSONDecoder().decode(GPEFeatureCollection.self, from: data)
            
            var parsedStations: [MapStation] = []
            var stationsByLine: [String: [(name: String, code: String, coord: CLLocationCoordinate2D)]] = [:]
            
            for feature in collection.features {
                guard var name = feature.properties.libelle,
                      let code = feature.properties.code,
                      let lineStr = feature.properties.ligne,
                      feature.geometry.coordinates.count >= 2 else { continue }
                
                let coords = feature.geometry.coordinates
                var coordinate = CLLocationCoordinate2D(latitude: coords[1], longitude: coords[0])
                
                // Relocate and rename Line 15 Bagneux station to Bagneux - Lucie Aubrac
                if name == "Bagneux" && lineStr.contains("15") {
                    name = "Bagneux - Lucie Aubrac"
                    coordinate = CLLocationCoordinate2D(latitude: 48.80353046920307, longitude: 2.317499440854107)
                }
                
                let lineParts = lineStr.split(separator: "/").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                var stationLines: [StationLine] = []
                
                for part in lineParts {
                    let normLine = part.replacingOccurrences(of: "L", with: "")
                    // La ligne 14 complète (y compris Orly & Saint-Denis - Pleyel) provient déjà du référentiel officiel.
                    if normLine == "14" {
                        continue
                    }
                    let type: TransportType = .metro
                    stationLines.append(StationLine(name: normLine, type: type))
                    stationsByLine[normLine, default: []].append((name: name, code: code, coord: coordinate))
                }

                guard !stationLines.isEmpty else { continue }
                
                let stopPoints = stationLines.map { sLine in
                    StopPoint(
                        id: "\(code)_\(sLine.name)",
                        stopAreaId: "",
                        name: name,
                        coordinate: coordinate,
                        type: .metro,
                        lineName: sLine.name
                    )
                }
                
                let isHub = stationLines.count > 1
                let station = MapStation(
                    id: code,
                    name: name,
                    coordinate: coordinate,
                    platforms: stopPoints,
                    isHub: isHub,
                    mainType: .metro,
                    lines: stationLines.sorted(by: { $0.name < $1.name })
                )
                
                parsedStations.append(station)
            }
            
            var newLines: [LineTrace] = []
            
            // Structures pour décoder projets_lignes_idf.geojson (tracés affinés GPE)
            struct ProjetIDFGeometry: Decodable {
                let type: String
                let lineCoordinates: [[[Double]]]
                
                enum CodingKeys: String, CodingKey {
                    case type, coordinates
                }
                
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

            struct ProjetIDFProperties: Decodable {
                let indice: String?
                let nom_projet: String?
                let operation: String?
                let statut: String?
                let rvb: String?
                let res_com: String?
                let mode: String?
                let sous_mode: String?
                let mes_estime: String?
                let mes_off_tx: String?
            }

            struct ProjetIDFFeature: Decodable {
                let properties: ProjetIDFProperties
                let geometry: ProjetIDFGeometry
            }

            struct ProjetIDFCollection: Decodable {
                let features: [ProjetIDFFeature]
            }
            
            var gpePolylinesByLine: [String: [MKPolyline]] = [:]
            var gpeColorsByLine: [String: Color] = [:]
            var gpeIsDashedByLine: [String: Bool] = [:]
            var gpeOpeningDateByLine: [String: String] = [:]
            var gpeTypeByLine: [String: TransportType] = [:]

            let tramIndices: Set<String> = ["1", "4", "7", "8", "11", "13"]
            let metroRerIndices: Set<String> = ["15", "16", "17", "18", "E"]

            if let projetsUrl = projetsLignesURL ?? resourceURL(named: "projets_lignes_idf", withExtension: "geojson") {
                do {
                    let data = try Data(contentsOf: projetsUrl)
                    let collection = try JSONDecoder().decode(ProjetIDFCollection.self, from: data)
                    
                    for feature in collection.features {
                        guard let rawIndice = feature.properties.indice else { continue }
                        let isTram = (feature.properties.mode?.localizedCaseInsensitiveContains("tram") == true) ||
                                     (feature.properties.sous_mode?.localizedCaseInsensitiveContains("tram") == true)
                        
                        let lineKey: String
                        let lineType: TransportType
                        if metroRerIndices.contains(rawIndice) {
                            lineKey = rawIndice
                            lineType = (rawIndice == "E") ? .rer : .metro
                        } else if isTram && tramIndices.contains(rawIndice) {
                            lineKey = "T\(rawIndice)"
                            lineType = .tram
                        } else {
                            continue
                        }
                        
                        gpeTypeByLine[lineKey] = lineType
                        
                        // Couleur officielle depuis le GeoJSON
                        if gpeColorsByLine[lineKey] == nil, let rvb = feature.properties.rvb {
                            gpeColorsByLine[lineKey] = Color(rgbString: rvb)
                        }
                        
                        // Date de mise en service estimée
                        if gpeOpeningDateByLine[lineKey] == nil {
                            if let mesOff = feature.properties.mes_off_tx, !mesOff.isEmpty, mesOff != "NC" {
                                gpeOpeningDateByLine[lineKey] = mesOff
                            } else if let mesEstime = feature.properties.mes_estime, mesEstime.count >= 4 {
                                gpeOpeningDateByLine[lineKey] = String(mesEstime.prefix(4))
                            }
                        }
                        
                        // Tronçons en travaux/projet -> affichage en pointillés
                        let isTravaux = (feature.properties.statut?.localizedCaseInsensitiveContains("travaux") ?? true)
                        if isTravaux || lineType == .tram {
                            gpeIsDashedByLine[lineKey] = true
                        }
                        
                        for lineCoords in feature.geometry.lineCoordinates {
                            let clCoords = lineCoords.compactMap { pt -> CLLocationCoordinate2D? in
                                guard pt.count >= 2 else { return nil }
                                return CLLocationCoordinate2D(latitude: pt[1], longitude: pt[0])
                            }
                            if clCoords.count > 1 {
                                let polyline = MKPolyline(coordinates: clCoords, count: clCoords.count)
                                gpePolylinesByLine[lineKey, default: []].append(polyline)
                            }
                        }
                    }
                    print("✅ [GPE] Tracés affinés chargés depuis projets_lignes_idf.geojson: 15 (\(gpePolylinesByLine["15"]?.count ?? 0) tronçons), 16 (\(gpePolylinesByLine["16"]?.count ?? 0) tronçons), 17 (\(gpePolylinesByLine["17"]?.count ?? 0) tronçons), 18 (\(gpePolylinesByLine["18"]?.count ?? 0) tronçons)")
                } catch {
                    print("⚠️ [GPE] Erreur lors du décodage de projets_lignes_idf.geojson: \(error)")
                }
            }

            // Charger les arrêts des prolongements (Tramways, RER E Ouest) depuis projets_arrets_idf.geojson
            if let arretsUrl = projetsArretsURL ?? resourceURL(named: "projets_arrets_idf", withExtension: "geojson") {
                struct ProjetArretProperties: Decodable {
                    let nom_arret: String?
                    let indice: String?
                    let mode: String?
                    let sous_mode: String?
                }
                struct ProjetArretGeometry: Decodable {
                    let type: String
                    let coordinates: [Double]
                }
                struct ProjetArretFeature: Decodable {
                    let properties: ProjetArretProperties
                    let geometry: ProjetArretGeometry
                }
                struct ProjetArretCollection: Decodable {
                    let features: [ProjetArretFeature]
                }
                if let data = try? Data(contentsOf: arretsUrl),
                   let arretColl = try? JSONDecoder().decode(ProjetArretCollection.self, from: data) {
                    for (idx, feat) in arretColl.features.enumerated() {
                        guard let name = feat.properties.nom_arret, !name.isEmpty,
                              let rawIndice = feat.properties.indice,
                              feat.geometry.coordinates.count >= 2 else { continue }
                        let isTram = (feat.properties.mode?.localizedCaseInsensitiveContains("tram") == true) ||
                                     (feat.properties.sous_mode?.localizedCaseInsensitiveContains("tram") == true)
                        let lineKey: String
                        let lineType: TransportType
                        if rawIndice == "E" {
                            lineKey = "E"
                            lineType = .rer
                        } else if isTram && tramIndices.contains(rawIndice) {
                            lineKey = "T\(rawIndice)"
                            lineType = .tram
                        } else {
                            continue
                        }
                        let coord = CLLocationCoordinate2D(latitude: feat.geometry.coordinates[1], longitude: feat.geometry.coordinates[0])
                        let sLine = StationLine(name: lineKey, type: lineType)
                        let sp = StopPoint(
                            id: "PROJ_\(lineKey)_\(idx)",
                            stopAreaId: "",
                            name: name,
                            coordinate: coord,
                            type: lineType,
                            lineName: lineKey
                        )
                        parsedStations.append(MapStation(
                            id: "PROJ_\(lineKey)_\(idx)",
                            name: name,
                            coordinate: coord,
                            platforms: [sp],
                            isHub: false,
                            mainType: lineType,
                            lines: [sLine]
                        ))
                    }
                }
            }
            
            // Fallback pour ligne 15 Sud si projets_lignes_idf non disponible
            var fallbackLine15SudPolylines: [MKPolyline] = []
            if (gpePolylinesByLine["15"] ?? []).isEmpty,
               let trace15SudUrl = ligne15SudURL ?? resourceURL(named: "ligne-15-sud-trace-et-localisation-des-gares", withExtension: "geojson") {
                if let traceData = try? Data(contentsOf: trace15SudUrl) {
                    struct TraceFeature: Codable {
                        struct Geometry: Codable {
                            let coordinates: [[Double]]
                            let type: String
                        }
                        struct Properties: Codable {
                            let niv_type: String?
                        }
                        let geometry: Geometry
                        let properties: Properties
                    }
                    struct TraceCollection: Codable {
                        let features: [TraceFeature]
                    }
                    if let traceColl = try? JSONDecoder().decode(TraceCollection.self, from: traceData) {
                        for feat in traceColl.features where feat.properties.niv_type == "Axe ligne" {
                            let clCoords = feat.geometry.coordinates.map { CLLocationCoordinate2D(latitude: $0[1], longitude: $0[0]) }
                            if !clCoords.isEmpty {
                                fallbackLine15SudPolylines.append(MKPolyline(coordinates: clCoords, count: clCoords.count))
                            }
                        }
                    }
                }
            }
            
            for lineName in ["15", "16", "17", "18", "E", "T1", "T4", "T7", "T8", "T11", "T13"] {
                var polylines = gpePolylinesByLine[lineName] ?? []
                let lineType: TransportType = gpeTypeByLine[lineName] ?? ((lineName == "E") ? .rer : .metro)
                
                if polylines.isEmpty {
                    if lineName == "15", !fallbackLine15SudPolylines.isEmpty {
                        polylines = fallbackLine15SudPolylines
                    } else if let stationsInfo = stationsByLine[lineName] {
                        var coords = stationsInfo.map { $0.coord }
                        if coords.count > 1 {
                            polylines.append(MKPolyline(coordinates: &coords, count: coords.count))
                        }
                    }
                }
                
                guard !polylines.isEmpty else { continue }
                
                let color = gpeColorsByLine[lineName] ?? colorResolver(lineName, lineType)
                let isDashed = gpeIsDashedByLine[lineName] ?? true
                
                let line = LineTrace(
                    id: "GPE_\(lineName)",
                    name: lineName,
                    color: color,
                    polylines: stitchAndSmoothPolylines(polylines, isDashed: isDashed, transportType: lineType),
                    type: lineType,
                    isDashed: isDashed,
                    openingDate: gpeOpeningDateByLine[lineName]
                )
                newLines.append(line)
            }

            return (parsedStations, newLines)
        } catch {
            print("❌ Erreur lors du chargement des données Grand Paris Express: \(error)")
            return nil
        }
    }

    nonisolated private static func mergeGPEAndEOLEStations(
        _ parsedStations: [MapStation],
        into baseStations: [MapStation]
    ) -> [MapStation] {
        var updated = baseStations

        for newStat in parsedStations {
            if let index = findGPEMergeTargetIndex(for: newStat, in: updated) {
                let existing = updated[index]
                let mergedLines = Array(Set(existing.lines + newStat.lines)).sorted(by: { $0.name < $1.name })
                let mergedPlatforms = existing.platforms + newStat.platforms

                updated[index] = MapStation(
                    id: existing.id,
                    name: existing.name,
                    coordinate: existing.coordinate,
                    platforms: mergedPlatforms,
                    isHub: true,
                    mainType: existing.mainType,
                    lines: mergedLines,
                    city: existing.city,
                    prioritizedLine: existing.prioritizedLine,
                    uicCode: existing.uicCode
                )
            } else {
                updated.append(newStat)
            }
        }

        // Ajouter la ligne RER E et son quai aux gares ferrées du prolongement Nanterre-la-Folie <-> Mantes-la-Jolie
        let eoleWestStationNames: Set<String> = [
            "houilles carrieres sur seine",
            "poissy",
            "villennes sur seine",
            "vernouillet verneuil",
            "les mureaux",
            "aubergenville elisabethville",
            "epone mezieres",
            "mantes station",
            "mantes la jolie"
        ]
        let rerELine = StationLine(name: "E", type: .rer)
        for i in updated.indices {
            let existing = updated[i]
            guard existing.mainType != .tram else { continue }
            let normName = normalizedRailStationName(existing.name)
            guard eoleWestStationNames.contains(normName) else { continue }

            let mergedLines: [StationLine]
            if existing.lines.contains(rerELine) {
                mergedLines = existing.lines
            } else {
                mergedLines = (existing.lines + [rerELine]).sorted(by: { $0.name < $1.name })
            }

            var mergedPlatforms = existing.platforms
            if !mergedPlatforms.contains(where: { $0.type == .rer && $0.lineName.uppercased() == "E" }) {
                mergedPlatforms.append(
                    StopPoint(
                        id: "\(existing.id)_EOLE_E",
                        stopAreaId: existing.platforms.first?.stopAreaId ?? "",
                        name: existing.name,
                        coordinate: existing.coordinate,
                        type: .rer,
                        lineName: "E"
                    )
                )
            }

            updated[i] = MapStation(
                id: existing.id,
                name: existing.name,
                coordinate: existing.coordinate,
                platforms: mergedPlatforms,
                isHub: true,
                mainType: existing.mainType,
                lines: mergedLines,
                city: existing.city,
                prioritizedLine: existing.prioritizedLine,
                uicCode: existing.uicCode
            )
        }

        return updated
    }

    /// Reconstruit le jeu de données ferré IDF complet (tracés décalés + stations fusionnées et snappées) sans dépendre de SwiftData.
    nonisolated static func buildOfflineParisRailDatasetForAudit() -> (lines: [LineTrace], stations: [MapStation])? {
        guard let groupedStops = parseGeneralStationsFromJSON() else { return nil }
        let instance = MapDataService()
        let baseTraces = instance.loadTracesCold()
        let additionalTraces = instance.loadAdditionalTracesCold()
        let (_, mergedBase) = buildMergedStations(from: groupedStops)

        let gpeParsed = parseGPEStationsAndLines(colorResolver: { name, type in
            resolveLineColor(name, type: type)
        })
        let allLines = baseTraces + additionalTraces + (gpeParsed?.lines ?? [])
        let sortedLines = allLines.sorted { $0.type.priority < $1.type.priority }
        let offsetLines = applyParallelCorridorOffsets(to: sortedLines)

        let mergedWithGPE = mergeGPEAndEOLEStations(gpeParsed?.stations ?? [], into: mergedBase)
        let lookup = loadPlatformCoordinatesLookup()
        let snappedStations = snapStationsToPolylines(mergedWithGPE, lines: offsetLines, platformLookup: lookup)
        return (offsetLines, snappedStations)
    }

    private func loadGrandParisExpressCold() {
        let colorSnapshot = self.lineColorCache
        let hardcoded = self.hardcodedColors
        let currentAll = self.allStations
        let currentUnmerged = self.unmergedStations

        Task.detached(priority: .userInitiated) { [weak self] in
            let gpeResult = Self.parseGPEStationsAndLines(colorResolver: { name, _ in
                if let cached = colorSnapshot[name] { return cached }
                if let hex = hardcoded[name] ?? hardcoded[name.uppercased()] {
                    return Color(hex: hex)
                }
                return .blue
            })

            guard let gpeResult else {
                print("⚠️ point-de-localisation-des-gares-du-grand-paris-express.geojson non trouvé ou illisible dans le bundle")
                await MainActor.run {
                    guard let self else { return }
                    Task {
                        await self.precalculateOverlays(shouldPersistCache: true)
                    }
                }
                return
            }

            let parsedStations = gpeResult.stations
            let newLines = gpeResult.lines
            let updatedAll = Self.mergeGPEAndEOLEStations(parsedStations, into: currentAll)
            let updatedUnmerged = Self.mergeGPEAndEOLEStations(parsedStations, into: currentUnmerged)
            let hubs = updatedAll.filter { $0.isHub }

            await MainActor.run {
                guard let self, self.activeCityLoaded == .paris else { return }
                self.lines.append(contentsOf: newLines)
                for line in newLines {
                    self.lineColorCache[line.name] = line.color
                }
                self.allStations = updatedAll
                self.unmergedStations = updatedUnmerged
                self.visibleStations = updatedAll
                self.majorHubs = hubs
                self.stationsRevision += 1
                self.loadingProgress = 0.95

                print("🚇 [GPE] Chargement de \(parsedStations.count) gares et \(newLines.count) tracés du Grand Paris Express terminés.")

                Task {
                    await self.precalculateOverlays(shouldPersistCache: true)
                }
            }
        }
    }

}

// Extension Couleur Hexadécimale (si pas déjà définie ailleurs)
extension Color {
    nonisolated init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let a: UInt64
        let r: UInt64
        let g: UInt64
        let b: UInt64
        switch hex.count {
        case 3:  // RGB (12-bit)
            (a, r, g, b) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
        case 6:  // RGB (24-bit)
            (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        case 8:  // ARGB (32-bit)
            (a, r, g, b) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
        default:
            (a, r, g, b) = (255, 1, 0, 1)  // Magenta opaque pour débogage (au lieu de transparent)
        }

        self.init(
            .sRGB,
            red: Double(r) / 255,
            green: Double(g) / 255,
            blue: Double(b) / 255,
            opacity: Double(a) / 255
        )
    }

    /// Initialize Color from CSS rgb string like "rgb(165,0,52)"
    nonisolated init(rgbString: String) {
        let cleaned = rgbString
            .replacingOccurrences(of: "rgb(", with: "")
            .replacingOccurrences(of: ")", with: "")
        let components = cleaned.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        if components.count == 3 {
            self.init(
                .sRGB,
                red: components[0] / 255.0,
                green: components[1] / 255.0,
                blue: components[2] / 255.0,
                opacity: 1.0
            )
        } else {
            self.init(.gray)
        }
    }

    /// Convert Color to hex string for caching
    nonisolated func toHex() -> String? {
        guard let components = MapPlatformColor(self).cgColor.components else { return nil }
        let r = components.count > 0 ? components[0] : 0
        let g = components.count > 1 ? components[1] : 0
        let b = components.count > 2 ? components[2] : 0
        let ri = min(255, max(0, Int((r * 255.0).rounded())))
        let gi = min(255, max(0, Int((g * 255.0).rounded())))
        let bi = min(255, max(0, Int((b * 255.0).rounded())))
        return String(format: "%02X%02X%02X", ri, gi, bi)
    }

    /// Convert "rgb(165,0,52)" to hex string "A50034"
    nonisolated static func hexFromRgbString(_ rgbString: String) -> String? {
        let cleaned = rgbString
            .replacingOccurrences(of: "rgb(", with: "")
            .replacingOccurrences(of: ")", with: "")
        let components = cleaned.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard components.count == 3 else { return nil }
        return String(format: "%02X%02X%02X", components[0], components[1], components[2])
    }
}

nonisolated struct ReferentielLignes: Decodable, Sendable {
    nonisolated struct Feature: Decodable, Sendable {
        nonisolated struct Properties: Decodable, Sendable {
            let id_line: String?
            let shortname_line: String?
            let transportmode: String?
            let colourweb_hexa: String?
            let operatorname: String?
        }
        let properties: Properties
    }
    let features: [Feature]
}
