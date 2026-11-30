import ActivityKit
import WidgetKit
import SwiftUI
import AppIntents

struct StationActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: StationActivityAttributes.self) { context in
            // --- Lock Screen / Banner UI ---
            StationActivityView(
                stationName: context.attributes.stationName,
                lineName: context.state.lineName,
                direction: context.state.direction,
                nextDepartures: context.state.nextDepartures,
                lineColor: context.state.lineColor,
                textColor: context.state.textColor,
                isStale: context.isStale
            )
            .activityBackgroundTint(Color(white: 0.10).opacity(0.92))
            .activitySystemActionForegroundColor(.white)
            .environment(\.colorScheme, .dark)
            .widgetURL(URL(string: "flow://station"))
        } dynamicIsland: { context in
            DynamicIsland {
                // --- Expanded UI ---
                DynamicIslandExpandedRegion(.leading) {
                    WidgetLineLogo(
                        lineName: context.state.lineName,
                        lineColor: context.state.lineColor,
                        textColor: context.state.textColor,
                        size: 32
                    )
                    .padding(.leading, 8)
                    .padding(.top, 4)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    HStack(spacing: 8) {
                        Button(intent: RefreshDeparturesIntent()) {
                            Image(systemName: "bolt.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.pink)
                                .frame(width: 24, height: 24)
                                .background(Color.white.opacity(0.15))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)

                        if let first = context.state.nextDepartures.first {
                            Text(first)
                                .font(.system(size: 24, weight: .bold, design: .rounded))
                                .foregroundStyle(.green)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                                .opacity(context.isStale ? 0.55 : 1.0)
                        } else {
                            Text("--")
                                .font(.system(size: 22, weight: .bold, design: .rounded))
                                .foregroundStyle(Color.white.opacity(0.45))
                                .monospacedDigit()
                        }
                    }
                    .padding(.trailing, 8)
                    .padding(.top, 4)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    HStack(alignment: .bottom, spacing: 12) {
                        // Gauche : Station + Direction
                        VStack(alignment: .leading, spacing: 2) {
                            Text(context.attributes.stationName)
                                .font(.subheadline)
                                .fontWeight(.semibold)
                                .foregroundStyle(.white)
                                .lineLimit(1)

                            Text("vers \(context.state.direction)")
                                .font(.caption)
                                .foregroundStyle(Color.white.opacity(0.72))
                                .lineLimit(2)
                        }

                        Spacer(minLength: 8)

                        // Droite : Horaire suivant
                        if context.state.nextDepartures.count > 1 {
                            HStack(spacing: 4) {
                                Text("Suivant:")
                                    .font(.caption2)
                                    .foregroundStyle(Color.white.opacity(0.68))
                                Text(context.state.nextDepartures[1])
                                    .font(.caption)
                                    .fontWeight(.semibold)
                                    .foregroundStyle(.white)
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                            .opacity(context.isStale ? 0.55 : 1.0)
                        } else if context.isStale {
                            Text("Obsolète")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 4)
                    .padding(.bottom, 6)
                }

            } compactLeading: {
                // Logo de ligne centré (compatible pilule horizontale et verticale iPhone Duo)
                WidgetLineLogo(
                    lineName: context.state.lineName,
                    lineColor: context.state.lineColor,
                    textColor: context.state.textColor,
                    size: 20
                )
            } compactTrailing: {
                if let first = context.state.nextDepartures.first {
                    CompactTimeLabel(
                        text: first,
                        color: context.isStale ? Color.white.opacity(0.6) : .green
                    )
                } else {
                    CompactTimeLabel(
                        text: "--",
                        color: Color.white.opacity(0.55)
                    )
                }
            } minimal: {
                WidgetLineLogo(
                    lineName: context.state.lineName,
                    lineColor: context.state.lineColor,
                    textColor: context.state.textColor,
                    size: 16
                )
            }
            .widgetURL(URL(string: "flow://station"))
            .keylineTint(Color(hex: context.state.lineColor))
        }
    }
}

private extension StationActivityAttributes.ContentState {
    static var metro1: StationActivityAttributes.ContentState {
        StationActivityAttributes.ContentState(
            nextDepartures: ["2 min", "7 min", "12 min"],
            lineName: "1",
            direction: "La Défense",
            lineColor: "FFCD00",
            textColor: "000000"
        )
    }

    static var rerCLong: StationActivityAttributes.ContentState {
        StationActivityAttributes.ContentState(
            nextDepartures: ["< 1 min", "14 min"],
            lineName: "C",
            direction: "Saint-Quentin-en-Yvelines – Montigny-le-Bretonneux",
            lineColor: "FFCE00",
            textColor: "000000"
        )
    }

    static var tramT3a: StationActivityAttributes.ContentState {
        StationActivityAttributes.ContentState(
            nextDepartures: ["4 min", "11 min"],
            lineName: "T3a",
            direction: "Pont du Garigliano – Hôpital Européen Georges-Pompidou",
            lineColor: "F28E42",
            textColor: "FFFFFF"
        )
    }

    static var busEmpty: StationActivityAttributes.ContentState {
        StationActivityAttributes.ContentState(
            nextDepartures: [],
            lineName: "N122",
            direction: "Saint-Rémy-lès-Chevreuse",
            lineColor: "0064B0",
            textColor: "FFFFFF"
        )
    }
}

#Preview("Station — DI Expanded", as: .dynamicIsland(.expanded), using: StationActivityAttributes(stationName: "Châtelet – Les Halles")) {
    StationActivityWidget()
} contentStates: {
    StationActivityAttributes.ContentState.metro1
    StationActivityAttributes.ContentState.rerCLong
    StationActivityAttributes.ContentState.tramT3a
    StationActivityAttributes.ContentState.busEmpty
}

#Preview("Station — Lock Screen", as: .content, using: StationActivityAttributes(stationName: "Châtelet – Les Halles")) {
    StationActivityWidget()
} contentStates: {
    StationActivityAttributes.ContentState.metro1
    StationActivityAttributes.ContentState.rerCLong
    StationActivityAttributes.ContentState.tramT3a
    StationActivityAttributes.ContentState.busEmpty
}

#Preview("Station — DI Compact", as: .dynamicIsland(.compact), using: StationActivityAttributes(stationName: "Châtelet – Les Halles")) {
    StationActivityWidget()
} contentStates: {
    StationActivityAttributes.ContentState.metro1
    StationActivityAttributes.ContentState.rerCLong
    StationActivityAttributes.ContentState.tramT3a
    StationActivityAttributes.ContentState.busEmpty
}

#Preview("Station — DI Minimal", as: .dynamicIsland(.minimal), using: StationActivityAttributes(stationName: "Châtelet – Les Halles")) {
    StationActivityWidget()
} contentStates: {
    StationActivityAttributes.ContentState.metro1
    StationActivityAttributes.ContentState.rerCLong
    StationActivityAttributes.ContentState.tramT3a
    StationActivityAttributes.ContentState.busEmpty
}
