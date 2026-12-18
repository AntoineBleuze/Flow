import CoreLocation
import MapKit
import Metal
import QuartzCore
import simd
import SwiftUI

#if canImport(UIKit)
import UIKit
typealias OverlayPlatformBaseView = UIView
#else
import AppKit
typealias OverlayPlatformBaseView = NSView
#endif

/// Vue Metal superposée au-dessus de `MKMapView` (non-interactive) qui rend les blobs lumineux
/// courbés via un shader fragment SDF analytique en un seul draw call, synchronisé avec les gestes
/// de la carte jusqu'à 120 Hz (`presentsWithTransaction`).
final class LiveVehicleOverlayView: OverlayPlatformBaseView {
    struct ProjectedVehicle {
        let vehicle: LiveVehicle
        let screenPoint: CGPoint
        let trailingScreenPoint: CGPoint?
        let curvePoints: [CGPoint]
        let trailingCurvePoints: [CGPoint]
    }

    // Alignement strict sur 16 octets partagé avec le shader Metal
    private struct UniformsGPU {
        var viewportSize: SIMD2<Float>
        var padding: SIMD2<Float> = .zero
    }

    private struct BlobGPU {
        var colorAndDark: SIMD4<Float>
        var params: SIMD4<Float> // x=halfBody, y=halfCore, z=glowSigma, w=pointCount
        var extra: SIMD4<Float>  // x=isSelected, y=pulse, z=isCoupling, w=glowStrength
        var pts01: SIMD4<Float>
        var pts23: SIMD4<Float>
        var pts45: SIMD4<Float>
        var pts67: SIMD4<Float>
    }

    private struct VertexGPU {
        var posPt: SIMD2<Float>
        var blobIndex: UInt32
        var pad: UInt32 = 0
    }

    weak var mapView: MKMapView?

    var isLiveEnabled: Bool = true {
        didSet {
            guard oldValue != isLiveEnabled else { return }
            isHidden = !isLiveEnabled
            updateAnimationState()
        }
    }

    var activeCategories: Set<String> = ["Métro", "RER / Train", "Tram", "Bus"]
    var favoriteLines: Set<String> = []
    var focusedLinePreview: FocusedLinePreview? = nil
    var activeJourney: Journey? = nil
    var selectedVehicleId: String? = nil

    /// Callback appelé lorsque le véhicule sélectionné est suivi par la caméra.
    var onFollowedVehicleUpdated: ((LiveVehicle) -> Void)?

    private var currentVehicles: [LiveVehicle] = []
    private var projectedVehicles: [ProjectedVehicle] = []
    private var pulsePhase: CGFloat = 0
    private var lastPositionsComputeTime: TimeInterval = 0
    private let computeQueue = DispatchQueue(label: "com.flow.liveVehicles.compute", qos: .userInteractive)
    private var isComputeInFlight = false
    private var lastCameraMoveTime: TimeInterval = 0
    private var hasRenderedEmptyClear = false

    // Ressources Metal et ring de 4 buffers (zéro allocation par frame)
    private static let bufferRingSize = 4
    private var metalDevice: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var vertexBufferRing: [MTLBuffer?] = Array(repeating: nil, count: 4)
    private var blobBufferRing: [MTLBuffer?] = Array(repeating: nil, count: 4)
    private var bufferRingIndex = 0
    private var cachedBlobs: [BlobGPU] = []
    private var cachedVertices: [VertexGPU] = []
    private var cachedColorsRGB: [String: SIMD3<Float>] = [:]

    #if canImport(UIKit)
    private var displayLink: CADisplayLink?
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }
    #else
    private var frameTimer: Timer?
    private var isWindowVisibleOnMac: Bool = true
    private var cachedIsDarkMac: Bool = false
    private var macWindowObservers: [NSObjectProtocol] = []
    override func makeBackingLayer() -> CALayer { CAMetalLayer() }
    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }
    #endif

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    deinit {
        stopDisplayLoop()
        NotificationCenter.default.removeObserver(self)
        #if !canImport(UIKit)
        for token in macWindowObservers {
            NotificationCenter.default.removeObserver(token)
        }
        macWindowObservers.removeAll()
        #endif
    }

    private func commonInit() {
        #if canImport(UIKit)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isOpaque = false
        #else
        wantsLayer = true
        #endif

        setupMetal()

        #if canImport(UIKit)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        #else
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMacAppVisibilityChanged),
            name: NSApplication.didHideNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMacAppVisibilityChanged),
            name: NSApplication.didUnhideNotification,
            object: nil
        )
        #endif
    }

    #if canImport(UIKit)
    override func layoutSubviews() {
        super.layoutSubviews()
        updateMetalDrawableSize()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateMetalDrawableSize()
        updateAnimationState()
    }

    @objc private func handleAppDidEnterBackground() {
        stopDisplayLoop()
    }

    @objc private func handleAppWillEnterForeground() {
        updateAnimationState()
    }
    #else
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        updateMetalDrawableSize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for token in macWindowObservers {
            NotificationCenter.default.removeObserver(token)
        }
        macWindowObservers.removeAll()

        if let window {
            isWindowVisibleOnMac = window.occlusionState.contains(.visible) && !window.isMiniaturized
            let nc = NotificationCenter.default
            let handler: @Sendable (Notification) -> Void = { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshMacWindowVisibility()
                }
            }
            macWindowObservers.append(nc.addObserver(forName: NSWindow.didMiniaturizeNotification, object: window, queue: .main, using: handler))
            macWindowObservers.append(nc.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main, using: handler))
            macWindowObservers.append(nc.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main, using: handler))
        } else {
            isWindowVisibleOnMac = false
        }
        cachedIsDarkMac = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        updateMetalDrawableSize()
        updateAnimationState()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        cachedIsDarkMac = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    @objc private func handleMacAppVisibilityChanged() {
        refreshMacWindowVisibility()
    }

    private func refreshMacWindowVisibility() {
        if let window {
            isWindowVisibleOnMac = window.occlusionState.contains(.visible) && !window.isMiniaturized
        } else {
            isWindowVisibleOnMac = false
        }
        updateAnimationState()
    }
    #endif

    // MARK: - Initialisation Metal

    private func setupMetal() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let metalLayer else {
            return
        }

        metalDevice = device
        commandQueue = queue

        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.isOpaque = false
        metalLayer.framebufferOnly = true
        metalLayer.allowsNextDrawableTimeout = true
        metalLayer.presentsWithTransaction = false
        updateMetalDrawableSize()

        do {
            let library = try device.makeLibrary(source: Self.metalShaderSource, options: nil)
            guard let vertexFn = library.makeFunction(name: "liveBlobVertex"),
                  let fragmentFn = library.makeFunction(name: "liveBlobFragment") else {
                return
            }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFn
            desc.fragmentFunction = fragmentFn
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            desc.colorAttachments[0].isBlendingEnabled = true
            desc.colorAttachments[0].rgbBlendOperation = .add
            desc.colorAttachments[0].alphaBlendOperation = .add
            desc.colorAttachments[0].sourceRGBBlendFactor = .one
            desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            desc.colorAttachments[0].sourceAlphaBlendFactor = .one
            desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            pipelineState = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            print("❌ [LiveVehicleOverlayView] Échec compilation pipeline Metal: \(error)")
        }
    }

    private func updateMetalDrawableSize() {
        guard let metalLayer else { return }
        #if canImport(UIKit)
        let traitScale = traitCollection.displayScale
        let rawScale = window?.windowScene?.screen.scale ?? (traitScale > 0 ? traitScale : 2.0)
        #else
        let rawScale = window?.backingScaleFactor ?? 2.0
        #endif
        let scale = min(2.0, rawScale)
        metalLayer.contentsScale = scale
        let targetW = max(1.0, (bounds.width * scale).rounded())
        let targetH = max(1.0, (bounds.height * scale).rounded())
        let newSize = CGSize(width: targetW, height: targetH)
        if metalLayer.drawableSize != newSize {
            metalLayer.drawableSize = newSize
        }
    }

    // MARK: - Contrôle du cycle d'animation

    func updateAnimationState() {
        #if canImport(UIKit)
        let canAnimate = isLiveEnabled && (window != nil)
        #else
        let canAnimate = isLiveEnabled && (window != nil) && isWindowVisibleOnMac && !(NSApp?.isHidden ?? false)
        #endif
        if canAnimate {
            startDisplayLoop()
            forceRefreshProjection()
        } else {
            stopDisplayLoop()
            currentVehicles = []
            projectedVehicles = []
            renderEmptyClearIfNeeded()
        }
    }

    func forceRefreshProjection() {
        lastPositionsComputeTime = 0
        tick(recomputePositions: true, synchronousTransaction: false)
    }

    /// Reprojette et redessine synchronement dans la transaction CoreAnimation de `MKMapView`
    /// lors de chaque mouvement de caméra (pan/pinch/rotate jusqu'à 120 Hz).
    func reprojectDuringCameraMove() {
        guard isLiveEnabled, let mapView, bounds.width > 0, bounds.height > 0 else { return }
        let now = Date.timeIntervalSinceReferenceDate
        lastCameraMoveTime = now

        let region = mapView.region
        let visibleRect = mapView.visibleMapRect
        let mapHeading = mapView.camera.heading
        let latDelta = region.span.latitudeDelta

        let elapsed = now - lastPositionsComputeTime
        let shouldRecompute = elapsed >= 0.1 || (currentVehicles.isEmpty && latDelta <= 0.34 && elapsed >= 0.05)
        if shouldRecompute {
            recomputeActiveVehicles(on: mapView, latDelta: latDelta, visibleRect: visibleRect, now: now)
        }
        rebuildProjectionsAndRenderMetal(
            on: mapView,
            latDelta: latDelta,
            mapHeading: mapHeading,
            synchronousTransaction: false
        )
    }

    /// Recherche le véhicule cliqué à proximité du point écran touché (teste l'ensemble de la courbe du blob).
    func vehicle(near point: CGPoint, tolerance: CGFloat = 28.0) -> LiveVehicle? {
        guard let match = nearestVehicleMatch(to: point, tolerance: tolerance) else { return nil }
        return match.vehicle
    }

    /// Retourne le véhicule le plus proche et sa distance écran (en points) pour arbitrer avec les pastilles de stations.
    func nearestVehicleMatch(to point: CGPoint, tolerance: CGFloat = 28.0) -> (vehicle: LiveVehicle, distance: CGFloat)? {
        guard isLiveEnabled, !projectedVehicles.isEmpty else { return nil }
        var bestVehicle: LiveVehicle?
        var bestDistance = tolerance

        for entry in projectedVehicles {
            var d = hypot(entry.screenPoint.x - point.x, entry.screenPoint.y - point.y)
            d = min(d, Self.minDistance(from: point, toPolyline: entry.curvePoints))
            if let tail = entry.trailingScreenPoint {
                d = min(d, hypot(tail.x - point.x, tail.y - point.y))
            }
            if !entry.trailingCurvePoints.isEmpty {
                d = min(d, Self.minDistance(from: point, toPolyline: entry.trailingCurvePoints))
            }
            if d <= bestDistance {
                bestDistance = d
                bestVehicle = entry.vehicle
            }
        }
        guard let bestVehicle else { return nil }
        return (bestVehicle, bestDistance)
    }

    private static func minDistance(from point: CGPoint, toPolyline pts: [CGPoint]) -> CGFloat {
        guard !pts.isEmpty else { return .greatestFiniteMagnitude }
        if pts.count == 1 {
            return hypot(pts[0].x - point.x, pts[0].y - point.y)
        }
        var best = CGFloat.greatestFiniteMagnitude
        for i in 0..<(pts.count - 1) {
            let a = pts[i]
            let b = pts[i + 1]
            let dx = b.x - a.x
            let dy = b.y - a.y
            let lenSq = dx * dx + dy * dy
            let t = lenSq > 1e-4 ? max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / lenSq)) : 0
            let projX = a.x + t * dx
            let projY = a.y + t * dy
            best = min(best, hypot(point.x - projX, point.y - projY))
        }
        return best
    }

    private func startDisplayLoop() {
        #if canImport(UIKit)
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(displayLinkFired))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
        link.add(to: .main, forMode: .common)
        displayLink = link
        #else
        guard frameTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = Date.timeIntervalSinceReferenceDate
            if (now - self.lastCameraMoveTime) < 0.025 {
                return
            }
            self.tick(recomputePositions: true, synchronousTransaction: false)
        }
        timer.tolerance = 0.012
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
        #endif
    }

    private func stopDisplayLoop() {
        #if canImport(UIKit)
        displayLink?.invalidate()
        displayLink = nil
        #else
        frameTimer?.invalidate()
        frameTimer = nil
        #endif
    }

    #if canImport(UIKit)
    @objc private func displayLinkFired(_ link: CADisplayLink) {
        let now = Date.timeIntervalSinceReferenceDate
        // Si `mapViewDidChangeVisibleRegion` vient déjà de dessiner sur cette frame, éviter le double rendu
        if (now - lastCameraMoveTime) < 0.020 {
            return
        }
        tick(recomputePositions: true, synchronousTransaction: false)
    }
    #endif

    private func desiredScreenLength(for latDelta: CLLocationDegrees) -> CGFloat {
        if latDelta > 0.14 { return 14.0 }
        if latDelta > 0.03 { return 20.0 }
        return 27.0
    }

    private func tick(recomputePositions: Bool, synchronousTransaction: Bool) {
        guard isLiveEnabled, let mapView, bounds.width > 0, bounds.height > 0 else { return }
        let now = Date.timeIntervalSinceReferenceDate
        pulsePhase = (pulsePhase + 0.10).truncatingRemainder(dividingBy: .pi * 2.0)

        let region = mapView.region
        let visibleRect = mapView.visibleMapRect
        let mapHeading = mapView.camera.heading
        let latDelta = region.span.latitudeDelta

        if recomputePositions {
            recomputeActiveVehicles(on: mapView, latDelta: latDelta, visibleRect: visibleRect, now: now)
        }

        rebuildProjectionsAndRenderMetal(
            on: mapView,
            latDelta: latDelta,
            mapHeading: mapHeading,
            synchronousTransaction: synchronousTransaction
        )
    }

    private func recomputeActiveVehicles(
        on mapView: MKMapView,
        latDelta: CLLocationDegrees,
        visibleRect: MKMapRect,
        now: TimeInterval
    ) {
        guard !isComputeInFlight else { return }
        isComputeInFlight = true
        lastPositionsComputeTime = now

        let metersPerPoint = (latDelta * 111_319.5) / max(1.0, Double(bounds.height))
        let targetScreenLen = desiredScreenLength(for: latDelta)
        let blobLengthMeters = max(45.0, min(950.0, metersPerPoint * Double(targetScreenLen)))
        let dynamicSpacingMeters = max(120.0, min(650.0, metersPerPoint * 16.0))

        let categories = activeCategories
        let favorites = favoriteLines
        let focused = focusedLinePreview
        let journey = activeJourney
        let selectedId = selectedVehicleId
        let computeDate = Date()

        computeQueue.async { [weak self] in
            let vehicles = LiveVehiclePositionService.shared.activeVehicles(
                at: computeDate,
                visibleRect: visibleRect,
                zoomLatitudeDelta: latDelta,
                activeCategories: categories,
                favoriteLines: favorites,
                focusedLine: focused,
                journey: journey,
                selectedVehicleId: selectedId,
                siriSpacingMeters: dynamicSpacingMeters,
                blobLengthMeters: blobLengthMeters,
                allowSynchronousColdScan: false,
                includeEstimatedSchedule: false
            )

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isComputeInFlight = false
                self.currentVehicles = vehicles
                self.lastPositionsComputeTime = Date.timeIntervalSinceReferenceDate

                if let selectedId = self.selectedVehicleId,
                   let followed = vehicles.first(where: { $0.id == selectedId }) {
                    self.onFollowedVehicleUpdated?(followed)
                }

                if let currentMapView = self.mapView, self.bounds.width > 0, self.bounds.height > 0 {
                    self.rebuildProjectionsAndRenderMetal(
                        on: currentMapView,
                        latDelta: currentMapView.region.span.latitudeDelta,
                        mapHeading: currentMapView.camera.heading,
                        synchronousTransaction: false
                    )
                }
            }
        }
    }

    private func rebuildProjectionsAndRenderMetal(
        on mapView: MKMapView,
        latDelta: CLLocationDegrees,
        mapHeading: CLLocationDegrees,
        synchronousTransaction: Bool
    ) {
        var projected: [ProjectedVehicle] = []
        projected.reserveCapacity(currentVehicles.count)
        let expandedBounds = bounds.insetBy(dx: -50, dy: -50)

        for vehicle in currentVehicles {
            let headPt = mapView.convert(vehicle.coordinate, toPointTo: self)
            guard expandedBounds.contains(headPt) else { continue }

            let curvePts: [CGPoint] = vehicle.curveCoordinates.map {
                mapView.convert($0, toPointTo: self)
            }

            let tailPt: CGPoint?
            let trailingCurvePts: [CGPoint]
            if vehicle.composition == .doubleUnit, let tailCoord = vehicle.trailingCoordinate {
                tailPt = mapView.convert(tailCoord, toPointTo: self)
                trailingCurvePts = vehicle.trailingCurveCoordinates.map {
                    mapView.convert($0, toPointTo: self)
                }
            } else {
                tailPt = nil
                trailingCurvePts = []
            }

            projected.append(
                ProjectedVehicle(
                    vehicle: vehicle,
                    screenPoint: headPt,
                    trailingScreenPoint: tailPt,
                    curvePoints: curvePts,
                    trailingCurvePoints: trailingCurvePts
                )
            )
        }
        if projected.isEmpty {
            projectedVehicles = []
            renderEmptyClearIfNeeded()
        } else {
            hasRenderedEmptyClear = false
            let rendered = renderMetalFrame(
                with: projected,
                latDelta: latDelta,
                mapHeading: mapHeading,
                synchronousTransaction: synchronousTransaction
            )
            if rendered {
                projectedVehicles = projected
            }
        }
    }

    // MARK: - Rendu GPU Metal (1 draw call SDF analytique sur courbe)

    private func renderEmptyClearIfNeeded() {
        guard !hasRenderedEmptyClear,
              let metalLayer,
              let commandQueue,
              let drawable = metalLayer.nextDrawable() else {
            return
        }
        metalLayer.presentsWithTransaction = false
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        if let cmdBuf = commandQueue.makeCommandBuffer(),
           let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) {
            encoder.endEncoding()
            cmdBuf.present(drawable)
            cmdBuf.commit()
            hasRenderedEmptyClear = true
        }
    }

    private func ensureBuffer<T>(
        _ slot: inout MTLBuffer?,
        device: MTLDevice,
        elements: [T]
    ) -> MTLBuffer? {
        let byteLength = elements.count * MemoryLayout<T>.stride
        guard byteLength > 0 else { return nil }
        if slot == nil || (slot?.length ?? 0) < byteLength {
            let capacity = max(16384, byteLength * 2)
            slot = device.makeBuffer(length: capacity, options: .storageModeShared)
        }
        guard let buffer = slot else { return nil }
        elements.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                memcpy(buffer.contents(), base, byteLength)
            }
        }
        return buffer
    }

    @discardableResult
    private func renderMetalFrame(
        with projected: [ProjectedVehicle],
        latDelta: CLLocationDegrees,
        mapHeading: CLLocationDegrees,
        synchronousTransaction: Bool
    ) -> Bool {
        guard let device = metalDevice,
              let commandQueue,
              let pipelineState,
              let metalLayer,
              bounds.width > 0,
              bounds.height > 0 else {
            return false
        }

        updateMetalDrawableSize()
        metalLayer.presentsWithTransaction = false

        guard let drawable = metalLayer.nextDrawable() else { return false }

        #if canImport(UIKit)
        let isDark = traitCollection.userInterfaceStyle == .dark
        #else
        let isDark = cachedIsDarkMac
        #endif

        let baseLength = desiredScreenLength(for: latDelta)

        cachedBlobs.removeAll(keepingCapacity: true)
        cachedVertices.removeAll(keepingCapacity: true)

        for entry in projected {
            let v = entry.vehicle
            let rgb = colorRGB(for: v.colorHex)
            let isSelected = (v.id == selectedVehicleId)
            let headStrength: Float = v.isAtStation ? 0.55 : 1.0
            let trailLen = max(8.0, min(18.0, baseLength * 0.72)) * (v.isAtStation ? 0.45 : 1.0)

            if v.composition == .doubleUnit, let tailPoint = entry.trailingScreenPoint {
                let unitLength = max(10.0, baseLength * 0.78)
                let tailPts = sampledPointsForGPU(
                    points: entry.trailingCurvePoints,
                    fallbackCenter: tailPoint,
                    bearingDegrees: v.trailingBearingDegrees ?? v.bearingDegrees,
                    mapHeading: mapHeading,
                    minScreenLength: unitLength
                )
                let headPts = sampledPointsForGPU(
                    points: entry.curvePoints,
                    fallbackCenter: entry.screenPoint,
                    bearingDegrees: v.bearingDegrees,
                    mapHeading: mapHeading,
                    minScreenLength: unitLength
                )

                // Traînée directionnelle émise derrière la rame arrière (dessinée sous les rames)
                if let trailPts = makeDirectionalTrailPoints(from: tailPts, length: trailLen) {
                    appendGPUPrimitive(
                        points: trailPts,
                        rgb: rgb,
                        isDark: isDark,
                        isSelected: isSelected,
                        primitiveKind: 2.0,
                        headHighlight: headStrength
                    )
                }

                // Trait lumineux de couplage entre la rame arrière et la rame avant
                let couplingStart = entry.trailingCurvePoints.last ?? tailPoint
                let couplingEnd = entry.curvePoints.first ?? entry.screenPoint
                appendGPUPrimitive(
                    points: [couplingStart, couplingEnd],
                    rgb: rgb,
                    isDark: isDark,
                    isSelected: isSelected,
                    primitiveKind: 1.0,
                    headHighlight: 0.0
                )
                appendGPUPrimitive(
                    points: tailPts,
                    rgb: rgb,
                    isDark: isDark,
                    isSelected: isSelected,
                    primitiveKind: 0.0,
                    headHighlight: 0.25
                )
                appendGPUPrimitive(
                    points: headPts,
                    rgb: rgb,
                    isDark: isDark,
                    isSelected: isSelected,
                    primitiveKind: 0.0,
                    headHighlight: headStrength
                )
            } else {
                let pts = sampledPointsForGPU(
                    points: entry.curvePoints,
                    fallbackCenter: entry.screenPoint,
                    bearingDegrees: v.bearingDegrees,
                    mapHeading: mapHeading,
                    minScreenLength: baseLength
                )
                if let trailPts = makeDirectionalTrailPoints(from: pts, length: trailLen) {
                    appendGPUPrimitive(
                        points: trailPts,
                        rgb: rgb,
                        isDark: isDark,
                        isSelected: isSelected,
                        primitiveKind: 2.0,
                        headHighlight: headStrength
                    )
                }
                appendGPUPrimitive(
                    points: pts,
                    rgb: rgb,
                    isDark: isDark,
                    isSelected: isSelected,
                    primitiveKind: 0.0,
                    headHighlight: headStrength
                )
            }
        }

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        guard let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else {
            return false
        }

        if !cachedVertices.isEmpty && !cachedBlobs.isEmpty {
            var uniforms = UniformsGPU(
                viewportSize: SIMD2<Float>(Float(bounds.width), Float(bounds.height))
            )
            let ringSlot = bufferRingIndex
            bufferRingIndex = (ringSlot + 1) % Self.bufferRingSize

            if let blobBuffer = ensureBuffer(&blobBufferRing[ringSlot], device: device, elements: cachedBlobs),
               let vertBuffer = ensureBuffer(&vertexBufferRing[ringSlot], device: device, elements: cachedVertices) {
                encoder.setRenderPipelineState(pipelineState)
                encoder.setVertexBuffer(vertBuffer, offset: 0, index: 0)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<UniformsGPU>.stride, index: 1)
                encoder.setFragmentBuffer(blobBuffer, offset: 0, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: cachedVertices.count)
            }
        }

        encoder.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.commit()
        return true
    }

    private func sampledPointsForGPU(
        points: [CGPoint],
        fallbackCenter: CGPoint,
        bearingDegrees: Double,
        mapHeading: Double,
        minScreenLength: CGFloat
    ) -> [CGPoint] {
        if points.count >= 2 {
            var totalLen: CGFloat = 0
            for i in 0..<(points.count - 1) {
                totalLen += hypot(points[i + 1].x - points[i].x, points[i + 1].y - points[i].y)
            }
            if totalLen >= minScreenLength * 0.55 {
                if points.count == 2 {
                    return points
                }
                // Évaluer jusqu'à 8 points lissés le long de la courbe quadratique par points médians
                var smooth: [CGPoint] = [points[0]]
                var mids: [CGPoint] = []
                mids.reserveCapacity(points.count)
                for i in 1..<(points.count - 1) {
                    mids.append(CGPoint(
                        x: (points[i].x + points[i + 1].x) * 0.5,
                        y: (points[i].y + points[i + 1].y) * 0.5
                    ))
                }
                var prevAnchor = points[0]
                for i in 1..<(points.count - 1) {
                    let ctrl = points[i]
                    let endPt = (i == points.count - 2) ? points[points.count - 1] : mids[i - 1]
                    let midCurve = CGPoint(
                        x: 0.25 * prevAnchor.x + 0.5 * ctrl.x + 0.25 * endPt.x,
                        y: 0.25 * prevAnchor.y + 0.5 * ctrl.y + 0.25 * endPt.y
                    )
                    smooth.append(midCurve)
                    smooth.append(endPt)
                    prevAnchor = endPt
                }
                if smooth.count <= 8 {
                    return smooth
                }
                // Sous-échantillonnage uniforme à 8 points max pour le struct GPU
                var capped: [CGPoint] = []
                capped.reserveCapacity(8)
                for k in 0..<8 {
                    let idx = Int((Double(k) * Double(smooth.count - 1) / 7.0).rounded())
                    capped.append(smooth[min(smooth.count - 1, idx)])
                }
                return capped
            }
        }

        // Repli propre lorsque le tronçon est trop court ou très dézoomé
        let angleRad = CGFloat((bearingDegrees - mapHeading) * .pi / 180.0)
        let dx = sin(angleRad)
        let dy = -cos(angleRad)
        let half = max(3.5, (minScreenLength - 4.4) * 0.5)
        return [
            CGPoint(x: fallbackCenter.x - dx * half, y: fallbackCenter.y - dy * half),
            CGPoint(x: fallbackCenter.x + dx * half, y: fallbackCenter.y + dy * half)
        ]
    }

    private func makeDirectionalTrailPoints(from unitPoints: [CGPoint], length: CGFloat) -> [CGPoint]? {
        guard unitPoints.count >= 2, length > 1.0 else { return nil }
        let tail = unitPoints[0]
        var dx: CGFloat = 0
        var dy: CGFloat = 0
        for i in 1..<unitPoints.count {
            let candidateDx = tail.x - unitPoints[i].x
            let candidateDy = tail.y - unitPoints[i].y
            let d = hypot(candidateDx, candidateDy)
            if d > 1e-3 {
                dx = candidateDx / d
                dy = candidateDy / d
                break
            }
        }
        guard dx != 0 || dy != 0 else { return nil }
        let farTail = CGPoint(x: tail.x + dx * length, y: tail.y + dy * length)
        return [farTail, tail]
    }

    private func appendGPUPrimitive(
        points: [CGPoint],
        rgb: SIMD3<Float>,
        isDark: Bool,
        isSelected: Bool,
        primitiveKind: Float,
        headHighlight: Float = 1.0
    ) {
        guard points.count >= 2 else { return }
        let count = min(8, points.count)

        @inline(__always)
        func pt(_ index: Int) -> SIMD2<Float> {
            let cg = points[index]
            return SIMD2<Float>(Float(cg.x), Float(cg.y))
        }

        let p0 = pt(0)
        let p1 = pt(1)
        let p2 = count > 2 ? pt(2) : .zero
        let p3 = count > 3 ? pt(3) : .zero
        let p4 = count > 4 ? pt(4) : .zero
        let p5 = count > 5 ? pt(5) : .zero
        let p6 = count > 6 ? pt(6) : .zero
        let p7 = count > 7 ? pt(7) : .zero

        let pLast: SIMD2<Float> = {
            switch count - 1 {
            case 0: return p0
            case 1: return p1
            case 2: return p2
            case 3: return p3
            case 4: return p4
            case 5: return p5
            case 6: return p6
            default: return p7
            }
        }()

        // Englobant orienté (OBB) aligné sur l'axe du train pour réduire le taux de remplissage GPU
        let axis = pLast - p0
        let axisLen = simd_length(axis)
        let u = axisLen > 1e-4 ? (axis / axisLen) : SIMD2<Float>(1, 0)
        let v = SIMD2<Float>(-u.y, u.x)

        var minU = Float.greatestFiniteMagnitude
        var maxU = -Float.greatestFiniteMagnitude
        var minV = Float.greatestFiniteMagnitude
        var maxV = -Float.greatestFiniteMagnitude

        @inline(__always)
        func expandBounds(_ q: SIMD2<Float>) {
            let projU = simd_dot(q, u)
            let projV = simd_dot(q, v)
            if projU < minU { minU = projU }
            if projU > maxU { maxU = projU }
            if projV < minV { minV = projV }
            if projV > maxV { maxV = projV }
        }

        expandBounds(p0)
        expandBounds(p1)
        if count > 2 { expandBounds(p2) }
        if count > 3 { expandBounds(p3) }
        if count > 4 { expandBounds(p4) }
        if count > 5 { expandBounds(p5) }
        if count > 6 { expandBounds(p6) }
        if count > 7 { expandBounds(p7) }

        let isCoupling = primitiveKind > 0.5 && primitiveKind < 1.5
        let isTrail = primitiveKind > 1.5
        let margin: Float = isCoupling ? 3.5 : (isTrail ? 8.0 : (isSelected ? 17.5 : 12.5))
        minU -= margin
        maxU += margin
        minV -= margin
        maxV += margin

        let c00 = u * minU + v * minV
        let c10 = u * maxU + v * minV
        let c01 = u * minU + v * maxV
        let c11 = u * maxU + v * maxV

        let pulseVal = Float(sin(pulsePhase))
        let blob = BlobGPU(
            colorAndDark: SIMD4<Float>(rgb.x, rgb.y, rgb.z, isDark ? 1.0 : 0.0),
            params: SIMD4<Float>(2.2, 1.4, isSelected ? (5.6 + pulseVal * 1.0) : 4.2, Float(count)),
            extra: SIMD4<Float>(isSelected ? 1.0 : 0.0, pulseVal, primitiveKind, headHighlight),
            pts01: SIMD4<Float>(p0.x, p0.y, p1.x, p1.y),
            pts23: SIMD4<Float>(p2.x, p2.y, p3.x, p3.y),
            pts45: SIMD4<Float>(p4.x, p4.y, p5.x, p5.y),
            pts67: SIMD4<Float>(p6.x, p6.y, p7.x, p7.y)
        )

        let blobIndex = UInt32(cachedBlobs.count)
        cachedBlobs.append(blob)

        let v00 = VertexGPU(posPt: c00, blobIndex: blobIndex)
        let v10 = VertexGPU(posPt: c10, blobIndex: blobIndex)
        let v01 = VertexGPU(posPt: c01, blobIndex: blobIndex)
        let v11 = VertexGPU(posPt: c11, blobIndex: blobIndex)
        cachedVertices.append(contentsOf: [v00, v01, v10, v10, v01, v11])
    }

    private func colorRGB(for hex: String) -> SIMD3<Float> {
        if let cached = cachedColorsRGB[hex] {
            return cached
        }
        let color = PlatformColor(hex: hex) ?? .systemBlue
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        #if canImport(UIKit)
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        #else
        if let rgb = color.usingColorSpace(.sRGB) {
            rgb.getRed(&r, green: &g, blue: &b, alpha: &a)
        }
        #endif
        let val = SIMD3<Float>(Float(r), Float(g), Float(b))
        cachedColorsRGB[hex] = val
        return val
    }

    // MARK: - Shader Metal SDF Analytique sur Courbe

    private static let metalShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct UniformsGPU {
        float2 viewportSize;
        float2 padding;
    };

    struct BlobGPU {
        float4 colorAndDark;
        float4 params; // x=halfBody, y=halfCore, z=glowSigma, w=pointCount
        float4 extra;  // x=isSelected, y=pulse, z=isCoupling, w=glowStrength
        float4 pts01;
        float4 pts23;
        float4 pts45;
        float4 pts67;
    };

    struct VertexGPU {
        float2 posPt;
        uint blobIndex;
        uint pad;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 fragPosPt;
        uint blobIndex [[flat]];
    };

    vertex VertexOut liveBlobVertex(
        uint vid [[vertex_id]],
        const device VertexGPU* vertices [[buffer(0)]],
        constant UniformsGPU& uniforms [[buffer(1)]]
    ) {
        VertexGPU v = vertices[vid];
        float2 ndc;
        ndc.x = (v.posPt.x / uniforms.viewportSize.x) * 2.0 - 1.0;
        ndc.y = 1.0 - (v.posPt.y / uniforms.viewportSize.y) * 2.0;

        VertexOut out;
        out.position = float4(ndc, 0.0, 1.0);
        out.fragPosPt = v.posPt;
        out.blobIndex = v.blobIndex;
        return out;
    }

    inline float2 fetchPt(const device BlobGPU& b, int idx) {
        switch (idx) {
            case 0: return b.pts01.xy;
            case 1: return b.pts01.zw;
            case 2: return b.pts23.xy;
            case 3: return b.pts23.zw;
            case 4: return b.pts45.xy;
            case 5: return b.pts45.zw;
            case 6: return b.pts67.xy;
            default: return b.pts67.zw;
        }
    }

    fragment half4 liveBlobFragment(
        VertexOut in [[stage_in]],
        const device BlobGPU* blobs [[buffer(0)]]
    ) {
        const device BlobGPU& b = blobs[in.blobIndex];
        int count = clamp(int(b.params.w + 0.5f), 2, 8);
        float2 p = in.fragPosPt;

        float minDistSq = 1e12f;
        float cumLen = 0.0f;
        float bestCumLen = 0.0f;

        for (int i = 0; i < 7; i++) {
            if (i >= count - 1) break;
            float2 p0 = fetchPt(b, i);
            float2 p1 = fetchPt(b, i + 1);
            float2 ab = p1 - p0;
            float lenSq = dot(ab, ab);
            float t = lenSq > 1e-5f ? clamp(dot(p - p0, ab) / lenSq, 0.0f, 1.0f) : 0.0f;
            float2 diff = p - (p0 + ab * t);
            float dSq = dot(diff, diff);
            float segLen = sqrt(lenSq);
            if (dSq < minDistSq) {
                minDistSq = dSq;
                bestCumLen = cumLen + t * segLen;
            }
            cumLen += segLen;
        }

        float minDist = sqrt(minDistSq);
        float primitiveKind = b.extra.z;
        bool isCoupling = primitiveKind > 0.5f && primitiveKind < 1.5f;
        bool isTrail = primitiveKind > 1.5f;
        float halfBody = b.params.x;
        float sigma = b.params.z;

        // Rejet rapide hors du rayon d'effet avant exp() et mixages couleur
        float cutoff = isCoupling ? 2.0f : (isTrail ? 7.5f : (halfBody + sigma * 2.5f));
        if (minDist > cutoff) {
            return half4(0.0h);
        }

        half3 lineColor = half3(b.colorAndDark.rgb);
        bool isDark = b.colorAndDark.a > 0.5f;
        bool isSelected = b.extra.x > 0.5f;
        float uProgress = cumLen > 1e-4f ? clamp(bestCumLen / cumLen, 0.0f, 1.0f) : 0.5f;

        if (isCoupling) {
            half cAlpha = half(1.0f - smoothstep(0.6f, 1.35f, minDist)) * (isDark ? 0.65h : 0.78h);
            return half4(half3(1.0h) * cAlpha, cAlpha);
        }

        if (isTrail) {
            float trailHalfW = mix(0.35f, halfBody * 0.85f, uProgress);
            float longitudinal = pow(uProgress, 1.65f);
            half coreMask = half(1.0f - smoothstep(trailHalfW * 0.5f, trailHalfW + 0.9f, minDist));
            half glowMask = half(exp(-minDistSq / (2.0f * 3.0f * 3.0f)));
            half trailAlpha = (coreMask * 0.52h + glowMask * 0.26h) * half(longitudinal) * (isDark ? 0.95h : 0.85h);
            half3 trailColor = mix(lineColor, half3(1.0h), 0.25h * half(uProgress));
            return half4(trailColor * trailAlpha, trailAlpha);
        }

        float halfCore = b.params.y;
        float headHighlight = b.extra.w;

        // Halo externe gaussien doux sans crénelage
        half glowBase = isSelected ? 0.72h : (isDark ? 0.45h : 0.52h);
        half glowAlpha = half(exp(-minDistSq / (2.0f * sigma * sigma))) * glowBase;

        // Corps à la largeur exacte de la polyline (4.4 pt)
        half bodyMask = half(1.0f - smoothstep(halfBody - 0.55f, halfBody + 0.55f, minDist));
        half bodyAlpha = bodyMask * 0.96h;
        half3 bodyColor = mix(lineColor, half3(1.0h), isDark ? 0.42h : 0.32h);

        // Cœur incandescent blanc arrondi et légèrement rentré aux extrémités, plus vif vers l'avant (phare)
        float endDist = min(bestCumLen, max(0.0f, cumLen - bestCumLen));
        float endInset = min(1.8f, cumLen * 0.25f);
        float coreDist = length(float2(minDist, max(0.0f, endInset - endDist)));
        half coreMask = half(1.0f - smoothstep(halfCore - 0.5f, halfCore + 0.5f, coreDist));
        half frontRamp = mix(0.78h, 1.0h, half(uProgress));
        half coreAlpha = coreMask * frontRamp * 0.97h;

        // Phare avant subtil à l'extrémité avant dans le sens de marche
        half noseBoost = 0.0h;
        if (headHighlight > 0.5f) {
            float noseZone = smoothstep(0.68f, 0.96f, uProgress);
            half noseGlow = half(exp(-minDistSq / (2.0f * 2.1f * 2.1f)));
            noseBoost = half(noseZone * headHighlight) * noseGlow * (isDark ? 0.42h : 0.35h);
        }

        // Composition Porter-Duff prémultipliée en demi-précision
        half3 col = lineColor * glowAlpha;
        half a = glowAlpha;

        col = bodyColor * bodyAlpha + col * (1.0h - bodyAlpha);
        a = bodyAlpha + a * (1.0h - bodyAlpha);

        col = half3(1.0h) * coreAlpha + col * (1.0h - coreAlpha);
        a = coreAlpha + a * (1.0h - coreAlpha);

        col = min(half3(1.0h), col + half3(1.0h) * noseBoost);
        a = min(1.0h, a + noseBoost * 0.5h);

        return half4(col, a);
    }
    """
}
