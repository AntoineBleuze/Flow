import Combine
import SwiftUI
import MapKit
import SwiftData

struct ContentView: View {
    @StateObject private var coordinator = NavigationCoordinator.shared
    @ObservedObject private var navigationManager = NavigationManager.shared
    @ObservedObject private var routeManager = RouteNavigationManager.shared
    @ObservedObject private var cityManager = CityManager.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var routeMorphNamespace
    @State private var searchText = ""
    @State private var showLoading: Bool
    @State private var hasStartedPrewarm = false
    @State private var citySwitchBannerCity: FlowCityId? = nil
    @State private var citySwitchHideTask: Task<Void, Never>?
    @AppStorage("hasSeenWelcomeSplash") private var hasSeenWelcomeSplash = false
    #if os(macOS)
    @State private var isMacSidebarVisible: Bool = true
    #endif

    private var welcomeSplashBinding: Binding<Bool> {
        Binding(
            get: { !hasSeenWelcomeSplash },
            set: { newValue in
                if !newValue {
                    withAnimation(.easeInOut(duration: 0.35)) {
                        hasSeenWelcomeSplash = true
                    }
                }
            }
        )
    }

    init(showLoading: Bool = true) {
        let shouldShowLoading = showLoading && !UserPreferencesManager.shared.skipLoadingAnimation
        _showLoading = State(initialValue: shouldShowLoading)
    }

    var body: some View {
        #if os(macOS)
        ZStack {
            macOSMainLayout

            if showLoading {
                LoadingScreenView(isPresented: $showLoading)
                    .transition(.opacity)
                    .zIndex(999)
            } else if !hasSeenWelcomeSplash {
                WelcomeSplashView(isPresented: welcomeSplashBinding)
                    .transition(.opacity)
                    .zIndex(998)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environmentObject(coordinator)
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                if showLoading {
                    withAnimation(.easeInOut(duration: 0.35)) {
                        showLoading = false
                    }
                }
            }
        }
        .task(priority: .utility) {
            guard !hasStartedPrewarm else { return }
            hasStartedPrewarm = true
            await Task.detached(priority: .utility) {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { TransitTraceService.shared.loadGraphsIfNeeded() }
                    group.addTask { LocalCSARoutingService.shared.preloadAsync() }
                    group.addTask { StationExitsService.shared.preloadAsync() }
                    group.addTask { CrowdAffluenceService.shared.preloadAsync() }
                }
            }.value
        }
        #else
        ZStack {
            GeometryReader { geometry in
                let regions = reservedRegionsInfo(from: geometry)
                let posture = DuoLayoutHelper.posture(
                    horizontalSizeClass: horizontalSizeClass,
                    screenSize: geometry.size,
                    hasActiveDivision: regions.division != nil
                )

                unifiedMapAndSheetLayout(
                    posture: posture,
                    screenSize: geometry.size,
                    divisionFrame: regions.division,
                    occlusionFrames: regions.occlusions
                )
                .environment(\.duoPosture, posture)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .ignoresSafeArea()

            if showLoading {
                LoadingScreenView(isPresented: $showLoading)
                    .transition(.opacity)
                    .zIndex(999)
            } else if !hasSeenWelcomeSplash {
                WelcomeSplashView(isPresented: welcomeSplashBinding)
                    .transition(.opacity)
                    .zIndex(998)
            }

            if let switchedCity = citySwitchBannerCity, !showLoading {
                VStack {
                    citySwitchToast(for: switchedCity)
                        .padding(.top, 56)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(900)
            }
        }
        .environmentObject(coordinator)
        .onChange(of: cityManager.activeCity) { _, newCity in
            citySwitchHideTask?.cancel()
            withAnimation(FlowMotion.resolved(FlowMotion.fluid, reduceMotion: reduceMotion)) {
                citySwitchBannerCity = newCity
            }
            citySwitchHideTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2.2))
                guard !Task.isCancelled else { return }
                withAnimation(FlowMotion.resolved(FlowMotion.fluid, reduceMotion: reduceMotion)) {
                    citySwitchBannerCity = nil
                }
            }
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                if showLoading {
                    withAnimation(.easeInOut(duration: 0.35)) {
                        showLoading = false
                    }
                }
            }
        }
        .task(priority: .utility) {
            guard !hasStartedPrewarm else { return }
            hasStartedPrewarm = true
            await Task.detached(priority: .utility) {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { TransitTraceService.shared.loadGraphsIfNeeded() }
                    group.addTask { LocalCSARoutingService.shared.preloadAsync() }
                    group.addTask { StationExitsService.shared.preloadAsync() }
                    group.addTask { CrowdAffluenceService.shared.preloadAsync() }
                }
            }.value
        }
        #endif
    }

    private func citySwitchToast(for city: FlowCityId) -> some View {
        HStack(spacing: 8) {
            Text(city.shortNetworkBadge)
                .font(.system(size: 11, weight: .heavy, design: .rounded))
                .foregroundStyle(city.accentColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(city.accentColor.opacity(0.16), in: Capsule())

            Text(city.displayName)
                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                .foregroundStyle(.primary)
                .contentTransition(.interpolate)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: Capsule())
        .animation(FlowMotion.resolved(FlowMotion.fluid, reduceMotion: reduceMotion), value: city)
    }

    private func reservedRegionsInfo(from proxy: GeometryProxy) -> (division: CGRect?, occlusions: [CGRect]) {
        #if os(iOS)
        if #available(iOS 27.1, *) {
            let division = proxy.reservedRegions(kind: .division).first?.frame
            let occlusions = proxy.reservedRegions(kind: .occlusion).map(\.frame)
            return (division, occlusions)
        }
        #endif
        return (nil, [])
    }

    #if os(macOS)
    // MARK: - Interface Native macOS Liquid Glass (Inspirée de l'écran intérieur iPhone Duo)
    private var macOSMainLayout: some View {
        let panelWidth: CGFloat = 380
        let panelLeadingMargin: CGFloat = 14
        let leadingPanelInset: CGFloat = isMacSidebarVisible ? (panelWidth + panelLeadingMargin) : 0

        return ZStack(alignment: .topLeading) {
            AppMapView(showControls: true, leadingPanelInset: leadingPanelInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()

            if isMacSidebarVisible {
                ZStack(alignment: .bottom) {
                    ZStack(alignment: .top) {
                        switch coordinator.selectedTab {
                        case "Explore":
                            exploreSheetTabContent
                        case "Nearby":
                            NearbyStationsView(embeddedInSheet: true)
                        case "Favorites":
                            FavoritesView()
                        case "Trafic":
                            NavigationStack {
                                TrafficViewContent()
                            }
                        default:
                            exploreSheetTabContent
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                    LiquidGlassFloatingTabBar(
                        selectedTab: $coordinator.selectedTab,
                        isMergedIntoSheet: false,
                        expandProgress: 1.0,
                        onSelectTab: { tab in
                            if tab == "AI" {
                                coordinator.aiSheetDetent = .large
                                coordinator.showAIAssistant = true
                                return
                            }
                            if tab == "Explore" {
                                coordinator.selectedStation = nil
                            }
                        }
                    )
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                }
                .frame(width: panelWidth)
                .frame(maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                .shadow(color: .black.opacity(0.18), radius: 20, x: 0, y: 8)
                .padding(.top, 40)
                .padding(.leading, panelLeadingMargin)
                .padding(.bottom, 14)
                .transition(.move(edge: .leading).combined(with: .opacity))
            }

            // Bouton flottant discret pour afficher/masquer le panneau latéral
            LiquidGlassCircleButton(
                icon: "sidebar.leading",
                size: 38,
                iconSize: 15,
                iconWeight: .semibold
            ) {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                    isMacSidebarVisible.toggle()
                }
            }
            .shadow(color: .black.opacity(0.14), radius: 8, x: 0, y: 3)
            .padding(.top, 44)
            .padding(.leading, isMacSidebarVisible ? (panelWidth + panelLeadingMargin + 12) : 16)
            .animation(.spring(response: 0.34, dampingFraction: 0.84), value: isMacSidebarVisible)
            .accessibilityLabel(isMacSidebarVisible ? "Masquer le panneau" : "Afficher le panneau")
        }
        .environment(\.duoPosture, .unfoldedDualScreen)
        .sheet(isPresented: $coordinator.showAIAssistant) {
            FlowAssistantView()
                .environmentObject(coordinator)
                .frame(minWidth: 480, minHeight: 600)
        }
        .sheet(isPresented: $coordinator.showAccountSheet) {
            AccountView()
                .environmentObject(coordinator)
                .frame(minWidth: 480, minHeight: 620)
        }
        .sheet(item: $coordinator.itineraryToSendToPhone) { payload in
            SendItineraryToPhoneSheet(payload: payload)
                .frame(minWidth: 420, minHeight: 560)
        }
        .onChange(of: coordinator.selectedStation?.id) { _, newId in
            if newId != nil {
                withAnimation(.spring(response: 0.36, dampingFraction: 0.84)) {
                    coordinator.selectedTab = "Explore"
                    isMacSidebarVisible = true
                }
            }
        }
        .onChange(of: coordinator.selectedLiveVehicle?.id) { _, newId in
            if newId != nil {
                withAnimation(.spring(response: 0.36, dampingFraction: 0.84)) {
                    coordinator.selectedTab = "Explore"
                    isMacSidebarVisible = true
                }
            }
        }
    }
    #endif

    private var supportsCompactRouteDetent: Bool {
        routeManager.isRouteActive || (coordinator.previewJourney != nil && coordinator.selectedStation == nil)
    }

    private var activeSheetDetents: Set<PresentationDetent> {
        if supportsCompactRouteDetent {
            return [
                NavigationCoordinator.collapsedSheetDetent,
                NavigationCoordinator.compactRouteSheetDetent,
                .medium,
                .large
            ]
        } else {
            return [
                NavigationCoordinator.collapsedSheetDetent,
                .medium,
                .large
            ]
        }
    }

    // MARK: - Architecture Spatiale Unifiée (iPhone, iPhone Duo Extérieur & iPhone Duo Intérieur)
    // Couche 1 : Carte interactive plein écran (AppMapView)
    // Couche 2 : Feuille modale persistante native iOS 26/27 (sans .presentationBackground)
    //            - iPhone normal : pleine largeur en bas, Tab Bar horizontale fusionnée en bas.
    //            - iPhone Duo extérieur : Tab Bar horizontale en bas quand réduite (.height(84)),
    //              puis bascule en rail vertical à droite dès l'ouverture (.compactRoute / .medium / .large).
    //            - iPhone Duo intérieur : ancrée en bas à gauche via .presentationPlacement(.leading)
    //              en évitant la charnière (.division), avec Tab Bar horizontale alignée en bas à gauche.
    @ViewBuilder
    private func unifiedMapAndSheetLayout(
        posture: DuoDevicePosture,
        screenSize: CGSize,
        divisionFrame: CGRect?,
        occlusionFrames: [CGRect]
    ) -> some View {
        let isCollapsedDetent = (coordinator.exploreSheetDetent == NavigationCoordinator.collapsedSheetDetent)
        let targetSheetWidth = DuoLayoutHelper.leadingSheetWidth(
            for: screenSize,
            posture: posture,
            isSheetCollapsed: isCollapsedDetent,
            divisionFrame: divisionFrame
        )
        let usesLeadingPlacement = (posture == .unfoldedDualScreen)
        let leadingPanelInset: CGFloat = (usesLeadingPlacement && !isCollapsedDetent) ? ((targetSheetWidth ?? 380) + 24) : 0
        let outerRailTopInset = DuoLayoutHelper.outerRailTopInset(
            occlusionFrames: occlusionFrames,
            screenWidth: screenSize.width
        )

        AppMapView(showControls: true, leadingPanelInset: leadingPanelInset)
            .ignoresSafeArea()
            // Feuille modale persistante native iOS 26/27
            // IMPORTANT : Aucun .presentationBackground() n'est appliqué afin de conserver
            // le matériau Liquid Glass concentrique automatique aux paliers partiels.
            .sheet(
                isPresented: Binding(
                    get: { !showLoading && hasSeenWelcomeSplash },
                    set: { _ in }
                )
            ) {
                flowSheetContainerView(
                    posture: posture,
                    screenSize: screenSize,
                    outerRailTopInset: outerRailTopInset
                )
                .background {
                    DuoSheetConfigurationHelper(
                        targetWidth: targetSheetWidth,
                        prefersLeadingPlacement: usesLeadingPlacement,
                        keepLargeUndimmed: posture == .unfoldedDualScreen
                    )
                }
                .presentationDetents(
                    activeSheetDetents,
                    selection: $coordinator.exploreSheetDetent
                )
                .duoPresentationSizing(targetSheetWidth)
                .duoPresentationPlacement(usesLeadingPlacement)
                .presentationBackgroundInteraction(
                    posture == .unfoldedDualScreen ? .enabled : .enabled(upThrough: .medium)
                )
                .presentationContentInteraction(.scrolls)
                .presentationDragIndicator(.visible)
                .interactiveDismissDisabled(true)
                .environment(\.duoPosture, posture)
                .environmentObject(coordinator)
            }
            .onChange(of: supportsCompactRouteDetent) { _, supported in
                if !supported && coordinator.exploreSheetDetent == NavigationCoordinator.compactRouteSheetDetent {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                        coordinator.exploreSheetDetent = .medium
                    }
                }
            }
            .onChange(of: navigationManager.shouldSwitchToMap) { _, shouldSwitch in
                if shouldSwitch {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                        coordinator.selectedTab = "Explore"
                        coordinator.exploreSheetDetent = .medium
                    }
                    navigationManager.shouldSwitchToMap = false
                }
            }
            .onChange(of: coordinator.selectedStation?.id) { _, newId in
                if newId != nil {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                        coordinator.selectedTab = "Explore"
                        coordinator.exploreSheetDetent = .medium
                    }
                }
            }
            .onChange(of: coordinator.selectedLiveVehicle?.id) { _, newId in
                if newId != nil {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                        coordinator.selectedTab = "Explore"
                        coordinator.exploreSheetDetent = .medium
                    }
                }
            }
            .onChange(of: routeManager.isShowingRouteSheet) { _, isShowing in
                if isShowing {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                        coordinator.selectedTab = "Explore"
                        coordinator.exploreSheetDetent = .medium
                    }
                }
            }
    }

    @ViewBuilder
    private func duoOuterTrailingTabRail(availableHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            GlassEffectContainer(spacing: 8) {
                DuoVerticalLiquidGlassTabBar(
                    selectedTab: $coordinator.selectedTab,
                    showAIAssistant: coordinator.showAIAssistant,
                    availableHeight: availableHeight,
                    onSelectTab: { tab in
                        if tab == "AI" {
                            #if canImport(UIKit)
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            #endif
                            coordinator.aiSheetDetent = .medium
                            coordinator.showAIAssistant = true
                            return
                        }
                        if tab == "Explore" && coordinator.exploreSheetDetent != NavigationCoordinator.collapsedSheetDetent {
                            coordinator.selectedStation = nil
                        }
                        if coordinator.exploreSheetDetent == NavigationCoordinator.collapsedSheetDetent {
                            withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                                coordinator.exploreSheetDetent = .medium
                            }
                        }
                    }
                )
            }

            Spacer(minLength: 0)
        }
        .padding(.top, 26)
        .padding(.trailing, 8)
        .padding(.bottom, 12)
    }

    // MARK: - Conteneur de la Feuille Modale & Tab Bar Intégrée (Style Localiser iOS 26+)
    // Lorsque la feuille est rabattue au palier minimal (.height(84)), le contenu interne
    // s'estompe et se réduit doucement pendant que la Tab Bar se fond dans le verre de la sheet (.identity).
    // Lorsqu'elle s'étend vers .medium / .large, la Tab Bar se détache en capsule Liquid Glass flottante
    // (ou bascule en rail vertical à droite à l'intérieur de la sheet ouverte sur l'écran extérieur de l'iPhone Duo).
    @ViewBuilder
    private func flowSheetContainerView(
        posture: DuoDevicePosture,
        screenSize: CGSize,
        outerRailTopInset: CGFloat
    ) -> some View {
        GeometryReader { sheetGeo in
            let isCollapsedDetent = (coordinator.exploreSheetDetent == NavigationCoordinator.collapsedSheetDetent)
            let isOuterOpen = (posture == .foldedDuoOuterScreen && !isCollapsedDetent)
            let showBottomHorizontalTabBar = !isOuterOpen
            let rawProgress = (sheetGeo.size.height - 116.0) / 64.0
            let expandProgress = min(1.0, max(0.0, rawProgress))
            let shouldMergePlatter = isCollapsedDetent || (sheetGeo.size.height > 0 && sheetGeo.size.height < 124)
            let contentOpacity = shouldMergePlatter ? 0.0 : expandProgress

            ZStack(alignment: .bottom) {
                // Couche 1 : Contenu de l'onglet actif, borné et clippé à sheetGeo.size.height
                // pour que son en-tête ne pousse jamais la Tab Bar vers le bas lorsque la sheet est réduite.
                ZStack(alignment: .top) {
                    switch coordinator.selectedTab {
                    case "Explore":
                        exploreSheetTabContent
                    case "Nearby":
                        NearbyStationsView(embeddedInSheet: true)
                    case "Favorites":
                        FavoritesView()
                    case "Trafic":
                        NavigationStack {
                            TrafficViewContent()
                        }
                    default:
                        exploreSheetTabContent
                    }
                }
                .padding(.trailing, isOuterOpen ? 64 : 0)
                .frame(width: sheetGeo.size.width, height: max(0, sheetGeo.size.height), alignment: .top)
                .clipped()
                .opacity(contentOpacity)
                .scaleEffect(0.96 + (0.04 * expandProgress), anchor: .bottom)
                .allowsHitTesting(contentOpacity > 0.05)

                if isOuterOpen && contentOpacity > 0.05 {
                    HStack {
                        Spacer(minLength: 0)
                        duoOuterTrailingTabRail(availableHeight: max(160, sheetGeo.size.height - 38))
                    }
                    .frame(width: sheetGeo.size.width, height: max(0, sheetGeo.size.height))
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }

                // Couche 2 : Tab Bar UITabBar Liquid Glass native ancrée au bas de la sheet
                if showBottomHorizontalTabBar {
                    VStack(spacing: 8) {
                        let isShowingExploreInlineRoute = coordinator.selectedTab == "Explore"
                            && coordinator.selectedStation == nil
                            && coordinator.previewJourney == nil
                            && searchText.isEmpty
                        if routeManager.isRouteActive
                            && (!routeManager.isShowingRouteSheet || coordinator.selectedTab != "Explore")
                            && !isShowingExploreInlineRoute
                            && expandProgress > 0.2 {
                            GlassEffectContainer(spacing: 10) {
                                ActiveRouteResumePill(routeManager: routeManager)
                                    .glassEffectID("activeRoutePill", in: routeMorphNamespace)
                            }
                            .padding(.horizontal, 16)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }

                        LiquidGlassFloatingTabBar(
                            selectedTab: $coordinator.selectedTab,
                            isMergedIntoSheet: shouldMergePlatter,
                            expandProgress: expandProgress,
                            onSelectTab: { tab in
                                if tab == "AI" {
                                    #if canImport(UIKit)
                                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                    #endif
                                    coordinator.aiSheetDetent = .medium
                                    coordinator.showAIAssistant = true
                                    return
                                }
                                if tab == "Explore" && coordinator.exploreSheetDetent != NavigationCoordinator.collapsedSheetDetent {
                                    coordinator.selectedStation = nil
                                }
                                if coordinator.exploreSheetDetent == NavigationCoordinator.collapsedSheetDetent {
                                    withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                                        coordinator.exploreSheetDetent = .medium
                                    }
                                }
                            },
                            onVerticalSwipe: { isUpward in
                                withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                                    if isUpward {
                                        if coordinator.exploreSheetDetent == NavigationCoordinator.collapsedSheetDetent {
                                            coordinator.exploreSheetDetent = supportsCompactRouteDetent
                                                ? NavigationCoordinator.compactRouteSheetDetent
                                                : .medium
                                        } else if coordinator.exploreSheetDetent == NavigationCoordinator.compactRouteSheetDetent {
                                            coordinator.exploreSheetDetent = .medium
                                        } else if coordinator.exploreSheetDetent == .medium {
                                            coordinator.exploreSheetDetent = .large
                                        }
                                    } else {
                                        if coordinator.exploreSheetDetent == .large {
                                            coordinator.exploreSheetDetent = .medium
                                        } else if coordinator.exploreSheetDetent == .medium {
                                            coordinator.exploreSheetDetent = supportsCompactRouteDetent
                                                ? NavigationCoordinator.compactRouteSheetDetent
                                                : NavigationCoordinator.collapsedSheetDetent
                                        } else if coordinator.exploreSheetDetent == NavigationCoordinator.compactRouteSheetDetent {
                                            coordinator.exploreSheetDetent = NavigationCoordinator.collapsedSheetDetent
                                        }
                                    }
                                }
                            }
                        )
                        .padding(.horizontal, posture == .foldedSingleScreen ? (-8 + (2 * expandProgress)) : (-4 + (2 * expandProgress)))
                        .padding(.bottom, 8 + (4 * expandProgress))
                    }
                    .animation(.spring(response: 0.32, dampingFraction: 0.84), value: shouldMergePlatter)
                }
            }
            .frame(width: sheetGeo.size.width, height: sheetGeo.size.height, alignment: .bottom)
            .onChange(of: shouldMergePlatter) { _, newValue in
                if coordinator.isSheetMergedWithTabBar != newValue {
                    coordinator.isSheetMergedWithTabBar = newValue
                }
            }
            .onChange(of: sheetGeo.size.height) { _, newHeight in
                if abs(coordinator.sheetHeight - newHeight) > 4.0 {
                    coordinator.sheetHeight = newHeight
                }
            }
            .onAppear {
                if coordinator.isSheetMergedWithTabBar != shouldMergePlatter {
                    coordinator.isSheetMergedWithTabBar = shouldMergePlatter
                }
                coordinator.sheetHeight = sheetGeo.size.height
            }
        }
        .ignoresSafeArea(.container, edges: [.bottom, .horizontal])
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .scrollContentBackground(.hidden)
        .onChange(of: coordinator.exploreSheetDetent) { _, newDetent in
            let collapsed = (newDetent == NavigationCoordinator.collapsedSheetDetent)
            if coordinator.isSheetMergedWithTabBar != collapsed {
                coordinator.isSheetMergedWithTabBar = collapsed
            }
            if collapsed {
                if coordinator.selectedStation != nil {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        coordinator.selectedStation = nil
                    }
                }
                if coordinator.selectedLiveVehicle != nil {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        coordinator.clearLiveVehicle()
                    }
                }
                #if canImport(UIKit)
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                #endif
            }
        }
        .sheet(isPresented: $coordinator.showAIAssistant) {
            FlowAssistantView()
                .environmentObject(coordinator)
                .presentationDetents([.medium, .large], selection: $coordinator.aiSheetDetent)
                .duoPresentationPlacement(posture == .unfoldedDualScreen)
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                .presentationContentInteraction(.scrolls)
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $coordinator.showAccountSheet) {
            AccountView()
                .environmentObject(coordinator)
                .presentationDetents([.medium, .large])
                .duoPresentationPlacement(posture == .unfoldedDualScreen)
                .presentationContentInteraction(.scrolls)
                .presentationDragIndicator(.visible)
        }
    }

    @ViewBuilder
    private var exploreSheetTabContent: some View {
        #if !os(macOS)
        if routeManager.isRouteActive && routeManager.isShowingRouteSheet,
           let journey = routeManager.activeJourney ?? navigationManager.currentJourney {
            ImmersiveNavigationView(
                journey: journey,
                selectedDetent: $coordinator.exploreSheetDetent,
                isFloating: false
            )
        } else if let incoming = coordinator.incomingPlannedItinerary {
            ItineraryResultView(
                destination: incoming.toDestinationMapStation(),
                currentLocation: LocationManager.shared.userLocation,
                initialStartStation: incoming.toStartMapStation(),
                initialDate: incoming.plannedDate,
                initialIsArrivalTime: incoming.isArrivalTime,
                initialIsAccessible: incoming.isAccessible,
                onDismissOverride: {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        coordinator.incomingPlannedItinerary = nil
                    }
                }
            )
        } else if let station = coordinator.selectedStation {
            if station.isAddress {
                AddressDetailSheet(
                    address: station,
                    onDismiss: {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            coordinator.selectedStation = nil
                        }
                    }
                )
            } else {
                StationDetailSheet(
                    station: station,
                    onDismiss: {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            coordinator.selectedStation = nil
                        }
                    },
                    selectedDetent: $coordinator.exploreSheetDetent
                )
            }
        } else if let liveVehicle = coordinator.selectedLiveVehicle {
            LiveVehicleDetailSheet(
                initialVehicle: liveVehicle,
                onDismiss: {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        coordinator.clearLiveVehicle()
                    }
                }
            )
        } else if let previewJourney = coordinator.previewJourney {
            DuoJourneyPreviewPanel(journey: previewJourney)
        } else {
            EmbeddedSearchSheetContent(
                searchText: $searchText,
                selectedDetent: $coordinator.exploreSheetDetent,
                showsSearchBar: true,
                onSelectStation: { station in
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                        coordinator.selectedStation = station
                        coordinator.exploreSheetDetent = .medium
                    }
                }
            )
        }
        #else
        if let incoming = coordinator.incomingPlannedItinerary {
            ItineraryResultView(
                destination: incoming.toDestinationMapStation(),
                currentLocation: LocationManager.shared.userLocation,
                initialStartStation: incoming.toStartMapStation(),
                initialDate: incoming.plannedDate,
                initialIsArrivalTime: incoming.isArrivalTime,
                initialIsAccessible: incoming.isAccessible,
                onDismissOverride: {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        coordinator.incomingPlannedItinerary = nil
                    }
                }
            )
        } else if let station = coordinator.selectedStation {
            if station.isAddress {
                AddressDetailSheet(
                    address: station,
                    onDismiss: {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            coordinator.selectedStation = nil
                        }
                    }
                )
            } else {
                StationDetailSheet(
                    station: station,
                    onDismiss: {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            coordinator.selectedStation = nil
                        }
                    },
                    selectedDetent: $coordinator.exploreSheetDetent
                )
            }
        } else if let liveVehicle = coordinator.selectedLiveVehicle {
            LiveVehicleDetailSheet(
                initialVehicle: liveVehicle,
                onDismiss: {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        coordinator.clearLiveVehicle()
                    }
                }
            )
        } else if let previewJourney = coordinator.previewJourney {
            DuoJourneyPreviewPanel(journey: previewJourney)
        } else {
            EmbeddedSearchSheetContent(
                searchText: $searchText,
                selectedDetent: $coordinator.exploreSheetDetent,
                showsSearchBar: true,
                onSelectStation: { station in
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                        coordinator.selectedStation = station
                        coordinator.exploreSheetDetent = .medium
                    }
                }
            )
        }
        #endif
    }
}

// MARK: - TrafficViewContent
struct TrafficViewContent: View {
    @ObservedObject var service = TrafficService.shared
    @ObservedObject private var watchlistService = TrafficWatchlistService.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.duoPosture) private var duoPosture
    @State private var searchText: String = ""

    enum StatusFilter: String, CaseIterable, Identifiable {
        case all = "Tout"
        case interrupted = "Interruptions"
        case disrupted = "Perturbations"
        case works = "Travaux"
        case information = "Informations"

        var id: String { rawValue }

        var matchingStatus: LineStatus? {
            switch self {
            case .all: return nil
            case .interrupted: return .interrupted
            case .disrupted: return .disrupted
            case .works: return .works
            case .information: return .information
            }
        }

        var color: Color {
            switch self {
            case .all: return .blue
            case .interrupted: return LineStatus.interrupted.badgeColor
            case .disrupted: return LineStatus.disrupted.badgeColor
            case .works: return LineStatus.works.badgeColor
            case .information: return LineStatus.information.badgeColor
            }
        }

        var icon: String {
            matchingStatus?.icon ?? "line.3.horizontal.decrease.circle.fill"
        }
    }

    @State private var selectedFilter: StatusFilter = .all

    /// Types de transports structurants affichés par défaut (sans les bus)
    private let defaultTransportTypes: [TransportType] = [
        .metro, .rer, .tram, .transilien, .train, .cable
    ]

    var body: some View {
        VStack(spacing: 0) {
            LiquidGlassSheetHeader(
                title: "Trafic",
                subtitle: service.lastUpdateTime.map { "Mis à jour à \($0.formatted(date: .omitted, time: .shortened))" } ?? "Chargement de l'état du réseau..."
            ) {
                Button(action: {
                    service.refresh()
                }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.primary)
                        .symbolEffect(.rotate, isActive: service.isRefreshing)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
                .liquidGlassLoadingCircleBorder(isLoading: service.isRefreshing)
                .disabled(service.isRefreshing)
                .accessibilityLabel("Actualiser le trafic")
            } trailingContent: {
                Menu {
                    ForEach(StatusFilter.allCases) { filter in
                        Button(action: {
                            selectedFilter = filter
                        }) {
                            Label {
                                Text(filter.rawValue)
                            } icon: {
                                Image(systemName: selectedFilter == filter ? "checkmark" : filter.icon)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: selectedFilter.icon)
                            .foregroundColor(selectedFilter.color)
                            .font(.system(size: 14, weight: .semibold))
                        Text(selectedFilter.rawValue)
                            .font(.system(.subheadline, design: .rounded))
                            .fontWeight(.bold)
                            .foregroundColor(.primary)
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.bold))
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Barre de recherche de ligne en Liquid Glass natif
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(.secondary)
                            .font(.system(size: 15, weight: .semibold))

                        TextField("Rechercher une ligne (ex: 80, 1, A, T3a)...", text: $searchText)
                            .font(.system(.subheadline, design: .rounded))
                            .autocorrectionDisabled()
                            #if canImport(UIKit)
                            .textInputAutocapitalization(.never)
                            #endif

                        if !searchText.isEmpty {
                            Button(action: {
                                searchText = ""
                            }) {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary)
                                    .font(.system(size: 15))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .padding(.horizontal, 16)

                    // Contenu : soit les résultats de recherche, soit la vue structurée par mode
                    if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        searchResultsView
                    } else {
                        defaultSectionsView
                    }
                }
                .padding(.top, 6)
                .padding(.bottom, 96)
            }
            .scrollContentBackground(.hidden)
        }
        .toolbar(.hidden, for: .navigationBar)
        .liquidGlassBackground()
    }

    // MARK: - Vue par défaut (Modes structurants)
    @ViewBuilder
    private var defaultSectionsView: some View {
        let isIPad = horizontalSizeClass == .regular
        let watched = watchlistService.watchedLines(from: service.lines)

        if !watched.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "bell.fill")
                        .font(.caption2.weight(.bold))
                        .foregroundColor(.blue)
                    Text("LISTE D'ÉCOUTE")
                        .font(.system(.caption, design: .rounded))
                        .fontWeight(.bold)
                        .foregroundColor(.secondary)
                }
                .padding(.leading, 20)

                LazyVGrid(
                    columns: [
                        GridItem(.adaptive(minimum: isIPad ? 96 : 74, maximum: isIPad ? 120 : 92), spacing: isIPad ? 16 : 12)
                    ], spacing: isIPad ? 16 : 12
                ) {
                    ForEach(watched) { line in
                        TrafficLineCell(line: line, isIPad: isIPad)
                    }
                }
                .padding(.horizontal, 16)
            }
        }

        // Réseaux structurants (Métro, RER, Tram, Transilien, Train, Câble)
        ForEach(defaultTransportTypes, id: \.self) { type in
            let filteredLines = lines(for: type)

            if !filteredLines.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text(type.rawValue.uppercased())
                        .font(.system(.caption, design: .rounded))
                        .fontWeight(.bold)
                        .foregroundColor(.secondary)
                        .padding(.leading, 20)

                    LazyVGrid(
                        columns: [
                            GridItem(.adaptive(minimum: isIPad ? 96 : 74, maximum: isIPad ? 120 : 92), spacing: isIPad ? 16 : 12)
                        ], spacing: isIPad ? 16 : 12
                    ) {
                        ForEach(filteredLines) { line in
                            TrafficLineCell(line: line, isIPad: isIPad)
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
    }

    // MARK: - Résultats de Recherche
    @ViewBuilder
    private var searchResultsView: some View {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let results = searchLines(query: trimmed)
        let isIPad = horizontalSizeClass == .regular

        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("RÉSULTATS POUR « \(trimmed) »")
                    .font(.system(.caption, design: .rounded))
                    .fontWeight(.bold)
                    .foregroundColor(.secondary)
                Spacer()
                Text("\(results.count) ligne\(results.count > 1 ? "s" : "")")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 20)

            if results.isEmpty {
                // Si aucune ligne existante ne correspond, proposer la ligne de bus recherchée
                let fallbackBusLine = TransportLine(
                    type: .bus,
                    lineId: trimmed.uppercased(),
                    status: .normal
                )

                VStack(spacing: 12) {
                    Text("Aucune perturbation signalée sur le réseau pour cette recherche.")
                        .font(.system(.subheadline, design: .rounded))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 10)

                    NavigationLink(destination: TrafficDetailView(line: fallbackBusLine)) {
                        HStack(spacing: 12) {
                            LineIcon(line: fallbackBusLine, size: 40)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Ligne de bus \(trimmed)")
                                    .font(.system(.subheadline, design: .rounded))
                                    .fontWeight(.bold)
                                    .foregroundColor(.primary)
                                Text("Trafic normal / Aucune alerte active")
                                    .font(.caption)
                                    .foregroundColor(.green)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .glassEffect(
                            .regular.interactive(),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16)
                }
            } else {
                LazyVGrid(
                    columns: [
                        GridItem(.adaptive(minimum: isIPad ? 96 : 74, maximum: isIPad ? 120 : 92), spacing: isIPad ? 16 : 12)
                    ], spacing: isIPad ? 16 : 12
                ) {
                    ForEach(results) { line in
                        TrafficLineCell(line: line, isIPad: isIPad)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func searchLines(query: String) -> [TransportLine] {
        let q = query.lowercased()
        let matching = service.lines.filter { line in
            let idMatch = line.lineId.lowercased().contains(q)
            let typeMatch = line.type.rawValue.lowercased().contains(q)
            let fullMatch = "\(line.type.rawValue.lowercased()) \(line.lineId.lowercased())".contains(q)
            return idMatch || typeMatch || fullMatch
        }

        if let targetStatus = selectedFilter.matchingStatus {
            return matching.filter { $0.status == targetStatus }
        }
        return matching
    }

    private func lines(for type: TransportType) -> [TransportLine] {
        let allLinesForType = service.lines.filter { $0.type == type }
        if let targetStatus = selectedFilter.matchingStatus {
            return allLinesForType.filter { $0.status == targetStatus }
        } else {
            return allLinesForType
        }
    }
}

struct TrafficStatusMeshBackground: View {
    let status: LineStatus
    let seed: String
    var intensity: Double = 1.0

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var powerMonitor = FlowPowerStateMonitor.shared

    private var phaseOffset: Double {
        let hash = seed.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return Double(abs(hash) % 100) * 0.27
    }

    private var speed: Double {
        switch status {
        case .interrupted: return 1.85
        case .disrupted: return 1.55
        case .works: return 1.35
        case .information: return 1.20
        case .normal: return 0.0
        }
    }

    var body: some View {
        let colors = status.meshColors(for: colorScheme)
        if reduceMotion || powerMonitor.isLowPowerMode {
            MeshGradient(
                width: 3,
                height: 3,
                points: animatedPoints(at: phaseOffset),
                colors: colors,
                smoothsColors: true
            )
            .opacity(intensity)
            .allowsHitTesting(false)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: scenePhase != .active)) { context in
                let t = context.date.timeIntervalSinceReferenceDate * speed + phaseOffset
                MeshGradient(
                    width: 3,
                    height: 3,
                    points: animatedPoints(at: t),
                    colors: colors,
                    smoothsColors: true
                )
                .opacity(intensity)
            }
            .allowsHitTesting(false)
        }
    }

    private func animatedPoints(at t: TimeInterval) -> [SIMD2<Float>] {
        let p1 = Float(0.5 + 0.36 * sin(t * 1.15))
        let p3 = Float(0.5 + 0.36 * cos(t * 0.95))
        let p4x = Float(0.5 + 0.34 * sin(t * 1.40 + 0.6))
        let p4y = Float(0.5 + 0.34 * cos(t * 1.25 + 1.2))
        let p5 = Float(0.5 + 0.36 * sin(t * 0.90 + 2.1))
        let p7 = Float(0.5 + 0.36 * cos(t * 1.30 + 0.4))

        return [
            SIMD2(0.0, 0.0), SIMD2(p1, 0.0), SIMD2(1.0, 0.0),
            SIMD2(0.0, p3), SIMD2(p4x, p4y), SIMD2(1.0, p5),
            SIMD2(0.0, 1.0), SIMD2(p7, 1.0), SIMD2(1.0, 1.0)
        ]
    }
}

struct TrafficLineCell: View {
    let line: TransportLine
    var isIPad: Bool = false

    @ObservedObject var favoritesService = FavoritesService.shared
    @ObservedObject var watchlistService = TrafficWatchlistService.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hasWiggled = false

    var isFav: Bool {
        favoritesService.isFavoriteLine(lineId: line.lineId, type: line.type)
    }

    var isWatched: Bool {
        watchlistService.isWatched(line)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: isIPad ? 28 : 24, style: .continuous)

        NavigationLink(destination: TrafficDetailView(line: line)) {
            ZStack {
                if line.status != .normal {
                    TrafficStatusMeshBackground(
                        status: line.status,
                        seed: "\(line.type.rawValue)-\(line.lineId)"
                    )
                    .clipShape(shape)
                }

                LineIcon(line: line, size: isIPad ? 68 : 56)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .glassEffect(.regular.interactive(), in: shape)
            }
            .aspectRatio(1, contentMode: .fit)
            .overlay(alignment: .topLeading) {
                if isFav {
                    Image(systemName: "star.fill")
                        .foregroundColor(.yellow)
                        .font(.system(size: isIPad ? 15 : 13))
                        .shadow(color: .black.opacity(0.25), radius: 2, x: 0, y: 1)
                        .padding(7)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                if isWatched {
                    Image(systemName: "bell.fill")
                        .foregroundColor(.blue)
                        .font(.system(size: isIPad ? 14 : 12))
                        .shadow(color: .black.opacity(0.2), radius: 2, x: 0, y: 1)
                        .padding(7)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if line.status != .normal {
                    let badgeSize: CGFloat = isIPad ? 24 : 20
                    ZStack {
                        Circle()
                            .fill(line.status.badgeColor)
                        Circle()
                            .stroke(Color.white.opacity(colorScheme == .dark ? 0.35 : 0.85), lineWidth: 1.5)
                        Image(systemName: line.status.badgeSymbol)
                            .font(.system(size: isIPad ? 11 : 9.5, weight: .bold))
                            .foregroundColor(line.status.badgeForegroundColor)
                            .symbolEffect(.wiggle, value: hasWiggled)
                    }
                    .frame(width: badgeSize, height: badgeSize)
                    .shadow(color: line.status.badgeColor.opacity(0.35), radius: 3, x: 0, y: 1)
                    .padding(7)
                    .allowsHitTesting(false)
                    .onAppear {
                        if !reduceMotion && !hasWiggled && (line.status == .disrupted || line.status == .interrupted) {
                            hasWiggled = true
                        }
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                watchlistService.toggleWatch(for: line)
            } label: {
                Label(
                    isWatched ? "Retirer de la liste d'écoute" : "Ajouter à la liste d'écoute",
                    systemImage: isWatched ? "bell.slash" : "bell"
                )
            }

            Button {
                favoritesService.toggleFavoriteLine(lineId: line.lineId, type: line.type)
            } label: {
                Label(
                    isFav ? "Retirer des favoris" : "Ajouter aux favoris",
                    systemImage: isFav ? "star.slash" : "star"
                )
            }
        }
    }
}

@available(iOS 18.0, *)
private struct DuoSheetWidthSizing: PresentationSizing {
    let width: CGFloat

    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        ProposedViewSize(width: width, height: nil)
    }
}

private extension View {
    @ViewBuilder
    func duoPresentationPlacement(_ usesLeading: Bool) -> some View {
        #if os(iOS)
        if #available(iOS 27.0, *) {
            self.presentationPlacement(usesLeading ? .leading : .automatic)
        } else {
            self
        }
        #else
        self
        #endif
    }

    @ViewBuilder
    func duoPresentationSizing(_ width: CGFloat?) -> some View {
        if #available(iOS 18.0, *) {
            if let width {
                self.presentationSizing(DuoSheetWidthSizing(width: width))
            } else {
                self.presentationSizing(.automatic)
            }
        } else {
            self
        }
    }
}

#if canImport(UIKit)
private struct DuoSheetConfigurationHelper: UIViewControllerRepresentable {
    let targetWidth: CGFloat?
    let prefersLeadingPlacement: Bool
    let keepLargeUndimmed: Bool

    func makeUIViewController(context: Context) -> HelperVC {
        let vc = HelperVC()
        vc.targetWidth = targetWidth
        vc.prefersLeadingPlacement = prefersLeadingPlacement
        vc.keepLargeUndimmed = keepLargeUndimmed
        return vc
    }

    func updateUIViewController(_ uiViewController: HelperVC, context: Context) {
        uiViewController.targetWidth = targetWidth
        uiViewController.prefersLeadingPlacement = prefersLeadingPlacement
        uiViewController.keepLargeUndimmed = keepLargeUndimmed
        uiViewController.applyConfiguration()
    }

    final class HelperVC: UIViewController {
        var targetWidth: CGFloat?
        var prefersLeadingPlacement: Bool = false
        var keepLargeUndimmed: Bool = false

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            applyConfiguration()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            applyConfiguration()
        }

        func applyConfiguration() {
            var targetVC: UIViewController? = self
            while let current = targetVC, current.sheetPresentationController == nil {
                targetVC = current.parent
            }
            guard let presentingHost = targetVC ?? parent ?? self.presentingViewController?.presentedViewController,
                  let sheet = presentingHost.sheetPresentationController else { return }

            let desiredWidth = targetWidth ?? 0
            let shouldFollowPreferredWidth = (targetWidth != nil)
            let desiredDetentId: UISheetPresentationController.Detent.Identifier = keepLargeUndimmed ? .large : .medium

            let widthNeedsUpdate = abs(presentingHost.preferredContentSize.width - desiredWidth) > 0.5
            let pageSizingNeedsUpdate = sheet.prefersPageSizing != false
            let edgeAttachedNeedsUpdate = sheet.prefersEdgeAttachedInCompactHeight != (shouldFollowPreferredWidth || prefersLeadingPlacement)
            let followWidthNeedsUpdate = sheet.widthFollowsPreferredContentSizeWhenEdgeAttached != shouldFollowPreferredWidth
            let undimNeedsUpdate = sheet.largestUndimmedDetentIdentifier != desiredDetentId

            var placementNeedsUpdate = false
            if #available(iOS 27.0, *) {
                let desiredPlacement: UISheetPresentationController.Placement = prefersLeadingPlacement ? .leading : .automatic
                placementNeedsUpdate = sheet.preferredPlacement != desiredPlacement
            }

            guard widthNeedsUpdate
                || pageSizingNeedsUpdate
                || edgeAttachedNeedsUpdate
                || followWidthNeedsUpdate
                || undimNeedsUpdate
                || placementNeedsUpdate else {
                return
            }

            let applyBlock = {
                presentingHost.preferredContentSize = CGSize(width: desiredWidth, height: 0)
                sheet.prefersPageSizing = false
                sheet.prefersEdgeAttachedInCompactHeight = (shouldFollowPreferredWidth || self.prefersLeadingPlacement)
                sheet.widthFollowsPreferredContentSizeWhenEdgeAttached = shouldFollowPreferredWidth
                if #available(iOS 27.0, *) {
                    sheet.preferredPlacement = self.prefersLeadingPlacement ? .leading : .automatic
                }
                sheet.largestUndimmedDetentIdentifier = desiredDetentId
            }

            if sheet.presentedView?.window != nil {
                sheet.animateChanges(applyBlock)
            } else {
                applyBlock()
            }
        }
    }
}
#else
private struct DuoSheetConfigurationHelper: View {
    let targetWidth: CGFloat?
    let prefersLeadingPlacement: Bool
    let keepLargeUndimmed: Bool
    var body: some View { Color.clear }
}
#endif

// MARK: - Barre d'onglets verticale Liquid Glass pour l'écran extérieur de l'iPhone Duo
private struct DuoVerticalLiquidGlassTabBar: View {
    @Binding var selectedTab: String
    var showAIAssistant: Bool
    var availableHeight: CGFloat = 320
    var onSelectTab: (String) -> Void

    @Namespace private var tabSelectionNamespace

    var body: some View {
        let itemHeight = min(46, max(32, (availableHeight - 36) / 5.4))
        let showLabel = itemHeight >= 40
        let itemWidth: CGFloat = 46

        VStack(spacing: showLabel ? 5 : 4) {
            ForEach(LiquidGlassTabItem.unifiedTabs) { tab in
                let isSelected = (tab.id != "AI" && selectedTab == tab.id)
                    || (tab.id == "AI" && showAIAssistant)

                Button {
                    #if canImport(UIKit)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    #endif
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
                        if tab.id != "AI" {
                            selectedTab = tab.id
                        }
                        onSelectTab(tab.id)
                    }
                } label: {
                    VStack(spacing: 1.5) {
                        Image(systemName: tab.icon)
                            .font(.system(size: showLabel ? 15 : 16, weight: .semibold))
                            .foregroundStyle(
                                tab.id == "AI"
                                ? AnyShapeStyle(LinearGradient(colors: [.purple, .blue], startPoint: .topLeading, endPoint: .bottomTrailing))
                                : AnyShapeStyle(isSelected ? Color.blue : Color.primary.opacity(0.80))
                            )

                        if showLabel {
                            Text(tab.label)
                                .font(.system(size: 8, weight: isSelected ? .bold : .medium, design: .rounded))
                                .foregroundStyle(isSelected ? Color.blue : Color.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                    }
                    .frame(width: itemWidth, height: itemHeight)
                    .background {
                        if isSelected {
                            Circle()
                                .fill(tab.id == "AI" ? Color.purple.opacity(0.18) : Color.blue.opacity(0.16))
                                .glassEffect(.regular.interactive(), in: Circle())
                                .glassEffectID("duoOuterActiveTabPill", in: tabSelectionNamespace)
                        }
                    }
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.label)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 5)
        .glassEffect(.regular.interactive(), in: Capsule())
    }
}

#Preview {
    ContentView(showLoading: false)
}
