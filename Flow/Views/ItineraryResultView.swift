import Combine
import CoreLocation
import MapKit
import SwiftUI

/// Filtres pour trier les itinéraires
enum ItineraryFilter {
    case fastest
    case lessWalking
    case fewerTransfers
}

struct ItineraryResultView: View {
    let destination: MapStation?
    let currentLocation: CLLocationCoordinate2D?
    let initialStartStation: MapStation?
    let initialDate: Date?
    let initialIsArrivalTime: Bool?
    let initialIsAccessible: Bool?
    let onDismissOverride: (() -> Void)?

    init(
        destination: MapStation?,
        currentLocation: CLLocationCoordinate2D?,
        initialStartStation: MapStation? = nil,
        initialDate: Date? = nil,
        initialIsArrivalTime: Bool? = nil,
        initialIsAccessible: Bool? = nil,
        onDismissOverride: (() -> Void)? = nil
    ) {
        self.destination = destination
        self.currentLocation = currentLocation
        self.initialStartStation = initialStartStation
        self.initialDate = initialDate
        self.initialIsArrivalTime = initialIsArrivalTime
        self.initialIsAccessible = initialIsAccessible
        self.onDismissOverride = onDismissOverride
    }

    @State private var startStation: MapStation?
    @State private var endStation: MapStation?

    @State private var showStartPicker = false
    @State private var showEndPicker = false

    // Date/Time selection
    @State private var departureDate = Date()
    @State private var isArrivalTime = false  // false = départ, true = arrivée
    @State private var showDatePicker = false
    @State private var showTimePicker = false

    // Avoidance and Accessibility settings
    @State private var avoidedStations: [MapStation] = []
    @State private var avoidedLines: Set<String> = []
    @State private var avoidedModes: Set<String> = []
    @State private var isAccessible = false
    @AppStorage("simulateGPE") private var simulateGPE = false
    @State private var showAvoidOptions = false
    @State private var hasAppliedUserDefaults = false

    @StateObject private var viewModel = ItineraryViewModel()
    @ObservedObject private var preferences = UserPreferencesManager.shared
    @Environment(\.colorScheme) var colorScheme
    @EnvironmentObject var coordinator: NavigationCoordinator
    @Environment(\.dismiss) private var dismiss
    @Environment(\.duoPosture) private var duoPosture

    // Computed: max date = today + 7 days
    private var maxDate: Date {
        Calendar.current.date(byAdding: .day, value: 7, to: Date()) ?? Date()
    }

    // Filter selection
    @State private var selectedFilter: ItineraryFilter = .fastest



    private var customHeaderRow: some View {
        let backButton = LiquidGlassCircleButton(icon: "xmark", size: 32, iconSize: 13, iconWeight: .bold) {
            preferences.triggerHapticImpact()
            if let onDismissOverride {
                onDismissOverride()
            } else {
                dismiss()
            }
        }

        return HStack(alignment: .center) {
            if preferences.handedness.isBackButtonTrailing {
                Color.clear
                    .frame(width: 32, height: 32)
            } else {
                backButton
            }

            Spacer()

            HStack(spacing: 6) {
                AnimatedStationWordView(text: "Itinéraire", sequenceIndex: 0, size: 18)
            }

            Spacer()

            if preferences.handedness.isBackButtonTrailing {
                backButton
            } else {
                Color.clear
                    .frame(width: 32, height: 32)
            }
        }
        .padding(.horizontal)
        .padding(.top, 10)
        .padding(.bottom, 2)
    }

    private var mainContentView: some View {
        VStack(spacing: 0) {
            customHeaderRow
            headerSection
            resultsSection
        }
    }

    var body: some View {
        ZStack {
            mainContentView
        }
        .toolbar(.hidden, for: .navigationBar)
        .liquidGlassBackground()
        .onAppear {
            if !hasAppliedUserDefaults {
                let prefs = UserPreferencesManager.shared
                isAccessible = initialIsAccessible ?? prefs.defaultAccessibleRouting
                avoidedModes = prefs.avoidedTransportModes
                simulateGPE = prefs.simulateGPE
                if let initialDate {
                    departureDate = initialDate
                }
                if let initialIsArrivalTime {
                    isArrivalTime = initialIsArrivalTime
                }
                hasAppliedUserDefaults = true
            }
            setupInitialStations()
        }
        .onDisappear {
            if !coordinator.isAIPreviewActive {
                coordinator.previewJourney = nil
            }
        }
        .onChange(of: filteredJourneys.first?.id) { _, _ in
            guard let best = filteredJourneys.first else {
                if !coordinator.isAIPreviewActive {
                    coordinator.previewJourney = nil
                }
                return
            }
            if coordinator.previewJourney == nil || !filteredJourneys.contains(where: { $0.id == coordinator.previewJourney?.id }) {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    coordinator.previewJourney = best
                }
            }
        }
        .onChange(of: simulateGPE) { _, newValue in
            if preferences.simulateGPE != newValue {
                preferences.simulateGPE = newValue
            }
        }
        .modifier(ItineraryChangesModifier(
            startStationId: startStation?.id,
            endStationId: endStation?.id,
            departureDate: departureDate,
            isArrivalTime: isArrivalTime,
            avoidedStations: avoidedStations,
            avoidedLines: avoidedLines,
            avoidedModes: avoidedModes,
            isAccessible: isAccessible,
            simulateGPE: simulateGPE,
            onSearch: { searchItinerary() }
        ))
        .modifier(ItinerarySheetsModifier(
            showStartPicker: $showStartPicker,
            showEndPicker: $showEndPicker,
            showAvoidOptions: $showAvoidOptions,
            startStation: $startStation,
            endStation: $endStation,
            avoidedStations: $avoidedStations,
            avoidedLines: $avoidedLines,
            avoidedModes: $avoidedModes,
            isAccessible: $isAccessible,
            simulateGPE: $simulateGPE,
            currentLocation: currentLocation
        ))
    }

    // MARK: - Header Section

    private var activeOptionsCount: Int {
        (isAccessible ? 1 : 0) + avoidedModes.count + avoidedStations.count + avoidedLines.count
    }

    @ViewBuilder
    private var headerSection: some View {
        VStack(spacing: 8) {
            stationSelectionRow

            filterPicker
            quickOptionsBar

            if showDatePicker {
                datePickerView
            }

            if showTimePicker {
                timePickerView
            }
        }
        .padding(.horizontal)
        .padding(.top, 4)

        Divider()
            .background(Color.white.opacity(0.15))
            .padding(.top, 8)
    }

    private var stationSelectionRow: some View {
        HStack(spacing: 10) {
            VStack(spacing: 0) {
                // Start
                HStack(spacing: 8) {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 7))
                        .foregroundColor(.blue)
                        .frame(width: 20)

                    Button(action: { showStartPicker = true }) {
                        Text(startStation?.name ?? "Choisir un départ")
                            .font(.system(.subheadline, design: .rounded))
                            .fontWeight(.medium)
                            .lineLimit(1)
                            .foregroundColor(startStation == nil ? .blue : .primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)

                    Button(action: { setCurrentLocationAsStart() }) {
                        Image(systemName: "location.fill")
                            .font(.system(size: 13))
                            .foregroundColor(.blue)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)

                Divider().padding(.leading, 32)

                // End
                HStack(spacing: 8) {
                    Image(systemName: "mappin.circle.fill")
                        .font(.system(size: 14))
                        .foregroundColor(.red)
                        .frame(width: 20)

                    Button(action: { showEndPicker = true }) {
                        Text(endStation?.name ?? "Choisir une destination")
                            .font(.system(.subheadline, design: .rounded))
                            .fontWeight(.medium)
                            .lineLimit(1)
                            .foregroundColor(endStation == nil ? .gray : .primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
            }
            .background {
                RoundedRectangle(cornerRadius: LiquidGlassTheme.standardCornerRadius, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: LiquidGlassTheme.standardCornerRadius, style: .continuous)
                            .fill(LiquidGlassTheme.cardBackgroundTint(for: colorScheme))
                    )
            }
            .overlay(
                RoundedRectangle(cornerRadius: LiquidGlassTheme.standardCornerRadius, style: .continuous)
                    .strokeBorder(LiquidGlassTheme.specularBorder(for: colorScheme), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: LiquidGlassTheme.standardCornerRadius, style: .continuous))

            // Swap Button
            LiquidGlassCircleButton(icon: "arrow.up.arrow.down", size: 36, iconSize: 14, iconWeight: .semibold, foregroundColor: .blue) {
                swapStations()
            }
        }
    }

    private var filterPicker: some View {
        Picker("Filtre d'itinéraire", selection: $selectedFilter) {
            ForEach([ItineraryFilter.fastest, ItineraryFilter.lessWalking, ItineraryFilter.fewerTransfers], id: \.self) { filter in
                Text(filterTitle(filter)).tag(filter)
            }
        }
        .pickerStyle(.segmented)
    }

    private func filterTitle(_ filter: ItineraryFilter) -> String {
        switch filter {
        case .fastest: return "Rapide"
        case .lessWalking: return "Moins marcher"
        case .fewerTransfers: return "Direct"
        }
    }

    private var quickOptionsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                departureArrivalCapsule
                dateCapsule
                timeCapsule
                gpeCapsule
                optionsCapsule
            }
            .padding(.vertical, 2)
        }
    }

    private var departureArrivalCapsule: some View {
        Button(action: {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                isArrivalTime.toggle()
            }
        }) {
            HStack(spacing: 4) {
                Image(systemName: isArrivalTime ? "flag.checkered" : "arrow.up.right")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.blue)
                Text(isArrivalTime ? "Arrivée" : "Départ")
                    .font(.system(.caption, design: .rounded))
                    .fontWeight(.bold)
                    .foregroundColor(.primary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    private var dateCapsule: some View {
        Button(action: {
            withAnimation {
                showDatePicker.toggle()
                showTimePicker = false
                showAvoidOptions = false
            }
        }) {
            HStack(spacing: 4) {
                Image(systemName: "calendar")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(LiquidGlassTheme.liveGreen(for: colorScheme))
                Text(formatCompactDate(departureDate))
                    .font(.system(.caption, design: .rounded))
                    .fontWeight(.bold)
                    .foregroundColor(.primary)
                Image(systemName: showDatePicker ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    private var timeCapsule: some View {
        Button(action: {
            withAnimation {
                showTimePicker.toggle()
                showDatePicker = false
                showAvoidOptions = false
            }
        }) {
            HStack(spacing: 4) {
                Image(systemName: "clock")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.blue)
                Text(formatTimeOnly(departureDate))
                    .font(.system(.caption, design: .rounded))
                    .fontWeight(.bold)
                    .foregroundColor(.primary)
                Image(systemName: showTimePicker ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    @ViewBuilder
    private var gpeCapsule: some View {
        let content = HStack(spacing: 4) {
            Image(systemName: "sparkles")
                .font(.system(size: 11, weight: .bold))
            Text("GPE")
                .font(.system(.caption, design: .rounded))
                .fontWeight(.bold)
        }
        .foregroundColor(simulateGPE ? .purple : .primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)

        if simulateGPE {
            Button(action: {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                    simulateGPE.toggle()
                }
            }) {
                content
                    .background(Color.purple.opacity(0.18), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.purple.opacity(0.45), lineWidth: 1))
            }
            .buttonStyle(.plain)
        } else {
            Button(action: {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                    simulateGPE.toggle()
                }
            }) {
                content
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: Capsule())
        }
    }

    private var optionsCapsule: some View {
        Button(action: {
            withAnimation {
                showAvoidOptions.toggle()
                showDatePicker = false
                showTimePicker = false
            }
        }) {
            HStack(spacing: 4) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.blue)
                Text("Options")
                    .font(.system(.caption, design: .rounded))
                    .fontWeight(.bold)
                    .foregroundColor(.primary)
                if activeOptionsCount > 0 {
                    Text("\(activeOptionsCount)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.blue, in: Capsule())
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    private var datePickerView: some View {
        DatePicker(
            "",
            selection: $departureDate,
            in: Date()...maxDate,
            displayedComponents: [.date]
        )
        .datePickerStyle(.graphical)
        .labelsHidden()
    }

    private var timePickerView: some View {
        DatePicker(
            "",
            selection: $departureDate,
            displayedComponents: [.hourAndMinute]
        )
        #if os(macOS)
        .datePickerStyle(.compact)
        #else
        .datePickerStyle(.wheel)
        #endif
        .labelsHidden()
        .frame(height: 150)
    }

    private func formatDateOnly(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "fr_FR")
        formatter.dateFormat = "dd MMM yyyy"
        return formatter.string(from: date)
    }

    private func formatCompactDate(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Auj." }
        if calendar.isDateInTomorrow(date) { return "Dem." }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "fr_FR")
        formatter.dateFormat = "dd MMM"
        return formatter.string(from: date)
    }

    private func formatTimeOnly(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    // MARK: - Results Section

    @ViewBuilder
    private var resultsSection: some View {
        if viewModel.isLoading {
            Spacer()
            ProgressView("Recherche d'itinéraires...")
            Spacer()
        } else if let error = viewModel.errorMessage {
            Spacer()
            Text("Erreur : \(error)")
                .foregroundColor(.red)
                .padding()
            Spacer()
        } else if viewModel.journeys.isEmpty {
            Spacer()
            Text("Aucun itinéraire trouvé.")
                .foregroundColor(.gray)
                .padding()
            Spacer()
        } else {
            ScrollView {
                LazyVStack(spacing: 12) {
                    if let bestJourney = filteredJourneys.first {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 4) {
                                Image(systemName: "star.fill")
                                    .font(.caption)
                                    .foregroundColor(LiquidGlassTheme.warningMetricColor(for: colorScheme))
                                Text("MEILLEUR ITINÉRAIRE")
                                    .font(.caption)
                                    .fontWeight(.bold)
                                    .foregroundColor(LiquidGlassTheme.warningMetricColor(for: colorScheme))
                            }
                            .padding(.leading, 24)
                            .padding(.top, 4)
                            
                            JourneyRow(
                                journey: bestJourney,
                                isBestResult: true,
                                isSelected: coordinator.previewJourney?.id == bestJourney.id,
                                onAvoidLine: { lineId in
                                    avoidedLines.insert(lineId)
                                },
                                onTap: {
                                    selectJourney(bestJourney)
                                },
                                onSendToPhone: {
                                    sendJourneyToPhone(bestJourney)
                                }
                            )
                        }
                    }
                    
                    ForEach(filteredJourneys.dropFirst()) { journey in
                        VStack(spacing: 12) {
                            Divider()
                                .background(Color.white.opacity(0.15))
                                .padding(.horizontal, 24)
                            
                            JourneyRow(
                                journey: journey,
                                isBestResult: false,
                                isSelected: coordinator.previewJourney?.id == journey.id,
                                onAvoidLine: { lineId in
                                    avoidedLines.insert(lineId)
                                },
                                onTap: {
                                    selectJourney(journey)
                                },
                                onSendToPhone: {
                                    sendJourneyToPhone(journey)
                                }
                            )
                        }
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 100)
            }
            .scrollContentBackground(.hidden)
        }
    }

    private func selectJourney(_ journey: Journey) {
        preferences.triggerHapticImpact()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            coordinator.previewJourney = journey
            if duoPosture != .unfoldedDualScreen && coordinator.exploreSheetDetent == .large {
                coordinator.exploreSheetDetent = .medium
            }
        }
        #if os(macOS)
        if let payload = buildPayload(for: journey) {
            PlannedItineraryHandoffManager.shared.publishHandoff(for: payload)
        }
        #endif
    }

    private func sendJourneyToPhone(_ journey: Journey) {
        coordinator.previewJourney = journey
        if let payload = buildPayload(for: journey) {
            PlannedItineraryHandoffManager.shared.publishHandoff(for: payload)
            coordinator.itineraryToSendToPhone = payload
        }
    }

    private func buildPayload(for journey: Journey) -> PlannedItineraryPayload? {
        PlannedItineraryPayload.from(
            journey: journey,
            startStation: startStation,
            endStation: endStation ?? destination,
            plannedDate: departureDate,
            isArrivalTime: isArrivalTime,
            isAccessible: isAccessible
        )
    }

    private func formatDateTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private func setupInitialStations() {
        if startStation == nil {
            if let customStart = initialStartStation {
                startStation = customStart
            } else if let current = currentLocation {
                startStation = MapStation(
                    id: "MY_POSITION",
                    name: "Ma position",
                    coordinate: current,
                    platforms: [],
                    isHub: false,
                    mainType: .bus,
                    lines: []
                )
            }
        }

        if endStation == nil {
            endStation = destination
        }

        // Initial search if both set
        if startStation != nil && endStation != nil && viewModel.journeys.isEmpty {
            searchItinerary()
        }
    }

    private func swapStations() {
        let temp = startStation
        startStation = endStation
        endStation = temp
    }

    private func setCurrentLocationAsStart() {
        if let current = currentLocation {
            startStation = MapStation(
                id: "MY_POSITION",
                name: "Ma position",
                coordinate: current,
                platforms: [],
                isHub: false,
                mainType: .bus,
                lines: []
            )
        }
    }

    /// Journeys filtrés et triés selon le critère sélectionné
    private var filteredJourneys: [Journey] {
        let source = simulateGPE
            ? viewModel.journeys
            : viewModel.journeys.filter { !$0.usesGrandParisExpress }
        switch selectedFilter {
        case .fastest:
            return source.sorted { ($0.duration ?? 0) < ($1.duration ?? 0) }
        case .lessWalking:
            return source.sorted { walkingTime(for: $0) < walkingTime(for: $1) }
        case .fewerTransfers:
            return source.sorted { ($0.nb_transfers ?? 0) < ($1.nb_transfers ?? 0) }
        }
    }

    /// Calcule le temps de marche total pour un journey
    private func walkingTime(for journey: Journey) -> Int {
        guard let sections = journey.sections else { return 0 }
        return
            sections
            .filter { $0.type == "street_network" || $0.mode == "walking" || $0.type == "transfer" }
            .reduce(0) { $0 + ($1.duration ?? 0) }
    }

    private func searchItinerary() {
        guard let start = startStation, let end = endStation else {
            return
        }

        print("🚀 Recherche itinéraire de \(start.name) à \(end.name) (GPE: \(simulateGPE))")
        print("📍 De: \(start.coordinate.latitude),\(start.coordinate.longitude)")
        print("📍 À: \(end.coordinate.latitude),\(end.coordinate.longitude)")
        print("🕐 Date: \(departureDate) - Type: \(isArrivalTime ? "Arrivée" : "Départ")")

        var forbiddenUris: [String] = []
        for station in avoidedStations {
            if station.id != "MY_POSITION" {
                if station.id.hasPrefix("stop_area:") {
                    forbiddenUris.append(station.id)
                } else {
                    forbiddenUris.append("stop_area:\(station.id)")
                }
            }
        }
        for lineId in avoidedLines {
            forbiddenUris.append(lineId)
        }
        for modeId in avoidedModes {
            forbiddenUris.append(modeId)
        }

        viewModel.searchItinerary(
            from: start.coordinate,
            to: end,
            date: departureDate,
            isArrival: isArrivalTime,
            forbiddenUris: forbiddenUris,
            isAccessible: isAccessible,
            simulateGPE: simulateGPE,
            avoidedStations: avoidedStations,
            avoidedLines: avoidedLines,
            avoidedModes: avoidedModes
        )
    }
}

// MARK: - ViewModel
class ItineraryViewModel: ObservableObject {
    @Published var journeys: [Journey] = []
    @Published var isLoading = false
    @Published var errorMessage: String? = nil

    private var cancellables = Set<AnyCancellable>()
    private var activeSearchTask: Task<Void, Never>?

    func searchItinerary(
        from start: CLLocationCoordinate2D,
        to end: MapStation,
        date: Date,
        isArrival: Bool,
        forbiddenUris: [String] = [],
        isAccessible: Bool = false,
        simulateGPE: Bool = false,
        avoidedStations: [MapStation] = [],
        avoidedLines: Set<String> = [],
        avoidedModes: Set<String> = []
    ) {
        activeSearchTask?.cancel()
        activeSearchTask = nil
        cancellables.removeAll()

        self.isLoading = true
        self.errorMessage = nil

        if simulateGPE {
            let allStations = MapDataService.shared.allStations
            activeSearchTask = Task.detached(priority: .userInitiated) {
                let gpeJourneys = await TransitGraphRouter.shared.findSimulatedGPERoutes(
                    from: start,
                    to: end,
                    allStations: allStations,
                    departureDate: date,
                    isArrival: isArrival,
                    avoidedStations: avoidedStations,
                    avoidedLines: avoidedLines,
                    avoidedModes: avoidedModes
                )
                guard !Task.isCancelled else { return }

                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    if !gpeJourneys.isEmpty {
                        self.journeys = gpeJourneys
                        self.isLoading = false
                    }
                }

                guard !Task.isCancelled else { return }

                // Compléter avec les itinéraires IDFM temps réel si disponibles (pour comparer)
                do {
                    let liveJourneys = try await IDFMItineraryService.shared.searchItineraryAsync(
                        from: start,
                        to: end,
                        date: date,
                        isArrival: isArrival,
                        forbiddenUris: forbiddenUris,
                        isAccessible: isAccessible
                    )
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        let combined = gpeJourneys + liveJourneys
                        self.journeys = combined
                        self.isLoading = false
                        if combined.isEmpty {
                            self.errorMessage = "Aucun itinéraire trouvé."
                        }
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        self.isLoading = false
                        if gpeJourneys.isEmpty {
                            self.errorMessage = error.localizedDescription
                        }
                    }
                }
            }
            return
        }

        IDFMItineraryService.shared.searchItinerary(
            from: start,
            to: end,
            date: date,
            isArrival: isArrival,
            forbiddenUris: forbiddenUris,
            isAccessible: isAccessible
        )
        .receive(on: DispatchQueue.main)
        .sink(
            receiveCompletion: { [weak self] completion in
                guard let self = self else { return }
                self.isLoading = false
                if case .failure(let error) = completion {
                    print("❌ Erreur itinéraire: \(error)")
                    if let decodingError = error as? DecodingError {
                        switch decodingError {
                        case .keyNotFound(let key, let context):
                            self.errorMessage = "Clé manquante: \(key.stringValue)"
                            print("❌ Key '\(key.stringValue)' not found: \(context.debugDescription)")
                        case .dataCorrupted(let context):
                            self.errorMessage = "Données corrompues"
                            print("❌ Data corrupted: \(context.debugDescription)")
                        case .typeMismatch(let type, let context):
                            self.errorMessage = "Type invalide: \(type)"
                            print("❌ Type mismatch for type \(type): \(context.debugDescription)")
                        case .valueNotFound(let type, let context):
                            self.errorMessage = "Valeur manquante: \(type)"
                            print("❌ Value not found for type \(type): \(context.debugDescription)")
                        @unknown default:
                            self.errorMessage = error.localizedDescription
                        }
                    } else {
                        self.errorMessage = error.localizedDescription
                    }
                }
            },
            receiveValue: { [weak self] journeys in
                guard let self = self else { return }
                let filtered = simulateGPE ? journeys : journeys.filter { !$0.usesGrandParisExpress }
                print("✅ Reçu \(journeys.count) itinéraires (\(filtered.count) affichés)")
                self.journeys = filtered
            }
        )
        .store(in: &cancellables)
    }
}

struct JourneyRow: View {
    let journey: Journey
    let isBestResult: Bool
    let isSelected: Bool
    let onAvoidLine: (String) -> Void
    let onTap: () -> Void
    var onSendToPhone: (() -> Void)? = nil
    
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var coordinator: NavigationCoordinator

    /// Temps de marche total (incluant les correspondances)
    private var walkingTime: Int {
        guard let sections = journey.sections else { return 0 }
        return
            sections
            .filter { $0.type == "street_network" || $0.mode == "walking" || $0.type == "transfer" }
            .reduce(0) { $0 + ($1.duration ?? 0) }
    }

    private var cardBackgroundColor: Color {
        if isSelected {
            return colorScheme == .dark ? Color(hex: "0A84FF").opacity(0.18) : Color(hex: "0A84FF").opacity(0.12)
        }
        if isBestResult {
            return colorScheme == .dark ? Color.white.opacity(0.06) : Color.white.opacity(0.65)
        }
        return colorScheme == .dark ? Color.white.opacity(0.04) : Color.white.opacity(0.5)
    }

    private var cardBorderColor: Color {
        if isSelected {
            return Color(hex: "0A84FF").opacity(colorScheme == .dark ? 0.85 : 0.9)
        }
        return colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow
            lineIconsRow
        }
        .padding(.vertical, 12)
        .padding(.horizontal)
        .background(cardBackgroundColor, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(cardBorderColor, lineWidth: isSelected ? 2 : 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 16))
        .onTapGesture {
            onTap()
        }
        .padding(.horizontal)
    }

    private var headerRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(formatTime(journey.departure_date_time ?? ""))
                        .font(.system(.title3, design: .rounded))
                        .fontWeight(.bold)
                    Text("→")
                        .font(.system(.title3, design: .rounded))
                        .fontWeight(.bold)
                        .foregroundColor(.gray)
                    Text(formatTime(journey.arrival_date_time ?? ""))
                        .font(.system(.title3, design: .rounded))
                        .fontWeight(.bold)
                }

                // Duration with walking time
                HStack(spacing: 4) {
                    Text(formatDuration(journey.duration ?? 0))
                    if walkingTime > 0 {
                        Text("•")
                        Image(systemName: "figure.walk")
                            .font(.system(size: 11))
                        Text("\(walkingTime / 60) min")
                    }
                    Text("•")
                    Text("\(journey.nb_transfers ?? 0) corresp.")
                }
                .font(.system(.caption, design: .rounded))
                .foregroundColor(.secondary)
            }

            Spacer()

            if journey.usesGrandParisExpress {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10, weight: .bold))
                    Text("Simulé GPE")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                }
                .foregroundColor(.purple)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.purple.opacity(0.14), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.purple.opacity(0.35), lineWidth: 0.75))
            }

            if let affluence = journey.overallAffluence {
                AffluenceBadgeView(level: affluence)
            }
        }
    }

    private var lineIconsRow: some View {
        HStack(spacing: 6) {
            if let sections = journey.sections {
                ForEach(sections.filter { $0.type == "public_transport" }) { section in
                    sectionLineBadge(for: section)
                }
            }

            Spacer()

            #if os(macOS)
            Button(action: {
                onSendToPhone?()
            }) {
                HStack(spacing: 6) {
                    Image(systemName: "iphone.and.arrow.forward")
                        .font(.system(size: 12, weight: .bold))
                    Text("Envoyer")
                        .font(.system(.subheadline, design: .rounded))
                        .fontWeight(.bold)
                }
            }
            .buttonStyle(.glassProminent)
            #else
            // Go Button
            Button(action: {
                coordinator.startNavigation(journey: journey)
            }) {
                HStack(spacing: 6) {
                    Image(systemName: "location.fill")
                        .font(.system(size: 12, weight: .bold))
                    Text("Go")
                        .font(.system(.subheadline, design: .rounded))
                        .fontWeight(.bold)
                }
            }
            .buttonStyle(.glassProminent)
            #endif
        }
    }

    @ViewBuilder
    private func sectionLineBadge(for section: ItinerarySection) -> some View {
        if let display = section.display_informations {
            let assetName = getLineAssetName(
                mode: display.commercial_mode,
                code: display.code ?? display.label ?? "")

            // Try to use real asset, fallback to colored circle
            if !assetName.isEmpty, AssetPresenceCache.exists(assetName) {
                Image(assetName)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 28, height: 28)
            } else {
                let label = display.code ?? display.label ?? "?"
                let isBus = display.commercial_mode?.lowercased().contains("bus") == true || display.physical_mode?.lowercased().contains("bus") == true
                if isBus || label.count > 3 {
                    Text(label)
                        .font(isBus ? .custom("IDFVoyageur-Medium", size: 10) : .system(size: 10, weight: .bold, design: .rounded))
                        .foregroundColor(Color(hex: display.text_color ?? "FFFFFF"))
                        .padding(.horizontal, 6)
                        .frame(minWidth: 26)
                        .frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color(hex: display.color ?? "CCCCCC")))
                } else {
                    Circle()
                        .fill(Color(hex: display.color ?? "CCCCCC"))
                        .frame(width: 26, height: 26)
                        .overlay(
                            Text(label)
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .foregroundColor(Color(hex: display.text_color ?? "FFFFFF"))
                        )
                }
            }
        }
    }

    func formatTime(_ isoDate: String) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd'T'HHmmss"
        if let date = dateFormatter.date(from: isoDate) {
            let timeFormatter = DateFormatter()
            timeFormatter.timeStyle = .short
            return timeFormatter.string(from: date)
        }
        return isoDate
    }

    func formatDuration(_ seconds: Int) -> String {
        let minutes = seconds / 60
        let hours = minutes / 60
        let mins = minutes % 60
        if hours > 0 {
            return "\(hours)h\(String(format: "%02d", mins))"
        }
        return "\(mins) min"
    }

    /// Génère le nom d'asset pour une ligne de transport
    func getLineAssetName(mode: String?, code: String) -> String {
        guard let mode = mode?.lowercased() else { return "" }

        if mode.contains("metro") || mode.contains("métro") {
            var fixedCode = code
            if code == "3B" { fixedCode = "3bis" } else if code == "7B" { fixedCode = "7bis" }
            return "metro\(fixedCode)"
        } else if mode.contains("rer") {
            return "rer\(code.uppercased())"
        } else if mode.contains("tram") {
            if code.lowercased().starts(with: "t") {
                return code
            }
            return "T\(code)"
        } else if mode.contains("train") || mode.contains("transilien") {
            return "transilien\(code)"
        } else if mode.contains("bus") {
            return "bus\(code)"
        }
        return ""
    }
}

struct SectionDetailView: View {
    let section: ItinerarySection
    let isLast: Bool
    @State private var isStopsExpanded = false

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            // Timeline indicator: fixed width 24 pt, perfectly centered
            VStack(spacing: 0) {
                ZStack {
                    Circle()
                        .fill(circleColor)
                        .frame(width: 12, height: 12)
                }
                .frame(width: 24, height: 24)

                if !isLast {
                    Rectangle()
                        .fill(lineColor)
                        .frame(width: 3)
                        .frame(maxHeight: .infinity)
                }
            }
            .frame(width: 24)

            // Section content
            VStack(alignment: .leading, spacing: 6) {
                if section.type == "public_transport" {
                    // Public transport section
                    if let display = section.display_informations {
                        HStack(spacing: 8) {
                            // Line badge
                            let label = display.code ?? display.label ?? "?"
                            let isBus = display.commercial_mode?.lowercased().contains("bus") == true || display.physical_mode?.lowercased().contains("bus") == true
                            if isBus || label.count > 3 {
                                Text(label)
                                    .font(isBus ? .custom("IDFVoyageur-Medium", size: 12) : .system(size: 12, weight: .bold, design: .rounded))
                                    .foregroundColor(Color(hex: display.text_color ?? "FFFFFF"))
                                    .padding(.horizontal, 8)
                                    .frame(minWidth: 32)
                                    .frame(height: 32)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(hex: display.color ?? "CCCCCC")))
                            } else {
                                Circle()
                                    .fill(Color(hex: display.color ?? "CCCCCC"))
                                    .frame(width: 32, height: 32)
                                    .overlay(
                                        Text(label)
                                            .font(.system(size: 12, weight: .bold, design: .rounded))
                                            .foregroundColor(Color(hex: display.text_color ?? "FFFFFF"))
                                    )
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text(
                                    "\(display.commercial_mode ?? "Transport") \(display.label ?? "")"
                                )
                                .font(.system(.subheadline, design: .rounded))
                                .fontWeight(.semibold)

                                if let direction = display.direction {
                                    Text("direction \(direction)")
                                        .font(.system(.caption, design: .rounded))
                                        .foregroundColor(.secondary)
                                }
                            }
                            
                            Spacer()
                            
                            NavigationLink(destination: LineSchematicPlanView(line: TransportLine(
                                type: display.transportType,
                                lineId: display.code ?? display.label ?? "?",
                                status: .normal
                            ))) {
                                HStack(spacing: 4) {
                                    Image(systemName: "map")
                                    Text("Plan")
                                        .font(.system(.caption, design: .rounded))
                                        .fontWeight(.semibold)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.blue.opacity(0.1), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        // Departure and arrival
                        VStack(alignment: .leading, spacing: 6) {
                            if let from = section.from?.name {
                                HStack {
                                    Text(formatTime(section.departure_date_time ?? ""))
                                        .font(.system(.caption, design: .rounded))
                                        .foregroundColor(.secondary)
                                    Text(from)
                                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                                }
                            }

                            // Intermediate stops section
                            if let stops = section.stop_date_times, !stops.isEmpty {
                                let skippedStops = stops.filter { $0.isSkipped }
                                let activeStopsCount = max(0, stops.count - skippedStops.count)

                                Button(action: {
                                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                        isStopsExpanded.toggle()
                                    }
                                }) {
                                    HStack(spacing: 6) {
                                        Image(systemName: isStopsExpanded ? "chevron.down" : "chevron.right")
                                            .font(.caption2)
                                        if skippedStops.isEmpty {
                                            Text("\(stops.count) arrêt\(stops.count > 1 ? "s" : "") (\((section.duration ?? 0) / 60) min)")
                                                .font(.system(.caption, design: .rounded))
                                                .fontWeight(.medium)
                                        } else {
                                            Text("\(activeStopsCount) arrêt\(activeStopsCount > 1 ? "s" : "") (\(skippedStops.count) non desservi) (\((section.duration ?? 0) / 60) min)")
                                                .font(.system(.caption, design: .rounded))
                                                .fontWeight(.medium)
                                            Image(systemName: "exclamationmark.triangle.fill")
                                                .font(.system(size: 10))
                                                .foregroundColor(.orange)
                                        }
                                    }
                                    .foregroundColor(skippedStops.isEmpty ? .blue : .orange)
                                    .padding(.vertical, 4)
                                    .padding(.horizontal, 8)
                                    .background((skippedStops.isEmpty ? Color.blue : Color.orange).opacity(0.08))
                                    .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .padding(.leading, 8)

                                if !skippedStops.isEmpty && !isStopsExpanded {
                                    let names = skippedStops.compactMap { $0.stop_point.name }.joined(separator: ", ")
                                    HStack(spacing: 4) {
                                        Image(systemName: "info.circle.fill")
                                            .font(.system(size: 10))
                                        Text("Arrêt \(names) fermé / non desservi")
                                            .font(.system(size: 11, weight: .medium, design: .rounded))
                                    }
                                    .foregroundColor(.orange)
                                    .padding(.leading, 8)
                                }

                                if isStopsExpanded {
                                    VerticalItineraryStopsView(section: section)
                                        .padding(.leading, 8)
                                        .transition(.opacity.combined(with: .move(edge: .top)))
                                }
                            }

                            if let to = section.to?.name {
                                HStack {
                                    Text(formatTime(section.arrival_date_time ?? ""))
                                        .font(.system(.caption, design: .rounded))
                                        .foregroundColor(.secondary)
                                    Text(to)
                                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                                }
                            }
                        }
                        .padding(.leading, 16)

                        if let affluence = section.estimated_affluence {
                            AffluenceSectionCard(affluence: affluence)
                                .padding(.leading, 16)
                                .padding(.top, 2)
                        }

                        if let duration = section.duration {
                            Text("\(duration / 60) min")
                                .font(.system(.caption2, design: .rounded))
                                .foregroundColor(.secondary)
                                .padding(.leading, 16)
                        }
                    }
                } else if section.type == "street_network" || section.mode == "walking" {
                    // Walking section
                    HStack(spacing: 8) {
                        Image(systemName: "figure.walk")
                            .foregroundColor(.blue)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Marche à pied")
                                .font(.system(.subheadline, design: .rounded))

                            if let duration = section.duration {
                                Text("\(duration / 60) min")
                                    .font(.system(.caption, design: .rounded))
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                } else if section.type == "transfer" {
                    // Transfer section
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .foregroundColor(.orange)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Correspondance")
                                .font(.system(.subheadline, design: .rounded))

                            if let duration = section.duration {
                                Text("\(duration / 60) min")
                                    .font(.system(.caption, design: .rounded))
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                } else if section.type == "waiting" {
                    // Waiting section
                    HStack(spacing: 8) {
                        Image(systemName: "clock")
                            .foregroundColor(.gray)

                        Text("Attente \((section.duration ?? 0) / 60) min")
                            .font(.system(.caption, design: .rounded))
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    var circleColor: Color {
        if section.type == "public_transport" {
            return Color(hex: section.display_informations?.color ?? "CCCCCC")
        } else if section.mode == "walking" {
            return .blue
        } else if section.type == "transfer" {
            return .orange
        } else {
            return .gray
        }
    }

    var lineColor: Color {
        circleColor.opacity(0.3)
    }

    func formatTime(_ isoDate: String) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd'T'HHmmss"
        if let date = dateFormatter.date(from: isoDate) {
            let timeFormatter = DateFormatter()
            timeFormatter.timeStyle = .short
            return timeFormatter.string(from: date)
        }
        return isoDate
    }
}

// MARK: - COMPONENTS POUR L'ANIMATION DE VAGUE TYPOGRAPHIQUE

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
    nonisolated fileprivate func sfProVariableWeight(weight: CGFloat, size: CGFloat) -> some View {
        self.modifier(SFProVariableWeightModifier(weight: weight, size: size))
    }
}

private struct VariableWaveProperties {
    var weight: CGFloat = 0.40 // Base en Bold
}

private struct AnimatedStationWordView: View {
    let text: String
    let sequenceIndex: Int
    let size: CGFloat
    
    @Environment(\.colorScheme) var colorScheme
    @State private var startAnimation = false
    
    var body: some View {
        let staggerDelay = 0.12 
        let delay = Double(sequenceIndex) * staggerDelay
        let animationDuration = 1.0
        let totalLoopDuration = 1.6 
        let restDuration = totalLoopDuration - animationDuration - delay
        
        Text(text)
            .fixedSize(horizontal: true, vertical: true)
            .foregroundColor(colorScheme == .dark ? .white : .primary)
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

struct JourneyPreviewView: View {
    @Environment(\.dismiss) var dismiss
    let journey: Journey
    let destinationName: String
    let onStartNavigation: () -> Void
    
    @Environment(\.colorScheme) var colorScheme
    @ObservedObject private var preferences = UserPreferencesManager.shared
    @State private var region: MKCoordinateRegion
    @State private var scrollOffset: CGFloat = 0

    init(journey: Journey, destinationName: String, onStartNavigation: @escaping () -> Void) {
        self.journey = journey
        self.destinationName = destinationName
        self.onStartNavigation = onStartNavigation
        
        _region = State(initialValue: MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 48.8566, longitude: 2.3522),
            span: MKCoordinateSpan(latitudeDelta: 0.1, longitudeDelta: 0.1)
        ))
    }
    /// Temps de marche total (incluant les correspondances)
    private var walkingTime: Int {
        guard let sections = journey.sections else { return 0 }
        return sections
            .filter { $0.type == "street_network" || $0.mode == "walking" || $0.type == "transfer" }
            .reduce(0) { $0 + ($1.duration ?? 0) }
    }

    var body: some View {
        GeometryReader { geometry in
            let mapHeight = geometry.size.height * 0.5
            let scrolledDistance = max(0, -scrollOffset)
            let fadeProgress = min(1.0, scrolledDistance / 150.0)
            let blurRadius = min(12.0, (scrolledDistance / 150.0) * 12.0)
            
            ZStack(alignment: .top) {
                // Fond transparent Liquid Glass
                Color.clear
                    .ignoresSafeArea()
                
                // La carte d'itinéraire en arrière-plan
                ItineraryMapViewRepresentable(journey: journey, region: $region)
                    .frame(height: mapHeight)
                    .blur(radius: blurRadius)
                    .ignoresSafeArea(edges: .top)
                
                // Overlay en verre qui s'opacifie progressivement au scroll
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .frame(height: mapHeight)
                    .opacity(fadeProgress)
                    .ignoresSafeArea(edges: .top)
                
                // Le contenu défilant
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        // Track le scroll offset
                        Color.clear
                            .frame(height: 0)
                            .background(
                                GeometryReader { geo in
                                    Color.clear
                                        .preference(
                                            key: ScrollOffsetPreferenceKey.self,
                                            value: geo.frame(in: .named("scroll")).minY
                                        )
                                }
                            )
                        
                        // Espace vide pour laisser la carte visible (avec déduction de la zone de texte)
                        Color.clear
                            .frame(height: mapHeight - 160)
                        
                        // En-tête textuel (affiche le texte par-dessus la carte)
                        VStack(spacing: 16) {
                            // Nom de la destination
                            VStack(alignment: .leading, spacing: 6) {
                                Text("ITINÉRAIRE VERS")
                                    .font(.system(.caption, design: .rounded))
                                    .fontWeight(.bold)
                                    .foregroundColor(.secondary)
                                
                                HStack(spacing: 6) {
                                    ForEach(Array(destinationName.components(separatedBy: " ").enumerated()), id: \.offset) { index, word in
                                        AnimatedStationWordView(text: word, sequenceIndex: index, size: 24)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            
                            // Cartes résumé (Durée, marche, correspondances)
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("DURÉE TOTALE")
                                        .font(.system(.caption, design: .rounded))
                                        .fontWeight(.bold)
                                        .foregroundColor(.secondary)
                                    Text(formatDuration(journey.duration ?? 0))
                                        .font(.system(size: 24, weight: .black, design: .rounded))
                                        .foregroundColor(.green)
                                }
                                
                                Spacer()
                                
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("MARCHE")
                                        .font(.system(.caption, design: .rounded))
                                        .fontWeight(.bold)
                                        .foregroundColor(.secondary)
                                    Text("\(walkingTime / 60) min")
                                        .font(.system(size: 24, weight: .black, design: .rounded))
                                        .foregroundColor(.yellow)
                                }
                                
                                Spacer()
                                
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("CORRESPONDANCES")
                                        .font(.system(.caption, design: .rounded))
                                        .fontWeight(.bold)
                                        .foregroundColor(.secondary)
                                    Text("\(journey.nb_transfers ?? 0)")
                                        .font(.system(size: 24, weight: .black, design: .rounded))
                                        .foregroundColor(.red)
                                }

                                if let affluence = journey.overallAffluence {
                                    Spacer()

                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("AFFLUENCE")
                                            .font(.system(.caption, design: .rounded))
                                            .fontWeight(.bold)
                                            .foregroundColor(.secondary)
                                        Text(affluence.title)
                                            .font(.system(size: 20, weight: .black, design: .rounded))
                                            .foregroundColor(affluenceColor(for: affluence))
                                    }
                                }
                            }
                            .padding(.vertical, 8)
                        }
                        .padding(.horizontal)
                        .padding(.bottom, 20)
                        // Gradient de lisibilité Liquid Glass
                        .background(
                            LinearGradient(
                                colors: [
                                    .clear,
                                    (colorScheme == .dark ? Color.black : Color.white).opacity(0.35),
                                    (colorScheme == .dark ? Color.black : Color.white).opacity(0.70)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        
                        // Fiche de détails en verre
                        VStack(spacing: 20) {
                            Divider()
                                .background(Color.secondary.opacity(0.2))
                                .padding(.horizontal)
                            
                            // Étapes du trajet
                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    Text("Étapes du trajet")
                                        .font(.system(.headline, design: .rounded))
                                        .fontWeight(.bold)
                                        .foregroundColor(.primary)
                                    Spacer()
                                }
                                .padding(.horizontal)
                                
                                VStack(spacing: 0) {
                                    if let ServerNameSections = journey.sections {
                                        ForEach(Array(ServerNameSections.enumerated()), id: \.element.id) { index, section in
                                            SectionDetailView(section: section, isLast: index == ServerNameSections.count - 1)
                                                .padding(.horizontal)
                                                .padding(.vertical, 8)
                                            
                                            if index < ServerNameSections.count - 1 {
                                                Divider()
                                                    .padding(.leading, 16)
                                            }
                                        }
                                    }
                                }
                            }
                            
                            // Bouton Démarrer la navigation avec style Liquid Glass Prominent
                            Button(action: onStartNavigation) {
                                HStack {
                                    Image(systemName: "location.fill")
                                    Text("Démarrer la navigation")
                                        .fontWeight(.bold)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                            }
                            .buttonStyle(.glassProminent)
                            .padding(.horizontal)
                            .padding(.top, 16)
                            .padding(.bottom, 24)
                        }
                        .frame(minHeight: max(0, geometry.size.height - mapHeight), alignment: .top)
                        .background(.ultraThinMaterial)
                    }
                }
                .coordinateSpace(name: "scroll")
                .onPreferenceChange(ScrollOffsetPreferenceKey.self) { value in
                    self.scrollOffset = value
                }
                .scrollContentBackground(.hidden)
                .ignoresSafeArea(edges: .bottom)
                
                // Bouton de fermeture flottant dans la zone de sécurité (ne dépasse plus)
                HStack {
                    if preferences.handedness.isBackButtonTrailing {
                        Spacer()
                    }
                    LiquidGlassCircleButton(icon: "xmark", size: 36, iconSize: 14, iconWeight: .bold) {
                        preferences.triggerHapticImpact()
                        dismiss()
                    }
                    .accessibilityLabel("Fermer")
                    if !preferences.handedness.isBackButtonTrailing {
                        Spacer()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .zIndex(10)
            }
        }
        .presentationBackground(.clear)
    }

    func formatTime(_ isoDate: String) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd'T'HHmmss"
        if let date = dateFormatter.date(from: isoDate) {
            let timeFormatter = DateFormatter()
            timeFormatter.timeStyle = .short
            return timeFormatter.string(from: date)
        }
        return isoDate
    }

    func formatDuration(_ seconds: Int) -> String {
        let minutes = seconds / 60
        let hours = minutes / 60
        let mins = minutes % 60
        if hours > 0 {
            return "\(hours)h\(String(format: "%02d", mins))"
        }
        return "\(mins) min"
    }

    private func affluenceColor(for level: CrowdLevel) -> Color {
        switch level {
        case .low:
            return LiquidGlassTheme.liveGreen(for: colorScheme)
        case .moderate:
            return LiquidGlassTheme.statusWorksColor(for: colorScheme)
        case .high:
            return colorScheme == .dark ? Color(hex: "FF9F0A") : Color(hex: "D96B00")
        case .veryHigh:
            return colorScheme == .dark ? Color(hex: "FF453A") : Color(hex: "D70015")
        }
    }
}

#Preview {
    NavigationStack {
        ItineraryResultView(
            destination: PreviewMockData.mockStation,
            currentLocation: CLLocationCoordinate2D(latitude: 48.8239, longitude: 2.2743)
        )
        .environmentObject(NavigationCoordinator())
    }
}

// Clé de préférence pour suivre la position du défilement
struct ScrollOffsetPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}



// MARK: - Helper Modifiers for Fast Type Checking

private struct ItinerarySheetsModifier: ViewModifier {
    @Binding var showStartPicker: Bool
    @Binding var showEndPicker: Bool
    @Binding var showAvoidOptions: Bool
    @Binding var startStation: MapStation?
    @Binding var endStation: MapStation?
    @Binding var avoidedStations: [MapStation]
    @Binding var avoidedLines: Set<String>
    @Binding var avoidedModes: Set<String>
    @Binding var isAccessible: Bool
    @Binding var simulateGPE: Bool
    let currentLocation: CLLocationCoordinate2D?

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showStartPicker) {
                SimpleStationPicker(selectedStation: $startStation, currentLocation: currentLocation)
                    .liquidGlassSheet()
            }
            .sheet(isPresented: $showEndPicker) {
                SimpleStationPicker(selectedStation: $endStation, currentLocation: currentLocation)
                    .liquidGlassSheet()
            }
            .sheet(isPresented: $showAvoidOptions) {
                ItineraryOptionsSheet(
                    simulateGPE: $simulateGPE,
                    isAccessible: $isAccessible,
                    avoidedModes: $avoidedModes,
                    avoidedStations: $avoidedStations,
                    avoidedLines: $avoidedLines,
                    currentLocation: currentLocation
                )
                .presentationDetents([.medium, .large])
                .liquidGlassSheet()
            }
    }
}

private struct ItineraryOptionsSheet: View {
    private struct ModeOption: Identifiable {
        let id: String
        let title: String
        let icon: String
    }

    private struct LineOption: Identifiable {
        let id: String
        let code: String
        let label: String
        let type: TransportType
    }

    @Binding var simulateGPE: Bool
    @Binding var isAccessible: Bool
    @Binding var avoidedModes: Set<String>
    @Binding var avoidedStations: [MapStation]
    @Binding var avoidedLines: Set<String>
    let currentLocation: CLLocationCoordinate2D?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var preferences = UserPreferencesManager.shared

    @State private var showStationPicker = false
    @State private var selectedStationToAvoid: MapStation? = nil
    @State private var showLineSelector = false

    private let modeOptions: [ModeOption] = [
        ModeOption(id: "physical_mode:Metro", title: "Métro", icon: "m.circle.fill"),
        ModeOption(id: "physical_mode:RapidTransit", title: "RER", icon: "r.circle.fill"),
        ModeOption(id: "physical_mode:Tramway", title: "Tram", icon: "tram.fill"),
        ModeOption(id: "physical_mode:LocalTrain", title: "Train", icon: "train.side.front.car"),
        ModeOption(id: "physical_mode:Bus", title: "Bus", icon: "bus.fill")
    ]

    private let selectableLines: [LineOption] = [
        LineOption(id: "line:IDFM:C01371", code: "1", label: "Métro 1", type: .metro),
        LineOption(id: "line:IDFM:C01372", code: "2", label: "Métro 2", type: .metro),
        LineOption(id: "line:IDFM:C01373", code: "3", label: "Métro 3", type: .metro),
        LineOption(id: "line:IDFM:C01384", code: "3bis", label: "Métro 3bis", type: .metro),
        LineOption(id: "line:IDFM:C01374", code: "4", label: "Métro 4", type: .metro),
        LineOption(id: "line:IDFM:C01375", code: "5", label: "Métro 5", type: .metro),
        LineOption(id: "line:IDFM:C01376", code: "6", label: "Métro 6", type: .metro),
        LineOption(id: "line:IDFM:C01377", code: "7", label: "Métro 7", type: .metro),
        LineOption(id: "line:IDFM:C01385", code: "7bis", label: "Métro 7bis", type: .metro),
        LineOption(id: "line:IDFM:C01378", code: "8", label: "Métro 8", type: .metro),
        LineOption(id: "line:IDFM:C01379", code: "9", label: "Métro 9", type: .metro),
        LineOption(id: "line:IDFM:C01380", code: "10", label: "Métro 10", type: .metro),
        LineOption(id: "line:IDFM:C01381", code: "11", label: "Métro 11", type: .metro),
        LineOption(id: "line:IDFM:C01382", code: "12", label: "Métro 12", type: .metro),
        LineOption(id: "line:IDFM:C01383", code: "13", label: "Métro 13", type: .metro),
        LineOption(id: "line:IDFM:C01386", code: "14", label: "Métro 14", type: .metro),
        LineOption(id: "line:IDFM:C01742", code: "A", label: "RER A", type: .rer),
        LineOption(id: "line:IDFM:C01743", code: "B", label: "RER B", type: .rer),
        LineOption(id: "line:IDFM:C01727", code: "C", label: "RER C", type: .rer),
        LineOption(id: "line:IDFM:C01728", code: "D", label: "RER D", type: .rer),
        LineOption(id: "line:IDFM:C01729", code: "E", label: "RER E", type: .rer)
    ]

    private var hasAnyActiveOption: Bool {
        simulateGPE || isAccessible || !avoidedModes.isEmpty || !avoidedStations.isEmpty || !avoidedLines.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    gpeCard
                    accessibilityCard
                    transportModesCard
                    avoidedStationsCard
                    avoidedLinesCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .scrollContentBackground(.hidden)
        }
        .liquidGlassBackground()
        .onChange(of: selectedStationToAvoid) { _, newStation in
            if let station = newStation {
                if !avoidedStations.contains(where: { $0.id == station.id }) {
                    avoidedStations.append(station)
                }
                selectedStationToAvoid = nil
            }
        }
        .sheet(isPresented: $showStationPicker) {
            SimpleStationPicker(selectedStation: $selectedStationToAvoid, currentLocation: currentLocation)
                .liquidGlassSheet()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            if !preferences.handedness.isBackButtonTrailing {
                LiquidGlassCircleButton(icon: "xmark", size: 32, iconSize: 13, iconWeight: .bold) {
                    preferences.triggerHapticImpact()
                    dismiss()
                }
            }

            Text("Options d'itinéraire")
                .font(.system(.headline, design: .rounded))
                .fontWeight(.bold)

            Spacer()

            if hasAnyActiveOption {
                Button(action: resetAllOptions) {
                    Text("Réinitialiser")
                        .font(.system(.caption, design: .rounded))
                        .fontWeight(.bold)
                        .foregroundColor(.red)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.red.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            if preferences.handedness.isBackButtonTrailing {
                LiquidGlassCircleButton(icon: "xmark", size: 32, iconSize: 13, iconWeight: .bold) {
                    preferences.triggerHapticImpact()
                    dismiss()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 10)
    }

    private var gpeCard: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.purple.opacity(simulateGPE ? 0.22 : 0.12))
                    .frame(width: 36, height: 36)
                Image(systemName: "sparkles")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.purple)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Simuler Grand Paris Express")
                    .font(.system(.subheadline, design: .rounded))
                    .fontWeight(.semibold)

                Text("Inclure les futures lignes non ouvertes")
                    .font(.system(.caption2, design: .rounded))
                    .foregroundColor(.secondary)

                HStack(spacing: 4) {
                    ForEach(["15", "16", "17", "18"], id: \.self) { line in
                        Text(line)
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .foregroundColor(line == "17" ? .black : .white)
                            .frame(width: 17, height: 17)
                            .background(Circle().fill(resolveLineColor(line, type: .metro)))
                    }
                }
                .padding(.top, 2)
            }

            Spacer(minLength: 8)

            Toggle("", isOn: $simulateGPE)
                .labelsHidden()
                .toggleStyle(SwitchToggleStyle(tint: .purple))
        }
        .padding(14)
        .background(cardBackground(accent: simulateGPE ? Color.purple : nil))
        .overlay(cardBorder(accent: simulateGPE ? Color.purple.opacity(0.45) : nil))
    }

    private var accessibilityCard: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.blue.opacity(isAccessible ? 0.22 : 0.12))
                    .frame(width: 36, height: 36)
                Image(systemName: "figure.roll")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.blue)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Itinéraire accessible")
                    .font(.system(.subheadline, design: .rounded))
                    .fontWeight(.semibold)

                Text("Privilégie les stations et correspondances PMR")
                    .font(.system(.caption2, design: .rounded))
                    .foregroundColor(.secondary)
            }

            Spacer(minLength: 8)

            Toggle("", isOn: $isAccessible)
                .labelsHidden()
                .toggleStyle(SwitchToggleStyle(tint: .blue))
        }
        .padding(14)
        .background(cardBackground(accent: isAccessible ? Color.blue : nil))
        .overlay(cardBorder(accent: isAccessible ? Color.blue.opacity(0.45) : nil))
    }

    private var transportModesCard: some View {
        let columns = [GridItem(.adaptive(minimum: 92), spacing: 8)]
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Modes de transport")
                    .font(.system(.subheadline, design: .rounded))
                    .fontWeight(.semibold)
                Text("Touchez un mode pour l'exclure")
                    .font(.system(.caption2, design: .rounded))
                    .foregroundColor(.secondary)
            }

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(modeOptions) { mode in
                    modeTile(mode)
                }
            }
        }
        .padding(14)
        .background(cardBackground())
        .overlay(cardBorder())
    }

    private func modeTile(_ mode: ModeOption) -> some View {
        let isAvoided = avoidedModes.contains(mode.id)
        return Button(action: {
            preferences.triggerHapticImpact()
            withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                if isAvoided {
                    avoidedModes.remove(mode.id)
                } else {
                    avoidedModes.insert(mode.id)
                }
            }
        }) {
            HStack(spacing: 6) {
                Image(systemName: mode.icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(isAvoided ? .red : .blue)
                Text(mode.title)
                    .font(.system(.caption, design: .rounded))
                    .fontWeight(.semibold)
                    .strikethrough(isAvoided, color: .red)
                    .foregroundColor(isAvoided ? .red : .primary)
                Spacer(minLength: 0)
                Image(systemName: isAvoided ? "xmark.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundColor(isAvoided ? .red : .secondary.opacity(0.5))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                isAvoided
                    ? Color.red.opacity(0.14)
                    : (colorScheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.04)),
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(isAvoided ? Color.red.opacity(0.55) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var avoidedStationsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Stations à éviter")
                        .font(.system(.subheadline, design: .rounded))
                        .fontWeight(.semibold)
                    Text("Exclure des gares ou arrêts précis")
                        .font(.system(.caption2, design: .rounded))
                        .foregroundColor(.secondary)
                }

                Spacer()

                Button(action: { showStationPicker = true }) {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .bold))
                        Text("Ajouter")
                            .font(.system(.caption, design: .rounded))
                            .fontWeight(.bold)
                    }
                    .foregroundColor(.blue)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.blue.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            if avoidedStations.isEmpty {
                Text("Toutes les stations sont autorisées")
                    .font(.system(.caption, design: .rounded))
                    .foregroundColor(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(avoidedStations) { station in
                            HStack(spacing: 5) {
                                Text(station.name)
                                    .font(.system(.caption, design: .rounded))
                                    .fontWeight(.medium)
                                Button(action: {
                                    avoidedStations.removeAll(where: { $0.id == station.id })
                                }) {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption)
                                        .foregroundColor(.red)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(colorScheme == .dark ? Color.white.opacity(0.1) : Color.black.opacity(0.06), in: Capsule())
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(cardBackground())
        .overlay(cardBorder())
    }

    private var avoidedLinesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Lignes à éviter")
                        .font(.system(.subheadline, design: .rounded))
                        .fontWeight(.semibold)
                    Text("Métros et RER exclus du calcul")
                        .font(.system(.caption2, design: .rounded))
                        .foregroundColor(.secondary)
                }

                Spacer()

                Button(action: {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        showLineSelector.toggle()
                    }
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: showLineSelector ? "chevron.up" : "plus")
                            .font(.system(size: 11, weight: .bold))
                        Text(showLineSelector ? "Masquer" : "Choisir")
                            .font(.system(.caption, design: .rounded))
                            .fontWeight(.bold)
                    }
                    .foregroundColor(.blue)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.blue.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            if avoidedLines.isEmpty {
                Text("Toutes les lignes sont autorisées")
                    .font(.system(.caption, design: .rounded))
                    .foregroundColor(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(avoidedLines).sorted(), id: \.self) { lineId in
                            HStack(spacing: 5) {
                                Text(cleanLineName(from: lineId))
                                    .font(.system(.caption, design: .rounded))
                                    .fontWeight(.semibold)
                                Button(action: {
                                    avoidedLines.remove(lineId)
                                }) {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption)
                                        .foregroundColor(.red)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.red.opacity(0.12), in: Capsule())
                        }
                    }
                }
            }

            if showLineSelector {
                lineGridSection
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(14)
        .background(cardBackground())
        .overlay(cardBorder())
    }

    private var lineGridSection: some View {
        let columns = [GridItem(.adaptive(minimum: 44), spacing: 8)]
        return LazyVGrid(columns: columns, spacing: 8) {
            ForEach(selectableLines) { line in
                let isAvoided = avoidedLines.contains(line.id)
                Button(action: {
                    preferences.triggerHapticImpact()
                    if isAvoided {
                        avoidedLines.remove(line.id)
                    } else {
                        avoidedLines.insert(line.id)
                    }
                }) {
                    ZStack(alignment: .topTrailing) {
                        lineBadge(for: line)
                            .opacity(isAvoided ? 0.45 : 1.0)
                            .overlay(
                                RoundedRectangle(cornerRadius: line.type == .rer ? 8 : 16, style: .continuous)
                                    .strokeBorder(isAvoided ? Color.red : Color.clear, lineWidth: 2)
                            )

                        if isAvoided {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundColor(.red)
                                .background(Circle().fill(colorScheme == .dark ? Color.black : Color.white))
                                .offset(x: 4, y: -4)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private func lineBadge(for line: LineOption) -> some View {
        let color = resolveLineColor(line.code, type: line.type)
        let darkTextLines: Set<String> = ["3", "7", "8", "10", "13", "3bis", "7bis"]
        let textColor: Color = (line.type == .metro && darkTextLines.contains(line.code)) ? .black : .white
        if line.type == .rer {
            Text(line.code)
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundColor(textColor)
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(color))
        } else {
            Text(line.code)
                .font(.system(size: line.code.count > 2 ? 10 : 13, weight: .bold, design: .rounded))
                .foregroundColor(textColor)
                .frame(width: 34, height: 34)
                .background(Circle().fill(color))
        }
    }

    private func cardBackground(accent: Color? = nil) -> some View {
        RoundedRectangle(cornerRadius: LiquidGlassTheme.standardCornerRadius, style: .continuous)
            .fill(.ultraThinMaterial)
            .overlay(
                RoundedRectangle(cornerRadius: LiquidGlassTheme.standardCornerRadius, style: .continuous)
                    .fill(accent?.opacity(0.10) ?? LiquidGlassTheme.cardBackgroundTint(for: colorScheme))
            )
    }

    private func cardBorder(accent: Color? = nil) -> some View {
        RoundedRectangle(cornerRadius: LiquidGlassTheme.standardCornerRadius, style: .continuous)
            .strokeBorder(
                accent.map { AnyShapeStyle($0) } ?? AnyShapeStyle(LiquidGlassTheme.specularBorder(for: colorScheme)),
                lineWidth: 1
            )
    }

    private func resetAllOptions() {
        preferences.triggerHapticImpact()
        withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
            simulateGPE = false
            isAccessible = false
            avoidedModes.removeAll()
            avoidedStations.removeAll()
            avoidedLines.removeAll()
        }
    }

    private func cleanLineName(from lineId: String) -> String {
        if let match = selectableLines.first(where: { $0.id == lineId }) {
            return match.label
        }
        return lineId.replacingOccurrences(of: "line:IDFM:", with: "")
    }
}

private struct ItineraryChangesModifier: ViewModifier {
    let startStationId: String?
    let endStationId: String?
    let departureDate: Date
    let isArrivalTime: Bool
    let avoidedStations: [MapStation]
    let avoidedLines: Set<String>
    let avoidedModes: Set<String>
    let isAccessible: Bool
    let simulateGPE: Bool
    let onSearch: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: startStationId) { _, _ in onSearch() }
            .onChange(of: endStationId) { _, _ in onSearch() }
            .onChange(of: departureDate) { _, _ in onSearch() }
            .onChange(of: isArrivalTime) { _, _ in onSearch() }
            .onChange(of: avoidedStations) { _, _ in onSearch() }
            .onChange(of: avoidedLines) { _, _ in onSearch() }
            .onChange(of: avoidedModes) { _, _ in onSearch() }
            .onChange(of: isAccessible) { _, _ in onSearch() }
            .onChange(of: simulateGPE) { _, _ in onSearch() }
    }
}
