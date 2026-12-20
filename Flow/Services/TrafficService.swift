import Combine
import Foundation
import SwiftUI

class TrafficService: ObservableObject {
    static let shared = TrafficService()

    @Published var lines: [TransportLine] = []
    @Published var isRefreshing: Bool = false
    @Published var lastUpdateTime: Date?
    private var cancellables = Set<AnyCancellable>()
    private var fetchCancellable: AnyCancellable?
    private var trafficProcessingTask: Task<Void, Never>?
    private var regionalTrafficTask: Task<Void, Never>?

    init() {
        // Initialiser avec les lignes par défaut (statut normal)
        self.lines = self.getAllLines()
        // Charger les infos trafic
        self.fetchTrafficInfo()

        // Écouter les mises à jour push depuis le WebSocket
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePushTrafficUpdate(_:)),
            name: .flowServerTrafficUpdate,
            object: nil
        )
    }

    /// Gérer une mise à jour push reçue via WebSocket hors du Main Thread.
    @objc private func handlePushTrafficUpdate(_ notification: Notification) {
        guard CityManager.shared.activeCity == .paris else { return }
        guard let disruptions = notification.userInfo?["disruptions"] as? [Disruption] else {
            return
        }
        print("📥 [Push] Mise à jour trafic reçue: \(disruptions.count) perturbations")
        scheduleBackgroundLinesUpdate(with: disruptions, markRefreshComplete: false)
    }

    func reloadForCity(_ city: FlowCityId) {
        trafficProcessingTask?.cancel()
        trafficProcessingTask = nil
        regionalTrafficTask?.cancel()
        regionalTrafficTask = nil
        fetchCancellable?.cancel()
        fetchCancellable = nil
        self.lines = getAllLines()
        self.lastUpdateTime = nil
        self.isRefreshing = false
        self.fetchTrafficInfo()
    }

    /// Rafraîchir manuellement les informations de trafic
    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true

        // Recharger les données (updateLines() réinitialisera les lignes)
        self.fetchTrafficInfo()
    }

    func fetchTrafficInfo() {
        let activeCity = CityManager.shared.activeCity
        if activeCity != .paris {
            isRefreshing = true
            regionalTrafficTask?.cancel()
            regionalTrafficTask = Task { @MainActor [weak self] in
                let regionalLines = await RegionalTransitService.shared.fetchTrafficLines(for: activeCity)
                guard let self, !Task.isCancelled, CityManager.shared.activeCity == activeCity else { return }
                if !regionalLines.isEmpty {
                    self.lines = regionalLines
                }
                self.lastUpdateTime = Date()
                self.isRefreshing = false
                TrafficWatchlistService.shared.evaluateTrafficUpdate(self.lines)
            }
            return
        }

        // Mode serveur : passer par FlowServer si activé
        if FlowServerService.shared.isEnabled {
            isRefreshing = true
            print("📡 [Server Mode] Traffic via FlowServer")
            fetchCancellable?.cancel()
            fetchCancellable = FlowServerService.shared.fetchTrafficInfo()
                .sink(
                    receiveCompletion: { [weak self] completion in
                        if case .failure(let error) = completion {
                            print("❌ [Server] Erreur trafic: \(error.localizedDescription)")
                            self?.isRefreshing = false
                        }
                    },
                    receiveValue: { [weak self] disruptions in
                        print("📦 [Server] \(disruptions.count) perturbations reçues")
                        self?.scheduleBackgroundLinesUpdate(with: disruptions, markRefreshComplete: true)
                    }
                )
            return
        }

        // Mode direct désactivé car l'utilisateur veut forcer le mode serveur
        self.isRefreshing = false
    }

    private func scheduleBackgroundLinesUpdate(with disruptions: [Disruption], markRefreshComplete: Bool) {
        trafficProcessingTask?.cancel()
        let baseLines = self.getAllLines()

        trafficProcessingTask = Task { @MainActor [weak self] in
            let updatedLines = await Task.detached(priority: .utility) {
                Self.computeUpdatedLines(baseLines: baseLines, disruptions: disruptions, now: Date())
            }.value
            guard let self, !Task.isCancelled else { return }
            self.lines = updatedLines
            self.lastUpdateTime = Date()
            if markRefreshComplete {
                self.isRefreshing = false
            }
            TrafficWatchlistService.shared.evaluateTrafficUpdate(updatedLines)
        }
    }

    /// Rafraîchit le trafic pour une tâche d'arrière-plan (`BGAppRefreshTask`) et attend la fin de l'évaluation.
    func refreshForBackgroundTask() async -> Bool {
        guard FlowServerService.shared.isEnabled else { return false }

        return await withCheckedContinuation { continuation in
            var cancellable: AnyCancellable?
            var didResume = false

            cancellable = FlowServerService.shared.fetchTrafficInfo()
                .sink(
                    receiveCompletion: { completion in
                        if case .failure(let error) = completion {
                            print("❌ [BGTask] Erreur trafic: \(error.localizedDescription)")
                            if !didResume {
                                didResume = true
                                continuation.resume(returning: false)
                            }
                        }
                        cancellable?.cancel()
                    },
                    receiveValue: { [weak self] disruptions in
                        guard let self else {
                            if !didResume {
                                didResume = true
                                continuation.resume(returning: false)
                            }
                            return
                        }
                        print("📦 [BGTask] \(disruptions.count) perturbations reçues")
                        let baseLines = self.getAllLines()
                        Task { @MainActor [weak self] in
                            let updatedLines = await Task.detached(priority: .utility) {
                                Self.computeUpdatedLines(baseLines: baseLines, disruptions: disruptions, now: Date())
                            }.value
                            if let self {
                                self.lines = updatedLines
                                self.lastUpdateTime = Date()
                                TrafficWatchlistService.shared.evaluateTrafficUpdate(updatedLines)
                            }
                            if !didResume {
                                didResume = true
                                continuation.resume(returning: true)
                            }
                        }
                        cancellable?.cancel()
                    }
                )
        }
    }

    /// Appel direct à l'API IDFM (sans passer par le serveur)
    private func fetchTrafficInfoDirect() {
        let apiKey = IDFMService.shared.apiKey
        print("🔑 API Key présente: \(!apiKey.isEmpty)")
        guard !apiKey.isEmpty else {
            print("❌ Pas de clé API!")
            isRefreshing = false
            return
        }

        // Modes à récupérer (Metro, RER, Tram, Transilien)
        let modes = [
            "physical_mode:Metro",
            "physical_mode:RapidTransit",
            "physical_mode:Tramway",
            "physical_mode:LocalTrain",
            "physical_mode:Bus",
        ]

        let group = DispatchGroup()
        var allDisruptions: [Disruption] = []
        let lock = NSLock()

        // Filtrer les perturbations depuis 24h
        let since = Calendar.current.date(byAdding: .hour, value: -24, to: Date())!
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd'T'HHmmss"
        dateFormatter.timeZone = TimeZone(identifier: "Europe/Paris")
        let sinceString = dateFormatter.string(from: since)

        print("📡 Démarrage de la récupération trafic pour \(modes.count) modes...")

        for mode in modes {
            group.enter()

            // Construction URL initiale pour ce mode
            let urlString =
                "https://prim.iledefrance-mobilites.fr/marketplace/v2/navitia/line_reports/physical_modes/\(mode)/line_reports?count=100&since=\(sinceString)"

            guard let url = URL(string: urlString) else {
                print("❌ URL invalide pour mode \(mode)")
                group.leave()
                continue
            }

            print("   ➡️ Fetching \(mode)...")

            // Appel récursif pour ce mode
            self.fetchModePages(url: url) { disruptions in
                lock.lock()
                allDisruptions.append(contentsOf: disruptions)
                lock.unlock()
                print("   ✅ Fin fetch \(mode): \(disruptions.count) perturbations")
                group.leave()
            }
        }

        group.notify(queue: .main) { [weak self] in
            print("📦 Tous les fetchs sont terminés. Total perturbations: \(allDisruptions.count)")
            self?.scheduleBackgroundLinesUpdate(with: allDisruptions, markRefreshComplete: true)
        }
    }

    private func fetchModePages(
        url: URL, accumulated: [Disruption] = [], completion: @escaping ([Disruption]) -> Void
    ) {
        let apiKey = IDFMService.shared.apiKey
        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "apiKey")

        URLSession.shared.dataTaskPublisher(for: request)
            .map { $0.data }
            .decode(type: LineReportResponse.self, decoder: JSONDecoder())
            .receive(on: DispatchQueue.main)
            .sink(
                receiveCompletion: { completionStatus in
                    if case .failure(let error) = completionStatus {
                        print(
                            "❌ Erreur fetch sur \(url.absoluteString): \(error.localizedDescription)"
                        )
                        // En cas d'erreur, on renvoie ce qu'on a déjà accumulé pour ne pas bloquer le groupe
                        completion(accumulated)
                    }
                },
                receiveValue: { [weak self] response in
                    var currentDisruptions = accumulated
                    if let newDisruptions = response.disruptions {
                        currentDisruptions.append(contentsOf: newDisruptions)
                    }

                    // Pagination
                    if let nextLink = response.links?.first(where: { $0.rel == "next" }),
                        let nextUrl = URL(string: nextLink.href)
                    {
                        // Page suivante
                        self?.fetchModePages(
                            url: nextUrl, accumulated: currentDisruptions, completion: completion)
                    } else {
                        // Fin de pagination
                        completion(currentDisruptions)
                    }
                }
            )
            .store(in: &cancellables)
    }

    func updateLines(with disruptions: [Disruption]) {
        let updatedLines = Self.computeUpdatedLines(baseLines: self.getAllLines(), disruptions: disruptions, now: Date())
        self.lines = updatedLines
        Task { @MainActor in
            TrafficWatchlistService.shared.evaluateTrafficUpdate(updatedLines)
        }
    }

    nonisolated static func computeUpdatedLines(
        baseLines: [TransportLine],
        disruptions: [Disruption],
        now: Date
    ) -> [TransportLine] {
        var updatedLines = baseLines
        var formattedMessageCache: [String: String] = [:]

        for disruption in disruptions {
            guard let impactedObjects = disruption.impactedObjects else { continue }
            let isCurrentlyActive = isDisruptionActive(disruption, at: now)

            for object in impactedObjects {
                var lineCode: String?
                var commercialModeName: String?

                if let line = object.ptObject?.line {
                    lineCode = line.code
                    commercialModeName = line.commercialMode?.name
                }

                guard let finalLineCode = lineCode,
                      let finalCommercialModeName = commercialModeName else {
                    continue
                }

                var lineIndex = updatedLines.firstIndex(where: { line in
                    matchLine(line: line, code: finalLineCode, modeName: finalCommercialModeName)
                })

                if lineIndex == nil && finalCommercialModeName.lowercased().contains("bus") {
                    var newLine = TransportLine(
                        type: .bus,
                        lineId: finalLineCode,
                        navitiaId: object.ptObject?.line?.id,
                        status: .normal,
                        cityId: .paris
                    )
                    newLine.colorHex = object.ptObject?.line?.color
                    newLine.textColorHex = object.ptObject?.line?.textColor
                    updatedLines.append(newLine)
                    lineIndex = updatedLines.count - 1
                }

                if let index = lineIndex {
                    if updatedLines[index].navitiaId == nil {
                        updatedLines[index].navitiaId = object.ptObject?.line?.id
                    }
                    if updatedLines[index].colorHex == nil {
                        updatedLines[index].colorHex = object.ptObject?.line?.color
                    }
                    if updatedLines[index].textColorHex == nil {
                        updatedLines[index].textColorHex = object.ptObject?.line?.textColor
                    }

                    let effect = disruption.severity?.effect ?? "UNKNOWN"
                    let cause = (disruption.cause ?? "").lowercased()
                    let category = (disruption.category ?? "").lowercased()
                    let severityName = (disruption.severity?.name ?? "").lowercased()
                    let rawMessageLower = (disruption.messages?.first?.text ?? "").lowercased()

                    var newStatus: LineStatus = .information
                    if cause.contains("travaux") || category.contains("travaux") || severityName.contains("travaux") {
                        newStatus = .works
                    } else if effect == "NO_SERVICE"
                        || severityName.contains("interrompu")
                        || severityName.contains("bloqu")
                        || rawMessageLower.contains("trafic interrompu")
                        || rawMessageLower.contains("station fermée")
                        || rawMessageLower.contains("stations fermées")
                        || rawMessageLower.contains("non desservie")
                        || rawMessageLower.contains("non desservi")
                        || rawMessageLower.contains("fermée au public")
                        || rawMessageLower.contains("fermeture de la ligne") {
                        newStatus = .interrupted
                    } else if effect == "REDUCED_SERVICE"
                        || effect == "SIGNIFICANT_DELAYS"
                        || effect == "DETOUR"
                        || severityName.contains("perturb")
                        || severityName.contains("ralenti")
                        || rawMessageLower.contains("trafic ralenti")
                        || rawMessageLower.contains("trafic perturbé") {
                        newStatus = .disrupted
                    }

                    if isCurrentlyActive && newStatus < updatedLines[index].status {
                        updatedLines[index].status = newStatus
                    }

                    let rawMessage = disruption.messages?.first?.text ?? "Information disponible"
                    let cleanMessage: String
                    if let cached = formattedMessageCache[rawMessage] {
                        cleanMessage = cached
                    } else {
                        let formatted = smartFormatMessage(rawMessage)
                        formattedMessageCache[rawMessage] = formatted
                        cleanMessage = formatted
                    }

                    let period: TrafficPeriod = isCurrentlyActive ? .active : .future
                    var impactedStops: [String]? = nil
                    var impactedSection: String? = nil

                    if let stops = object.impactedStops, !stops.isEmpty {
                        impactedStops = stops.compactMap { $0.stopPoint?.name }
                    }

                    if let section = object.impactedSection,
                       let fromName = section.from?.name,
                       let toName = section.to?.name {
                        impactedSection = "De \(fromName) à \(toName)"
                    }

                    let (startTime, _) = extractPeriodDates(from: disruption, at: now)
                    let messageTexts = disruption.messages?.compactMap(\.text) ?? []
                    let resumptionTime = extractResumptionDate(from: messageTexts, referenceDate: now)
                    let info = TrafficInfo(
                        id: disruption.id,
                        title: disruption.cause ?? "Info Trafic",
                        message: cleanMessage,
                        period: period,
                        severity: newStatus,
                        startTime: startTime,
                        endTime: resumptionTime,
                        impactedStops: impactedStops,
                        impactedSection: impactedSection
                    )
                    updatedLines[index].trafficInfos.append(info)
                }
            }
        }

        return updatedLines
    }

    /// Extrait les dates de début et de fin depuis `applicationPeriods`
    nonisolated private static func extractPeriodDates(from disruption: Disruption, at now: Date) -> (Date?, Date?) {
        guard let periods = disruption.applicationPeriods, !periods.isEmpty else {
            return (nil, nil)
        }
        let parsed: [(begin: Date, end: Date)] = periods.compactMap { period in
            guard let begin = DateFormat.parseNavitiaDate(period.begin),
                  let end = DateFormat.parseNavitiaDate(period.end)
            else { return nil }
            return (begin, end)
        }
        if let active = parsed.first(where: { now >= $0.begin && now <= $0.end }) {
            return (active.begin, active.end)
        }
        if let upcoming = parsed.filter({ $0.end >= now }).sorted(by: { $0.begin < $1.begin }).first {
            return (upcoming.begin, upcoming.end)
        }
        if let first = parsed.first {
            return (first.begin, first.end)
        }
        return (nil, nil)
    }

    /// Extrait l'heure de reprise estimée **uniquement** lorsqu'elle est explicitement écrite dans le message.
    /// Retourne `nil` si aucun horaire de reprise n'est indiqué (ne se fie jamais à `applicationPeriods.end`).
    nonisolated static func extractResumptionDate(from messages: [String], referenceDate now: Date) -> Date? {
        var parisCalendar = Calendar(identifier: .gregorian)
        parisCalendar.locale = Locale(identifier: "fr_FR")
        parisCalendar.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current

        let months: [String: Int] = [
            "janvier": 1, "janv": 1,
            "fevrier": 2, "fev": 2,
            "mars": 3,
            "avril": 4, "avr": 4,
            "mai": 5,
            "juin": 6,
            "juillet": 7, "juil": 7,
            "aout": 8,
            "septembre": 9, "sept": 9,
            "octobre": 10, "oct": 10,
            "novembre": 11, "nov": 11,
            "decembre": 12, "dec": 12
        ]

        // Normalisation légère du HTML et des accents pour simplifier les regex
        for raw in messages {
            let stripped = raw
                .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                .replacingOccurrences(of: "&nbsp;", with: " ")
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            let normalized = stripped
                .folding(options: .diacriticInsensitive, locale: Locale(identifier: "fr_FR"))
                .lowercased()

            guard let keywordRange = normalized.range(
                of: #"(?:reprise(?:\s+du\s+trafic)?|retour\s+a\s+la\s+normale)(?:\s+(?:estimee|prevue|estime|prevu))?\s*[:\-]?"#,
                options: .regularExpression
            ) else {
                continue
            }

            let tailStart = keywordRange.upperBound
            let tail = String(normalized[tailStart...].prefix(90))
                .trimmingCharacters(in: .whitespacesAndNewlines)

            // 1) Date complète + heure : "(vendredi) 5 fevrier (2027), (a partir de|a|vers) 08h05 / 08:05"
            if let fullRegex = try? NSRegularExpression(
                pattern: #"^(?:le\s+)?(?:(?:lundi|mardi|mercredi|jeudi|vendredi|samedi|dimanche)\s+)?(\d{1,2})\s+([a-z]+)(?:\s+(\d{4}))?[,\s]*(?:a\s+partir\s+de|vers|a)?\s*(\d{1,2})\s*[:h]\s*(\d{2})?"#
            ),
            let match = fullRegex.firstMatch(in: tail, range: NSRange(tail.startIndex..., in: tail)),
            let dayRange = Range(match.range(at: 1), in: tail),
            let monthRange = Range(match.range(at: 2), in: tail),
            let hourRange = Range(match.range(at: 4), in: tail),
            let day = Int(tail[dayRange]),
            let month = months[String(tail[monthRange])],
            let hour = Int(tail[hourRange]), (0...23).contains(hour) {
                let minute: Int
                if let minRange = Range(match.range(at: 5), in: tail), let m = Int(tail[minRange]), (0...59).contains(m) {
                    minute = m
                } else {
                    minute = 0
                }
                let year: Int
                if let yearRange = Range(match.range(at: 3), in: tail), let y = Int(tail[yearRange]) {
                    year = y
                } else {
                    let currentYear = parisCalendar.component(.year, from: now)
                    var candidate = DateComponents(year: currentYear, month: month, day: day, hour: hour, minute: minute)
                    candidate.timeZone = parisCalendar.timeZone
                    if let d = parisCalendar.date(from: candidate), d < now.addingTimeInterval(-86400) {
                        year = currentYear + 1
                    } else {
                        year = currentYear
                    }
                }
                var comps = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: 0)
                comps.timeZone = parisCalendar.timeZone
                if let date = parisCalendar.date(from: comps) {
                    return date
                }
            }

            // 2) "demain (a partir de|vers|a) 05h30 / 05:30"
            if let tomorrowRegex = try? NSRegularExpression(
                pattern: #"^demain[,\s]*(?:a\s+partir\s+de|vers|a)?\s*(\d{1,2})\s*[:h]\s*(\d{2})?"#
            ),
            let match = tomorrowRegex.firstMatch(in: tail, range: NSRange(tail.startIndex..., in: tail)),
            let hourRange = Range(match.range(at: 1), in: tail),
            let hour = Int(tail[hourRange]), (0...23).contains(hour),
            let tomorrow = parisCalendar.date(byAdding: .day, value: 1, to: now) {
                let minute: Int
                if let minRange = Range(match.range(at: 2), in: tail), let m = Int(tail[minRange]), (0...59).contains(m) {
                    minute = m
                } else {
                    minute = 0
                }
                var comps = parisCalendar.dateComponents([.year, .month, .day], from: tomorrow)
                comps.hour = hour
                comps.minute = minute
                comps.second = 0
                comps.timeZone = parisCalendar.timeZone
                if let date = parisCalendar.date(from: comps) {
                    return date
                }
            }

            // 3) Heure seule : "(a partir de|vers|a) 23:35 / 03h00 / 9h"
            if let timeRegex = try? NSRegularExpression(
                pattern: #"^(?:a\s+partir\s+de|vers|a|aux\s+alentours\s+de|d[' ]ici)?\s*(\d{1,2})\s*[:h]\s*(\d{2})?(?!\d)"#
            ),
            let match = timeRegex.firstMatch(in: tail, range: NSRange(tail.startIndex..., in: tail)),
            let hourRange = Range(match.range(at: 1), in: tail),
            let hour = Int(tail[hourRange]), (0...23).contains(hour) {
                let minute: Int
                if let minRange = Range(match.range(at: 2), in: tail), let m = Int(tail[minRange]), (0...59).contains(m) {
                    minute = m
                } else {
                    minute = 0
                }
                var comps = parisCalendar.dateComponents([.year, .month, .day], from: now)
                comps.hour = hour
                comps.minute = minute
                comps.second = 0
                comps.timeZone = parisCalendar.timeZone
                if var date = parisCalendar.date(from: comps) {
                    // Si l'heure est déjà passée de plus de 2h (ex: "03h00" alors qu'il est 23h25), c'est demain
                    if date < now.addingTimeInterval(-2 * 3600),
                       let nextDay = parisCalendar.date(byAdding: .day, value: 1, to: date) {
                        date = nextDay
                    }
                    return date
                }
            }
        }

        return nil
    }

    /// Vérifie si une perturbation est active à un moment donné
    nonisolated private static func isDisruptionActive(_ disruption: Disruption, at date: Date) -> Bool {
        // 1. Vérifier le statut déclaré
        let isActiveStatus = disruption.status == "active"

        // 2. Identifier si c'est un événement planifié (Travaux, Grève, Manif...)
        let cause = (disruption.cause ?? "").lowercased()
        let category = (disruption.category ?? "").lowercased()

        let isPlanned =
            cause.contains("travaux") || category.contains("travaux") || cause.contains("grève")
            || category.contains("grève") || cause.contains("social") || category.contains("social")
            || cause.contains("manifestation")

        // 3. Si c'est un incident imprévu (pas planifié) ET que le statut est actif
        // On considère que c'est actif immédiatement, peu importe les périodes (qui peuvent être mal calées)
        if !isPlanned && isActiveStatus {
            return true
        }

        // 4. Sinon (Travaux ou Incident inactif), on vérifie strictement les périodes
        guard let applicationPeriods = disruption.applicationPeriods, !applicationPeriods.isEmpty
        else {
            return isActiveStatus
        }

        for period in applicationPeriods {
            if let beginDate = DateFormat.parseNavitiaDate(period.begin),
                let endDate = DateFormat.parseNavitiaDate(period.end)
            {
                if date >= beginDate && date <= endDate {
                    return true
                }
            }
        }
        return false
    }

    nonisolated private static func matchLine(line: TransportLine, code: String, modeName: String) -> Bool {
        let normalizedModeName = modeName.lowercased().folding(
            options: .diacriticInsensitive, locale: .current)
        let trimmedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)

        switch line.type {
        case .metro:
            guard normalizedModeName.contains("metro") else { return false }
            let normalizedCode: String
            switch trimmedCode.uppercased() {
            case "3B", "3BIS": normalizedCode = "3bis"
            case "7B", "7BIS": normalizedCode = "7bis"
            default: normalizedCode = trimmedCode
            }
            return line.lineId.caseInsensitiveCompare(normalizedCode) == .orderedSame
        case .rer:
            return
                (normalizedModeName.contains("rer")
                || normalizedModeName.contains("regional express"))
                && line.lineId.caseInsensitiveCompare(trimmedCode) == .orderedSame
        case .tram:
            return normalizedModeName.contains("tram")
                && (line.lineId.caseInsensitiveCompare(trimmedCode) == .orderedSame
                    || line.lineId.caseInsensitiveCompare("T\(trimmedCode)") == .orderedSame)
        case .transilien, .train:
            if line.lineId.caseInsensitiveCompare("orlyval") == .orderedSame {
                return normalizedModeName.contains("val") || trimmedCode.localizedCaseInsensitiveContains("orlyval")
            }
            if line.lineId.caseInsensitiveCompare("cdgval") == .orderedSame {
                return normalizedModeName.contains("val") || trimmedCode.localizedCaseInsensitiveContains("cdgval")
            }
            return (normalizedModeName.contains("train") || normalizedModeName.contains("transilien"))
                && line.lineId.caseInsensitiveCompare(trimmedCode) == .orderedSame
        case .cable:
            if line.lineId.caseInsensitiveCompare("fun") == .orderedSame || line.lineId.localizedCaseInsensitiveContains("funiculaire") {
                return normalizedModeName.contains("funiculaire") || trimmedCode.localizedCaseInsensitiveContains("fun")
            }
            return normalizedModeName.contains("cable")
                && (line.lineId.caseInsensitiveCompare(trimmedCode) == .orderedSame
                    || trimmedCode.caseInsensitiveCompare("C1") == .orderedSame)
        case .bus:
            return normalizedModeName.contains("bus")
                && line.lineId.caseInsensitiveCompare(trimmedCode) == .orderedSame
        }
    }

    /// Nettoie le HTML et formate intelligemment le message
    nonisolated private static func smartFormatMessage(_ html: String) -> String {
        // 1. Nettoyage HTML de base (Regex simple pour éviter les crashs NSAttributedString)
        var text = html
        // Remplacer les retours à la ligne et fins de paragraphes par des sauts de ligne pour éviter que le texte ne se colle
        text = text.replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)</p>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)</div>", with: "\n", options: .regularExpression)
        
        // Supprimer les autres balises HTML
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression, range: nil)
        
        // Décoder les entités HTML courantes manuellement si besoin (ou juste ignorer pour l'instant pour la stabilité)
        text = text.replacingOccurrences(of: "&nbsp;", with: " ")
        text = text.replacingOccurrences(of: "&amp;", with: "&")
        text = text.replacingOccurrences(of: "&quot;", with: "\"")
        text = text.replacingOccurrences(of: "&lt;", with: "<")
        text = text.replacingOccurrences(of: "&gt;", with: ">")
        text = text.replacingOccurrences(of: "&#233;", with: "é")
        text = text.replacingOccurrences(of: "&#224;", with: "à")
        text = text.replacingOccurrences(of: "&#232;", with: "è")
        text = text.replacingOccurrences(of: "&#234;", with: "ê")
        text = text.replacingOccurrences(of: "&#244;", with: "ô")
        text = text.replacingOccurrences(of: "&#238;", with: "î")
        text = text.replacingOccurrences(of: "&#251;", with: "û")
        text = text.replacingOccurrences(of: "&#231;", with: "ç")
        text = text.replacingOccurrences(of: "&rsquo;", with: "'")
        text = text.replacingOccurrences(of: "&laquo;", with: "«")
        text = text.replacingOccurrences(of: "&raquo;", with: "»")

        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // 2. Formatage intelligent (Markdown pour SwiftUI)
        // Mettre en gras les clés communes et ajouter des retours à la ligne pour la lisibilité
        let keysToBold = ["Période :", "Dates :", "Motif :", "Sauf :", "Pour :", "Impact :"]
        
        for key in keysToBold {
            // Ajouter un double retour à la ligne avant la clé si elle n'est pas au début, pour aérer
            // Et s'assurer qu'il y a un espace après la clé
            text = text.replacingOccurrences(of: " \(key)", with: "\n\n\(key)")
            text = text.replacingOccurrences(of: key, with: "**\(key)** ")
        }
        
        // Nettoyer les espaces en trop créés par le formatage ci-dessus
        text = text.replacingOccurrences(of: "** ", with: "**")
        text = text.replacingOccurrences(of: "  ", with: " ")
        
        // S'assurer que les listes à puces (souvent avec - ou •) commencent sur une nouvelle ligne
        text = text.replacingOccurrences(of: ":-", with: ":\n-")
        text = text.replacingOccurrences(of: ":•", with: ":\n•")

        // Collapse excessive blank lines (3+ newlines → 2)
        while text.contains("\n\n\n") {
            text = text.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func getAllLines() -> [TransportLine] {
        let activeCity = CityManager.shared.activeCity
        if activeCity != .paris {
            return RegionalTransitService.shared.baseTrafficLines(for: activeCity)
        }

        return [
            // MÉTROS
            TransportLine(type: .metro, lineId: "1", navitiaId: "line:IDFM:C01371", status: .normal),
            TransportLine(type: .metro, lineId: "2", navitiaId: "line:IDFM:C01372", status: .normal),
            TransportLine(type: .metro, lineId: "3", navitiaId: "line:IDFM:C01373", status: .normal),
            TransportLine(type: .metro, lineId: "3bis", navitiaId: "line:IDFM:C01384", status: .normal),
            TransportLine(type: .metro, lineId: "4", navitiaId: "line:IDFM:C01374", status: .normal),
            TransportLine(type: .metro, lineId: "5", navitiaId: "line:IDFM:C01375", status: .normal),
            TransportLine(type: .metro, lineId: "6", navitiaId: "line:IDFM:C01376", status: .normal),
            TransportLine(type: .metro, lineId: "7", navitiaId: "line:IDFM:C01377", status: .normal),
            TransportLine(type: .metro, lineId: "7bis", navitiaId: "line:IDFM:C01385", status: .normal),
            TransportLine(type: .metro, lineId: "8", navitiaId: "line:IDFM:C01378", status: .normal),
            TransportLine(type: .metro, lineId: "9", navitiaId: "line:IDFM:C01379", status: .normal),
            TransportLine(type: .metro, lineId: "10", navitiaId: "line:IDFM:C01380", status: .normal),
            TransportLine(type: .metro, lineId: "11", navitiaId: "line:IDFM:C01381", status: .normal),
            TransportLine(type: .metro, lineId: "12", navitiaId: "line:IDFM:C01382", status: .normal),
            TransportLine(type: .metro, lineId: "13", navitiaId: "line:IDFM:C01383", status: .normal),
            TransportLine(type: .metro, lineId: "14", navitiaId: "line:IDFM:C01386", status: .normal),
            TransportLine(type: .metro, lineId: "15", status: .normal, isUnderConstruction: true),
            TransportLine(type: .metro, lineId: "16", status: .normal, isUnderConstruction: true),
            TransportLine(type: .metro, lineId: "17", status: .normal, isUnderConstruction: true),
            TransportLine(type: .metro, lineId: "18", status: .normal, isUnderConstruction: true),

            // RER
            TransportLine(type: .rer, lineId: "A", status: .normal),
            TransportLine(type: .rer, lineId: "B", status: .normal),
            TransportLine(type: .rer, lineId: "C", status: .normal),
            TransportLine(type: .rer, lineId: "D", status: .normal),
            TransportLine(type: .rer, lineId: "E", status: .normal),

            // TRAMS
            TransportLine(type: .tram, lineId: "T1", status: .normal),
            TransportLine(type: .tram, lineId: "T2", status: .normal),
            TransportLine(type: .tram, lineId: "T3a", status: .normal),
            TransportLine(type: .tram, lineId: "T3b", status: .normal),
            TransportLine(type: .tram, lineId: "T4", status: .normal),
            TransportLine(type: .tram, lineId: "T5", status: .normal),
            TransportLine(type: .tram, lineId: "T6", status: .normal),
            TransportLine(type: .tram, lineId: "T7", status: .normal),
            TransportLine(type: .tram, lineId: "T8", status: .normal),
            TransportLine(type: .tram, lineId: "T9", status: .normal),
            TransportLine(type: .tram, lineId: "T10", status: .normal),
            TransportLine(type: .tram, lineId: "T11", status: .normal),
            TransportLine(type: .tram, lineId: "T12", status: .normal),
            TransportLine(type: .tram, lineId: "T13", status: .normal),
            TransportLine(type: .tram, lineId: "T14", status: .normal),

            // TRANSILIENS & NAVETTES
            TransportLine(type: .transilien, lineId: "H", status: .normal),
            TransportLine(type: .transilien, lineId: "J", status: .normal),
            TransportLine(type: .transilien, lineId: "K", status: .normal),
            TransportLine(type: .transilien, lineId: "L", status: .normal),
            TransportLine(type: .transilien, lineId: "N", status: .normal),
            TransportLine(type: .transilien, lineId: "P", status: .normal),
            TransportLine(type: .transilien, lineId: "R", status: .normal),
            TransportLine(type: .transilien, lineId: "U", status: .normal),
            TransportLine(type: .transilien, lineId: "V", status: .normal),
            TransportLine(type: .train, lineId: "Orlyval", status: .normal),
            TransportLine(type: .train, lineId: "CDGVAL", status: .normal),

            // CÂBLES & FUNICULAIRE
            TransportLine(type: .cable, lineId: "1", status: .normal),
            TransportLine(type: .cable, lineId: "FUN", status: .normal),
        ]
    }
}
