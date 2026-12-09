import Foundation
import CoreGraphics

// MARK: - Match types (3-level cascade)
enum MatchType: String {
    case exactName = "Exact Name"
    case idMatch = "ID Match"
    case visualMatch = "Visual Match"
    case none = "No match found"
}

// MARK: - Capture One variant fetched in batch call #1
struct MasterVariant: Identifiable {
    let variantID: String      // C1 variant id
    let name: String           // parent image file name
    let path: String           // POSIX path on disk
    let width: Int             // full pixel dims reported by C1
    let height: Int
    var rotation: Double = 0       // adjustments.rotation (fine tilt, CW deg)
    var orientation: Double = 0    // adjustments.orientation (quarter turn CW deg)
    var id: String { variantID }

    /// Capture One reports canvas dims in the ROTATED display space: a fine
    /// tilt expands the canvas to the rotated image's bounding box, and a
    /// quarter turn swaps width/height. Apply resets rotation first, so all
    /// crop math must happen in the UNROTATED canvas frame — invert here.
    var unrotatedDims: (w: Int, h: Int) {
        var W = Double(width), H = Double(height)
        let q = Int((orientation / 90.0).rounded()) % 4
        if q == 1 || q == 3 { swap(&W, &H) }
        let f = rotation * .pi / 180.0
        let c = cos(f), s = sin(f)
        let det = c * c - s * s
        guard abs(det) > 0.05 else { return (Int(W.rounded()), Int(H.rounded())) }
        // bbox of uW×uH rotated by f: W' = uW·c + uH·s ; H' = uW·s + uH·c
        let uW = (W * c - H * s) / det
        let uH = (H * c - W * s) / det
        return (max(1, Int(uW.rounded())), max(1, Int(uH.rounded())))
    }
}

// MARK: - Reference JPG found in the dropped folder
struct ReferenceFile: Identifiable {
    let url: URL
    var name: String { url.lastPathComponent }
    var id: String { url.path }
}

// MARK: - Visual engine output (OpenCV, full-master pixel coords, top-left origin)
struct VisualMatchResult {
    var inliers: Int
    var confidence: Double          // 0...1 from inliers + geometric sanity
    var xMin: Double                // upright native-space bbox (checks only)
    var xMax: Double
    var yMin: Double
    var yMax: Double
    var rotationDegrees: Double     // fine tilt (-45..45), C1 CW-positive
    var orientationDegrees: Double  // quarter turn 0/90/180/270 CW (C1 `orientation`)
    var quadXY: [Double]            // crop quad, NATIVE full-res top-left: x0,y0,...,x3,y3
    var quadConvex: Bool
    var areaFraction: Double        // crop area / master area
    var aspectClose: Bool

    /// Remap native-space geometry from the decoded pixel frame into Capture
    /// One's canvas frame. Both frames share the same pixel density; C1's
    /// canvas is the decoded frame trimmed by symmetric black/lens margins,
    /// so the mapping is a pure translation of half the margin difference.
    /// (v1.0.3 used proportional scaling — that shrank crops ~2%; fixed here.)
    func remapped(toW: Int, toH: Int, fromW: Int, fromH: Int) -> VisualMatchResult {
        guard fromW > 0, fromH > 0, toW > 0, toH > 0 else { return self }
        let dx = (Double(toW) - Double(fromW)) / 2.0
        let dy = (Double(toH) - Double(fromH)) / 2.0
        guard abs(dx) > 0.5 || abs(dy) > 0.5 else { return self }
        var r = self
        r.quadXY = stride(from: 0, to: quadXY.count, by: 2).flatMap { i in
            [quadXY[i] + dx, quadXY[i + 1] + dy]
        }
        r.xMin += dx; r.xMax += dx; r.yMin += dy; r.yMax += dy
        return r
    }
}

// MARK: - Crop metadata for Capture One (bottom-left origin ints)
struct CropGeometry {
    var centerX: Int
    var centerY: Int
    var width: Int
    var height: Int
    var rotationDegrees: Double     // fine tilt written to adjustments.rotation
    var orientationDegrees: Double  // quarter turn written to adjustments.orientation

    /// Map the native-space crop quad into Capture One's `crop` property.
    ///
    /// CRITICAL (v1.0.6): C1 interprets `crop` in the CURRENT (post-rotation)
    /// canvas frame — the user's manual portrait crop (h=4497 > unrotated
    /// height 4067) proves it. Apply therefore sets orientation/rotation
    /// FIRST and writes the crop LAST, in final-canvas coordinates. The
    /// final canvas is the bbox of the unrotated canvas rotated by the full
    /// angle: quarter turn swaps axes, fine tilt f expands to
    /// W_F = uW·|cos f| + uH·|sin f| (verified: 6101×4067 with q270+f15.125
    /// -> 5518×6951, exactly what C1 reports). The transform of a point is
    /// quarter-turn, then CW rotation about the intermediate center, then
    /// + half-expansion margins — identical to C1's own crop relocation
    /// measured live on img_8946 ({2073,2620} -> {2366,3075}).
    static func captureOneCrop(from v: VisualMatchResult, fullW: Int, fullH: Int) -> CropGeometry {
        let q = Int((v.orientationDegrees / 90.0).rounded()) % 4   // CW quarter turns
        let f = v.rotationDegrees * .pi / 180.0
        var oW = Double(fullW), oH = Double(fullH)
        var pts = stride(from: 0, to: min(v.quadXY.count, 8), by: 2).map { i in
            CGPoint(x: v.quadXY[i], y: v.quadXY[i + 1])
        }
        guard !pts.isEmpty else {
            return CropGeometry(centerX: fullW / 2, centerY: fullH / 2, width: fullW, height: fullH,
                                rotationDegrees: v.rotationDegrees, orientationDegrees: v.orientationDegrees)
        }
        // Quarter turns (top-left coords, y-down). CW90: (x,y)->(H-y, x).
        for _ in 0..<abs(q) {
            if q > 0 {
                pts = pts.map { CGPoint(x: oH - $0.y, y: $0.x) }
            } else {
                pts = pts.map { CGPoint(x: $0.y, y: oW - $0.x) }
            }
            swap(&oW, &oH)
        }
        // Fine tilt: expand to final canvas, rotate CW about intermediate
        // center, then shift by half the expansion margins (C1's own rule).
        let cf = cos(f), sf = sin(f)
        let acf = abs(cf), asf = abs(sf)
        let wF = oW * acf + oH * asf, hF = oW * asf + oH * acf
        let mx = (wF - oW) / 2, my = (hF - oH) / 2
        let cx0 = oW / 2, cy0 = oH / 2
        pts = pts.map { p in
            let dx = p.x - cx0, dy = p.y - cy0
            return CGPoint(x: cx0 + cf * dx - sf * dy + mx,
                           y: cy0 + sf * dx + cf * dy + my)   // CW in y-down
        }
        let xs = pts.map { $0.x }, ys = pts.map { $0.y }
        let xMin = max(xs.min() ?? 0, 0), xMax = min(xs.max() ?? wF, wF)
        let yMin = max(ys.min() ?? 0, 0), yMax = min(ys.max() ?? hF, hF)
        let cx = (xMin + xMax) / 2, cyTop = (yMin + yMax) / 2
        var wC = Int((xMax - xMin).rounded())
        var hC = Int((yMax - yMin).rounded())
        var cxR = Int(cx.rounded())
        var cyBL = Int((hF - cyTop).rounded())   // bottom-left origin in FINAL canvas
        // Clamp the crop rect to stay within the final canvas [0, wF] x [0, hF].
        if wC > Int(wF) { wC = Int(wF) }
        if hC > Int(hF) { hC = Int(hF) }
        if cxR - wC / 2 < 0 { cxR = wC / 2 }
        if cxR + wC / 2 > Int(wF) { cxR = Int(wF) - wC / 2 }
        if cyBL - hC / 2 < 0 { cyBL = hC / 2 }
        if cyBL + hC / 2 > Int(hF) { cyBL = Int(hF) - hC / 2 }
        return CropGeometry(centerX: max(0, cxR),
                            centerY: max(0, cyBL),
                            width: max(1, wC),
                            height: max(1, hC),
                            rotationDegrees: f == 0 ? 0 : v.rotationDegrees,
                            orientationDegrees: v.orientationDegrees)
    }
}

// MARK: - One row in the review table
struct MatchRecord: Identifiable {
    enum Status: String {
        case pending = "Pending"
        case matched = "Matched"
        case noMatch = "No match"
        case validated = "Dry-run OK"
        case applied = "Applied"
        case failed = "Failed"
    }

    let variantID: String
    var masterName: String
    var masterPath: String
    var fullWidth: Int
    var fullHeight: Int
    var referenceName: String?
    var referenceURL: URL?
    var matchType: MatchType = .none
    var confidence: Double = 0
    var rotation: Double = 0
    var crop: CropGeometry?
    /// Axis-aligned rect in master unrotated full-res top-left space (preview only).
    var previewRect: CGRect?
    var previewQuad: [Double]?
    var isSelected: Bool = false
    var status: Status = .pending
    var note: String = ""

    var id: String { variantID }

    var isHighConfidence: Bool {
        (matchType == .exactName || matchType == .idMatch) || confidence >= 0.6
    }
}
