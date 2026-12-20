import Combine
import MapKit
import SwiftUI

#if !canImport(UIKit)
import AppKit
#endif

class SharedMapView {
    static let main = SharedMapView()
    static let background = SharedMapView()

    let mapView: MKMapView

    private init() {
        mapView = MKMapView()
        mapView.showsUserLocation = true
        mapView.showsCompass = false

        // Register custom annotation view
        mapView.register(
            StationSwiftUIAnnotationView.self,
            forAnnotationViewWithReuseIdentifier: MKMapViewDefaultAnnotationViewReuseIdentifier)
        mapView.register(
            MKMarkerAnnotationView.self,
            forAnnotationViewWithReuseIdentifier:
                MKMapViewDefaultClusterAnnotationViewReuseIdentifier)

        // Set initial region matching selected city
        let defaultRegion = UserPreferencesManager.shared.selectedCityId.defaultRegion
        mapView.setRegion(defaultRegion, animated: false)

        // Hide clutter POIs (restaurants, cafés, shops…) but keep landmarks & cultural spots
        mapView.pointOfInterestFilter = MKPointOfInterestFilter(excluding: [
            .publicTransport,
            .restaurant,
            .cafe,
            .bakery,
            .brewery,
            .winery,
            .foodMarket,
            .nightlife,
            .store,
            .gasStation,
            .carRental,
            .evCharger,
            .parking,
            .atm,
            .bank,
            .laundry,
            .postOffice,
        ])
    }
}

class SimulatedUserAnnotation: NSObject, MKAnnotation {
    @objc dynamic var coordinate: CLLocationCoordinate2D
    var title: String?
    var subtitle: String?
    
    init(coordinate: CLLocationCoordinate2D, title: String? = "Ma position (Simulée)", subtitle: String? = nil) {
        self.coordinate = coordinate
        self.title = title
        self.subtitle = subtitle
    }
}

struct MapViewControllerBridge: UIViewRepresentable {
    @ObservedObject var data: MapDataService
    @Binding var selectedStation: MapStation?
    @Binding var userTrackingMode: MKUserTrackingMode
    var recenterTrigger: Bool
    
    @Environment(\.duoPosture) var duoPosture
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    @ObservedObject var locationManager = LocationManager.shared
    @ObservedObject var navigationManager = NavigationManager.shared
    @ObservedObject var preferences = UserPreferencesManager.shared
    @ObservedObject var navCoordinator = NavigationCoordinator.shared
    @ObservedObject var trafficService = TrafficService.shared
    var journey: Journey?  // Optional journey to display
    var focusedLinePreview: FocusedLinePreview? = nil  // Optional full line + stops preview
    var focusedSectionId: String? = nil  // Optional section to focus on
    var sheetHeight: CGFloat = 0
    var sheetDetent: PresentationDetent = .medium
    var leadingPanelInset: CGFloat = 0
    var useMainMap: Bool = false  // Default to background map if not specified
    var showAnnotations: Bool = true  // If false, skip annotations and overlays (for background mode)

    init(
        data: MapDataService,
        selectedStation: Binding<MapStation?>,
        userTrackingMode: Binding<MKUserTrackingMode>,
        recenterTrigger: Bool = false,
        journey: Journey? = nil,
        focusedLinePreview: FocusedLinePreview? = nil,
        focusedSectionId: String? = nil,
        sheetHeight: CGFloat = 0,
        sheetDetent: PresentationDetent = .medium,
        leadingPanelInset: CGFloat = 0,
        useMainMap: Bool = false,
        showAnnotations: Bool = true
    ) {
        self._data = ObservedObject(wrappedValue: data)
        self._selectedStation = selectedStation
        self._userTrackingMode = userTrackingMode
        self.recenterTrigger = recenterTrigger
        self.journey = journey
        self.focusedLinePreview = focusedLinePreview
        self.focusedSectionId = focusedSectionId
        self.sheetHeight = sheetHeight
        self.sheetDetent = sheetDetent
        self.leadingPanelInset = leadingPanelInset
        self.useMainMap = useMainMap
        self.showAnnotations = showAnnotations
    }

    #if canImport(UIKit)
    func makeUIView(context: Context) -> MKMapView {
        return makeMapView(context: context)
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        updateMapView(mapView, context: context)
    }
    #else
    func makeNSView(context: Context) -> MKMapView {
        return makeMapView(context: context)
    }

    func updateNSView(_ mapView: MKMapView, context: Context) {
        updateMapView(mapView, context: context)
    }
    #endif

    private func makeMapView(context: Context) -> MKMapView {
        let mapView = useMainMap ? SharedMapView.main.mapView : SharedMapView.background.mapView
        mapView.delegate = context.coordinator

        // Ensure location request happens (idempotent usually)
        LocationManager.shared.requestLocation()

        #if canImport(UIKit)
        // Ajouter un geste pour détecter le déplacement manuel de l'utilisateur
        if !(mapView.gestureRecognizers?.contains(where: { $0.name == "flowPanGesture" }) ?? false) {
            let panGesture = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePanGesture(_:)))
            panGesture.name = "flowPanGesture"
            panGesture.delegate = context.coordinator
            mapView.addGestureRecognizer(panGesture)
        }
        if useMainMap && showAnnotations,
           !(mapView.gestureRecognizers?.contains(where: { $0.name == "flowLiveVehicleTap" }) ?? false) {
            let tapGesture = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLiveVehicleTap(_:)))
            tapGesture.name = "flowLiveVehicleTap"
            tapGesture.cancelsTouchesInView = false
            tapGesture.delegate = context.coordinator
            mapView.addGestureRecognizer(tapGesture)
        }
        #else
        if useMainMap && showAnnotations,
           !(mapView.gestureRecognizers.contains(where: { $0 is NSClickGestureRecognizer && $0.target === context.coordinator })) {
            let clickGesture = NSClickGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLiveVehicleClick(_:)))
            mapView.addGestureRecognizer(clickGesture)
        }
        #endif

        if useMainMap && showAnnotations {
            let overlayView: LiveVehicleOverlayView
            if let existing = mapView.subviews.compactMap({ $0 as? LiveVehicleOverlayView }).first {
                overlayView = existing
            } else {
                let created = LiveVehicleOverlayView(frame: mapView.bounds)
                #if canImport(UIKit)
                created.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                #else
                created.autoresizingMask = [.width, .height]
                #endif
                mapView.addSubview(created)
                overlayView = created
            }
            overlayView.mapView = mapView
            overlayView.onFollowedVehicleUpdated = { [weak mapView, weak coordinator = context.coordinator] vehicle in
                guard let mapView, let coordinator else { return }
                coordinator.handleFollowedVehicleUpdate(vehicle, on: mapView)
            }
            context.coordinator.liveVehicleOverlayView = overlayView
        }

        return mapView
    }

    #if canImport(UIKit)
    private func compactBottomMargin(for mapView: MKMapView) -> CGFloat {
        let fallbackHeight: CGFloat = {
            switch sheetDetent {
            case NavigationCoordinator.collapsedSheetDetent:
                return 84
            case NavigationCoordinator.compactRouteSheetDetent:
                return 216
            case .large:
                return mapView.bounds.height > 0 ? mapView.bounds.height * 0.85 : 700
            default:
                return mapView.bounds.height > 0 ? mapView.bounds.height * 0.48 : 420
            }
        }()
        let rawBottom = sheetHeight > 0 ? sheetHeight : fallbackHeight
        let cappedBottom = mapView.bounds.height > 0 ? min(rawBottom, mapView.bounds.height * 0.60) : rawBottom
        return max(0, cappedBottom)
    }

    private func effectiveLayoutMargins(for mapView: MKMapView) -> UIEdgeInsets {
        switch duoPosture {
        case .unfoldedDualScreen:
            if sheetDetent == NavigationCoordinator.collapsedSheetDetent {
                return UIEdgeInsets(top: 0, left: 0, bottom: 100, right: 0)
            }
            let leftMargin = leadingPanelInset > 0 ? leadingPanelInset : 404
            return UIEdgeInsets(top: 0, left: leftMargin, bottom: 0, right: 0)
        case .foldedDuoOuterScreen:
            if sheetDetent == NavigationCoordinator.collapsedSheetDetent {
                return UIEdgeInsets(top: 0, left: 0, bottom: 100, right: 0)
            }
            return UIEdgeInsets(top: 0, left: 0, bottom: compactBottomMargin(for: mapView), right: 0)
        case .foldedSingleScreen:
            if horizontalSizeClass == .compact {
                return UIEdgeInsets(top: 0, left: 0, bottom: compactBottomMargin(for: mapView), right: 0)
            } else if UIDevice.current.userInterfaceIdiom == .pad && (selectedStation != nil || navCoordinator.selectedLiveVehicle != nil) {
                return UIEdgeInsets(top: 0, left: 396, bottom: 0, right: 0)
            }
            return .zero
        }
    }

    private func routeEdgePadding(for mapView: MKMapView, bottomMargin: CGFloat) -> UIEdgeInsets {
        // mapView.layoutMargins already accounts for safeAreaInsets.top, the bottom sheet, and Duo/iPad side panels.
        // Only add clean breathing room around the route bounding box.
        return UIEdgeInsets(top: 28, left: 36, bottom: 32, right: 36)
    }

    private func recenterMapOnUser(_ mapView: MKMapView, coordinate: CLLocationCoordinate2D, coordinator: Coordinator, animated: Bool) {
        if locationManager.isSimulating {
            mapView.setCenter(coordinate, animated: animated)
        } else if userTrackingMode != .none {
            coordinator.isProgrammaticTrackingUpdate = true
            mapView.setCenter(coordinate, animated: animated)
            if mapView.userTrackingMode != userTrackingMode {
                mapView.setUserTrackingMode(userTrackingMode, animated: false)
            }
            DispatchQueue.main.async {
                coordinator.isProgrammaticTrackingUpdate = false
            }
        } else {
            mapView.setCenter(coordinate, animated: animated)
        }
    }
    #endif

    #if !canImport(UIKit)
    /// Décale le centre de la caméra vers la gauche de l'écran afin de centrer la coordonnée cible
    /// dans le cadre visible à droite du panneau latéral macOS.
    private func macAdjustedCenterCoordinate(
        for target: CLLocationCoordinate2D,
        distance: CLLocationDistance,
        heading: CLLocationDirection,
        in mapView: MKMapView
    ) -> CLLocationCoordinate2D {
        guard leadingPanelInset > 0, isValidCoordinate(target) else { return target }
        let viewHeight = mapView.bounds.height > 0 ? mapView.bounds.height : 820
        let visibleHalfFovTan = tan(15.0 * .pi / 180.0)
        let metersPerPoint = (2.0 * distance * visibleHalfFovTan) / max(1.0, viewHeight)
        let shiftMeters = (leadingPanelInset / 2.0) * metersPerPoint
        let leftBearing = heading - 90.0
        return coordinate(from: target, distance: shiftMeters, bearing: leftBearing)
    }
    #endif

    private func updateMapView(_ mapView: MKMapView, context: Context) {
        context.coordinator.parent = self

        let leadingInsetChanged = abs(leadingPanelInset - context.coordinator.lastLeadingInset) > 4.0
        context.coordinator.lastLeadingInset = leadingPanelInset

        #if canImport(UIKit)
        let targetMargins = effectiveLayoutMargins(for: mapView)
        if mapView.layoutMargins != targetMargins {
            mapView.layoutMargins = targetMargins
        }
        let bottomMarginChanged = abs(targetMargins.bottom - context.coordinator.lastBottomMargin) > 8.0
            && mapView.bounds.height > 0
            && sheetDetent != .large
        if mapView.bounds.height > 0 {
            context.coordinator.lastBottomMargin = targetMargins.bottom
        }
        let viewportMarginChanged = bottomMarginChanged || leadingInsetChanged
        #else
        let targetMargins = NSEdgeInsetsZero
        let viewportMarginChanged = leadingInsetChanged && mapView.bounds.width > 0
        #endif

        // Handle City Switch Camera
        if context.coordinator.lastCityCameraTrigger != navCoordinator.cityCameraTrigger {
            context.coordinator.lastCityCameraTrigger = navCoordinator.cityCameraTrigger
            if let region = navCoordinator.cityCameraTarget {
                context.coordinator.hasInstalledStandardOverlays = false
                context.coordinator.lastSelectedStationId = nil
                mapView.setRegion(region, animated: true)
            }
        }

        // Handle Recenter Trigger (forced recenter)
        if context.coordinator.lastRecenterTrigger != recenterTrigger {
            context.coordinator.lastRecenterTrigger = recenterTrigger
            context.coordinator.userPannedDuringNavigation = false
            if let userCoord = locationManager.userLocation, isValidCoordinate(userCoord) {
                #if canImport(UIKit)
                recenterMapOnUser(mapView, coordinate: userCoord, coordinator: context.coordinator, animated: true)
                #else
                let distance = max(800, mapView.camera.centerCoordinateDistance)
                let adjusted = macAdjustedCenterCoordinate(for: userCoord, distance: distance, heading: mapView.camera.heading, in: mapView)
                mapView.setCenter(adjusted, animated: true)
                #endif
            }
            #if canImport(UIKit)
            if !locationManager.isSimulating {
                mapView.setUserTrackingMode(userTrackingMode, animated: true)
            }
            #endif
        }

        // Handle Tracking Mode (only when no station is selected, so tracking never fights station centering)
        #if canImport(UIKit)
        if selectedStation == nil {
            if !locationManager.isSimulating {
                if mapView.userTrackingMode != userTrackingMode {
                    mapView.setUserTrackingMode(userTrackingMode, animated: true)
                    if userTrackingMode != .none, let userCoord = locationManager.userLocation, isValidCoordinate(userCoord) {
                        recenterMapOnUser(mapView, coordinate: userCoord, coordinator: context.coordinator, animated: true)
                    }
                }
            } else {
                // In simulation, if userTrackingMode changes, we force-center immediately
                if context.coordinator.lastSimulatedTrackingMode != userTrackingMode {
                    context.coordinator.lastSimulatedTrackingMode = userTrackingMode
                    if userTrackingMode != .none, let userCoord = locationManager.userLocation, isValidCoordinate(userCoord) {
                        mapView.setCenter(userCoord, animated: true)
                    }
                }
            }
        }
        #endif

        // If showAnnotations is false, clear everything and skip updates (background mode)
        if !showAnnotations {
            context.coordinator.hasInstalledStandardOverlays = false
            context.coordinator.liveVehicleOverlayView?.isLiveEnabled = false
            mapView.removeOverlays(mapView.overlays)
            mapView.removeAnnotations(mapView.annotations.filter { !($0 is MKUserLocation || $0 is SimulatedUserAnnotation) })
            return
        }

        // Check if we have an active journey or a focused full-line preview
        if let journey = journey {
            context.coordinator.lastFocusedLineId = nil
            context.coordinator.hasInstalledStandardOverlays = false
            if context.coordinator.lastDrawnJourneyId != journey.id.uuidString {
                context.coordinator.lastDrawnJourneyId = journey.id.uuidString
                context.coordinator.lastNavJourneyId = journey.id.uuidString
                context.coordinator.userPannedDuringNavigation = false
                context.coordinator.navStartUserLocation = locationManager.userLocation
                mapView.removeOverlays(mapView.overlays)
                mapView.removeAnnotations(mapView.annotations.filter { !($0 is MKUserLocation || $0 is SimulatedUserAnnotation) })

                drawJourney(journey, on: mapView)
            }

            // Zoom/pan to focused section or entire journey (only if not simulating and not actively tracking user)
            if !locationManager.isSimulating {
                let applyRouteZoom: (() -> Void)? = {
                    if let focusedSectionId = focusedSectionId {
                        if context.coordinator.lastZoomedSectionId != focusedSectionId || (viewportMarginChanged && userTrackingMode == .none) {
                            context.coordinator.lastZoomedSectionId = focusedSectionId
                            if let sections = journey.sections,
                               let section = sections.first(where: { $0.id == focusedSectionId }) {
                                return { self.zoomToSection(section, on: mapView, bottomMargin: targetMargins.bottom) }
                            }
                        }
                    } else if context.coordinator.lastZoomedJourneyId != journey.id.uuidString || (viewportMarginChanged && userTrackingMode == .none) {
                        context.coordinator.lastZoomedJourneyId = journey.id.uuidString
                        context.coordinator.lastZoomedSectionId = nil
                        return { self.zoomToJourney(journey, on: mapView, bottomMargin: targetMargins.bottom) }
                    }
                    return nil
                }()

                if let applyRouteZoom = applyRouteZoom {
                    var wasTracking = false
                    if userTrackingMode != .none {
                        wasTracking = true
                        DispatchQueue.main.async {
                            self.userTrackingMode = .none
                        }
                    }
                    #if canImport(UIKit)
                    if mapView.userTrackingMode != .none {
                        wasTracking = true
                        context.coordinator.isProgrammaticTrackingUpdate = true
                        mapView.setUserTrackingMode(.none, animated: false)
                        DispatchQueue.main.async {
                            context.coordinator.isProgrammaticTrackingUpdate = false
                        }
                    }
                    #endif
                    if wasTracking {
                        DispatchQueue.main.async(execute: applyRouteZoom)
                    } else {
                        applyRouteZoom()
                    }
                }

                // Auto-follow user during real navigation once they start moving (>25m) if they haven't manually panned
                if navigationManager.isNavigating,
                   !context.coordinator.userPannedDuringNavigation,
                   userTrackingMode == .none,
                   let startLoc = context.coordinator.navStartUserLocation,
                   let currentLoc = locationManager.userLocation,
                   isValidCoordinate(startLoc),
                   isValidCoordinate(currentLoc) {
                    let movedMeters = CLLocation(latitude: startLoc.latitude, longitude: startLoc.longitude)
                        .distance(from: CLLocation(latitude: currentLoc.latitude, longitude: currentLoc.longitude))
                    if movedMeters > 25.0 {
                        DispatchQueue.main.async {
                            self.userTrackingMode = .follow
                        }
                    }
                }
            }
        } else if let linePreview = focusedLinePreview {
            context.coordinator.lastDrawnJourneyId = nil
            context.coordinator.lastZoomedJourneyId = nil
            context.coordinator.lastZoomedSectionId = nil
            context.coordinator.lastNavJourneyId = nil
            context.coordinator.hasInstalledStandardOverlays = false

            let isNewFocusedLine = context.coordinator.lastFocusedLineId != linePreview.id
            if isNewFocusedLine || viewportMarginChanged {
                context.coordinator.lastFocusedLineId = linePreview.id
                if isNewFocusedLine || mapView.overlays.isEmpty {
                    mapView.removeOverlays(mapView.overlays)
                    mapView.removeAnnotations(mapView.annotations.filter { !($0 is MKUserLocation || $0 is SimulatedUserAnnotation) })
                    drawFocusedLinePreview(linePreview, on: mapView)
                }
                var wasTracking = false
                if isNewFocusedLine && userTrackingMode != .none {
                    wasTracking = true
                    DispatchQueue.main.async {
                        self.userTrackingMode = .none
                    }
                }
                #if canImport(UIKit)
                if isNewFocusedLine && !locationManager.isSimulating && mapView.userTrackingMode != .none {
                    wasTracking = true
                    context.coordinator.isProgrammaticTrackingUpdate = true
                    mapView.setUserTrackingMode(.none, animated: false)
                    DispatchQueue.main.async {
                        context.coordinator.isProgrammaticTrackingUpdate = false
                    }
                }
                #endif
                if wasTracking {
                    DispatchQueue.main.async {
                        self.zoomToFocusedLinePreview(linePreview, on: mapView, bottomMargin: targetMargins.bottom)
                    }
                } else {
                    zoomToFocusedLinePreview(linePreview, on: mapView, bottomMargin: targetMargins.bottom)
                }
            }
        } else {
            let hadJourney = context.coordinator.lastZoomedJourneyId != nil || context.coordinator.lastDrawnJourneyId != nil
            let hadFocusedLine = context.coordinator.lastFocusedLineId != nil
            if hadJourney || hadFocusedLine {
                context.coordinator.hasInstalledStandardOverlays = false
            }
            if hadJourney {
                context.coordinator.lastSelectedStationId = nil
            }
            let arrowsToRemove = mapView.annotations.filter { $0 is LineDirectionArrowAnnotation }
            if !arrowsToRemove.isEmpty {
                mapView.removeAnnotations(arrowsToRemove)
            }
            context.coordinator.lastDrawnJourneyId = nil
            context.coordinator.lastZoomedJourneyId = nil
            context.coordinator.lastZoomedSectionId = nil
            context.coordinator.lastFocusedLineId = nil
            context.coordinator.lastNavJourneyId = nil
            context.coordinator.userPannedDuringNavigation = false
            // Standard behavior: Show all lines
            updateStandardOverlays(mapView, data: data, coordinator: context.coordinator)
            if hadJourney || hadFocusedLine {
                context.coordinator.updateAnnotations(in: mapView.region, for: mapView)
            }
        }

        // Center on user at startup
        if !data.hasCenteredOnUser,
           selectedStation == nil,
           journey == nil,
           focusedLinePreview == nil,
           let userCoord = locationManager.userLocation,
           isValidCoordinate(userCoord) {
            #if canImport(UIKit)
            let region = MKCoordinateRegion(center: userCoord, span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05))
            #else
            let adjusted = macAdjustedCenterCoordinate(for: userCoord, distance: 5500, heading: mapView.camera.heading, in: mapView)
            let region = MKCoordinateRegion(center: adjusted, span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05))
            #endif
            mapView.setRegion(region, animated: true)

            // Set tracking mode to follow and mark as centered on main thread
            DispatchQueue.main.async {
                data.hasCenteredOnUser = true
                self.userTrackingMode = .follow
            }
        }

        // Handle Station Platform Plan & Track Highlighting
        let shouldZoomPlatform = context.coordinator.lastPlatformCameraTrigger != navCoordinator.platformCameraTrigger
        context.coordinator.lastPlatformCameraTrigger = navCoordinator.platformCameraTrigger
        context.coordinator.syncStationPlatforms(
            navCoordinator.highlightedStationPlatform,
            on: mapView,
            zoomToPlatform: shouldZoomPlatform
        )

        // 3D Camera Pitch implementation for selected station
        if let station = selectedStation, isValidCoordinate(station.coordinate) {
            if journey == nil && focusedLinePreview == nil && !shouldZoomPlatform && navCoordinator.highlightedStationPlatform == nil {
                let isNewStation = context.coordinator.lastSelectedStationId != station.id
                if isNewStation || viewportMarginChanged {
                    context.coordinator.lastSelectedStationId = station.id
                    context.coordinator.lastSelectedStationCoordinate = station.coordinate
                    var wasTracking = false
                    if isNewStation {
                        context.coordinator.syncExplorationExits(for: station, on: mapView)
                        if userTrackingMode != .none {
                            wasTracking = true
                            DispatchQueue.main.async {
                                self.userTrackingMode = .none
                            }
                        }
                        #if canImport(UIKit)
                        if !locationManager.isSimulating && mapView.userTrackingMode != .none {
                            wasTracking = true
                            context.coordinator.isProgrammaticTrackingUpdate = true
                            mapView.setUserTrackingMode(.none, animated: false)
                            DispatchQueue.main.async {
                                context.coordinator.isProgrammaticTrackingUpdate = false
                            }
                        }
                        #endif
                    }
                    let overview = Coordinator.stationOverviewCameraTarget(
                        for: station,
                        activeCategories: data.activeCategories,
                        favoriteStationIds: FavoritesService.shared.favoriteStationIds
                    )
                    let distance = isNewStation ? overview.distance : max(600, mapView.camera.centerCoordinateDistance)
                    let pitch = isNewStation ? 25 : mapView.camera.pitch
                    let heading = mapView.camera.heading
                    #if canImport(UIKit)
                    let targetCoord = overview.center
                    #else
                    let targetCoord = macAdjustedCenterCoordinate(for: overview.center, distance: distance, heading: heading, in: mapView)
                    #endif
                    let applyCamera = {
                        let camera = MKMapCamera(lookingAtCenter: targetCoord, fromDistance: distance, pitch: pitch, heading: heading)
                        mapView.setCamera(camera, animated: true)
                    }
                    if wasTracking {
                        DispatchQueue.main.async(execute: applyCamera)
                    } else {
                        applyCamera()
                    }
                    if isNewStation {
                        context.coordinator.lastSelectedStationCoordinate = overview.center
                        context.coordinator.updateAnnotations(in: mapView.region, for: mapView)
                    }
                }
            }
        } else {
            if context.coordinator.lastSelectedStationId != nil {
                let lastCoord = context.coordinator.lastSelectedStationCoordinate
                context.coordinator.lastSelectedStationId = nil
                context.coordinator.lastSelectedStationCoordinate = nil
                context.coordinator.syncExplorationExits(for: nil, on: mapView)

                if journey == nil && focusedLinePreview == nil {
                    context.coordinator.updateAnnotations(in: mapView.region, for: mapView)
                    if let lastCoord = lastCoord, isValidCoordinate(lastCoord) {
                        #if canImport(UIKit)
                        let resetCoord = lastCoord
                        #else
                        let resetCoord = macAdjustedCenterCoordinate(for: lastCoord, distance: 1500, heading: mapView.camera.heading, in: mapView)
                        #endif
                        let camera = MKMapCamera(lookingAtCenter: resetCoord, fromDistance: 1500, pitch: 0, heading: mapView.camera.heading)
                        mapView.setCamera(camera, animated: true)
                    } else {
                        let camera = mapView.camera
                        camera.pitch = 0
                        mapView.setCamera(camera, animated: true)
                    }
                }
            }

            // Re-center on user when sheet size changes while tracking user
            #if canImport(UIKit)
            if viewportMarginChanged,
               focusedLinePreview == nil,
               userTrackingMode != .none,
               let userCoord = locationManager.userLocation,
               isValidCoordinate(userCoord) {
                recenterMapOnUser(mapView, coordinate: userCoord, coordinator: context.coordinator, animated: true)
            }
            #endif
        }

        // Handle simulation location tracking and centering
        if locationManager.isSimulating, let userCoord = locationManager.userLocation, isValidCoordinate(userCoord) {
            let justStartedSim = !context.coordinator.wasSimulating
            context.coordinator.wasSimulating = true
            mapView.showsUserLocation = false
            if let existing = mapView.annotations.first(where: { $0 is SimulatedUserAnnotation }) as? SimulatedUserAnnotation {
                existing.coordinate = userCoord
            } else {
                let simUser = SimulatedUserAnnotation(coordinate: userCoord)
                mapView.addAnnotation(simUser)
            }
            if userTrackingMode != .none {
                if justStartedSim && mapView.camera.centerCoordinateDistance > 2500 {
                    let camera = MKMapCamera(lookingAtCenter: userCoord, fromDistance: 1200, pitch: 45, heading: mapView.camera.heading)
                    mapView.setCamera(camera, animated: true)
                } else {
                    mapView.setCenter(userCoord, animated: true)
                }
            }
        } else {
            context.coordinator.wasSimulating = false
            mapView.showsUserLocation = true
            let simAnnotations = mapView.annotations.filter { $0 is SimulatedUserAnnotation }
            if !simAnnotations.isEmpty {
                mapView.removeAnnotations(simAnnotations)
            }
        }
        
        // Refresh annotations when active categories change or stations are loaded/snapped
        let stationsChanged = context.coordinator.lastStationsRevision != data.stationsRevision
        let categoriesChanged = context.coordinator.lastActiveCategories != data.activeCategories
        if categoriesChanged || stationsChanged {
            if stationsChanged || categoriesChanged {
                let existingStationAnnos = mapView.annotations.filter { $0 is StationAnnotation }
                if !existingStationAnnos.isEmpty {
                    mapView.removeAnnotations(existingStationAnnos)
                }
            }
            context.coordinator.lastStationsRevision = data.stationsRevision
            context.coordinator.lastActiveCategories = data.activeCategories
            context.coordinator.updateAnnotations(in: mapView.region, for: mapView)
        }

        // Rafraîchir les annotations quand le référentiel de couleurs de bus termine son chargement
        if context.coordinator.lastColorsRevision != data.colorsRevision {
            context.coordinator.lastColorsRevision = data.colorsRevision
            for annotation in mapView.annotations where annotation is StationAnnotation {
                if let view = mapView.view(for: annotation) as? StationSwiftUIAnnotationView {
                    view.refreshAppearance()
                }
            }
        }

        // Synchroniser la couche de blobs temps réel (IDFM à Paris, métro/tram régionaux + TER/TGV partout)
        if useMainMap {
            LiveVehiclePositionService.shared.syncTrafficStatuses(from: trafficService.lines)
            if let liveOverlay = context.coordinator.liveVehicleOverlayView {
                liveOverlay.activeCategories = data.activeCategories
                liveOverlay.favoriteLines = FavoritesService.shared.favoriteLinesList
                liveOverlay.focusedLinePreview = focusedLinePreview
                liveOverlay.activeJourney = journey
                liveOverlay.selectedVehicleId = navCoordinator.selectedLiveVehicle?.id
                liveOverlay.isLiveEnabled = preferences.showLiveVehiclesOnMap
            }
            if let selectedLive = navCoordinator.selectedLiveVehicle,
               selectedLive.cityId != data.activeCityLoaded && selectedLive.transportType != .train {
                DispatchQueue.main.async {
                    navCoordinator.clearLiveVehicle()
                }
            }
            context.coordinator.syncSelectedVehicleHighlight(
                navCoordinator.selectedLiveVehicle,
                isShowingJourneyOrLine: journey != nil || focusedLinePreview != nil,
                on: mapView
            )
            if let selectedVehicle = navCoordinator.selectedLiveVehicle,
               context.coordinator.lastZoomedLiveVehicleId != selectedVehicle.id {
                context.coordinator.lastZoomedLiveVehicleId = selectedVehicle.id
                let distance = min(max(1200.0, mapView.camera.centerCoordinateDistance), 6500.0)
                #if canImport(UIKit)
                let targetCoord = selectedVehicle.coordinate
                #else
                let targetCoord = macAdjustedCenterCoordinate(for: selectedVehicle.coordinate, distance: distance, heading: mapView.camera.heading, in: mapView)
                #endif
                let camera = MKMapCamera(
                    lookingAtCenter: targetCoord,
                    fromDistance: distance,
                    pitch: mapView.camera.pitch,
                    heading: mapView.camera.heading
                )
                mapView.setCamera(camera, animated: true)
            } else if navCoordinator.selectedLiveVehicle == nil {
                context.coordinator.lastZoomedLiveVehicleId = nil
            }
        }
    }

    private func isValidCoordinate(_ coordinate: CLLocationCoordinate2D) -> Bool {
        return coordinate.latitude != 0.0 && coordinate.longitude != 0.0 && coordinate.latitude >= -90.0 && coordinate.latitude <= 90.0 && coordinate.longitude >= -180.0 && coordinate.longitude <= 180.0
    }

    private func drawJourney(_ journey: Journey, on mapView: MKMapView) {
        guard let sections = journey.sections else { return }

        var allCoordinates: [CLLocationCoordinate2D] = []
        var transitCasings: [ColoredPolyline] = []
        var transitFills: [ColoredPolyline] = []

        for section in sections where section.type == "public_transport" {
            guard let display = section.display_informations else { continue }

            let hexColor = display.color ?? "CCCCCC"
            let color = UIColor(hex: hexColor) ?? .blue

            var routeCoordinates: [CLLocationCoordinate2D] = []
            if let geojson = section.geojson, let coordinates = geojson.coordinates {
                for coord in coordinates {
                    if coord.count >= 2 {
                        let coordinate = CLLocationCoordinate2D(latitude: coord[1], longitude: coord[0])
                        if isValidCoordinate(coordinate) {
                            routeCoordinates.append(coordinate)
                        }
                    }
                }
            }

            // Utiliser en priorité le tracé officiel de la carte découpé sur la portion du trajet
            let intermediates = section.stop_date_times?.compactMap { $0.stop_point.coordinate } ?? []
            var usedTransitTrace = false
            if let fromCoord = section.from?.coordinate,
               let toCoord = section.to?.coordinate {
                let lineCode = display.code ?? display.label ?? ""
                if let precise = TransitTraceService.shared.getPreciseCoordinates(
                    forLine: lineCode,
                    commercialMode: display.commercial_mode,
                    physicalMode: display.physical_mode,
                    from: fromCoord,
                    to: toCoord,
                    intermediates: intermediates
                ),
                   !TransitTraceService.shared.isGeometryAberrant(
                       precise,
                       from: fromCoord,
                       to: toCoord,
                       intermediates: intermediates
                   ),
                   precise.count >= 2 {
                    routeCoordinates = precise
                    usedTransitTrace = true
                } else if TransitTraceService.shared.isGeometryAberrant(
                    routeCoordinates,
                    from: fromCoord,
                    to: toCoord,
                    intermediates: intermediates
                ) {
                    let fallback = TransitTraceService.shared.orderedWaypoints(
                        from: fromCoord,
                        to: toCoord,
                        intermediates: intermediates
                    )
                    if fallback.count >= 2 {
                        routeCoordinates = fallback
                    }
                }
            }

            var sectionFinalCoordinates: [CLLocationCoordinate2D] = []
            if !routeCoordinates.isEmpty {
                let finalCoordinates = usedTransitTrace
                    ? MapDataService.gaussianSmoothArcLength(
                        routeCoordinates,
                        sigmaMeters: 70.0,
                        stepMeters: 12.0,
                        simplifyToleranceMeters: 0.25
                    )
                    : MapDataService.smoothCoordinates(routeCoordinates, passes: 3, maxCornerOffsetMeters: 28.0)
                sectionFinalCoordinates = finalCoordinates
                let cleanLineName = (display.code ?? display.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let status = TrafficService.shared.lines.first(where: {
                    $0.lineId.lowercased() == cleanLineName.lowercased()
                })?.status ?? .normal
                let sectionType = display.transportType
                let isDashedLine = (MapDataService.shared.currentActiveCityCode == .paris && sectionType == .metro)
                    && ["15", "16", "17", "18"].contains(cleanLineName)

                if !isDashedLine {
                    let casingPolyline = ColoredPolyline(
                        coordinates: finalCoordinates, count: finalCoordinates.count)
                    casingPolyline.color = color
                    casingPolyline.lineName = cleanLineName
                    casingPolyline.isDashed = false
                    casingPolyline.isCasing = true
                    casingPolyline.status = status
                    transitCasings.append(casingPolyline)
                }

                let polyline = ColoredPolyline(
                    coordinates: finalCoordinates, count: finalCoordinates.count)
                polyline.color = color
                polyline.lineName = cleanLineName
                polyline.isDashed = isDashedLine
                polyline.isCasing = false
                polyline.status = status
                transitFills.append(polyline)

                allCoordinates.append(contentsOf: finalCoordinates)
            }

            // Add start/end markers for sections, aligned to the drawn section polyline endpoints
            let currentZoomLevel = StationMapZoomLevel.from(latitudeDelta: mapView.region.span.latitudeDelta)
            let sectionTransportType = section.display_informations?.transportType ?? .metro
            if let fromPlace = section.from, let rawFromCoord = fromPlace.coordinate, isValidCoordinate(rawFromCoord) {
                let fromCoord: CLLocationCoordinate2D
                if let firstPt = sectionFinalCoordinates.first,
                   CLLocation(latitude: rawFromCoord.latitude, longitude: rawFromCoord.longitude)
                    .distance(from: CLLocation(latitude: firstPt.latitude, longitude: firstPt.longitude)) <= 300.0 {
                    fromCoord = firstPt
                } else {
                    fromCoord = rawFromCoord
                }
                let annotation = StationAnnotation(
                    station: MapStation(
                        id: fromPlace.id ?? UUID().uuidString, name: fromPlace.name ?? "",
                        coordinate: fromCoord, platforms: [], isHub: false, mainType: sectionTransportType,
                        lines: []),
                    zoomLevel: currentZoomLevel)
                mapView.addAnnotation(annotation)
                
                // Add Entry Exits
                if let stationId = fromPlace.id {
                    let exits = StationExitsService.shared.exitsForStation(id: stationId)
                    for exit in exits where exit.is_entry {
                        if let coords = exit.coordinates {
                            let exitCoord = CLLocationCoordinate2D(latitude: coords.lat, longitude: coords.lon)
                            let exitAnnotation = ExitMarkerAnnotation(
                                coordinate: exitCoord,
                                title: "Accès \(exit.exit_number ?? 0): \(exit.exit_name ?? "Entrée")",
                                subtitle: "Entrée pour la station \(fromPlace.name ?? "")",
                                isEntry: true,
                                exitId: exit.exit_id,
                                exitNumber: exit.exit_number,
                                exitName: exit.exit_name,
                                isJourneyExit: true
                            )
                            mapView.addAnnotation(exitAnnotation)
                        }
                    }
                }
            }
            
            if let toPlace = section.to, let rawToCoord = toPlace.coordinate, isValidCoordinate(rawToCoord) {
                let toCoord: CLLocationCoordinate2D
                if let lastPt = sectionFinalCoordinates.last,
                   CLLocation(latitude: rawToCoord.latitude, longitude: rawToCoord.longitude)
                    .distance(from: CLLocation(latitude: lastPt.latitude, longitude: lastPt.longitude)) <= 300.0 {
                    toCoord = lastPt
                } else {
                    toCoord = rawToCoord
                }
                let annotation = StationAnnotation(
                    station: MapStation(
                        id: toPlace.id ?? UUID().uuidString, name: toPlace.name ?? "",
                        coordinate: toCoord, platforms: [], isHub: false, mainType: sectionTransportType,
                        lines: []),
                    zoomLevel: currentZoomLevel)
                mapView.addAnnotation(annotation)
                
                // Add Exit Exits
                if let stationId = toPlace.id {
                    let exits = StationExitsService.shared.exitsForStation(id: stationId)
                    for exit in exits where exit.is_exit {
                        if let coords = exit.coordinates {
                            let exitCoord = CLLocationCoordinate2D(latitude: coords.lat, longitude: coords.lon)
                            let exitAnnotation = ExitMarkerAnnotation(
                                coordinate: exitCoord,
                                title: "Sortie \(exit.exit_number ?? 0): \(exit.exit_name ?? "Sortie")",
                                subtitle: "Sortie de la station \(toPlace.name ?? "")",
                                isEntry: false,
                                exitId: exit.exit_id,
                                exitNumber: exit.exit_number,
                                exitName: exit.exit_name,
                                isJourneyExit: true
                            )
                            mapView.addAnnotation(exitAnnotation)
                        }
                    }
                }
            }
        }

        if !transitCasings.isEmpty {
            mapView.addOverlays(transitCasings, level: .aboveRoads)
        }
        if !transitFills.isEmpty {
            mapView.addOverlays(transitFills, level: .aboveRoads)
        }

        // Walking sections
        for section in sections where section.type == "street_network" || section.mode == "walking"
        {
            guard let geojson = section.geojson,
                let coordinates = geojson.coordinates
            else { continue }

            var routeCoordinates: [CLLocationCoordinate2D] = []
            for coord in coordinates {
                if coord.count >= 2 {
                    let coordinate = CLLocationCoordinate2D(latitude: coord[1], longitude: coord[0])
                    if isValidCoordinate(coordinate) {
                        routeCoordinates.append(coordinate)
                    }
                }
            }

            if !routeCoordinates.isEmpty {
                let smoothedWalk = MapDataService.smoothCoordinates(routeCoordinates, passes: 1, maxCornerOffsetMeters: 6.0)
                let polyline = ColoredPolyline(
                    coordinates: smoothedWalk, count: smoothedWalk.count)
                polyline.color = .lightGray
                polyline.isDashed = true
                mapView.addOverlay(polyline, level: .aboveRoads)
                allCoordinates.append(contentsOf: smoothedWalk)
            }
        }

        // If this is the first time drawing this journey (or we want to re-center), we could.
        // But maybe we shouldn't force re-center on every update if user is panning.
        // For now, let's not force re-center here, rely on "followUserLocation" or initial setup.
    }

    private func drawFocusedLinePreview(_ preview: FocusedLinePreview, on mapView: MKMapView) {
        let lineColor = UIColor(preview.color)
        let isDashedLine = (preview.cityId == .paris && preview.type == .metro)
            && ["15", "16", "17", "18"].contains(preview.lineName)

        var casings: [ColoredPolyline] = []
        var fills: [ColoredPolyline] = []

        for polyline in preview.polylines {
            if !isDashedLine {
                let casing = ColoredPolyline(points: polyline.points(), count: polyline.pointCount)
                casing.color = lineColor
                casing.lineName = preview.lineName
                casing.type = preview.type
                casing.isDashed = false
                casing.isCasing = true
                casings.append(casing)
            }

            let fill = ColoredPolyline(points: polyline.points(), count: polyline.pointCount)
            fill.color = lineColor
            fill.lineName = preview.lineName
            fill.type = preview.type
            fill.isDashed = isDashedLine
            fill.isCasing = false
            fills.append(fill)
        }

        if !casings.isEmpty {
            mapView.addOverlays(casings, level: .aboveRoads)
        }
        if !fills.isEmpty {
            mapView.addOverlays(fills, level: .aboveRoads)
        }

        let focusedLine = StationLine(name: preview.lineName, type: preview.type)
        let stopAnnotations = preview.stops.map { stop in
            let coord = Coordinator.snappedLineCoordinate(for: stop, line: focusedLine)
            return StationAnnotation(
                station: stop,
                coordinate: coord,
                focusedLine: focusedLine,
                showStationName: true,
                zoomLevel: .medium,
                isFocusedLineStop: true
            )
        }
        if !stopAnnotations.isEmpty {
            mapView.addAnnotations(stopAnnotations)
        }

        if preview.showDirectionArrows {
            struct RawArrowCandidate {
                let coordinate: CLLocationCoordinate2D
                let bearing: CLLocationDirection
                let polylineIndex: Int
            }

            // Extraire les segments de chaque polyline pour détecter les tronçons bidirectionnels
            let polylineCoords: [[CLLocationCoordinate2D]] = preview.polylines.map { poly in
                let pts = poly.points()
                return (0..<poly.pointCount).map { pts[$0].coordinate }
            }

            var candidates: [RawArrowCandidate] = []
            for (polyIndex, coords) in polylineCoords.enumerated() {
                guard coords.count >= 2 else { continue }

                var totalLength: CLLocationDistance = 0
                for i in 0..<(coords.count - 1) {
                    totalLength += CLLocation(latitude: coords[i].latitude, longitude: coords[i].longitude)
                        .distance(from: CLLocation(latitude: coords[i + 1].latitude, longitude: coords[i + 1].longitude))
                }
                guard totalLength >= 140.0 else { continue }

                let spacing: CLLocationDistance = 380.0
                var nextArrowDist: CLLocationDistance = min(180.0, totalLength * 0.5)
                var accumulated: CLLocationDistance = 0

                for i in 0..<(coords.count - 1) {
                    let c1 = coords[i]
                    let c2 = coords[i + 1]
                    let segLen = CLLocation(latitude: c1.latitude, longitude: c1.longitude)
                        .distance(from: CLLocation(latitude: c2.latitude, longitude: c2.longitude))
                    guard segLen > 1.0 else { continue }

                    while nextArrowDist <= accumulated + segLen && nextArrowDist <= totalLength - 90.0 {
                        let t = (nextArrowDist - accumulated) / segLen
                        let lat = c1.latitude + (c2.latitude - c1.latitude) * t
                        let lon = c1.longitude + (c2.longitude - c1.longitude) * t
                        let bearing = calculateBearing(from: c1, to: c2)
                        candidates.append(
                            RawArrowCandidate(
                                coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                                bearing: bearing,
                                polylineIndex: polyIndex
                            )
                        )
                        nextArrowDist += spacing
                    }
                    accumulated += segLen
                }
            }

            var arrowAnnotations: [LineDirectionArrowAnnotation] = []
            for cand in candidates {
                let candLoc = CLLocation(latitude: cand.coordinate.latitude, longitude: cand.coordinate.longitude)
                var hasOppositeDirection = false

                for (otherIdx, otherCoords) in polylineCoords.enumerated() where otherIdx != cand.polylineIndex && otherCoords.count >= 2 {
                    for i in 0..<(otherCoords.count - 1) {
                        let a = otherCoords[i]
                        let b = otherCoords[i + 1]
                        let mid = CLLocation(
                            latitude: (a.latitude + b.latitude) * 0.5,
                            longitude: (a.longitude + b.longitude) * 0.5
                        )
                        let distA = candLoc.distance(from: CLLocation(latitude: a.latitude, longitude: a.longitude))
                        let distB = candLoc.distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
                        let distMid = candLoc.distance(from: mid)
                        if min(distA, distB, distMid) <= 40.0 {
                            let otherBearing = calculateBearing(from: a, to: b)
                            let cosDiff = cos((cand.bearing - otherBearing) * .pi / 180.0)
                            if cosDiff < -0.65 {
                                hasOppositeDirection = true
                                break
                            }
                        }
                    }
                    if hasOppositeDirection { break }
                }

                // Éviter de dupliquer une flèche bidirectionnelle sur la même route
                if hasOppositeDirection {
                    let alreadyNearby = arrowAnnotations.contains { existing in
                        existing.isBidirectional &&
                        candLoc.distance(from: CLLocation(latitude: existing.coordinate.latitude, longitude: existing.coordinate.longitude)) < 160.0
                    }
                    if alreadyNearby { continue }
                }

                arrowAnnotations.append(
                    LineDirectionArrowAnnotation(
                        coordinate: cand.coordinate,
                        bearingDegrees: cand.bearing,
                        color: lineColor,
                        isBidirectional: hasOppositeDirection
                    )
                )
            }

            if !arrowAnnotations.isEmpty {
                mapView.addAnnotations(arrowAnnotations)
            }
        }
    }

    private func zoomToFocusedLinePreview(_ preview: FocusedLinePreview, on mapView: MKMapView, bottomMargin: CGFloat = 130) {
        var allCoordinates: [CLLocationCoordinate2D] = []
        for polyline in preview.polylines {
            let pts = polyline.points()
            for i in 0..<polyline.pointCount {
                let coord = pts[i].coordinate
                if isValidCoordinate(coord) {
                    allCoordinates.append(coord)
                }
            }
        }
        let focusedLine = StationLine(name: preview.lineName, type: preview.type)
        for stop in preview.stops {
            let stopCoord = Coordinator.snappedLineCoordinate(for: stop, line: focusedLine)
            if isValidCoordinate(stopCoord) {
                allCoordinates.append(stopCoord)
            }
        }

        guard !allCoordinates.isEmpty else { return }
        let boundingRect = MKMapRect(coordinates: allCoordinates)
        #if canImport(UIKit)
        let padding = routeEdgePadding(for: mapView, bottomMargin: bottomMargin)
        #else
        let padding = NSEdgeInsets(top: 84, left: leadingPanelInset + 40, bottom: 48, right: 40)
        #endif
        mapView.setVisibleMapRect(boundingRect, edgePadding: padding, animated: true)
    }

    private func zoomToJourney(_ journey: Journey, on mapView: MKMapView, bottomMargin: CGFloat = 350) {
        guard let sections = journey.sections else { return }
        var allCoordinates: [CLLocationCoordinate2D] = []

        for section in sections {
            if let geojson = section.geojson, let coordinates = geojson.coordinates {
                for coord in coordinates where coord.count >= 2 {
                    let coordinate = CLLocationCoordinate2D(latitude: coord[1], longitude: coord[0])
                    if isValidCoordinate(coordinate) {
                        allCoordinates.append(coordinate)
                    }
                }
            }
            if let from = section.from, let fromCoord = from.coordinate, isValidCoordinate(fromCoord) {
                allCoordinates.append(fromCoord)
            }
            if let to = section.to, let toCoord = to.coordinate, isValidCoordinate(toCoord) {
                allCoordinates.append(toCoord)
            }
        }

        if !allCoordinates.isEmpty {
            let boundingRect = MKMapRect(coordinates: allCoordinates)
            #if canImport(UIKit)
            let padding = routeEdgePadding(for: mapView, bottomMargin: bottomMargin)
            #else
            let padding = NSEdgeInsets(top: 84, left: leadingPanelInset + 40, bottom: 48, right: 40)
            #endif
            mapView.setVisibleMapRect(boundingRect, edgePadding: padding, animated: true)
        }
    }

    private func zoomToSection(_ section: ItinerarySection, on mapView: MKMapView, bottomMargin: CGFloat = 350) {
        var sectionCoordinates: [CLLocationCoordinate2D] = []

        if let geojson = section.geojson, let coordinates = geojson.coordinates {
            for coord in coordinates where coord.count >= 2 {
                let coordinate = CLLocationCoordinate2D(latitude: coord[1], longitude: coord[0])
                if isValidCoordinate(coordinate) {
                    sectionCoordinates.append(coordinate)
                }
            }
        }
        if let from = section.from, let fromCoord = from.coordinate, isValidCoordinate(fromCoord) {
            sectionCoordinates.append(fromCoord)
        }
        if let to = section.to, let toCoord = to.coordinate, isValidCoordinate(toCoord) {
            sectionCoordinates.append(toCoord)
        }

        if !sectionCoordinates.isEmpty {
            let boundingRect = MKMapRect(coordinates: sectionCoordinates)
            #if canImport(UIKit)
            let padding = routeEdgePadding(for: mapView, bottomMargin: bottomMargin)
            #else
            let padding = NSEdgeInsets(top: 84, left: leadingPanelInset + 40, bottom: 48, right: 40)
            #endif
            mapView.setVisibleMapRect(boundingRect, edgePadding: padding, animated: true)
        }
    }

    private func isLineEnabledOrFavorite(_ lineName: String, type: TransportType) -> Bool {
        if MapDataService.shared.activeCityLoaded == .toulon && type == .bus {
            return true
        }
        if MapDataService.shared.isLineTypeEnabled(type) {
            return true
        }
        return FavoritesService.shared.isFavoriteLine(
            lineId: lineName,
            type: type,
            cityId: MapDataService.shared.activeCityLoaded
        )
    }

    private func updateStandardOverlays(_ mapView: MKMapView, data: MapDataService, coordinator: Coordinator) {
        let currentFavorites = FavoritesService.shared.favoriteLinesList
        let currentFavCount = currentFavorites.count

        let showBusPolylines = preferences.showBusPolylinesOnMap
        if coordinator.hasInstalledStandardOverlays
            && coordinator.lastCachedOverlaysCount == data.cachedOverlays.count
            && coordinator.lastOverlaysRevision == data.overlaysRevision
            && coordinator.lastOverlayCategories == data.activeCategories
            && coordinator.lastOverlayFavoritesCount == currentFavCount
            && coordinator.lastOverlayFavorites == currentFavorites
        {
            if coordinator.lastShowBusPolylines != showBusPolylines {
                coordinator.lastShowBusPolylines = showBusPolylines
                coordinator.updateBusOverlays(in: mapView.region, for: mapView)
            }
            return
        }
        coordinator.lastShowBusPolylines = showBusPolylines

        if !data.cachedOverlays.isEmpty {
            let activeOverlays = data.cachedOverlays.filter { overlay in
                isLineEnabledOrFavorite(overlay.lineName, type: overlay.type)
            }
            let toRemove = mapView.overlays.filter { !($0 is StationPlatformPolygon || $0 is StationPlatformPolyline) }
            if !toRemove.isEmpty {
                mapView.removeOverlays(toRemove)
                coordinator.installedBusOverlays.removeAll()
                coordinator.installedBusLineKeys.removeAll()
                coordinator.installedBusSpacingBucket = -1
            }
            mapView.addOverlays(activeOverlays, level: .aboveRoads)
            coordinator.lastCachedOverlaysCount = data.cachedOverlays.count
            coordinator.lastOverlaysRevision = data.overlaysRevision
            coordinator.lastOverlayCategories = data.activeCategories
            coordinator.lastOverlayFavoritesCount = currentFavCount
            coordinator.lastOverlayFavorites = currentFavorites
            coordinator.hasInstalledStandardOverlays = true
            coordinator.updateBusOverlays(in: mapView.region, for: mapView)
            return
        }

        let filteredLines = data.lines.filter { line in
            isLineEnabledOrFavorite(line.name, type: line.type)
        }.sorted { $0.type.priority < $1.type.priority }

        let isParis = (data.activeCityLoaded == .paris)
        var expectedOverlayCount = 0
        for line in filteredLines {
            let isDashedLine = line.isDashed || (isParis && line.type == .metro && ["15", "16", "17", "18"].contains(line.name))
            expectedOverlayCount += line.polylines.count * (isDashedLine ? 1 : 2)
        }
        let currentOverlaysCount = mapView.overlays.compactMap { $0 as? ColoredPolyline }.count
        
        if currentOverlaysCount != expectedOverlayCount {
            mapView.removeOverlays(mapView.overlays)
            coordinator.installedBusOverlays.removeAll()
            coordinator.installedBusLineKeys.removeAll()
            coordinator.installedBusSpacingBucket = -1

            var casingOverlays: [ColoredPolyline] = []
            var fillOverlays: [ColoredPolyline] = []
            for line in filteredLines {
                let isDashedLine = line.isDashed || (isParis && line.type == .metro && ["15", "16", "17", "18"].contains(line.name))
                let lineColor = UIColor(line.color)
                let status = TrafficService.shared.lines.first(where: {
                    $0.lineId == line.name && $0.type == line.type
                })?.status ?? .normal

                for polyline in line.polylines {
                    if !isDashedLine {
                        let casing = ColoredPolyline(
                            points: polyline.points(), count: polyline.pointCount)
                        casing.color = lineColor
                        casing.lineName = line.name
                        casing.type = line.type
                        casing.isDashed = false
                        casing.isCasing = true
                        casing.status = status
                        casingOverlays.append(casing)
                    }

                    let coloredPolyline = ColoredPolyline(
                        points: polyline.points(), count: polyline.pointCount)
                    coloredPolyline.color = lineColor
                    coloredPolyline.lineName = line.name
                    coloredPolyline.type = line.type
                    coloredPolyline.isDashed = isDashedLine
                    coloredPolyline.isCasing = false
                    coloredPolyline.status = status
                    fillOverlays.append(coloredPolyline)
                }
            }

            mapView.addOverlays(casingOverlays + fillOverlays, level: .aboveRoads)
        }

        if !data.lines.isEmpty {
            coordinator.lastCachedOverlaysCount = 0
            coordinator.lastOverlaysRevision = -1
            coordinator.lastOverlayCategories = data.activeCategories
            coordinator.lastOverlayFavoritesCount = currentFavCount
            coordinator.lastOverlayFavorites = currentFavorites
            coordinator.hasInstalledStandardOverlays = true
            coordinator.updateBusOverlays(in: mapView.region, for: mapView)
        }
    }

    // MARK: - Helper Functions for Polyline Offset

    /// Check if two polylines overlap (share similar paths)
    private func polylinesOverlap(_ polyline1: MKPolyline, _ polyline2: MKPolyline) -> Bool {
        let points1 = polyline1.points()
        let points2 = polyline2.points()

        // Sample a few points and check if they're close
        let sampleCount = min(5, polyline1.pointCount, polyline2.pointCount)
        var matchingPoints = 0
        let threshold: CLLocationDistance = 50  // 50 meters threshold

        for i in 0..<sampleCount {
            let idx1 = (i * polyline1.pointCount) / sampleCount
            let idx2 = (i * polyline2.pointCount) / sampleCount

            guard idx1 < polyline1.pointCount, idx2 < polyline2.pointCount else { continue }

            let coord1 = points1[idx1].coordinate
            let coord2 = points2[idx2].coordinate

            let location1 = CLLocation(latitude: coord1.latitude, longitude: coord1.longitude)
            let location2 = CLLocation(latitude: coord2.latitude, longitude: coord2.longitude)

            if location1.distance(from: location2) < threshold {
                matchingPoints += 1
            }
        }

        // If more than 60% of sampled points are close, consider them overlapping
        return Double(matchingPoints) / Double(sampleCount) > 0.6
    }

    /// Offset a polyline by a given distance perpendicular to its path
    private func offsetPolyline(_ polyline: MKPolyline, by distance: CLLocationDistance)
        -> MKPolyline
    {
        let points = polyline.points()
        var offsetCoordinates: [CLLocationCoordinate2D] = []

        for i in 0..<polyline.pointCount {
            let currentPoint = points[i].coordinate

            // Calculate perpendicular direction based on neighboring points
            var bearing: Double = 0

            if i == 0 && polyline.pointCount > 1 {
                // First point: use direction to next point
                bearing = calculateBearing(from: currentPoint, to: points[1].coordinate)
            } else if i == polyline.pointCount - 1 {
                // Last point: use direction from previous point
                bearing = calculateBearing(from: points[i - 1].coordinate, to: currentPoint)
            } else {
                // Middle points: use average of incoming and outgoing directions
                let bearingIn = calculateBearing(from: points[i - 1].coordinate, to: currentPoint)
                let bearingOut = calculateBearing(from: currentPoint, to: points[i + 1].coordinate)
                bearing = (bearingIn + bearingOut) / 2
            }

            // Add 90 degrees to get perpendicular direction
            let perpendicularBearing = bearing + 90

            // Calculate offset coordinate
            let offsetCoord = coordinate(
                from: currentPoint, distance: distance, bearing: perpendicularBearing)
            offsetCoordinates.append(offsetCoord)
        }

        return MKPolyline(coordinates: offsetCoordinates, count: offsetCoordinates.count)
    }

    /// Calculate bearing between two coordinates in degrees
    private func calculateBearing(
        from coord1: CLLocationCoordinate2D, to coord2: CLLocationCoordinate2D
    ) -> Double {
        let lat1 = coord1.latitude * .pi / 180
        let lon1 = coord1.longitude * .pi / 180
        let lat2 = coord2.latitude * .pi / 180
        let lon2 = coord2.longitude * .pi / 180

        let dLon = lon2 - lon1
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        let bearing = atan2(y, x)

        return bearing * 180 / .pi
    }

    /// Calculate a new coordinate from a starting point, given distance and bearing
    private func coordinate(
        from coord: CLLocationCoordinate2D, distance: CLLocationDistance, bearing: Double
    ) -> CLLocationCoordinate2D {
        let earthRadius: Double = 6_371_000  // meters

        let lat1 = coord.latitude * .pi / 180
        let lon1 = coord.longitude * .pi / 180
        let bearingRad = bearing * .pi / 180

        let lat2 = asin(
            sin(lat1) * cos(distance / earthRadius) + cos(lat1) * sin(distance / earthRadius)
                * cos(bearingRad))

        let lon2 =
            lon1
            + atan2(
                sin(bearingRad) * sin(distance / earthRadius) * cos(lat1),
                cos(distance / earthRadius) - sin(lat1) * sin(lat2))

        return CLLocationCoordinate2D(latitude: lat2 * 180 / .pi, longitude: lon2 * 180 / .pi)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject, MKMapViewDelegate {
        var parent: MapViewControllerBridge
        var currentTask: Task<Void, Never>?
        var lastSelectedStationId: String?
        var lastSelectedStationCoordinate: CLLocationCoordinate2D?
        var lastDrawnJourneyId: String?
        var lastFocusedLineId: String?
        var lastZoomedJourneyId: String?
        var lastZoomedSectionId: String?
        var lastSelectionTime: Date?
        var lastActiveCategories: Set<String> = []
        var lastRecenterTrigger = false
        var lastSimulatedTrackingMode: MKUserTrackingMode = .none
        var lastStationsRevision: Int = -1
        var lastColorsRevision: Int = -1
        var lastOverlayCategories: Set<String> = []
        var lastOverlayFavoritesCount: Int = -1
        var lastOverlayFavorites: Set<String> = []
        var lastCachedOverlaysCount: Int = -1
        var lastOverlaysRevision: Int = -1
        var hasInstalledStandardOverlays: Bool = false
        var lastShowBusPolylines: Bool? = nil
        static let busPolylineMaxLatitudeDelta: CLLocationDegrees = 0.014
        var installedBusOverlays: [ColoredPolyline] = []
        var installedBusLineKeys: Set<String> = []
        var installedBusSpacingBucket: Int = -1
        var busOverlayTask: Task<Void, Never>?
        var lastBottomMargin: CGFloat = 0
        var lastLeadingInset: CGFloat = 0
        var isProgrammaticTrackingUpdate: Bool = false
        var wasSimulating: Bool = false
        var lastNavJourneyId: String?
        var navStartUserLocation: CLLocationCoordinate2D?
        var userPannedDuringNavigation: Bool = false
        weak var liveVehicleOverlayView: LiveVehicleOverlayView?
        var lastZoomedLiveVehicleId: String?
        var lastCityCameraTrigger: Int = 0
        var lastPlatformCameraTrigger: Int = 0
        var lastPlatformKey: String = ""
        var installedPlatformOverlays: [MKOverlay] = []
        var installedPlatformAnnotations: [StationPlatformBadgeAnnotation] = []
        var viewportCityTask: Task<Void, Never>?

        init(_ parent: MapViewControllerBridge) {
            self.parent = parent
        }

        // MARK: - MKMapViewDelegate

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is MKUserLocation { return nil }

            if let exitAnno = annotation as? ExitMarkerAnnotation {
                let reuseId = "exitMarker"
                let markerView = mapView.dequeueReusableAnnotationView(withIdentifier: reuseId) as? MKMarkerAnnotationView
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: reuseId)
                markerView.canShowCallout = true
                markerView.displayPriority = .required
                if exitAnno.isJourneyExit {
                    if exitAnno.isEntry {
                        markerView.markerTintColor = .systemGreen
                        #if canImport(UIKit)
                        markerView.glyphImage = UIImage(systemName: "arrow.down.circle.fill")
                        #else
                        markerView.glyphImage = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: nil)
                        #endif
                    } else {
                        markerView.markerTintColor = .systemRed
                        #if canImport(UIKit)
                        markerView.glyphImage = UIImage(systemName: "arrow.up.circle.fill")
                        #else
                        markerView.glyphImage = NSImage(systemSymbolName: "arrow.up.circle.fill", accessibilityDescription: nil)
                        #endif
                    }
                    markerView.glyphText = nil
                } else {
                    // Mode exploration libre hors itinéraire : transit blue élégant
                    markerView.markerTintColor = UIColor(red: 0.10, green: 0.45, blue: 0.88, alpha: 1.0)
                    if let number = exitAnno.exitNumber {
                        markerView.glyphText = "\(number)"
                        markerView.glyphImage = nil
                    } else {
                        markerView.glyphText = nil
                        #if canImport(UIKit)
                        markerView.glyphImage = UIImage(systemName: "figure.walk.departure")
                        #else
                        markerView.glyphImage = NSImage(systemSymbolName: "figure.walk.departure", accessibilityDescription: nil)
                        #endif
                    }
                }
                return markerView
            }

            if annotation is SimulatedUserAnnotation {
                let reuseId = "simulatedUser"
                let markerView = mapView.dequeueReusableAnnotationView(withIdentifier: reuseId) as? MKMarkerAnnotationView
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: reuseId)
                markerView.markerTintColor = .systemBlue
                markerView.glyphImage = UIImage(systemName: "location.fill")
                markerView.titleVisibility = .visible
                markerView.displayPriority = .required
                markerView.zPriority = .max
                return markerView
            }

            if let busAnno = annotation as? BusStopTempAnnotation {
                let reuseId = "busStopTemp"
                let markerView = mapView.dequeueReusableAnnotationView(withIdentifier: reuseId) as? MKMarkerAnnotationView
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: reuseId)
                markerView.markerTintColor = busAnno.lineColor ?? UIColor(red: 0.0, green: 0.545, blue: 0.369, alpha: 1.0)
                markerView.glyphTintColor = .white
                if let line = busAnno.lineName {
                    markerView.glyphText = line
                } else {
                    markerView.glyphImage = UIImage(systemName: "bus.fill")
                }
                markerView.canShowCallout = true
                markerView.titleVisibility = .visible
                markerView.displayPriority = .defaultLow
                markerView.zPriority = MKAnnotationViewZPriority(rawValue: 100)
                return markerView
            }

            if let arrowAnno = annotation as? LineDirectionArrowAnnotation {
                let reuseId = "lineDirectionArrow"
                let arrowView = (mapView.dequeueReusableAnnotationView(withIdentifier: reuseId) as? LineDirectionArrowAnnotationView)
                    ?? LineDirectionArrowAnnotationView(annotation: arrowAnno, reuseIdentifier: reuseId)
                arrowView.configure(with: arrowAnno, mapHeading: mapView.camera.heading)
                return arrowView
            }

            if let platformAnno = annotation as? StationPlatformBadgeAnnotation {
                #if canImport(UIKit)
                let reuseId = "stationPlatformBadge"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: reuseId) as? StationPlatformBadgeAnnotationView)
                    ?? StationPlatformBadgeAnnotationView(annotation: platformAnno, reuseIdentifier: reuseId)
                view.configure(with: platformAnno)
                return view
                #else
                let reuseId = "stationPlatformBadgeMac"
                let marker = (mapView.dequeueReusableAnnotationView(withIdentifier: reuseId) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: platformAnno, reuseIdentifier: reuseId)
                marker.glyphText = platformAnno.labelText
                marker.markerTintColor = platformAnno.isHighlighted ? .systemBlue : .systemGray
                return marker
                #endif
            }

            if annotation is StationAnnotation {
                let view = mapView.dequeueReusableAnnotationView(
                    withIdentifier: MKMapViewDefaultAnnotationViewReuseIdentifier, for: annotation)

                // Clustering configuration: disabled as requested
                view.clusteringIdentifier = nil
                view.canShowCallout = false  // We handle selection manually

                return view
            } else if let cluster = annotation as? MKClusterAnnotation {
                // Custom cluster view
                let view =
                    mapView.dequeueReusableAnnotationView(
                        withIdentifier: MKMapViewDefaultClusterAnnotationViewReuseIdentifier,
                        for: annotation) as? MKMarkerAnnotationView
                    ?? MKMarkerAnnotationView(
                        annotation: annotation,
                        reuseIdentifier: MKMapViewDefaultClusterAnnotationViewReuseIdentifier)
                
                view.markerTintColor = .white
                view.glyphTintColor = .systemBlue
                view.glyphText = "\(cluster.memberAnnotations.count)"
                view.displayPriority = .defaultHigh
                
                // Add a soft shadow to match our markers
                #if canImport(UIKit)
                view.layer.shadowColor = UIColor.black.cgColor
                view.layer.shadowOpacity = 0.2
                view.layer.shadowOffset = CGSize(width: 0, height: 2)
                view.layer.shadowRadius = 4
                #else
                view.wantsLayer = true
                view.layer?.shadowColor = NSColor.black.cgColor
                view.layer?.shadowOpacity = 0.2
                view.layer?.shadowOffset = CGSize(width: 0, height: -2)
                view.layer?.shadowRadius = 4
                #endif
                
                return view
            }

            return nil
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let platformPoly = overlay as? StationPlatformPolygon {
                let renderer = MKPolygonRenderer(polygon: platformPoly)
                if platformPoly.isHighlighted {
                    renderer.fillColor = UIColor.systemBlue.withAlphaComponent(0.45)
                    renderer.strokeColor = UIColor.systemBlue
                    renderer.lineWidth = 3.0
                } else {
                    renderer.fillColor = UIColor.systemTeal.withAlphaComponent(0.18)
                    renderer.strokeColor = UIColor.systemTeal.withAlphaComponent(0.55)
                    renderer.lineWidth = 1.2
                }
                return renderer
            }

            if let platformLine = overlay as? StationPlatformPolyline {
                let renderer = MKPolylineRenderer(polyline: platformLine)
                if platformLine.isHighlighted {
                    renderer.strokeColor = UIColor.systemBlue
                    renderer.lineWidth = 6.0
                } else {
                    renderer.strokeColor = UIColor.systemTeal.withAlphaComponent(0.55)
                    renderer.lineWidth = 2.5
                }
                renderer.lineCap = .round
                return renderer
            }

            if let coloredPolyline = overlay as? ColoredPolyline {
                let renderer = BorderedPolylineRenderer(polyline: coloredPolyline)
                renderer.lineJoin = .round
                renderer.lineCap = .round
                renderer.alpha = 1.0

                let isParisActive = (MapDataService.shared.currentActiveCityCode == .paris)
                if coloredPolyline.type == .bus && isParisActive {
                    if coloredPolyline.isCasing {
                        renderer.strokeColor = UIColor.black.withAlphaComponent(0.12)
                        renderer.lineWidth = 2.4
                    } else {
                        renderer.strokeColor = coloredPolyline.color.withAlphaComponent(0.92)
                        renderer.lineWidth = 2.0
                    }
                } else if coloredPolyline.isCasing {
                    let widths = Self.railLineWidths(for: mapView.region.span.latitudeDelta)
                    coloredPolyline.stripeBaseWidthPts = widths.fill
                    renderer.strokeColor = UIColor.black.withAlphaComponent(0.22)
                    renderer.lineWidth = widths.casing
                } else {
                    let widths = Self.railLineWidths(for: mapView.region.span.latitudeDelta)
                    coloredPolyline.stripeBaseWidthPts = widths.fill
                    renderer.strokeColor = coloredPolyline.color
                    if coloredPolyline.isDashed || (isParisActive && coloredPolyline.type == .metro && ["15", "16", "17", "18"].contains(coloredPolyline.lineName)) {
                        renderer.lineDashPattern = [8, 6] as [NSNumber]
                        renderer.lineWidth = widths.dashed
                    } else {
                        renderer.lineWidth = widths.fill
                    }
                }

                return renderer
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            if let stationAnnotation = view.annotation as? StationAnnotation {
                if !stationAnnotation.isSelected {
                    stationAnnotation.isSelected = true
                    (view as? StationSwiftUIAnnotationView)?.refreshAppearance()
                }
                
                self.lastSelectionTime = Date()
                let prioritized = stationAnnotation.stationWithPrioritizedLine()
                if parent.focusedLinePreview != nil {
                    DispatchQueue.main.async {
                        NavigationCoordinator.shared.focusedLinePreview = nil
                    }
                }
                if parent.selectedStation?.id != prioritized.id || parent.selectedStation?.prioritizedLine?.id != prioritized.prioritizedLine?.id {
                    if parent.userTrackingMode != .none {
                        parent.userTrackingMode = .none
                    }
                    parent.selectedStation = prioritized
                }
            }
        }
        
        func mapView(_ mapView: MKMapView, didDeselect view: MKAnnotationView) {
            if let stationAnnotation = view.annotation as? StationAnnotation {
                // Ne pas réinitialiser selectedStation si la désélection provient d'un effacement des annotations pour tracer un itinéraire ou une ligne
                if parent.journey != nil || parent.focusedLinePreview != nil {
                    return
                }

                if parent.selectedStation != nil, let lastTime = lastSelectionTime, Date().timeIntervalSince(lastTime) < 0.8 {
                    if stationAnnotation.isUnifiedHub {
                        return
                    }
                    mapView.selectAnnotation(stationAnnotation, animated: false)
                    return
                }
                
                if stationAnnotation.isSelected {
                    stationAnnotation.isSelected = false
                    (view as? StationSwiftUIAnnotationView)?.refreshAppearance()
                }
                
                if parent.selectedStation?.id == stationAnnotation.station.id && mapView.selectedAnnotations.isEmpty {
                    // Defer state modification to avoid "Modifying state during view update"
                    DispatchQueue.main.async {
                        self.parent.selectedStation = nil
                    }
                }

                if stationAnnotation.isUnifiedHub && StationMapZoomLevel.from(latitudeDelta: mapView.region.span.latitudeDelta) != .minimal {
                    mapView.removeAnnotation(stationAnnotation)
                }
            }
        }

        private func isHeadingRotated(_ heading: CLLocationDirection) -> Bool {
            let normalized = heading.truncatingRemainder(dividingBy: 360)
            let positive = normalized < 0 ? normalized + 360 : normalized
            return positive > 1.5 && positive < 358.5
        }

        func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
            guard parent.useMainMap else { return }
            liveVehicleOverlayView?.reprojectDuringCameraMove()
            let heading = mapView.camera.heading
            let currentHeading = NavigationCoordinator.shared.mapHeading
            let wasRotated = isHeadingRotated(currentHeading)
            let isNowRotated = isHeadingRotated(heading)
            if (wasRotated != isNowRotated) || (isNowRotated && abs(heading - currentHeading) > 2.0) {
                DispatchQueue.main.async {
                    NavigationCoordinator.shared.mapHeading = heading
                }
            }
            if parent.focusedLinePreview?.showDirectionArrows == true {
                for annotation in mapView.annotations {
                    if let arrowAnno = annotation as? LineDirectionArrowAnnotation,
                       let arrowView = mapView.view(for: arrowAnno) as? LineDirectionArrowAnnotationView {
                        arrowView.updateRotation(bearingDegrees: arrowAnno.bearingDegrees, mapHeading: heading)
                    }
                }
            }
        }

        private static func railLineWidths(for latitudeDelta: CLLocationDegrees) -> (fill: CGFloat, dashed: CGFloat, casing: CGFloat) {
            if latitudeDelta >= 0.12 {
                return (fill: 1.0, dashed: 0.9, casing: 1.4)
            } else if latitudeDelta >= 0.05 {
                return (fill: 1.4, dashed: 1.2, casing: 1.9)
            } else if latitudeDelta >= 0.02 {
                return (fill: 1.8, dashed: 1.5, casing: 2.4)
            } else if latitudeDelta >= 0.008 {
                return (fill: 2.2, dashed: 1.8, casing: 3.0)
            } else {
                return (fill: 2.6, dashed: 2.2, casing: 3.6)
            }
        }

        private func updateRailOverlayWidths(on mapView: MKMapView) {
            let widths = Self.railLineWidths(for: mapView.region.span.latitudeDelta)
            let isParisActive = (MapDataService.shared.currentActiveCityCode == .paris)
            for overlay in mapView.overlays {
                guard let colored = overlay as? ColoredPolyline,
                      (!isParisActive || colored.type != .bus),
                      let renderer = mapView.renderer(for: overlay) as? MKPolylineRenderer else { continue }
                let targetWidth: CGFloat
                if colored.isCasing {
                    targetWidth = widths.casing
                } else if colored.isDashed || (isParisActive && colored.type == .metro && ["15", "16", "17", "18"].contains(colored.lineName)) {
                    targetWidth = widths.dashed
                } else {
                    targetWidth = widths.fill
                }
                let widthChanged = abs(renderer.lineWidth - targetWidth) > 0.05
                let baseChanged = abs(colored.stripeBaseWidthPts - widths.fill) > 0.05
                if widthChanged || baseChanged {
                    colored.stripeBaseWidthPts = widths.fill
                    renderer.lineWidth = targetWidth
                    if !colored.laneOffsets.isEmpty {
                        renderer.setNeedsDisplay()
                    }
                }
            }
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            updateRailOverlayWidths(on: mapView)
            if parent.useMainMap {
                let heading = mapView.camera.heading
                let currentHeading = NavigationCoordinator.shared.mapHeading
                let wasRotated = isHeadingRotated(currentHeading)
                let isNowRotated = isHeadingRotated(heading)
                if (wasRotated != isNowRotated) || (isNowRotated && abs(heading - currentHeading) > 0.5) {
                    DispatchQueue.main.async {
                        NavigationCoordinator.shared.mapHeading = heading
                    }
                }

                if parent.showAnnotations {
                    let region = mapView.region
                    viewportCityTask?.cancel()
                    viewportCityTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(220))
                        guard !Task.isCancelled else { return }
                        CityManager.shared.handleMapViewportChange(center: region.center, span: region.span)
                    }
                }
            }
            updateAnnotations(in: mapView.region, for: mapView)
            updateBusOverlays(in: mapView.region, for: mapView)
        }



        
        func mapView(_ mapView: MKMapView, didChange mode: MKUserTrackingMode, animated: Bool) {
            guard !isProgrammaticTrackingUpdate && !parent.locationManager.isSimulating else { return }
            DispatchQueue.main.async {
                self.parent.userTrackingMode = mode
            }
        }

        // MARK: - Data Loading Logic

        nonisolated private static func normalizeLineKey(_ name: String, type: TransportType) -> String {
            let upper = name.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if type == .metro {
                if upper == "3B" { return "3BIS" }
                if upper == "7B" { return "7BIS" }
            }
            if type == .tram && upper.hasPrefix("T") && upper.count > 1 {
                return String(upper.dropFirst())
            }
            return upper
        }

        nonisolated private static func approxMetersDistance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
            let latMid = (a.latitude + b.latitude) * 0.5 * .pi / 180.0
            let dx = (b.longitude - a.longitude) * cos(latMid) * 111_319.5
            let dy = (b.latitude - a.latitude) * 111_319.5
            return hypot(dx, dy)
        }

        nonisolated private static func activeNonBusLines(
            for station: MapStation,
            activeCategories: Set<String>,
            favoriteStationIds: Set<String>
        ) -> [StationLine] {
            let isFav = favoriteStationIds.contains(station.id)
            let includeRegionalStructuringBus = (station.cityId != .paris)
            let isBusPrimaryCity = (station.cityId == .toulon)
            var seenIds = Set<String>()
            return station.lines.filter { line in
                if line.type == .bus && !includeRegionalStructuringBus {
                    return false
                }
                guard seenIds.insert(line.id).inserted else { return false }
                if isFav || (isBusPrimaryCity && line.type == .bus) { return true }
                switch line.type {
                case .metro: return activeCategories.contains("Métro")
                case .rer, .transilien, .train: return activeCategories.contains("RER / Train")
                case .tram: return activeCategories.contains("Tram")
                case .bus: return activeCategories.contains("Bus")
                case .cable: return true
                }
            }.sorted { a, b in
                if a.type.priority != b.type.priority { return a.type.priority > b.type.priority }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }

        nonisolated static func snappedLineCoordinate(
            for station: MapStation,
            line: StationLine
        ) -> CLLocationCoordinate2D {
            let normLine = normalizeLineKey(line.name, type: line.type)
            let matchingPlatforms = station.platforms.filter { plat in
                plat.type == line.type && normalizeLineKey(plat.lineName, type: plat.type) == normLine
            }
            guard !matchingPlatforms.isEmpty else { return station.coordinate }
            let avgLat = matchingPlatforms.reduce(0.0) { $0 + $1.coordinate.latitude } / Double(matchingPlatforms.count)
            let avgLon = matchingPlatforms.reduce(0.0) { $0 + $1.coordinate.longitude } / Double(matchingPlatforms.count)
            return CLLocationCoordinate2D(latitude: avgLat, longitude: avgLon)
        }

        nonisolated private static func anchorCoordinateOnPolyline(
            for entries: [(line: StationLine, coord: CLLocationCoordinate2D)]
        ) -> CLLocationCoordinate2D {
            let avgLat = entries.reduce(0.0) { $0 + $1.coord.latitude } / Double(entries.count)
            let avgLon = entries.reduce(0.0) { $0 + $1.coord.longitude } / Double(entries.count)
            let centroid = CLLocationCoordinate2D(latitude: avgLat, longitude: avgLon)

            let excludedShuttleNames: Set<String> = ["ORLYVAL", "CDGVAL", "FUNI"]
            let railEntries = entries.filter {
                ($0.line.type == .metro || $0.line.type == .rer)
                    && !excludedShuttleNames.contains($0.line.name.uppercased())
            }
            let pool = railEntries.isEmpty ? entries : railEntries
            return pool.min { approxMetersDistance($0.coord, centroid) < approxMetersDistance($1.coord, centroid) }?.coord ?? entries[0].coord
        }

        nonisolated private static func unifiedCoordinate(
            for station: MapStation,
            activeLines: [StationLine]
        ) -> CLLocationCoordinate2D {
            var lineEntries: [(line: StationLine, coord: CLLocationCoordinate2D)] = []
            lineEntries.reserveCapacity(activeLines.count)

            for line in activeLines {
                let normLine = normalizeLineKey(line.name, type: line.type)
                let matchingPlatforms = station.platforms.filter { plat in
                    plat.type == line.type && normalizeLineKey(plat.lineName, type: plat.type) == normLine
                }
                for plat in matchingPlatforms {
                    lineEntries.append((line: line, coord: plat.coordinate))
                }
            }

            guard !lineEntries.isEmpty else { return station.coordinate }
            return anchorCoordinateOnPolyline(for: lineEntries)
        }

        nonisolated private static func buildUnifiedMegaPoleStation(
            rule: MegaPoleRule,
            constituents: [MapStation]
        ) -> MapStation {
            let primary = constituents.max { a, b in
                let aRail = a.lines.filter { $0.type != .bus }.count
                let bRail = b.lines.filter { $0.type != .bus }.count
                if aRail != bRail { return aRail < bRail }
                return a.mainType.priority < b.mainType.priority
            } ?? constituents[0]

            var linesById: [String: StationLine] = [:]
            var platformsById: [String: StopPoint] = [:]
            var latSum = 0.0
            var lonSum = 0.0

            for st in constituents {
                latSum += st.coordinate.latitude
                lonSum += st.coordinate.longitude
                for line in st.lines {
                    linesById[line.id] = line
                }
                for platform in st.platforms {
                    platformsById[platform.id] = platform
                }
            }

            let sortedLines = linesById.values.sorted { a, b in
                StationLine.isOrderedBeforeForDisplay(a, b)
            }
            let mergedPlatforms = Array(platformsById.values)
            let count = Double(max(1, constituents.count))
            let mergedCoord = CLLocationCoordinate2D(latitude: latSum / count, longitude: lonSum / count)
            let derivedMainType = sortedLines.max { $0.type.priority < $1.type.priority }?.type ?? primary.mainType

            return MapStation(
                id: primary.id,
                name: rule.displayName,
                coordinate: mergedCoord,
                platforms: mergedPlatforms,
                isHub: true,
                mainType: derivedMainType,
                lines: sortedLines,
                city: primary.city
            )
        }

        nonisolated static func stationOverviewCameraTarget(
            for station: MapStation,
            activeCategories: Set<String>,
            favoriteStationIds: Set<String>
        ) -> (center: CLLocationCoordinate2D, distance: CLLocationDistance) {
            let activeLines = activeNonBusLines(
                for: station,
                activeCategories: activeCategories,
                favoriteStationIds: favoriteStationIds
            )
            var coords: [CLLocationCoordinate2D] = activeLines.map {
                snappedLineCoordinate(for: station, line: $0)
            }
            if coords.isEmpty {
                coords = [station.coordinate]
            }

            let minLat = coords.map(\.latitude).min() ?? station.coordinate.latitude
            let maxLat = coords.map(\.latitude).max() ?? station.coordinate.latitude
            let minLon = coords.map(\.longitude).min() ?? station.coordinate.longitude
            let maxLon = coords.map(\.longitude).max() ?? station.coordinate.longitude

            let center = CLLocationCoordinate2D(
                latitude: (minLat + maxLat) / 2.0,
                longitude: (minLon + maxLon) / 2.0
            )
            let sw = CLLocation(latitude: minLat, longitude: minLon)
            let ne = CLLocation(latitude: maxLat, longitude: maxLon)
            let spanMeters = sw.distance(from: ne)
            let distance = min(2400.0, max(650.0, spanMeters * 2.8))
            return (center, distance)
        }

        nonisolated static func buildAnnotations(
            for stations: [MapStation],
            zoomLevel: StationMapZoomLevel,
            activeCategories: Set<String>,
            favoriteStationIds: Set<String>,
            forceIndividualPlatforms: Bool = false
        ) -> [StationAnnotation] {
            var result: [StationAnnotation] = []
            result.reserveCapacity(stations.count)

            if zoomLevel == .minimal && !forceIndividualPlatforms {
                var megaPoleBuckets: [String: (rule: MegaPoleRule, stations: [MapStation])] = [:]
                var orderedPoleKeys: [String] = []
                var remainingStations: [MapStation] = []
                remainingStations.reserveCapacity(stations.count)

                for station in stations {
                    if let rule = MapDataService.matchingMegaPoleRule(for: station) {
                        if var bucket = megaPoleBuckets[rule.key] {
                            bucket.stations.append(station)
                            megaPoleBuckets[rule.key] = bucket
                        } else {
                            megaPoleBuckets[rule.key] = (rule: rule, stations: [station])
                            orderedPoleKeys.append(rule.key)
                        }
                    } else {
                        remainingStations.append(station)
                    }
                }

                for key in orderedPoleKeys {
                    guard let bucket = megaPoleBuckets[key], !bucket.stations.isEmpty else { continue }
                    let mergedStation = bucket.stations.count > 1
                        ? buildUnifiedMegaPoleStation(rule: bucket.rule, constituents: bucket.stations)
                        : bucket.stations[0]
                    let activeLines = activeNonBusLines(
                        for: mergedStation,
                        activeCategories: activeCategories,
                        favoriteStationIds: favoriteStationIds
                    )
                    guard !activeLines.isEmpty else { continue }

                    let coord = unifiedCoordinate(for: mergedStation, activeLines: activeLines)
                    result.append(
                        StationAnnotation(
                            station: mergedStation,
                            coordinate: coord,
                            focusedLine: nil,
                            showStationName: false,
                            zoomLevel: zoomLevel,
                            isUnifiedHub: true,
                            isMajorHub: true,
                            annotationIdOverride: "unified__megapole_\(bucket.rule.key)"
                        )
                    )
                }

                for station in remainingStations {
                    let activeLines = activeNonBusLines(
                        for: station,
                        activeCategories: activeCategories,
                        favoriteStationIds: favoriteStationIds
                    )
                    if activeLines.count >= 2 || (station.isHub && !activeLines.isEmpty) {
                        let linePoints = activeLines.map { (line: $0, coord: snappedLineCoordinate(for: station, line: $0)) }
                        var clusters: [[(line: StationLine, coord: CLLocationCoordinate2D)]] = []
                        for item in linePoints {
                            if let matchIdx = clusters.firstIndex(where: { cluster in
                                approxMetersDistance(cluster[0].coord, item.coord) <= 75.0
                            }) {
                                clusters[matchIdx].append(item)
                            } else {
                                clusters.append([item])
                            }
                        }

                        for (clusterIdx, cluster) in clusters.enumerated() {
                            if cluster.count == 1 {
                                let entry = cluster[0]
                                result.append(
                                    StationAnnotation(
                                        station: station,
                                        coordinate: entry.coord,
                                        focusedLine: entry.line,
                                        showStationName: false,
                                        zoomLevel: zoomLevel,
                                        isUnifiedHub: false,
                                        isMajorHub: false,
                                        annotationIdOverride: "minimal__\(station.id)__\(entry.line.type.rawValue)_\(entry.line.name)"
                                    )
                                )
                            } else {
                                let coord = anchorCoordinateOnPolyline(for: cluster)
                                result.append(
                                    StationAnnotation(
                                        station: station,
                                        coordinate: coord,
                                        focusedLine: nil,
                                        showStationName: false,
                                        zoomLevel: zoomLevel,
                                        isUnifiedHub: true,
                                        isMajorHub: activeLines.count >= 4,
                                        annotationIdOverride: "unified__\(station.id)__\(clusterIdx)"
                                    )
                                )
                            }
                        }
                    } else if let singleLine = activeLines.first {
                        let coord = snappedLineCoordinate(for: station, line: singleLine)
                        result.append(
                            StationAnnotation(
                                station: station,
                                coordinate: coord,
                                focusedLine: singleLine,
                                showStationName: false,
                                zoomLevel: zoomLevel,
                                isUnifiedHub: false,
                                isMajorHub: false
                            )
                        )
                    } else {
                        result.append(
                            StationAnnotation(
                                station: station,
                                coordinate: station.coordinate,
                                focusedLine: nil,
                                showStationName: false,
                                zoomLevel: zoomLevel
                            )
                        )
                    }
                }

                return result
            }

            for station in stations {
                let activeLines = activeNonBusLines(
                    for: station,
                    activeCategories: activeCategories,
                    favoriteStationIds: favoriteStationIds
                )

                if activeLines.isEmpty {
                    result.append(
                        StationAnnotation(
                            station: station,
                            coordinate: station.coordinate,
                            focusedLine: nil,
                            showStationName: true,
                            zoomLevel: zoomLevel
                        )
                    )
                    continue
                }

                let railLines = activeLines.filter { $0.type != .bus }
                let busLines = activeLines.filter { $0.type == .bus }
                var namedCoords: [CLLocationCoordinate2D] = []

                // 1. Lignes ferrées : un marqueur par quai/ligne ferrée (jamais décalé hors de sa polyline)
                for line in railLines {
                    let coord = snappedLineCoordinate(for: station, line: line)
                    let hasCloseNamedMarker = namedCoords.contains {
                        approxMetersDistance($0, coord) < 55.0
                    }
                    let shouldShowName = namedCoords.isEmpty || !hasCloseNamedMarker
                    if shouldShowName {
                        namedCoords.append(coord)
                    }

                    result.append(
                        StationAnnotation(
                            station: station,
                            coordinate: coord,
                            focusedLine: line,
                            showStationName: shouldShowName,
                            zoomLevel: zoomLevel
                        )
                    )
                }

                // 2. Arrêts de bus : regrouper en un seul marqueur unifié quand les quais du même arrêt
                //    sont proches (<= 140 m) pour éviter 20+ points empilés (ex. Liberté, Strasbourg).
                if !busLines.isEmpty {
                    let busPoints = busLines.map { (line: $0, coord: snappedLineCoordinate(for: station, line: $0)) }
                    var busClusters: [[(line: StationLine, coord: CLLocationCoordinate2D)]] = []
                    for item in busPoints {
                        if let idx = busClusters.firstIndex(where: { cluster in
                            approxMetersDistance(cluster[0].coord, item.coord) <= 140.0
                        }) {
                            busClusters[idx].append(item)
                        } else {
                            busClusters.append([item])
                        }
                    }

                    for (clusterIdx, cluster) in busClusters.enumerated() {
                        let avgLat = cluster.reduce(0.0) { $0 + $1.coord.latitude } / Double(cluster.count)
                        let avgLon = cluster.reduce(0.0) { $0 + $1.coord.longitude } / Double(cluster.count)
                        let centerCoord = CLLocationCoordinate2D(latitude: avgLat, longitude: avgLon)
                        let hasCloseNamedMarker = namedCoords.contains {
                            approxMetersDistance($0, centerCoord) < 85.0
                        }
                        let shouldShowName = namedCoords.isEmpty || !hasCloseNamedMarker
                        if shouldShowName {
                            namedCoords.append(centerCoord)
                        }

                        if cluster.count == 1 && railLines.isEmpty {
                            result.append(
                                StationAnnotation(
                                    station: station,
                                    coordinate: centerCoord,
                                    focusedLine: cluster[0].line,
                                    showStationName: shouldShowName,
                                    zoomLevel: zoomLevel
                                )
                            )
                        } else {
                            result.append(
                                StationAnnotation(
                                    station: station,
                                    coordinate: centerCoord,
                                    focusedLine: nil,
                                    showStationName: shouldShowName,
                                    zoomLevel: zoomLevel,
                                    isUnifiedHub: true,
                                    isMajorHub: cluster.count >= 4,
                                    annotationIdOverride: "unified_bus__\(station.id)__\(clusterIdx)"
                                )
                            )
                        }
                    }
                }
            }

            return result
        }

        func syncExplorationExits(for selectedStation: MapStation?, on mapView: MKMapView) {
            let targetExits = (parent.journey == nil && selectedStation != nil)
                ? StationExitsService.shared.exits(for: selectedStation!)
                : []

            let currentExitAnnotations = mapView.annotations.compactMap {
                $0 as? ExitMarkerAnnotation
            }.filter { !$0.isJourneyExit }

            let currentExitIDs = Set(currentExitAnnotations.compactMap { $0.exitId })
            let targetExitIDs = Set(targetExits.map { $0.exit_id })

            let exitsToRemove = currentExitAnnotations.filter { anno in
                guard let id = anno.exitId else { return true }
                return !targetExitIDs.contains(id)
            }
            if !exitsToRemove.isEmpty {
                mapView.removeAnnotations(exitsToRemove)
            }

            let newExits = targetExits.filter { !currentExitIDs.contains($0.exit_id) }
            if !newExits.isEmpty {
                let newExitAnnotations = newExits.compactMap { exit -> ExitMarkerAnnotation? in
                    guard let coords = exit.coordinates else { return nil }
                    let title: String
                    if let num = exit.exit_number, let name = exit.exit_name, !name.isEmpty {
                        title = "Sortie \(num) : \(name)"
                    } else if let num = exit.exit_number {
                        title = "Sortie \(num)"
                    } else if let name = exit.exit_name, !name.isEmpty {
                        title = "Sortie : \(name)"
                    } else {
                        title = exit.is_entry ? "Accès station" : "Sortie"
                    }

                    let subtitle = exit.stations?.first?.name ?? "Métro / RER"

                    return ExitMarkerAnnotation(
                        coordinate: CLLocationCoordinate2D(latitude: coords.lat, longitude: coords.lon),
                        title: title,
                        subtitle: subtitle,
                        isEntry: exit.is_entry && !exit.is_exit,
                        exitId: exit.exit_id,
                        exitNumber: exit.exit_number,
                        exitName: exit.exit_name,
                        isJourneyExit: false
                    )
                }
                mapView.addAnnotations(newExitAnnotations)
            }
        }

        func updateAnnotations(in region: MKCoordinateRegion, for mapView: MKMapView) {
            currentTask?.cancel()

            if self.parent.journey != nil || self.parent.focusedLinePreview != nil {
                return
            }

            let stationData = self.parent.data
            let activeCategories = stationData.activeCategories
            let favoriteStationIds = FavoritesService.shared.favoriteStationIds
            let isolatedStation = self.parent.selectedStation

            currentTask = Task.detached(priority: .userInitiated) { [weak self] in
                guard let self = self else { return }
                let token = FlowPerformanceProfiler.beginInterval("UpdateMapAnnotations")
                var detail = "cancelled"
                defer { FlowPerformanceProfiler.endInterval(token, detail: detail) }

                let newZoomLevel: StationMapZoomLevel
                let targetAnnotations: [StationAnnotation]
                if let isolatedStation {
                    newZoomLevel = .detailed
                    targetAnnotations = Self.buildAnnotations(
                        for: [isolatedStation],
                        zoomLevel: .detailed,
                        activeCategories: activeCategories,
                        favoriteStationIds: favoriteStationIds,
                        forceIndividualPlatforms: true
                    )
                    detail = "isolated=\(isolatedStation.name),targets=\(targetAnnotations.count)"
                } else {
                    let visibleStations = await stationData.fetchStations(in: region)
                    if Task.isCancelled { return }
                    newZoomLevel = StationMapZoomLevel.from(latitudeDelta: region.span.latitudeDelta)
                    targetAnnotations = Self.buildAnnotations(
                        for: visibleStations,
                        zoomLevel: newZoomLevel,
                        activeCategories: activeCategories,
                        favoriteStationIds: favoriteStationIds
                    )
                    detail = "stations=\(visibleStations.count),targets=\(targetAnnotations.count),zoom=\(newZoomLevel.rawValue)"
                }
                if Task.isCancelled { return }
                let targetIDs = Set(targetAnnotations.map { $0.annotationId })

                await MainActor.run {
                    // 1. Mise à jour des annotations de stations (une annotation par quai ferré)
                    let currentAnnotations = mapView.annotations.compactMap {
                        $0 as? StationAnnotation
                    }
                    let targetById = Dictionary(targetAnnotations.map { ($0.annotationId, $0) }, uniquingKeysWith: { first, _ in first })
                    let selectedAnnotationIDs = Set(
                        mapView.selectedAnnotations.compactMap { ($0 as? StationAnnotation)?.annotationId }
                    )

                    let movedExistingIDs: Set<String> = Set(currentAnnotations.compactMap { existing in
                        guard let target = targetById[existing.annotationId] else { return nil }
                        return Self.approxMetersDistance(existing.coordinate, target.coordinate) > 1.0 ? existing.annotationId : nil
                    })

                    let retainedIDs = Set(currentAnnotations.map(\.annotationId))
                        .intersection(targetIDs)
                        .subtracting(movedExistingIDs)

                    let annotationsToAdd = targetAnnotations.filter { !retainedIDs.contains($0.annotationId) }
                    let annotationsToRemove = currentAnnotations.filter {
                        if isolatedStation != nil {
                            return !retainedIDs.contains($0.annotationId)
                        }
                        if movedExistingIDs.contains($0.annotationId) {
                            return true
                        }
                        return !targetIDs.contains($0.annotationId) && !selectedAnnotationIDs.contains($0.annotationId)
                    }

                    if !annotationsToRemove.isEmpty {
                        mapView.removeAnnotations(annotationsToRemove)
                    }

                    // Mettre à jour le niveau de zoom des annotations conservées si le seuil a changé
                    for existingAnnotation in currentAnnotations where retainedIDs.contains(existingAnnotation.annotationId) {
                        if existingAnnotation.zoomLevel != newZoomLevel {
                            existingAnnotation.zoomLevel = newZoomLevel
                            if let view = mapView.view(for: existingAnnotation) as? StationSwiftUIAnnotationView {
                                view.refreshZoomLevel()
                            }
                        }
                    }

                    if !annotationsToAdd.isEmpty {
                        mapView.addAnnotations(annotationsToAdd)
                    }

                    if let selected = self.parent.selectedStation, mapView.selectedAnnotations.isEmpty {
                        let stationAnnotations = mapView.annotations.compactMap { $0 as? StationAnnotation }
                        let matching = stationAnnotations.first {
                            $0.station.id == selected.id && $0.focusedLine?.id == selected.prioritizedLine?.id
                        } ?? stationAnnotations.first {
                            $0.station.id == selected.id
                        }
                        if let matching {
                            mapView.selectAnnotation(matching, animated: true)
                        }
                    }
                    
                    // 2. Mise à jour des annotations de sorties uniquement pour la station sélectionnée
                    if self.parent.journey == nil {
                        self.syncExplorationExits(for: self.parent.selectedStation, on: mapView)
                    }
                    self.updateBusOverlays(in: mapView.region, for: mapView)
                }
            }
        }

        func updateBusOverlays(in region: MKCoordinateRegion, for mapView: MKMapView) {
            let shouldShowBusPolylines = parent.useMainMap
                && parent.showAnnotations
                && parent.data.activeCityLoaded == .paris
                && parent.journey == nil
                && parent.focusedLinePreview == nil
                && parent.preferences.showBusPolylinesOnMap
                && MapDataService.shared.activeCategories.contains("Bus")
                && region.span.latitudeDelta <= Self.busPolylineMaxLatitudeDelta

            guard shouldShowBusPolylines else {
                busOverlayTask?.cancel()
                busOverlayTask = nil
                if !installedBusOverlays.isEmpty {
                    mapView.removeOverlays(installedBusOverlays)
                    installedBusOverlays.removeAll()
                    installedBusLineKeys.removeAll()
                    installedBusSpacingBucket = -1
                }
                return
            }

            let metersPerPoint = (region.span.latitudeDelta * 111_319.5) / max(1.0, Double(mapView.bounds.height))
            let ribbonSpacingMeters = max(0.30, metersPerPoint * 2.05)
            let spacingBucket = Int((log2(max(0.1, ribbonSpacingMeters)) * 4.0).rounded())

            let minLat = region.center.latitude - region.span.latitudeDelta * 0.55
            let maxLat = region.center.latitude + region.span.latitudeDelta * 0.55
            let minLon = region.center.longitude - region.span.longitudeDelta * 0.55
            let maxLon = region.center.longitude + region.span.longitudeDelta * 0.55

            var scoresByLine: [String: (name: String, score: Double)] = [:]
            for annotation in mapView.annotations {
                guard let stationAnnotation = annotation as? StationAnnotation else { continue }
                let coord = stationAnnotation.coordinate
                guard coord.latitude >= minLat, coord.latitude <= maxLat,
                      coord.longitude >= minLon, coord.longitude <= maxLon else { continue }

                let distSq = pow((coord.latitude - region.center.latitude) * 111.0, 2)
                    + pow((coord.longitude - region.center.longitude) * 73.0, 2)
                let proximityBoost = 1.0 / (1.0 + distSq * 4.0)

                for line in stationAnnotation.station.lines where line.type == .bus {
                    let trimmed = line.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let key = trimmed.uppercased()
                    guard !key.isEmpty else { continue }
                    if let existing = scoresByLine[key] {
                        scoresByLine[key] = (existing.name, existing.score + 1.0 + proximityBoost)
                    } else {
                        scoresByLine[key] = (trimmed, 1.0 + proximityBoost)
                    }
                }
            }

            let topLineNames = scoresByLine.values
                .sorted { $0.score > $1.score }
                .prefix(16)
                .map { $0.name }
            let targetKeys = Set(topLineNames.map { $0.uppercased() })

            if targetKeys.isEmpty {
                busOverlayTask?.cancel()
                busOverlayTask = nil
                if !installedBusOverlays.isEmpty {
                    mapView.removeOverlays(installedBusOverlays)
                    installedBusOverlays.removeAll()
                    installedBusLineKeys.removeAll()
                    installedBusSpacingBucket = -1
                }
                return
            }

            if targetKeys == installedBusLineKeys && spacingBucket == installedBusSpacingBucket && !installedBusOverlays.isEmpty {
                return
            }

            busOverlayTask?.cancel()
            busOverlayTask = Task { @MainActor [weak self, weak mapView] in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled, let self, let mapView else { return }

                let stillValid = self.parent.useMainMap
                    && self.parent.showAnnotations
                    && self.parent.data.activeCityLoaded == .paris
                    && self.parent.journey == nil
                    && self.parent.focusedLinePreview == nil
                    && UserPreferencesManager.shared.showBusPolylinesOnMap
                    && MapDataService.shared.activeCategories.contains("Bus")
                    && mapView.region.span.latitudeDelta <= Self.busPolylineMaxLatitudeDelta
                guard stillValid else { return }

                let newOverlays = await MapDataService.shared.fetchVisibleBusOverlays(
                    for: topLineNames,
                    near: mapView.region.center,
                    laneSpacingMeters: ribbonSpacingMeters
                )
                guard !Task.isCancelled else { return }

                if !self.installedBusOverlays.isEmpty {
                    mapView.removeOverlays(self.installedBusOverlays)
                    self.installedBusOverlays.removeAll()
                }

                if !newOverlays.isEmpty {
                    mapView.addOverlays(newOverlays, level: .aboveRoads)
                    self.installedBusOverlays = newOverlays
                }
                self.installedBusLineKeys = targetKeys
                self.installedBusSpacingBucket = spacingBucket
            }
        }
        
        #if canImport(UIKit)
        @objc func handlePanGesture(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began {
                userPannedDuringNavigation = true
                DispatchQueue.main.async {
                    self.parent.userTrackingMode = .none
                    if NavigationCoordinator.shared.isFollowingLiveVehicle {
                        NavigationCoordinator.shared.isFollowingLiveVehicle = false
                    }
                }
            }
        }

        @objc func handleLiveVehicleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended,
                  let mapView = gesture.view as? MKMapView,
                  let overlayView = liveVehicleOverlayView,
                  overlayView.isLiveEnabled else { return }

            let pointInOverlay = gesture.location(in: overlayView)
            guard let match = overlayView.nearestVehicleMatch(to: pointInOverlay, tolerance: 28.0) else {
                return
            }

            // Céder uniquement si le doigt est directement sur la pastille d'une gare (et plus proche de celle-ci que du train)
            for annotation in mapView.annotations where annotation is StationAnnotation {
                if let annoView = mapView.view(for: annotation), !annoView.isHidden {
                    let stationScreenPt = mapView.convert(annotation.coordinate, toPointTo: overlayView)
                    let stationDist = hypot(stationScreenPt.x - pointInOverlay.x, stationScreenPt.y - pointInOverlay.y)
                    if stationDist <= 18.0 && stationDist < match.distance {
                        return
                    }
                }
            }

            UserPreferencesManager.shared.triggerHapticImpact()
            for selected in mapView.selectedAnnotations {
                mapView.deselectAnnotation(selected, animated: true)
            }
            DispatchQueue.main.async {
                NavigationCoordinator.shared.selectLiveVehicle(match.vehicle)
            }
        }
        #else
        @objc func handleLiveVehicleClick(_ gesture: NSClickGestureRecognizer) {
            guard let mapView = gesture.view as? MKMapView,
                  let overlayView = liveVehicleOverlayView,
                  overlayView.isLiveEnabled else { return }

            let pointInOverlay = gesture.location(in: overlayView)
            if let vehicle = overlayView.vehicle(near: pointInOverlay, tolerance: 28.0) {
                for selected in mapView.selectedAnnotations {
                    mapView.deselectAnnotation(selected, animated: true)
                }
                DispatchQueue.main.async {
                    NavigationCoordinator.shared.selectLiveVehicle(vehicle)
                }
            }
        }
        #endif

        func handleFollowedVehicleUpdate(_ vehicle: LiveVehicle, on mapView: MKMapView) {
            guard NavigationCoordinator.shared.isFollowingLiveVehicle,
                  NavigationCoordinator.shared.selectedLiveVehicle?.id == vehicle.id else {
                return
            }
            #if canImport(UIKit)
            mapView.setCenter(vehicle.coordinate, animated: false)
            #else
            let distance = max(800.0, mapView.camera.centerCoordinateDistance)
            let adjusted = parent.macAdjustedCenterCoordinate(
                for: vehicle.coordinate,
                distance: distance,
                heading: mapView.camera.heading,
                in: mapView
            )
            mapView.setCenter(adjusted, animated: false)
            #endif
        }

        func syncSelectedVehicleHighlight(_ vehicle: LiveVehicle?, isShowingJourneyOrLine: Bool, on mapView: MKMapView) {
            // La polyline de la ligne est déjà affichée sur la carte : ne pas tracer de ligne droite par-dessus.
        }

        func syncStationPlatforms(_ payload: HighlightedStationPlatform?, on mapView: MKMapView, zoomToPlatform: Bool) {
            guard let payload else {
                if !lastPlatformKey.isEmpty || !installedPlatformOverlays.isEmpty || !installedPlatformAnnotations.isEmpty {
                    lastPlatformKey = ""
                    if !installedPlatformOverlays.isEmpty {
                        mapView.removeOverlays(installedPlatformOverlays)
                        installedPlatformOverlays.removeAll()
                    }
                    if !installedPlatformAnnotations.isEmpty {
                        mapView.removeAnnotations(installedPlatformAnnotations)
                        installedPlatformAnnotations.removeAll()
                    }
                }
                return
            }

            let key = "\(payload.uicCode)|\(payload.selectedTrackRef ?? "")|\(payload.platforms.count)"
            if key != lastPlatformKey {
                lastPlatformKey = key
                if !installedPlatformOverlays.isEmpty {
                    mapView.removeOverlays(installedPlatformOverlays)
                    installedPlatformOverlays.removeAll()
                }
                if !installedPlatformAnnotations.isEmpty {
                    mapView.removeAnnotations(installedPlatformAnnotations)
                    installedPlatformAnnotations.removeAll()
                }

                var overlaysToAdd: [MKOverlay] = []
                var annosToAdd: [StationPlatformBadgeAnnotation] = []

                for platform in payload.platforms {
                    let coords = platform.clCoordinates
                    guard coords.count >= 2 else { continue }
                    let isHighlighted = StationPlatformService.matchesTrackRef(platform, queryRef: payload.selectedTrackRef)

                    if platform.isPolygon == true && coords.count >= 3 {
                        let poly = StationPlatformPolygon(coordinates: coords, count: coords.count)
                        poly.platformRef = platform.refs.first ?? platform.label
                        poly.isHighlighted = isHighlighted
                        overlaysToAdd.append(poly)
                    } else {
                        let line = StationPlatformPolyline(coordinates: coords, count: coords.count)
                        line.platformRef = platform.refs.first ?? platform.label
                        line.isHighlighted = isHighlighted
                        overlaysToAdd.append(line)
                    }

                    if !platform.refs.isEmpty {
                        let text = platform.refs.joined(separator: "/")
                        let anno = StationPlatformBadgeAnnotation(
                            coordinate: platform.centerCoordinate,
                            labelText: text,
                            subtitle: platform.level.map { "Niveau \($0)" },
                            isHighlighted: isHighlighted
                        )
                        annosToAdd.append(anno)
                    }
                }

                if !overlaysToAdd.isEmpty {
                    mapView.addOverlays(overlaysToAdd, level: .aboveRoads)
                    installedPlatformOverlays = overlaysToAdd
                }
                if !annosToAdd.isEmpty {
                    mapView.addAnnotations(annosToAdd)
                    installedPlatformAnnotations = annosToAdd
                }
            }

            if zoomToPlatform {
                let targetCoord: CLLocationCoordinate2D
                if let matched = payload.platforms.first(where: { StationPlatformService.matchesTrackRef($0, queryRef: payload.selectedTrackRef) }) {
                    targetCoord = matched.centerCoordinate
                } else {
                    targetCoord = payload.stationCoordinate
                }
                let camera = MKMapCamera(
                    lookingAtCenter: targetCoord,
                    fromDistance: 520,
                    pitch: 28,
                    heading: mapView.camera.heading
                )
                mapView.setCamera(camera, animated: true)
            }
        }
    }
}

#if canImport(UIKit)
extension MapViewControllerBridge.Coordinator: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        return true
    }
}
#endif

class LineDirectionArrowAnnotation: NSObject, MKAnnotation {
    let coordinate: CLLocationCoordinate2D
    let bearingDegrees: CLLocationDirection
    let color: UIColor
    let isBidirectional: Bool

    init(
        coordinate: CLLocationCoordinate2D,
        bearingDegrees: CLLocationDirection,
        color: UIColor,
        isBidirectional: Bool = false
    ) {
        self.coordinate = coordinate
        self.bearingDegrees = bearingDegrees
        self.color = color
        self.isBidirectional = isBidirectional
    }
}

class LineDirectionArrowAnnotationView: MKAnnotationView {
    #if canImport(UIKit)
    private let badgeView = UIView()
    private let arrowImageView = UIImageView()
    #endif

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        isEnabled = false
        collisionMode = .none
        displayPriority = .defaultHigh
        zPriority = MKAnnotationViewZPriority(rawValue: 650)

        #if canImport(UIKit)
        backgroundColor = .clear
        frame = CGRect(x: 0, y: 0, width: 18, height: 18)
        badgeView.frame = bounds
        badgeView.layer.cornerRadius = 9
        badgeView.layer.borderWidth = 1.2
        badgeView.layer.borderColor = UIColor.white.withAlphaComponent(0.92).cgColor
        badgeView.layer.shadowColor = UIColor.black.cgColor
        badgeView.layer.shadowOpacity = 0.28
        badgeView.layer.shadowRadius = 2
        badgeView.layer.shadowOffset = CGSize(width: 0, height: 1)
        addSubview(badgeView)

        arrowImageView.tintColor = .white
        arrowImageView.contentMode = .scaleAspectFit
        arrowImageView.frame = CGRect(x: 3.5, y: 3.5, width: 11, height: 11)
        badgeView.addSubview(arrowImageView)
        #endif
    }

    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(with arrow: LineDirectionArrowAnnotation, mapHeading: CLLocationDirection) {
        #if canImport(UIKit)
        badgeView.backgroundColor = arrow.color
        let symbolName = arrow.isBidirectional ? "arrow.up.and.down" : "arrow.up"
        let config = UIImage.SymbolConfiguration(pointSize: arrow.isBidirectional ? 8.5 : 9.0, weight: .black)
        arrowImageView.image = UIImage(systemName: symbolName, withConfiguration: config)
        updateRotation(bearingDegrees: arrow.bearingDegrees, mapHeading: mapHeading)
        #endif
    }

    func updateRotation(bearingDegrees: CLLocationDirection, mapHeading: CLLocationDirection) {
        #if canImport(UIKit)
        let angle = CGFloat((bearingDegrees - mapHeading) * .pi / 180.0)
        arrowImageView.transform = CGAffineTransform(rotationAngle: angle)
        #endif
    }
}

class BusStopTempAnnotation: NSObject, MKAnnotation {
    let coordinate: CLLocationCoordinate2D
    let title: String?
    let subtitle: String?
    let lineColor: UIColor?
    let lineName: String?

    init(coordinate: CLLocationCoordinate2D, title: String?, subtitle: String?, lineColor: UIColor?, lineName: String?) {
        self.coordinate = coordinate
        self.title = title
        self.subtitle = subtitle
        self.lineColor = lineColor
        self.lineName = lineName
    }
}

// Custom Annotation Class
nonisolated class StationAnnotation: NSObject, MKAnnotation {
    let annotationId: String
    let station: MapStation
    let coordinate: CLLocationCoordinate2D
    let title: String?
    let subtitle: String?
    let focusedLine: StationLine?
    var showStationName: Bool
    var isSelected: Bool = false
    var zoomLevel: StationMapZoomLevel
    let isUnifiedHub: Bool
    let isMajorHub: Bool
    let isFocusedLineStop: Bool

    nonisolated init(
        station: MapStation,
        coordinate: CLLocationCoordinate2D? = nil,
        focusedLine: StationLine? = nil,
        showStationName: Bool = true,
        zoomLevel: StationMapZoomLevel = .detailed,
        isUnifiedHub: Bool = false,
        isMajorHub: Bool = false,
        isFocusedLineStop: Bool = false,
        annotationIdOverride: String? = nil
    ) {
        self.station = station
        self.coordinate = coordinate ?? station.coordinate
        self.focusedLine = focusedLine
        self.showStationName = showStationName
        self.title = station.name
        self.subtitle = station.lines.map { $0.name }.joined(separator: ", ")
        self.zoomLevel = zoomLevel
        self.isUnifiedHub = isUnifiedHub
        self.isMajorHub = isMajorHub
        self.isFocusedLineStop = isFocusedLineStop
        if let override = annotationIdOverride {
            self.annotationId = override
        } else if isUnifiedHub {
            self.annotationId = "unified__\(station.id)"
        } else if let line = focusedLine {
            self.annotationId = "\(station.id)__\(line.type.rawValue)_\(line.name)"
        } else {
            self.annotationId = station.id
        }
    }

    /// Retourne la station complète en plaçant la ligne du quai cliqué en priorité.
    func stationWithPrioritizedLine() -> MapStation {
        guard let focusedLine = focusedLine else { return station }
        var prioritizedLines = station.lines
        prioritizedLines.sort { a, b in
            if a.id == focusedLine.id { return true }
            if b.id == focusedLine.id { return false }
            return false
        }
        return MapStation(
            id: station.id,
            name: station.name,
            coordinate: self.coordinate,
            platforms: station.platforms,
            isHub: station.isHub,
            mainType: station.mainType,
            lines: prioritizedLines,
            city: station.city,
            prioritizedLine: focusedLine,
            uicCode: station.uicCode,
            cityId: station.cityId
        )
    }
}

// Custom Annotation View hosting SwiftUI
class StationSwiftUIAnnotationView: MKAnnotationView {
    private static var badgeSizeCache: [String: CGSize] = [:]
    private var hostingController: UIHostingController<StationBadgeView>?
    private var lastAnchorPoint: CGPoint = .zero
    private var lastRenderedKey: String = ""

    override var annotation: MKAnnotation? {
        didSet {
            setupView()
        }
    }

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        self.centerOffset = .zero
        #if canImport(UIKit)
        self.backgroundColor = .clear
        self.clipsToBounds = false
        #else
        self.wantsLayer = true
        self.layer?.masksToBounds = false
        #endif
        self.selectedZPriority = .max
        self.collisionMode = .circle
        if annotation != nil {
            setupView()
        }
    }

    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func setSelected(_ selected: Bool, animated: Bool) {
        let wasSelected = self.isSelected
        super.setSelected(selected, animated: animated)

        guard let stationAnnotation = annotation as? StationAnnotation else { return }
        if stationAnnotation.isSelected != selected || wasSelected != selected {
            stationAnnotation.isSelected = selected
            setupView()

            #if canImport(UIKit)
            if animated && selected, let hostView = hostingController?.view {
                let size = hostView.bounds.size
                let anchor = lastAnchorPoint
                let startScale: CGFloat = 0.45
                let tx = (1.0 - startScale) * (anchor.x - size.width / 2.0)
                let ty = (1.0 - startScale) * (anchor.y - size.height / 2.0)
                hostView.transform = CGAffineTransform(translationX: tx, y: ty).scaledBy(x: startScale, y: startScale)
                hostView.alpha = 0.75
                UIView.animate(
                    withDuration: 0.34,
                    delay: 0,
                    usingSpringWithDamping: 0.68,
                    initialSpringVelocity: 0.55,
                    options: [.allowUserInteraction, .beginFromCurrentState]
                ) {
                    hostView.transform = .identity
                    hostView.alpha = 1.0
                }
            }
            #endif
        }
    }

    func refreshZoomLevel() {
        refreshAppearance()
    }

    func refreshAppearance() {
        setupView()
    }

    private func setupView() {
        guard let stationAnnotation = annotation as? StationAnnotation else { return }
        let station = stationAnnotation.station

        let activeCategoriesHash = MapDataService.shared.activeCategories.hashValue
        let colorsRev = MapDataService.shared.colorsRevision
        let renderKey = "\(stationAnnotation.annotationId)|city_\(station.cityId.rawValue)|z\(stationAnnotation.zoomLevel.rawValue)|s\(stationAnnotation.isSelected ? 1 : 0)|n\(stationAnnotation.showStationName ? 1 : 0)|u\(stationAnnotation.isUnifiedHub ? 1 : 0)|m\(stationAnnotation.isMajorHub ? 1 : 0)|f\(stationAnnotation.isFocusedLineStop ? 1 : 0)|c\(activeCategoriesHash)|col\(colorsRev)"
        if lastRenderedKey == renderKey, hostingController != nil {
            return
        }
        lastRenderedKey = renderKey

        let badgeView = StationBadgeView(
            station: station,
            isSelected: stationAnnotation.isSelected,
            zoomLevel: stationAnnotation.zoomLevel,
            focusedLine: stationAnnotation.focusedLine,
            showStationName: stationAnnotation.showStationName,
            isUnifiedHub: stationAnnotation.isUnifiedHub,
            isMajorHub: stationAnnotation.isMajorHub,
            isFocusedLineStop: stationAnnotation.isFocusedLineStop
        )

        let hc: UIHostingController<StationBadgeView>
        let hadExistingHC = hostingController != nil
        if let existingHC = hostingController {
            #if canImport(UIKit)
            existingHC.view.layer.removeAllAnimations()
            existingHC.view.transform = .identity
            existingHC.view.alpha = 1.0
            #endif
            existingHC.rootView = badgeView
            hc = existingHC
        } else {
            let newHC = UIHostingController(rootView: badgeView)
            #if canImport(UIKit)
            newHC.view.backgroundColor = .clear
            newHC.view.clipsToBounds = false
            newHC.safeAreaRegions = []
            #else
            newHC.safeAreaRegions = []
            newHC.sizingOptions = []
            #endif
            addSubview(newHC.view)
            self.hostingController = newHC
            hc = newHC
        }

        let size: CGSize
        if let cachedSize = Self.badgeSizeCache[renderKey] {
            size = cachedSize
        } else {
            #if canImport(UIKit)
            size = hc.sizeThatFits(in: CGSize(width: 340, height: 220))
            #else
            size = hc.view.fittingSize
            #endif
            if Self.badgeSizeCache.count > 2500 {
                Self.badgeSizeCache.removeAll(keepingCapacity: true)
            }
            Self.badgeSizeCache[renderKey] = size
        }

        // Garder bounds centré sur la coordonnée GPS (centerOffset = .zero) et décaler la sous-vue SwiftUI
        let anchor = badgeView.anchorPoint(in: size)
        self.lastAnchorPoint = anchor
        self.centerOffset = .zero
        self.bounds = CGRect(origin: .zero, size: badgeView.anchorHitBoxSize)
        let hostFrame: CGRect
        #if canImport(UIKit)
        hostFrame = CGRect(
            x: self.bounds.midX - anchor.x,
            y: self.bounds.midY - anchor.y,
            width: size.width,
            height: size.height
        )
        #else
        hostFrame = CGRect(
            x: self.bounds.midX - anchor.x,
            y: self.bounds.midY - (size.height - anchor.y),
            width: size.width,
            height: size.height
        )
        #endif
        if hc.view.frame != hostFrame {
            hc.view.frame = hostFrame
        }
        #if canImport(UIKit)
        if !hadExistingHC || stationAnnotation.isSelected {
            hc.view.layoutIfNeeded()
        }
        #endif
        let hasPriorityMode = station.cityId != .paris || station.lines.contains { line in
            line.type == .metro || line.type == .rer || line.type == .tram || line.type == .transilien
        } || station.mainType == .metro || station.mainType == .rer || station.mainType == .tram || station.mainType == .transilien

        self.selectedZPriority = .max
        if stationAnnotation.isSelected {
            self.collisionMode = .rectangle
        } else if !hasPriorityMode {
            // Pour les arrêts de bus, collision compacte en cercle afin de ne pas masquer les arrêts voisins par la largeur du texte
            self.collisionMode = .circle
        } else {
            self.collisionMode = (stationAnnotation.zoomLevel != .minimal) ? .rectangle : .circle
        }
        
        // Set display priority
        if stationAnnotation.isSelected {
            self.displayPriority = .required
            self.zPriority = .max
        } else if stationAnnotation.isUnifiedHub && stationAnnotation.isMajorHub {
            self.displayPriority = .required
            self.zPriority = MKAnnotationViewZPriority(rawValue: 750)
        } else if stationAnnotation.isUnifiedHub {
            self.displayPriority = .defaultHigh
            self.zPriority = MKAnnotationViewZPriority(rawValue: 620)
        } else if stationAnnotation.isFocusedLineStop {
            self.displayPriority = .defaultHigh
            self.zPriority = MKAnnotationViewZPriority(rawValue: 500)
        } else if hasPriorityMode {
            self.displayPriority = .defaultHigh
            self.zPriority = MKAnnotationViewZPriority(rawValue: 500)
        } else if stationAnnotation.zoomLevel == .closeUp {
            self.displayPriority = .required
            self.zPriority = MKAnnotationViewZPriority(rawValue: 350)
        } else if stationAnnotation.zoomLevel == .detailed {
            self.displayPriority = .required
            self.zPriority = MKAnnotationViewZPriority(rawValue: 200)
        } else {
            self.displayPriority = .defaultHigh
            self.zPriority = MKAnnotationViewZPriority(rawValue: 200)
        }
    }

    #if canImport(UIKit)
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if let hostView = hostingController?.view, hostView.frame.contains(point) {
            return true
        }
        if bounds.contains(point) {
            return true
        }
        let minTapSize: CGFloat = 36.0
        let dx = max(0, (minTapSize - bounds.width) / 2.0)
        let dy = max(0, (minTapSize - bounds.height) / 2.0)
        let expandedBounds = bounds.insetBy(dx: -dx, dy: -dy)
        return expandedBounds.contains(point)
    }
    #endif
    
    override func prepareForReuse() {
        super.prepareForReuse()
        self.centerOffset = .zero
        #if canImport(UIKit)
        hostingController?.view.layer.removeAllAnimations()
        hostingController?.view.transform = .identity
        hostingController?.view.alpha = 1.0
        #endif
        lastAnchorPoint = .zero
        lastRenderedKey = ""
    }
}

