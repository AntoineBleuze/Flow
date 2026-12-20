import CoreLocation
import Foundation
import MapKit
import SwiftUI

/// Villes et réseaux métropolitains supportés par Flow en France.
nonisolated enum FlowCityId: String, CaseIterable, Identifiable, Codable, Sendable {
    case paris
    case lyon
    case marseille
    case bordeaux
    case toulouse
    case lille
    case nantes
    case strasbourg
    case rennes
    case montpellier
    case nice
    case toulon

    nonisolated var id: String { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .paris: return "Paris & Île-de-France"
        case .lyon: return "Lyon"
        case .marseille: return "Marseille"
        case .bordeaux: return "Bordeaux"
        case .toulouse: return "Toulouse"
        case .lille: return "Lille"
        case .nantes: return "Nantes"
        case .strasbourg: return "Strasbourg"
        case .rennes: return "Rennes"
        case .montpellier: return "Montpellier"
        case .nice: return "Nice"
        case .toulon: return "Toulon"
        }
    }

    nonisolated var shortName: String {
        switch self {
        case .paris: return "Paris"
        default: return displayName
        }
    }

    nonisolated var networkName: String {
        switch self {
        case .paris: return "IDFM • RATP / SNCF"
        case .lyon: return "TCL • SYTRAL"
        case .marseille: return "RTM • La Métropole"
        case .bordeaux: return "TBM"
        case .toulouse: return "Tisséo"
        case .lille: return "ilévia"
        case .nantes: return "Naolib (TAN)"
        case .strasbourg: return "CTS"
        case .rennes: return "STAR"
        case .montpellier: return "TaM"
        case .nice: return "Lignes d'Azur"
        case .toulon: return "Réseau Mistral • TPM"
        }
    }

    nonisolated var shortNetworkBadge: String {
        switch self {
        case .paris: return "IDFM"
        case .lyon: return "TCL"
        case .marseille: return "RTM"
        case .bordeaux: return "TBM"
        case .toulouse: return "Tisséo"
        case .lille: return "ilévia"
        case .nantes: return "Naolib"
        case .strasbourg: return "CTS"
        case .rennes: return "STAR"
        case .montpellier: return "TaM"
        case .nice: return "LdA"
        case .toulon: return "Mistral"
        }
    }

    nonisolated var modesSummary: String {
        switch self {
        case .paris: return "Métro • RER • Tram • Transilien • TER • TGV"
        case .lyon: return "Métro • Tram • Funiculaire • Chronobus • TER • TGV"
        case .marseille: return "Métro • Tram • TER • TGV"
        case .bordeaux: return "Tram • Bus Express • TER • TGV"
        case .toulouse: return "Métro • Tram • Téléo • Linéo • TER • TGV"
        case .lille: return "Métro • Tram • Lianes • TER • TGV"
        case .nantes: return "Tram • Busway • TER • TGV"
        case .strasbourg: return "Tram • BHNS • TER • TGV"
        case .rennes: return "Métro • Chronostar • TER • TGV"
        case .montpellier: return "Tram • TER • TGV"
        case .nice: return "Tram • TER • TGV"
        case .toulon: return "Bus • Batobus • TER • TGV"
        }
    }

    nonisolated var defaultCenter: CLLocationCoordinate2D {
        switch self {
        case .paris: return CLLocationCoordinate2D(latitude: 48.8566, longitude: 2.3522)
        case .lyon: return CLLocationCoordinate2D(latitude: 45.7640, longitude: 4.8357)
        case .marseille: return CLLocationCoordinate2D(latitude: 43.2965, longitude: 5.3698)
        case .bordeaux: return CLLocationCoordinate2D(latitude: 44.8378, longitude: -0.5792)
        case .toulouse: return CLLocationCoordinate2D(latitude: 43.6047, longitude: 1.4442)
        case .lille: return CLLocationCoordinate2D(latitude: 50.6292, longitude: 3.0573)
        case .nantes: return CLLocationCoordinate2D(latitude: 47.2184, longitude: -1.5536)
        case .strasbourg: return CLLocationCoordinate2D(latitude: 48.5734, longitude: 7.7521)
        case .rennes: return CLLocationCoordinate2D(latitude: 48.1173, longitude: -1.6778)
        case .montpellier: return CLLocationCoordinate2D(latitude: 43.6108, longitude: 3.8767)
        case .nice: return CLLocationCoordinate2D(latitude: 43.7102, longitude: 7.2620)
        case .toulon: return CLLocationCoordinate2D(latitude: 43.1242, longitude: 5.9280)
        }
    }

    nonisolated var defaultRegion: MKCoordinateRegion {
        MKCoordinateRegion(
            center: defaultCenter,
            span: MKCoordinateSpan(latitudeDelta: 0.08, longitudeDelta: 0.08)
        )
    }

    nonisolated var detectionRadiusKm: Double {
        switch self {
        case .paris: return 55.0
        case .lyon, .marseille, .bordeaux, .toulouse, .lille: return 32.0
        case .nantes, .strasbourg, .rennes, .montpellier, .nice, .toulon: return 26.0
        }
    }

    nonisolated var accentHex: String {
        switch self {
        case .paris: return "0055C8"
        case .lyon: return "E30613"
        case .marseille: return "0070B8"
        case .bordeaux: return "005CA9"
        case .toulouse: return "E2001A"
        case .lille: return "E60028"
        case .nantes: return "00A651"
        case .strasbourg: return "0095D9"
        case .rennes: return "E2001A"
        case .montpellier: return "F08100"
        case .nice: return "007BC0"
        case .toulon: return "0071B9"
        }
    }

    var accentColor: Color {
        Color(hex: accentHex)
    }

    nonisolated var resourceFileName: String? {
        switch self {
        case .paris: return nil
        default: return "city_\(rawValue)"
        }
    }

    nonisolated static func detectNearest(to coordinate: CLLocationCoordinate2D, extraMarginKm: Double = 0.0) -> FlowCityId? {
        let userLoc = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        var bestCity: FlowCityId?
        var bestDistanceKm = Double.greatestFiniteMagnitude

        for city in FlowCityId.allCases {
            let centerLoc = CLLocation(latitude: city.defaultCenter.latitude, longitude: city.defaultCenter.longitude)
            let distanceKm = userLoc.distance(from: centerLoc) / 1000.0
            if distanceKm <= (city.detectionRadiusKm + extraMarginKm) && distanceKm < bestDistanceKm {
                bestDistanceKm = distanceKm
                bestCity = city
            }
        }
        return bestCity
    }
}

/// Identifiant canonique d'une ligne strictement cloisonné par ville et par mode.
nonisolated struct ScopedLineID: Hashable, Codable, Sendable, CustomStringConvertible {
    let cityId: FlowCityId
    let type: TransportType
    let rawLineId: String

    nonisolated var description: String {
        "\(cityId.rawValue):\(type.rawValue):\(rawLineId.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())"
    }

    nonisolated static func make(cityId: FlowCityId, type: TransportType, lineId: String) -> String {
        ScopedLineID(cityId: cityId, type: type, rawLineId: lineId).description
    }

    nonisolated static func make(cityId: FlowCityId, key: String) -> String {
        "\(cityId.rawValue):\(key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())"
    }
}

nonisolated struct CityNetworkPayload: Codable, Sendable {
    let cityId: String
    let name: String
    let networkName: String
    let center: CityCenterDTO
    let lines: [CityLineDTO]
    let stations: [CityStationDTO]
}

nonisolated struct CityCenterDTO: Codable, Equatable, Sendable {
    let lat: Double
    let lon: Double
}

nonisolated struct CityLineDTO: Codable, Sendable {
    let id: String
    let code: String
    let name: String
    let mode: String
    let colorHex: String
    let textColorHex: String?
    let polylines: [[[Double]]]
}

nonisolated struct CityStationDTO: Codable, Sendable {
    let id: String
    let name: String
    let lat: Double
    let lon: Double
    let uicCode: String?
    let stopIds: [String]
    let lines: [CityStationLineRefDTO]
}

nonisolated struct CityStationLineRefDTO: Codable, Sendable {
    let code: String
    let mode: String
}

nonisolated struct SNCFStationsRegistryPayload: Codable, Sendable {
    let stations: [SNCFStationInfo]
}

nonisolated struct SNCFRailLineDTO: Codable, Sendable {
    let code: String
    let name: String
    let isLGV: Bool
    let colorHex: String
    let bbox: [Double]
    let polylines: [[[Double]]]
}

nonisolated struct SNCFRailLinesPayload: Codable, Sendable {
    let lines: [SNCFRailLineDTO]
}

nonisolated struct SNCFStationInfo: Codable, Identifiable, Sendable, Equatable {
    var id: String { uicCode }
    let uicCode: String
    let name: String
    let cityId: String?
    let lat: Double
    let lon: Double
    let services: [String]?
    let aliases: [String]?

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }
}

nonisolated struct StationPlatformsRegistryPayload: Codable, Sendable {
    let stations: [StationPlatformsRecord]
}

nonisolated struct StationPlatformsRecord: Codable, Sendable {
    let uicCode: String
    let name: String
    let lat: Double
    let lon: Double
    let platforms: [StationPlatformGeometry]
}

nonisolated struct StationPlatformGeometry: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let label: String
    let refs: [String]
    let level: String?
    let isPolygon: Bool?
    let center: CityCenterDTO
    let coordinates: [[Double]]

    var centerCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: center.lat, longitude: center.lon)
    }

    var clCoordinates: [CLLocationCoordinate2D] {
        coordinates.compactMap { pair in
            guard pair.count >= 2 else { return nil }
            return CLLocationCoordinate2D(latitude: pair[1], longitude: pair[0])
        }
    }
}

nonisolated struct HighlightedStationPlatform: Equatable, Sendable {
    let stationName: String
    let uicCode: String
    let stationCoordinate: CLLocationCoordinate2D
    let selectedTrackRef: String?
    let platforms: [StationPlatformGeometry]

    static func == (lhs: HighlightedStationPlatform, rhs: HighlightedStationPlatform) -> Bool {
        lhs.uicCode == rhs.uicCode
            && lhs.selectedTrackRef == rhs.selectedTrackRef
            && lhs.platforms.count == rhs.platforms.count
    }
}
