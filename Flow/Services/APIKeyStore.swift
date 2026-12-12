import Combine
import Foundation

/// Identifiants des clés développeur supportées par Flow (Open Data + APIs opérateurs).
nonisolated enum FlowAPIKeyIdentifier: String, CaseIterable, Identifiable, Sendable {
    case datagouv = "DATAGOUV_API_KEY"
    case sncf = "SNCF_API_KEY"
    case idfm = "IDFM_API_KEY"
    case tisseo = "TISSEO_API_KEY"
    case cts = "CTS_API_KEY"
    case tcl = "TCL_API_KEY"
    case star = "STAR_API_KEY"

    nonisolated var id: String { rawValue }

    nonisolated var title: String {
        switch self {
        case .datagouv: return "data.gouv.fr (OpenData)"
        case .sncf: return "SNCF API (Navitia)"
        case .idfm: return "Île-de-France Mobilités (PRIM)"
        case .tisseo: return "Tisséo Toulouse"
        case .cts: return "CTS Strasbourg"
        case .tcl: return "Grand Lyon • TCL"
        case .star: return "STAR Rennes"
        }
    }

    nonisolated var subtitle: String {
        switch self {
        case .datagouv: return "Optionnel • Flux transport.data.gouv.fr déjà actifs sans clé"
        case .sncf: return "Optionnel • Itinéraires nationaux & horaires Navitia (5 000 req/j)"
        case .idfm: return "Optionnel si FlowServer actif • Temps réel direct Paris/IDF"
        case .tisseo: return "Optionnel • API JSON v2 temps réel & perturbations Toulouse"
        case .cts: return "Recommandé pour Strasbourg • Temps réel SIRI-Lite (token Basic)"
        case .tcl: return "Optionnel • Flux SIRI/GTFS-RT Grand Lyon (compte Data Grand Lyon)"
        case .star: return "Optionnel • Quota étendu Explore API v2.1 Rennes"
        }
    }

    nonisolated var signupURLString: String {
        switch self {
        case .datagouv: return "https://www.data.gouv.fr/fr/admin/me/"
        case .sncf: return "https://numerique.sncf.com/startup/api/"
        case .idfm: return "https://prim.iledefrance-mobilites.fr/"
        case .tisseo: return "https://data.toulouse-metropole.fr/"
        case .cts: return "https://www.cts-strasbourg.eu/fr/open-data/"
        case .tcl: return "https://data.grandlyon.com/"
        case .star: return "https://data.explore.star.fr/"
        }
    }

    nonisolated var userDefaultsKey: String {
        switch self {
        case .idfm: return "idfm_api_key"
        default: return "flow_apikey_\(rawValue.lowercased())"
        }
    }
}

final class APIKeyStore: ObservableObject {
    static let shared = APIKeyStore()
    private static let appGroupSuite = "group.AntoineBleuze.Flow"

    @Published private(set) var revision: Int = 0

    private let defaults: UserDefaults
    private let plistSecrets: [String: String]

    private init() {
        self.defaults = UserDefaults(suiteName: Self.appGroupSuite) ?? .standard
        if let path = Bundle.main.path(forResource: "Secrets", ofType: "plist"),
           let dict = NSDictionary(contentsOfFile: path) as? [String: Any] {
            var parsed: [String: String] = [:]
            for (k, v) in dict {
                if let str = v as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    parsed[k] = str.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            self.plistSecrets = parsed
        } else {
            self.plistSecrets = [:]
        }
    }

    func key(for identifier: FlowAPIKeyIdentifier) -> String {
        // Les appels directs IDFM depuis l'appareil sont désactivés : seul FlowServer interroge l'API IDFM.
        if identifier == .idfm {
            return ""
        }
        if let envValue = ProcessInfo.processInfo.environment[identifier.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envValue.isEmpty {
            return envValue
        }
        if let plistValue = plistSecrets[identifier.rawValue], !plistValue.isEmpty {
            return plistValue
        }
        if let stored = defaults.string(forKey: identifier.userDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !stored.isEmpty {
            return stored
        }
        if let stdStored = UserDefaults.standard.string(forKey: identifier.userDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !stdStored.isEmpty {
            return stdStored
        }
        return ""
    }

    func hasKey(for identifier: FlowAPIKeyIdentifier) -> Bool {
        !key(for: identifier).isEmpty
    }

    func setKey(_ value: String, for identifier: FlowAPIKeyIdentifier) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            defaults.removeObject(forKey: identifier.userDefaultsKey)
            UserDefaults.standard.removeObject(forKey: identifier.userDefaultsKey)
        } else {
            defaults.set(trimmed, forKey: identifier.userDefaultsKey)
            UserDefaults.standard.set(trimmed, forKey: identifier.userDefaultsKey)
        }
        if identifier == .idfm {
            IDFMService.shared.apiKey = key(for: .idfm)
        }
        revision += 1
    }
}
