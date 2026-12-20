import CoreLocation
import Foundation
import SwiftUI

/// Composition estimée ou confirmée d'un train / véhicule.
nonisolated enum VehicleComposition: String, Sendable, Equatable, Codable {
    /// Rame simple (US / train court) — représentée par 1 blob.
    case singleUnit
    /// Rame double (UM2 / train long) — représentée par 2 blobs reliés.
    case doubleUnit
    /// Composition inconnue — affichée par défaut en 1 blob jusqu'à confirmation éventuelle.
    case unknown

    var displayLabel: String {
        switch self {
        case .singleUnit: return "Train court (1 rame)"
        case .doubleUnit: return "Train long (2 rames)"
        case .unknown: return "Composition non précisée"
        }
    }
}

/// Origine de l'estimation de position du véhicule.
nonisolated enum LiveVehicleDataSource: String, Sendable, Equatable, Codable {
    /// Position estimée par interpolation horaire locale (`transit_schedule.bin`).
    case scheduleEstimated
    /// Position / mission recalée en temps réel via SIRI Lite ou prochains départs.
    case siriRealTimeCalibrated

    var badgeTitle: String {
        switch self {
        case .scheduleEstimated: return "Horaire théorique"
        case .siriRealTimeCalibrated: return "Recalé temps réel"
        }
    }
}

/// Étape d'un arrêt sur la course d'un véhicule suivi.
nonisolated struct LiveVehicleStopProgress: Identifiable, Sendable, Equatable {
    let id: Int32
    let stopName: String
    let coordinate: CLLocationCoordinate2D
    let scheduledTimeSeconds: Int32
    let arrivalDate: Date?
    let estimatedDate: Date
    let isPassed: Bool
    let isNextStop: Bool
    let baseScheduledDate: Date?
    let delayMinutes: Int
    let isCancelled: Bool
    let isRealTime: Bool

    init(
        id: Int32,
        stopName: String,
        coordinate: CLLocationCoordinate2D,
        scheduledTimeSeconds: Int32,
        arrivalDate: Date? = nil,
        estimatedDate: Date,
        isPassed: Bool,
        isNextStop: Bool,
        baseScheduledDate: Date? = nil,
        delayMinutes: Int = 0,
        isCancelled: Bool = false,
        isRealTime: Bool = false
    ) {
        self.id = id
        self.stopName = stopName
        self.coordinate = coordinate
        self.scheduledTimeSeconds = scheduledTimeSeconds
        self.arrivalDate = arrivalDate
        self.estimatedDate = estimatedDate
        self.isPassed = isPassed
        self.isNextStop = isNextStop
        self.baseScheduledDate = baseScheduledDate
        self.delayMinutes = delayMinutes
        self.isCancelled = isCancelled
        self.isRealTime = isRealTime
    }

    static func == (lhs: LiveVehicleStopProgress, rhs: LiveVehicleStopProgress) -> Bool {
        lhs.id == rhs.id
            && lhs.stopName == rhs.stopName
            && lhs.coordinate.latitude == rhs.coordinate.latitude
            && lhs.coordinate.longitude == rhs.coordinate.longitude
            && lhs.scheduledTimeSeconds == rhs.scheduledTimeSeconds
            && lhs.arrivalDate == rhs.arrivalDate
            && lhs.estimatedDate == rhs.estimatedDate
            && lhs.isPassed == rhs.isPassed
            && lhs.isNextStop == rhs.isNextStop
            && lhs.baseScheduledDate == rhs.baseScheduledDate
            && lhs.delayMinutes == rhs.delayMinutes
            && lhs.isCancelled == rhs.isCancelled
            && lhs.isRealTime == rhs.isRealTime
    }
}

/// Représentation temps réel estimée d'un train, métro, tramway, câble ou bus sur la carte.
nonisolated struct LiveVehicle: Identifiable, Sendable, Equatable {
    let id: String
    let tripId: Int32?
    let lineCode: String
    let lineDisplayName: String
    let transportType: TransportType
    let colorHex: String

    let coordinate: CLLocationCoordinate2D
    let bearingDegrees: Double
    let curveCoordinates: [CLLocationCoordinate2D]
    let trailingCoordinate: CLLocationCoordinate2D?
    let trailingBearingDegrees: Double?
    let trailingCurveCoordinates: [CLLocationCoordinate2D]

    var originName: String
    var terminusName: String
    let previousStopName: String
    let nextStopName: String
    let segmentProgress: Double
    let secondsToNextStop: Int
    let estimatedSpeedKmh: Int?
    let isAtStation: Bool
    let departureSecondsRemaining: Int?
    let nextStopDwellSeconds: Int?

    var composition: VehicleComposition
    var dataSource: LiveVehicleDataSource
    var missionCode: String?
    var platformName: String?
    var delaySeconds: Int?
    let rollingStockSummary: String?

    /// Coordonnées ordonnées du trajet complet de la mission (si connues) pour mise en surbrillance éventuelle.
    let busLineHintId: String?
    var vehicleJourneyId: String?
    var cityId: FlowCityId = .paris

    init(
        id: String,
        tripId: Int32? = nil,
        lineCode: String,
        lineDisplayName: String,
        transportType: TransportType,
        colorHex: String,
        coordinate: CLLocationCoordinate2D,
        bearingDegrees: Double,
        curveCoordinates: [CLLocationCoordinate2D] = [],
        trailingCoordinate: CLLocationCoordinate2D? = nil,
        trailingBearingDegrees: Double? = nil,
        trailingCurveCoordinates: [CLLocationCoordinate2D] = [],
        originName: String,
        terminusName: String,
        previousStopName: String,
        nextStopName: String,
        segmentProgress: Double,
        secondsToNextStop: Int,
        estimatedSpeedKmh: Int? = nil,
        isAtStation: Bool = false,
        departureSecondsRemaining: Int? = nil,
        nextStopDwellSeconds: Int? = nil,
        composition: VehicleComposition = .unknown,
        dataSource: LiveVehicleDataSource = .scheduleEstimated,
        missionCode: String? = nil,
        platformName: String? = nil,
        delaySeconds: Int? = nil,
        rollingStockSummary: String? = nil,
        busLineHintId: String? = nil,
        vehicleJourneyId: String? = nil,
        cityId: FlowCityId = .paris
    ) {
        self.id = id
        self.tripId = tripId
        self.lineCode = lineCode
        self.lineDisplayName = lineDisplayName
        self.transportType = transportType
        self.colorHex = colorHex
        self.coordinate = coordinate
        self.bearingDegrees = bearingDegrees
        self.curveCoordinates = curveCoordinates
        self.trailingCoordinate = trailingCoordinate
        self.trailingBearingDegrees = trailingBearingDegrees
        self.trailingCurveCoordinates = trailingCurveCoordinates
        self.originName = originName
        self.terminusName = terminusName
        self.previousStopName = previousStopName
        self.nextStopName = nextStopName
        self.segmentProgress = segmentProgress
        self.secondsToNextStop = secondsToNextStop
        self.estimatedSpeedKmh = estimatedSpeedKmh
        self.isAtStation = isAtStation
        self.departureSecondsRemaining = departureSecondsRemaining
        self.nextStopDwellSeconds = nextStopDwellSeconds
        self.composition = composition
        self.dataSource = dataSource
        self.missionCode = missionCode
        self.platformName = platformName
        self.delaySeconds = delaySeconds
        self.rollingStockSummary = rollingStockSummary
        self.busLineHintId = busLineHintId
        self.vehicleJourneyId = vehicleJourneyId
        self.cityId = cityId
    }

    static func == (lhs: LiveVehicle, rhs: LiveVehicle) -> Bool {
        lhs.id == rhs.id
            && lhs.tripId == rhs.tripId
            && lhs.lineCode == rhs.lineCode
            && lhs.lineDisplayName == rhs.lineDisplayName
            && lhs.transportType == rhs.transportType
            && lhs.colorHex == rhs.colorHex
            && lhs.coordinate.latitude == rhs.coordinate.latitude
            && lhs.coordinate.longitude == rhs.coordinate.longitude
            && lhs.bearingDegrees == rhs.bearingDegrees
            && lhs.curveCoordinates.count == rhs.curveCoordinates.count
            && lhs.trailingCoordinate?.latitude == rhs.trailingCoordinate?.latitude
            && lhs.trailingCoordinate?.longitude == rhs.trailingCoordinate?.longitude
            && lhs.trailingBearingDegrees == rhs.trailingBearingDegrees
            && lhs.trailingCurveCoordinates.count == rhs.trailingCurveCoordinates.count
            && lhs.originName == rhs.originName
            && lhs.terminusName == rhs.terminusName
            && lhs.previousStopName == rhs.previousStopName
            && lhs.nextStopName == rhs.nextStopName
            && lhs.segmentProgress == rhs.segmentProgress
            && lhs.secondsToNextStop == rhs.secondsToNextStop
            && lhs.estimatedSpeedKmh == rhs.estimatedSpeedKmh
            && lhs.isAtStation == rhs.isAtStation
            && lhs.departureSecondsRemaining == rhs.departureSecondsRemaining
            && lhs.nextStopDwellSeconds == rhs.nextStopDwellSeconds
            && lhs.composition == rhs.composition
            && lhs.dataSource == rhs.dataSource
            && lhs.missionCode == rhs.missionCode
            && lhs.platformName == rhs.platformName
            && lhs.delaySeconds == rhs.delaySeconds
            && lhs.rollingStockSummary == rhs.rollingStockSummary
            && lhs.busLineHintId == rhs.busLineHintId
            && lhs.vehicleJourneyId == rhs.vehicleJourneyId
            && lhs.cityId == rhs.cityId
    }

    /// Formate un statut précis pour le départ à quai, l'approche, la circulation ou le stationnement.
    static func formatStationStatusPhrase(
        segmentProgress: Double,
        isAtStation: Bool,
        previousStopName: String,
        nextStopName: String,
        departureSecondsRemaining: Int? = nil,
        nextStopDwellSeconds: Int? = nil
    ) -> String {
        if isAtStation {
            if segmentProgress < 0.25 {
                if let depRem = departureSecondsRemaining, depRem > 2 {
                    return "À quai à \(previousStopName) • Départ dans \(depRem) s"
                }
                return "Départ imminent de \(previousStopName)"
            }
            if let dwell = nextStopDwellSeconds, dwell > 0 {
                return "À quai à \(nextStopName) • Arrêt ~\(dwell) s"
            }
            return "À quai à \(nextStopName)"
        }
        if segmentProgress >= 0.78 {
            return "En approche de \(nextStopName)"
        }
        if segmentProgress <= 0.14 {
            return "Départ de \(previousStopName)"
        }
        return "Entre \(previousStopName) et \(nextStopName)"
    }

    /// Résumé lisible du statut instantané entre deux arrêts.
    var liveStatusPhrase: String {
        Self.formatStationStatusPhrase(
            segmentProgress: segmentProgress,
            isAtStation: isAtStation,
            previousStopName: previousStopName,
            nextStopName: nextStopName,
            departureSecondsRemaining: departureSecondsRemaining,
            nextStopDwellSeconds: nextStopDwellSeconds
        )
    }
}

/// Détail complet d'une course sélectionnée pour la fiche temps réel.
nonisolated struct LiveVehicleTripDetail: Sendable, Equatable {
    let vehicle: LiveVehicle
    let stops: [LiveVehicleStopProgress]
    let currentSegmentIndex: Int
    let remainingStopsCount: Int
    let remainingMinutesToTerminus: Int
}

/// Référentiel local du matériel roulant habituel par ligne d'Île-de-France.
nonisolated enum RollingStockCatalog {
    /// Retourne une description honnête du matériel habituellement engagé sur la ligne, sans inventer un nombre de voitures fixe si la série varie.
    static func summary(forLineCode code: String, type: TransportType) -> String? {
        let clean = code
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .replacingOccurrences(of: "RER ", with: "")
            .replacingOccurrences(of: "MÉTRO ", with: "")
            .replacingOccurrences(of: "METRO ", with: "")
            .replacingOccurrences(of: "TRANSILIEN ", with: "")
            .replacingOccurrences(of: "TRAIN ", with: "")

        switch type {
        case .rer:
            switch clean {
            case "A": return "MI09 / MI2N (2 niveaux)"
            case "B": return "MI79 / MI84"
            case "C": return "Z2N (4 à 6 voitures / rame)"
            case "D": return "Z2N / RER NG"
            case "E": return "RER NG / Francilien"
            default: return nil
            }
        case .transilien, .train:
            switch clean {
            case "H", "K", "L": return "Francilien (Z50000)"
            case "J": return "Francilien / VB2N"
            case "N": return "Regio 2N / Z2N"
            case "P": return "Francilien / Z2N / B82500"
            case "R": return "Regio 2N"
            case "U": return "Z8800 (2 niveaux)"
            case "V": return "Z2N"
            default: return nil
            }
        case .metro:
            let mCode = clean.hasPrefix("M") ? String(clean.dropFirst()) : clean
            switch mCode {
            case "1": return "MP05 (automatique sur pneus)"
            case "2": return "MF01"
            case "3": return "MF67"
            case "3BIS": return "MF67"
            case "4": return "MP14 / MP05 / MP89 (automatique)"
            case "5": return "MF01"
            case "6": return "MP89 / MP73 (sur pneus)"
            case "7", "7BIS": return "MF77 / MF88"
            case "8": return "MF77"
            case "9": return "MF01"
            case "10": return "MF67 / MF19"
            case "11": return "MP14 (sur pneus)"
            case "12": return "MF67"
            case "13": return "MF77"
            case "14": return "MP14 (automatique sur pneus)"
            case "15", "16", "17", "18": return "Grand Paris Express (automatique)"
            default: return nil
            }
        case .tram:
            let tCode = clean.hasPrefix("T") ? clean : "T\(clean)"
            switch tCode {
            case "T1", "T2", "T3A", "T3B", "T7", "T8": return "Citadis fer"
            case "T4", "T11", "T12", "T13", "T14": return "Tram-train"
            case "T5", "T6": return "Translohr sur pneus"
            case "T9", "T10": return "Citadis X05"
            default: return "Rame tramway"
            }
        case .cable:
            return "Télécabine urbaine (C1)"
        case .bus:
            return "Bus urbain / articulé"
        }
    }
}

/// Référentiel des codes missions RER et Transilien (ex. ROPO, JUJU, TAXE, VICK, ELBA) et de leurs itinéraires.
nonisolated enum MissionCodeCatalog {
    /// Retourne un code mission à 4 lettres pour un RER ou Transilien selon la ligne et la destination/origine.
    static func missionCode(
        forLine code: String,
        type: TransportType,
        originName: String,
        terminusName: String
    ) -> String? {
        guard type == .rer || type == .transilien || type == .train else { return nil }
        let line = normalizedLineKey(code)
        let dest = canonical(terminusName)
        let orig = canonical(originName)

        switch line {
        case "A":
            if dest.contains("cergy") { return "UPAC" }
            if dest.contains("poissy") { return "QYAN" }
            if dest.contains("saint germain") || dest.contains("st germain") { return "ZEBU" }
            if dest.contains("boissy") { return "NELY" }
            if dest.contains("marne") || dest.contains("chessy") { return "QBIK" }
            if dest.contains("rueil") { return "YCAR" }
            if dest.contains("torcy") { return "ODET" }
        case "B":
            if dest.contains("cdg") || dest.contains("charles de gaulle") || dest.contains("aeroport") { return "EFLA" }
            if dest.contains("mitry") { return "ILOT" }
            if dest.contains("robinson") { return "KALI" }
            if dest.contains("remy") || dest.contains("chevreuse") { return "PITU" }
            if dest.contains("massy") { return "LARA" }
        case "C":
            if dest.contains("pontoise") { return "NORA" }
            if dest.contains("massy") { return "MONA" }
            if dest.contains("versailles chateau") { return "VICK" }
            if dest.contains("juvisy") { return "JILL" }
            if dest.contains("saint quentin") || dest.contains("st quentin") { return "SARA" }
            if dest.contains("etampes") { return "ELBA" }
            if dest.contains("invalides") { return "CIME" }
            if dest.contains("dourdan") { return "DEBA" }
            if dest.contains("montigny") { return "GOTA" }
            if dest.contains("austerlitz") { return "LARA" }
        case "D":
            if dest.contains("creil") { return "SOVA" }
            if dest.contains("orry") { return "LOPA" }
            if dest.contains("melun") {
                return orig.contains("creil") ? "ZUCO" : "ZACO"
            }
            if dest.contains("corbeil") { return "ROPO" }
            if dest.contains("malesherbes") { return "BUPE" }
            if dest.contains("juvisy") { return "JOVA" }
            if dest.contains("goussainville") { return "FACA" }
            if dest.contains("villiers le bel") { return "VUPE" }
            if dest.contains("chatelet") || dest.contains("paris") { return "DICA" }
        case "E":
            if dest.contains("nanterre") { return orig.contains("tournan") ? "TAXE" : "HOCI" }
            if dest.contains("chelles") { return "COHI" }
            if dest.contains("tournan") { return "TAVA" }
            if dest.contains("haussmann") || dest.contains("magenta") { return "HAVA" }
            if dest.contains("villiers") { return "VOHA" }
        case "H":
            if dest.contains("luzarches") { return "LOPA" }
            if dest.contains("persan") { return "POTA" }
            if dest.contains("pontoise") { return "OPOC" }
            if dest.contains("creil") { return "CREI" }
            if dest.contains("nord") { return "AREP" }
        case "J":
            if dest.contains("pontoise") { return "OPOC" }
            if dest.contains("conflans") { return "CONF" }
            if dest.contains("ermont") { return "ERMO" }
            if dest.contains("gisors") { return "GISO" }
            if dest.contains("vernon") { return "VERN" }
            if dest.contains("mantes") { return "MANT" }
            if dest.contains("lazare") { return "PEGE" }
        case "K":
            if dest.contains("crepy") { return "KREO" }
            if dest.contains("nord") { return "PARE" }
        case "L":
            if dest.contains("versailles") { return "VERI" }
            if dest.contains("saint nom") || dest.contains("st nom") { return "NOPE" }
            if dest.contains("cergy") { return "CEGY" }
            if dest.contains("lazare") { return "PALA" }
        case "N":
            if dest.contains("rambouillet") { return "RIVA" }
            if dest.contains("dreux") { return "DIRA" }
            if dest.contains("mantes") { return "MANT" }
            if dest.contains("montparnasse") { return "POMA" }
        case "P":
            if dest.contains("meaux") { return "MICI" }
            if dest.contains("coulommiers") { return "PITR" }
            if dest.contains("provins") { return "PIBE" }
            if dest.contains("chateau thierry") { return "ZIMO" }
            if dest.contains("ferte milon") { return "FERT" }
            if dest.contains("est") { return "PIMU" }
        case "R":
            if dest.contains("montargis") { return "GAMO" }
            if dest.contains("montereau") { return "KUMO" }
            if dest.contains("lyon") { return "POMA" }
        case "U":
            if dest.contains("verriere") { return "VERO" }
            if dest.contains("defense") { return "DEFI" }
        case "V":
            if dest.contains("versailles") { return "VEMA" }
            if dest.contains("massy") { return "MAVE" }
        default:
            break
        }
        return nil
    }

    /// Résumé lisible de la desserte associée à un code mission (affiché en détail train ou fiche gare).
    static func routeSummary(forMission missionCode: String, lineCode: String, type: TransportType) -> String? {
        guard type == .rer || type == .transilien || type == .train else { return nil }
        let code = missionCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard code.count >= 3 else { return nil }

        let knownDescriptions: [String: String] = [
            "JUJU": "Vers Juvisy",
            "JILL": "Vers Juvisy (via Paris)",
            "VICK": "Vers Versailles-Château",
            "CIME": "Vers Versailles / Paris",
            "ELBA": "Vers Saint-Martin d'Étampes",
            "SARA": "Vers Saint-Quentin-en-Yvelines",
            "DEBA": "Vers Dourdan-la-Forêt",
            "NORA": "Vers Pontoise (via Ermont)",
            "MONA": "Vers Massy-Palaiseau (via Orly)",
            "ROPO": "Vers Corbeil-Essonnes (omnibus)",
            "ZUCO": "Vers Melun (via Combs-la-Ville)",
            "ZACO": "Vers Melun (via Combs-la-Ville)",
            "BUPE": "Vers Malesherbes",
            "SOVA": "Vers Creil (omnibus)",
            "LOPA": "Vers Orry-la-Ville / Luzarches",
            "TAXE": "Vers Nanterre-La Folie (direct Est)",
            "TAVA": "Vers Tournan",
            "COHI": "Vers Chelles-Gournay",
            "HOCI": "Vers Nanterre / Haussmann",
            "UPAC": "Vers Cergy-Le Haut",
            "QYAN": "Vers Poissy",
            "ZEBU": "Vers Saint-Germain-en-Laye",
            "NELY": "Vers Boissy-Saint-Léger",
            "QBIK": "Vers Marne-la-Vallée Chessy",
            "EFLA": "Vers Aéroport CDG 2 TGV",
            "ILOT": "Vers Mitry-Claye",
            "KALI": "Vers Robinson",
            "PITU": "Vers Saint-Rémy-lès-Chevreuse",
            "KUMO": "Vers Montereau (direct Melun)",
            "GAMO": "Vers Montargis (direct Melun)",
            "POMA": "Vers Paris (direct)",
            "PIMU": "Vers Paris Gare de l'Est",
        ]
        if let exact = knownDescriptions[code] {
            return exact
        }

        let line = normalizedLineKey(lineCode)
        if line == "D", code.count == 4 {
            let second = code[code.index(after: code.startIndex)]
            if second == "O" { return "Omnibus" }
            if second == "A" { return "Semi-direct" }
            if second == "I" || second == "U" { return "Direct Paris–Villeneuve" }
        }
        return nil
    }

    private static func normalizedLineKey(_ code: String) -> String {
        code
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .replacingOccurrences(of: "RER ", with: "")
            .replacingOccurrences(of: "TRANSILIEN ", with: "")
            .replacingOccurrences(of: "TRAIN ", with: "")
    }

    private static func canonical(_ text: String) -> String {
        text
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "'", with: " ")
            .replacingOccurrences(of: "’", with: " ")
    }
}
