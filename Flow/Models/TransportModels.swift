import Foundation
import SwiftUI

nonisolated enum TransportType: String, CaseIterable, Identifiable, Codable, Sendable {
    case metro = "Métro"
    case tram = "Tramway"
    case rer = "RER"
    case transilien = "Transilien"
    case bus = "Bus"
    case train = "Train"
    case cable = "Câble"

    nonisolated var id: String { self.rawValue }

    nonisolated var accentColor: Color {
        switch self {
        case .metro: return Color.yellow
        case .rer: return Color.red
        case .train, .transilien: return Color.blue
        case .tram: return Color.green
        case .bus: return Color(hex: "008B5E")
        case .cable: return Color.gray
        }
    }

    nonisolated var priority: Int {
        switch self {
        case .metro: return 100
        case .rer: return 90
        case .tram: return 80
        case .transilien, .train: return 70
        case .cable: return 60
        case .bus: return 50
        }
    }

    /// Ordre d'affichage des modes : Tram -> Métro -> RER / Transilien -> Câble -> Bus
    nonisolated var displayOrderRank: Int {
        switch self {
        case .tram: return 0
        case .metro: return 1
        case .rer, .transilien, .train: return 2
        case .cable: return 3
        case .bus: return 4
        }
    }

    static func getAssetName(mode: String?, label: String) -> String {
        guard let mode = mode else { return "" }
        let normalizedMode = mode.lowercased().folding(
            options: .diacriticInsensitive, locale: .current)

        if normalizedMode.contains("metro") || normalizedMode.contains("subway") {
            var fixedLabel = label
            if label == "3B" { fixedLabel = "3bis" } else if label == "7B" { fixedLabel = "7bis" }
            return "metro\(fixedLabel)"
        } else if normalizedMode.contains("rer") {
            let cleanLabel = label.uppercased().replacingOccurrences(of: "RER", with: "")
                .trimmingCharacters(in: .whitespaces)
            return "rer\(cleanLabel)"
        } else if normalizedMode.contains("tram") {
            // Gestion des cas T3a vs 3a et formatage spécifique
            var fixedLabel = label
            if label.uppercased() == "T3A" {
                fixedLabel = "T3a"
            } else if label.uppercased() == "T3B" {
                fixedLabel = "T3b"
            }

            if fixedLabel.lowercased().starts(with: "t") {
                return fixedLabel
            }
            return "T\(fixedLabel)"
        } else if normalizedMode.contains("train") || normalizedMode.contains("transilien")
            || normalizedMode.contains("ter")
        {
            return "transilien\(label)"
        } else if normalizedMode.contains("cable") || normalizedMode.contains("funiculaire")
            || normalizedMode.contains("suspendu")
        {
            // Pour le funiculaire, l'utilisateur a dit "utilise le logo cable"
            // Pour le Cable 1, on utilisera probablement "Cable1" si dispo, ou "Cable"
            // Ici c'est pour l'affichage statique d'un logo mode
            return "Cable"
        } else if normalizedMode.contains("bus") {
            return "bus\(label)"
        }
        return ""
    }
}

nonisolated enum LineStatus: Int, Comparable, Sendable {
    case interrupted = 0  // Rouge: Interruptions exceptionnelles
    case disrupted = 1  // Orange: Perturbations (légers retards)
    case works = 2  // Jaune: Travaux
    case information = 3  // Bleu: Informations diverses
    case normal = 4  // Blanc: Trafic normal

    static func < (lhs: LineStatus, rhs: LineStatus) -> Bool {
        return lhs.rawValue < rhs.rawValue
    }

    var icon: String {
        switch self {
        case .interrupted: return "xmark.octagon.fill"
        case .disrupted: return "exclamationmark.triangle.fill"
        case .works: return "hammer.fill"
        case .information: return "info.circle.fill"
        case .normal: return "checkmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .interrupted: return .red
        case .disrupted: return .orange
        case .works:
            #if canImport(UIKit)
            return Color(uiColor: UIColor { trait in
                trait.userInterfaceStyle == .dark
                    ? UIColor(red: 255/255, green: 214/255, blue: 10/255, alpha: 1)
                    : UIColor(red: 178/255, green: 94/255, blue: 0/255, alpha: 1)
            })
            #else
            return .orange
            #endif
        case .information: return .blue
        case .normal: return .primary  // "Blanc" en dark mode, Noir en light mode. Si l'utilisateur veut vraiment blanc forcé, on mettra .white mais attention au contraste.
        }
    }

    @MainActor
    func color(for colorScheme: ColorScheme) -> Color {
        switch self {
        case .works:
            return FlowTheme.statusWorksColor(for: colorScheme)
        default:
            return self.color
        }
    }

    var description: String {
        switch self {
        case .interrupted: return "Trafic interrompu"
        case .disrupted: return "Trafic perturbé"
        case .works: return "Travaux"
        case .information: return "Information"
        case .normal: return "Trafic normal"
        }
    }

    var badgeColor: Color {
        switch self {
        case .information: return Color(hex: "007AFF")
        case .works: return Color(hex: "FFD60A")
        case .disrupted: return Color(hex: "FF9500")
        case .interrupted: return Color(hex: "FF3B30")
        case .normal: return .clear
        }
    }

    var badgeForegroundColor: Color {
        switch self {
        case .works: return Color(red: 0.12, green: 0.10, blue: 0.02)
        default: return .white
        }
    }

    var badgeSymbol: String {
        switch self {
        case .information: return "info"
        case .works: return "hammer.fill"
        case .disrupted: return "exclamationmark.triangle.fill"
        case .interrupted: return "xmark"
        case .normal: return "checkmark"
        }
    }

    func meshColors(for colorScheme: ColorScheme) -> [Color] {
        let lowAlpha = colorScheme == .dark ? 0.34 : 0.28
        let midAlpha = colorScheme == .dark ? 0.56 : 0.46
        let highAlpha = colorScheme == .dark ? 0.72 : 0.62

        switch self {
        case .information:
            return [
                .clear, Color(hex: "38BDF8").opacity(midAlpha), Color(hex: "60A5FA").opacity(lowAlpha),
                Color(hex: "2563EB").opacity(midAlpha), Color(hex: "007AFF").opacity(highAlpha), Color(hex: "38BDF8").opacity(midAlpha),
                Color(hex: "0EA5E9").opacity(lowAlpha), Color(hex: "3B82F6").opacity(midAlpha), .clear
            ]
        case .works:
            return [
                .clear, Color(hex: "FDE047").opacity(midAlpha), Color(hex: "FEF08A").opacity(lowAlpha),
                Color(hex: "FACC15").opacity(midAlpha), Color(hex: "FFD60A").opacity(highAlpha), Color(hex: "FDE047").opacity(midAlpha),
                Color(hex: "F59E0B").opacity(lowAlpha), Color(hex: "EAB308").opacity(midAlpha), .clear
            ]
        case .disrupted:
            return [
                .clear, Color(hex: "FBBF24").opacity(midAlpha), Color(hex: "FDBA74").opacity(lowAlpha),
                Color(hex: "F97316").opacity(midAlpha), Color(hex: "FF9500").opacity(highAlpha), Color(hex: "FB923C").opacity(midAlpha),
                Color(hex: "EA580C").opacity(lowAlpha), Color(hex: "FF9500").opacity(midAlpha), .clear
            ]
        case .interrupted:
            return [
                .clear, Color(hex: "FB7185").opacity(midAlpha), Color(hex: "FCA5A5").opacity(lowAlpha),
                Color(hex: "EF4444").opacity(midAlpha), Color(hex: "FF3B30").opacity(highAlpha), Color(hex: "F87171").opacity(midAlpha),
                Color(hex: "DC2626").opacity(lowAlpha), Color(hex: "FF3B30").opacity(midAlpha), .clear
            ]
        case .normal:
            return Array(repeating: Color.clear, count: 9)
        }
    }
}

nonisolated struct TransportLine: Identifiable, Sendable {
    let id = UUID()
    let type: TransportType
    let lineId: String  // ex: "1", "A", "T3a"
    var navitiaId: String? = nil // ex: "line:IDFM:C01374"
    var status: LineStatus
    var trafficInfos: [TrafficInfo] = []
    
    // Custom colors (usually for bus lines)
    var colorHex: String? = nil
    var textColorHex: String? = nil
    var isUnderConstruction: Bool = false
    var cityId: FlowCityId = .paris

    var openingDate: String? {
        guard isUnderConstruction else { return nil }
        switch lineId {
        case "15": return "2027 - 2031"
        case "16": return "2028 - 2030"
        case "17": return "2028 - 2030"
        case "18": return "Fin 2026 - 2030"
        default: return nil
        }
    }

    // Computed properties for backward compatibility
    var message: String? { trafficInfos.first?.message }
    var details: String? { trafficInfos.map { $0.message }.joined(separator: "\n\n") }

    // Logique pour récupérer vos assets SVG nommés spécifiquement
    var assetName: String {
        switch type {
        case .metro:
            var fixedId = lineId
            if lineId == "3B" { fixedId = "3bis" } else if lineId == "7B" { fixedId = "7bis" }
            return "metro\(fixedId)"  // ex: metro1, metro3bis
        case .tram:
            var fixedId = lineId
            if fixedId.uppercased() == "T3A" {
                fixedId = "T3a"
            } else if fixedId.uppercased() == "T3B" {
                fixedId = "T3b"
            }

            if fixedId.lowercased().starts(with: "t") {
                return fixedId
            }
            return "T\(fixedId)"  // ex: T1, T3a
        case .rer:
            return "rer\(lineId)"  // ex: rerA
        case .transilien:
            return "transilien\(lineId)"  // ex: transilienL
        case .bus:
            return "bus\(lineId)"  // Fallback ou nommage à définir
        case .train:
            return "transilien\(lineId)"  // On utilise les assets Transilien pour les trains
        case .cable:
            // L'utilisateur a demandé "Cable" pour le funiculaire et "Cable 1" pour le C1
            if lineId.contains("1") {
                return "Cable1"
            }
            return "Cable"
        }
    }
}

nonisolated struct TrafficInfo: Identifiable, Sendable {
    let id: String
    let title: String
    let message: String
    let period: TrafficPeriod  // "active" or "future"
    let severity: LineStatus
    let startTime: Date?
    let endTime: Date?
    let impactedStops: [String]?
    let impactedSection: String?
    var summary: String? // Résumé généré par Foundation Models

    /// Libellé lisible de l'heure et date de reprise estimée
    var resumptionDescription: String? {
        guard let endTime else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "fr_FR")
        calendar.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
        let timeStr = DateFormat.shortTime.string(from: endTime)
        if calendar.isDateInToday(endTime) {
            return "Reprise estimée aujourd'hui à \(timeStr)"
        } else if calendar.isDateInTomorrow(endTime) {
            return "Reprise estimée demain à \(timeStr)"
        } else {
            let dateFormatter = DateFormatter()
            dateFormatter.locale = Locale(identifier: "fr_FR")
            dateFormatter.timeZone = calendar.timeZone
            dateFormatter.dateFormat = "d MMM"
            let dateStr = dateFormatter.string(from: endTime)
            return "Reprise estimée le \(dateStr) à \(timeStr)"
        }
    }
}

nonisolated enum TrafficPeriod: Sendable {
    case active
    case future
    case past
}

// MARK: - Navitia API Models (Restored)

struct LineReportResponse: Codable {
    let disruptions: [Disruption]?
    let pagination: Pagination?
    let links: [Link]?

    struct Pagination: Codable {
        let start_page: Int?
        let items_on_page: Int?
        let items_per_page: Int?
        let total_result: Int?
    }

    struct Link: Codable {
        let href: String
        let rel: String?
        let type: String?
        let templated: Bool?
    }
}

nonisolated struct Disruption: Codable, Identifiable, Sendable {
    let id: String
    let status: String?
    let cause: String?
    let category: String?
    let severity: Severity?
    let messages: [DisruptionMessage]?
    let applicationPeriods: [ApplicationPeriod]?
    let impactedObjects: [ImpactedObject]?
    let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case id
        case status
        case cause
        case category
        case severity
        case messages
        case applicationPeriods = "application_periods"
        case impactedObjects = "impacted_objects"
        case updatedAt = "updated_at"
    }

    nonisolated struct Severity: Codable, Sendable {
        let color: String?
        let priority: Int?
        let name: String?
        let effect: String?
    }
}

nonisolated struct DisruptionMessage: Codable, Sendable {
    let text: String?
    let channel: Channel?

    nonisolated struct Channel: Codable, Sendable {
        let name: String?
        let content_type: String?
    }
}

nonisolated struct ApplicationPeriod: Codable, Sendable {
    let begin: String
    let end: String
}

nonisolated struct ImpactedObject: Codable, Sendable {
    let ptObject: PtObject?
    let impactedStops: [ImpactedStop]?
    let impactedSection: ImpactedSection?

    enum CodingKeys: String, CodingKey {
        case ptObject = "pt_object"
        case impactedStops = "impacted_stops"
        case impactedSection = "impacted_section"
    }
}

nonisolated struct PtObject: Codable, Sendable {
    let id: String?
    let name: String?
    let line: NavitiaLine?  // Renamed to avoid conflict with TransportLine

    // Helper struct for nested Line object in Navitia response
    nonisolated struct NavitiaLine: Codable, Sendable {
        let id: String?
        let code: String?
        let name: String?
        let commercialMode: CommercialMode?
        let color: String?
        let textColor: String?

        enum CodingKeys: String, CodingKey {
            case id
            case code
            case name
            case commercialMode = "commercial_mode"
            case color
            case textColor = "text_color"
        }
    }

    nonisolated struct CommercialMode: Codable, Sendable {
        let id: String?
        let name: String?  // "Metro", "RER", etc.
    }
}

nonisolated struct ImpactedStop: Codable, Sendable {
    let stopPoint: StopPointInfo?
    let cause: String?

    enum CodingKeys: String, CodingKey {
        case stopPoint = "stop_point"
        case cause
    }

    nonisolated struct StopPointInfo: Codable, Sendable {
        let id: String?
        let name: String?
    }
}

nonisolated struct ImpactedSection: Codable, Sendable {
    let from: SectionPoint?
    let to: SectionPoint?

    nonisolated struct SectionPoint: Codable, Sendable {
        let name: String?
        let id: String?
    }
}

// MARK: - Line Route Models

struct LineStation: Identifiable, Codable {
    let id: String
    let name: String
    let order: Int
    let commercialModes: [String] // "Metro", "RER", etc. para les transfers
}

struct RouteScheduleResponse: Codable {
    let route_schedules: [RouteSchedule]?
    
    struct RouteSchedule: Codable {
        let table: Table?
    }
    
    struct Table: Codable {
        let rows: [Row]?
    }
    
    struct Row: Codable {
        let stop_point: StopPointInfo?
    }
    
    struct StopPointInfo: Codable {
        let id: String
        let name: String
        let commercial_modes: [CommercialMode]?
    }
    
    nonisolated struct CommercialMode: Codable, Sendable {
        let id: String
        let name: String
    }
}
