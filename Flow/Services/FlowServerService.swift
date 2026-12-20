//
//  FlowServerService.swift
//  Flow
//
//  Service pour communiquer avec le serveur backend FlowServer.
//  Supporte les appels REST et la réception push via WebSocket.
//

import Combine
import CoreLocation
import Foundation
#if os(iOS)
import UIKit
#endif

class FlowServerService: ObservableObject {
    static let shared = FlowServerService()

    // MARK: - Configuration

    private let primaryHost = "apiflow.hd.free.fr"
    private let fallbackIP = "192.168.1.142"
    private let fallbackPort = "3001"

    /// URL de base du serveur FlowServer (REST)
    @Published var baseURL: String = "https://apiflow.hd.free.fr"

    /// URL WebSocket du serveur
    var wsURL: String {
        let wsBase = baseURL
            .replacingOccurrences(of: "https://", with: "wss://")
            .replacingOccurrences(of: "http://", with: "ws://")
        return "\(wsBase)/ws"
    }

    /// Active ou désactive l'utilisation du serveur.
    /// Si `false`, les services existants utiliseront l'appel direct à l'API IDFM.
    var isEnabled: Bool = true

    /// Timeout pour les requêtes réseau (en secondes)
    var requestTimeout: TimeInterval = 15.0

    // MARK: - État publié

    /// Dernières perturbations reçues via WebSocket push
    @Published var latestDisruptions: [Disruption] = []

    /// Indique si le WebSocket est connecté
    @Published var isConnected: Bool = false

    /// Horodatage de la dernière mise à jour push
    @Published var lastPushUpdate: Date?

    // MARK: - WebSocket

    private var webSocketTask: URLSessionWebSocketTask?
    private var reconnectTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var isAppInBackground = false

    private init() {
        if let savedEnabled = UserDefaults(suiteName: "group.AntoineBleuze.Flow")?.object(forKey: "pref_useFlowServer") as? Bool {
            self.isEnabled = savedEnabled
        }
        determineBestURL()
        
        #if os(iOS)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        #endif
    }

    private func determineBestURL() {
        let primaryURLString = "https://\(primaryHost)/api/health"
        guard let primaryURL = URL(string: primaryURLString) else { return }
        var request = URLRequest(url: primaryURL)
        request.timeoutInterval = 3.0

        print("📡 [FlowServer] Vérification de la santé du serveur principal (\(primaryURLString))...")
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            let primaryHTTPStatus = (response as? HTTPURLResponse)?.statusCode ?? -1
            let primaryOK = error == nil && (200...299).contains(primaryHTTPStatus)

            if !primaryOK {
                print("⚠️ [FlowServer] URL principale injoignable (status: \(primaryHTTPStatus), err: \(error?.localizedDescription ?? "none")). Vérification du fallback...")
                let fallback = self.fallbackIP
                let port = self.fallbackPort
                let fallbackURLString = "http://\(fallback):\(port)/api/health"
                guard let fallbackURL = URL(string: fallbackURLString) else { return }
                var fallbackRequest = URLRequest(url: fallbackURL)
                fallbackRequest.timeoutInterval = 3.0
                
                URLSession.shared.dataTask(with: fallbackRequest) { [weak self] fallbackData, fallbackResponse, fallbackError in
                    guard let self = self else { return }
                    let fallbackHTTPStatus = (fallbackResponse as? HTTPURLResponse)?.statusCode ?? -1
                    let fallbackOK = fallbackError == nil && (200...299).contains(fallbackHTTPStatus)
                    DispatchQueue.main.async {
                        if !fallbackOK {
                            print("❌ [FlowServer] Les deux serveurs sont injoignables (fallback status: \(fallbackHTTPStatus)). Conservation de l'URL principale pour tentatives ultérieures.")
                            self.baseURL = "https://\(self.primaryHost)"
                        } else {
                            print("✅ [FlowServer] URL de fallback joignable. Basculement sur \(fallback).")
                            self.baseURL = "http://\(fallback):\(port)"
                        }
                        if self.isEnabled {
                            self.connectWebSocket()
                            if MapDataService.shared.currentActiveCityCode == .paris {
                                LiveVehiclePositionService.shared.prefetchServerLiveTrainsIfNeeded()
                            }
                        }
                    }
                }.resume()
            } else {
                DispatchQueue.main.async {
                    print("✅ [FlowServer] URL principale joignable (HTTPS).")
                    self.baseURL = "https://\(self.primaryHost)"
                    if self.isEnabled {
                        self.connectWebSocket()
                        if MapDataService.shared.currentActiveCityCode == .paris {
                            LiveVehiclePositionService.shared.prefetchServerLiveTrainsIfNeeded()
                        }
                    }
                }
            }
        }.resume()
    }

    /// Vérifie de manière asynchrone si le serveur backend est accessible
    func checkHealthAsync() async -> Bool {
        guard let url = URL(string: "\(baseURL)/api/health") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 4.0
        do {
            let (_, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                return true
            }
            return false
        } catch {
            return false
        }
    }

    #if os(iOS)
    @objc private func appWillEnterForeground() {
        isAppInBackground = false
        print("🔄 [FlowServer] App de retour au premier plan. Vérification de la santé du serveur...")
        determineBestURL()
    }
    
    @objc private func appDidEnterBackground() {
        isAppInBackground = true
        print("📥 [FlowServer] App passée en arrière-plan.")
        
        // Si aucune Live Activity n'est active, on déconnecte le WebSocket pour économiser l'énergie
        let hasLiveActivity: Bool
        hasLiveActivity = LiveActivityManager.shared.activeActivityID != nil
        
        if !hasLiveActivity {
            print("🔋 [FlowServer] Aucune Live Activity active. Déconnexion du WebSocket pour économiser la batterie.")
            disconnectWebSocket()
        } else {
            print("📊 [FlowServer] Live Activity active en arrière-plan. Maintien de la connexion.")
        }
    }
    #endif

    // MARK: - Session configurée

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    // MARK: - Connexion WebSocket

    /// Démarre la connexion WebSocket pour recevoir les mises à jour push
    func connectWebSocket() {
        guard isEnabled else { return }
        guard let url = URL(string: wsURL) else {
            print("❌ [WS] URL WebSocket invalide: \(wsURL)")
            return
        }

        // Fermer la connexion existante si besoin
        disconnectWebSocket()

        print("🔌 [WS] Connexion à \(wsURL)...")
        webSocketTask = session.webSocketTask(with: url)
        webSocketTask?.maximumMessageSize = 16 * 1024 * 1024  // 16 MB (défaut Apple = 1 MB)
        webSocketTask?.resume()

        DispatchQueue.main.async {
            self.isConnected = true
        }

        // Commencer à écouter les messages
        receiveMessage()

        // Configurer le ping/pong pour maintenir la connexion
        schedulePing()
    }

    /// Ferme la connexion WebSocket
    func disconnectWebSocket() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        DispatchQueue.main.async {
            self.isConnected = false
        }
    }

    /// Demande un refresh manuel au serveur via WebSocket
    func requestRefresh() {
        guard let task = webSocketTask else { return }
        let message = URLSessionWebSocketTask.Message.string("{\"type\":\"request_refresh\"}")
        task.send(message) { error in
            if let error = error {
                print("❌ [WS] Erreur envoi refresh: \(error.localizedDescription)")
            } else {
                print("📤 [WS] Refresh demandé au serveur")
            }
        }
    }

    /// Abonnement aux mises à jour de départs pour une Live Activity
    func sendSubscribeDepartures(stopIds: [String], line: String, direction: String) {
        guard let task = webSocketTask else { return }
        let payload: [String: Any] = [
            "type": "subscribe_departures",
            "data": [
                "stopIds": stopIds,
                "line": line,
                "direction": direction
            ]
        ]
        
        if let jsonData = try? JSONSerialization.data(withJSONObject: payload),
           let jsonString = String(data: jsonData, encoding: .utf8) {
            let message = URLSessionWebSocketTask.Message.string(jsonString)
            task.send(message) { error in
                if let error = error {
                    print("❌ [WS] Erreur sub départs: \(error.localizedDescription)")
                } else {
                    print("📤 [WS] Abonnement départs envoyé (\(stopIds.count) arrets)")
                }
            }
        }
    }

    /// Désabonnement des départs
    func sendUnsubscribeDepartures() {
        guard let task = webSocketTask else { return }
        let message = URLSessionWebSocketTask.Message.string("{\"type\":\"unsubscribe_departures\"}")
        task.send(message) { error in
            if let error = error {
                print("❌ [WS] Erreur unsub départs: \(error.localizedDescription)")
            } else {
                print("📤 [WS] Désabonnement départs envoyé")
            }
        }
    }

    /// Abonnement complet à une station
    func sendSubscribeStation(stopIds: [String]) {
        guard let task = webSocketTask else { return }
        let payload: [String: Any] = [
            "type": "subscribe_station",
            "data": [
                "stopIds": stopIds
            ]
        ]
        
        if let jsonData = try? JSONSerialization.data(withJSONObject: payload),
           let jsonString = String(data: jsonData, encoding: .utf8) {
            let message = URLSessionWebSocketTask.Message.string(jsonString)
            task.send(message) { error in
                if let error = error {
                    print("❌ [WS] Erreur sub station: \(error.localizedDescription)")
                } else {
                    print("📤 [WS] Abonnement station envoyé (\(stopIds.count) arrets)")
                }
            }
        }
    }

    /// Désabonnement de la station complète
    func sendUnsubscribeStation() {
        guard let task = webSocketTask else { return }
        let message = URLSessionWebSocketTask.Message.string("{\"type\":\"unsubscribe_station\"}")
        task.send(message) { error in
            if let error = error {
                print("❌ [WS] Erreur unsub station: \(error.localizedDescription)")
            } else {
                print("📤 [WS] Désabonnement station envoyé")
            }
        }
    }

    // MARK: - Réception WebSocket

    private func receiveMessage() {
        webSocketTask?.receive { [weak self] result in
            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self?.handleWebSocketMessage(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        self?.handleWebSocketMessage(text)
                    }
                @unknown default:
                    break
                }
                // Continuer à écouter
                self?.receiveMessage()

            case .failure(let error):
                print("❌ [WS] Erreur réception: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self?.isConnected = false
                }
                // Tenter une reconnexion après 5 secondes
                self?.scheduleReconnect()
            }
        }
    }

    private func handleWebSocketMessage(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }

        Task.detached(priority: .utility) { [weak self] in
            do {
                let message = try JSONDecoder().decode(WebSocketMessage.self, from: data)

                await MainActor.run {
                    guard let self else { return }
                    switch message.type {
                    case "traffic_update":
                        if let trafficData = message.data {
                            let disruptions = trafficData.disruptions ?? []
                            print("📥 [WS] Push reçu: \(disruptions.count) perturbations")
                            self.latestDisruptions = disruptions
                            self.lastPushUpdate = Date()

                            // Mettre en cache les couleurs des lignes perturbées
                            MapDataService.shared.cacheColorsFromDisruptions(disruptions)

                            // Notifier le TrafficService pour mettre à jour l'UI
                            NotificationCenter.default.post(
                                name: .flowServerTrafficUpdate,
                                object: nil,
                                userInfo: ["disruptions": disruptions]
                            )
                        }
                    case "departure_update":
                        if let departures = message.data?.departures {
                            print("📥 [WS] Push départs: \(departures.count) départs")
                            MapDataService.shared.cacheColors(from: departures)

                            NotificationCenter.default.post(
                                name: .flowServerDepartureUpdate,
                                object: nil,
                                userInfo: ["departures": departures]
                            )
                        }
                    case "station_update":
                        if let departures = message.data?.departures {
                            print("📥 [WS] Push station globale: \(departures.count) départs")
                            MapDataService.shared.cacheColors(from: departures)

                            NotificationCenter.default.post(
                                name: .flowServerStationUpdate,
                                object: nil,
                                userInfo: ["departures": departures]
                            )
                        }
                    case "live_trains_delta":
                        if !UserPreferencesManager.shared.simulateLiveTrains,
                           let envelope = try? JSONDecoder().decode(ServerLiveTrainsDeltaEnvelope.self, from: data) {
                            LiveVehiclePositionService.shared.applyServerLiveTrainsPushDelta(envelope.data)
                        }
                    default:
                        print("📩 [WS] Message inconnu: \(message.type)")
                    }
                }
            } catch {
                print("❌ [WS] Erreur parsing message: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Reconnexion automatique

    private func scheduleReconnect() {
        let hasLiveActivity: Bool
        #if os(iOS)
        hasLiveActivity = LiveActivityManager.shared.activeActivityID != nil
        #else
        hasLiveActivity = false
        #endif
        
        // Ne pas planifier de reconnexion si l'app est en arrière-plan et sans Live Activity
        if isAppInBackground && !hasLiveActivity {
            print("💤 [WS] En arrière-plan sans Live Activity. Reconnexion automatique ignorée.")
            return
        }
        
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.reconnectTimer?.invalidate()
            self.reconnectTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: false) {
                [weak self] _ in
                print("🔄 [WS] Tentative de reconnexion...")
                self?.connectWebSocket()
            }
        }
    }

    private func schedulePing() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self = self, let task = self.webSocketTask else { return }
            task.sendPing { error in
                if let error = error {
                    print("❌ [WS] Ping échoué: \(error.localizedDescription)")
                    self.scheduleReconnect()
                } else {
                    self.schedulePing()
                }
            }
        }
    }

    // MARK: - Vérification de la santé du serveur (REST)

    func checkHealth() -> AnyPublisher<Bool, Never> {
        guard let url = URL(string: "\(baseURL)/api/health") else {
            return Just(false).eraseToAnyPublisher()
        }

        return session.dataTaskPublisher(for: url)
            .map { _ in true }
            .replaceError(with: false)
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    // MARK: - Departures (REST — toujours à la demande)

    func fetchDepartures(for stationId: String, force: Bool = false) -> AnyPublisher<[Departure], Error> {
        guard let encodedId = stationId.addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed)
        else {
            return Fail(error: URLError(.badURL)).eraseToAnyPublisher()
        }
        
        var urlString = "\(baseURL)/api/departures/\(encodedId)"
        if force {
            urlString += "?force=true"
        }
        
        guard let url = URL(string: urlString) else {
            return Fail(error: URLError(.badURL)).eraseToAnyPublisher()
        }

        print("📡 [Server] Departures: \(url.absoluteString) (force: \(force))")

        return session.dataTaskPublisher(for: url)
            .map { $0.data }
            .decode(type: DepartureResponse.self, decoder: JSONDecoder())
            .map { $0.departures }
            .handleEvents(receiveOutput: { departures in
                Task { @MainActor in
                    MapDataService.shared.cacheColors(from: departures)
                }
            })
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    // MARK: - Traffic (REST fallback)

    func fetchTrafficInfo() -> AnyPublisher<[Disruption], Error> {
        // Si on a des données push récentes (moins de 2 min), les utiliser
        if let lastUpdate = lastPushUpdate,
            Date().timeIntervalSince(lastUpdate) < 120,
            !latestDisruptions.isEmpty
        {
            print("📡 [Server] Traffic depuis le cache push WebSocket")
            return Just(latestDisruptions)
                .setFailureType(to: Error.self)
                .eraseToAnyPublisher()
        }

        // Sinon, appel REST
        guard let url = URL(string: "\(baseURL)/api/traffic") else {
            return Fail(error: URLError(.badURL)).eraseToAnyPublisher()
        }

        print("📡 [Server] Traffic REST: \(url.absoluteString)")

        return session.dataTaskPublisher(for: url)
            .tryMap { data, response -> Data in
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    throw URLError(.badServerResponse)
                }
                return data
            }
            .decode(type: ServerResponse.self, decoder: JSONDecoder())
            .map { (response: ServerResponse) -> [Disruption] in
                return response.disruptions ?? []
            }
            .handleEvents(receiveOutput: { disruptions in
                Task { @MainActor in
                    MapDataService.shared.cacheColorsFromDisruptions(disruptions)
                }
            })
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    // MARK: - Itinerary (REST)

    func searchItinerary(
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D,
        date: Date = Date(),
        isArrival: Bool = false,
        forbiddenUris: [String] = [],
        isAccessible: Bool = false
    ) -> AnyPublisher<[Journey], Error> {
        let fromCoord = "\(from.longitude);\(from.latitude)"
        let toCoord = "\(to.longitude);\(to.latitude)"

        let dateStr = DateFormat.navitia.string(from: date)

        var components = URLComponents(string: "\(baseURL)/api/itinerary")!
        var queryItems = [
            URLQueryItem(name: "from", value: fromCoord),
            URLQueryItem(name: "to", value: toCoord),
            URLQueryItem(name: "datetime", value: dateStr),
            URLQueryItem(name: "datetime_represents", value: isArrival ? "arrival" : "departure"),
            URLQueryItem(name: "count", value: "5"),
            URLQueryItem(name: "depth", value: "3"),
        ]

        if isAccessible {
            queryItems.append(URLQueryItem(name: "traveler_type", value: "wheelchair"))
        }

        for uri in forbiddenUris {
            queryItems.append(URLQueryItem(name: "forbidden_uris[]", value: uri))
        }

        components.queryItems = queryItems

        guard let url = components.url else {
            return Fail(error: URLError(.badURL)).eraseToAnyPublisher()
        }

        print("📡 [Server] Itinerary: \(url.absoluteString)")

        return session.dataTaskPublisher(for: url)
            .map(\.data)
            .decode(type: ItineraryResponse.self, decoder: JSONDecoder())
            .map(\.journeys)
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    // Cache pour l'état des ascenseurs (stationId: (status, timestamp))
    // 3 fois par jour = toutes les 8 heures maximum.
    struct CacheEntry: Codable {
        let status: ElevatorStatus
        let timestamp: Date
    }
    
    private func getCachedElevatorStatus(for stationId: String) -> ElevatorStatus? {
        guard let data = UserDefaults.standard.data(forKey: "elevator_cache_\(stationId)"),
              let entry = try? JSONDecoder().decode(CacheEntry.self, from: data) else {
            return nil
        }
        
        // 8 heures = 28800 secondes
        if Date().timeIntervalSince(entry.timestamp) < 28800 {
            print("💾 [Server] Utilisation du cache pour les ascenseurs de \(stationId)")
            return entry.status
        }
        return nil
    }
    
    private func cacheElevatorStatus(_ status: ElevatorStatus, for stationId: String) {
        let entry = CacheEntry(status: status, timestamp: Date())
        if let data = try? JSONEncoder().encode(entry) {
            UserDefaults.standard.set(data, forKey: "elevator_cache_\(stationId)")
        }
    }
    
    func fetchElevatorStatus(for station: MapStation) -> AnyPublisher<ElevatorStatus, Never> {
        let stopArea = station.platforms.first(where: { !$0.stopAreaId.isEmpty })?.stopAreaId ?? ""
        return fetchElevatorStatus(
            for: station.id,
            name: station.name,
            stopAreaId: stopArea,
            coordinate: station.coordinate
        )
    }

    func fetchElevatorStatus(for stationId: String) -> AnyPublisher<ElevatorStatus, Never> {
        return fetchElevatorStatus(for: stationId, name: nil, stopAreaId: nil, coordinate: nil)
    }

    func fetchElevatorStatus(
        for stationId: String,
        name: String? = nil,
        stopAreaId: String? = nil,
        coordinate: CLLocationCoordinate2D? = nil
    ) -> AnyPublisher<ElevatorStatus, Never> {
        if let cached = getCachedElevatorStatus(for: stationId) {
            return Just(cached).eraseToAnyPublisher()
        }
        
        guard let encodedId = stationId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            let fallback = ElevatorStatus(status: "error", hasEquipments: false, stationName: nil, lastUpdate: nil, elevators: EquipmentCount(functional: 0, total: 0), escalators: EquipmentCount(functional: 0, total: 0))
            return Just(fallback).eraseToAnyPublisher()
        }
        
        var components = URLComponents(string: "\(baseURL)/api/elevators/\(encodedId)")
        var queryItems: [URLQueryItem] = []
        if let name = name, !name.isEmpty {
            queryItems.append(URLQueryItem(name: "name", value: name))
        }
        if let stopAreaId = stopAreaId, !stopAreaId.isEmpty {
            queryItems.append(URLQueryItem(name: "stopAreaId", value: stopAreaId))
        }
        if let coord = coordinate {
            queryItems.append(URLQueryItem(name: "lat", value: String(format: "%.6f", coord.latitude)))
            queryItems.append(URLQueryItem(name: "lon", value: String(format: "%.6f", coord.longitude)))
        }
        if !queryItems.isEmpty {
            components?.queryItems = queryItems
        }
        
        guard let url = components?.url else {
            let fallback = ElevatorStatus(status: "error", hasEquipments: false, stationName: nil, lastUpdate: nil, elevators: EquipmentCount(functional: 0, total: 0), escalators: EquipmentCount(functional: 0, total: 0))
            return Just(fallback).eraseToAnyPublisher()
        }
        
        print("📡 [Server] Elevators REST: \(url.absoluteString)")
        
        return session.dataTaskPublisher(for: url)
            .map { $0.data }
            .decode(type: ElevatorStatus.self, decoder: JSONDecoder())
            .handleEvents(receiveOutput: { [weak self] status in
                self?.cacheElevatorStatus(status, for: stationId)
            })
            .replaceError(with: ElevatorStatus(status: "error", hasEquipments: false, stationName: nil, lastUpdate: nil, elevators: EquipmentCount(functional: 0, total: 0), escalators: EquipmentCount(functional: 0, total: 0)))
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }
}

struct ElevatorDetail: Codable, Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let name: String
    let situation: String
    let direction: String
    let status: String
    let isAvailable: Bool
    let reason: String
    let lastUpdate: String
    let mode: String?
}

struct ElevatorStatus: Codable, Equatable, Sendable {
    let status: String
    let hasEquipments: Bool
    let stationName: String?
    let lastUpdate: String?
    let elevators: EquipmentCount
    let escalators: EquipmentCount
}

struct EquipmentCount: Codable, Equatable, Sendable {
    let functional: Int
    let total: Int
    let details: [ElevatorDetail]?

    init(functional: Int, total: Int, details: [ElevatorDetail]? = nil) {
        self.functional = functional
        self.total = total
        self.details = details
    }
}

// MARK: - Modèles WebSocket

nonisolated struct WebSocketMessage: Decodable, Sendable {
    let type: String
    let timestamp: String?
    let data: ServerResponse?
}

/// Réponse serveur pour les infos trafic ou départs
nonisolated struct ServerResponse: Decodable, Sendable {
    let disruptions: [Disruption]?
    let departures: [Departure]?
}

// MARK: - Notification pour le push trafic

extension Notification.Name {
    static let flowServerTrafficUpdate = Notification.Name("flowServerTrafficUpdate")
    static let flowServerDepartureUpdate = Notification.Name("flowServerDepartureUpdate")
    static let flowServerStationUpdate = Notification.Name("flowServerStationUpdate")
}

// MARK: - Multi-Villes & SNCF (REST)

nonisolated struct ServerRegionalDepartureDTO: Codable, Sendable {
    let id: String
    let routeId: String
    let lineCode: String
    let direction: String
    let departureTime: String
    let baseDepartureTime: String?
    let delayMinutes: Int?
    let isCancelled: Bool
    let realtimeStatus: String?
    let platform: String?
    let trainNumber: String?
    let network: String
    let mode: String
    let colorHex: String?
    let textColorHex: String?
    let source: String

    enum CodingKeys: String, CodingKey {
        case id
        case routeId = "route_id"
        case lineCode = "line_code"
        case direction
        case departureTime = "departure_time"
        case baseDepartureTime = "base_departure_time"
        case delayMinutes = "delay_minutes"
        case isCancelled = "is_cancelled"
        case realtimeStatus = "realtime_status"
        case platform
        case trainNumber = "train_number"
        case network
        case mode
        case colorHex = "color_hex"
        case textColorHex = "text_color_hex"
        case source
    }
}

nonisolated struct ServerRegionalDeparturesResponse: Codable, Sendable {
    let departures: [ServerRegionalDepartureDTO]
}

nonisolated struct ServerRegionalAlertDTO: Codable, Sendable {
    let id: String
    let routeIds: [String]
    let lineCodes: [String]
    let title: String
    let message: String
    let severity: String
    let effect: String
    let source: String

    enum CodingKeys: String, CodingKey {
        case id
        case routeIds = "route_ids"
        case lineCodes = "line_codes"
        case title
        case message
        case severity
        case effect
        case source
    }
}

nonisolated struct ServerRegionalTrafficResponse: Codable, Sendable {
    let city: String
    let alerts: [ServerRegionalAlertDTO]
}

extension FlowServerService {
    func fetchRegionalDepartures(
        city: FlowCityId,
        stopIds: [String],
        stationName: String?
    ) async -> [ServerRegionalDepartureDTO]? {
        guard isEnabled, !stopIds.isEmpty else { return nil }
        guard var components = URLComponents(string: "\(baseURL)/api/regional/\(city.rawValue)/departures") else {
            return nil
        }
        var items = [URLQueryItem(name: "stop_ids", value: stopIds.joined(separator: ","))]
        if let stationName, !stationName.isEmpty {
            items.append(URLQueryItem(name: "station_name", value: stationName))
        }
        components.queryItems = items
        guard let url = components.url else { return nil }

        var req = URLRequest(url: url)
        req.timeoutInterval = 7.0
        let urlSession = session
        return await Task.detached(priority: .userInitiated) {
            do {
                let (data, resp) = try await urlSession.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    return nil
                }
                let decoded = try JSONDecoder().decode(ServerRegionalDeparturesResponse.self, from: data)
                return decoded.departures
            } catch {
                return nil
            }
        }.value
    }

    func fetchRegionalTraffic(city: FlowCityId) async -> [ServerRegionalAlertDTO]? {
        guard isEnabled else { return nil }
        guard let url = URL(string: "\(baseURL)/api/regional/\(city.rawValue)/traffic") else { return nil }

        var req = URLRequest(url: url)
        req.timeoutInterval = 7.0
        let urlSession = session
        return await Task.detached(priority: .userInitiated) {
            do {
                let (data, resp) = try await urlSession.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    return nil
                }
                let decoded = try JSONDecoder().decode(ServerRegionalTrafficResponse.self, from: data)
                return decoded.alerts
            } catch {
                return nil
            }
        }.value
    }

    func fetchSNCFDepartures(uic: String) async -> [ServerRegionalDepartureDTO]? {
        guard isEnabled else { return nil }
        guard let encoded = uic.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(baseURL)/api/sncf/departures/\(encoded)") else {
            return nil
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 8.0
        let urlSession = session
        return await Task.detached(priority: .userInitiated) {
            do {
                let (data, resp) = try await urlSession.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    return nil
                }
                let decoded = try JSONDecoder().decode(ServerRegionalDeparturesResponse.self, from: data)
                return decoded.departures
            } catch {
                return nil
            }
        }.value
    }

    func fetchVehicleJourney(id: String, force: Bool = false) async -> VehicleJourneyResponse? {
        guard isEnabled else { return nil }
        guard let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(baseURL)/api/vehicle-journey/\(encoded)\(force ? "?force=true" : "")") else {
            return nil
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 8.0
        let urlSession = session
        return await Task.detached(priority: .userInitiated) {
            do {
                let (data, resp) = try await urlSession.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    return nil
                }
                return try JSONDecoder().decode(VehicleJourneyResponse.self, from: data)
            } catch {
                return nil
            }
        }.value
    }

    static func liveTrainsEndpointURL(
        baseURL: String,
        simulate: Bool,
        since: UInt64? = nil,
        epoch: String? = nil
    ) -> URL? {
        guard var components = URLComponents(string: "\(baseURL)/api/live-trains") else {
            return nil
        }
        var items: [URLQueryItem] = []
        if simulate {
            items.append(URLQueryItem(name: "simulate", value: "true"))
        }
        if let since {
            items.append(URLQueryItem(name: "since", value: String(since)))
        }
        if let epoch, !epoch.isEmpty {
            items.append(URLQueryItem(name: "epoch", value: epoch))
        }
        if !items.isEmpty {
            components.queryItems = items
        }
        return components.url
    }

    func fetchLiveTrains(
        simulate: Bool = false,
        since: UInt64? = nil,
        epoch: String? = nil
    ) async -> ServerLiveTrainsResponse? {
        guard isEnabled else { return nil }
        guard let url = Self.liveTrainsEndpointURL(baseURL: baseURL, simulate: simulate, since: since, epoch: epoch) else {
            return nil
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 10.0
        let urlSession = session
        return await Task.detached(priority: .userInitiated) {
            do {
                let (data, resp) = try await urlSession.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                    print("⚠️ [Server] /api/live-trains HTTP \(code)")
                    return nil
                }
                return try JSONDecoder().decode(ServerLiveTrainsResponse.self, from: data)
            } catch {
                print("❌ [Server] /api/live-trains decode/network error: \(error)")
                return nil
            }
        }.value
    }

    func fetchRegionalLiveTrains(city: FlowCityId) async -> ServerLiveTrainsResponse? {
        guard isEnabled, city != .paris else { return nil }
        guard let url = URL(string: "\(baseURL)/api/regional/\(city.rawValue)/live-trains") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10.0
        let urlSession = session
        return await Task.detached(priority: .userInitiated) {
            do {
                let (data, resp) = try await urlSession.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                    print("⚠️ [Server] /api/regional/\(city.rawValue)/live-trains HTTP \(code)")
                    return nil
                }
                return try JSONDecoder().decode(ServerLiveTrainsResponse.self, from: data)
            } catch {
                print("❌ [Server] /api/regional/\(city.rawValue)/live-trains decode/network error: \(error)")
                return nil
            }
        }.value
    }

    func fetchSNCFLiveTrains() async -> ServerLiveTrainsResponse? {
        guard isEnabled else { return nil }
        guard let url = URL(string: "\(baseURL)/api/sncf/live-trains") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12.0
        let urlSession = session
        return await Task.detached(priority: .userInitiated) {
            do {
                let (data, resp) = try await urlSession.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                    print("⚠️ [Server] /api/sncf/live-trains HTTP \(code)")
                    return nil
                }
                return try JSONDecoder().decode(ServerLiveTrainsResponse.self, from: data)
            } catch {
                print("❌ [Server] /api/sncf/live-trains decode/network error: \(error)")
                return nil
            }
        }.value
    }
}

nonisolated struct ServerLiveTrainsDeltaEnvelope: Decodable, Sendable {
    let type: String
    let data: ServerLiveTrainsResponse
}

nonisolated struct ServerLiveTrainsResponse: Decodable, Sendable {
    let mode: String?
    let epoch: String?
    let version: UInt64?
    let baseVersion: UInt64?
    let updatedAt: UInt64?
    let trains: [ServerLiveTrainDTO]?
    let added: [ServerLiveTrainDTO]?
    let updated: [ServerLiveTrainDTO]?
    let removed: [String]?

    init(
        mode: String? = nil,
        epoch: String? = nil,
        version: UInt64? = nil,
        baseVersion: UInt64? = nil,
        updatedAt: UInt64? = nil,
        trains: [ServerLiveTrainDTO]? = nil,
        added: [ServerLiveTrainDTO]? = nil,
        updated: [ServerLiveTrainDTO]? = nil,
        removed: [String]? = nil
    ) {
        self.mode = mode
        self.epoch = epoch
        self.version = version
        self.baseVersion = baseVersion
        self.updatedAt = updatedAt
        self.trains = trains
        self.added = added
        self.updated = updated
        self.removed = removed
    }

    enum CodingKeys: String, CodingKey {
        case mode
        case epoch
        case version
        case baseVersion = "base_version"
        case updatedAt = "updated_at"
        case trains
        case added
        case updated
        case removed
    }
}

nonisolated struct ServerLiveTrainDTO: Decodable, Sendable, Identifiable {
    let id: String
    let vehicleJourneyId: String
    let lineCode: String
    let transportType: String
    let colorHex: String
    let missionCode: String?
    let originName: String
    let terminusName: String
    let departureTime: String?
    let arrivalTime: String?
    let theoreticalArrivalTime: String?
    let expiresAtMs: UInt64?
    let dataSource: String?
    let stops: [VehicleJourneyStop]

    init(
        id: String,
        vehicleJourneyId: String,
        lineCode: String,
        transportType: String,
        colorHex: String,
        missionCode: String?,
        originName: String,
        terminusName: String,
        departureTime: String? = nil,
        arrivalTime: String? = nil,
        theoreticalArrivalTime: String? = nil,
        expiresAtMs: UInt64? = nil,
        dataSource: String? = nil,
        stops: [VehicleJourneyStop]
    ) {
        self.id = id
        self.vehicleJourneyId = vehicleJourneyId
        self.lineCode = lineCode
        self.transportType = transportType
        self.colorHex = colorHex
        self.missionCode = missionCode
        self.originName = originName
        self.terminusName = terminusName
        self.departureTime = departureTime
        self.arrivalTime = arrivalTime
        self.theoreticalArrivalTime = theoreticalArrivalTime
        self.expiresAtMs = expiresAtMs
        self.dataSource = dataSource
        self.stops = stops
    }

    enum CodingKeys: String, CodingKey {
        case id
        case vehicleJourneyId = "vehicle_journey_id"
        case lineCode = "line_code"
        case transportType = "transport_type"
        case colorHex = "color_hex"
        case missionCode = "mission_code"
        case originName = "origin_name"
        case terminusName = "terminus_name"
        case departureTime = "departure_time"
        case arrivalTime = "arrival_time"
        case theoreticalArrivalTime = "theoretical_arrival_time"
        case expiresAtMs = "expires_at_ms"
        case dataSource = "data_source"
        case stops
    }
}
