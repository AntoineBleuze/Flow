import ActivityKit
import WidgetKit
import SwiftUI

struct NavigationActivityWidget: Widget {
    private func shouldShowDirection(instruction: String, direction: String?) -> String? {
        guard let direction = direction?.trimmingCharacters(in: .whitespacesAndNewlines),
              !direction.isEmpty else {
            return nil
        }
        if instruction.range(of: direction, options: .caseInsensitive) != nil {
            return nil
        }
        return direction
    }

    private func displayDepartures(from state: NavigationActivityAttributes.ContentState) -> [String] {
        state.nextDepartures.filter { item in
            let upper = item.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            return !upper.isEmpty && !upper.hasPrefix("ETA")
        }
    }

    private func primaryTimeBadge(from state: NavigationActivityAttributes.ContentState) -> String? {
        if let firstDep = displayDepartures(from: state).first {
            return firstDep
        }
        if let remaining = state.remainingTime?.trimmingCharacters(in: .whitespacesAndNewlines),
           !remaining.isEmpty {
            return LiveActivityTimeFormatter.clean(remaining)
        }
        if let legacyEta = state.nextDepartures.first {
            let cleaned = LiveActivityTimeFormatter.clean(legacyEta)
            return cleaned.isEmpty ? nil : cleaned
        }
        return nil
    }

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NavigationActivityAttributes.self) { context in
            let departures = displayDepartures(from: context.state)
            let visibleDirection = shouldShowDirection(
                instruction: context.state.currentInstruction,
                direction: context.state.direction
            )
            let headerTime = context.state.remainingTime ?? (departures.isEmpty ? primaryTimeBadge(from: context.state) : nil)

            // --- Lock Screen / Banner UI ---
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "location.fill")
                        .font(.caption)
                        .foregroundColor(.blue)
                    Text("Navigation")
                        .font(LiveActivityFont.font(size: 12, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.72))
                    Spacer()
                    if let headerTime, !headerTime.isEmpty {
                        Text(LiveActivityTimeFormatter.clean(headerTime))
                            .font(LiveActivityFont.font(size: 12, weight: .bold))
                            .foregroundStyle(departures.isEmpty ? .green : Color.white.opacity(0.78))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }

                HStack(alignment: .center, spacing: 12) {
                    // Icon (Line Logo or Walking)
                    if let lineName = context.state.lineName, let lineColor = context.state.lineColor {
                        WidgetLineLogo(
                            lineName: lineName,
                            lineColor: lineColor,
                            textColor: context.state.textColor,
                            size: 38
                        )
                    } else {
                        Image(systemName: "figure.walk")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundColor(.blue)
                            .frame(width: 38, height: 38)
                            .background(Color.blue.opacity(0.18))
                            .clipShape(Circle())
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.state.currentInstruction)
                            .font(LiveActivityFont.font(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(visibleDirection == nil ? 2 : 1)
                            .minimumScaleFactor(0.9)
                            .fixedSize(horizontal: false, vertical: true)

                        if let direction = visibleDirection {
                            Text("vers \(direction)")
                                .font(LiveActivityFont.font(size: 12, weight: .regular))
                                .foregroundStyle(Color.white.opacity(0.72))
                                .lineLimit(1)
                        }
                    }
                }

                if !departures.isEmpty {
                    Rectangle()
                        .fill(Color.white.opacity(0.14))
                        .frame(height: 0.5)

                    HStack(spacing: 8) {
                        Text("Prochains départs")
                            .font(LiveActivityFont.font(size: 12, weight: .regular))
                            .foregroundStyle(Color.white.opacity(0.68))
                        Spacer()
                        HStack(spacing: 10) {
                            ForEach(departures.prefix(3), id: \.self) { time in
                                Text(time)
                                    .font(LiveActivityFont.font(size: 12, weight: .bold))
                                    .foregroundStyle(.green)
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                        }
                    }
                }

                if context.state.stops != nil {
                    HorizontalLinePlanView(
                        stops: context.state.stops,
                        currentLegIndex: context.state.currentLegIndex,
                        progress: context.state.progress,
                        lineColor: context.state.lineColor
                    )
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color(white: 0.10).opacity(0.92))
            .activityBackgroundTint(Color(white: 0.10).opacity(0.92))
            .activitySystemActionForegroundColor(.white)
            .environment(\.colorScheme, .dark)
            .widgetURL(URL(string: "flow://itinerary"))

        } dynamicIsland: { context in
            DynamicIsland {
                // --- Expanded UI ---
                DynamicIslandExpandedRegion(.leading) {
                    Group {
                        if let lineName = context.state.lineName, let lineColor = context.state.lineColor {
                            WidgetLineLogo(
                                lineName: lineName,
                                lineColor: lineColor,
                                textColor: context.state.textColor,
                                size: 32
                            )
                        } else {
                            Image(systemName: "figure.walk")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(.blue)
                                .frame(width: 32, height: 32)
                                .background(Color.blue.opacity(0.18))
                                .clipShape(Circle())
                        }
                    }
                    .padding(.leading, 8)
                    .padding(.top, 4)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    if let badge = primaryTimeBadge(from: context.state) {
                        Text(badge)
                            .font(LiveActivityFont.font(size: 20, weight: .bold))
                            .foregroundStyle(.green)
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .padding(.trailing, 8)
                            .padding(.top, 4)
                    }
                }

                DynamicIslandExpandedRegion(.bottom) {
                    let visibleDirection = shouldShowDirection(
                        instruction: context.state.currentInstruction,
                        direction: context.state.direction
                    )

                    VStack(alignment: .leading, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(context.state.currentInstruction)
                                .font(LiveActivityFont.font(size: 17, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(visibleDirection == nil ? 2 : 1)
                                .minimumScaleFactor(0.9)

                            if let direction = visibleDirection {
                                Text("vers \(direction)")
                                    .font(LiveActivityFont.font(size: 15, weight: .regular))
                                    .foregroundStyle(Color.white.opacity(0.72))
                                    .lineLimit(1)
                            }
                        }

                        if context.state.stops != nil {
                            HorizontalLinePlanView(
                                stops: context.state.stops,
                                currentLegIndex: context.state.currentLegIndex,
                                progress: context.state.progress,
                                lineColor: context.state.lineColor
                            )
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                }

            } compactLeading: {
                if let lineName = context.state.lineName, let lineColor = context.state.lineColor {
                    WidgetLineLogo(
                        lineName: lineName,
                        lineColor: lineColor,
                        textColor: context.state.textColor,
                        size: 20
                    )
                } else {
                    Image(systemName: "figure.walk")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.blue)
                }
            } compactTrailing: {
                if let badge = primaryTimeBadge(from: context.state) {
                    CompactTimeLabel(text: badge, color: .green)
                } else {
                    Image(systemName: "arrow.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.white.opacity(0.72))
                }
            } minimal: {
                if let lineName = context.state.lineName, let lineColor = context.state.lineColor {
                    WidgetLineLogo(
                        lineName: lineName,
                        lineColor: lineColor,
                        textColor: context.state.textColor,
                        size: 16
                    )
                } else {
                    Image(systemName: "figure.walk")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.blue)
                }
            }
            .widgetURL(URL(string: "flow://itinerary"))
            .keylineTint(context.state.lineColor.map { Color(hex: $0) } ?? .blue)
        }
    }
}

// Shape animable pour tracer une portion de ligne avec embouts ronds
struct TrackLineShape: Shape {
    var startX: CGFloat
    var endX: CGFloat
    var centerY: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(startX, endX) }
        set {
            startX = newValue.first
            endX = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard endX >= startX else { return path }
        path.move(to: CGPoint(x: startX, y: centerY))
        path.addLine(to: CGPoint(x: endX, y: centerY))
        return path
    }
}

struct HorizontalLinePlanView: View {
    let stops: [String]?
    let currentLegIndex: Int?
    let progress: Double?
    let lineColor: String?

    private func readableTrackLabelColor(hex: String?) -> Color {
        guard let hex else { return .blue }
        let cleanHex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleanHex.count == 6 else { return Color(hex: hex) }
        var int: UInt64 = 0
        Scanner(string: cleanHex).scanHexInt64(&int)
        let r = Double((int >> 16) & 0xFF) / 255.0
        let g = Double((int >> 8) & 0xFF) / 255.0
        let b = Double(int & 0xFF) / 255.0
        let luminance = 0.299 * r + 0.587 * g + 0.114 * b
        if luminance < 0.35 {
            // Éclaircir les couleurs de lignes foncées (ex: M14, Transilien H) pour garantir le contraste sur fond noir
            return Color(
                red: r + (1.0 - r) * 0.55,
                green: g + (1.0 - g) * 0.55,
                blue: b + (1.0 - b) * 0.55
            )
        }
        return Color(hex: hex)
    }

    var body: some View {
        guard let stops = stops, stops.count >= 2 else {
            return AnyView(EmptyView())
        }
        
        let totalStops = stops.count
        let legIndex = min(max(0, currentLegIndex ?? 0), totalStops - 1)
        let prog = min(max(0.0, progress ?? 0.0), 1.0)
        
        // Track color
        let trackColor = lineColor.map { Color(hex: $0) } ?? Color.blue
        let destinationLabelColor = readableTrackLabelColor(hex: lineColor)
        
        let currentStopName = stops[safe: legIndex] ?? stops.first ?? ""
        let destinationStopName = stops.last ?? ""

        let dotSize: CGFloat = totalStops > 8 ? 6 : 8
        let indicatorSize: CGFloat = 12
        let step = CGFloat(totalStops - 1)
        // Marge latérale concentrique évitant tout chevauchement avec les bords arrondis
        let sideMargin: CGFloat = 8

        return AnyView(
            VStack(spacing: 6) {
                // Line track and station dots
                GeometryReader { geo in
                    let startX = sideMargin
                    let endX = max(startX, geo.size.width - sideMargin)
                    let usableWidth = endX - startX
                    let activeFraction = min(max(0.0, (CGFloat(legIndex) + CGFloat(prog)) / step), 1.0)
                    let userX = startX + usableWidth * activeFraction
                    let centerY = geo.size.height / 2

                    ZStack {
                        // 1. Ligne de fond (dimmée) : embouts ronds parfaitement concentriques sur startX et endX
                        TrackLineShape(startX: startX, endX: endX, centerY: centerY)
                            .stroke(Color.white.opacity(0.22), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        
                        // 2. Ligne active (pleine couleur) : reliée concentriquement de startX jusqu'au point userX
                        if userX > startX {
                            TrackLineShape(startX: startX, endX: userX, centerY: centerY)
                                .stroke(trackColor, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        }
                        
                        // 3. Nœuds de stations : premier arrêt concentrique à startX, dernier arrêt concentrique à endX
                        ForEach(0..<totalStops, id: \.self) { index in
                            let dotCenter = startX + (CGFloat(index) / step) * usableWidth
                            Circle()
                                .fill(index <= legIndex ? trackColor : Color.gray.opacity(0.6))
                                .frame(width: dotSize, height: dotSize)
                                .overlay(
                                    Circle()
                                        .stroke(Color.black, lineWidth: 1.5)
                                )
                                .position(x: dotCenter, y: centerY)
                        }
                        
                        // 4. Point indicateur temps réel lumineux concentrique sur userX
                        Circle()
                            .fill(Color.white)
                            .frame(width: indicatorSize, height: indicatorSize)
                            .shadow(color: trackColor.opacity(0.95), radius: 4)
                            .overlay(
                                Circle()
                                    .stroke(trackColor, lineWidth: 2.5)
                            )
                            .overlay(
                                Circle()
                                    .fill(trackColor)
                                    .frame(width: 3.5, height: 3.5)
                            )
                            .position(x: userX, y: centerY)
                    }
                }
                .frame(height: 14)
                
                // Labels sous la timeline alignés concentriquement avec les arrêts extrêmes
                HStack(spacing: 12) {
                    Text(currentStopName)
                        .font(LiveActivityFont.font(size: 10, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    Text(destinationStopName)
                        .font(LiveActivityFont.font(size: 10, weight: .semibold))
                        .foregroundColor(destinationLabelColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, sideMargin)
            }
        )
    }
}

// Helper array extension for safe indexing
extension Array {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

private extension NavigationActivityAttributes.ContentState {
    static var walkingToStation: NavigationActivityAttributes.ContentState {
        NavigationActivityAttributes.ContentState(
            currentInstruction: "Marcher vers Châtelet",
            nextDepartures: ["3 min", "6 min", "10 min"],
            lineName: "14",
            direction: "Aéroport d'Orly",
            lineColor: "662483",
            textColor: "FFFFFF",
            remainingTime: "4 min",
            progress: 0.0,
            stops: [
                "Châtelet",
                "Gare de Lyon",
                "Bercy",
                "Cour Saint-Émilion",
                "Bibliothèque François Mitterrand",
                "Olympiades"
            ],
            currentLegIndex: 0
        )
    }

    static var waitingAtStation: NavigationActivityAttributes.ContentState {
        NavigationActivityAttributes.ContentState(
            currentInstruction: "Prendre la ligne A",
            nextDepartures: ["2 min", "8 min"],
            lineName: "A",
            direction: "Marne-la-Vallée – Chessy",
            lineColor: "E3051C",
            textColor: "FFFFFF",
            remainingTime: nil,
            progress: 0.0,
            stops: [
                "Châtelet – Les Halles",
                "Gare de Lyon",
                "Nation",
                "Vincennes",
                "Val de Fontenay",
                "Noisy-le-Grand – Mont d'Est",
                "Torcy",
                "Val d'Europe",
                "Marne-la-Vallée – Chessy"
            ],
            currentLegIndex: 0
        )
    }

    static var onBoard: NavigationActivityAttributes.ContentState {
        NavigationActivityAttributes.ContentState(
            currentInstruction: "Prochain : Gare de Lyon",
            nextDepartures: [],
            lineName: "T3a",
            direction: "Pont du Garigliano",
            lineColor: "F28E42",
            textColor: "FFFFFF",
            remainingTime: "14:22",
            progress: 0.45,
            stops: [
                "Porte de Vincennes",
                "Alexandra David-Néel",
                "Montempoivre",
                "Porte Dorée",
                "Porte de Charenton",
                "Baron Le Roy",
                "Avenue de France",
                "Maryse Bastié",
                "Porte d'Ivry",
                "Porte de Choisy"
            ],
            currentLegIndex: 3
        )
    }

    static var walkingToDestination: NavigationActivityAttributes.ContentState {
        NavigationActivityAttributes.ContentState(
            currentInstruction: "Marcher vers Tour Eiffel – Champ de Mars",
            nextDepartures: [],
            lineName: nil,
            direction: nil,
            lineColor: nil,
            textColor: nil,
            remainingTime: "6 min",
            progress: nil,
            stops: nil,
            currentLegIndex: nil
        )
    }
}

#Preview("Navigation — Lock Screen", as: .content, using: NavigationActivityAttributes(destinationName: "Aéroport d'Orly")) {
    NavigationActivityWidget()
} contentStates: {
    NavigationActivityAttributes.ContentState.walkingToStation
    NavigationActivityAttributes.ContentState.waitingAtStation
    NavigationActivityAttributes.ContentState.onBoard
    NavigationActivityAttributes.ContentState.walkingToDestination
}

#Preview("Navigation — DI Expanded", as: .dynamicIsland(.expanded), using: NavigationActivityAttributes(destinationName: "Aéroport d'Orly")) {
    NavigationActivityWidget()
} contentStates: {
    NavigationActivityAttributes.ContentState.walkingToStation
    NavigationActivityAttributes.ContentState.waitingAtStation
    NavigationActivityAttributes.ContentState.onBoard
    NavigationActivityAttributes.ContentState.walkingToDestination
}

#Preview("Navigation — DI Compact", as: .dynamicIsland(.compact), using: NavigationActivityAttributes(destinationName: "Aéroport d'Orly")) {
    NavigationActivityWidget()
} contentStates: {
    NavigationActivityAttributes.ContentState.walkingToStation
    NavigationActivityAttributes.ContentState.waitingAtStation
    NavigationActivityAttributes.ContentState.onBoard
    NavigationActivityAttributes.ContentState.walkingToDestination
}

#Preview("Navigation — DI Minimal", as: .dynamicIsland(.minimal), using: NavigationActivityAttributes(destinationName: "Aéroport d'Orly")) {
    NavigationActivityWidget()
} contentStates: {
    NavigationActivityAttributes.ContentState.walkingToStation
    NavigationActivityAttributes.ContentState.waitingAtStation
    NavigationActivityAttributes.ContentState.onBoard
    NavigationActivityAttributes.ContentState.walkingToDestination
}
