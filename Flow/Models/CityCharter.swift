import Foundation
import SwiftUI

nonisolated enum CityCharterBadgeShape: Sendable {
    case circle
    case roundedSquare(cornerRatio: CGFloat)
    case capsule
    case tramStripes
    case batobus
}

nonisolated struct CityCharterResolvedColors: Sendable {
    let bg: Color
    let text: Color
    let bgHex: String
    let textHex: String
}

/// Référentiel centralisé des chartes graphiques, couleurs et assets SVG strictement isolés par ville.
nonisolated enum CityCharter {
    private struct RegionalPaletteEntry {
        let bgHex: String
        let textHex: String
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var regionalPalettes: [FlowCityId: [String: RegionalPaletteEntry]] = [:]

    private static let nationalBrands: Set<String> = [
        "TGV", "TGV INOUI", "INOUI", "OUIGO", "TER", "IC", "INTERCITES", "INTERCITÉS", "LYRIA", "TGV LYRIA", "TER/TGV"
    ]

    private static let parisOfficialColors: [String: (bg: String, text: String)] = [
        "1": ("FFCE00", "25303B"), "2": ("0064B0", "FFFFFF"), "3": ("9F9825", "FFFFFF"),
        "3bis": ("98D4E2", "25303B"), "3BIS": ("98D4E2", "25303B"), "4": ("C04191", "FFFFFF"),
        "5": ("F28E42", "25303B"), "6": ("83C491", "25303B"), "7": ("F3A4BA", "25303B"),
        "7bis": ("83C491", "25303B"), "7BIS": ("83C491", "25303B"), "8": ("CEADD2", "25303B"),
        "9": ("D5C900", "25303B"), "10": ("E3B32A", "25303B"), "11": ("8D5E2A", "FFFFFF"),
        "12": ("00814F", "FFFFFF"), "13": ("98D4E2", "25303B"), "14": ("662483", "FFFFFF"),
        "15": ("B90845", "FFFFFF"), "16": ("F3A4BA", "25303B"), "17": ("D5C900", "25303B"),
        "18": ("00A88F", "FFFFFF"),
        "A": ("E3051C", "FFFFFF"), "B": ("5291CE", "FFFFFF"), "C": ("FFCE00", "25303B"),
        "D": ("00814F", "FFFFFF"), "E": ("C04191", "FFFFFF"),
        "H": ("8D5E2A", "FFFFFF"), "J": ("D5C900", "25303B"), "K": ("9F9825", "FFFFFF"),
        "L": ("CEADD2", "25303B"), "N": ("00A88F", "FFFFFF"), "P": ("F28E42", "25303B"),
        "R": ("F3A4BA", "25303B"), "U": ("B90845", "FFFFFF"), "V": ("9F9825", "FFFFFF"),
        "T1": ("0064B0", "FFFFFF"), "T2": ("C04191", "FFFFFF"), "T3A": ("F28E42", "25303B"),
        "T3B": ("00814F", "FFFFFF"), "T4": ("E3B32A", "25303B"), "T5": ("662483", "FFFFFF"),
        "T6": ("E3051C", "FFFFFF"), "T7": ("8D5E2A", "FFFFFF"), "T8": ("9F9825", "FFFFFF"),
        "T9": ("5291CE", "FFFFFF"), "T10": ("9F9825", "FFFFFF"), "T11": ("F28E42", "25303B"),
        "T12": ("B90845", "FFFFFF"), "T13": ("8D5E2A", "FFFFFF"), "T14": ("00A88F", "FFFFFF"),
        "C1": ("5291CE", "FFFFFF"), "CABLE1": ("5291CE", "FFFFFF")
    ]

    static func cleanLineCode(_ raw: String) -> String {
        var clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = ["MÉTRO ", "METRO ", "RER ", "TRAMWAY ", "TRAM ", "TRANSILIEN ", "TRAIN ", "BUS ", "LIGNE "]
        for prefix in prefixes {
            if clean.uppercased().hasPrefix(prefix) {
                clean = String(clean.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        return clean
    }

    static func isNationalRailBrand(_ lineId: String) -> Bool {
        let upper = cleanLineCode(lineId).uppercased()
        return nationalBrands.contains(upper) || upper.hasPrefix("TER ")
    }

    private static func regionalPalette(for city: FlowCityId) -> [String: RegionalPaletteEntry] {
        guard city != .paris else { return [:] }
        lock.lock()
        if let existing = regionalPalettes[city] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        var built: [String: RegionalPaletteEntry] = [:]
        if let payload = RegionalTransitService.shared.loadPayload(for: city) {
            for line in payload.lines {
                let type = RegionalTransitService.mapMode(line.mode)
                let bgHex = line.colorHex.replacingOccurrences(of: "#", with: "").uppercased()
                let textHex = (line.textColorHex?.replacingOccurrences(of: "#", with: "").uppercased())
                    ?? defaultContrastHex(forHex: bgHex)
                let entry = RegionalPaletteEntry(bgHex: bgHex, textHex: textHex)
                let upper = line.code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                built["\(type.rawValue):\(upper)"] = entry
                if built[upper] == nil {
                    built[upper] = entry
                }
            }
        }

        lock.lock()
        if let existing = regionalPalettes[city] {
            lock.unlock()
            return existing
        }
        regionalPalettes[city] = built
        lock.unlock()
        return built
    }

    static func defaultContrastHex(forHex hex: String) -> String {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return "FFFFFF" }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        let luminance = (r * 299.0 + g * 587.0 + b * 114.0) / 1000.0
        return luminance > 0.68 ? "1A1D21" : "FFFFFF"
    }

    // MARK: - Résolution des SVG par ville

    static func parisSVGAssetName(lineId: String, type: TransportType) -> String? {
        guard !isNationalRailBrand(lineId) else { return nil }
        let clean = cleanLineCode(lineId)
        let upper = clean.uppercased()
        var candidates: [String] = []

        switch type {
        case .metro:
            var m = clean.lowercased()
            if m.hasPrefix("m"), m.count > 1 { m = String(m.dropFirst()) }
            if m == "3b" { m = "3bis" }
            if m == "7b" { m = "7bis" }
            candidates.append("metro\(m)")
        case .rer:
            candidates.append("rer\(upper)")
        case .tram:
            var num = upper
            if num.hasPrefix("T"), num.count > 1 { num = String(num.dropFirst()) }
            if num == "3A" { num = "3a" }
            else if num == "3B" { num = "3b" }
            candidates.append("T\(num)")
        case .transilien, .train:
            candidates.append("transilien\(upper)")
        case .cable:
            candidates.append(upper.contains("1") ? "Cable1" : "Cable")
        case .bus:
            return nil
        }

        for candidate in candidates where AssetPresenceCache.exists(candidate) {
            return candidate
        }
        return nil
    }

    static func lyonFullSVGAssetName(lineId: String) -> String? {
        guard !isNationalRailBrand(lineId) else { return nil }
        let upper = cleanLineCode(lineId).uppercased()
        let name = "tcl_full_\(upper)"
        return AssetPresenceCache.exists(name) ? name : nil
    }

    static func lyonSquareSVGAssetName(lineId: String) -> String? {
        guard !isNationalRailBrand(lineId) else { return nil }
        let upper = cleanLineCode(lineId).uppercased()
        let name = "tcl_sq_\(upper)"
        return AssetPresenceCache.exists(name) ? name : nil
    }

    static func nantesSVGAssetName(lineId: String) -> String? {
        guard !isNationalRailBrand(lineId) else { return nil }
        let clean = cleanLineCode(lineId)
        let name = "naolib_\(clean)"
        return AssetPresenceCache.exists(name) ? name : nil
    }

    static func resolvedSVGAssetName(
        lineId: String,
        type: TransportType,
        city: FlowCityId,
        preferSquare: Bool = true
    ) -> String? {
        switch city {
        case .paris:
            return parisSVGAssetName(lineId: lineId, type: type)
        case .lyon:
            if preferSquare, let sq = lyonSquareSVGAssetName(lineId: lineId) {
                return sq
            }
            if !preferSquare, let full = lyonFullSVGAssetName(lineId: lineId) {
                return full
            }
            return nil
        case .nantes:
            return nantesSVGAssetName(lineId: lineId)
        default:
            return nil
        }
    }

    // MARK: - Résolution stricte des couleurs par ville

    static func resolveColors(
        name: String,
        type: TransportType,
        city: FlowCityId,
        lineIdHint: String? = nil
    ) -> CityCharterResolvedColors {
        let upperTrimmed = cleanLineCode(name).uppercased()

        if upperTrimmed == "TGV" || upperTrimmed == "TGV INOUI" || upperTrimmed == "INOUI" {
            return CityCharterResolvedColors(bg: Color(hex: "930C38"), text: .white, bgHex: "930C38", textHex: "FFFFFF")
        }
        if upperTrimmed == "OUIGO" {
            return CityCharterResolvedColors(bg: Color(hex: "E60075"), text: .white, bgHex: "E60075", textHex: "FFFFFF")
        }
        if upperTrimmed == "TER" || upperTrimmed.hasPrefix("TER ") || upperTrimmed == "TER/TGV" {
            return CityCharterResolvedColors(bg: Color(hex: "004494"), text: .white, bgHex: "004494", textHex: "FFFFFF")
        }
        if upperTrimmed == "IC" || upperTrimmed == "INTERCITES" || upperTrimmed == "INTERCITÉS" {
            return CityCharterResolvedColors(bg: Color(hex: "82BE00"), text: .white, bgHex: "82BE00", textHex: "FFFFFF")
        }
        if upperTrimmed == "LYRIA" || upperTrimmed == "TGV LYRIA" {
            return CityCharterResolvedColors(bg: Color(hex: "D11D47"), text: .white, bgHex: "D11D47", textHex: "FFFFFF")
        }

        if city != .paris {
            let palette = regionalPalette(for: city)
            let strippedTram = (type == .tram && upperTrimmed.hasPrefix("T") && upperTrimmed.count > 1)
                ? String(upperTrimmed.dropFirst())
                : upperTrimmed
            let entry = palette["\(type.rawValue):\(upperTrimmed)"]
                ?? palette[upperTrimmed]
                ?? palette["\(type.rawValue):\(strippedTram)"]
                ?? palette[strippedTram]
            if let entry {
                return CityCharterResolvedColors(
                    bg: Color(hex: entry.bgHex),
                    text: Color(hex: entry.textHex),
                    bgHex: entry.bgHex,
                    textHex: entry.textHex
                )
            }
            let fallbackColor = type.accentColor
            let fallbackHex = fallbackColor.toHex() ?? "007AFF"
            let contrast = defaultContrastHex(forHex: fallbackHex)
            return CityCharterResolvedColors(
                bg: fallbackColor,
                text: Color(hex: contrast),
                bgHex: fallbackHex,
                textHex: contrast
            )
        }

        // Paris / IDFM uniquement
        if type == .bus {
            if let busHex = MapDataService.shared.busColorHex(forName: name, lineIdHint: lineIdHint) {
                let contrast = defaultContrastHex(forHex: busHex)
                return CityCharterResolvedColors(
                    bg: Color(hex: busHex),
                    text: Color(hex: contrast),
                    bgHex: busHex,
                    textHex: contrast
                )
            }
            if upperTrimmed.hasPrefix("N") {
                return CityCharterResolvedColors(bg: Color(hex: "0A1C3F"), text: .white, bgHex: "0A1C3F", textHex: "FFFFFF")
            }
            if Thread.isMainThread,
               let cachedColor = MainActor.assumeIsolated({ MapDataService.shared.lineColorCache[name] }) {
                let hex = cachedColor.toHex() ?? "008B5E"
                let contrast = defaultContrastHex(forHex: hex)
                return CityCharterResolvedColors(bg: cachedColor, text: Color(hex: contrast), bgHex: hex, textHex: contrast)
            }
            return CityCharterResolvedColors(bg: Color(hex: "008B5E"), text: .white, bgHex: "008B5E", textHex: "FFFFFF")
        }

        var s = upperTrimmed
        if type == .metro {
            if s.hasPrefix("M"), s.count > 1 { s = String(s.dropFirst()) }
            if s == "3B" { s = "3BIS" }
            if s == "7B" { s = "7BIS" }
        } else if type == .tram {
            if s.hasPrefix("T"), s.count > 1 { s = String(s.dropFirst()) }
        }
        let searchKey = (type == .tram) ? "T\(s)" : s
        if let pair = parisOfficialColors[searchKey] ?? (type == .tram ? nil : parisOfficialColors[s]) {
            return CityCharterResolvedColors(
                bg: Color(hex: pair.bg),
                text: Color(hex: pair.text),
                bgHex: pair.bg,
                textHex: pair.text
            )
        }

        if Thread.isMainThread,
           let cachedColor = MainActor.assumeIsolated({ MapDataService.shared.lineColorCache[name] }) {
            let hex = cachedColor.toHex() ?? "007AFF"
            let contrast = defaultContrastHex(forHex: hex)
            return CityCharterResolvedColors(bg: cachedColor, text: Color(hex: contrast), bgHex: hex, textHex: contrast)
        }

        let accent = type.accentColor
        let accentHex = accent.toHex() ?? "007AFF"
        let contrast = defaultContrastHex(forHex: accentHex)
        return CityCharterResolvedColors(bg: accent, text: Color(hex: contrast), bgHex: accentHex, textHex: contrast)
    }

    // MARK: - Forme et libellé selon la charte graphique de la ville

    static func displayLabel(lineId: String, type: TransportType, city: FlowCityId) -> String {
        let clean = cleanLineCode(lineId)
        switch city {
        case .paris:
            if type == .tram {
                var num = clean
                if num.uppercased().hasPrefix("T") {
                    num = String(num.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if num.uppercased() == "3A" { num = "3a" }
                else if num.uppercased() == "3B" { num = "3b" }
                return "T\(num)"
            }
            return clean
        case .rennes:
            if type == .metro {
                return clean.lowercased() // Charte STAR officielle : "a", "b" en minuscule
            }
            return clean
        case .montpellier:
            if type == .tram {
                return clean.uppercased().hasPrefix("T") ? clean.uppercased() : "T\(clean)"
            }
            return clean
        default:
            return clean
        }
    }

    static func badgeShape(lineId: String, type: TransportType, city: FlowCityId) -> CityCharterBadgeShape {
        let upper = cleanLineCode(lineId).uppercased()
        if isNationalRailBrand(lineId) {
            return .roundedSquare(cornerRatio: 0.225)
        }

        switch city {
        case .paris:
            switch type {
            case .metro: return .circle
            case .rer, .transilien, .train: return .roundedSquare(cornerRatio: 0.225)
            case .tram: return .tramStripes
            case .bus, .cable: return .roundedSquare(cornerRatio: 0.20)
            }
        case .lyon:
            switch type {
            case .metro, .cable: return .roundedSquare(cornerRatio: 0.16)
            case .tram: return .roundedSquare(cornerRatio: 0.16)
            case .bus: return .capsule
            default: return .roundedSquare(cornerRatio: 0.20)
            }
        case .marseille:
            switch type {
            case .metro: return .circle
            case .tram: return .capsule
            default: return .roundedSquare(cornerRatio: 0.20)
            }
        case .bordeaux:
            switch type {
            case .tram: return .circle
            default: return .roundedSquare(cornerRatio: 0.22)
            }
        case .toulouse:
            switch type {
            case .metro, .cable: return .roundedSquare(cornerRatio: 0.22)
            case .tram: return .capsule
            default: return .roundedSquare(cornerRatio: 0.24)
            }
        case .lille:
            switch type {
            case .metro: return .circle
            case .tram: return .capsule
            default: return .roundedSquare(cornerRatio: 0.22)
            }
        case .nantes:
            switch type {
            case .tram: return .roundedSquare(cornerRatio: 0.22)
            default: return .capsule
            }
        case .strasbourg, .nice:
            switch type {
            case .tram: return .circle
            default: return .capsule
            }
        case .rennes:
            switch type {
            case .metro: return .circle
            default: return .roundedSquare(cornerRatio: 0.22)
            }
        case .montpellier:
            return .roundedSquare(cornerRatio: 0.22)
        case .toulon:
            if upper == "8M" || upper == "18M" || upper == "28M" {
                return .batobus
            }
            return .roundedSquare(cornerRatio: 0.22)
        }
    }

    static func usesIDFVoyageurFont(type: TransportType, city: FlowCityId) -> Bool {
        city == .paris && type == .bus
    }

    static func isBatobusLine(_ lineId: String, city: FlowCityId) -> Bool {
        guard city == .toulon else { return false }
        let upper = cleanLineCode(lineId).uppercased()
        return upper == "8M" || upper == "18M" || upper == "28M"
    }
}
