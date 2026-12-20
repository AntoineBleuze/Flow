import SwiftUI

// MARK: - Staggered Specular Shimmer (Zero-Spinner Skeleton Wave)

private struct FlowSpecularShimmerModifier: ViewModifier {
    let phaseOffset: Double

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var powerMonitor = FlowPowerStateMonitor.shared

    private var shouldAnimate: Bool {
        !reduceMotion && !powerMonitor.isLowPowerMode && scenePhase == .active
    }

    func body(content: Content) -> some View {
        if shouldAnimate {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: scenePhase != .active)) { context in
                let cycle = 1.45
                let raw = (context.date.timeIntervalSinceReferenceDate - phaseOffset)
                    .truncatingRemainder(dividingBy: cycle)
                let normalized = (raw < 0 ? raw + cycle : raw) / cycle
                let phase = CGFloat(-0.55 + normalized * 2.1)

                content
                    .overlay {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(
                                    color: Color.white.opacity(colorScheme == .dark ? 0.18 : 0.62),
                                    location: 0.5
                                ),
                                .init(color: .clear, location: 1.0)
                            ],
                            startPoint: UnitPoint(x: phase - 0.45, y: 0.25),
                            endPoint: UnitPoint(x: phase + 0.45, y: 0.75)
                        )
                        .mask(content)
                        .allowsHitTesting(false)
                    }
            }
        } else {
            content
        }
    }
}

public extension View {
    /// Reflet spéculaire en cascade pour placeholders translucides, respectant `reduceMotion` et `LowPowerMode`.
    func flowSpecularShimmer(phaseOffset: Double = 0) -> some View {
        modifier(FlowSpecularShimmerModifier(phaseOffset: phaseOffset))
    }
}

// MARK: - Metal Border Specular Shimmer (Pour capsules / boutons en chargement)

private struct LiquidGlassLoadingBorderModifier: ViewModifier {
    let isLoading: Bool
    let cornerRadius: CGFloat
    let isCircle: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var powerMonitor = FlowPowerStateMonitor.shared

    private var shouldAnimate: Bool {
        isLoading && !reduceMotion && !powerMonitor.isLowPowerMode && scenePhase == .active
    }

    func body(content: Content) -> some View {
        content.overlay {
            if isLoading {
                if shouldAnimate {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: scenePhase != .active)) { context in
                        let t = Float(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1000))
                        let intensity: Float = colorScheme == .dark ? 0.85 : 0.70

                        GeometryReader { geo in
                            borderShape
                                .strokeBorder(
                                    Color.white.opacity(colorScheme == .dark ? 0.55 : 0.75),
                                    lineWidth: 1.5
                                )
                                .colorEffect(
                                    ShaderLibrary.liquidBorderShimmer(
                                        .float2(geo.size),
                                        .float(t),
                                        .float(intensity)
                                    )
                                )
                        }
                    }
                    .allowsHitTesting(false)
                } else {
                    borderShape
                        .strokeBorder(
                            Color.primary.opacity(colorScheme == .dark ? 0.25 : 0.18),
                            lineWidth: 1.2
                        )
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private var borderShape: AnyInsettableShape {
        if isCircle {
            return AnyInsettableShape(Circle())
        }
        return AnyInsettableShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

private struct AnyInsettableShape: InsettableShape {
    private let _path: @Sendable (CGRect) -> Path
    private let _inset: @Sendable (CGFloat) -> AnyInsettableShape

    init<S: InsettableShape & Sendable>(_ shape: S) {
        _path = { rect in shape.path(in: rect) }
        _inset = { amount in AnyInsettableShape(shape.inset(by: amount)) }
    }

    func path(in rect: CGRect) -> Path {
        _path(rect)
    }

    func inset(by amount: CGFloat) -> AnyInsettableShape {
        _inset(amount)
    }
}

public extension View {
    /// Ajoute une onde de réfraction lumineuse Metal sur la bordure d'une surface Liquid Glass en chargement.
    func liquidGlassLoadingBorder(
        isLoading: Bool,
        cornerRadius: CGFloat = FlowTheme.standardCornerRadius
    ) -> some View {
        modifier(LiquidGlassLoadingBorderModifier(isLoading: isLoading, cornerRadius: cornerRadius, isCircle: false))
    }

    /// Ajoute une onde de réfraction lumineuse Metal sur la bordure d'un bouton circulaire Liquid Glass en chargement.
    func liquidGlassLoadingCircleBorder(isLoading: Bool) -> some View {
        modifier(LiquidGlassLoadingBorderModifier(isLoading: isLoading, cornerRadius: 999, isCircle: true))
    }
}

// MARK: - Departures Skeleton (Fiche Station)

struct DeparturesSkeletonView: View {
    let cardCount: Int
    @Environment(\.colorScheme) private var colorScheme

    private var placeholderColor: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(placeholderColor)
                .frame(width: 72, height: 12)
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .flowSpecularShimmer(phaseOffset: 0)

            ForEach(0..<cardCount, id: \.self) { index in
                LiquidGlassCard(cornerRadius: 18, padding: 14) {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 10) {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(placeholderColor)
                                .frame(width: 36, height: 32)

                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(placeholderColor)
                                .frame(width: 64, height: 14)

                            Spacer()

                            Capsule()
                                .fill(placeholderColor)
                                .frame(width: 96, height: 26)

                            Circle()
                                .fill(placeholderColor)
                                .frame(width: 28, height: 28)
                        }

                        ForEach(0..<2, id: \.self) { _ in
                            HStack(spacing: 12) {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(placeholderColor)
                                    .frame(width: 140, height: 14)

                                Spacer()

                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(placeholderColor)
                                    .frame(width: 46, height: 24)

                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(placeholderColor)
                                    .frame(width: 46, height: 24)
                            }
                        }
                    }
                }
                .flowSpecularShimmer(phaseOffset: Double(index) * 0.22)
                .padding(.horizontal)
                .padding(.vertical, 4)
            }
        }
    }
}

// MARK: - SNCF Departures Skeleton

struct SNCFDeparturesSkeletonView: View {
    @Environment(\.colorScheme) private var colorScheme

    private var placeholderColor: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08)
    }

    var body: some View {
        LiquidGlassCard(cornerRadius: 18, padding: 12) {
            VStack(spacing: 12) {
                ForEach(0..<2, id: \.self) { idx in
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(placeholderColor)
                            .frame(width: 28, height: 28)

                        VStack(alignment: .leading, spacing: 6) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(placeholderColor)
                                .frame(width: 130, height: 13)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(placeholderColor)
                                .frame(width: 84, height: 10)
                        }

                        Spacer()

                        Capsule()
                            .fill(placeholderColor)
                            .frame(width: 60, height: 24)
                    }
                    .flowSpecularShimmer(phaseOffset: Double(idx) * 0.18)
                }
            }
        }
        .padding(.horizontal)
    }
}

// MARK: - Inline Departures Skeleton (Favoris & Proximité)

struct InlineDeparturesSkeletonView: View {
    @Environment(\.colorScheme) private var colorScheme

    private var placeholderColor: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(0..<2, id: \.self) { idx in
                HStack {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(placeholderColor)
                        .frame(width: idx == 0 ? 128 : 104, height: 12)

                    Spacer()

                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(placeholderColor)
                        .frame(width: 56, height: 14)
                }
                .flowSpecularShimmer(phaseOffset: Double(idx) * 0.18)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Nearby Stations List Skeleton

struct NearbyStationsListSkeletonView: View {
    var count: Int = 4
    @Environment(\.colorScheme) private var colorScheme

    private var placeholderColor: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08)
    }

    var body: some View {
        LazyVStack(spacing: 12) {
            ForEach(0..<count, id: \.self) { idx in
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 6) {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(placeholderColor)
                                .frame(width: 150, height: 16)

                            HStack(spacing: 5) {
                                ForEach(0..<3, id: \.self) { _ in
                                    Circle()
                                        .fill(placeholderColor)
                                        .frame(width: 18, height: 18)
                                }
                            }
                        }

                        Spacer()

                        Capsule()
                            .fill(placeholderColor)
                            .frame(width: 66, height: 24)
                    }

                    Divider().opacity(0.4)

                    InlineDeparturesSkeletonView()
                }
                .padding(14)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .flowSpecularShimmer(phaseOffset: Double(idx) * 0.20)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 96)
    }
}

// MARK: - Journey Row Skeleton

struct JourneyRowSkeleton: View {
    var phaseOffset: Double = 0
    @Environment(\.colorScheme) private var colorScheme

    private var placeholderColor: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(placeholderColor)
                    .frame(width: 118, height: 20)

                Spacer()

                Capsule()
                    .fill(placeholderColor)
                    .frame(width: 68, height: 24)
            }

            HStack(spacing: 8) {
                ForEach(0..<3, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(placeholderColor)
                        .frame(width: 24, height: 24)
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundColor(.secondary.opacity(0.35))
                }
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(placeholderColor)
                    .frame(width: 24, height: 24)
            }

            HStack {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(placeholderColor)
                    .frame(width: 90, height: 12)
                Spacer()
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(placeholderColor)
                    .frame(width: 78, height: 12)
            }
        }
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: FlowTheme.standardCornerRadius, style: .continuous))
        .flowSpecularShimmer(phaseOffset: phaseOffset)
        .padding(.horizontal)
    }
}

// MARK: - Narrative Route Loading View (Itinéraires)

struct NarrativeRouteLoadingView: View {
    private let steps = [
        "Recherche des correspondances…",
        "Analyse du trafic en cours…",
        "Optimisation du trajet…"
    ]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var currentStepIndex = 0
    @State private var rotationTask: Task<Void, Never>?

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "tram.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.blue)
                        .symbolEffect(.pulse, isActive: !reduceMotion)

                    Text(steps[currentStepIndex])
                        .font(.system(.subheadline, design: .rounded).weight(.semibold))
                        .foregroundColor(.primary)
                        .contentTransition(reduceMotion ? .identity : .interpolate)
                        .animation(FlowMotion.resolved(FlowMotion.snappy, reduceMotion: reduceMotion), value: currentStepIndex)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .glassEffect(.regular, in: Capsule())
                .liquidGlassLoadingBorder(isLoading: true, cornerRadius: 999)
                .padding(.horizontal)
                .padding(.top, 10)

                VStack(spacing: 12) {
                    ForEach(0..<3, id: \.self) { index in
                        JourneyRowSkeleton(phaseOffset: Double(index) * 0.22)
                    }
                }
            }
            .padding(.bottom, 100)
        }
        .scrollContentBackground(.hidden)
        .onAppear {
            startStepRotation()
        }
        .onDisappear {
            rotationTask?.cancel()
            rotationTask = nil
        }
    }

    private func startStepRotation() {
        rotationTask?.cancel()
        rotationTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.4))
                guard !Task.isCancelled else { break }
                currentStepIndex = (currentStepIndex + 1) % steps.count
            }
        }
    }
}
