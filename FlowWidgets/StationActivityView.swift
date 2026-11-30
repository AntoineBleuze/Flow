import SwiftUI
import ActivityKit
import WidgetKit
import AppIntents

struct StationActivityView: View {
    let stationName: String
    let lineName: String
    let direction: String
    let nextDepartures: [String]
    let lineColor: String
    let textColor: String
    var isStale: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(stationName)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)

                    Text("vers \(direction)")
                        .font(.subheadline)
                        .foregroundStyle(Color.white.opacity(0.72))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .layoutPriority(1)

                Spacer(minLength: 8)

                HStack(spacing: 10) {
                    // Interactive refresh button
                    Button(intent: RefreshDeparturesIntent()) {
                        Image(systemName: "bolt.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.pink)
                            .frame(width: 36, height: 36)
                            .background(Color.white.opacity(0.14))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)

                    WidgetLineLogo(
                        lineName: lineName,
                        lineColor: lineColor,
                        textColor: textColor,
                        size: 44
                    )
                }
            }

            Rectangle()
                .fill(Color.white.opacity(0.14))
                .frame(height: 0.5)

            HStack(alignment: .lastTextBaseline) {
                HStack(spacing: 6) {
                    Text("Prochains départs")
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.68))

                    if isStale {
                        Text("Obsolète")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                }

                Spacer()

                if nextDepartures.isEmpty {
                    Text("--")
                        .font(.system(size: 24, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white.opacity(0.45))
                        .monospacedDigit()
                } else {
                    HStack(spacing: 16) {
                        ForEach(nextDepartures.prefix(2), id: \.self) { departure in
                            Text(departure)
                                .font(.system(size: 28, weight: .bold, design: .rounded))
                                .foregroundStyle(.green)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                    }
                    .opacity(isStale ? 0.55 : 1.0)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(Color(white: 0.10).opacity(0.92))
    }
}
