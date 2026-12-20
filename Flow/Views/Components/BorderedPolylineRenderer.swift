import MapKit
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

class BorderedPolylineRenderer: MKPolylineRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let colored = polyline as? ColoredPolyline,
              !colored.laneOffsets.isEmpty,
              colored.laneOffsets.count == colored.pointCount,
              colored.pointCount >= 2,
              zoomScale > 0 else {
            super.draw(mapRect, zoomScale: zoomScale, in: context)
            return
        }

        let count = colored.pointCount
        let pts = colored.points()
        let offsets = colored.laneOffsets

        // En espace MKMapPoint, 1 point écran = 1 / zoomScale.
        // Le pas entre deux lignes voisines correspond exactement à la largeur de la bande colorée :
        // zéro espace et zéro chevauchement à TOUS les niveaux de zoom.
        let baseFillPts = colored.stripeBaseWidthPts > 0 ? colored.stripeBaseWidthPts : self.lineWidth
        let pitchMapUnits = Double(baseFillPts) / Double(zoomScale)
        let strokeWidthMapUnits = CGFloat(Double(self.lineWidth) / Double(zoomScale))

        let cgPath = CGMutablePath()
        var prevTx: Double?
        var prevTy: Double?

        for i in 0..<count {
            let mp = pts[i]
            let prev = pts[max(0, i - 1)]
            let next = pts[min(count - 1, i + 1)]
            let vx = next.x - prev.x
            let vy = next.y - prev.y
            let vLen = hypot(vx, vy)

            var ox = 0.0
            var oy = 0.0
            let lane = Double(offsets[i])

            if vLen > 1e-6 && abs(lane) > 1e-4 {
                var tx = vx / vLen
                var ty = vy / vLen
                // Orientation canonique + continuité identiques à applyParallelCorridorOffsets
                if let ptx = prevTx, let pty = prevTy {
                    if (tx * ptx + ty * pty) < 0 {
                        tx = -tx
                        ty = -ty
                    }
                } else if tx < -1e-6 || (abs(tx) <= 1e-6 && ty < 0) {
                    tx = -tx
                    ty = -ty
                }
                prevTx = tx
                prevTy = ty

                // Normale perpendiculaire (en MKMapPoint, +y est Sud donc on inverse le signe
                // pour conserver la même correspondance gauche/droite qu'en coordonnées lat/lon)
                let nx = ty
                let ny = -tx
                let shift = lane * pitchMapUnits
                ox = nx * shift
                oy = ny * shift
            } else if abs(lane) <= 1e-4 {
                prevTx = nil
                prevTy = nil
            }

            let drawPt = point(for: MKMapPoint(x: mp.x + ox, y: mp.y + oy))
            if i == 0 {
                cgPath.move(to: drawPt)
            } else {
                cgPath.addLine(to: drawPt)
            }
        }

        context.saveGState()
        context.addPath(cgPath)
        context.setStrokeColor((self.strokeColor ?? colored.color).cgColor)
        context.setAlpha(self.alpha)
        context.setLineWidth(strokeWidthMapUnits)
        context.setLineJoin(self.lineJoin)
        context.setLineCap(self.lineCap)
        if let dash = self.lineDashPattern, !dash.isEmpty {
            let lengths = dash.map { CGFloat($0.doubleValue) / zoomScale }
            context.setLineDash(phase: self.lineDashPhase / zoomScale, lengths: lengths)
        }
        context.strokePath()
        context.restoreGState()
    }
}
