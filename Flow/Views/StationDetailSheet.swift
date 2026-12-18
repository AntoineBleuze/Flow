import Combine
import CoreLocation
import SwiftData
import MapKit
import SwiftUI

struct StationDetailSheet: View {
    let station: MapStation
    var onDismiss: (() -> Void)? = nil  // For inline iPad panel
    var selectedDetent: Binding<PresentationDetent>? = nil
    var isPreview: Bool = false
    @State private var mergedStation: MapStation? = nil
    
    private var isRunningForPreviews: Bool {
        isPreview || ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" || ProcessInfo.processInfo.environment["ENABLE_PREVIEWS"] == "1"
    }
    
    private var currentStation: MapStation {
        mergedStation ?? station
    }
    
    @State private var departures: [Departure] = []
    @State private var cachedLineGroups: [LineGroup] = []
    @State private var cachedAvailableModes: [String] = []
    @ObservedObject var favoritesService = FavoritesService.shared
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var cancellable: AnyCancellable?
    @State private var elevatorStatus: ElevatorStatus? = nil
    @State private var elevatorCancellable: AnyCancellable? = nil
    @State private var selectedMode: String = "Tout"
    @State private var showItinerary = false
    @State private var itineraryAsDeparture = false
    @ObservedObject var locationManager = LocationManager.shared
    @ObservedObject var liveActivityManager = LiveActivityManager.shared
    @ObservedObject var routeManager = RouteNavigationManager.shared
    @ObservedObject private var preferences = UserPreferencesManager.shared

    // Buffer pour accumuler les pushes WebSocket avant affichage
    @State private var departureBuffer: [String: Departure] = [:]
    @State private var bufferTask: Task<Void, Never>?
    @State private var wsTimeoutTask: Task<Void, Never>?

    // SNCF TER / TGV / Intercités + Plans des quais
    @State private var sncfStation: SNCFStationInfo? = nil
    @State private var sncfDepartures: [Departure] = []
    @State private var isLoadingSNCF: Bool = false
    @State private var stationPlatforms: [StationPlatformGeometry] = []

    @Environment(\.dismiss) var dismiss
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.duoPosture) var duoPosture

    private var primaryGreen: Color {
        colorScheme == .dark ? Color(hex: "30D158") : Color(hex: "008543")
    }



    // Structures pour le regroupement
    struct LineGroup: Identifiable {
        let id: String
        let label: String
        let color: String
        let text_color: String?
        let network: String?
        let mode: String?
        var directions: [DirectionGroup]
        var resumeTime: String? = nil  // nil = service actif, sinon "HH:mm" du premier train
    }

    struct DepartureSlot: Hashable {
        let time: String
        let missionCode: String?
    }

    struct DirectionGroup: Identifiable {
        let id: String
        let direction: String
        var slots: [DepartureSlot]

        var times: [String] {
            slots.map(\.time)
        }
    }

    @ViewBuilder
    private var sheetContent: some View {
        let gpeLines = currentStation.lines.filter { isFutureExtensionLine($0, stationName: currentStation.name) }
        let hasActiveLines = currentStation.lines.contains { !["15", "16", "17", "18"].contains($0.name) }

        if let error = errorMessage, hasActiveLines, !isLoading {
            VStack {
                Text("Erreur: \(error)")
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
                    .padding()
                if error.contains("401") || error.contains("Authentication") {
                    Text("Vérifiez votre clé API IDFM.")
                        .font(.caption)
                        .foregroundColor(.gray)
                }
            }
        } else if departures.isEmpty && !hasActiveLines && gpeLines.isEmpty && !isLoading && sncfStation == nil && sncfDepartures.isEmpty {
            Text("Aucun départ trouvé.")
                .foregroundColor(.secondary)
        } else {
            contentView
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                // Sheet content constrained within safe area boundaries
                sheetContent
            }
            .toolbar(.hidden, for: .navigationBar)
            .liquidGlassBackground()
            .onAppear {
                setupStation()
            }
            .onDisappear {
                if FlowServerService.shared.isEnabled {
                    FlowServerService.shared.sendUnsubscribeStation()
                }
            }
            .onChange(of: station.id) { _, _ in
                selectedMode = "Tout"
                setupStation()
            }
            .onChange(of: station.prioritizedLine) { _, newPrio in
                selectedMode = "Tout"
                if let currentMerged = mergedStation {
                    var updatedLines = currentMerged.lines
                    if let prio = newPrio {
                        updatedLines.sort { a, b in
                            if a.id == prio.id { return true }
                            if b.id == prio.id { return false }
                            return false
                        }
                    }
                    mergedStation = MapStation(
                        id: currentMerged.id,
                        name: currentMerged.name,
                        coordinate: station.coordinate,
                        platforms: currentMerged.platforms,
                        isHub: currentMerged.isHub,
                        mainType: currentMerged.mainType,
                        lines: updatedLines,
                        city: currentMerged.city,
                        prioritizedLine: newPrio,
                        uicCode: currentMerged.uicCode
                    )
                } else {
                    mergedStation = station
                }
                recomputeDepartureGroups()
            }
            .onReceive(NotificationCenter.default.publisher(for: .flowServerStationUpdate)) { notification in
                if let newDepartures = notification.userInfo?["departures"] as? [Departure] {
                    guard !newDepartures.isEmpty else { return }
                    
                    // Accumuler dans le buffer (dédupliqué par ID)
                    for dep in newDepartures {
                        departureBuffer[dep.id] = dep
                    }
                    
                    // Annuler le debounce précédent et en planifier un nouveau.
                    // On attend 500ms sans nouveau push avant d'afficher,
                    // pour que tous les arrêts arrivent en un seul paquet.
                    bufferTask?.cancel()
                    bufferTask = Task {
                        try? await Task.sleep(for: .milliseconds(500))
                        guard !Task.isCancelled else { return }
                        
                        // Fusionner le buffer avec les départs existants
                        // (les entrées du buffer écrasent les anciennes)
                        var mergedDict: [String: Departure] = [:]
                        for dep in self.departures { mergedDict[dep.id] = dep }
                        for (id, dep) in departureBuffer { mergedDict[id] = dep }
                        
                        let batched = Array(mergedDict.values).sorted {
                            $0.stopDateTime.departureDateTime < $1.stopDateTime.departureDateTime
                        }
                        
                        withAnimation(.easeInOut(duration: 0.35)) {
                            self.departures = batched
                            self.isLoading = false
                            self.wsTimeoutTask?.cancel()
                            self.recomputeDepartureGroups()
                        }
                        departureBuffer.removeAll()
                    }
                }
            }
            .navigationDestination(isPresented: $showItinerary) {
                ItineraryResultView(
                    destination: itineraryAsDeparture ? nil : currentStation,
                    currentLocation: locationManager.userLocation,
                    initialStartStation: itineraryAsDeparture ? currentStation : nil
                )
            }
        }
        .liquidGlassSheet()
        .liquidGlassBackground()
    }

    private var stationDistanceAndWalkTime: (distanceStr: String, walkTimeMinutes: Int) {
        let stationLoc = CLLocation(latitude: currentStation.latitude, longitude: currentStation.longitude)
        let distanceMeters: Double
        if let userCoord = locationManager.userLocation {
            let userLoc = CLLocation(latitude: userCoord.latitude, longitude: userCoord.longitude)
            distanceMeters = userLoc.distance(from: stationLoc)
        } else {
            distanceMeters = 350 // Fallback
        }
        
        let distanceKm = distanceMeters / 1000.0
        let distanceStr: String
        if distanceKm < 1.0 {
            distanceStr = String(format: "%.0f m", distanceMeters)
        } else {
            distanceStr = String(format: "%.2f km", distanceKm)
        }
        
        // Average walking speed ~ 5 km/h = 1.38 m/s -> 83 meters/minute
        let walkTimeMinutes = max(1, Int(ceil(distanceMeters / 83.3)))
        return (distanceStr, walkTimeMinutes)
    }

    private var nextDepartureMinutes: String {
        if let first = departures.first {
            let dateStr = first.stopDateTime.departureDateTime
            if let date = DateFormat.navitia.date(from: dateStr) {
                let diff = Int(ceil(date.timeIntervalSinceNow / 60))
                return diff <= 0 ? "Imminent" : "\(diff) min"
            }
        }
        return "Aucun"
    }

    private var accessibilityStatus: String {
        let hasGpe = currentStation.lines.contains { ["15", "16", "17", "18"].contains($0.name) }
        if hasGpe {
            return "Accessible"
        } else if currentStation.mainType == .tram {
            return "Accessible"
        } else if currentStation.isHub {
            return "Partielle"
        } else {
            return "Non accessible"
        }
    }

    @ViewBuilder
    private func metricCell(title: String, value: String, symbol: String? = nil, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(.caption, design: .rounded))
                .fontWeight(.bold)
                .foregroundColor(.secondary)
            HStack(spacing: 6) {
                if let symbol = symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(color)
                }
                MetricValueView(value: value, color: color)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func equipmentCell(status: ElevatorStatus) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("ÉQUIPEMENTS")
                .font(.system(.caption, design: .rounded))
                .fontWeight(.bold)
                .foregroundColor(.secondary)
            
            HStack(spacing: 14) {
                if status.elevators.total > 0 {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.and.down.square.fill")
                            .font(.system(size: 20))
                            .foregroundColor(status.elevators.functional < status.elevators.total ? Color(hex: "FF453A") : Color(hex: "BF5AF2"))
                        Text("\(status.elevators.functional)/\(status.elevators.total)")
                            .font(.system(size: 20, weight: .black, design: .rounded))
                            .foregroundColor(status.elevators.functional < status.elevators.total ? Color(hex: "FF453A") : Color(hex: "BF5AF2"))
                    }
                }
                
                if status.escalators.total > 0 {
                    HStack(spacing: 4) {
                        Image(systemName: "stairs")
                            .font(.system(size: 20))
                            .foregroundColor(status.escalators.functional < status.escalators.total ? Color(hex: "FF453A") : Color(hex: "BF5AF2"))
                        Text("\(status.escalators.functional)/\(status.escalators.total)")
                            .font(.system(size: 20, weight: .black, design: .rounded))
                            .foregroundColor(status.escalators.functional < status.escalators.total ? Color(hex: "FF453A") : Color(hex: "BF5AF2"))
                    }
                }
            }
            .padding(.vertical, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var contentView: some View {
        VStack(spacing: 0) {
            #if !os(macOS)
            // Bannière de rappel si un itinéraire est actif en arrière-plan
            if routeManager.isRouteActive {
                StationActiveRouteBanner(routeManager: routeManager) {
                    if let onDismiss = onDismiss {
                        onDismiss()
                    } else {
                        dismiss()
                    }
                    routeManager.showRouteDetails()
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 6)
            }
            #endif

            // Top Bar: Localisation + Close / Back Button
            let cityBadge = HStack(spacing: 4) {
                Image(systemName: "mappin.circle.fill")
                    .foregroundColor(primaryGreen)
                    .font(.footnote)
                Text((currentStation.city ?? "Île-de-France").uppercased())
                    .font(.system(.caption, design: .rounded))
                    .fontWeight(.bold)
                    .foregroundColor(.gray)
            }

            let actionButton = LiquidGlassCircleButton(icon: "xmark", size: 36, iconSize: 14, iconWeight: .bold) {
                preferences.triggerHapticImpact()
                if let onDismiss = onDismiss {
                    onDismiss()
                } else {
                    NavigationCoordinator.shared.selectedStation = nil
                    dismiss()
                }
            }
            .accessibilityLabel("Fermer")

            HStack(alignment: .center) {
                if preferences.handedness.isBackButtonTrailing {
                    cityBadge
                    Spacer()
                    actionButton
                } else {
                    actionButton
                    Spacer()
                    cityBadge
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, duoPosture == .unfoldedDualScreen ? 14 : 20)
            .padding(.bottom, duoPosture == .unfoldedDualScreen ? 4 : 8)

            ScrollView {
                VStack(spacing: 0) {
                    if duoPosture == .unfoldedDualScreen {
                        duoCompactStationHeader
                    } else {
                        // Large Title (Animated station name)
                        VStack(alignment: .leading, spacing: 6) {
                            let words = currentStation.name.components(separatedBy: " ")
                            FlowLayout(spacing: 6) {
                                ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                                    AnimatedStationWordView(text: word, sequenceIndex: index, size: 30)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            
                            // Sub-header stats row (Distance only, clean styling)
                            let stats = stationDistanceAndWalkTime
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(stats.distanceStr)
                                    .font(.system(size: 28, weight: .black, design: .rounded))
                                    .foregroundColor(primaryGreen)
                            }
                            .padding(.top, 2)
                        }
                        .padding(.horizontal)
                        
                        // Action buttons: En partir / Y aller
                        HStack(spacing: 10) {
                            Button(action: {
                                itineraryAsDeparture = true
                                showItinerary = true
                            }) {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.up.right.circle.fill")
                                        .font(.system(size: 16, weight: .semibold))
                                    Text("En partir")
                                        .font(.system(.subheadline, design: .rounded))
                                        .fontWeight(.bold)
                                }
                                .foregroundColor(.primary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                            }
                            .buttonStyle(.liquidGlassInteractive)

                            Button(action: {
                                itineraryAsDeparture = false
                                showItinerary = true
                            }) {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.triangle.turn.up.right.circle.fill")
                                        .font(.system(size: 16, weight: .semibold))
                                    Text("Y aller")
                                        .font(.system(.subheadline, design: .rounded))
                                        .fontWeight(.bold)
                                }
                                .foregroundColor(colorScheme == .dark ? .black : .white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(primaryGreen)
                                .clipShape(Capsule())
                                .shadow(color: primaryGreen.opacity(0.3), radius: 6, y: 3)
                            }
                            .buttonStyle(.liquidGlassInteractive)
                        }
                        .padding(.horizontal)
                        .padding(.top, 12)
                    }
                    
                    // Mode Picker
                    let groups = cachedLineGroups.isEmpty && !departures.isEmpty ? groupDepartures(departures) : cachedLineGroups
                    let availableModes = cachedAvailableModes.isEmpty && !groups.isEmpty ? getAvailableModes(from: groups) : cachedAvailableModes
                    if availableModes.count > 1 {
                        Picker("Mode", selection: $selectedMode) {
                            Text("Tout").tag("Tout")
                            ForEach(availableModes, id: \.self) { mode in
                                Text(mode).tag(mode)
                            }
                        }
                        .pickerStyle(SegmentedPickerStyle())
                        .padding(.horizontal)
                        .padding(.top, duoPosture == .unfoldedDualScreen ? 6 : 16)
                    }
                    
                    // Departures / Line Group rows
                    VStack(spacing: 20) {
                        // Section SNCF Grandes Lignes & TER + Plan des quais
                        if let activeSncfStation = sncfStation {
                            sncfTrainsAndPlatformsSection(for: activeSncfStation)
                        }

                        // Bandeau clé API optionnelle pour Lyon / Strasbourg si non configurée (uniquement si mode serveur désactivé)
                        if !FlowServerService.shared.isEnabled,
                           ((CityManager.shared.activeCity == .lyon && !APIKeyStore.shared.hasKey(for: .tcl))
                            || (CityManager.shared.activeCity == .strasbourg && !APIKeyStore.shared.hasKey(for: .cts))) {
                            regionalAPIKeyHintBanner(for: CityManager.shared.activeCity)
                        }

                        let filteredGroups = groups.filter { group in
                            if selectedMode == "Tout" { return true }
                            return group.mode?.lowercased().contains(selectedMode.lowercased()) ?? false
                                || (group.mode == nil && selectedMode == "Autre")
                        }
                        let gpeLines = currentStation.lines
                            .filter { isFutureExtensionLine($0, stationName: currentStation.name) }
                            .sorted { a, b in
                                let pA = isPrioritizedStationLine(a)
                                let pB = isPrioritizedStationLine(b)
                                if pA != pB { return pA }
                                return compareLineLabels(a.name, b.name)
                            }
                        let prioritizeGPEFirst = currentStation.prioritizedLine.map {
                            isFutureExtensionLine($0, stationName: currentStation.name)
                        } ?? false

                        if prioritizeGPEFirst && !gpeLines.isEmpty {
                            gpeLinesSection(gpeLines: gpeLines)
                        }
                        
                        let hasActiveLines = currentStation.lines.contains { !isFutureExtensionLine($0, stationName: currentStation.name) }

                        if isLoading && hasActiveLines && departures.isEmpty {
                            let activeCount = currentStation.lines.filter { !isFutureExtensionLine($0, stationName: currentStation.name) }.count
                            DeparturesSkeletonView(cardCount: min(3, max(1, activeCount)))
                        } else if filteredGroups.isEmpty && gpeLines.isEmpty {
                            let activeLines = currentStation.lines
                                .filter { !isFutureExtensionLine($0, stationName: currentStation.name) }
                                .sorted { a, b in
                                    let pA = isPrioritizedStationLine(a)
                                    let pB = isPrioritizedStationLine(b)
                                    if pA != pB { return pA }
                                    return StationLine.isOrderedBeforeForDisplay(a, b)
                                }
                            let hour = Calendar.current.component(.hour, from: Date())
                            let isNight = hour >= 1 && hour < 5
                            
                            if !activeLines.isEmpty {
                                VStack(alignment: .leading, spacing: 12) {
                                    Text("LIGNES DESSERVIES")
                                        .font(.system(.caption, design: .rounded))
                                        .fontWeight(.bold)
                                        .foregroundColor(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal)
                                        .padding(.top, 12)
                                    
                                    ForEach(activeLines) { line in
                                        HStack(spacing: 12) {
                                            LineBadge(line: line)
                                                .scaleEffect(1.2)
                                                .frame(width: 32, height: 32)
                                            
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(line.name.count < 3 ? "\(line.type.rawValue) Ligne \(line.name)" : line.name)
                                                    .font(.subheadline)
                                                    .fontWeight(.semibold)
                                                    .foregroundColor(.primary)
                                                Text(isNight ? "Service de jour terminé • Reprise à 05:30" : "Aucun départ imminent")
                                                    .font(.caption)
                                                    .foregroundColor(.secondary)
                                            }
                                            Spacer()
                                        }
                                        .padding(.vertical, 12)
                                        .padding(.horizontal)
                                        
                                        Divider()
                                            .padding(.horizontal)
                                    }
                                }
                            } else {
                                VStack(spacing: 16) {
                                    Spacer().frame(height: 20)
                                    Image(systemName: "clock.badge.exclamationmark")
                                        .font(.system(size: 40))
                                        .foregroundColor(.secondary)
                                    Text("Aucun départ trouvé")
                                        .font(.headline)
                                        .foregroundColor(.secondary)
                                    Text("Veuillez réactualiser ou réessayer plus tard.")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                        .multilineTextAlignment(.center)
                                        .padding(.horizontal)
                                }
                                .padding(.top, 20)
                            }
                        } else {
                            let categories = prioritizedCategories()
                            ForEach(categories, id: \.self) { category in
                                let categoryGroups = filteredGroups.filter { displayModeName(for: $0.mode) == category }
                                if !categoryGroups.isEmpty {
                                    VStack(alignment: .leading, spacing: 10) {
                                        Text(category.uppercased())
                                            .font(.system(.caption, design: .rounded))
                                            .fontWeight(.bold)
                                            .foregroundColor(.secondary)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.horizontal, 20)
                                            .padding(.top, 14)
                                        
                                        ForEach(categoryGroups) { group in
                                            LineGroupRowSheet(
                                                group: group,
                                                station: currentStation,
                                                liveActivityManager: liveActivityManager,
                                                departures: departures,
                                                selectedDetent: selectedDetent,
                                                onLiveActivity: { lineName, direction, times, color, textColor in
                                                    startLiveActivity(
                                                        lineName: lineName,
                                                        direction: direction,
                                                        nextDepartures: times,
                                                        lineColor: color,
                                                        textColor: textColor
                                                    )
                                                }
                                            )
                                        }
                                    }
                                }
                            }
                        }
                        
                        // Grand Paris Express lines (Estimated delivery dates)
                        if !prioritizeGPEFirst && !gpeLines.isEmpty {
                            gpeLinesSection(gpeLines: gpeLines)
                        }
                    }
                    .padding(.top, 16)
                    .padding(.bottom, 100)
                }
            }
            .scrollContentBackground(.hidden)
        }
    }

    private var duoCompactStationHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center) {
                Text(currentStation.name)
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                Spacer()

                HStack(spacing: 6) {
                    Button(action: {
                        itineraryAsDeparture = true
                        showItinerary = true
                    }) {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.right.circle.fill")
                                .font(.system(size: 12, weight: .bold))
                            Text("En partir")
                                .font(.system(size: 12, weight: .bold, design: .rounded))
                        }
                        .foregroundColor(.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                    }
                    .buttonStyle(.liquidGlassInteractive)

                    Button(action: {
                        itineraryAsDeparture = false
                        showItinerary = true
                    }) {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.turn.up.right.circle.fill")
                                .font(.system(size: 12, weight: .bold))
                            Text("Y aller")
                                .font(.system(size: 12, weight: .bold, design: .rounded))
                        }
                        .foregroundColor(colorScheme == .dark ? .black : .white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(primaryGreen)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.liquidGlassInteractive)
                }
            }

            let stats = stationDistanceAndWalkTime
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Image(systemName: "location.fill")
                        .font(.caption2)
                        .foregroundColor(Color(hex: "30B0C7"))
                    Text(stats.distanceStr)
                        .font(.system(.subheadline, design: .rounded))
                        .fontWeight(.bold)
                        .foregroundColor(primaryGreen)
                }

                Text("•").foregroundColor(.secondary).font(.caption2)

                HStack(spacing: 4) {
                    Image(systemName: "figure.walk")
                        .font(.caption2)
                        .foregroundColor(LiquidGlassTheme.warningMetricColor(for: colorScheme))
                    Text("\(stats.walkTimeMinutes) min")
                        .font(.system(.subheadline, design: .rounded))
                        .foregroundColor(.secondary)
                }

                Text("•").foregroundColor(.secondary).font(.caption2)

                HStack(spacing: 4) {
                    Image(systemName: "tram.fill")
                        .font(.caption2)
                        .foregroundColor(.red)
                    Text("\(currentStation.lines.count) lignes")
                        .font(.system(.subheadline, design: .rounded))
                        .foregroundColor(.secondary)
                }

                if let status = elevatorStatus, status.hasEquipments {
                    Text("•").foregroundColor(.secondary).font(.caption2)
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.up.and.down.square.fill")
                            .font(.caption2)
                            .foregroundColor(status.elevators.functional < status.elevators.total ? Color(hex: "FF453A") : Color(hex: "BF5AF2"))
                        Text("\(status.elevators.functional)/\(status.elevators.total)")
                            .font(.system(.caption, design: .rounded))
                            .fontWeight(.bold)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .padding(.horizontal)
        .padding(.top, 4)
        .padding(.bottom, 4)
    }

    private func setupStation() {
        self.errorMessage = nil
        self.departures = []
        self.sncfDepartures = []
        self.stationPlatforms = []
        self.mergedStation = station
        self.recomputeDepartureGroups()
        
        // Vider le buffer WebSocket pour la nouvelle station
        bufferTask?.cancel()
        wsTimeoutTask?.cancel()
        departureBuffer.removeAll()
        
        if isRunningForPreviews {
            loadDepartures(for: station)
            return
        }

        let matchedSNCF = SNCFTrainService.shared.matchingStation(for: station)
        self.sncfStation = matchedSNCF
        if let matchedSNCF {
            loadSNCFData(for: matchedSNCF, force: false)
        }
        
        // Charger immédiatement les départs pour la station d'origine (Métro / RER / réseau régional)
        let hasActiveLines = station.lines.contains { !["15", "16", "17", "18"].contains($0.name) }
        if hasActiveLines {
            loadDepartures(for: station)
        }
        
        // Lancer la recherche des bus proches et la fusion en arrière-plan (Paris/IDFM uniquement)
        loadNearbyBusesAndMerge()
        
        // Charger l'état des ascenseurs (Paris/IDFM uniquement)
        if CityManager.shared.activeCity == .paris {
            fetchElevators()
        } else {
            self.elevatorStatus = nil
        }
    }
    
    private func fetchElevators() {
        self.elevatorStatus = nil
        self.elevatorCancellable = FlowServerService.shared.fetchElevatorStatus(for: station.id)
            .sink { status in
                withAnimation(.easeInOut(duration: 0.3)) {
                    self.elevatorStatus = status
                }
            }
    }

    private func loadSNCFData(for info: SNCFStationInfo, force: Bool) {
        isLoadingSNCF = true
        let targetUIC = info.uicCode
        Task { @MainActor in
            async let fetchedDeps = SNCFTrainService.shared.fetchTrainDepartures(for: info, force: force)
            async let fetchedPlatforms = StationPlatformService.shared.platforms(for: info)
            let (deps, platforms) = await (fetchedDeps, fetchedPlatforms)
            guard self.sncfStation?.uicCode == targetUIC else { return }
            self.sncfDepartures = deps
            self.stationPlatforms = platforms
            self.isLoadingSNCF = false
        }
    }

    private func focusPlatformOnMap(trackRef: String?) {
        guard let info = sncfStation else { return }
        preferences.triggerHapticImpact(1)
        Task { @MainActor in
            let platforms = stationPlatforms.isEmpty
                ? await StationPlatformService.shared.platforms(for: info)
                : stationPlatforms
            if stationPlatforms.isEmpty {
                stationPlatforms = platforms
            }
            let payload = HighlightedStationPlatform(
                stationName: info.name,
                uicCode: info.uicCode,
                stationCoordinate: info.coordinate,
                selectedTrackRef: trackRef,
                platforms: platforms
            )
            NavigationCoordinator.shared.focusOnPlatform(payload)
            selectedDetent?.wrappedValue = NavigationCoordinator.compactRouteSheetDetent
        }
    }

    @ViewBuilder
    private func sncfTrainsAndPlatformsSection(for info: SNCFStationInfo) -> some View {
        let labeledRefs: [String] = {
            var seen = Set<String>()
            var out: [String] = []
            for plat in stationPlatforms {
                for ref in plat.refs where !ref.isEmpty && seen.insert(ref).inserted {
                    out.append(ref)
                }
            }
            return out
        }()

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("TRAINS GRANDES LIGNES & TER")
                    .font(.system(.caption, design: .rounded))
                    .fontWeight(.bold)
                    .foregroundColor(.secondary)

                Spacer()

                if !stationPlatforms.isEmpty {
                    Button {
                        focusPlatformOnMap(trackRef: nil)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "map.fill")
                                .font(.caption2.weight(.bold))
                            Text("Plan des quais")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundColor(.blue)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.blue.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)

            if !labeledRefs.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(labeledRefs.prefix(24), id: \.self) { ref in
                            let isSelected = NavigationCoordinator.shared.highlightedStationPlatform?.uicCode == info.uicCode
                                && NavigationCoordinator.shared.highlightedStationPlatform?.selectedTrackRef == ref
                            Button {
                                focusPlatformOnMap(trackRef: ref)
                            } label: {
                                Text("Voie \(ref)")
                                    .font(.system(size: 11, weight: .bold, design: .rounded))
                                    .foregroundColor(isSelected ? .white : .primary)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(
                                        isSelected ? Color.blue : Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.07),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }

            if isLoadingSNCF && sncfDepartures.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Chargement des TGV & TER...")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 20)
            } else if sncfDepartures.isEmpty {
                LiquidGlassCard(cornerRadius: 16, padding: 14) {
                    Text("Aucun départ TGV / TER imminent sur les 3 prochaines heures.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal)
            } else {
                LiquidGlassCard(cornerRadius: 18, padding: 12) {
                    VStack(spacing: 0) {
                        let visibleTrains = Array(sncfDepartures.prefix(12))
                        ForEach(Array(visibleTrains.enumerated()), id: \.element.id) { idx, dep in
                            let di = dep.displayInformations
                            let sdt = dep.stopDateTime
                            let brandLabel = di.label ?? "TER"
                            let brandColor = Color(hex: di.color ?? "004494")
                            let timeStr = DateFormat.formatTime(from: sdt.departureDateTime)
                            let remStr = DateFormat.timeRemaining(from: sdt.departureDateTime)

                            HStack(spacing: 10) {
                                LineIcon(type: .train, lineId: brandLabel, size: 28, customColor: brandColor)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(di.direction ?? "Destination")
                                            .font(.system(.subheadline, design: .rounded).weight(.semibold))
                                            .foregroundColor(.primary)
                                            .lineLimit(1)

                                        if let num = sdt.trainNumber, !num.isEmpty {
                                            Text("n°\(num)")
                                                .font(.caption2.weight(.medium))
                                                .foregroundColor(.secondary)
                                        }
                                    }

                                    HStack(spacing: 6) {
                                        Text(timeStr)
                                            .font(.caption.weight(.bold))
                                            .foregroundColor(.primary)
                                        if !remStr.isEmpty {
                                            Text("• \(remStr)")
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                        }
                                        if sdt.isCancelled == true {
                                            Text("Supprimé")
                                                .font(.caption2.weight(.bold))
                                                .foregroundColor(.red)
                                        } else if let delay = sdt.delayMinutes, delay > 0 {
                                            Text("+\(delay) min")
                                                .font(.caption2.weight(.bold))
                                                .foregroundColor(.orange)
                                        }
                                    }
                                }

                                Spacer()

                                if let track = sdt.platform, !track.isEmpty {
                                    Button {
                                        focusPlatformOnMap(trackRef: track)
                                    } label: {
                                        HStack(spacing: 3) {
                                            Image(systemName: "mappin.and.ellipse")
                                                .font(.system(size: 10, weight: .bold))
                                            Text(track.lowercased().contains("hall") ? track : "Voie \(track)")
                                                .font(.system(size: 11, weight: .heavy, design: .rounded))
                                        }
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 6)
                                        .background(Color.blue, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 8)

                            if idx < visibleTrains.count - 1 {
                                Divider()
                            }
                        }

                        Text("Données SNCF (ODbL), via Train Nomade")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .padding(.top, 6)
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    @ViewBuilder
    private func regionalAPIKeyHintBanner(for city: FlowCityId) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "key.fill")
                .font(.subheadline)
                .foregroundColor(.indigo)
            VStack(alignment: .leading, spacing: 2) {
                Text("Clé API optionnelle (\(city.shortNetworkBadge))")
                    .font(.caption.weight(.bold))
                Text("Ajoutez votre clé gratuite dans Mon Compte → Clés API pour le temps réel urbain \(city.shortName).")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding(12)
        .background(Color.indigo.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal)
    }

    private func loadNearbyBusesAndMerge() {
        if isRunningForPreviews || station.mainType == .bus || CityManager.shared.activeCity != .paris {
            self.mergedStation = station
            return
        }
        
        let stationId = station.id
        let stationLat = station.latitude
        let stationLon = station.longitude
        let stationPlatforms = station.platforms
        let stationLines = station.lines
        let stationName = station.name
        let stationCoordinate = station.coordinate
        let stationMainType = station.mainType
        let stationCity = station.city
        
        Task {
            let container = SwiftDataStack.shared.container
            let backgroundContext = ModelContext(container)
            
            let latDelta = 0.0032
            let lonDelta = 0.0048
            let minLat = stationLat - latDelta
            let maxLat = stationLat + latDelta
            let minLon = stationLon - lonDelta
            let maxLon = stationLon + lonDelta
            
            let descriptor = FetchDescriptor<StopPointModel>(
                predicate: #Predicate<StopPointModel> { stop in
                    stop.type == "Bus" &&
                    stop.latitude >= minLat && stop.latitude <= maxLat &&
                    stop.longitude >= minLon && stop.longitude <= maxLon
                }
            )
            
            do {
                let entities = try backgroundContext.fetch(descriptor)
                if entities.isEmpty {
                    await MainActor.run {
                        if self.station.id == stationId {
                            self.mergedStation = self.station
                        }
                    }
                    return
                }
                
                let centerLoc = CLLocation(latitude: stationLat, longitude: stationLon)
                let filteredEntities = entities.filter { entity in
                    let entityLoc = CLLocation(latitude: entity.latitude, longitude: entity.longitude)
                    return centerLoc.distance(from: entityLoc) <= 350.0
                }
                
                if filteredEntities.isEmpty {
                    await MainActor.run {
                        if self.station.id == stationId {
                            self.mergedStation = self.station
                        }
                    }
                    return
                }
                
                var newPlatforms = stationPlatforms
                var existingLines = stationLines
                
                for entity in filteredEntities {
                    let physicalId = entity.physicalStopId
                    let name = entity.name
                    let lineName = entity.lineName
                    
                    if !newPlatforms.contains(where: { $0.id == physicalId && $0.lineName == lineName }) {
                        newPlatforms.append(
                            StopPoint(
                                id: physicalId,
                                stopAreaId: entity.stopAreaId,
                                name: name,
                                coordinate: CLLocationCoordinate2D(latitude: entity.latitude, longitude: entity.longitude),
                                type: .bus,
                                lineName: lineName
                            )
                        )
                    }
                    
                    if !existingLines.contains(where: { $0.name == lineName && $0.type == .bus }) {
                        existingLines.append(StationLine(name: lineName, type: .bus))
                    }
                }
                
                let stationPrioritizedLine = self.station.prioritizedLine
                existingLines.sort { a, b in
                    if let prio = stationPrioritizedLine {
                        let aIsPrio = a.id == prio.id
                        let bIsPrio = b.id == prio.id
                        if aIsPrio != bIsPrio { return aIsPrio }
                    }
                    return StationLine.isOrderedBeforeForDisplay(a, b)
                }
                
                let merged = MapStation(
                    id: stationId,
                    name: stationName,
                    coordinate: stationCoordinate,
                    platforms: newPlatforms,
                    isHub: true,
                    mainType: stationMainType,
                    lines: existingLines,
                    city: stationCity,
                    prioritizedLine: stationPrioritizedLine,
                    uicCode: self.station.uicCode
                )
                
                await MainActor.run {
                    if self.station.id == stationId {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            self.mergedStation = merged
                            self.recomputeDepartureGroups()
                        }
                        
                        // Re-fetch departures if new bus lines were added
                        let hasActiveLines = merged.lines.contains { !["15", "16", "17", "18"].contains($0.name) }
                        if hasActiveLines {
                            loadDepartures(for: merged)
                        }
                    }
                }
            } catch {
                print("❌ Error fetching nearby buses in background: \(error)")
                await MainActor.run {
                    if self.station.id == stationId {
                        self.mergedStation = self.station
                    }
                }
            }
        }
    }

    private func normalizeLineName(_ name: String) -> String {
        let upper = name.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if upper.hasPrefix("T") && upper.count > 1, upper.contains(where: { $0.isNumber }) {
            return String(upper.dropFirst())
        }
        return upper
    }
    
    private func getTransportType(from mode: String?) -> TransportType {
        guard let mode = mode?.lowercased().folding(options: .diacriticInsensitive, locale: .current) else { return .bus }
        if mode.contains("metro") || mode.contains("subway") { return .metro }
        if mode.contains("rer") || mode.contains("rapidtransit") { return .rer }
        if mode.contains("tram") { return .tram }
        if mode.contains("train") || mode.contains("transilien") || mode.contains("localtrain") { return .transilien }
        if mode.contains("cable") { return .cable }
        return .bus
    }

    private func recomputeDepartureGroups() {
        FlowPerformanceProfiler.measure("GroupStationDepartures") {
            let groups = groupDepartures(departures)
            cachedLineGroups = groups
            cachedAvailableModes = getAvailableModes(from: groups)
        }
    }

    private func groupDepartures(_ departures: [Departure]) -> [LineGroup] {
        var groups: [String: LineGroup] = [:]
        var firstFutureDates: [String: Date] = [:]

        for dep in departures {
            let info = dep.displayInformations
            guard let label = info.label, !label.isEmpty else { continue }
            let type = getTransportType(from: info.commercial_mode)
            if isFutureExtensionLine(StationLine(name: label, type: type), stationName: currentStation.name) {
                continue
            }
            let lineKey = "\(label)-\(type.rawValue)"
            guard let date = DateFormat.navitia.date(from: dep.stopDateTime.departureDateTime) else { continue }

            let minutesAway = Int(date.timeIntervalSinceNow / 60)

            if groups[lineKey] == nil {
                groups[lineKey] = LineGroup(
                    id: lineKey,
                    label: label,
                    color: info.color ?? "000000",
                    text_color: info.textColor,
                    network: info.network,
                    mode: info.commercial_mode,
                    directions: []
                )
            }

            // Mémoriser le prochain départ futur (même très loin)
            if date > Date() {
                if let existing = firstFutureDates[lineKey] {
                    if date < existing { firstFutureDates[lineKey] = date }
                } else {
                    firstFutureDates[lineKey] = date
                }
            }

            // N'afficher que les départs dans les 120 prochains minutes
            guard minutesAway >= 0 && minutesAway < 120 else { continue }
            let timeStr = "\(minutesAway) min"

            let dirName = info.direction ?? "Inconnue"
            let rawHeadsign = info.headsign?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .uppercased()
            let missionCode: String? = {
                guard type == .rer || type == .transilien || type == .train else { return nil }
                if let hs = rawHeadsign, hs.count >= 3 && hs.count <= 6 {
                    return hs
                }
                return MissionCodeCatalog.missionCode(
                    forLine: label,
                    type: type,
                    originName: currentStation.name,
                    terminusName: dirName
                )
            }()
            let slot = DepartureSlot(time: timeStr, missionCode: missionCode)
            if var group = groups[lineKey],
                let dirIndex = group.directions.firstIndex(where: { $0.direction == dirName })
            {
                if group.directions[dirIndex].slots.count < 2 {
                    group.directions[dirIndex].slots.append(slot)
                    groups[lineKey] = group
                }
            } else {
                groups[lineKey]?.directions.append(
                    DirectionGroup(id: "\(lineKey)-\(dirName)", direction: dirName, slots: [slot]))
            }
        }

        // Marquer les lignes hors service avec l'heure de reprise
        for (lineKey, firstDate) in firstFutureDates {
            if var group = groups[lineKey], group.directions.isEmpty {
                group.resumeTime = DateFormat.shortTime.string(from: firstDate)
                groups[lineKey] = group
            }
        }

        // Add local lines that have no departures at all (to show they serve the station but are out of service)
        let allLocalLines = currentStation.lines
        for localLine in allLocalLines {
            if isFutureExtensionLine(localLine, stationName: currentStation.name) {
                continue
            }
            if localLine.type == .bus {
                let isReplacement = allLocalLines.contains { other in
                    other.name == localLine.name && other.type != .bus
                }
                if isReplacement {
                    continue
                }
            }
            
            let lineKey = "\(localLine.name)-\(localLine.type.rawValue)"
            
            let normalizedLocal = normalizeLineName(localLine.name)
            let alreadyExists = groups.values.contains { group in
                let groupType = getTransportType(from: group.mode)
                return normalizeLineName(group.label) == normalizedLocal && groupType == localLine.type
            }
            
            if !alreadyExists {
                let modeName: String
                switch localLine.type {
                case .metro: modeName = "Métro"
                case .rer: modeName = "RER"
                case .tram: modeName = "Tramway"
                case .transilien, .train: modeName = "Train"
                case .bus: modeName = "Bus"
                case .cable: modeName = "Câble"
                }
                
                let defaultResumeTime: String?
                switch localLine.type {
                case .metro:
                    defaultResumeTime = "05:30"
                case .rer:
                    defaultResumeTime = "05:15"
                case .tram:
                    defaultResumeTime = "05:00"
                case .transilien, .train:
                    defaultResumeTime = "05:00"
                case .bus:
                    defaultResumeTime = "05:30"
                default:
                    defaultResumeTime = nil
                }
                
                if station.cityId == .paris && localLine.type == .metro && ["15", "16", "17", "18"].contains(localLine.name) {
                    continue
                }
                
                let busIdHint = (station.cityId == .paris && localLine.type == .bus)
                    ? station.platforms.first(where: { $0.type == .bus && $0.lineName == localLine.name })?.stopAreaId
                    : nil
                let resolvedColors = CityCharter.resolveColors(
                    name: localLine.name,
                    type: localLine.type,
                    city: station.cityId,
                    lineIdHint: busIdHint
                )
                let colorHex = resolvedColors.bgHex
                
                let hour = Calendar.current.component(.hour, from: Date())
                let isNight = hour >= 1 && hour < 5

                groups[lineKey] = LineGroup(
                    id: lineKey,
                    label: localLine.name,
                    color: colorHex,
                    text_color: resolvedColors.textHex,
                    network: modeName,
                    mode: modeName,
                    directions: [],
                    resumeTime: isNight ? defaultResumeTime : nil
                )
            }
        }

        return groups.values.sorted { a, b in
            let prioA = isPrioritizedGroup(a)
            let prioB = isPrioritizedGroup(b)
            if prioA != prioB { return prioA }
            let priorityA = modePriority(a.mode)
            let priorityB = modePriority(b.mode)
            if priorityA != priorityB { return priorityA < priorityB }
            return compareLineLabels(a.label, b.label)
        }.map { group in
            var newGroup = group
            newGroup.directions.sort { $0.direction < $1.direction }
            return newGroup
        }
    }

    private func isPrioritizedGroup(_ group: LineGroup) -> Bool {
        guard let prio = currentStation.prioritizedLine else { return false }
        let groupType = getTransportType(from: group.mode)
        return normalizeLineName(group.label) == normalizeLineName(prio.name) && groupType == prio.type
    }

    private func isPrioritizedStationLine(_ line: StationLine) -> Bool {
        guard let prio = currentStation.prioritizedLine else { return false }
        return normalizeLineName(line.name) == normalizeLineName(prio.name) && line.type == prio.type
    }

    private func prioritizedCategories() -> [String] {
        var categories = ["Métro", "RER", "Tramway", "Train", "Bus", "Autre"]
        guard let prio = currentStation.prioritizedLine else { return categories }
        let prioCategory: String
        switch prio.type {
        case .metro: prioCategory = "Métro"
        case .rer: prioCategory = "RER"
        case .tram: prioCategory = "Tramway"
        case .transilien, .train: prioCategory = "Train"
        case .bus: prioCategory = "Bus"
        case .cable: prioCategory = "Autre"
        }
        if let idx = categories.firstIndex(of: prioCategory) {
            categories.remove(at: idx)
            categories.insert(prioCategory, at: 0)
        }
        return categories
    }

    private func isFutureExtensionLine(_ line: StationLine, stationName: String) -> Bool {
        if line.type == .metro && ["15", "16", "17", "18"].contains(line.name) {
            return true
        }
        if line.type == .rer && line.name == "E" {
            let lower = stationName.lowercased()
                .folding(options: .diacriticInsensitive, locale: .current)
            let eoleWestKeywords = [
                "houilles", "poissy", "villennes", "vernouillet",
                "mureaux", "aubergenville", "epone", "mantes"
            ]
            return eoleWestKeywords.contains(where: { lower.contains($0) })
        }
        if line.type == .tram && ["T1", "T4", "T7", "T8", "T11", "T13"].contains(line.name) {
            return currentStation.platforms.contains(where: { $0.id.hasPrefix("PROJ_\(line.name)_") })
        }
        return false
    }

    @ViewBuilder
    private func gpeLinesSection(gpeLines: [StationLine]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            let hasOnlyGPE = gpeLines.allSatisfy { $0.type == .metro && ["15", "16", "17", "18"].contains($0.name) }
            Text(hasOnlyGPE ? "GRAND PARIS EXPRESS (EN CONSTRUCTION)" : "PROLONGEMENTS & GPE (EN CONSTRUCTION)")
                .font(.system(.caption, design: .rounded))
                .fontWeight(.bold)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 14)

            ForEach(gpeLines) { gpeLine in
                LiquidGlassCard(cornerRadius: 18, padding: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            if AssetPresenceCache.exists(gpeLine.assetName) {
                                Image(gpeLine.assetName)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 36, height: 36)
                            } else {
                                Circle()
                                    .fill(resolveLineColor(gpeLine.name, type: .metro))
                                    .frame(width: 30, height: 30)
                                    .overlay(
                                        Text(gpeLine.name)
                                            .font(.subheadline)
                                            .bold()
                                            .foregroundColor(.white)
                                    )
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text(gpeLine.type == .rer ? "RER \(gpeLine.name) — Prolongement Ouest" : (gpeLine.type == .tram ? "Tramway \(gpeLine.name) — Prolongement" : "Métro Ligne \(gpeLine.name)"))
                                    .font(.subheadline)
                                    .fontWeight(.semibold)
                                    .foregroundColor(.primary)
                                Text(gpeLine.type == .metro ? "Société des Grands Projets" : "Île-de-France Mobilités")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                        }

                        // Delivery Date Box
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Date de livraison estimée")
                                    .font(.caption)
                                    .foregroundColor(.secondary)

                                Text(getGPEDeliveryDate(lineName: gpeLine.name, stationName: currentStation.name))
                                    .font(.subheadline)
                                    .bold()
                                    .foregroundColor(.blue)
                            }
                            Spacer()
                            Image(systemName: "calendar")
                                .font(.title3)
                                .foregroundColor(.blue)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                        )
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 4)
            }
        }
    }

    private func loadDepartures(for targetStation: MapStation? = nil, force: Bool = false) {
        let activeStation = targetStation ?? currentStation
        
        if isRunningForPreviews {
            let nowStr = DateFormat.navitia.string(from: Date())
            let minutesLater = DateFormat.navitia.string(from: Date().addingTimeInterval(300))
            let tenMinutesLater = DateFormat.navitia.string(from: Date().addingTimeInterval(600))
            
            let mockDepartures: [Departure] = [
                Departure(
                    displayInformations: DisplayInformations(
                        direction: "La Défense",
                        label: "1",
                        code: "1",
                        color: "FFCD00",
                        commercial_mode: "Métro",
                        network: "Métro",
                        textColor: "000000",
                        name: "Ligne 1"
                    ),
                    stopDateTime: StopDateTime(departureDateTime: minutesLater)
                ),
                Departure(
                    displayInformations: DisplayInformations(
                        direction: "Château de Vincennes",
                        label: "1",
                        code: "1",
                        color: "FFCD00",
                        commercial_mode: "Métro",
                        network: "Métro",
                        textColor: "000000",
                        name: "Ligne 1"
                    ),
                    stopDateTime: StopDateTime(departureDateTime: tenMinutesLater)
                ),
                Departure(
                    displayInformations: DisplayInformations(
                        direction: "Saint-Germain-en-Laye",
                        label: "A",
                        code: "A",
                        color: "5291CE",
                        commercial_mode: "RER",
                        network: "RER",
                        textColor: "FFFFFF",
                        name: "RER A"
                    ),
                    stopDateTime: StopDateTime(departureDateTime: nowStr)
                )
            ]
            self.departures = mockDepartures
            self.isLoading = false
            self.recomputeDepartureGroups()
            return
        }

        isLoading = true
        errorMessage = nil

        if force, let activeSncfStation = sncfStation {
            loadSNCFData(for: activeSncfStation, force: true)
        }

        // Réseaux régionaux hors Paris ("regional:<cityId>:<stopId>")
        let regionalPlatforms = activeStation.platforms.filter { $0.id.hasPrefix("regional:") }
        if !regionalPlatforms.isEmpty, CityManager.shared.activeCity != .paris {
            let activeCity = CityManager.shared.activeCity
            let rawStopIds = Array(Set(regionalPlatforms.map { RegionalTransitService.stripRegionalPrefix($0.id) }))
            Task { @MainActor in
                let regionalDeps = await RegionalTransitService.shared.fetchDepartures(
                    city: activeCity,
                    stopIds: rawStopIds,
                    stationName: activeStation.name
                )
                guard self.currentStation.id == activeStation.id else { return }
                self.departures = regionalDeps
                self.isLoading = false
                self.recomputeDepartureGroups()
            }
            return
        }

        var queryIds = Set<String>()
        var queryIdTypes = [String: TransportType]()
        
        for platform in activeStation.platforms {
            let id: String
            if platform.type == .bus {
                id = platform.id.contains("stop_point:") ? platform.id : "stop_point:\(platform.id)"
            } else {
                // Pour le métro/RER/train, si le stopAreaId contient la lettre "C" (ex: IDFM:C01374),
                // Navitia ne supporte pas cet ID logique de regroupement et renvoie 404.
                // On utilise alors directement le stopPointId (physique) de la plateforme.
                if !platform.stopAreaId.isEmpty && !platform.stopAreaId.contains("IDFM:C") && !platform.stopAreaId.contains(":C") {
                    id = platform.stopAreaId.contains("stop_area:") ? platform.stopAreaId : "stop_area:\(platform.stopAreaId)"
                } else if platform.id.contains("IDFM:") {
                    id = platform.id.contains("stop_point:") ? platform.id : "stop_point:\(platform.id)"
                } else {
                    print("⚠️ Impossible de requêter les départs pour une plateforme locale sans référence IDFM : \(platform.id)")
                    continue
                }
            }
            queryIds.insert(id)
            
            // Conserver le type de transport le plus prioritaire associé à cet ID
            if let existingType = queryIdTypes[id] {
                if platform.type.priority > existingType.priority {
                    queryIdTypes[id] = platform.type
                }
            } else {
                queryIdTypes[id] = platform.type
            }
        }
        
        print("🏪 Station: \(activeStation.name)")
        print("📡 Constructed Query IDs: \(queryIds)")
        
        if queryIds.isEmpty {
            print("⚠️ No query IDs found for departures")
            self.isLoading = false
            return
        }

        // Tri par type de transport (priorité décroissante : Métro > RER > Tram > Train > Câble > Bus)
        let sortedIds = Array(queryIds).sorted { id1, id2 in
            let priority1 = queryIdTypes[id1]?.priority ?? 0
            let priority2 = queryIdTypes[id2]?.priority ?? 0
            if priority1 != priority2 {
                return priority1 > priority2
            }
            return id1 < id2
        }

        // Limiter pour économiser le quota (plus généreux si WebSocket connecté)
        let limit = (FlowServerService.shared.isEnabled && FlowServerService.shared.isConnected) ? 50 : 25
        let limitedIds = Array(sortedIds.prefix(limit))
        print("📡 Fetching departures for \(limitedIds.count) IDs (limit \(limit)): \(limitedIds)")
        
        if FlowServerService.shared.isEnabled && FlowServerService.shared.isConnected {
            print("📡 WebSocket connectée : Souscription aux horaires temps réel pour \(limitedIds.count) IDs")
            FlowServerService.shared.sendSubscribeStation(stopIds: limitedIds)
            wsTimeoutTask?.cancel()
            wsTimeoutTask = Task {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    if self.isLoading {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            self.isLoading = false
                            self.recomputeDepartureGroups()
                        }
                    }
                }
            }
            return
        }
        
        print("📡 Mode REST Direct IDFM : Récupération pour \(limitedIds.count) IDs: \(limitedIds)")
        
        let publishers = limitedIds.map { id in
            IDFMService.shared.fetchDepartures(for: id, force: force)
                .catch { error -> Just<[Departure]> in
                    print("⚠️ Error for departures query \(id): \(error)")
                    return Just([])
                }
        }
        
        cancellable = Publishers.MergeMany(publishers)
            .collect()
            .map { results in
                results.flatMap { $0 }.sorted {
                    $0.stopDateTime.departureDateTime < $1.stopDateTime.departureDateTime
                }
            }
            .receive(on: DispatchQueue.main)
            .sink(
                receiveCompletion: { completion in
                    self.isLoading = false
                    if case .failure(let error) = completion {
                        self.errorMessage = error.localizedDescription
                        print("❌ Error fetching departures: \(error)")
                    }
                },
                receiveValue: { allDepartures in
                    self.departures = allDepartures
                    self.recomputeDepartureGroups()
                    print("✅ Received \(allDepartures.count) departures")
                })
    }

    private func formatDate(_ dateString: String) -> String {
        return DateFormat.formatTime(from: dateString)
    }

    private func timeRemaining(_ dateString: String) -> String {
        return DateFormat.timeRemaining(from: dateString)
    }

    private func startLiveActivity(
        lineName: String, direction: String, nextDepartures: [String], lineColor: String,
        textColor: String
    ) {
        print("🚀 Starting Live Activity for \(lineName) → \(direction)")

        guard !nextDepartures.isEmpty else {
            print("⚠️ No departures available")
            errorMessage = "Aucun horaire disponible."
            return
        }

        let departuresToUse = Array(nextDepartures.prefix(2))

        // 1. Collecter des identifiants d'arrêts robustes pour cette ligne
        var targetStopIds = Set<String>()
        
        // a) Plateformes correspondant à la ligne
        for platform in currentStation.platforms {
            let lineMatches = platform.lineName.isEmpty ||
                              platform.lineName.lowercased() == lineName.lowercased() ||
                              lineName.lowercased().contains(platform.lineName.lowercased()) ||
                              platform.lineName.lowercased().contains(lineName.lowercased())
            guard lineMatches else { continue }

            if !platform.stopAreaId.isEmpty && !platform.stopAreaId.contains("IDFM:C") && !platform.stopAreaId.contains(":C") {
                let id = platform.stopAreaId.contains("stop_area:") ? platform.stopAreaId : "stop_area:\(platform.stopAreaId)"
                targetStopIds.insert(id)
            } else if platform.id.contains("IDFM:") {
                let id = platform.id.contains("stop_point:") ? platform.id : "stop_point:\(platform.id)"
                targetStopIds.insert(id)
            }
        }

        // b) Points d'arrêt physiques réels issus des départs chargés
        for dep in departures {
            let info = dep.displayInformations
            let label = info.label ?? info.code ?? ""
            if label.lowercased() == lineName.lowercased() || label.replacingOccurrences(of: "T", with: "").lowercased() == lineName.replacingOccurrences(of: "T", with: "").lowercased(),
               let spId = dep.stopDateTime.stopPoint?.id, !spId.isEmpty {
                let cleanSpId = spId.contains("stop_point:") ? spId : "stop_point:\(spId)"
                targetStopIds.insert(cleanSpId)
            }
        }

        // c) Fallback : si targetStopIds est vide, utiliser les stop IDs valides de la station
        if targetStopIds.isEmpty {
            for platform in currentStation.platforms {
                if !platform.stopAreaId.isEmpty && !platform.stopAreaId.contains("IDFM:C") && !platform.stopAreaId.contains(":C") {
                    let id = platform.stopAreaId.contains("stop_area:") ? platform.stopAreaId : "stop_area:\(platform.stopAreaId)"
                    targetStopIds.insert(id)
                } else if platform.id.contains("IDFM:") {
                    let id = platform.id.contains("stop_point:") ? platform.id : "stop_point:\(platform.id)"
                    targetStopIds.insert(id)
                }
            }
        }

        LiveActivityManager.shared.startLiveActivity(
            stationName: currentStation.name,
            lineName: lineName,
            direction: direction,
            nextDepartures: departuresToUse,
            stopIds: Array(targetStopIds),
            lineColor: lineColor,
            textColor: textColor
        )
    }

    private func modePriority(_ mode: String?) -> Int {
        guard let m = mode?.lowercased() else { return 99 }
        if m.contains("tram") { return 0 }
        if m.contains("metro") || m.contains("métro") { return 1 }
        if m.contains("rer") || m.contains("train") || m.contains("transilien") { return 2 }
        if m.contains("cable") || m.contains("câble") { return 3 }
        if m.contains("bus") { return 4 }
        return 5
    }

    private func displayModeName(for mode: String?) -> String {
        guard let m = mode?.lowercased() else { return "Autre" }
        if m.contains("metro") || m.contains("métro") { return "Métro" }
        if m.contains("rer") { return "RER" }
        if m.contains("tram") { return "Tramway" }
        if m.contains("train") || m.contains("transilien") { return "Train" }
        if m.contains("bus") { return "Bus" }
        return "Autre"
    }

    private func compareLineLabels(_ a: String, _ b: String) -> Bool {
        let cleanA = a.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanB = b.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyA = (cleanA.uppercased().hasPrefix("T") && cleanA.count > 1 && cleanA.dropFirst().first?.isNumber == true)
            ? String(cleanA.dropFirst())
            : cleanA
        let keyB = (cleanB.uppercased().hasPrefix("T") && cleanB.count > 1 && cleanB.dropFirst().first?.isNumber == true)
            ? String(cleanB.dropFirst())
            : cleanB
        return keyA.localizedStandardCompare(keyB) == .orderedAscending
    }

    private func getAvailableModes(from groups: [LineGroup]) -> [String] {
        let modes = Set(groups.compactMap { group -> String? in
            guard let mode = group.mode else { return nil }
            let lower = mode.lowercased()
            if lower == "metro" || lower.contains("metro") {
                return "Métro"
            } else if lower == "rer" {
                return "RER"
            } else if lower == "tram" || lower.contains("tram") {
                return "Tramway"
            } else if lower == "bus" {
                return "Bus"
            } else if lower == "train" || lower.contains("transilien") {
                return "Train"
            }
            return mode.capitalized
        })
        let orderPriority: [String: Int] = [
            "tramway": 0,
            "métro": 1,
            "rer": 2,
            "train": 3,
            "bus": 4
        ]
        return Array(modes).sorted { a, b in
            let pA = orderPriority[a.lowercased()] ?? 99
            let pB = orderPriority[b.lowercased()] ?? 99
            if pA != pB {
                return pA < pB
            }
            return a < b
        }
    }

    private static let sudStations: [String] = [
        "Pont de Sèvres", "Issy", "Clamart", "Châtillon", "Bagneux", "Arcueil", 
        "Villejuif", "Vitry", "Ardoines", "Vert de Maisons", "Créteil", 
        "Saint-Maur", "Champigny", "Bry", "Noisy"
    ]
    private static let lateStations: [String] = ["Chelles", "Noisy"]

    private func getGPEDeliveryDate(lineName: String, stationName: String) -> String {
        if lineName == "E" {
            return "Février 2027"
        }
        if lineName == "T1" {
            return "Horizon 2028 – 2032"
        }
        if lineName == "T4" {
            return "À confirmer (Études)"
        }
        if lineName == "T7" {
            return "Fin 2031"
        }
        if lineName == "T8" {
            return "Mi-2031"
        }
        if lineName == "T11" {
            return "Horizon 2038"
        }
        if lineName == "T13" {
            return "Fin 2028"
        }
        switch lineName {
        case "15":
            if Self.sudStations.contains(where: { stationName.contains($0) }) {
                return "Automne 2027 (Ligne 15 Sud)"
            } else {
                return "Horizon 2031 (Ligne 15 Est/Ouest)"
            }
        case "16":
            if Self.lateStations.contains(where: { stationName.contains($0) }) {
                return "Horizon 2029 - 2030"
            } else {
                return "Horizon 2028"
            }
        case "17":
            if stationName.contains("Mesnil") {
                return "Horizon 2030"
            } else if stationName.contains("Expositions") || stationName.contains("Roissy") || stationName.contains("Charles de Gaulle") {
                return "Horizon 2029 - 2030"
            } else {
                return "Horizon 2028"
            }
        case "18":
            if stationName.contains("Versailles") || stationName.contains("Saint-Quentin") || stationName.contains("Guyancourt") || stationName.contains("Satory") {
                return "Horizon 2030"
            } else if stationName.contains("Orly") || stationName.contains("Antonypole") {
                return "Horizon 2027"
            } else {
                return "Fin 2026 / Début 2027"
            }
        default:
            return "Mise en service prochaine"
        }
    }
}
// MARK: - Sub-view extraite pour éviter les timeouts du compilateur Swift
private struct LineGroupRowSheet: View {
    // Types locaux miroirs de StationDetailSheet
    typealias LineGroup = StationDetailSheet.LineGroup

    let group: LineGroup
    let station: MapStation
    let liveActivityManager: LiveActivityManager
    let departures: [Departure]
    var selectedDetent: Binding<PresentationDetent>? = nil
    let onLiveActivity: (String, String, [String], String, String) -> Void
    @Environment(\.colorScheme) var colorScheme
    @ObservedObject var favoritesService = FavoritesService.shared



    private var timeColor: Color {
        colorScheme == .dark ? Color(hex: "30D158") : Color(hex: "008543")
    }

    var body: some View {
        LiquidGlassCard(cornerRadius: 18, padding: 14) {
            VStack(alignment: .leading, spacing: 12) {
                // En-tête : badge ligne + réseau
                lineHeader
                
                // Contenu
                if let resume = group.resumeTime {
                    nightServiceView(resume: resume)
                } else {
                    directionsView
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 4)
    }

    private var lineHeader: some View {
        HStack(spacing: 10) {
            let lineType = mapModeToType(group.mode)
            let activeCity = station.cityId
            if let assetName = CityCharter.resolvedSVGAssetName(lineId: group.label, type: lineType, city: activeCity, preferSquare: false) {
                Image(assetName)
                    .resizable()
                    .scaledToFit()
                    .frame(height: activeCity == .lyon ? 30 : 36)
                    .frame(maxWidth: activeCity == .lyon ? 96 : 36)
            } else {
                let resolved = CityCharter.resolveColors(name: group.label, type: lineType, city: activeCity)
                let fallbackColor = group.color.isEmpty || group.color == "000000" ? resolved.bg : Color(hex: group.color)
                let badgeColor = (activeCity == .toulon && group.label == "15") ? Color(hex: group.color) : fallbackColor
                let textColor = (group.text_color?.isEmpty == false) ? Color(hex: group.text_color!) : resolved.text
                let displayLabel = CityCharter.displayLabel(lineId: group.label, type: lineType, city: activeCity)
                let shape = CityCharter.badgeShape(lineId: group.label, type: lineType, city: activeCity)
                let useIDFFont = CityCharter.usesIDFVoyageurFont(type: lineType, city: activeCity)

                switch shape {
                case .circle:
                    Text(displayLabel)
                        .font(.subheadline).bold()
                        .foregroundColor(textColor)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(badgeColor))
                case .batobus:
                    HStack(spacing: 4) {
                        Image(systemName: "ferry.fill")
                            .font(.system(size: 13, weight: .bold))
                        Text(displayLabel)
                            .font(.subheadline.bold())
                    }
                    .foregroundColor(textColor)
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(Capsule().fill(badgeColor))
                case .capsule:
                    Text(displayLabel)
                        .font(.subheadline.bold())
                        .foregroundColor(textColor)
                        .padding(.horizontal, 10)
                        .frame(minWidth: 34, minHeight: 32)
                        .background(Capsule().fill(badgeColor))
                case .tramStripes, .roundedSquare:
                    Text(displayLabel)
                        .font(useIDFFont ? .custom("IDFVoyageur-Medium", size: 15) : .subheadline.bold())
                        .foregroundColor(textColor)
                        .padding(.horizontal, (lineType == .bus || displayLabel.count > 2) ? 8 : 4)
                        .frame(minWidth: lineType == .bus ? 44 : 34, minHeight: 34)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(badgeColor))
                }
            }
            if let network = group.network {
                Text(network).font(.caption).foregroundColor(.secondary)
            }
            
            Spacer()
            
            HStack(spacing: 8) {
                Button(action: {
                    showFullLineOnMap(lineType: lineType)
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "point.topleft.down.to.point.bottomright.curvepath.fill")
                            .font(.system(size: 12, weight: .bold))
                        Text("Voir la ligne")
                            .font(.caption)
                            .fontWeight(.semibold)
                    }
                    .foregroundColor(.blue)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.06))
                    .clipShape(Capsule())
                }
                .buttonStyle(.liquidGlassInteractive)

                let isFav = favoritesService.isFavoriteLine(lineId: group.label, type: lineType, stationId: station.id)
                Button(action: {
                    favoritesService.toggleFavoriteLine(
                        lineId: group.label,
                        type: lineType,
                        stationId: station.id,
                        stationName: station.name,
                        color: group.color,
                        textColor: group.text_color
                    )
                }) {
                    Image(systemName: isFav ? "star.fill" : "star")
                        .foregroundColor(isFav ? .yellow : .primary)
                        .font(.system(size: 14, weight: .bold))
                        .frame(width: 32, height: 32)
                        .background(colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.06), in: Circle())
                }
                .buttonStyle(.liquidGlassInteractive)
            }
        }
    }

    private func mapModeToType(_ mode: String?) -> TransportType {
        guard let mode = mode?.lowercased().folding(options: .diacriticInsensitive, locale: .current) else { return .bus }
        if mode.contains("metro") || mode.contains("subway") { return .metro }
        if mode.contains("rer") || mode.contains("rapidtransit") { return .rer }
        if mode.contains("tram") { return .tram }
        if mode.contains("train") || mode.contains("transilien") || mode.contains("localtrain") { return .transilien }
        if mode.contains("cable") { return .cable }
        return .bus
    }

    private func showFullLineOnMap(lineType: TransportType) {
        let lineName = group.label
        let preferredColor = group.color.isEmpty ? nil : Color(hex: group.color)

        Task {
            guard let preview = await MapDataService.shared.buildFocusedLinePreview(
                lineName: lineName,
                type: lineType,
                preferredColor: preferredColor
            ) else {
                return
            }

            await MainActor.run {
                NavigationCoordinator.shared.showLinePreview(preview)
            }
        }
    }

    @ViewBuilder
    private func nightServiceView(resume: String) -> some View {
        let hour = Calendar.current.component(.hour, from: Date())
        let isNight = hour >= 1 && hour < 5

        HStack(spacing: 10) {
            Image(systemName: isNight ? "moon.zzz.fill" : "clock.badge.exclamationmark")
                .font(.body)
                .foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(isNight ? "Hors service" : "Aucun départ imminent")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Text(isNight ? "Reprise du service à \(resume)" : "Prochain passage à \(resume)")
                    .font(.subheadline).bold()
                    .foregroundColor(.primary)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
        )
    }

    private var directionsView: some View {
        VStack(spacing: 0) {
            if group.directions.isEmpty {
                HStack {
                    Text("Aucune information en temps réel")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            } else {
                ForEach(Array(group.directions.enumerated()), id: \.element.id) { index, direction in
                    directionRow(direction: direction, index: index)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
        )
    }

    private func directionRow(direction: StationDetailSheet.DirectionGroup, index: Int) -> some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(direction.direction)
                        .font(.subheadline)
                        .foregroundColor(.primary)
                        .lineLimit(2)
                    HStack(spacing: 4) {
                        let allLongWait = direction.times.allSatisfy { time in
                            let parts = time.split(separator: " ", maxSplits: 1)
                            let val = Int(String(parts.first ?? "0")) ?? 0
                            return val > 59
                        }
                        ForEach(Array(direction.slots.enumerated()), id: \.offset) { tIndex, slot in
                            let time = slot.time
                            let parts = time.split(separator: " ", maxSplits: 1)
                            let minuteValue = Int(String(parts.first ?? "0")) ?? 0
                            let suffix = parts.count > 1 ? " \(parts.last!)" : ""
                            let isLongWait = minuteValue > 59
                            let displayStr = isLongWait ? (minuteValue % 60 == 0 ? "dans \(minuteValue / 60)h" : "dans \(minuteValue / 60)h\(String(format: "%02d", minuteValue % 60))") : "\(minuteValue)\(suffix)"
                            let currentColor = isLongWait ? Color.secondary : timeColor
                            
                            HStack(spacing: 4) {
                                if let mission = slot.missionCode, !mission.isEmpty {
                                    Text(mission)
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundColor(.primary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(Color.primary.opacity(0.09), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                }
                                Text(displayStr)
                                    .contentTransition(.numericText())
                                    .animation(.spring(duration: 0.2), value: minuteValue)
                                    .font(.subheadline).bold()
                                    .foregroundColor(currentColor)
                                if tIndex < direction.slots.count - 1 {
                                    Text("·")
                                        .font(.subheadline).bold()
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                        Image(systemName: "wifi")
                            .font(.caption2)
                            .foregroundColor(allLongWait ? Color.secondary.opacity(0.6) : timeColor)
                            .padding(.leading, 4)
                    }
                }
                Spacer()
                let isActive = liveActivityManager.isActivityActive(
                    line: group.label, direction: direction.direction)
                Button(action: {
                    if isActive {
                        liveActivityManager.endLiveActivity()
                    } else {
                        onLiveActivity(
                            group.label, direction.direction, direction.times,
                            group.color, group.text_color ?? "FFFFFF"
                        )
                    }
                }) {
                    Image(systemName: "bolt.fill")
                        .font(.body)
                        .foregroundColor(isActive ? timeColor : .pink)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.liquidGlassInteractive)
                .glassEffect(.regular.interactive(), in: .circle)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            if index < group.directions.count - 1 {
                Divider().padding(.leading, 14)
            }
        }
    }
}

#Preview("Station Detail Light") {
    StationDetailSheet(
        station: MapStation(
            id: "IDFM:C01377",
            name: "Nation",
            coordinate: CLLocationCoordinate2D(latitude: 48.8482, longitude: 2.3982),
            platforms: [
                StopPoint(
                    id: "stop_point:1",
                    stopAreaId: "C01377",
                    name: "Nation - RER A",
                    coordinate: CLLocationCoordinate2D(latitude: 48.8482, longitude: 2.3982),
                    type: .rer,
                    lineName: "A"
                )
            ],
            isHub: true,
            mainType: .rer,
            lines: [
                StationLine(name: "A", type: .rer),
                StationLine(name: "1", type: .metro),
                StationLine(name: "6", type: .metro),
                StationLine(name: "15", type: .metro)
            ],
            city: "Paris"
        ),
        isPreview: true
    )
    .preferredColorScheme(.light)
}

#Preview("Station Detail Dark") {
    StationDetailSheet(
        station: MapStation(
            id: "IDFM:C01377",
            name: "Nation",
            coordinate: CLLocationCoordinate2D(latitude: 48.8482, longitude: 2.3982),
            platforms: [
                StopPoint(
                    id: "stop_point:1",
                    stopAreaId: "C01377",
                    name: "Nation - RER A",
                    coordinate: CLLocationCoordinate2D(latitude: 48.8482, longitude: 2.3982),
                    type: .rer,
                    lineName: "A"
                )
            ],
            isHub: true,
            mainType: .rer,
            lines: [
                StationLine(name: "A", type: .rer),
                StationLine(name: "1", type: .metro),
                StationLine(name: "6", type: .metro),
                StationLine(name: "15", type: .metro)
            ],
            city: "Paris"
        ),
        isPreview: true
    )
    .preferredColorScheme(.dark)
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
    
    @State private var startAnimation = false
    
    var body: some View {
        let staggerDelay = 0.12 
        let delay = Double(sequenceIndex) * staggerDelay
        let animationDuration = 1.0
        let totalLoopDuration = 1.6 
        let restDuration = totalLoopDuration - animationDuration - delay
        
        Text(text)
            .fixedSize(horizontal: true, vertical: true)
            .foregroundColor(.primary) // S'adapte au mode sombre/clair automatiquement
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

private struct MetricValueView: View {
    let value: String
    let color: Color
    
    var body: some View {
        let parts = value.components(separatedBy: " ")
        if parts.count == 2, (Double(parts[0]) != nil || parts[0].contains(":") || parts[0].allSatisfy({ $0.isNumber })) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(parts[0])
                    .font(.system(size: 26, weight: .black, design: .rounded))
                    .foregroundColor(color)
                Text(parts[1])
                    .font(.system(.footnote, design: .rounded))
                    .fontWeight(.bold)
                    .foregroundColor(color)
            }
        } else {
            Text(value)
                .font(.system(size: 20, weight: .black, design: .rounded))
                .foregroundColor(color)
        }
    }
}

private struct ShimmerEffect: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @State private var phase: CGFloat = -0.6

    func body(content: Content) -> some View {
        content
            .overlay {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: Color.white.opacity(colorScheme == .dark ? 0.18 : 0.65), location: 0.5),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: UnitPoint(x: phase - 0.45, y: 0.5),
                    endPoint: UnitPoint(x: phase + 0.45, y: 0.5)
                )
                .mask(content)
                .allowsHitTesting(false)
            }
            .onAppear {
                withAnimation(.linear(duration: 1.35).repeatForever(autoreverses: false)) {
                    phase = 1.6
                }
            }
    }
}

private extension View {
    func shimmer() -> some View {
        modifier(ShimmerEffect())
    }
}

private struct DeparturesSkeletonView: View {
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

            ForEach(0..<cardCount, id: \.self) { _ in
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
                .padding(.horizontal)
                .padding(.vertical, 4)
            }
        }
        .shimmer()
    }
}


