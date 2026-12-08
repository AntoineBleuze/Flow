import SwiftData
import Foundation
import CoreLocation

@ModelActor
actor TransportDataImporter {
    
    /// Importe les arrêts de bus depuis le fichier CSV arrets-lignes-2.csv par lots (batching)
    func importBusStops(csvUrl: URL) throws {
        // Suppression sécurisée des anciens arrêts de bus pour éviter les doublons obsolètes
        let busPredicate = #Predicate<StopPointModel> { $0.type == "Bus" }
        try modelContext.delete(model: StopPointModel.self, where: busPredicate)
        try modelContext.save()
        
        let data = try String(contentsOf: csvUrl, encoding: .utf8)
        let rows = data.components(separatedBy: .newlines)
        
        let batchSize = 1000
        var currentBatch: [StopPointModel] = []
        
        for (index, row) in rows.enumerated() {
            if index == 0 || row.isEmpty { continue }
            
            // Séparateur point-virgule comme utilisé dans le format d'arrets-lignes
            let columns = row.split(separator: ";", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard columns.count > 10 else { continue }
            
            let modeStr = columns[8]
            if modeStr.caseInsensitiveCompare("bus") == .orderedSame {
                let lineId = columns[0]
                let stopId = columns[2]
                let uniqueId = "\(stopId)__\(lineId)"
                let rawName = columns[3]
                let name = cleanStationName(rawName)
                let lonStr = columns[4]
                let latStr = columns[5]
                let lineName = columns[7]
                let city = columns[10]
                
                if let lat = Double(latStr), let lon = Double(lonStr) {
                    let model = StopPointModel(
                        id: uniqueId,
                        stopAreaId: lineId,
                        city: city,
                        name: name,
                        latitude: lat,
                        longitude: lon,
                        type: "Bus",
                        lineName: lineName
                    )
                    currentBatch.append(model)
                    
                    if currentBatch.count >= batchSize {
                        for item in currentBatch {
                            modelContext.insert(item)
                        }
                        try modelContext.save()
                        currentBatch.removeAll(keepingCapacity: true)
                    }
                }
            }
        }
        
        // Enregistrement du lot restant
        if !currentBatch.isEmpty {
            for item in currentBatch {
                modelContext.insert(item)
            }
            try modelContext.save()
        }
    }
    
    private nonisolated static let importerLock = NSLock()
    private nonisolated(unsafe) static var cachedBackgroundImporter: TransportDataImporter?

    private nonisolated static func backgroundImporter(for container: ModelContainer) -> TransportDataImporter {
        importerLock.lock()
        defer { importerLock.unlock() }
        if let existing = cachedBackgroundImporter {
            return existing
        }
        let created = TransportDataImporter(modelContainer: container)
        cachedBackgroundImporter = created
        return created
    }

    /// Exécute la requête SwiftData et la conversion en `[MapStation]` hors du `@MainActor`.
    nonisolated static func fetchBusStationsBackground(
        container: ModelContainer,
        minLat: Double,
        maxLat: Double,
        minLon: Double,
        maxLon: Double
    ) async -> [MapStation] {
        await Task.detached(priority: .userInitiated) {
            let importer = backgroundImporter(for: container)
            do {
                return try await importer.fetchBusStations(
                    minLat: minLat,
                    maxLat: maxLat,
                    minLon: minLon,
                    maxLon: maxLon
                )
            } catch {
                print("❌ [Bus Fetch] Error: \(error)")
                return []
            }
        }.value
    }

    /// Effectue un fetch ciblé géographique pour les bus afin d'éviter le chargement sur le MainActor
    func fetchBusStops(minLat: Double, maxLat: Double, minLon: Double, maxLon: Double) throws -> [StopPointModel] {
        let fetchDescriptor = FetchDescriptor<StopPointModel>(
            predicate: #Predicate<StopPointModel> {
                $0.type == "Bus" &&
                $0.latitude >= minLat && $0.latitude <= maxLat &&
                $0.longitude >= minLon && $0.longitude <= maxLon
            }
        )
        return try modelContext.fetch(fetchDescriptor)
    }

    /// Fetch + conversion complète en modèles `Sendable` `[MapStation]` à l'intérieur du `@ModelActor`.
    func fetchBusStations(minLat: Double, maxLat: Double, minLon: Double, maxLon: Double) throws -> [MapStation] {
        let entities = try fetchBusStops(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon)
        let groupedByStopId = Dictionary(grouping: entities) { $0.physicalStopId }

        var busStations: [MapStation] = []
        busStations.reserveCapacity(groupedByStopId.count)

        for (stopId, stopEntities) in groupedByStopId {
            guard let first = stopEntities.first else { continue }
            let exactCoordinate = CLLocationCoordinate2D(latitude: first.latitude, longitude: first.longitude)

            let platforms: [StopPoint] = stopEntities.map { entity in
                StopPoint(
                    id: entity.physicalStopId,
                    stopAreaId: entity.stopAreaId,
                    name: entity.name,
                    coordinate: CLLocationCoordinate2D(latitude: entity.latitude, longitude: entity.longitude),
                    type: .bus,
                    lineName: entity.lineName
                )
            }

            let uniqueLines = Set(stopEntities.map { StationLine(name: $0.lineName, type: .bus) })
            let sortedLines = Array(uniqueLines).sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }

            busStations.append(
                MapStation(
                    id: "bus__\(stopId)",
                    name: first.name,
                    coordinate: exactCoordinate,
                    platforms: platforms,
                    isHub: false,
                    mainType: .bus,
                    lines: sortedLines,
                    city: first.city.isEmpty ? nil : first.city
                )
            )
        }
        return busStations
    }

    /// Recherche asynchrone des arrêts SwiftData hors du `@MainActor` et retourne des modèles `StopPoint` `Sendable`.
    func searchBusStops(variants: [String], busOnly: Bool = true, fetchLimit: Int = 80) throws -> [StopPoint] {
        var seenIds = Set<String>()
        var results: [StopPoint] = []

        for variant in variants.prefix(6) {
            var descriptor: FetchDescriptor<StopPointModel>
            if busOnly {
                descriptor = FetchDescriptor<StopPointModel>(
                    predicate: #Predicate<StopPointModel> { stop in
                        stop.type == "Bus" && stop.name.contains(variant)
                    },
                    sortBy: [SortDescriptor(\.name, order: .forward)]
                )
            } else {
                descriptor = FetchDescriptor<StopPointModel>(
                    predicate: #Predicate<StopPointModel> { stop in
                        stop.name.contains(variant)
                    },
                    sortBy: [SortDescriptor(\.name, order: .forward)]
                )
            }
            descriptor.fetchLimit = fetchLimit

            let fetched = try modelContext.fetch(descriptor)
            for entity in fetched where seenIds.insert(entity.id).inserted {
                let type = Self.mapTransportType(entity.type)
                results.append(
                    StopPoint(
                        id: entity.physicalStopId,
                        stopAreaId: entity.stopAreaId,
                        name: entity.name,
                        coordinate: CLLocationCoordinate2D(latitude: entity.latitude, longitude: entity.longitude),
                        type: type,
                        lineName: entity.lineName
                    )
                )
            }
        }

        return results
    }

    private static func mapTransportType(_ typeStr: String) -> TransportType {
        let folded = typeStr.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        if folded.contains("rer") { return .rer }
        if folded.contains("metro") { return .metro }
        if folded.contains("tram") { return .tram }
        if folded.contains("train") || folded.contains("transilien") || folded.contains("rail") { return .transilien }
        return .bus
    }

    func fetchStops(lineName: String, typeRawValue: String) throws -> [StopPointModel] {
        let fetchDescriptor = FetchDescriptor<StopPointModel>(
            predicate: #Predicate<StopPointModel> {
                $0.lineName == lineName && $0.type == typeRawValue
            }
        )
        return try modelContext.fetch(fetchDescriptor)
    }
    
    private func cleanStationName(_ name: String) -> String {
        var clean = name
        if clean.hasPrefix("(") && clean.hasSuffix(")") {
            clean = String(clean.dropFirst().dropLast())
        }
        return clean.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
