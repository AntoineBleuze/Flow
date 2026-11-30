import SwiftUI

// MARK: - iPhone Duo Posture & Architecture Framework

/// Posture et état d'affichage pour l'iPhone Duo (appareil pliable / double écran)
public enum DuoDevicePosture: Equatable {
    case foldedSingleScreen
    case foldedDuoOuterScreen
    case unfoldedDualScreen

    public var isDualScreen: Bool {
        self == .unfoldedDualScreen
    }

    public var isFolded: Bool {
        self != .unfoldedDualScreen
    }

    public var isDuoOuterScreen: Bool {
        self == .foldedDuoOuterScreen
    }
}

// MARK: - Environment Key pour Duo Posture

private struct DuoPostureKey: EnvironmentKey {
    static let defaultValue: DuoDevicePosture = .foldedSingleScreen
}

public extension EnvironmentValues {
    var duoPosture: DuoDevicePosture {
        get { self[DuoPostureKey.self] }
        set { self[DuoPostureKey.self] = newValue }
    }
}

/// Helper pour détecter l'état et calculer la géométrie spécifique à l'iPhone Duo (API iOS 27 `ReservedRegion` + heuristique)
public enum DuoLayoutHelper {
    /// Largeur de la gouttière / charnière centrale du double écran (en points)
    public static let hingeWidth: CGFloat = 16.0

    /// Largeur minimale conseillée pour le volet gauche (panneau de contrôle / liste)
    public static let primaryPaneMinWidth: CGFloat = 360.0
    public static let primaryPaneIdealWidth: CGFloat = 420.0

    /// Calcule la largeur optimale du volet gauche (écran 1)
    public static func primaryPaneWidth(for totalWidth: CGFloat) -> CGFloat {
        if totalWidth <= 1020 {
            // Sur iPhone Duo (largeur ~951 pt déplié), chaque écran occupe exactement
            // la moitié symétrique de l'espace moins la charnière centrale (467.5 pt).
            let halfScreen = (totalWidth - hingeWidth) / 2
            return max(primaryPaneMinWidth, halfScreen)
        } else {
            // Sur grands écrans (iPad Pro, Mac Catalyst)
            return min(primaryPaneIdealWidth, max(primaryPaneMinWidth, totalWidth * 0.38))
        }
    }

    /// Détermine la posture selon la taille de l'écran, la classe de taille horizontale
    /// et la présence éventuelle d'une division matérielle (`ReservedRegion.Kind.division`).
    public static func posture(
        horizontalSizeClass: UserInterfaceSizeClass?,
        screenSize: CGSize,
        hasActiveDivision: Bool = false
    ) -> DuoDevicePosture {
        let minDimension = min(screenSize.width, screenSize.height)
        let maxDimension = max(screenSize.width, screenSize.height)

        let isDualScreenGeometry = minDimension >= 550 && maxDimension >= 750

        if (hasActiveDivision && screenSize.width >= 650)
            || (isDualScreenGeometry && screenSize.width >= 650)
            || (horizontalSizeClass == .regular && screenSize.width >= 650 && screenSize.height >= 550) {
            return .unfoldedDualScreen
        } else if minDimension >= 450 && maxDimension <= 720 && screenSize.width < 650 {
            return .foldedDuoOuterScreen
        } else {
            return .foldedSingleScreen
        }
    }

    /// Largeur cible de la `.sheet` ancrée en `.leading` selon la posture et l'état réduit/ouvert.
    public static func leadingSheetWidth(
        for screenSize: CGSize,
        posture: DuoDevicePosture,
        isSheetCollapsed: Bool,
        divisionFrame: CGRect?
    ) -> CGFloat? {
        switch posture {
        case .foldedSingleScreen, .foldedDuoOuterScreen:
            return nil
        case .unfoldedDualScreen:
            let hingeLimit = (divisionFrame?.minX ?? (screenSize.width - hingeWidth) / 2) - 24
            return min(380, max(346, min(screenSize.width * 0.44, hingeLimit)))
        }
    }

    /// Marge supérieure du rail vertical droit sur l'écran extérieur de l'iPhone Duo,
    /// calculée à partir des régions d'occlusion matérielle (caméra / barre d'état).
    public static func outerRailTopInset(
        occlusionFrames: [CGRect],
        screenWidth: CGFloat
    ) -> CGFloat {
        let trailingMaxY = occlusionFrames
            .filter { $0.maxX > screenWidth * 0.5 }
            .map(\.maxY)
            .max()
        if let maxY = trailingMaxY {
            return min(210, max(96, maxY + 14))
        }
        return 148
    }
}

// MARK: - DuoSplitView (Conteneur Double Écran Adaptatif)

/// Conteneur 2 volets intelligent conçu pour l'iPhone Duo, iPad et grands écrans.
public struct DuoSplitView<LeadingContent: View, TrailingContent: View>: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private let leadingContent: LeadingContent
    private let trailingContent: TrailingContent

    public init(
        @ViewBuilder leading: () -> LeadingContent,
        @ViewBuilder trailing: () -> TrailingContent
    ) {
        self.leadingContent = leading()
        self.trailingContent = trailing()
    }

    public var body: some View {
        GeometryReader { proxy in
            let posture = DuoLayoutHelper.posture(
                horizontalSizeClass: horizontalSizeClass,
                screenSize: proxy.size
            )

            if posture == .unfoldedDualScreen {
                unfoldedDualLayout(in: proxy.size)
                    .environment(\.duoPosture, .unfoldedDualScreen)
            } else {
                leadingContent
                    .environment(\.duoPosture, posture)
            }
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func unfoldedDualLayout(in size: CGSize) -> some View {
        let paneWidth = DuoLayoutHelper.primaryPaneWidth(for: size.width)

        ZStack(alignment: .leading) {
            trailingContent
                .frame(width: size.width, height: size.height)
                .clipped()

            HStack(spacing: 0) {
                leadingContent
                    .frame(width: paneWidth, height: size.height)

                Color.clear
                    .frame(width: DuoLayoutHelper.hingeWidth, height: size.height)
                    .allowsHitTesting(false)

                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
        }
        .ignoresSafeArea()
    }
}
