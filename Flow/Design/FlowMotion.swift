import Combine
import CoreText
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Flow Motion System

/// Courbes de mouvement centralisées de Flow et helpers d'accessibilité/performance.
public enum FlowMotion {
    /// Micro-interactions, toggles, boutons verre (~0.25s, ressort vif sans rebond excessif).
    public static let snappy: Animation = .spring(duration: 0.25, bounce: 0.12)

    /// Morphing Liquid Glass, transitions de cartes et sheets (~0.42s).
    public static let fluid: Animation = .spring(duration: 0.42, bounce: 0.08)

    /// Respirations lentes, reflets spéculaires, pouls temps réel (2.5s).
    public static let ambient: Animation = .easeInOut(duration: 2.5)

    /// Résout une animation en respectant `accessibilityReduceMotion` (fallback en fondu simple).
    public static func resolved(_ animation: Animation, reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.18) : animation
    }

    /// Délai de cascade léger plafonné pour ne jamais ralentir les longues listes.
    public static func staggerDelay(index: Int, step: Double = 0.03, maxIndex: Int = 6) -> Double {
        Double(min(max(index, 0), maxIndex)) * step
    }
}

// MARK: - Power State Monitor

/// Moniteur centralisé du mode économie d'énergie (`isLowPowerModeEnabled`).
@MainActor
public final class FlowPowerStateMonitor: ObservableObject {
    public static let shared = FlowPowerStateMonitor()

    @Published public private(set) var isLowPowerMode: Bool

    private var cancellable: AnyCancellable?

    private init() {
        self.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        self.cancellable = NotificationCenter.default
            .publisher(for: Notification.Name.NSProcessInfoPowerStateDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
    }
}

// MARK: - Standardized Sensory Feedback

public enum FlowHapticStyle: Sendable {
    case selection
    case impactLight
    case impactMedium
    case success
    case warning
    case error

    var feedback: SensoryFeedback {
        switch self {
        case .selection: return .selection
        case .impactLight: return .impact(weight: .light)
        case .impactMedium: return .impact(weight: .medium)
        case .success: return .success
        case .warning: return .warning
        case .error: return .error
        }
    }
}

private struct FlowHapticModifier<Trigger: Equatable>: ViewModifier {
    let style: FlowHapticStyle
    let trigger: Trigger
    @ObservedObject private var preferences = UserPreferencesManager.shared

    func body(content: Content) -> some View {
        if preferences.hapticsEnabled {
            content.sensoryFeedback(style.feedback, trigger: trigger)
        } else {
            content
        }
    }
}

public extension View {
    /// Applique un retour haptique standardisé respectant la préférence utilisateur `hapticsEnabled`.
    func flowHaptic<Trigger: Equatable>(_ style: FlowHapticStyle, trigger: Trigger) -> some View {
        modifier(FlowHapticModifier(style: style, trigger: trigger))
    }
}

// MARK: - Reusable Motion Primitives

/// Compteur numérique odomètre stable (`.monospacedDigit()`) avec morphing vers un état imminent.
public struct FlowCountdownText: View {
    public let text: String
    public let isImminent: Bool
    public let font: Font
    public let color: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var powerMonitor = FlowPowerStateMonitor.shared
    @State private var isPulsing = false

    public init(
        text: String,
        isImminent: Bool = false,
        font: Font = .system(.subheadline, design: .rounded).bold(),
        color: Color = .primary
    ) {
        self.text = text
        self.isImminent = isImminent
        self.font = font
        self.color = color
    }

    private var shouldPulse: Bool {
        isImminent && !reduceMotion && !powerMonitor.isLowPowerMode && scenePhase == .active
    }

    public var body: some View {
        Text(text)
            .font(font)
            .monospacedDigit()
            .foregroundColor(color)
            .contentTransition(
                reduceMotion
                    ? .identity
                    : (isImminent ? .interpolate : .numericText(countsDown: true))
            )
            .opacity(shouldPulse && isPulsing ? 0.68 : 1.0)
            .animation(FlowMotion.resolved(FlowMotion.snappy, reduceMotion: reduceMotion), value: text)
            .animation(FlowMotion.resolved(FlowMotion.snappy, reduceMotion: reduceMotion), value: isImminent)
            .onAppear {
                updatePulseState()
            }
            .onChange(of: shouldPulse) { _, _ in
                updatePulseState()
            }
    }

    private func updatePulseState() {
        if shouldPulse {
            withAnimation(FlowMotion.ambient.repeatForever(autoreverses: true)) {
                isPulsing = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.15)) {
                isPulsing = false
            }
        }
    }
}

/// Discret indicateur radar/ondes pour distinguer un horaire temps réel d'un horaire théorique.
public struct LivePulseIndicator: View {
    public let isLive: Bool
    public let color: Color
    public var size: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var powerMonitor = FlowPowerStateMonitor.shared
    @State private var pulseExpanded = false

    public init(isLive: Bool = true, color: Color, size: CGFloat = 6) {
        self.isLive = isLive
        self.color = color
        self.size = size
    }

    private var shouldAnimate: Bool {
        isLive && !reduceMotion && !powerMonitor.isLowPowerMode && scenePhase == .active
    }

    public var body: some View {
        ZStack {
            if isLive {
                Circle()
                    .stroke(color.opacity(shouldAnimate && pulseExpanded ? 0.0 : 0.45), lineWidth: 1.5)
                    .frame(width: size, height: size)
                    .scaleEffect(shouldAnimate && pulseExpanded ? 2.2 : 1.0)
            }

            Circle()
                .fill(isLive ? color : color.opacity(0.45))
                .frame(width: size, height: size)
        }
        .frame(width: size * 2.2, height: size * 2.2)
        .onAppear {
            updateAnimation()
        }
        .onChange(of: shouldAnimate) { _, _ in
            updateAnimation()
        }
        .accessibilityHidden(true)
    }

    private func updateAnimation() {
        if shouldAnimate {
            pulseExpanded = false
            withAnimation(FlowMotion.ambient.repeatForever(autoreverses: false)) {
                pulseExpanded = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.15)) {
                pulseExpanded = false
            }
        }
    }
}

/// Défilement horizontal doux avec fondu sur les bords et pause aux extrémités, activé uniquement si le texte déborde.
public struct ElasticMarqueeText: View {
    public let text: String
    public let font: Font
    public let color: Color
    public var speedPointsPerSecond: Double

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var powerMonitor = FlowPowerStateMonitor.shared

    @State private var containerWidth: CGFloat = 0
    @State private var textWidth: CGFloat = 0
    @State private var offset: CGFloat = 0
    @State private var animationTask: Task<Void, Never>?

    public init(
        text: String,
        font: Font = .subheadline,
        color: Color = .primary,
        speedPointsPerSecond: Double = 28
    ) {
        self.text = text
        self.font = font
        self.color = color
        self.speedPointsPerSecond = speedPointsPerSecond
    }

    private var overflowDistance: CGFloat {
        max(0, textWidth - containerWidth)
    }

    private var shouldScroll: Bool {
        overflowDistance > 4 && !reduceMotion && !powerMonitor.isLowPowerMode && scenePhase == .active
    }

    public var body: some View {
        ZStack(alignment: .leading) {
            Text(text)
                .font(font)
                .foregroundColor(.clear)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { containerWidth = geo.size.width }
                            .onChange(of: geo.size.width) { _, newW in containerWidth = newW }
                    }
                )

            if reduceMotion || overflowDistance <= 4 {
                Text(text)
                    .font(font)
                    .foregroundColor(color)
                    .lineLimit(1)
            } else {
                Text(text)
                    .font(font)
                    .foregroundColor(color)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .offset(x: offset)
                    .frame(width: containerWidth, alignment: .leading)
                    .clipped()
                    .mask(
                        HStack(spacing: 0) {
                            LinearGradient(
                                colors: [offset < -2 ? .clear : .black, .black],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: 10)
                            Rectangle().fill(.black)
                            LinearGradient(
                                colors: [.black, overflowDistance + offset > 2 ? .clear : .black],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: 12)
                        }
                    )
            }
        }
        .background(
            Text(text)
                .font(font)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .hidden()
                .background(
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { textWidth = geo.size.width }
                            .onChange(of: geo.size.width) { _, newW in textWidth = newW }
                            .onChange(of: text) { _, _ in textWidth = geo.size.width }
                    }
                )
        )
        .onChange(of: shouldScroll) { _, _ in
            restartLoopIfNeeded()
        }
        .onChange(of: text) { _, _ in
            offset = 0
            restartLoopIfNeeded()
        }
        .onAppear {
            restartLoopIfNeeded()
        }
        .onDisappear {
            animationTask?.cancel()
            animationTask = nil
        }
    }

    private func restartLoopIfNeeded() {
        animationTask?.cancel()
        animationTask = nil
        offset = 0

        guard shouldScroll else { return }
        let distance = overflowDistance
        let duration = max(1.2, Double(distance) / max(12.0, speedPointsPerSecond))

        animationTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { break }

                withAnimation(.easeInOut(duration: duration)) {
                    offset = -distance
                }
                try? await Task.sleep(for: .seconds(duration + 1.3))
                guard !Task.isCancelled else { break }

                withAnimation(.easeInOut(duration: max(0.9, duration * 0.75))) {
                    offset = 0
                }
                try? await Task.sleep(for: .seconds(max(0.9, duration * 0.75)))
            }
        }
    }
}

/// Entrée en cascade légère pour badges et cartes (25–35 ms, plafonné).
public struct StaggeredEntranceModifier: ViewModifier {
    let index: Int
    let step: Double
    let maxIndex: Int

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isVisible = false

    public func body(content: Content) -> some View {
        content
            .opacity(reduceMotion || isVisible ? 1 : 0)
            .offset(y: reduceMotion || isVisible ? 0 : 6)
            .onAppear {
                guard !isVisible else { return }
                if reduceMotion {
                    isVisible = true
                } else {
                    let delay = FlowMotion.staggerDelay(index: index, step: step, maxIndex: maxIndex)
                    withAnimation(FlowMotion.snappy.delay(delay)) {
                        isVisible = true
                    }
                }
            }
    }
}

public extension View {
    func flowStaggeredEntrance(index: Int, step: Double = 0.03, maxIndex: Int = 6) -> some View {
        modifier(StaggeredEntranceModifier(index: index, step: step, maxIndex: maxIndex))
    }
}

// MARK: - Data Refresh Specular Sweep

private struct SpecularSweepOverlay: View, Animatable {
    var progress: CGFloat
    let intensity: Float
    let cornerRadius: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        if progress > 0.001 && progress < 0.999 {
            GeometryReader { geo in
                Rectangle()
                    .fill(Color.white.opacity(0.001))
                    .colorEffect(
                        ShaderLibrary.liquidSpecularSweep(
                            .float2(geo.size),
                            .float(Float(progress)),
                            .float(intensity)
                        )
                    )
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .allowsHitTesting(false)
        }
    }
}

private struct DataRefreshSweepModifier<Trigger: Equatable>: ViewModifier {
    let trigger: Trigger
    let cornerRadius: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var powerMonitor = FlowPowerStateMonitor.shared

    @State private var sweepProgress: CGFloat = 0
    @State private var resetTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        let intensity: Float = colorScheme == .dark ? 0.16 : 0.22
        content
            .overlay {
                SpecularSweepOverlay(
                    progress: sweepProgress,
                    intensity: intensity,
                    cornerRadius: cornerRadius
                )
            }
            .onChange(of: trigger) { _, _ in
                guard !reduceMotion, !powerMonitor.isLowPowerMode, scenePhase == .active else { return }
                resetTask?.cancel()
                sweepProgress = 0
                withAnimation(.easeInOut(duration: 0.75)) {
                    sweepProgress = 1.0
                }
                resetTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(800))
                    guard !Task.isCancelled else { return }
                    sweepProgress = 0
                }
            }
            .onDisappear {
                resetTask?.cancel()
                resetTask = nil
            }
    }
}

public extension View {
    /// Fait glisser un bref reflet spéculaire Metal sur la surface lors d'un rafraîchissement de données temps réel.
    func dataRefreshSweep<Trigger: Equatable>(
        trigger: Trigger,
        cornerRadius: CGFloat = FlowTheme.standardCornerRadius
    ) -> some View {
        modifier(DataRefreshSweepModifier(trigger: trigger, cornerRadius: cornerRadius))
    }
}

// MARK: - Variable Weight Typography Wave (Dédoublonné)

private struct SFProVariableWeightModifier: ViewModifier {
    let weight: CGFloat
    let size: CGFloat

    func body(content: Content) -> some View {
        content
            .font(Font(createVariableFont()))
    }

    #if canImport(UIKit)
    private func createVariableFont() -> UIFont {
        let baseFont = UIFont.systemFont(ofSize: size)
        let attributes: [UIFontDescriptor.AttributeName: Any] = [
            .traits: [
                kCTFontWeightTrait: weight
            ]
        ]
        let descriptor = baseFont.fontDescriptor.addingAttributes(attributes)
        return UIFont(descriptor: descriptor, size: size)
    }
    #else
    private func createVariableFont() -> CTFont {
        let baseFont = CTFontCreateUIFontForLanguage(.system, size, nil) ?? CTFontCreateWithName("HelveticaNeue" as CFString, size, nil)
        let traits: [CFString: Any] = [kCTFontWeightTrait: weight]
        let attributes: [CFString: Any] = [kCTFontTraitsAttribute: traits]
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        return CTFontCreateCopyWithAttributes(baseFont, size, nil, descriptor)
    }
    #endif
}

extension View {
    nonisolated func sfProVariableWeight(weight: CGFloat, size: CGFloat) -> some View {
        modifier(SFProVariableWeightModifier(weight: weight, size: size))
    }
}

private struct VariableWaveProperties {
    var weight: CGFloat = 0.40
}

struct AnimatedStationWordView: View {
    let text: String
    let sequenceIndex: Int
    let size: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startAnimation = false

    var body: some View {
        if reduceMotion {
            Text(text)
                .font(.system(size: size, weight: .bold))
                .fixedSize(horizontal: true, vertical: true)
                .foregroundColor(.primary)
        } else {
            let staggerDelay = 0.12
            let delay = Double(sequenceIndex) * staggerDelay
            let animationDuration = 1.0
            let totalLoopDuration = 1.6
            let restDuration = totalLoopDuration - animationDuration - delay

            Text(text)
                .fixedSize(horizontal: true, vertical: true)
                .foregroundColor(.primary)
                .keyframeAnimator(
                    initialValue: VariableWaveProperties(),
                    trigger: startAnimation
                ) { content, value in
                    content
                        .sfProVariableWeight(weight: value.weight, size: size)
                } keyframes: { _ in
                    KeyframeTrack(\.weight) {
                        CubicKeyframe(0.40, duration: delay)
                        CubicKeyframe(0.62, duration: 0.20)
                        CubicKeyframe(0.40, duration: 0.20)
                        CubicKeyframe(-0.60, duration: 0.30)
                        CubicKeyframe(0.40, duration: 0.30)
                        CubicKeyframe(0.40, duration: max(0, restDuration))
                    }
                }
                .onAppear {
                    startAnimation = true
                }
        }
    }
}
