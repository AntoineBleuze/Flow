import CoreLocation
import Foundation
import MapKit
import SwiftUI
import Testing
@testable import Flow

@Suite(.serialized)
struct LiveVehicleAndMapTests {
    @Test("Estimation temps réel des trains sur la carte et reconstruction du trajet")
    @MainActor
    func liveVehiclePositionEstimationAndTripDetail() async throws {
        let service = LiveVehiclePositionService.shared
        service.prepareIfNeeded()

        var parisCal = Calendar(identifier: .gregorian)
        parisCal.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
        let midday = parisCal.date(bySettingHour: 12, minute: 0, second: 0, of: Date()) ?? Date()

        let region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 48.8566, longitude: 2.3522),
            span: MKCoordinateSpan(latitudeDelta: 0.08, longitudeDelta: 0.08)
        )
        let topLeft = MKMapPoint(
            CLLocationCoordinate2D(
                latitude: region.center.latitude + region.span.latitudeDelta / 2,
                longitude: region.center.longitude - region.span.longitudeDelta / 2
            )
        )
        let bottomRight = MKMapPoint(
            CLLocationCoordinate2D(
                latitude: region.center.latitude - region.span.latitudeDelta / 2,
                longitude: region.center.longitude + region.span.longitudeDelta / 2
            )
        )
        let visibleRect = MKMapRect(
            x: min(topLeft.x, bottomRight.x),
            y: min(topLeft.y, bottomRight.y),
            width: abs(bottomRight.x - topLeft.x),
            height: abs(bottomRight.y - topLeft.y)
        )

        // Attendre le chargement asynchrone du binaire CSA (jusqu'à 12 secondes)
        var vehicles: [LiveVehicle] = []
        for _ in 0..<120 {
            vehicles = service.activeVehicles(
                at: midday,
                visibleRect: visibleRect,
                zoomLatitudeDelta: region.span.latitudeDelta,
                activeCategories: ["Métro", "RER / Train", "Tram", "Bus"],
                favoriteLines: [],
                focusedLine: nil,
                journey: nil,
                selectedVehicleId: nil
            )
            if !vehicles.isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }

        #expect(!vehicles.isEmpty)
        let sample = try #require(vehicles.first)
        #expect(sample.coordinate.latitude > 48.5 && sample.coordinate.latitude < 49.2)
        #expect(sample.curveCoordinates.count >= 2)
        #expect(sample.segmentProgress >= 0.0 && sample.segmentProgress <= 1.0)
        #expect(RollingStockCatalog.summary(forLineCode: "C", type: .rer)?.contains("4 à 6") == true)

        let detail = try #require(service.tripDetail(for: sample, at: midday))
        #expect(detail.stops.count >= 2)
        #expect(detail.remainingStopsCount >= 1)

        // Vérification Île-de-France complète : aucune ligne future 15-18, aucune vitesse absurde > 170 km/h
        let idfSpan = MKCoordinateSpan(latitudeDelta: 0.28, longitudeDelta: 0.45)
        let idfTopLeft = MKMapPoint(
            CLLocationCoordinate2D(
                latitude: 48.8566 + idfSpan.latitudeDelta / 2,
                longitude: 2.3522 - idfSpan.longitudeDelta / 2
            )
        )
        let idfBottomRight = MKMapPoint(
            CLLocationCoordinate2D(
                latitude: 48.8566 - idfSpan.latitudeDelta / 2,
                longitude: 2.3522 + idfSpan.longitudeDelta / 2
            )
        )
        let idfRect = MKMapRect(
            x: min(idfTopLeft.x, idfBottomRight.x),
            y: min(idfTopLeft.y, idfBottomRight.y),
            width: abs(idfBottomRight.x - idfTopLeft.x),
            height: abs(idfBottomRight.y - idfTopLeft.y)
        )

        let forbiddenFutureLines: Set<String> = ["15", "16", "17", "18"]
        for zoomDelta in [0.14, 0.06] {
            let idfVehicles = service.activeVehicles(
                at: midday,
                visibleRect: idfRect,
                zoomLatitudeDelta: zoomDelta,
                activeCategories: ["Métro", "RER / Train", "Tram", "Bus"],
                favoriteLines: [],
                focusedLine: nil,
                journey: nil,
                selectedVehicleId: nil
            )
            #expect(!idfVehicles.isEmpty)
            #expect(idfVehicles.allSatisfy { !forbiddenFutureLines.contains($0.lineCode.uppercased()) })
            #expect(idfVehicles.allSatisfy { ($0.estimatedSpeedKmh ?? 0) <= 170 })
        }

        // Vérification LOD : zoom trop éloigné -> aucun véhicule affiché
        let zoomedOutVehicles = service.activeVehicles(
            at: midday,
            visibleRect: idfRect,
            zoomLatitudeDelta: 0.40,
            activeCategories: ["Métro", "RER / Train", "Tram", "Bus"],
            favoriteLines: [],
            focusedLine: nil,
            journey: nil,
            selectedVehicleId: nil
        )
        #expect(zoomedOutVehicles.isEmpty)
    }

    @Test("Résolution des couleurs officielles des lignes de bus et désambiguïsation par identifiant")
    @MainActor
    func officialBusColorsResolutionAndDisambiguation() {
        let mapService = MapDataService.shared

        #expect(mapService.busColorHex(forName: "123") == "00643C")
        #expect(mapService.busColorHex(forName: "190") == "6E491E")
        #expect(mapService.busColorHex(forName: "260") == "FFBE00")
        #expect(mapService.busColorHex(forName: "289") == "A0006E")
        #expect(mapService.busColorHex(forName: "389") == "0055C8")
        #expect(mapService.busColorHex(forName: "TUVIM ISG") == "F59EB2")

        // Vérifier que les bus numérotés comme un métro ne prennent pas la couleur du métro
        // et se désambiguïsent par leur identifiant de ligne (IDFM:C...)
        #expect(mapService.busColorHex(forName: "14", lineIdHint: "IDFM:C00350") == "0055FA")
        #expect(mapService.busColorHex(forName: "14", lineIdHint: "IDFM:C02494") == "674EA7")

        let bus14Hex = resolveLineColor("14", type: .bus, lineIdHint: "IDFM:C00350").toHex()?.uppercased()
        #expect(bus14Hex == "0055FA")
        #expect(bus14Hex != "662483")

        let metro14Hex = resolveLineColor("14", type: .metro).toHex()?.uppercased()
        #expect(metro14Hex == "662483")
    }

    @Test("Arrondi des courbes polylines (Métro 1, 4, 8, 13) et empreinte de build")
    func roundedPolylineCurvesAndBuildFingerprint() throws {
        struct GeoFeature: Decodable {
            struct Geometry: Decodable {
                let coordinates: [[Double]]
            }
            struct Properties: Decodable {
                let res_com: String
            }
            let geometry: Geometry
            let properties: Properties
        }
        struct GeoCollection: Decodable {
            let features: [GeoFeature]
        }

        let url = try #require(
            Bundle.main.url(forResource: "traces-du-reseau-ferre-idf", withExtension: "geojson")
                ?? Bundle.allBundles.compactMap {
                    $0.url(forResource: "traces-du-reseau-ferre-idf", withExtension: "geojson")
                }.first
        )
        let data = try Data(contentsOf: url)
        let collection = try JSONDecoder().decode(GeoCollection.self, from: data)

        func meterDist(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
            let latMid = (a.latitude + b.latitude) * 0.5 * .pi / 180.0
            let dx = (b.longitude - a.longitude) * cos(latMid) * 111_319.5
            let dy = (b.latitude - a.latitude) * 111_319.5
            return hypot(dx, dy)
        }

        func maxVertexTurnDegrees(_ coords: [CLLocationCoordinate2D]) -> Double {
            guard coords.count >= 3 else { return 0 }
            var best = 0.0
            for i in 1..<(coords.count - 1) {
                let p = coords[i - 1]
                let c = coords[i]
                let a = coords[i + 1]
                let ls = max(0.01, cos(c.latitude * .pi / 180.0))
                let v1x = (c.longitude - p.longitude) * ls
                let v1y = c.latitude - p.latitude
                let v2x = (a.longitude - c.longitude) * ls
                let v2y = a.latitude - c.latitude
                let n1 = hypot(v1x, v1y)
                let n2 = hypot(v2x, v2y)
                guard n1 > 1e-9, n2 > 1e-9 else { continue }
                let dot = max(-1.0, min(1.0, (v1x * v2x + v1y * v2y) / (n1 * n2)))
                best = max(best, acos(dot) * 180.0 / .pi)
            }
            return best
        }

        func max100mBendDegrees(_ coords: [CLLocationCoordinate2D]) -> Double {
            guard coords.count >= 3 else { return 0 }
            var cum = [0.0]
            cum.reserveCapacity(coords.count)
            for i in 1..<coords.count {
                cum.append(cum[i - 1] + meterDist(coords[i - 1], coords[i]))
            }
            var best = 0.0
            for i in 1..<(coords.count - 1) {
                var j = i
                while j > 0 && (cum[i] - cum[j]) < 50.0 { j -= 1 }
                var k = i
                while k < coords.count - 1 && (cum[k] - cum[i]) < 50.0 { k += 1 }
                let ls = max(0.01, cos(coords[i].latitude * .pi / 180.0))
                let v1x = (coords[i].longitude - coords[j].longitude) * ls
                let v1y = coords[i].latitude - coords[j].latitude
                let v2x = (coords[k].longitude - coords[i].longitude) * ls
                let v2y = coords[k].latitude - coords[i].latitude
                let n1 = hypot(v1x, v1y)
                let n2 = hypot(v2x, v2y)
                guard n1 > 1e-9, n2 > 1e-9 else { continue }
                let dot = max(-1.0, min(1.0, (v1x * v2x + v1y * v2y) / (n1 * n2)))
                best = max(best, acos(dot) * 180.0 / .pi)
            }
            return best
        }

        for target in ["METRO 1", "METRO 4", "METRO 8", "METRO 13"] {
            let rawPolylines: [MKPolyline] = collection.features.compactMap { feature in
                guard feature.properties.res_com == target else { return nil }
                let coords = feature.geometry.coordinates.compactMap { pt -> CLLocationCoordinate2D? in
                    guard pt.count >= 2 else { return nil }
                    return CLLocationCoordinate2D(latitude: pt[1], longitude: pt[0])
                }
                guard coords.count >= 2 else { return nil }
                return MKPolyline(coordinates: coords, count: coords.count)
            }
            #expect(!rawPolylines.isEmpty)

            let smoothed = MapDataService.stitchAndSmoothPolylines(rawPolylines, transportType: .metro)
            #expect(!smoothed.isEmpty)

            if target == "METRO 13" {
                #expect(smoothed.count == 3)
            }

            for poly in smoothed {
                let pts = poly.points()
                let coords = (0..<poly.pointCount).map { pts[$0].coordinate }
                #expect(maxVertexTurnDegrees(coords) < 12.0)
                if target != "METRO 1" {
                    #expect(max100mBendDegrees(coords) < 52.0)
                }
            }
        }

        let buildFingerprint = MapDataService.currentBuildFingerprint()
        #expect(!buildFingerprint.isEmpty)
    }

    @Test("Alignement exact des trains en direct sur la courbe arrondie Métro 4 à Montparnasse")
    @MainActor
    func liveVehicleAlignsWithRoundedMetro4PolylineAtMontparnasse() async throws {
        struct GeoFeature: Decodable {
            struct Geometry: Decodable {
                let coordinates: [[Double]]
            }
            struct Properties: Decodable {
                let res_com: String
            }
            let geometry: Geometry
            let properties: Properties
        }
        struct GeoCollection: Decodable {
            let features: [GeoFeature]
        }

        let url = try #require(
            Bundle.main.url(forResource: "traces-du-reseau-ferre-idf", withExtension: "geojson")
                ?? Bundle.allBundles.compactMap {
                    $0.url(forResource: "traces-du-reseau-ferre-idf", withExtension: "geojson")
                }.first
        )
        let data = try Data(contentsOf: url)
        let collection = try JSONDecoder().decode(GeoCollection.self, from: data)

        func smoothedTrace(resCom: String, name: String) -> LineTrace {
            let raw: [MKPolyline] = collection.features.compactMap { feat in
                guard feat.properties.res_com == resCom else { return nil }
                let coords = feat.geometry.coordinates.compactMap { pt -> CLLocationCoordinate2D? in
                    guard pt.count >= 2 else { return nil }
                    return CLLocationCoordinate2D(latitude: pt[1], longitude: pt[0])
                }
                guard coords.count >= 2 else { return nil }
                return MKPolyline(coordinates: coords, count: coords.count)
            }
            return LineTrace(
                id: name,
                name: name,
                color: .purple,
                polylines: MapDataService.stitchAndSmoothPolylines(raw, transportType: .metro),
                type: .metro
            )
        }

        let offsetTraces = MapDataService.applyParallelCorridorOffsets(to: [
            smoothedTrace(resCom: "METRO 4", name: "4"),
            smoothedTrace(resCom: "METRO 12", name: "12")
        ])
        let m4Trace = try #require(offsetTraces.first(where: { $0.name == "4" }))

        let service = LiveVehiclePositionService.shared
        service.prepareIfNeeded()
        service.syncMapLines(from: offsetTraces)

        let mpRect: MKMapRect = {
            let tl = MKMapPoint(CLLocationCoordinate2D(latitude: 48.865, longitude: 2.305))
            let br = MKMapPoint(CLLocationCoordinate2D(latitude: 48.822, longitude: 2.345))
            return MKMapRect(
                x: min(tl.x, br.x),
                y: min(tl.y, br.y),
                width: abs(br.x - tl.x),
                height: abs(br.y - tl.y)
            )
        }()

        let m4Preview = FocusedLinePreview(
            id: "preview_m4",
            lineName: "4",
            type: .metro,
            color: .purple,
            polylines: m4Trace.polylines,
            stops: [],
            showDirectionArrows: false
        )

        var parisCal = Calendar(identifier: .gregorian)
        parisCal.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
        let baseNoon = parisCal.date(bySettingHour: 12, minute: 0, second: 0, of: Date()) ?? Date()

        func minDistanceMeters(_ pt: CLLocationCoordinate2D, to polylines: [MKPolyline]) -> Double {
            let cosLat = max(0.01, cos(pt.latitude * .pi / 180.0))
            let mLat = 111_319.5
            let mLon = 111_319.5 * cosLat
            var best = Double.infinity
            for poly in polylines {
                let count = poly.pointCount
                guard count >= 2 else { continue }
                let raw = poly.points()
                for i in 0..<(count - 1) {
                    let a = raw[i].coordinate
                    let b = raw[i + 1].coordinate
                    let ax = (a.longitude - pt.longitude) * mLon
                    let ay = (a.latitude - pt.latitude) * mLat
                    let bx = (b.longitude - pt.longitude) * mLon
                    let by = (b.latitude - pt.latitude) * mLat
                    let dx = bx - ax
                    let dy = by - ay
                    let lsq = dx * dx + dy * dy
                    let t = lsq < 1e-6 ? 0.0 : max(0.0, min(1.0, -(ax * dx + ay * dy) / lsq))
                    best = min(best, hypot(ax + t * dx, ay + t * dy))
                }
            }
            return best
        }

        // Attendre la préparation du réseau et chercher un train M4 passant par Montparnasse
        var foundMontparnasseVehicle: LiveVehicle?
        for _ in 0..<120 {
            for offsetSec in stride(from: 0, through: 300, by: 30) {
                let queryDate = baseNoon.addingTimeInterval(TimeInterval(offsetSec))
                let vehicles = service.activeVehicles(
                    at: queryDate,
                    visibleRect: mpRect,
                    zoomLatitudeDelta: 0.02,
                    activeCategories: ["Métro"],
                    favoriteLines: [],
                    focusedLine: m4Preview,
                    journey: nil,
                    selectedVehicleId: nil,
                    blobLengthMeters: 120.0
                )
                if let candidate = vehicles.first(where: {
                    ($0.previousStopName.contains("Montparnasse") || $0.nextStopName.contains("Montparnasse"))
                        && $0.curveCoordinates.count >= 4
                }) {
                    foundMontparnasseVehicle = candidate
                    break
                }
            }
            if foundMontparnasseVehicle != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }

        let vehicle = try #require(foundMontparnasseVehicle)
        #expect(minDistanceMeters(vehicle.coordinate, to: m4Trace.polylines) < 5.0)
        for pt in vehicle.curveCoordinates {
            #expect(minDistanceMeters(pt, to: m4Trace.polylines) < 5.0)
        }
    }

    @Test("Aucun train fantôme immobile sur segments nuls et progression fluide dans le temps")
    @MainActor
    func noStationaryGhostTrainsAndContinuousMotion() async throws {
        let service = LiveVehiclePositionService.shared
        service.prepareIfNeeded()

        let idfTL = MKMapPoint(CLLocationCoordinate2D(latitude: 49.05, longitude: 2.05))
        let idfBR = MKMapPoint(CLLocationCoordinate2D(latitude: 48.65, longitude: 2.65))
        let idfRect = MKMapRect(
            x: min(idfTL.x, idfBR.x),
            y: min(idfTL.y, idfBR.y),
            width: abs(idfBR.x - idfTL.x),
            height: abs(idfBR.y - idfTL.y)
        )

        var parisCal = Calendar(identifier: .gregorian)
        parisCal.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
        let t0 = parisCal.date(bySettingHour: 12, minute: 10, second: 0, of: Date()) ?? Date()

        var vehiclesT0: [LiveVehicle] = []
        for _ in 0..<120 {
            vehiclesT0 = service.activeVehicles(
                at: t0,
                visibleRect: idfRect,
                zoomLatitudeDelta: 0.10,
                activeCategories: ["Métro", "RER / Train", "Tram", "Bus"],
                favoriteLines: [],
                focusedLine: nil,
                journey: nil,
                selectedVehicleId: nil
            )
            if !vehiclesT0.isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(!vehiclesT0.isEmpty)

        // Aucun véhicule ne doit être bloqué sur deux arrêts identiques
        for v in vehiclesT0 {
            #expect(v.previousStopName != v.nextStopName)
        }

        // 8 secondes plus tard, les trains en circulation ont bien avancé
        let t1 = t0.addingTimeInterval(8.0)
        let vehiclesT1 = service.activeVehicles(
            at: t1,
            visibleRect: idfRect,
            zoomLatitudeDelta: 0.10,
            activeCategories: ["Métro", "RER / Train", "Tram", "Bus"],
            favoriteLines: [],
            focusedLine: nil,
            journey: nil,
            selectedVehicleId: nil
        )
        let byId1 = Dictionary(uniqueKeysWithValues: vehiclesT1.map { ($0.id, $0) })
        let movingCount = vehiclesT0.filter { v0 in
            guard !v0.isAtStation, let v1 = byId1[v0.id] else { return false }
            let dLat = (v1.coordinate.latitude - v0.coordinate.latitude) * 111_319.5
            let dLon = (v1.coordinate.longitude - v0.coordinate.longitude) * cos(v0.coordinate.latitude * .pi / 180.0) * 111_319.5
            return hypot(dLat, dLon) > 5.0
        }.count
        #expect(movingCount > 0)
    }

    @Test("Calibration temps réel SIRI : un retard recule la position du blob et augmente le temps restant")
    func siriDelayShiftsVehicleProgressBackwardAndIncreasesRemainingTime() {
        let departure = 43_200.0
        let arrival = 43_290.0
        let now = 43_245.0

        let effectiveFromExpected = LiveVehiclePositionService.effectiveDelaySeconds(
            scheduledArrival: arrival,
            siriExpectedArrival: arrival + 120.0,
            siriDelaySeconds: nil,
            lineDelaySeconds: nil
        )
        #expect(effectiveFromExpected == 120)

        let onTime = LiveVehiclePositionService.calibratedScheduleState(
            nowSeconds: now,
            departureTime: departure,
            arrivalTime: arrival,
            delaySeconds: 0
        )
        let delayed = LiveVehiclePositionService.calibratedScheduleState(
            nowSeconds: now,
            departureTime: departure,
            arrivalTime: arrival,
            delaySeconds: 30
        )

        #expect(delayed.travelT < onTime.travelT)
        #expect(delayed.remainingSeconds == onTime.remainingSeconds + 30)
        #expect(!delayed.isAtStation)
    }

    @Test("Centrage du blob sur les extrémités de station (zéro téléportation) et composition train long")
    func centeredStationBlobAndTrainLengthComposition() {
        let start = CLLocationCoordinate2D(latitude: 48.8500, longitude: 2.3400)
        let end = CLLocationCoordinate2D(latitude: 48.8530, longitude: 2.3400)
        let dLat = (end.latitude - start.latitude) * 111_319.5

        let startSlice = LiveVehiclePositionService.centeredSliceForTesting(
            [start, end],
            centerDistanceMeters: 0.0,
            halfLengthMeters: 50.0
        )
        #expect(startSlice.count >= 2)
        if let first = startSlice.first, let last = startSlice.last {
            let midLat = (first.latitude + last.latitude) * 0.5
            let errM = abs(midLat - start.latitude) * 111_319.5
            #expect(errM < 1.0)
        }

        let endSlice = LiveVehiclePositionService.centeredSliceForTesting(
            [start, end],
            centerDistanceMeters: dLat,
            halfLengthMeters: 50.0
        )
        #expect(endSlice.count >= 2)
        if let first = endSlice.first, let last = endSlice.last {
            let midLat = (first.latitude + last.latitude) * 0.5
            let errM = abs(midLat - end.latitude) * 111_319.5
            #expect(errM < 1.0)
        }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
        let midday = cal.date(bySettingHour: 12, minute: 0, second: 0, of: Date()) ?? Date()
        #expect(LiveVehiclePositionService.defaultComposition(for: .rer, lineCode: "A", at: midday, calendar: cal) == .doubleUnit)
        #expect(LiveVehiclePositionService.defaultComposition(for: .metro, lineCode: "1", at: midday, calendar: cal) == .singleUnit)
    }

    @Test("Cinématique RATP trapézoïdale : 0 en station, accélération franche, palier et freinage")
    func instantaneousSpeedFollowsTrapezoidalRATPProfile() {
        let segMeters = 900.0
        let duration = 90.0

        let atDeparture = LiveVehiclePositionService.instantaneousSpeedKmh(
            segmentMeters: segMeters,
            durationSeconds: duration,
            elapsedSeconds: 1.0,
            transportType: .metro,
            lineCode: "14"
        )
        let earlyRampM14 = LiveVehiclePositionService.instantaneousSpeedKmh(
            segmentMeters: segMeters,
            durationSeconds: duration,
            elapsedSeconds: 18.0,
            transportType: .metro,
            lineCode: "14"
        )
        let earlyRampM9 = LiveVehiclePositionService.instantaneousSpeedKmh(
            segmentMeters: segMeters,
            durationSeconds: duration,
            elapsedSeconds: 18.0,
            transportType: .metro,
            lineCode: "9"
        )
        let cruiseA = LiveVehiclePositionService.instantaneousSpeedKmh(
            segmentMeters: segMeters,
            durationSeconds: duration,
            elapsedSeconds: 35.0,
            transportType: .metro,
            lineCode: "14"
        )
        let cruiseB = LiveVehiclePositionService.instantaneousSpeedKmh(
            segmentMeters: segMeters,
            durationSeconds: duration,
            elapsedSeconds: 55.0,
            transportType: .metro,
            lineCode: "14"
        )
        let atArrival = LiveVehiclePositionService.instantaneousSpeedKmh(
            segmentMeters: segMeters,
            durationSeconds: duration,
            elapsedSeconds: 89.0,
            transportType: .metro,
            lineCode: "14"
        )

        #expect(atDeparture == 0)
        #expect(earlyRampM14 > earlyRampM9)
        #expect(cruiseA >= earlyRampM14)
        #expect(abs(cruiseA - cruiseB) <= 1)
        #expect(atArrival == 0)

        // Interstation rapide type ligne 14 (1 500 m en 120 s GTFS) -> croisière réaliste 60-80 km/h
        let m14FastCruise = LiveVehiclePositionService.instantaneousSpeedKmh(
            segmentMeters: 1_500.0,
            durationSeconds: 120.0,
            elapsedSeconds: 60.0,
            transportType: .metro,
            lineCode: "14"
        )
        #expect((60...80).contains(m14FastCruise))

        // Interstation urbaine RER C (1 100 m en 60 s GTFS) -> plafonnée <= 70 km/h (jamais 110 km/h)
        let rerCUrbanSpeed = LiveVehiclePositionService.instantaneousSpeedKmh(
            segmentMeters: 1_100.0,
            durationSeconds: 60.0,
            elapsedSeconds: 30.0,
            transportType: .rer,
            lineCode: "C"
        )
        #expect(rerCUrbanSpeed <= 70)

        // Courbe en S douce : démarrage progressif et hiérarchie d'accélération réaliste
        let m14Params = LiveVehiclePositionService.kinematicParameters(for: .metro, lineCode: "14")
        let m9Params = LiveVehiclePositionService.kinematicParameters(for: .metro, lineCode: "9")
        let rerParams = LiveVehiclePositionService.kinematicParameters(for: .rer, lineCode: "E")
        let transilienParams = LiveVehiclePositionService.kinematicParameters(for: .transilien, lineCode: "R")
        #expect(m14Params.accel > m9Params.accel)
        #expect(m9Params.accel > rerParams.accel)
        #expect(rerParams.accel > transilienParams.accel)

        // RER E sur tronçon rapide (2 800 m en 180 s, sinuosité 1.12) : atteint ~120 km/h malgré la marge horaire
        let rerEPeak = stride(from: 0.0, through: 180.0, by: 2.0).map { t in
            LiveVehiclePositionService.trapezoidalMotionState(
                segmentMeters: 2_800.0,
                durationSeconds: 180.0,
                elapsedSeconds: t,
                transportType: .rer,
                lineCode: "E",
                sinuosityRatio: 1.12
            ).speedKmh
        }.max() ?? 0
        #expect(rerEPeak >= 115 && rerEPeak <= 120)

        // Vérifier que travelT est strictement monotone de 0.0 à 1.0 sur le même tronçon RER E
        var prevT = -1.0
        for sec in stride(from: 0.0, through: 180.0, by: 2.0) {
            let curT = LiveVehiclePositionService.trapezoidalMotionState(
                segmentMeters: 2_800.0,
                durationSeconds: 180.0,
                elapsedSeconds: sec,
                transportType: .rer,
                lineCode: "E",
                sinuosityRatio: 1.12
            ).travelT
            #expect(curT >= prevT)
            prevT = curT
        }
        #expect(prevT == 1.0)
    }

    @Test("Recalage temps réel par départs live : choisit le passage le plus proche dans la fenêtre [-120s, +900s]")
    func liveDepartureMatchingDelayWindow() {
        let scheduled = Date(timeIntervalSince1970: 1_765_000_000)
        let delayed = scheduled.addingTimeInterval(180)
        let nextTrain = scheduled.addingTimeInterval(480)
        let tooLate = scheduled.addingTimeInterval(1_200)

        let matched = LiveVehiclePositionService.matchedLiveDepartureDelaySeconds(
            scheduledArrival: scheduled,
            liveDepartureDates: [nextTrain, delayed, tooLate]
        )
        #expect(matched == 180)

        let outOfWindow = LiveVehiclePositionService.matchedLiveDepartureDelaySeconds(
            scheduledArrival: scheduled,
            liveDepartureDates: [tooLate]
        )
        #expect(outOfWindow == nil)
    }

    @Test("Simulation 10 minutes d'une rame Métro 14 en mode temps réel : zéro téléportation")
    @MainActor
    func tenMinuteMetro14RealTimeSimulationNoTeleportation() async throws {
        struct GeoFeature: Decodable {
            struct Geometry: Decodable { let coordinates: [[Double]] }
            struct Properties: Decodable { let res_com: String }
            let geometry: Geometry
            let properties: Properties
        }
        struct GeoCollection: Decodable { let features: [GeoFeature] }

        let url = try #require(
            Bundle.main.url(forResource: "traces-du-reseau-ferre-idf", withExtension: "geojson")
                ?? Bundle.allBundles.compactMap {
                    $0.url(forResource: "traces-du-reseau-ferre-idf", withExtension: "geojson")
                }.first
        )
        let data = try Data(contentsOf: url)
        let collection = try JSONDecoder().decode(GeoCollection.self, from: data)
        let rawPolys: [MKPolyline] = collection.features.compactMap { feat in
            guard feat.properties.res_com == "METRO 14" else { return nil }
            let coords = feat.geometry.coordinates.compactMap { pt -> CLLocationCoordinate2D? in
                guard pt.count >= 2 else { return nil }
                return CLLocationCoordinate2D(latitude: pt[1], longitude: pt[0])
            }
            guard coords.count >= 2 else { return nil }
            return MKPolyline(coordinates: coords, count: coords.count)
        }
        let m14Trace = LineTrace(
            id: "14",
            name: "14",
            color: .purple,
            polylines: MapDataService.stitchAndSmoothPolylines(rawPolys, transportType: .metro),
            type: .metro
        )

        let service = LiveVehiclePositionService.shared
        service.prepareIfNeeded()
        service.syncMapLines(from: [m14Trace])

        let m14Preview = FocusedLinePreview(
            id: "preview_m14_10min",
            lineName: "14",
            type: .metro,
            color: .purple,
            polylines: m14Trace.polylines,
            stops: [],
            showDirectionArrows: false
        )

        let idfTL = MKMapPoint(CLLocationCoordinate2D(latitude: 49.00, longitude: 2.20))
        let idfBR = MKMapPoint(CLLocationCoordinate2D(latitude: 48.70, longitude: 2.50))
        let idfRect = MKMapRect(
            x: min(idfTL.x, idfBR.x),
            y: min(idfTL.y, idfBR.y),
            width: abs(idfBR.x - idfTL.x),
            height: abs(idfBR.y - idfTL.y)
        )

        var parisCal = Calendar(identifier: .gregorian)
        parisCal.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
        let startTime = parisCal.date(bySettingHour: 12, minute: 0, second: 0, of: Date()) ?? Date()

        var seedVehicles: [LiveVehicle] = []
        for _ in 0..<120 {
            seedVehicles = service.activeVehicles(
                at: startTime,
                visibleRect: idfRect,
                zoomLatitudeDelta: 0.08,
                activeCategories: ["Métro"],
                favoriteLines: [],
                focusedLine: m14Preview,
                journey: nil,
                selectedVehicleId: nil
            )
            if !seedVehicles.isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let initialTrain = try #require(seedVehicles.first)
        let trackedId = initialTrain.id

        var previousCoord: CLLocationCoordinate2D? = nil
        var previousSegment: (String, String)? = nil
        var previousProgress: Double = 0
        var maxStepMeters: Double = 0
        var reverseJumpsOnSameSegment = 0
        var visitedStops = Set<String>()

        for sec in 0...600 {
            let t = startTime.addingTimeInterval(TimeInterval(sec))

            switch sec {
            case 40:
                service.applyRealTimeTripTargetDelayForTesting(vehicleId: trackedId, transportType: .metro, delaySeconds: 25, at: t)
            case 120:
                // Valeur aberrante (+150 s = train suivant sur la ligne 14) : doit être rejetée
                service.applyRealTimeTripTargetDelayForTesting(vehicleId: trackedId, transportType: .metro, delaySeconds: 150, at: t)
            case 220:
                service.applyRealTimeTripTargetDelayForTesting(vehicleId: trackedId, transportType: .metro, delaySeconds: 45, at: t)
            case 360:
                service.applyRealTimeTripTargetDelayForTesting(vehicleId: trackedId, transportType: .metro, delaySeconds: 10, at: t)
            case 480:
                service.applyRealTimeTripTargetDelayForTesting(vehicleId: trackedId, transportType: .metro, delaySeconds: -15, at: t)
            default:
                break
            }

            let list = service.activeVehicles(
                at: t,
                visibleRect: idfRect,
                zoomLatitudeDelta: 0.08,
                activeCategories: ["Métro"],
                favoriteLines: [],
                focusedLine: m14Preview,
                journey: nil,
                selectedVehicleId: trackedId
            )

            guard let current = list.first(where: { $0.id == trackedId }) else {
                // La rame a atteint son terminus en moins de 10 min
                break
            }

            visitedStops.insert(current.previousStopName)
            visitedStops.insert(current.nextStopName)

            if let prev = previousCoord {
                let dLat = (current.coordinate.latitude - prev.latitude) * 111_319.5
                let dLon = (current.coordinate.longitude - prev.longitude) * cos(prev.latitude * .pi / 180.0) * 111_319.5
                let stepMeters = hypot(dLat, dLon)
                maxStepMeters = max(maxStepMeters, stepMeters)
            }

            let seg = (current.previousStopName, current.nextStopName)
            if let prevSeg = previousSegment, prevSeg == seg {
                if current.segmentProgress + 1e-4 < previousProgress {
                    reverseJumpsOnSameSegment += 1
                }
            }

            previousCoord = current.coordinate
            previousSegment = seg
            previousProgress = current.segmentProgress
        }

        // Vérifier que le +150 s aberrant n'a pas été appliqué
        let smoothedAfterOutlier = service.currentSmoothedDelay(
            forVehicleId: trackedId,
            at: startTime.addingTimeInterval(150)
        )
        if let smoothedAfterOutlier {
            #expect(smoothedAfterOutlier < 60.0)
        }

        #expect(visitedStops.count >= 3)
        #expect(maxStepMeters < 45.0)
        #expect(reverseJumpsOnSameSegment == 0)
    }

    @Test("Desserte temps réel RER C ELAO : exclut les arrêts sautés (Ivry..Athis-Mons) et rejette les faux matchs sans direction")
    func rerCSkippedStopsAndStrictDirectionMatching() throws {
        let service = LiveVehiclePositionService.shared
        let testVehicleId = "test_rer_c_elao_147441"
        defer { service.clearLiveJourneyStopsForTesting(vehicleId: testVehicleId) }

        let cal = Calendar(identifier: .gregorian)
        var parisCal = cal
        parisCal.timeZone = TimeZone(identifier: "Europe/Paris")!
        let today = parisCal.startOfDay(for: Date())
        let evalDate = today.addingTimeInterval(17 * 3600 + 30 * 60) // 17:30:00 (entre BFM 17:27:10 et Juvisy 17:37:00)

        let liveStops: [VehicleJourneyStop] = [
            VehicleJourneyStop(id: "sp_bfm", stopAreaId: "sa_bfm", name: "Bibliothèque François Mitterrand", lat: 48.8289, lon: 2.3777, arrivalTime: "172550", departureTime: "172710", baseArrivalTime: nil, baseDepartureTime: nil, skippedStop: false),
            VehicleJourneyStop(id: "sp_ivry", stopAreaId: "sa_ivry", name: "Ivry-sur-Seine", lat: 48.8135, lon: 2.3917, arrivalTime: "172710", departureTime: "172710", baseArrivalTime: nil, baseDepartureTime: nil, skippedStop: true),
            VehicleJourneyStop(id: "sp_vitry", stopAreaId: "sa_vitry", name: "Vitry-sur-Seine", lat: 48.8005, lon: 2.4024, arrivalTime: "172710", departureTime: "172710", baseArrivalTime: nil, baseDepartureTime: nil, skippedStop: true),
            VehicleJourneyStop(id: "sp_ard", stopAreaId: "sa_ard", name: "Les Ardoines", lat: 48.7825, lon: 2.4085, arrivalTime: "172710", departureTime: "172710", baseArrivalTime: nil, baseDepartureTime: nil, skippedStop: true),
            VehicleJourneyStop(id: "sp_choisy", stopAreaId: "sa_choisy", name: "Choisy-le-Roi", lat: 48.7639, lon: 2.4114, arrivalTime: "172710", departureTime: "172710", baseArrivalTime: nil, baseDepartureTime: nil, skippedStop: true),
            VehicleJourneyStop(id: "sp_juv", stopAreaId: "sa_juv", name: "Juvisy", lat: 48.6897, lon: 2.3834, arrivalTime: "173700", departureTime: "173800", baseArrivalTime: nil, baseDepartureTime: nil, skippedStop: false),
            VehicleJourneyStop(id: "sp_sav", stopAreaId: "sa_sav", name: "Savigny-sur-Orge", lat: 48.6761, lon: 2.3526, arrivalTime: "173800", departureTime: "173800", baseArrivalTime: nil, baseDepartureTime: nil, skippedStop: true),
            VehicleJourneyStop(id: "sp_bre", stopAreaId: "sa_bre", name: "Brétigny", lat: 48.6069, lon: 2.3025, arrivalTime: "174550", departureTime: "174650", baseArrivalTime: nil, baseDepartureTime: nil, skippedStop: false),
            VehicleJourneyStop(id: "sp_sme", stopAreaId: "sa_sme", name: "Saint-Martin d'Étampes", lat: 48.4278, lon: 2.1444, arrivalTime: "181550", departureTime: "181550", baseArrivalTime: nil, baseDepartureTime: nil, skippedStop: false)
        ]
        service.applyLiveJourneyStopsForTesting(vehicleId: testVehicleId, stops: liveStops, fetchedAt: evalDate)

        let vehicle = LiveVehicle(
            id: testVehicleId,
            tripId: nil,
            lineCode: "C",
            lineDisplayName: "RER C",
            transportType: .rer,
            colorHex: "FFBE00",
            coordinate: CLLocationCoordinate2D(latitude: 48.80, longitude: 2.39),
            bearingDegrees: 180,
            originName: "Versailles-Château Rive Gauche",
            terminusName: "Étampes",
            previousStopName: "Ivry-sur-Seine",
            nextStopName: "Vitry-sur-Seine",
            segmentProgress: 0.5,
            secondsToNextStop: 120
        )

        let detail = try #require(service.tripDetail(for: vehicle, at: evalDate))
        let stopNames = detail.stops.filter { !$0.isCancelled }.map(\.stopName)
        let cancelledNames = detail.stops.filter(\.isCancelled).map(\.stopName)
        #expect(stopNames == ["Bibliothèque François Mitterrand", "Juvisy", "Brétigny", "Saint-Martin d'Étampes"])
        #expect(cancelledNames.isEmpty)
        #expect(detail.currentSegmentIndex == 0)
        #expect(detail.stops.first(where: { $0.stopName == "Juvisy" })?.isNextStop == true)

        // Vérifier le matching strict de direction pour RER :
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Europe/Paris")!

        let scheduledJuvisy = today.addingTimeInterval(17 * 3600 + 37 * 60)
        let omnibusDep = Departure(
            displayInformations: DisplayInformations(
                direction: "Juvisy (Juvisy-sur-Orge)",
                label: "C",
                code: "C",
                color: "FFBE00",
                commercial_mode: "RER",
                network: "RER",
                textColor: "000000",
                name: "C"
            ),
            stopDateTime: StopDateTime(departureDateTime: formatter.string(from: scheduledJuvisy.addingTimeInterval(60))),
            vehicleJourneyId: "vj_omnibus_juvisy"
        )
        let noMatch = LiveVehiclePositionService.matchLiveDepartureForCalibration(
            departures: [omnibusDep],
            lineCode: "C",
            terminusName: "Saint-Martin d'Étampes",
            transportType: .rer,
            scheduledArrival: scheduledJuvisy,
            maxWindowSeconds: 900
        )
        #expect(noMatch == nil)

        let etampesDep = Departure(
            displayInformations: DisplayInformations(
                direction: "Saint-Martin d'Étampes (Étampes)",
                label: "C",
                code: "C",
                color: "FFBE00",
                commercial_mode: "RER",
                network: "RER",
                textColor: "000000",
                name: "C"
            ),
            stopDateTime: StopDateTime(departureDateTime: formatter.string(from: scheduledJuvisy.addingTimeInterval(60))),
            vehicleJourneyId: "vj_elao_etampes"
        )
        let matched = try #require(LiveVehiclePositionService.matchLiveDepartureForCalibration(
            departures: [omnibusDep, etampesDep],
            lineCode: "C",
            terminusName: "Saint-Martin d'Étampes",
            transportType: .rer,
            scheduledArrival: scheduledJuvisy,
            maxWindowSeconds: 900
        ))
        #expect(matched.departure.vehicleJourneyId == "vj_elao_etampes")
        #expect(matched.delaySeconds == 60)
    }

    @Test("Temps d'arrêt par ligne et messages précis d'arrivée / départ à quai")
    func stationDwellTimesAndPlatformPhrases() {
        #expect(LiveVehiclePositionService.expectedStationDwellSeconds(for: .metro, lineCode: "14", stationName: "Châtelet") == 28)
        #expect(LiveVehiclePositionService.expectedStationDwellSeconds(for: .metro, lineCode: "14", stationName: "Olympiades") == 22)
        #expect(LiveVehiclePositionService.expectedStationDwellSeconds(for: .rer, lineCode: "A", stationName: "Châtelet - Les Halles") == 50)
        #expect(LiveVehiclePositionService.expectedStationDwellSeconds(for: .transilien, lineCode: "R", stationName: "Gare de Lyon") == 65)

        let atDep = LiveVehiclePositionService.trapezoidalMotionState(
            segmentMeters: 1_200,
            durationSeconds: 120,
            elapsedSeconds: 4,
            transportType: .rer,
            lineCode: "A",
            departureStationName: "Châtelet - Les Halles",
            arrivalStationName: "Gare de Lyon"
        )
        #expect(atDep.isAtStation)
        #expect((atDep.departureRemainingSeconds ?? 0) > 15)

        let depPhrase = LiveVehicle.formatStationStatusPhrase(
            segmentProgress: atDep.travelT,
            isAtStation: atDep.isAtStation,
            previousStopName: "Châtelet - Les Halles",
            nextStopName: "Gare de Lyon",
            departureSecondsRemaining: atDep.departureRemainingSeconds,
            nextStopDwellSeconds: 50
        )
        #expect(depPhrase.contains("À quai à Châtelet - Les Halles") && depPhrase.contains("Départ dans"))

        let arrPhrase = LiveVehicle.formatStationStatusPhrase(
            segmentProgress: 1.0,
            isAtStation: true,
            previousStopName: "Châtelet - Les Halles",
            nextStopName: "Gare de Lyon",
            departureSecondsRemaining: nil,
            nextStopDwellSeconds: 50
        )
        #expect(arrPhrase == "À quai à Gare de Lyon • Arrêt ~50 s")
    }

    @Test("Alignement complet de toutes les stations Métro et RER sur leur polyline")
    func allMetroAndRERStationsAlignOnTheirOwnPolyline() throws {
        let dataset = try #require(MapDataService.buildOfflineParisRailDatasetForAudit())
        let lines = dataset.lines
        let stations = dataset.stations

        func normKey(_ name: String, _ type: TransportType) -> String {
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

        func minDistanceMeters(_ coord: CLLocationCoordinate2D, to polylines: [MKPolyline]) -> Double {
            MapDataService.closestPointOnPolylines(coord, polylines: polylines, maxDist: 100_000.0)?.distance ?? .infinity
        }

        var polylinesByKey: [String: [MKPolyline]] = [:]
        for line in lines {
            let key = "\(line.type.rawValue)_\(normKey(line.name, line.type))"
            polylinesByKey[key, default: []].append(contentsOf: line.polylines)
        }

        // 1. Toutes les lignes Métro (1..14, 3bis, 7bis, 15..18) et RER (A..E) :
        // chaque quai et chaque coordonnée focalisée doit être à <= 1.0 m de sa polyline.
        var checkedMetroRerLinks = 0
        for station in stations {
            for line in station.lines where line.type == .metro || line.type == .rer {
                let key = "\(line.type.rawValue)_\(normKey(line.name, line.type))"
                guard let polylines = polylinesByKey[key], !polylines.isEmpty else {
                    continue
                }
                let hasPlatform = station.platforms.contains {
                    $0.type == line.type && normKey($0.lineName, $0.type) == normKey(line.name, line.type)
                }
                #expect(hasPlatform, "Quai manquant pour \(station.name) sur \(key)")

                let coord = MapViewControllerBridge.Coordinator.snappedLineCoordinate(for: station, line: line)
                let dist = minDistanceMeters(coord, to: polylines)
                #expect(dist <= 1.0, "Station \(station.name) (\(key)) trop loin de sa polyline: \(dist) m")
                checkedMetroRerLinks += 1
            }
        }
        #expect(checkedMetroRerLinks > 400)

        // 2. Comptages exacts et alignement FocusedLinePreview sur Ligne 14, Ligne 12 et les grandes lignes
        let m14Stations = stations.filter { $0.lines.contains(StationLine(name: "14", type: .metro)) }
        #expect(m14Stations.count == 21, "Ligne 14 attendue: 21 stations, trouvées: \(m14Stations.count)")
        for forbiddenName in ["M.I.N. Porte de Thiais", "Chevilly \"Trois Communes\"", "Kremlin-Bicêtre Hôpital", "Pont Cardinet", "Saint-Ouen RER", "Villejuif Institut Gustave Roussy"] {
            #expect(!m14Stations.contains(where: { $0.name == forbiddenName }), "Doublon GPE L14 trouvé: \(forbiddenName)")
        }

        let m12Stations = stations.filter { $0.lines.contains(StationLine(name: "12", type: .metro)) }
        #expect(m12Stations.count == 31, "Ligne 12 attendue: 31 stations, trouvées: \(m12Stations.count)")

        for (lineName, type) in [
            ("14", TransportType.metro), ("12", .metro), ("4", .metro), ("1", .metro), ("8", .metro),
            ("A", .rer), ("B", .rer), ("C", .rer), ("D", .rer), ("E", .rer)
        ] {
            let key = "\(type.rawValue)_\(normKey(lineName, type))"
            let polylines = try #require(polylinesByKey[key])
            let focusedLine = StationLine(name: lineName, type: type)
            let lineStops = stations.filter { $0.lines.contains(where: { $0.type == type && normKey($0.name, type) == normKey(lineName, type) }) }
            #expect(!lineStops.isEmpty)
            for stop in lineStops {
                let focusedCoord = MapViewControllerBridge.Coordinator.snappedLineCoordinate(for: stop, line: focusedLine)
                let d = minDistanceMeters(focusedCoord, to: polylines)
                #expect(d <= 1.0, "FocusedLine \(key) station \(stop.name) hors polyline: \(d) m")
            }
        }

        // 3. Intégrité des stations (aucune fusion abusive ni collision à 0m)
        let stLazare = try #require(stations.first(where: { $0.name == "Saint-Lazare" }))
        #expect(!stLazare.lines.contains(StationLine(name: "9", type: .metro)))
        #expect(stations.contains(where: { $0.name == "Saint-Augustin" }))
        #expect(stations.contains(where: { $0.name == "Gaîté" }))
        #expect(stations.contains(where: { $0.name == "Nanterre-Préfecture" }))
        #expect(stations.contains(where: { $0.name == "Nanterre - La Folie" }))
        #expect(stations.contains(where: { $0.name == "Michel Ange-Molitor" }))
        #expect(stations.contains(where: { $0.name == "Michel Ange-Auteuil" }))

        if let romainville = stations.first(where: { $0.name == "Romainville - Carnot" }) {
            #expect(!romainville.lines.contains(StationLine(name: "T1", type: .tram)))
        }

        let victorHugo = try #require(stations.first(where: { $0.name == "Victor Hugo" && $0.lines.contains(StationLine(name: "2", type: .metro)) }))
        #expect(!victorHugo.lines.contains(StationLine(name: "T1", type: .tram)))
        let anatoleFrance = try #require(stations.first(where: { $0.name == "Anatole France" && $0.lines.contains(StationLine(name: "3", type: .metro)) }))
        #expect(!anatoleFrance.lines.contains(StationLine(name: "T1", type: .tram)))
        if let poissyGambetta = stations.first(where: { $0.name == "Poissy-Gambetta" }) {
            #expect(!poissyGambetta.lines.contains(StationLine(name: "E", type: .rer)))
        }

        func coordFor(_ stationName: String, line: StationLine) throws -> CLLocationCoordinate2D {
            let st = try #require(stations.first(where: { $0.name == stationName && $0.lines.contains(line) }))
            return MapViewControllerBridge.Coordinator.snappedLineCoordinate(for: st, line: line)
        }
        let palaisRoyal = try coordFor("Palais Royal - Musée du Louvre", line: StationLine(name: "1", type: .metro))
        let louvreRivoli = try coordFor("Louvre-Rivoli", line: StationLine(name: "1", type: .metro))
        #expect(MKMapPoint(palaisRoyal).distance(to: MKMapPoint(louvreRivoli)) > 200.0)

        let charenton = try coordFor("Porte de Charenton", line: StationLine(name: "8", type: .metro))
        let doree = try coordFor("Porte Dorée", line: StationLine(name: "8", type: .metro))
        #expect(MKMapPoint(charenton).distance(to: MKMapPoint(doree)) > 200.0)

        let foch = try coordFor("Avenue Foch", line: StationLine(name: "C", type: .rer))
        let henriMartin = try coordFor("Avenue Henri Martin", line: StationLine(name: "C", type: .rer))
        #expect(MKMapPoint(foch).distance(to: MKMapPoint(henriMartin)) > 200.0)

        // 4. Annotations .minimal, .medium et .detailed alignées sur leur propre polyline
        let activeCats: Set<String> = ["Métro", "RER / Train", "Tram", "Bus"]
        let keyHubNames: Set<String> = ["Bibliothèque François Mitterrand", "Montparnasse", "Saint-Lazare", "Châtelet", "Madeleine", "Gare de Lyon"]
        let keyHubs = stations.filter { keyHubNames.contains($0.name) }
        #expect(keyHubs.count >= 6)

        for zoomLevel in [StationMapZoomLevel.minimal, .medium, .detailed] {
            let annos = MapViewControllerBridge.Coordinator.buildAnnotations(
                for: stations,
                zoomLevel: zoomLevel,
                activeCategories: activeCats,
                favoriteStationIds: []
            )
            #expect(!annos.isEmpty)
            for anno in annos {
                if let focused = anno.focusedLine {
                    guard focused.type == .metro || focused.type == .rer else { continue }
                    let key = "\(focused.type.rawValue)_\(normKey(focused.name, focused.type))"
                    if let polys = polylinesByKey[key], !polys.isEmpty {
                        let d = minDistanceMeters(anno.coordinate, to: polys)
                        #expect(d <= 1.0, "Annotation \(anno.station.name) (\(key), zoom=\(zoomLevel)) hors polyline: \(d) m")
                    }
                } else {
                    let nonBusLines = anno.station.lines.filter { $0.type != .bus }
                    let minDistAnyLine = nonBusLines.compactMap { line -> Double? in
                        let key = "\(line.type.rawValue)_\(normKey(line.name, line.type))"
                        guard let polys = polylinesByKey[key], !polys.isEmpty else { return nil }
                        return minDistanceMeters(anno.coordinate, to: polys)
                    }.min()
                    if let minDistAnyLine {
                        #expect(minDistAnyLine <= 1.0, "Annotation unifiée \(anno.station.name) (zoom=\(zoomLevel)) hors polyline: \(minDistAnyLine) m")
                    }
                }
            }
        }
    }

    @Test("Sélection d'un train conserve son blob visible et attribue les codes missions RER/Transilien")
    @MainActor
    func selectedVehicleRemainsVisibleAndMissionCodesArePopulated() async throws {
        let service = LiveVehiclePositionService.shared
        service.prepareIfNeeded()

        var parisCal = Calendar(identifier: .gregorian)
        parisCal.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
        let noon = parisCal.date(bySettingHour: 12, minute: 0, second: 0, of: Date()) ?? Date()

        let region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 48.8566, longitude: 2.3522),
            span: MKCoordinateSpan(latitudeDelta: 0.12, longitudeDelta: 0.16)
        )
        let tl = MKMapPoint(CLLocationCoordinate2D(latitude: region.center.latitude + 0.06, longitude: region.center.longitude - 0.08))
        let br = MKMapPoint(CLLocationCoordinate2D(latitude: region.center.latitude - 0.06, longitude: region.center.longitude + 0.08))
        let rect = MKMapRect(x: min(tl.x, br.x), y: min(tl.y, br.y), width: abs(br.x - tl.x), height: abs(br.y - tl.y))

        var initial: [LiveVehicle] = []
        for _ in 0..<120 {
            initial = service.activeVehicles(
                at: noon,
                visibleRect: rect,
                zoomLatitudeDelta: 0.12,
                activeCategories: ["Métro", "RER / Train", "Tram", "Bus"],
                favoriteLines: [],
                focusedLine: nil,
                journey: nil,
                selectedVehicleId: nil
            )
            if !initial.isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let target = try #require(initial.first)

        // Même avec allowSynchronousColdScan: false (cas rendu 60fps carte), le blob sélectionné reste visible immédiatement
        let immediateAfterTap = service.activeVehicles(
            at: noon.addingTimeInterval(0.05),
            visibleRect: rect,
            zoomLatitudeDelta: 0.12,
            activeCategories: ["Métro", "RER / Train", "Tram", "Bus"],
            favoriteLines: [],
            focusedLine: nil,
            journey: nil,
            selectedVehicleId: target.id,
            allowSynchronousColdScan: false
        )
        #expect(immediateAfterTap.contains(where: { $0.id == target.id }))

        // Vérifier le catalogue de codes missions RER / Transilien
        #expect(MissionCodeCatalog.missionCode(forLine: "C", type: .rer, originName: "Versailles-Château", terminusName: "Juvisy") == "JILL")
        #expect(MissionCodeCatalog.missionCode(forLine: "C", type: .rer, originName: "Juvisy", terminusName: "Versailles-Château Rive Gauche") == "VICK")
        #expect(MissionCodeCatalog.missionCode(forLine: "D", type: .rer, originName: "Creil", terminusName: "Corbeil-Essonnes") == "ROPO")
        #expect(MissionCodeCatalog.missionCode(forLine: "E", type: .rer, originName: "Tournan", terminusName: "Nanterre-La Folie") == "TAXE")
        #expect(MissionCodeCatalog.routeSummary(forMission: "JUJU", lineCode: "C", type: .rer) == "Vers Juvisy")

        // Vérifier les courses après minuit (00:28) : pas de décalage +24h (+1440 min) sur tripDetail
        let afterMidnight = parisCal.date(bySettingHour: 0, minute: 28, second: 0, of: Date()) ?? Date()
        let nightVehicles = service.activeVehicles(
            at: afterMidnight,
            visibleRect: rect,
            zoomLatitudeDelta: 0.12,
            activeCategories: ["Métro", "RER / Train", "Tram", "Bus"],
            favoriteLines: [],
            focusedLine: nil,
            journey: nil,
            selectedVehicleId: nil
        )
        if let nightTrain = nightVehicles.first,
           let nightDetail = service.tripDetail(for: nightTrain, at: afterMidnight),
           let firstStopDate = nightDetail.stops.first?.estimatedDate,
           let lastStopDate = nightDetail.stops.last?.estimatedDate {
            #expect(nightDetail.remainingMinutesToTerminus < 180)
            #expect(firstStopDate <= afterMidnight.addingTimeInterval(60.0))
            #expect(lastStopDate.timeIntervalSince(afterMidnight) < 10_800.0)
        }

        // Vérifier le maintien à quai tant que le "0" (arrivée imminente) est actif en temps réel
        let holdTrain = target
        let noonSec = 12.0 * 3600.0
        service.applyRealTimeDelayForTesting(
            lineCode: holdTrain.lineCode,
            stopName: holdTrain.previousStopName,
            delaySeconds: 0,
            expectedArrivalSeconds: noonSec,
            expectedDepartureSeconds: noonSec + 25.0,
            isImminentZero: true,
            fetchedAt: noon
        )
        let heldVehicles = service.activeVehicles(
            at: noon.addingTimeInterval(15.0),
            visibleRect: rect,
            zoomLatitudeDelta: 0.12,
            activeCategories: ["Métro", "RER / Train", "Tram", "Bus"],
            favoriteLines: [],
            focusedLine: nil,
            journey: nil,
            selectedVehicleId: holdTrain.id
        )
        if let held = heldVehicles.first(where: { $0.id == holdTrain.id }) {
            #expect(held.isAtStation == true)
            #expect(held.estimatedSpeedKmh == 0)
        }
        // Une fois le "0" disparu, le train repart
        service.applyRealTimeDelayForTesting(
            lineCode: holdTrain.lineCode,
            stopName: holdTrain.previousStopName,
            delaySeconds: 0,
            expectedArrivalSeconds: nil,
            expectedDepartureSeconds: nil,
            isImminentZero: false,
            fetchedAt: noon.addingTimeInterval(26.0)
        )
    }

    @Test("Trains réels serveur uniquement (zéro estimé), retards orange et arrêts supprimés")
    @MainActor
    func serverOnlyLiveTrainsWithDelaysAndCancelledStops() async throws {
        let service = LiveVehiclePositionService.shared
        service.prepareIfNeeded()

        var parisCal = Calendar(identifier: .gregorian)
        parisCal.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
        let noon = parisCal.date(bySettingHour: 12, minute: 0, second: 0, of: Date()) ?? Date()

        let region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 48.8566, longitude: 2.3522),
            span: MKCoordinateSpan(latitudeDelta: 0.14, longitudeDelta: 0.18)
        )
        let tl = MKMapPoint(CLLocationCoordinate2D(latitude: region.center.latitude + 0.07, longitude: region.center.longitude - 0.09))
        let br = MKMapPoint(CLLocationCoordinate2D(latitude: region.center.latitude - 0.07, longitude: region.center.longitude + 0.09))
        let rect = MKMapRect(x: min(tl.x, br.x), y: min(tl.y, br.y), width: abs(br.x - tl.x), height: abs(br.y - tl.y))

        service.clearServerLiveTrainsForTesting()
        let emptyWithoutServer = service.activeVehicles(
            at: noon,
            visibleRect: rect,
            zoomLatitudeDelta: 0.14,
            activeCategories: ["Métro", "RER / Train", "Tram", "Bus"],
            favoriteLines: [],
            focusedLine: nil,
            journey: nil,
            selectedVehicleId: nil,
            includeEstimatedSchedule: false
        )
        #expect(emptyWithoutServer.isEmpty)

        let stopsV1: [VehicleJourneyStop] = [
            VehicleJourneyStop(id: "s1", stopAreaId: nil, name: "Gare Saint-Lazare", lat: 48.8763, lon: 2.3253, arrivalTime: "115500", departureTime: "115600", baseArrivalTime: "115500", baseDepartureTime: "115600", skippedStop: false, deletedStop: false),
            VehicleJourneyStop(id: "s_exp", stopAreaId: nil, name: "Bécon-les-Bruyères", lat: 48.9054, lon: 2.2683, arrivalTime: "115800", departureTime: "115800", baseArrivalTime: "115800", baseDepartureTime: "115800", skippedStop: true, deletedStop: false),
            VehicleJourneyStop(id: "s2", stopAreaId: nil, name: "Asnières-sur-Seine", lat: 48.9061, lon: 2.2837, arrivalTime: "120000", departureTime: "120100", baseArrivalTime: "120000", baseDepartureTime: "120100", skippedStop: false, deletedStop: true),
            VehicleJourneyStop(id: "s3", stopAreaId: nil, name: "Pontoise", lat: 49.0468, lon: 2.0958, arrivalTime: "123500", departureTime: "123600", baseArrivalTime: "123500", baseDepartureTime: "123600", skippedStop: false, deletedStop: false),
        ]
        let serverTrain = ServerLiveTrainDTO(
            id: "live_vj_test_j",
            vehicleJourneyId: "vj_test_j",
            lineCode: "J",
            transportType: "transilien",
            colorHex: "D5C900",
            missionCode: "OPOC",
            originName: "Gare Saint-Lazare",
            terminusName: "Pontoise",
            stops: stopsV1
        )
        service.applyServerLiveTrainsForTesting([serverTrain], fetchedAt: noon)

        let onlyReal = service.activeVehicles(
            at: noon,
            visibleRect: rect,
            zoomLatitudeDelta: 0.14,
            activeCategories: ["Métro", "RER / Train", "Tram", "Bus"],
            favoriteLines: [],
            focusedLine: nil,
            journey: nil,
            selectedVehicleId: nil,
            includeEstimatedSchedule: false
        )
        #expect(onlyReal.count == 1)
        let train = try #require(onlyReal.first)
        #expect(train.dataSource == .siriRealTimeCalibrated)
        #expect(train.missionCode == "OPOC")

        // 1er passage : l'arrêt express sauté (Bécon) est masqué, l'arrêt réellement supprimé (Asnières) a isCancelled == true
        let detail1 = try #require(service.tripDetail(for: train, at: noon))
        #expect(detail1.stops.count == 3)
        #expect(detail1.stops.contains(where: { $0.stopName == "Bécon-les-Bruyères" }) == false)
        #expect(detail1.stops[1].stopName == "Asnières-sur-Seine")
        #expect(detail1.stops[1].isCancelled == true)
        #expect(detail1.stops[2].isRealTime == true)
        #expect(detail1.stops[2].delayMinutes == 0)

        // 2e passage : un retard de 4 min est constaté à Pontoise par rapport à l'horaire temps réel précédent
        let stopsV2: [VehicleJourneyStop] = [
            stopsV1[0],
            stopsV1[1],
            stopsV1[2],
            VehicleJourneyStop(id: "s3", stopAreaId: nil, name: "Pontoise", lat: 49.0468, lon: 2.0958, arrivalTime: "123900", departureTime: "124000", baseArrivalTime: "123900", baseDepartureTime: "124000", skippedStop: false, deletedStop: false),
        ]
        service.applyLiveJourneyStopsForTesting(vehicleId: train.id, stops: stopsV2, fetchedAt: noon.addingTimeInterval(30))
        let detail2 = try #require(service.tripDetail(for: train, at: noon.addingTimeInterval(30)))
        #expect(detail2.stops[2].delayMinutes == 4)
        #expect(detail2.stops[2].baseScheduledDate != nil)
        #expect(detail2.stops[2].isRealTime == true)

        service.clearServerLiveTrainsForTesting()
    }

    @Test("Simulation mode builds ?simulate=true URL and resets live-trains cache")
    func simulationModeURLAndCacheReset() async throws {
        let normalURL = FlowServerService.liveTrainsEndpointURL(baseURL: "https://example.com", simulate: false)
        let simURL = FlowServerService.liveTrainsEndpointURL(baseURL: "https://example.com", simulate: true)
        #expect(normalURL?.absoluteString == "https://example.com/api/live-trains")
        #expect(simURL?.absoluteString == "https://example.com/api/live-trains?simulate=true")

        let service = LiveVehiclePositionService.shared
        service.clearServerLiveTrainsForTesting()

        let cal = Calendar(identifier: .gregorian)
        let noon = cal.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 12, minute: 0, second: 0))!
        let stops: [VehicleJourneyStop] = [
            VehicleJourneyStop(id: "sim1", stopAreaId: nil, name: "La Défense", lat: 48.8918, lon: 2.2384, arrivalTime: "115500", departureTime: "115600", baseArrivalTime: "115500", baseDepartureTime: "115600", skippedStop: false),
            VehicleJourneyStop(id: "sim2", stopAreaId: nil, name: "Châtelet - Les Halles", lat: 48.8619, lon: 2.3470, arrivalTime: "120500", departureTime: "120600", baseArrivalTime: "120200", baseDepartureTime: "120300", skippedStop: false),
        ]
        let simTrain = ServerLiveTrainDTO(
            id: "sim_rera_chessy",
            vehicleJourneyId: "sim_rera_chessy",
            lineCode: "A",
            transportType: "rer",
            colorHex: "#E3051C",
            missionCode: "ZEUS",
            originName: "La Défense",
            terminusName: "Marne-la-Vallée Chessy",
            stops: stops
        )
        service.applyServerLiveTrainsForTesting([simTrain], fetchedAt: noon)
        let rect = MKMapRect(
            origin: MKMapPoint(CLLocationCoordinate2D(latitude: 49.0, longitude: 2.0)),
            size: MKMapSize(width: 2_000_000, height: 2_000_000)
        )
        let activeBefore = service.activeVehicles(
            at: noon,
            visibleRect: rect,
            zoomLatitudeDelta: 0.2,
            activeCategories: ["RER / Train"],
            favoriteLines: [],
            focusedLine: nil,
            journey: nil,
            selectedVehicleId: nil,
            includeEstimatedSchedule: false
        )
        #expect(activeBefore.count == 1)

        service.resetServerLiveTrainsCache()
        let activeAfter = service.activeVehicles(
            at: noon,
            visibleRect: rect,
            zoomLatitudeDelta: 0.2,
            activeCategories: ["RER / Train"],
            favoriteLines: [],
            focusedLine: nil,
            journey: nil,
            selectedVehicleId: nil,
            includeEstimatedSchedule: false
        )
        #expect(activeAfter.isEmpty)
    }

    @Test("Delta sync adds new trains, updates delays & skipped stops in-place, and auto-expires 2 min after Option B arrival")
    func deltaSyncAndAutoExpirationOptionB() async throws {
        let deltaURL = FlowServerService.liveTrainsEndpointURL(
            baseURL: "https://example.com",
            simulate: false,
            since: 42,
            epoch: "e_123"
        )
        #expect(deltaURL?.absoluteString == "https://example.com/api/live-trains?since=42&epoch=e_123")

        let service = LiveVehiclePositionService.shared
        service.clearServerLiveTrainsForTesting()

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/Paris")!
        let noon = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 12, minute: 0, second: 0))!
        let noonMs = UInt64(noon.timeIntervalSince1970 * 1000.0)

        let rect = MKMapRect(
            origin: MKMapPoint(CLLocationCoordinate2D(latitude: 49.1, longitude: 2.0)),
            size: MKMapSize(width: 2_000_000, height: 2_000_000)
        )

        // 1) Full snapshot avec train A (arrivée 12:10, donc expire à 12:12) et train B (arrivée théorique 11:57, temps réel 12:03 -> Option B expire à 12:05)
        let trainA = ServerLiveTrainDTO(
            id: "live_a",
            vehicleJourneyId: "a",
            lineCode: "A",
            transportType: "rer",
            colorHex: "#E3051C",
            missionCode: "ZEUS",
            originName: "La Défense",
            terminusName: "Nation",
            expiresAtMs: noonMs + 720_000,
            stops: [
                VehicleJourneyStop(id: "a1", stopAreaId: nil, name: "La Défense", lat: 48.8918, lon: 2.2384, arrivalTime: "115500", departureTime: "115500", baseArrivalTime: "115500", baseDepartureTime: "115500", skippedStop: false),
                VehicleJourneyStop(id: "a2", stopAreaId: nil, name: "Châtelet", lat: 48.8584, lon: 2.3470, arrivalTime: "120300", departureTime: "120300", baseArrivalTime: "120300", baseDepartureTime: "120300", skippedStop: false),
                VehicleJourneyStop(id: "a3", stopAreaId: nil, name: "Nation", lat: 48.8483, lon: 2.3959, arrivalTime: "121000", departureTime: "121000", baseArrivalTime: "121000", baseDepartureTime: "121000", skippedStop: false),
            ]
        )
        let trainB = ServerLiveTrainDTO(
            id: "live_b",
            vehicleJourneyId: "b",
            lineCode: "B",
            transportType: "rer",
            colorHex: "#5291CE",
            missionCode: "ELBA",
            originName: "Denfert",
            terminusName: "Gare du Nord",
            expiresAtMs: noonMs + 300_000, // 12:03 + 2 min = 12:05
            stops: [
                VehicleJourneyStop(id: "b1", stopAreaId: nil, name: "Denfert-Rochereau", lat: 48.8339, lon: 2.3324, arrivalTime: "115200", departureTime: "115200", baseArrivalTime: "115000", baseDepartureTime: "115000", skippedStop: false),
                VehicleJourneyStop(id: "b2", stopAreaId: nil, name: "Gare du Nord", lat: 48.8809, lon: 2.3553, arrivalTime: "120300", departureTime: "120300", baseArrivalTime: "115700", baseDepartureTime: "115700", skippedStop: false),
            ]
        )

        service.applyServerLiveTrainsResponseForTesting(
            ServerLiveTrainsResponse(mode: "full", epoch: "e_1", version: 1, trains: [trainA, trainB]),
            at: noon
        )

        let initial = service.activeVehicles(
            at: noon,
            visibleRect: rect,
            zoomLatitudeDelta: 0.2,
            activeCategories: ["RER / Train"],
            favoriteLines: [],
            focusedLine: nil,
            journey: nil,
            selectedVehicleId: nil,
            includeEstimatedSchedule: false
        )
        #expect(Set(initial.map(\.id)) == ["live_a", "live_b"])

        // 2) Delta : train C ajouté, train A mis à jour (retard +4 min et arrêt Châtelet supprimé), train B inchangé
        let trainAUpdated = ServerLiveTrainDTO(
            id: "live_a",
            vehicleJourneyId: "a",
            lineCode: "A",
            transportType: "rer",
            colorHex: "#E3051C",
            missionCode: "ZEUS",
            originName: "La Défense",
            terminusName: "Nation",
            expiresAtMs: noonMs + 960_000,
            stops: [
                trainA.stops[0],
                VehicleJourneyStop(id: "a2", stopAreaId: nil, name: "Châtelet", lat: 48.8584, lon: 2.3470, arrivalTime: "120300", departureTime: "120300", baseArrivalTime: "120300", baseDepartureTime: "120300", skippedStop: false, deletedStop: true),
                VehicleJourneyStop(id: "a3", stopAreaId: nil, name: "Nation", lat: 48.8483, lon: 2.3959, arrivalTime: "121400", departureTime: "121400", baseArrivalTime: "121000", baseDepartureTime: "121000", skippedStop: false),
            ]
        )
        let trainC = ServerLiveTrainDTO(
            id: "live_c",
            vehicleJourneyId: "c",
            lineCode: "C",
            transportType: "rer",
            colorHex: "#F3D03E",
            missionCode: "SARA",
            originName: "Invalides",
            terminusName: "Austerlitz",
            expiresAtMs: noonMs + 900_000,
            stops: [
                VehicleJourneyStop(id: "c1", stopAreaId: nil, name: "Invalides", lat: 48.8623, lon: 2.3143, arrivalTime: "115800", departureTime: "115800", baseArrivalTime: "115800", baseDepartureTime: "115800", skippedStop: false),
                VehicleJourneyStop(id: "c2", stopAreaId: nil, name: "Gare d'Austerlitz", lat: 48.8423, lon: 2.3652, arrivalTime: "121300", departureTime: "121300", baseArrivalTime: "121300", baseDepartureTime: "121300", skippedStop: false),
            ]
        )

        service.applyServerLiveTrainsPushDelta(
            ServerLiveTrainsResponse(
                mode: "delta",
                epoch: "e_1",
                version: 2,
                baseVersion: 1,
                added: [trainC],
                updated: [trainAUpdated],
                removed: []
            ),
            at: noon.addingTimeInterval(20)
        )

        let afterDelta = service.activeVehicles(
            at: noon.addingTimeInterval(20),
            visibleRect: rect,
            zoomLatitudeDelta: 0.2,
            activeCategories: ["RER / Train"],
            favoriteLines: [],
            focusedLine: nil,
            journey: nil,
            selectedVehicleId: nil,
            includeEstimatedSchedule: false
        )
        #expect(Set(afterDelta.map(\.id)) == ["live_a", "live_b", "live_c"])

        let updatedA = try #require(afterDelta.first(where: { $0.id == "live_a" }))
        let detailA = try #require(service.tripDetail(for: updatedA, at: noon.addingTimeInterval(20)))
        #expect(detailA.stops[1].isCancelled == true)
        #expect(detailA.stops[2].delayMinutes == 4)

        // 3) Auto-suppression locale : à 12:05:05, train B (retardé à 12:03 + 2 min = 12:05) est purgé tout seul !
        let at1205 = noon.addingTimeInterval(305)
        let afterPrune = service.activeVehicles(
            at: at1205,
            visibleRect: rect,
            zoomLatitudeDelta: 0.2,
            activeCategories: ["RER / Train"],
            favoriteLines: [],
            focusedLine: nil,
            journey: nil,
            selectedVehicleId: nil,
            includeEstimatedSchedule: false
        )
        #expect(Set(afterPrune.map(\.id)) == ["live_a", "live_c"])

        // 4) Changement d'epoch force un remplacement complet propre
        service.applyServerLiveTrainsResponseForTesting(
            ServerLiveTrainsResponse(mode: "full", epoch: "e_2", version: 1, trains: [trainC]),
            at: at1205
        )
        let afterEpochReset = service.activeVehicles(
            at: at1205,
            visibleRect: rect,
            zoomLatitudeDelta: 0.2,
            activeCategories: ["RER / Train"],
            favoriteLines: [],
            focusedLine: nil,
            journey: nil,
            selectedVehicleId: nil,
            includeEstimatedSchedule: false
        )
        #expect(Set(afterEpochReset.map(\.id)) == ["live_c"])

        service.clearServerLiveTrainsForTesting()
    }

    @Test("Filtrage des trains fantômes serveur (saut > 7 min, distance > 4.5 km, jitter horaire sans +24h, payload > 5 min)")
    @MainActor
    func ghostTrainsAreFilteredClientSide() async throws {
        let service = LiveVehiclePositionService.shared
        service.clearServerLiveTrainsForTesting()

        var parisCal = Calendar(identifier: .gregorian)
        parisCal.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
        let noon = parisCal.date(bySettingHour: 12, minute: 0, second: 0, of: Date()) ?? Date()
        let noonMs = UInt64(noon.timeIntervalSince1970 * 1000.0)

        let topLeft = MKMapPoint(CLLocationCoordinate2D(latitude: 48.95, longitude: 2.20))
        let bottomRight = MKMapPoint(CLLocationCoordinate2D(latitude: 48.75, longitude: 2.50))
        let rect = MKMapRect(
            x: min(topLeft.x, bottomRight.x),
            y: min(topLeft.y, bottomRight.y),
            width: abs(bottomRight.x - topLeft.x),
            height: abs(bottomRight.y - topLeft.y)
        )

        // 1) Métro fantôme avec saut de 20 min et > 4.5 km entre 2 arrêts -> filtré
        let ghostMetro = ServerLiveTrainDTO(
            id: "live_ghost_metro",
            vehicleJourneyId: "vj_ghost_metro",
            lineCode: "12",
            transportType: "metro",
            colorHex: "007852",
            missionCode: nil,
            originName: "Front Populaire",
            terminusName: "Corentin-Celton",
            expiresAtMs: noonMs + 1_800_000,
            stops: [
                VehicleJourneyStop(id: "g1", stopAreaId: nil, name: "Front Populaire", lat: 48.9069, lon: 2.3658, arrivalTime: "115500", departureTime: "115500", baseArrivalTime: "115500", baseDepartureTime: "115500", skippedStop: false),
                VehicleJourneyStop(id: "g2", stopAreaId: nil, name: "Corentin-Celton", lat: 48.8266, lon: 2.2793, arrivalTime: "122000", departureTime: "122000", baseArrivalTime: "122000", baseDepartureTime: "122000", skippedStop: false),
            ]
        )

        // 2) Métro valide -> doit s'afficher normalement
        let validMetro = ServerLiveTrainDTO(
            id: "live_valid_metro",
            vehicleJourneyId: "vj_valid_metro",
            lineCode: "1",
            transportType: "metro",
            colorHex: "FFCD00",
            missionCode: nil,
            originName: "Bastille",
            terminusName: "Nation",
            expiresAtMs: noonMs + 600_000,
            stops: [
                VehicleJourneyStop(id: "v1", stopAreaId: nil, name: "Bastille", lat: 48.8531, lon: 2.3692, arrivalTime: "115900", departureTime: "115900", baseArrivalTime: "115900", baseDepartureTime: "115900", skippedStop: false),
                VehicleJourneyStop(id: "v2", stopAreaId: nil, name: "Gare de Lyon", lat: 48.8448, lon: 2.3735, arrivalTime: "120030", departureTime: "120030", baseArrivalTime: "120030", baseDepartureTime: "120030", skippedStop: false),
                VehicleJourneyStop(id: "v3", stopAreaId: nil, name: "Reuilly - Diderot", lat: 48.8473, lon: 2.3863, arrivalTime: "120200", departureTime: "120200", baseArrivalTime: "120200", baseDepartureTime: "120200", skippedStop: false),
                VehicleJourneyStop(id: "v4", stopAreaId: nil, name: "Nation", lat: 48.8483, lon: 2.3959, arrivalTime: "120330", departureTime: "120330", baseArrivalTime: "120330", baseDepartureTime: "120330", skippedStop: false),
            ]
        )

        service.applyServerLiveTrainsResponseForTesting(
            ServerLiveTrainsResponse(
                mode: "full",
                epoch: "e_ghost",
                version: 1,
                updatedAt: noonMs,
                trains: [ghostMetro, validMetro]
            ),
            at: noon.addingTimeInterval(30)
        )

        let vehicles = service.activeVehicles(
            at: noon.addingTimeInterval(30),
            visibleRect: rect,
            zoomLatitudeDelta: 0.05,
            activeCategories: ["Métro"],
            favoriteLines: [],
            focusedLine: nil,
            journey: nil,
            selectedVehicleId: nil,
            includeEstimatedSchedule: false
        )
        #expect(Set(vehicles.map(\.id)) == ["live_valid_metro"])

        // 3) Payload expiré (> 5 min dans le passé) vide le registre local
        service.applyServerLiveTrainsResponseForTesting(
            ServerLiveTrainsResponse(
                mode: "full",
                epoch: "e_ghost",
                version: 2,
                updatedAt: noonMs - 360_000,
                trains: [validMetro]
            ),
            at: noon.addingTimeInterval(30)
        )
        let afterStale = service.activeVehicles(
            at: noon.addingTimeInterval(30),
            visibleRect: rect,
            zoomLatitudeDelta: 0.05,
            activeCategories: ["Métro"],
            favoriteLines: [],
            focusedLine: nil,
            journey: nil,
            selectedVehicleId: nil,
            includeEstimatedSchedule: false
        )
        #expect(afterStale.isEmpty)

        // 4) Rejet des trajets RATP-SIV corrompus (zig-zag Métro 13, demi-tour Métro 12, saut > 80 km/h Métro 1)
        let zigzagMetro13 = ServerLiveTrainDTO(
            id: "live_zigzag_m13",
            vehicleJourneyId: "vj_zigzag_m13",
            lineCode: "13",
            transportType: "metro",
            colorHex: "6EC4E8",
            missionCode: nil,
            originName: "Brochant",
            terminusName: "Asnières-Gennevilliers Les Courtilles",
            expiresAtMs: noonMs + 900_000,
            stops: [
                VehicleJourneyStop(id: "z1", stopAreaId: nil, name: "Brochant", lat: 48.8904, lon: 2.3197, arrivalTime: "115800", departureTime: "115800", baseArrivalTime: "115800", baseDepartureTime: "115800", skippedStop: false),
                VehicleJourneyStop(id: "z2", stopAreaId: nil, name: "Miromesnil", lat: 48.8736, lon: 2.3150, arrivalTime: "120100", departureTime: "120100", baseArrivalTime: "120100", baseDepartureTime: "120100", skippedStop: false),
                VehicleJourneyStop(id: "z3", stopAreaId: nil, name: "Duroc", lat: 48.8471, lon: 2.3164, arrivalTime: "120200", departureTime: "120200", baseArrivalTime: "120200", baseDepartureTime: "120200", skippedStop: false),
                VehicleJourneyStop(id: "z4", stopAreaId: nil, name: "Place de Clichy", lat: 48.8837, lon: 2.3274, arrivalTime: "120400", departureTime: "120400", baseArrivalTime: "120400", baseDepartureTime: "120400", skippedStop: false),
            ]
        )
        let uturnMetro12 = ServerLiveTrainDTO(
            id: "live_uturn_m12",
            vehicleJourneyId: "vj_uturn_m12",
            lineCode: "12",
            transportType: "metro",
            colorHex: "007852",
            missionCode: nil,
            originName: "Volontaires",
            terminusName: "Mairie d'Issy",
            expiresAtMs: noonMs + 900_000,
            stops: [
                VehicleJourneyStop(id: "u1", stopAreaId: nil, name: "Volontaires", lat: 48.8414, lon: 2.3081, arrivalTime: "115800", departureTime: "115800", baseArrivalTime: "115800", baseDepartureTime: "115800", skippedStop: false),
                VehicleJourneyStop(id: "u2", stopAreaId: nil, name: "Vaugirard", lat: 48.8396, lon: 2.3010, arrivalTime: "115930", departureTime: "115930", baseArrivalTime: "115930", baseDepartureTime: "115930", skippedStop: false),
                VehicleJourneyStop(id: "u3", stopAreaId: nil, name: "Convention", lat: 48.8371, lon: 2.2963, arrivalTime: "120100", departureTime: "120100", baseArrivalTime: "120100", baseDepartureTime: "120100", skippedStop: false),
                VehicleJourneyStop(id: "u4", stopAreaId: nil, name: "Montparnasse-Bienvenue", lat: 48.8422, lon: 2.3219, arrivalTime: "120400", departureTime: "120400", baseArrivalTime: "120400", baseDepartureTime: "120400", skippedStop: false),
            ]
        )
        let fastMetro1 = ServerLiveTrainDTO(
            id: "live_fast_m1",
            vehicleJourneyId: "vj_fast_m1",
            lineCode: "1",
            transportType: "metro",
            colorHex: "FFCD00",
            missionCode: nil,
            originName: "Concorde",
            terminusName: "Château de Vincennes",
            expiresAtMs: noonMs + 900_000,
            stops: [
                VehicleJourneyStop(id: "f1", stopAreaId: nil, name: "Concorde", lat: 48.8656, lon: 2.3212, arrivalTime: "115950", departureTime: "115950", baseArrivalTime: "115950", baseDepartureTime: "115950", skippedStop: false),
                VehicleJourneyStop(id: "f2", stopAreaId: nil, name: "Châtelet", lat: 48.8584, lon: 2.3470, arrivalTime: "120000", departureTime: "120000", baseArrivalTime: "120000", baseDepartureTime: "120000", skippedStop: false),
                VehicleJourneyStop(id: "f3", stopAreaId: nil, name: "Hôtel de Ville", lat: 48.8571, lon: 2.3515, arrivalTime: "120130", departureTime: "120130", baseArrivalTime: "120130", baseDepartureTime: "120130", skippedStop: false),
                VehicleJourneyStop(id: "f4", stopAreaId: nil, name: "Bastille", lat: 48.8531, lon: 2.3692, arrivalTime: "120330", departureTime: "120330", baseArrivalTime: "120330", baseDepartureTime: "120330", skippedStop: false),
            ]
        )

        service.applyServerLiveTrainsResponseForTesting(
            ServerLiveTrainsResponse(
                mode: "full",
                epoch: "e_zigzag",
                version: 1,
                updatedAt: noonMs,
                trains: [zigzagMetro13, uturnMetro12, fastMetro1, validMetro]
            ),
            at: noon.addingTimeInterval(30)
        )
        let afterAntiZigzag = service.activeVehicles(
            at: noon.addingTimeInterval(30),
            visibleRect: rect,
            zoomLatitudeDelta: 0.05,
            activeCategories: ["Métro"],
            favoriteLines: [],
            focusedLine: nil,
            journey: nil,
            selectedVehicleId: nil,
            includeEstimatedSchedule: false
        )
        #expect(Set(afterAntiZigzag.map(\.id)) == ["live_valid_metro"])

        service.clearServerLiveTrainsForTesting()
    }
}