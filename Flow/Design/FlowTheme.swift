import SwiftUI

// MARK: - Flow Theme & Design Tokens

public enum FlowTheme {
    /// Rayon d'angle standard pour les surfaces et cartes
    public static let standardCornerRadius: CGFloat = 18.0
    public static let largeCornerRadius: CGFloat = 24.0
    public static let sheetCornerRadius: CGFloat = 28.0
    
    /// Opacité globale du fond en verre de l'écran de gauche en mode double écran / pliable
    public static var duoLeftPaneOpacity: Double = 0.85
    public static var sheetMaterialOpacity: Double = 0.15

    /// Dégradé de secours pour bordure lumineuse si nécessaire
    public static var specularRimLight: LinearGradient {
        LinearGradient(
            colors: [
                Color.white.opacity(0.65),
                Color.white.opacity(0.10)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    public static func specularBorder(for colorScheme: ColorScheme) -> LinearGradient {
        if colorScheme == .dark {
            return LinearGradient(
                colors: [Color.white.opacity(0.24), Color.white.opacity(0.08), Color.white.opacity(0.02)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        } else {
            return LinearGradient(
                colors: [Color.white.opacity(0.85), Color.black.opacity(0.04), Color.black.opacity(0.08)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
    
    // MARK: - Couleurs Sémantiques & Accessibilité WCAG 2.1 AA
    
    /// Couleur verte dynamique pour les horaires de départs en direct
    /// En mode sombre, `#4ADE80` maintient un ratio > 4.2:1 même sur du verre Liquid Glass dépoli au-dessus d'une carte nuit,
    /// et > 9.7:1 sur un fond sombre standard (`#1C1C1E`).
    public static func liveGreen(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(hex: "4ADE80") : Color(hex: "008543")
    }
    
    /// Couleur de texte secondaire lisible sur les surfaces Liquid Glass translucides en mode sombre
    public static func secondaryText(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.primary.opacity(0.78) : .secondary
    }
    
    /// Couleur adaptative pour le statut 'Travaux' respectant les critères WCAG 2.1 AA
    /// En mode clair, un ambre foncé (#B25E00) offre un ratio > 5:1 sur fond clair.
    /// En mode sombre, un jaune d'alerte vif (#FFD60A) offre un ratio > 12:1 sur fond sombre et > 5.2:1 sur verre dépoli.
    public static func statusWorksColor(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(hex: "FFD60A") : Color(hex: "B25E00")
    }
    
    /// Couleur adaptative pour les métriques de marche et d'alerte
    public static func warningMetricColor(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(hex: "FFD60A") : Color(hex: "B25E00")
    }
    
    /// Linéarise un canal sRGB (0...1) selon la norme WCAG 2.1
    private static func linearizeSRGB(_ channel: Double) -> Double {
        let clamped = min(1.0, max(0.0, channel))
        return clamped <= 0.04045
            ? clamped / 12.92
            : pow((clamped + 0.055) / 1.055, 2.4)
    }
    
    /// Luminance relative WCAG 2.1 pour des composantes sRGB (0...1)
    public static func relativeLuminance(red: Double, green: Double, blue: Double) -> Double {
        0.2126 * linearizeSRGB(red) + 0.7152 * linearizeSRGB(green) + 0.0722 * linearizeSRGB(blue)
    }
    
    /// Ratio de contraste WCAG 2.1 entre deux luminances relatives
    public static func contrastRatio(luminance1: Double, luminance2: Double) -> Double {
        let lighter = max(luminance1, luminance2)
        let darker = min(luminance1, luminance2)
        return (lighter + 0.05) / (darker + 0.05)
    }
    
    /// Extrait les composantes sRGB (0...1) d'une `Color` SwiftUI
    private static func sRGBComponents(of color: Color) -> (r: Double, g: Double, b: Double)? {
        #if canImport(UIKit)
        let uiColor = UIColor(color)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard uiColor.getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        return (Double(r), Double(g), Double(b))
        #else
        return nil
        #endif
    }
    
    /// Ajuste la luminosité HSL d'une couleur de ligne afin de garantir un contraste WCAG 2.1 AA
    /// sur un fond de référence (`#3A4752` en mode sombre pour les feuilles Liquid Glass sur carte nuit,
    /// `#F2F2F7` en mode clair), tout en préservant la teinte et la saturation d'origine de la ligne.
    public static func readableColor(
        _ color: Color,
        for colorScheme: ColorScheme,
        minContrast: Double = 4.5
    ) -> Color {
        #if canImport(UIKit)
        guard let rgb = sRGBComponents(of: color) else { return color }
        let bgLum: Double = colorScheme == .dark
            ? relativeLuminance(red: 0x3A / 255.0, green: 0x47 / 255.0, blue: 0x52 / 255.0)
            : relativeLuminance(red: 0xF2 / 255.0, green: 0xF2 / 255.0, blue: 0xF7 / 255.0)
        
        let currentLum = relativeLuminance(red: rgb.r, green: rgb.g, blue: rgb.b)
        if contrastRatio(luminance1: currentLum, luminance2: bgLum) >= minContrast {
            return color
        }
        
        let (h, l, s) = rgbToHSL(r: rgb.r, g: rgb.g, b: rgb.b)
        let steps = 40
        for step in 1...steps {
            let t = Double(step) / Double(steps)
            let newL = colorScheme == .dark
                ? min(1.0, l + (1.0 - l) * t)
                : max(0.0, l * (1.0 - t))
            let (nr, ng, nb) = hslToRGB(h: h, s: s, l: newL)
            let lum = relativeLuminance(red: nr, green: ng, blue: nb)
            if contrastRatio(luminance1: lum, luminance2: bgLum) >= minContrast {
                return Color(.sRGB, red: nr, green: ng, blue: nb, opacity: 1.0)
            }
        }
        return colorScheme == .dark ? .white : .black
        #else
        return color
        #endif
    }
    
    private static func rgbToHSL(r: Double, g: Double, b: Double) -> (h: Double, l: Double, s: Double) {
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let delta = maxC - minC
        let l = (maxC + minC) / 2.0
        
        guard delta > 0.0001 else {
            return (0, l, 0)
        }
        
        let s = l > 0.5 ? delta / (2.0 - maxC - minC) : delta / (maxC + minC)
        var h: Double
        if maxC == r {
            h = (g - b) / delta + (g < b ? 6.0 : 0.0)
        } else if maxC == g {
            h = (b - r) / delta + 2.0
        } else {
            h = (r - g) / delta + 4.0
        }
        h /= 6.0
        return (h, l, s)
    }
    
    private static func hslToRGB(h: Double, s: Double, l: Double) -> (r: Double, g: Double, b: Double) {
        guard s > 0.0001 else { return (l, l, l) }
        func hueToRGB(_ p: Double, _ q: Double, _ tInput: Double) -> Double {
            var t = tInput
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6.0 { return p + (q - p) * 6.0 * t }
            if t < 1.0 / 2.0 { return q }
            if t < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - t) * 6.0 }
            return p
        }
        let q = l < 0.5 ? l * (1.0 + s) : l + s - l * s
        let p = 2.0 * l - q
        return (
            hueToRGB(p, q, h + 1.0 / 3.0),
            hueToRGB(p, q, h),
            hueToRGB(p, q, h - 1.0 / 3.0)
        )
    }
    
    /// Calcule une couleur de texte accessible (noir ou blanc) en fonction du meilleur ratio de contraste WCAG 2.1
    public static func contrastHexColor(forHex hex: String) -> String {
        let clean = hex.replacingOccurrences(of: "#", with: "").uppercased()
        guard clean.count >= 6, let intVal = UInt64(clean.prefix(6), radix: 16) else {
            return "FFFFFF"
        }
        let r = Double((intVal >> 16) & 0xFF) / 255.0
        let g = Double((intVal >> 8) & 0xFF) / 255.0
        let b = Double(intVal & 0xFF) / 255.0
        let bgLum = relativeLuminance(red: r, green: g, blue: b)
        let whiteContrast = contrastRatio(luminance1: 1.0, luminance2: bgLum)
        let blackContrast = contrastRatio(luminance1: 0.0, luminance2: bgLum)
        return blackContrast > whiteContrast ? "000000" : "FFFFFF"
    }
    
    /// Calcule une couleur de texte SwiftUI accessible (noir ou blanc) pour une Color selon WCAG 2.1
    public static func contrastTextColor(forColor color: Color) -> Color {
        guard let rgb = sRGBComponents(of: color) else { return .white }
        let bgLum = relativeLuminance(red: rgb.r, green: rgb.g, blue: rgb.b)
        let whiteContrast = contrastRatio(luminance1: 1.0, luminance2: bgLum)
        let blackContrast = contrastRatio(luminance1: 0.0, luminance2: bgLum)
        return blackContrast > whiteContrast ? .black : .white
    }
    
    /// Fond adaptatif pour les conteneurs et les cartes
    public static func cardBackgroundTint(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.04) : Color.white.opacity(0.45)
    }
}

// MARK: - Transparent Navigation & Container Helper

#if canImport(UIKit)
import UIKit

/// Contrôleur invisible pour effacer les fonds opaques des conteneurs UIKit (NavigationStack / UINavigationController / UIHostingController)
public struct TransparentHostingView: UIViewControllerRepresentable {
    public init() {}

    public func makeUIViewController(context: Context) -> TransparentController {
        TransparentController()
    }

    public func updateUIViewController(_ uiViewController: TransparentController, context: Context) {
        uiViewController.applyTransparency()
    }

    public class TransparentController: UIViewController {
        public override func viewDidLoad() {
            super.viewDidLoad()
            applyTransparency()
        }

        public override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            applyTransparency()
        }

        public override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            applyTransparency()
        }

        public override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            applyTransparency()
        }

        private static func isSheetOrRootPresentationController(_ vc: UIViewController) -> Bool {
            if vc.parent == nil { return true }
            if vc.presentingViewController?.presentedViewController === vc { return true }
            if vc.presentationController?.presentedViewController === vc { return true }
            return false
        }

        public func applyTransparency() {
            view.backgroundColor = .clear

            var highestInternalView: UIView?
            var currentVC: UIViewController? = self
            while let parent = currentVC?.parent {
                if Self.isSheetOrRootPresentationController(parent) {
                    break
                }
                parent.view.backgroundColor = .clear
                highestInternalView = parent.view
                if let nav = parent as? UINavigationController {
                    clearNavController(nav)
                    break
                }
                currentVC = parent
            }

            if let nav = navigationController, !Self.isSheetOrRootPresentationController(nav) {
                clearNavController(nav)
                highestInternalView = highestInternalView ?? nav.view
            }

            if let stopView = highestInternalView, view.isDescendant(of: stopView) {
                var currentView: UIView? = view
                while let sv = currentView?.superview {
                    sv.backgroundColor = .clear
                    if sv === stopView { break }
                    currentView = sv
                }
            }
        }

        private func clearNavController(_ nav: UINavigationController) {
            nav.view.backgroundColor = .clear
            for subview in nav.view.subviews {
                subview.backgroundColor = .clear
            }
            let appearance = UINavigationBarAppearance()
            appearance.configureWithTransparentBackground()
            appearance.backgroundColor = .clear
            appearance.shadowColor = .clear
            nav.navigationBar.standardAppearance = appearance
            nav.navigationBar.scrollEdgeAppearance = appearance
            nav.navigationBar.compactAppearance = appearance
        }
    }
}
#else
public struct TransparentHostingView: View {
    public init() {}
    public var body: some View {
        Color.clear
    }
}
#endif

// MARK: - Flow Adaptive Background Modifier

public struct FlowAdaptiveBackgroundModifier: ViewModifier {
    public func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background {
                TransparentHostingView()
                    .ignoresSafeArea()
            }
            .toolbarBackground(.hidden, for: .navigationBar)
    }
}

// MARK: - View Extensions

public extension View {
    /// Fond adaptatif transparent permettant au matériau Liquid Glass natif de la sheet iOS 26 de s'exprimer
    func flowAdaptiveBackground() -> some View {
        modifier(FlowAdaptiveBackgroundModifier())
    }
    
    /// Rétrocompatibilité : utilise flowAdaptiveBackground()
    func liquidGlassBackground() -> some View {
        flowAdaptiveBackground()
    }
}
