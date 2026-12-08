import SwiftUI
import CoreText

enum LiveActivityFontStyle: String, CaseIterable {
    case system = "system"
    case idfVoyageur = "idfVoyageur"
    case grandParis = "grandParis"

    static let appGroupSuite = "group.AntoineBleuze.Flow"
    static let defaultsKey = "liveActivityFontStyle"

    static var current: LiveActivityFontStyle {
        let raw = UserDefaults(suiteName: appGroupSuite)?.string(forKey: defaultsKey)
        return raw.flatMap(LiveActivityFontStyle.init(rawValue:)) ?? .system
    }
}

enum LiveActivityFont {
    private static let registerOnce: Void = {
        let fontNames = [
            "IDFVoyageur-Regular",
            "IDFVoyageur-Medium",
            "IDFVoyageur-Bold",
            "GrandParis-Regular",
            "GrandParis-Medium",
            "GrandParis-Bold"
        ]
        for name in fontNames {
            if let url = Bundle.main.url(forResource: name, withExtension: "otf")
                ?? Bundle.main.url(forResource: name, withExtension: "otf", subdirectory: "Fonts") {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }
    }()

    static func font(size: CGFloat, weight: Font.Weight = .regular, style: String? = nil) -> Font {
        _ = registerOnce
        let resolvedStyle = style.flatMap(LiveActivityFontStyle.init(rawValue:)) ?? LiveActivityFontStyle.current
        switch resolvedStyle {
        case .system:
            return .system(size: size, weight: weight)
        case .idfVoyageur:
            let name: String
            switch weight {
            case .bold, .semibold, .heavy, .black:
                name = "IDFVoyageur-Bold"
            case .medium:
                name = "IDFVoyageur-Medium"
            default:
                name = "IDFVoyageur-Regular"
            }
            return .custom(name, size: size)
        case .grandParis:
            let name: String
            switch weight {
            case .bold, .semibold, .heavy, .black:
                name = "GrandParis-Bold"
            case .medium:
                name = "GrandParis-Med"
            default:
                name = "GrandParis-Reg"
            }
            return .custom(name, size: size)
        }
    }
}
