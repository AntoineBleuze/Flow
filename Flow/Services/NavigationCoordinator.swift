import SwiftUI
import Combine
import MapKit

struct FocusedLinePreview: Identifiable, Equatable {
    let id: String
    let lineName: String
    let type: TransportType
    let color: Color
    let polylines: [MKPolyline]
    let stops: [MapStation]
    let showDirectionArrows: Bool
    var cityId: FlowCityId = .paris

    static func == (lhs: FocusedLinePreview, rhs: FocusedLinePreview) -> Bool {
        lhs.id == rhs.id && lhs.cityId == rhs.cityId
    }
}

class NavigationCoordinator: ObservableObject {
    static let shared = NavigationCoordinator()

    /// Palier minimal de la feuille modale couplée à la Tab Bar flottante (Style Localiser iOS 26)
    static let collapsedSheetDetent: PresentationDetent = .height(84)
    /// Palier intermédiaire compact dédié aux itinéraires (affiche les infos réduites au-dessus de la Tab Bar)
    static let compactRouteSheetDetent: PresentationDetent = .height(216)

    @Published var selectedTab: String = "Explore"
    @Published var exploreSheetDetent: PresentationDetent = .medium
    @Published var isSheetMergedWithTabBar: Bool = false
    @Published var sheetExpandProgress: CGFloat = 1.0
    @Published var sheetHeight: CGFloat = 0
    @Published var duoOuterSheetHeight: CGFloat = 372
    @Published var mapHeading: CLLocationDirection = 0
    @Published var userTrackingMode: MKUserTrackingMode = .none
    @Published var selectedStation: MapStation? {
        didSet {
            if selectedStation != nil && selectedLiveVehicle != nil {
                selectedLiveVehicle = nil
                isFollowingLiveVehicle = false
            }
        }
    }
    @Published var selectedLiveVehicle: LiveVehicle? = nil
    @Published var isFollowingLiveVehicle: Bool = false
    @Published var recenterTrigger: Bool = false
    @Published var previewJourney: Journey? = nil
    @Published var focusedLinePreview: FocusedLinePreview? = nil
    @Published var isAIPreviewActive: Bool = false
    @Published var showAIAssistant: Bool = false
    @Published var aiSheetDetent: PresentationDetent = .large
    @Published var showAccountSheet: Bool = false
    @Published var focusedSectionId: String? = nil
    @Published var cityCameraTarget: MKCoordinateRegion? = nil
    @Published var cityCameraTrigger: Int = 0
    @Published var highlightedStationPlatform: HighlightedStationPlatform? = nil
    @Published var platformCameraTrigger: Int = 0
    @Published var incomingPlannedItinerary: PlannedItineraryPayload? = nil
    @Published var itineraryToSendToPhone: PlannedItineraryPayload? = nil
    
    func recenterMap() {
        switch userTrackingMode {
        case .none:
            userTrackingMode = .follow
        case .follow:
            userTrackingMode = .followWithHeading
        case .followWithHeading:
            userTrackingMode = .none
        @unknown default:
            userTrackingMode = .follow
        }
        recenterTrigger.toggle()
    }
    
    func switchToExplore() {
        selectedTab = "Explore"
    }

    func openPlannedItinerary(_ payload: PlannedItineraryPayload) {
        showAIAssistant = false
        showAccountSheet = false
        selectedTab = "Explore"
        selectedStation = nil
        selectedLiveVehicle = nil
        isFollowingLiveVehicle = false
        focusedLinePreview = nil
        previewJourney = nil
        isAIPreviewActive = false
        if exploreSheetDetent == Self.collapsedSheetDetent {
            exploreSheetDetent = .medium
        }
        incomingPlannedItinerary = payload
    }
    
    /// Affiche la ligne complète et tous ses arrêts sur la carte Explore
    func showLinePreview(_ preview: FocusedLinePreview) {
        selectedTab = "Explore"
        selectedStation = nil
        selectedLiveVehicle = nil
        isFollowingLiveVehicle = false
        previewJourney = nil
        isAIPreviewActive = false
        exploreSheetDetent = Self.collapsedSheetDetent
        withAnimation(.easeInOut(duration: 0.25)) {
            focusedLinePreview = preview
        }
    }

    /// Quitte l'aperçu de la ligne complète et restaure la carte normale
    func clearLinePreview() {
        withAnimation(.easeInOut(duration: 0.25)) {
            focusedLinePreview = nil
        }
    }

    /// Déplace la caméra carte sur la métropole choisie.
    func focusCityRegion(_ city: FlowCityId) {
        userTrackingMode = .none
        cityCameraTarget = city.defaultRegion
        cityCameraTrigger &+= 1
    }

    /// Affiche le plan des quais d'une gare SNCF sur la carte et met en avant la voie demandée.
    func focusOnPlatform(_ payload: HighlightedStationPlatform) {
        selectedTab = "Explore"
        userTrackingMode = .none
        highlightedStationPlatform = payload
        platformCameraTrigger &+= 1
    }

    func clearHighlightedPlatform() {
        highlightedStationPlatform = nil
    }

    /// Sélectionne un véhicule temps réel cliqué sur la carte et ouvre son aperçu.
    func selectLiveVehicle(_ vehicle: LiveVehicle) {
        selectedTab = "Explore"
        selectedStation = nil
        isFollowingLiveVehicle = false
        selectedLiveVehicle = vehicle
        if exploreSheetDetent == Self.collapsedSheetDetent {
            exploreSheetDetent = .medium
        }
    }

    /// Ferme l'aperçu temps réel du véhicule sélectionné.
    func clearLiveVehicle() {
        selectedLiveVehicle = nil
        isFollowingLiveVehicle = false
    }

    /// Affiche un aperçu exclusif d'itinéraire sur la carte Explore (masque les autres lignes)
    func showItineraryPreview(journey: Journey) {
        selectedTab = "Explore"
        selectedStation = nil
        selectedLiveVehicle = nil
        isFollowingLiveVehicle = false
        focusedLinePreview = nil
        if exploreSheetDetent == Self.collapsedSheetDetent {
            exploreSheetDetent = .medium
        }
        previewJourney = journey
        isAIPreviewActive = true
    }
    
    /// Réinitialise l'aperçu et restaure l'affichage normal de toutes les lignes
    func clearItineraryPreview() {
        withAnimation(.easeInOut(duration: 0.3)) {
            previewJourney = nil
            isAIPreviewActive = false
        }
    }
    
    /// Démarre la navigation en temps réel depuis l'aperçu actuel
    func startNavigationFromPreview() {
        guard let journey = previewJourney else { return }
        clearItineraryPreview()
        startNavigation(journey: journey)
    }
    
    func startNavigation(journey: Journey) {
        // 1. Fermer l'assistant IA si ouvert et basculer sur l'onglet Explore
        showAIAssistant = false
        selectedTab = "Explore"
        exploreSheetDetent = .medium
        
        // 2. Réinitialiser les panneaux d'aperçu
        selectedStation = nil
        selectedLiveVehicle = nil
        isFollowingLiveVehicle = false
        previewJourney = nil
        focusedLinePreview = nil
        isAIPreviewActive = false
        
        // 3. Démarrer la navigation via RouteNavigationManager (synchronise NavigationManager + ImmersiveNavigationView)
        RouteNavigationManager.shared.startRoute(journey: journey)
    }
    
    var userTrackingModeImageName: String {
        switch userTrackingMode {
        case .none: return "location"
        case .follow: return "location.fill"
        case .followWithHeading: return "location.north.line.fill"
        @unknown default: return "location"
        }
    }

    func cycleUserTrackingMode() {
        switch userTrackingMode {
        case .none:
            userTrackingMode = .follow
        case .follow:
            userTrackingMode = .followWithHeading
        case .followWithHeading:
            userTrackingMode = .follow
        @unknown default:
            userTrackingMode = .follow
        }
    }

    func resetMapHeading() {
        if userTrackingMode == .followWithHeading {
            userTrackingMode = .follow
        }
        #if canImport(UIKit)
        let mapView = SharedMapView.main.mapView
        if let camera = mapView.camera.copy() as? MKMapCamera {
            camera.heading = 0
            mapView.setCamera(camera, animated: true)
        }
        #endif
        mapHeading = 0
    }
}
