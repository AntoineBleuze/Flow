import Combine
import CoreLocation
import Foundation
import MapKit
import SwiftUI

@MainActor
final class CityManager: ObservableObject {
    static let shared = CityManager()

    @Published private(set) var activeCity: FlowCityId
    @Published private(set) var detectedGPSCity: FlowCityId?
    @Published private(set) var lastDetectionDistanceKm: Double?

    private var cancellables = Set<AnyCancellable>()
    private let hysteresisMarginKm: Double = 3.0

    private init() {
        let prefs = UserPreferencesManager.shared
        self.activeCity = prefs.selectedCityId

        LocationManager.shared.$userLocation
            .receive(on: DispatchQueue.main)
            .sink { [weak self] coordinate in
                self?.handleLocationUpdate(coordinate)
            }
            .store(in: &cancellables)

        if let initialCoord = LocationManager.shared.userLocation {
            handleLocationUpdate(initialCoord)
        }
    }

    func handleLocationUpdate(_ coordinate: CLLocationCoordinate2D?) {
        guard let coordinate else {
            detectedGPSCity = nil
            lastDetectionDistanceKm = nil
            return
        }

        let detected = FlowCityId.detectNearest(to: coordinate)
        detectedGPSCity = detected

        if let detected {
            let userLoc = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            let cityLoc = CLLocation(
                latitude: detected.defaultCenter.latitude,
                longitude: detected.defaultCenter.longitude
            )
            lastDetectionDistanceKm = userLoc.distance(from: cityLoc) / 1000.0
        } else {
            lastDetectionDistanceKm = nil
        }

        guard UserPreferencesManager.shared.autoDetectCity, let detected else { return }

        let userLoc = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let currentCityLoc = CLLocation(
            latitude: activeCity.defaultCenter.latitude,
            longitude: activeCity.defaultCenter.longitude
        )
        let distFromActiveKm = userLoc.distance(from: currentCityLoc) / 1000.0
        if detected != activeCity && distFromActiveKm <= (activeCity.detectionRadiusKm + hysteresisMarginKm) {
            return
        }

        if detected != activeCity {
            applyActiveCity(detected, persistPreference: true, moveCamera: true)
        }
    }

    func selectCityManually(_ city: FlowCityId) {
        let prefs = UserPreferencesManager.shared
        if prefs.autoDetectCity && detectedGPSCity != city {
            prefs.autoDetectCity = false
        }
        prefs.selectedCityId = city
        if city != activeCity {
            applyActiveCity(city, persistPreference: true, moveCamera: true)
        } else {
            NavigationCoordinator.shared.focusCityRegion(city)
        }
    }

    func setAutoDetect(_ enabled: Bool) {
        UserPreferencesManager.shared.autoDetectCity = enabled
        if enabled {
            if let coord = LocationManager.shared.userLocation {
                handleLocationUpdate(coord)
            } else {
                LocationManager.shared.requestLocation()
            }
        }
    }

    /// Détecte et charge automatiquement la métropole la plus proche lorsque l'utilisateur zoome sur la carte.
    func handleMapViewportChange(center: CLLocationCoordinate2D, span: MKCoordinateSpan) {
        guard span.latitudeDelta <= 0.55 else { return }
        let coordinator = NavigationCoordinator.shared
        guard !NavigationManager.shared.isNavigating,
              coordinator.previewJourney == nil,
              coordinator.focusedLinePreview == nil else {
            return
        }

        guard let candidate = FlowCityId.detectNearest(to: center, extraMarginKm: 12.0),
              candidate != activeCity else {
            return
        }

        let centerLoc = CLLocation(latitude: center.latitude, longitude: center.longitude)
        let candidateLoc = CLLocation(latitude: candidate.defaultCenter.latitude, longitude: candidate.defaultCenter.longitude)
        let activeLoc = CLLocation(latitude: activeCity.defaultCenter.latitude, longitude: activeCity.defaultCenter.longitude)
        let distToCandidateKm = centerLoc.distance(from: candidateLoc) / 1000.0
        let distToActiveKm = centerLoc.distance(from: activeLoc) / 1000.0

        guard distToCandidateKm + 3.5 < distToActiveKm else { return }
        applyActiveCity(candidate, persistPreference: true, moveCamera: false)
    }

    private func applyActiveCity(_ city: FlowCityId, persistPreference: Bool, moveCamera: Bool) {
        activeCity = city
        if persistPreference && UserPreferencesManager.shared.selectedCityId != city {
            UserPreferencesManager.shared.selectedCityId = city
        }

        let coordinator = NavigationCoordinator.shared
        if moveCamera || coordinator.selectedStation?.cityId != city {
            coordinator.selectedStation = nil
            coordinator.highlightedStationPlatform = nil
        }
        coordinator.focusedLinePreview = nil
        coordinator.selectedLiveVehicle = nil
        if moveCamera {
            coordinator.focusCityRegion(city)
        }

        LiveVehiclePositionService.shared.resetForCitySwitch(to: city)
        MapDataService.shared.reloadForCity(city)
        TrafficService.shared.reloadForCity(city)
    }
}
