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
    var id: String { variantID }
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
    var xMin: Double                // projected crop quad, scaled to full master
    var xMax: Double
    var yMin: Double
    var yMax: Double
    var rotationDegrees: Double     // already zeroed when < 0.15 deg
    var quadConvex: Bool
    var areaFraction: Double        // crop area / master area
    var aspectClose: Bool
}

// MARK: - Crop metadata for Capture One (bottom-left origin ints)
struct CropGeometry {
    var centerX: Int
    var centerY: Int
    var width: Int
    var height: Int
    var rotationDegrees: Double

    /// Convert OpenCV top-left full-res bounds to Capture One's bottom-left system.
    static func captureOneCrop(from v: VisualMatchResult, fullW: Int, fullH: Int) -> CropGeometry {
        // xMin..yMax are an axis-aligned rect in the MASTER's unrotated top-left space.
        let wU = v.xMax - v.xMin, hU = v.yMax - v.yMin
        let cxU = (v.xMin + v.xMax) / 2.0, cyU = (v.yMin + v.yMax) / 2.0
        // rotation arrives folded into (-45, 45] by the matcher; |rot| == 90
        // only via exact quarter turns after folding — handle both cases.
        let snapped = v.rotationDegrees

        // Map the rect center into the POST-rotation canvas (top-left origin).
        var outW = Double(fullW), outH = Double(fullH), cxR = cxU, cyR = cyU
        var cropW = wU, cropH = hU
        if abs(abs(snapped) - 90) < 1 {
            outW = Double(fullH); outH = Double(fullW)
            cropW = hU; cropH = wU
            if snapped > 0 { cxR = Double(fullH) - cyU; cyR = cxU }
            else          { cxR = cyU;                cyR = Double(fullW) - cxU }
        } else if abs(abs(snapped) - 180) < 1 {
            cxR = Double(fullW) - cxU; cyR = Double(fullH) - cyU
        }

        // Convert to Capture One's bottom-left centered rectangle.
        let centerX = Int(round(cxR))
        let centerY = Int(round(outH - cyR))
        return CropGeometry(centerX: centerX, centerY: centerY,
                            width: max(Int(round(cropW)), 1), height: max(Int(round(cropH)), 1),
                            rotationDegrees: snapped)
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
    var isSelected: Bool = false
    var status: Status = .pending
    var note: String = ""

    var id: String { variantID }

    var isHighConfidence: Bool {
        (matchType == .exactName || matchType == .idMatch) || confidence >= 0.6
    }
}
