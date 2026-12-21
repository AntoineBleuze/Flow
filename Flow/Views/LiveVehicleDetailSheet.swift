import CoreLocation
import SwiftUI

/// Fiche temps réel d'un train, métro, tramway, câble ou bus sélectionné sur la carte,
/// alignée visuellement sur `ImmersiveNavigationView` et `TransitLineStopsTimelineView`.
struct LiveVehicleDetailSheet: View {
    let initialVehicle: LiveVehicle
    var onDismiss: (() -> Void)? = nil

    @ObservedObject private var coordinator = NavigationCoordinator.shared
    @ObservedObject private var trafficService = TrafficService.shared
    @ObservedObject private var preferences = UserPreferencesManager.shared

    @State private var enrichedVehicle: LiveVehicle? = nil
    @State private var cachedStops: [LiveVehicleStopProgress] = []
    @State private var cachedFormattedStopTimes: [String] = []
    @State private var cachedTrafficLine: TransportLine? = nil
    @State private var cachedAffluence: EstimatedAffluence? = nil
    @State private var showPassedStops: Bool = false
    @State private var isLoadingLinePreview: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.duoPosture) private var duoPosture
    @Environment(\.dismiss) private var dismiss

    private var activeVehicle: LiveVehicle {
        enrichedVehicle ?? initialVehicle
    }

    private var lineColor: Color {
        Color(hex: activeVehicle.colorHex)
    }

    private var readableLineColor: Color {
        FlowTheme.readableColor(lineColor, for: colorScheme)
    }

    private var liveGreenColor: Color {
        FlowTheme.liveGreen(for: colorScheme)
    }

    private var mutedTextColor: Color {
        FlowTheme.secondaryText(for: colorScheme)
    }

    private func resolveTrafficLine() -> TransportLine? {
        let code = activeVehicle.lineCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return trafficService.lines.first { line in
            let sameType = line.type == activeVehicle.transportType
                || (activeVehicle.transportType == .train && line.type == .transilien)
                || (activeVehicle.transportType == .transilien && line.type == .train)
            guard sameType else { return false }
            let candidate = line.lineId.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            return candidate == code || candidate == "T\(code)" || "T\(candidate)" == code
        }
    }

    private var lineDisplayTitle: String {
        let upper = activeVehicle.lineCode.uppercased()
        switch activeVehicle.transportType {
        case .metro:
            let label = CityCharter.displayLabel(lineId: activeVehicle.lineCode, type: .metro, city: activeVehicle.cityId)
            return "Métro \(label)"
        case .rer:
            return "RER \(activeVehicle.lineCode)"
        case .transilien:
            return "Transilien \(activeVehicle.lineCode)"
        case .train:
            if upper == "TGV" || upper == "INOUI" || upper == "TGV INOUI" {
                return activeVehicle.missionCode.map { "TGV INOUI \($0)" } ?? "TGV INOUI"
            }
            if upper == "OUIGO" {
                return activeVehicle.missionCode.map { "OUIGO \($0)" } ?? "OUIGO"
            }
            if upper == "IC" || upper.hasPrefix("INTERCIT") {
                return activeVehicle.missionCode.map { "Intercités \($0)" } ?? "Intercités"
            }
            if upper == "TER" || upper.hasPrefix("TER") {
                return activeVehicle.missionCode.map { "TER \($0)" } ?? "TER"
            }
            return activeVehicle.cityId == .paris ? "Transilien \(activeVehicle.lineCode)" : "Train \(activeVehicle.lineCode)"
        case .tram:
            let label = CityCharter.displayLabel(lineId: activeVehicle.lineCode, type: .tram, city: activeVehicle.cityId)
            return label.uppercased().hasPrefix("T") || activeVehicle.cityId != .paris ? "Tram \(label)" : "Tram T\(label)"
        case .cable:
            if activeVehicle.cityId == .lyon {
                return "Funiculaire \(activeVehicle.lineCode)"
            }
            if activeVehicle.cityId == .toulouse {
                return "Téléo"
            }
            return "Câble \(activeVehicle.lineCode)"
        case .bus:
            return "Bus \(activeVehicle.lineCode)"
        }
    }

    var body: some View {
        GlassEffectContainer(spacing: 0.0) {
            VStack(spacing: 0) {
                headerNavBar

                if let tLine = cachedTrafficLine, tLine.status != .normal {
                    disruptionBanner(for: tLine)
                }

                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 0) {
                        // Point d'origine de la course (style departurePointRow)
                        originPointRow

                        // Bloc principal de la ligne (style publicTransportStepView)
                        vehicleLineSectionView

                        // Terminus (style arrivalPointRow)
                        terminusPointRow
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 96)
                }
                .scrollContentBackground(.hidden)
            }
        }
        .liquidGlassSheet()
        .liquidGlassBackground()
        .onChange(of: trafficService.lastUpdateTime) { _, _ in
            cachedTrafficLine = resolveTrafficLine()
        }
        .task(id: initialVehicle.id) {
            enrichedVehicle = nil
            showPassedStops = false
            cachedTrafficLine = resolveTrafficLine()
            reloadStaticTripData(for: initialVehicle)

            let updated = await LiveVehiclePositionService.shared.enrichWithSIRI(
                for: initialVehicle,
                forceRefresh: true
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.enrichedVehicle = updated
                self.cachedTrafficLine = self.resolveTrafficLine()
                self.reloadStaticTripData(for: updated)
                if coordinator.selectedLiveVehicle?.id == updated.id {
                    coordinator.selectedLiveVehicle = updated
                }
            }

            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled else { break }

                let (baseVehicle, nextStop) = await MainActor.run {
                    (self.activeVehicle, self.computeLiveState(at: Date()).nextStopName)
                }
                let refreshed = await LiveVehiclePositionService.shared.enrichWithSIRI(
                    for: baseVehicle,
                    overrideNextStopName: nextStop,
                    forceRefresh: true
                )
                guard !Task.isCancelled else { break }
                await MainActor.run {
                    self.enrichedVehicle = refreshed
                    self.cachedTrafficLine = self.resolveTrafficLine()
                    self.reloadStaticTripData(for: refreshed)
                    if coordinator.selectedLiveVehicle?.id == refreshed.id {
                        coordinator.selectedLiveVehicle = refreshed
                    }
                }
            }
        }
    }

    // MARK: - État temps réel 1 Hz pour les libellés & état courant

    private struct LiveProgressState {
        let currentSegmentIndex: Int
        let segmentProgress: Double
        let isAtStation: Bool
        let previousStopName: String
        let nextStopName: String
        let secondsToNextStop: Int
        let remainingStopsCount: Int
        let remainingMinutesToTerminus: Int
        let terminusDate: Date?
        let estimatedSpeedKmh: Int?
        let statusPhrase: String
    }

    private func reloadStaticTripData(for vehicle: LiveVehicle) {
        let now = Date()
        if let detail = LiveVehiclePositionService.shared.tripDetail(for: vehicle, at: now) {
            cachedStops = detail.stops
            cachedFormattedStopTimes = detail.stops.map { DateFormat.shortTime.string(from: $0.estimatedDate) }
        } else {
            cachedStops = []
            cachedFormattedStopTimes = []
        }
        cachedAffluence = CrowdAffluenceService.shared.estimateAffluence(
            lineCode: vehicle.lineCode,
            transportType: vehicle.transportType,
            direction: vehicle.terminusName,
            stationName: vehicle.nextStopName,
            date: now
        )
    }

    private func computeLiveState(at now: Date) -> LiveProgressState {
        guard cachedStops.count >= 2 else {
            return LiveProgressState(
                currentSegmentIndex: 0,
                segmentProgress: activeVehicle.segmentProgress,
                isAtStation: activeVehicle.isAtStation,
                previousStopName: activeVehicle.previousStopName,
                nextStopName: activeVehicle.nextStopName,
                secondsToNextStop: activeVehicle.secondsToNextStop,
                remainingStopsCount: 1,
                remainingMinutesToTerminus: max(1, Int(ceil(Double(activeVehicle.secondsToNextStop) / 60.0))),
                terminusDate: nil,
                estimatedSpeedKmh: activeVehicle.estimatedSpeedKmh,
                statusPhrase: activeVehicle.liveStatusPhrase
            )
        }

        let hasLiveStops = LiveVehiclePositionService.shared.hasLiveJourneyStops(forVehicleId: activeVehicle.id, at: now)
        let smoothedDelay = hasLiveStops ? nil : LiveVehiclePositionService.shared.currentSmoothedDelay(forVehicleId: activeVehicle.id, at: now)
        let bakedDelay = Double(activeVehicle.delaySeconds ?? 0)
        let effectiveNow = smoothedDelay.map { now.addingTimeInterval(bakedDelay - $0) } ?? now

        // Trouver le segment actif et l'arrêt à quai exact à l'instant `effectiveNow`
        // (logique alignée sur LiveVehiclePositionService.buildVehiclesFromServerLiveTrains)
        let activeIndices = cachedStops.indices.filter { !cachedStops[$0].isCancelled }
        func arrDate(_ i: Int) -> Date {
            cachedStops[i].arrivalDate ?? cachedStops[i].estimatedDate
        }
        func depDate(_ i: Int) -> Date {
            cachedStops[i].estimatedDate
        }

        var segIdx = activeIndices.first ?? 0
        var nextIdx = activeIndices.count >= 2 ? activeIndices[1] : segIdx
        var atPlatformPos: Int? = nil

        if let firstPos = activeIndices.first, effectiveNow < arrDate(firstPos) {
            atPlatformPos = 0
        } else if let lastPos = activeIndices.last, effectiveNow >= depDate(lastPos) {
            atPlatformPos = max(0, activeIndices.count - 1)
        } else if activeIndices.count >= 2 {
            for pos in 0..<activeIndices.count {
                let i = activeIndices[pos]
                if effectiveNow >= arrDate(i) && effectiveNow < depDate(i) {
                    atPlatformPos = pos
                    break
                }
                if pos < activeIndices.count - 1 {
                    let iNext = activeIndices[pos + 1]
                    if effectiveNow >= depDate(i) && effectiveNow <= arrDate(iNext) {
                        segIdx = i
                        nextIdx = iNext
                        break
                    }
                }
            }
        }

        let totalSeg: Double
        let elapsed: Double
        let hasExplicitDwell: Bool
        if let platPos = atPlatformPos, !activeIndices.isEmpty {
            if platPos == activeIndices.count - 1 {
                segIdx = activeIndices.count >= 2 ? activeIndices[activeIndices.count - 2] : activeIndices[platPos]
                nextIdx = activeIndices[platPos]
                totalSeg = max(15.0, arrDate(nextIdx).timeIntervalSince(depDate(segIdx)))
                elapsed = totalSeg
                hasExplicitDwell = true
            } else {
                segIdx = activeIndices[platPos]
                nextIdx = activeIndices[min(activeIndices.count - 1, platPos + 1)]
                totalSeg = max(15.0, arrDate(nextIdx).timeIntervalSince(depDate(segIdx)))
                elapsed = min(0.0, effectiveNow.timeIntervalSince(depDate(segIdx)))
                hasExplicitDwell = true
            }
        } else {
            totalSeg = max(15.0, arrDate(nextIdx).timeIntervalSince(depDate(segIdx)))
            elapsed = effectiveNow.timeIntervalSince(depDate(segIdx))
            hasExplicitDwell = hasLiveStops && ((depDate(segIdx) > arrDate(segIdx)) || (depDate(nextIdx) > arrDate(nextIdx)))
        }

        let prevStop = cachedStops[segIdx]
        let nextStop = cachedStops[nextIdx]

        let segMetrics = LiveVehiclePositionService.shared.estimatedSegmentMetrics(
            lineCode: activeVehicle.lineCode,
            transportType: activeVehicle.transportType,
            from: prevStop.coordinate,
            to: nextStop.coordinate
        )
        let motion = LiveVehiclePositionService.trapezoidalMotionState(
            segmentMeters: segMetrics.meters,
            durationSeconds: totalSeg,
            elapsedSeconds: elapsed,
            transportType: activeVehicle.transportType,
            lineCode: activeVehicle.lineCode,
            hasExplicitDwell: hasExplicitDwell,
            departureStationName: prevStop.stopName,
            arrivalStationName: nextStop.stopName,
            sinuosityRatio: segMetrics.sinuosity
        )
        let travelT = motion.travelT
        let isAtStation = motion.isAtStation
        let speedKmh = motion.speedKmh

        let remainingSecs = max(0, Int(nextStop.estimatedDate.timeIntervalSince(effectiveNow).rounded()))
        let terminusDate = cachedStops.last?.estimatedDate
        let remainingMinsToTerminus = terminusDate.map { max(0, Int(ceil($0.timeIntervalSince(effectiveNow) / 60.0))) } ?? 0
        let remainingStops = max(0, cachedStops.count - 1 - segIdx)
        let nextDwellSecs = LiveVehiclePositionService.expectedStationDwellSeconds(
            for: activeVehicle.transportType,
            lineCode: activeVehicle.lineCode,
            stationName: nextStop.stopName
        )

        let phrase = LiveVehicle.formatStationStatusPhrase(
            segmentProgress: travelT,
            isAtStation: isAtStation,
            previousStopName: prevStop.stopName,
            nextStopName: nextStop.stopName,
            departureSecondsRemaining: motion.departureRemainingSeconds,
            nextStopDwellSeconds: nextDwellSecs
        )

        return LiveProgressState(
            currentSegmentIndex: segIdx,
            segmentProgress: travelT,
            isAtStation: isAtStation,
            previousStopName: prevStop.stopName,
            nextStopName: nextStop.stopName,
            secondsToNextStop: remainingSecs,
            remainingStopsCount: remainingStops,
            remainingMinutesToTerminus: remainingMinsToTerminus,
            terminusDate: terminusDate,
            estimatedSpeedKmh: speedKmh,
            statusPhrase: phrase
        )
    }

    // MARK: - En-tête compact style ImmersiveNavigationView

    @ViewBuilder
    private var headerNavBar: some View {
        let isFollowing = coordinator.isFollowingLiveVehicle

        let followButton = Button(action: {
            preferences.triggerHapticImpact()
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                coordinator.isFollowingLiveVehicle.toggle()
            }
        }) {
            Image(systemName: isFollowing ? "location.fill" : "location")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(isFollowing ? FlowTheme.contrastTextColor(forColor: lineColor) : .primary)
                .frame(width: 36, height: 36)
                .background(isFollowing ? lineColor : Color.clear, in: Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .accessibilityLabel(isFollowing ? "Arrêter le suivi" : "Suivre ce train")

        let viewLineButton = Button(action: {
            preferences.triggerHapticImpact()
            openFullLinePreview(for: activeVehicle)
        }) {
            Image(systemName: "map.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.primary)
                .symbolEffect(.pulse, isActive: isLoadingLinePreview)
                .frame(width: 36, height: 36)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .liquidGlassLoadingCircleBorder(isLoading: isLoadingLinePreview)
        .disabled(isLoadingLinePreview)
        .accessibilityLabel("Voir la ligne")

        let closeButton = LiquidGlassCircleButton(icon: "xmark", size: 36, iconSize: 14, iconWeight: .bold) {
            preferences.triggerHapticImpact()
            if let onDismiss {
                onDismiss()
            } else {
                coordinator.clearLiveVehicle()
                dismiss()
            }
        }
        .accessibilityLabel("Fermer")

        let titleBlock = TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let state = computeLiveState(at: context.date)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if let terminusText = cachedFormattedStopTimes.last {
                        Text("Terminus \(terminusText)")
                            .font(.system(.title3, design: .rounded))
                            .fontWeight(.bold)
                            .foregroundColor(.primary)
                    } else {
                        Text("Direction \(activeVehicle.terminusName)")
                            .font(.system(.title3, design: .rounded))
                            .fontWeight(.bold)
                            .foregroundColor(.primary)
                            .lineLimit(1)
                    }

                    Text("• \(state.remainingMinutesToTerminus) min")
                        .font(.system(.headline, design: .rounded))
                        .fontWeight(.bold)
                        .foregroundColor(readableLineColor)
                        .monospacedDigit()
                }

                HStack(spacing: 5) {
                    Circle()
                        .fill(activeVehicle.dataSource == .siriRealTimeCalibrated ? liveGreenColor : readableLineColor)
                        .frame(width: 6, height: 6)

                    let headerStatusText = state.isAtStation
                        ? state.statusPhrase
                        : "\(state.statusPhrase) • \(formattedCountdown(seconds: state.secondsToNextStop))"
                    Text(headerStatusText)
                        .font(.system(.caption, design: .rounded))
                        .foregroundColor(mutedTextColor)
                        .lineLimit(1)
                }
            }
        }

        HStack(alignment: .center, spacing: 8) {
            if preferences.handedness.isBackButtonTrailing {
                titleBlock
                Spacer(minLength: 6)
                followButton
                viewLineButton
                closeButton
            } else {
                closeButton
                titleBlock
                Spacer(minLength: 6)
                followButton
                viewLineButton
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, duoPosture == .unfoldedDualScreen ? 14 : 18)
        .padding(.bottom, 12)
    }

    // MARK: - Bandeau perturbation (affiché uniquement si trafic non normal)

    @ViewBuilder
    private func disruptionBanner(for tLine: TransportLine) -> some View {
        HStack(spacing: 8) {
            Image(systemName: tLine.status.icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(tLine.status.color)

            VStack(alignment: .leading, spacing: 1) {
                Text("\(tLine.status.description) sur \(lineDisplayTitle)")
                    .font(.system(.caption, design: .rounded).weight(.bold))
                    .foregroundColor(.primary)

                if let msg = tLine.message, !msg.isEmpty {
                    Text(msg.replacingOccurrences(of: "**", with: ""))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(tLine.status.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(tLine.status.color.opacity(0.32), lineWidth: 1)
        )
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    // MARK: - Origine & Terminus (style departurePointRow / arrivalPointRow)

    private var originPointRow: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 0) {
                Circle()
                    .fill(lineColor)
                    .frame(width: 14, height: 14)
                    .overlay(
                        Circle()
                            .stroke(Color.white, lineWidth: 2)
                    )
                    .shadow(color: lineColor.opacity(0.4), radius: 3)

                Rectangle()
                    .fill(lineColor)
                    .frame(width: 4, height: 22)
            }
            .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(activeVehicle.originName)
                    .font(.system(.subheadline, design: .rounded))
                    .fontWeight(.semibold)
                    .foregroundColor(.primary)
                    .lineLimit(1)

                if let firstTime = cachedFormattedStopTimes.first {
                    Text("Départ à \(firstTime)")
                        .font(.caption2)
                        .foregroundColor(mutedTextColor)
                }
            }
            .padding(.top, -2)

            Spacer()
        }
    }

    @ViewBuilder
    private var terminusPointRow: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 0) {
                Circle()
                    .fill(liveGreenColor)
                    .frame(width: 14, height: 14)
                    .overlay(
                        Image(systemName: "flag.fill")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundColor(FlowTheme.contrastTextColor(forColor: liveGreenColor))
                    )
                    .shadow(color: liveGreenColor.opacity(0.4), radius: 3)
            }
            .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(activeVehicle.terminusName)
                    .font(.system(.subheadline, design: .rounded))
                    .fontWeight(.bold)
                    .foregroundColor(.primary)
                    .lineLimit(1)

                if let terminusTime = cachedFormattedStopTimes.last {
                    Text("Arrivée au terminus à \(terminusTime)")
                        .font(.caption2)
                        .foregroundColor(mutedTextColor)
                }
            }
            .padding(.top, -2)

            Spacer()
        }
    }

    // MARK: - Section Ligne + Timeline Continue (style publicTransportStepView)

    @ViewBuilder
    private var vehicleLineSectionView: some View {
        HStack(alignment: .top, spacing: 14) {
            // Rail vertical gauche reliant l'origine au bloc ligne/timeline
            VStack(spacing: 0) {
                Rectangle()
                    .fill(lineColor)
                    .frame(width: 4)
                    .frame(maxHeight: .infinity)
            }
            .frame(width: 24)

            VStack(alignment: .leading, spacing: 10) {
                // Carte héroïque de la ligne (style exact d'ImmersiveNavigationView)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 10) {
                        LineIcon(
                            type: activeVehicle.transportType,
                            lineId: activeVehicle.lineCode,
                            size: 34,
                            customColor: lineColor,
                            cityId: activeVehicle.cityId
                        )

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(lineDisplayTitle)
                                    .font(.system(.subheadline, design: .rounded))
                                    .fontWeight(.bold)
                                    .foregroundColor(.primary)

                                let isRealTimeSource = activeVehicle.dataSource == .siriRealTimeCalibrated
                                let badgeBg = isRealTimeSource ? liveGreenColor : lineColor
                                Text(isRealTimeSource ? "TEMPS RÉEL" : "THÉORIQUE")
                                    .font(.system(size: 9, weight: .black))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(badgeBg)
                                    .foregroundColor(FlowTheme.contrastTextColor(forColor: badgeBg))
                                    .clipShape(Capsule())

                                if let mission = activeVehicle.missionCode, !mission.isEmpty {
                                    Text(mission)
                                        .font(.system(size: 10, weight: .black, design: .monospaced))
                                        .foregroundColor(readableLineColor)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(readableLineColor.opacity(colorScheme == .dark ? 0.18 : 0.14), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                .stroke(readableLineColor.opacity(colorScheme == .dark ? 0.45 : 0.35), lineWidth: 0.75)
                                        )
                                }
                            }

                            HStack(spacing: 5) {
                                Text("Direction \(activeVehicle.terminusName)")
                                    .font(.caption)
                                    .foregroundColor(mutedTextColor)
                                    .lineLimit(1)

                                if let mission = activeVehicle.missionCode, !mission.isEmpty,
                                   let summary = MissionCodeCatalog.routeSummary(
                                       forMission: mission,
                                       lineCode: activeVehicle.lineCode,
                                       type: activeVehicle.transportType
                                   ) {
                                    Text("• \(summary)")
                                        .font(.caption)
                                        .foregroundColor(mutedTextColor.opacity(0.95))
                                        .lineLimit(1)
                                }

                                if let platform = activeVehicle.platformName, !platform.isEmpty {
                                    Text("• Voie \(platform)")
                                        .font(.caption.weight(.bold))
                                        .foregroundColor(.primary)
                                }
                            }
                        }

                        Spacer(minLength: 4)

                        TimelineView(.periodic(from: .now, by: 1.0)) { context in
                            let state = computeLiveState(at: context.date)
                            VStack(alignment: .trailing, spacing: 1) {
                                Text(formattedShortTimer(seconds: state.secondsToNextStop))
                                    .font(.system(.subheadline, design: .rounded))
                                    .fontWeight(.bold)
                                    .foregroundColor(readableLineColor)
                                    .monospacedDigit()

                                if let delay = activeVehicle.delaySeconds, abs(delay) >= 60 {
                                    let mins = Int((Double(delay) / 60.0).rounded())
                                    Text(mins > 0 ? "+\(mins) min" : "\(mins) min")
                                        .font(.system(size: 10, weight: .bold, design: .rounded))
                                        .foregroundColor(mins > 0 ? FlowTheme.readableColor(.orange, for: colorScheme) : liveGreenColor)
                                }
                            }
                        }
                    }

                    // Métadonnées compactes (Affluence, Matériel, Composition si confirmée, Vitesse)
                    FlowLayout(spacing: 6) {
                        if let affluence = cachedAffluence {
                            AffluenceBadgeView(level: affluence.level)
                        }

                        if let stock = activeVehicle.rollingStockSummary, !stock.isEmpty {
                            compactInfoTag(icon: "tram.fill", text: stock)
                        }

                        if activeVehicle.composition != .unknown {
                            compositionTag(activeVehicle.composition)
                        }

                        TimelineView(.periodic(from: .now, by: 0.25)) { context in
                            let state = computeLiveState(at: context.date)
                            if let speed = state.estimatedSpeedKmh {
                                let label = (state.isAtStation || speed == 0) ? "0 km/h" : "~\(speed) km/h"
                                HStack(spacing: 4) {
                                    Image(systemName: "gauge.medium")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text(label)
                                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                                        .monospacedDigit()
                                        .contentTransition(.numericText())
                                        .animation(.linear(duration: 0.2), value: speed)
                                }
                                .foregroundColor(mutedTextColor)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.05),
                                    in: Capsule()
                                )
                            }
                        }
                    }
                }
                .padding(11)
                .background {
                    let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
                    ZStack {
                        if colorScheme == .dark {
                            cardShape.fill(Color.black.opacity(0.24))
                        }
                        cardShape.fill(lineColor.opacity(colorScheme == .dark ? 0.18 : 0.11))
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(readableLineColor.opacity(colorScheme == .dark ? 0.40 : 0.35), lineWidth: 1.5)
                )

                // Bouton d'expansion des arrêts déjà passés + timeline continue fluide (1 Hz texte + 20 Hz indicateur)
                if !cachedStops.isEmpty {
                    TimelineView(.periodic(from: .now, by: 1.0)) { context in
                        let state = computeLiveState(at: context.date)
                        VStack(alignment: .leading, spacing: 6) {
                            if state.currentSegmentIndex > 0 {
                                Button(action: {
                                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                        showPassedStops.toggle()
                                    }
                                }) {
                                    HStack(spacing: 6) {
                                        Text(showPassedStops
                                            ? "Masquer les \(state.currentSegmentIndex) arrêts passés (\(cachedStops.count) arrêts)"
                                            : "\(state.remainingStopsCount) arrêts restants • Voir les \(state.currentSegmentIndex) passés")
                                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                                        Image(systemName: showPassedStops ? "chevron.up" : "chevron.down")
                                            .font(.system(size: 10, weight: .bold))
                                    }
                                    .foregroundColor(readableLineColor)
                                    .padding(.vertical, 3)
                                }
                                .buttonStyle(.plain)
                            } else {
                                Text("\(cachedStops.count) arrêts • \(state.remainingMinutesToTerminus) min")
                                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                                    .foregroundColor(mutedTextColor)
                                    .padding(.vertical, 2)
                            }

                            LiveVehicleStopsTimelineView(
                                color: lineColor,
                                transportType: activeVehicle.transportType,
                                lineCode: activeVehicle.lineCode,
                                stops: cachedStops,
                                formattedTimes: cachedFormattedStopTimes,
                                currentSegmentIndex: state.currentSegmentIndex,
                                composition: activeVehicle.composition,
                                showPassedStops: showPassedStops,
                                onSelectStop: { stop in
                                    openStation(named: stop.stopName, near: stop.coordinate)
                                }
                            )
                        }
                        .padding(.leading, 4)
                    }
                }
            }
            .padding(.bottom, 16)
        }
    }

    @ViewBuilder
    private func compactInfoTag(icon: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(mutedTextColor)
            Text(text)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundColor(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.06)))
    }

    @ViewBuilder
    private func compositionTag(_ composition: VehicleComposition) -> some View {
        HStack(spacing: 5) {
            HStack(spacing: 1.5) {
                Capsule()
                    .fill(readableLineColor)
                    .frame(width: composition == .doubleUnit ? 7 : 11, height: 4)
                if composition == .doubleUnit {
                    Rectangle()
                        .fill(readableLineColor.opacity(0.75))
                        .frame(width: 2, height: 1.5)
                    Capsule()
                        .fill(readableLineColor)
                        .frame(width: 7, height: 4)
                }
            }
            Text(composition.displayLabel)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundColor(.primary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(readableLineColor.opacity(colorScheme == .dark ? 0.20 : 0.14)))
        .overlay(
            Capsule().stroke(readableLineColor.opacity(colorScheme == .dark ? 0.35 : 0.0), lineWidth: 0.75)
        )
    }

    // MARK: - Helpers & Navigation

    private func formattedCountdown(seconds: Int) -> String {
        if seconds <= 12 { return "Imminent" }
        if seconds < 60 { return "~\(seconds) s" }
        let mins = Int(ceil(Double(seconds) / 60.0))
        return "\(mins) min"
    }

    private func formattedShortTimer(seconds: Int) -> String {
        if seconds <= 12 { return "Imminent" }
        if seconds < 60 { return "\(seconds) s" }
        let mins = Int(ceil(Double(seconds) / 60.0))
        return "\(mins) min"
    }

    private func openFullLinePreview(for vehicle: LiveVehicle) {
        isLoadingLinePreview = true
        Task {
            let preview = await MapDataService.shared.buildFocusedLinePreview(
                lineName: vehicle.lineCode,
                type: vehicle.transportType,
                preferredColor: lineColor
            )
            await MainActor.run {
                isLoadingLinePreview = false
                if let preview {
                    coordinator.showLinePreview(preview)
                }
            }
        }
    }

    private func openStation(named name: String, near coordinate: CLLocationCoordinate2D) {
        let stations = MapDataService.shared.allStations
        let normTarget = CSANetworkData.normalizeName(name)
        let targetLoc = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)

        let match = stations
            .filter { station in
                let sNorm = CSANetworkData.normalizeName(station.name)
                return sNorm == normTarget || sNorm.contains(normTarget) || normTarget.contains(sNorm)
            }
            .min { a, b in
                let dA = CLLocation(latitude: a.latitude, longitude: a.longitude).distance(from: targetLoc)
                let dB = CLLocation(latitude: b.latitude, longitude: b.longitude).distance(from: targetLoc)
                return dA < dB
            }

        if let match {
            preferences.triggerHapticImpact()
            coordinator.selectedLiveVehicle = nil
            coordinator.isFollowingLiveVehicle = false
            coordinator.selectedStation = match
        }
    }
}

// MARK: - Timeline verticale continue fluide (indicateur isolé à 20 Hz, lignes statiques)

private struct LiveVehicleStopsTimelineView: View {
    let color: Color
    let transportType: TransportType
    let lineCode: String
    let stops: [LiveVehicleStopProgress]
    let formattedTimes: [String]
    let currentSegmentIndex: Int
    let composition: VehicleComposition
    let showPassedStops: Bool
    let onSelectStop: (LiveVehicleStopProgress) -> Void

    private let stopHeight: CGFloat = 40
    private let nodeSize: CGFloat = 8
    private let lineWidth: CGFloat = 4
    private let indicatorSize: CGFloat = 14

    private var visibleStartIndex: Int {
        showPassedStops ? 0 : min(currentSegmentIndex, max(0, stops.count - 1))
    }

    var body: some View {
        let startIdx = visibleStartIndex
        let count = max(0, stops.count - startIdx)
        if count == 0 {
            EmptyView()
        } else {
            let localCurrent = max(0, currentSegmentIndex - startIdx)
            let totalTrackHeight = max(0, CGFloat(count - 1) * stopHeight)
            let safeIdx = min(currentSegmentIndex, max(0, stops.count - 2))
            let prevStop = stops[safeIdx]
            let nextStop = stops[min(safeIdx + 1, stops.count - 1)]
            let prevDate = prevStop.estimatedDate
            let nextDate = nextStop.estimatedDate

            HStack(alignment: .top, spacing: 12) {
                // COLONNE TIMELINE CONTINUE (Track fond + Nœuds statiques + Indicateur 20 Hz isolé)
                ZStack(alignment: .top) {
                    if count > 1 {
                        Capsule()
                            .fill(color.opacity(0.25))
                            .frame(width: lineWidth, height: totalTrackHeight)
                            .offset(y: stopHeight / 2)
                    }

                    // Nœuds de stations
                    VStack(spacing: 0) {
                        ForEach(startIdx..<stops.count, id: \.self) { origIndex in
                            let stop = stops[origIndex]
                            let isPassed = origIndex < currentSegmentIndex
                            let isCurrentOrigin = (origIndex == currentSegmentIndex)
                            let nodeFill: Color = stop.isCancelled
                                ? .red.opacity(0.25)
                                : (isCurrentOrigin ? .white : (isPassed ? color.opacity(0.35) : color))
                            let nodeStroke: Color = stop.isCancelled ? .red : color

                            ZStack {
                                Circle()
                                    .fill(nodeFill)
                                    .frame(
                                        width: isCurrentOrigin ? nodeSize + 2 : nodeSize,
                                        height: isCurrentOrigin ? nodeSize + 2 : nodeSize
                                    )
                                    .overlay(
                                        Circle()
                                            .stroke(nodeStroke, lineWidth: isCurrentOrigin ? 2 : 1)
                                    )
                            }
                            .frame(width: 24, height: stopHeight)
                        }
                    }

                    // Seuls le segment actif et le point lumineux se mettent à jour à 20 Hz
                    let segMetrics = LiveVehiclePositionService.shared.estimatedSegmentMetrics(
                        lineCode: lineCode,
                        transportType: transportType,
                        from: prevStop.coordinate,
                        to: nextStop.coordinate
                    )
                    LiveVehicleTrackIndicatorView(
                        color: color,
                        transportType: transportType,
                        lineCode: lineCode,
                        composition: composition,
                        localCurrent: localCurrent,
                        visibleCount: count,
                        prevStopName: prevStop.stopName,
                        nextStopName: nextStop.stopName,
                        prevStopDate: prevDate,
                        nextStopDate: nextDate,
                        segmentMeters: segMetrics.meters,
                        sinuosityRatio: segMetrics.sinuosity,
                        stopHeight: stopHeight,
                        lineWidth: lineWidth,
                        indicatorSize: indicatorSize,
                        totalTrackHeight: totalTrackHeight
                    )
                }
                .frame(width: 24)

                // COLONNE DES STATIONS CLIQUABLES (Equatable : aucun re-rendu entre deux arrêts)
                EquatableView(
                    content: LiveVehicleStopsRowsView(
                        color: color,
                        stops: stops,
                        formattedTimes: formattedTimes,
                        visibleStartIndex: startIdx,
                        currentSegmentIndex: currentSegmentIndex,
                        showPassedStops: showPassedStops,
                        stopHeight: stopHeight,
                        onSelectStop: onSelectStop
                    )
                )
            }
        }
    }
}

private struct LiveVehicleTrackIndicatorView: View {
    let color: Color
    let transportType: TransportType
    let lineCode: String
    let composition: VehicleComposition
    let localCurrent: Int
    let visibleCount: Int
    let prevStopName: String
    let nextStopName: String
    let prevStopDate: Date
    let nextStopDate: Date
    let segmentMeters: Double
    let sinuosityRatio: Double
    let stopHeight: CGFloat
    let lineWidth: CGFloat
    let indicatorSize: CGFloat
    let totalTrackHeight: CGFloat

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0)) { context in
            let prog = segmentProgress(at: context.date)
            let continuousIndex = min(CGFloat(localCurrent) + CGFloat(prog), CGFloat(max(0, visibleCount - 1)))
            let activeTrackHeight = min(max(0, continuousIndex * stopHeight), totalTrackHeight)
            let indicatorY = continuousIndex * stopHeight + (stopHeight / 2) - (indicatorSize / 2)

            ZStack(alignment: .top) {
                if visibleCount > 1 && activeTrackHeight > 0 {
                    Capsule()
                        .fill(color)
                        .frame(width: lineWidth, height: activeTrackHeight)
                        .offset(y: stopHeight / 2)
                }

                liveIndicatorDot
                    .offset(y: indicatorY)
            }
            .frame(width: 24, alignment: .top)
        }
    }

    private func segmentProgress(at now: Date) -> Double {
        let totalSeg = max(1.0, nextStopDate.timeIntervalSince(prevStopDate))
        let elapsed = now.timeIntervalSince(prevStopDate)
        return LiveVehiclePositionService.trapezoidalMotionState(
            segmentMeters: segmentMeters,
            durationSeconds: totalSeg,
            elapsedSeconds: elapsed,
            transportType: transportType,
            lineCode: lineCode,
            departureStationName: prevStopName,
            arrivalStationName: nextStopName,
            sinuosityRatio: sinuosityRatio
        ).travelT
    }

    @ViewBuilder
    private var liveIndicatorDot: some View {
        if composition == .doubleUnit {
            VStack(spacing: 2) {
                Circle()
                    .fill(Color.white)
                    .frame(width: 9, height: 9)
                    .overlay(Circle().stroke(color, lineWidth: 2))
                Circle()
                    .fill(Color.white)
                    .frame(width: 9, height: 9)
                    .overlay(Circle().stroke(color, lineWidth: 2))
            }
            .shadow(color: color.opacity(0.9), radius: 6)
        } else {
            Circle()
                .fill(Color.white)
                .frame(width: indicatorSize, height: indicatorSize)
                .shadow(color: color.opacity(0.9), radius: 6)
                .overlay(
                    Circle()
                        .stroke(color, lineWidth: 2.5)
                )
                .overlay(
                    Circle()
                        .fill(color)
                        .frame(width: 4, height: 4)
                )
        }
    }
}

private struct LiveVehicleStopsRowsView: View, Equatable {
    let color: Color
    let stops: [LiveVehicleStopProgress]
    let formattedTimes: [String]
    let visibleStartIndex: Int
    let currentSegmentIndex: Int
    let showPassedStops: Bool
    let stopHeight: CGFloat
    let onSelectStop: (LiveVehicleStopProgress) -> Void

    @Environment(\.colorScheme) private var colorScheme

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.currentSegmentIndex == rhs.currentSegmentIndex
            && lhs.showPassedStops == rhs.showPassedStops
            && lhs.visibleStartIndex == rhs.visibleStartIndex
            && lhs.stops == rhs.stops
            && lhs.formattedTimes == rhs.formattedTimes
    }

    var body: some View {
        let readableColor = FlowTheme.readableColor(color, for: colorScheme)
        let liveGreen = FlowTheme.liveGreen(for: colorScheme)
        let readableRed = FlowTheme.readableColor(.red, for: colorScheme)
        let readableOrange = FlowTheme.readableColor(.orange, for: colorScheme)

        VStack(alignment: .leading, spacing: 0) {
            ForEach(visibleStartIndex..<stops.count, id: \.self) { origIndex in
                let stop = stops[origIndex]
                let isPassed = origIndex < currentSegmentIndex
                let isNext = stop.isNextStop || (!stop.isCancelled && origIndex == currentSegmentIndex + 1)
                let isLast = (origIndex == stops.count - 1)
                let timeLabel = origIndex < formattedTimes.count
                    ? formattedTimes[origIndex]
                    : DateFormat.shortTime.string(from: stop.estimatedDate)

                Button(action: {
                    onSelectStop(stop)
                }) {
                    HStack(spacing: 6) {
                        Text(stop.stopName)
                            .strikethrough(stop.isCancelled, color: readableRed)
                            .font(
                                .system(
                                    size: 13,
                                    weight: isNext ? .bold : (isLast ? .semibold : .medium),
                                    design: .rounded
                                )
                            )
                            .foregroundColor(
                                stop.isCancelled
                                    ? FlowTheme.secondaryText(for: colorScheme).opacity(0.85)
                                    : (isPassed ? FlowTheme.secondaryText(for: colorScheme).opacity(0.75) : .primary)
                            )
                            .lineLimit(1)

                        if stop.isCancelled {
                            Text("Supprimé")
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .foregroundColor(readableRed)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(readableRed.opacity(0.16), in: Capsule())
                        } else if isLast {
                            Text("TERMINUS")
                                .font(.system(size: 8, weight: .heavy))
                                .foregroundColor(liveGreen)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(liveGreen.opacity(0.16), in: Capsule())
                        } else if isNext {
                            Text("PROCHAIN")
                                .font(.system(size: 8, weight: .heavy))
                                .foregroundColor(readableColor)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(readableColor.opacity(0.16), in: Capsule())
                        }

                        Spacer()

                        if stop.isCancelled {
                            Text(timeLabel)
                                .strikethrough(true, color: readableRed.opacity(0.75))
                                .font(.system(size: 11, weight: .regular, design: .rounded))
                                .foregroundColor(FlowTheme.secondaryText(for: colorScheme).opacity(0.65))
                                .monospacedDigit()
                        } else if stop.delayMinutes > 0, let baseDate = stop.baseScheduledDate {
                            let oldTimeLabel = DateFormat.shortTime.string(from: baseDate)
                            VStack(alignment: .trailing, spacing: 0) {
                                HStack(spacing: 4) {
                                    Text(oldTimeLabel)
                                        .strikethrough(true, color: readableOrange)
                                        .font(.system(size: 10, weight: .regular, design: .rounded))
                                        .foregroundColor(readableOrange)
                                        .monospacedDigit()
                                    Text(timeLabel)
                                        .font(.system(size: 11, weight: .bold, design: .rounded))
                                        .foregroundColor(readableOrange)
                                        .monospacedDigit()
                                }
                                Text("+\(stop.delayMinutes) min")
                                    .font(.system(size: 9, weight: .bold, design: .rounded))
                                    .foregroundColor(readableOrange)
                                    .monospacedDigit()
                            }
                        } else {
                            let normalColor: Color = stop.isRealTime
                                ? (isPassed ? liveGreen.opacity(0.72) : liveGreen)
                                : (isNext ? .primary : FlowTheme.secondaryText(for: colorScheme))
                            Text(timeLabel)
                                .font(.system(size: 11, weight: (isNext || stop.isRealTime) ? .bold : .regular, design: .rounded))
                                .foregroundColor(normalColor)
                                .monospacedDigit()
                        }
                    }
                    .frame(height: stopHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}
