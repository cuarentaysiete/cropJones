import Foundation
import AppKit

enum CaptureOneError: LocalizedError {
    case notRunning
    case noDocument
    case nothingSelected
    case automationDenied
    case psdEditingDisabled
    case scriptFailed(String)

    var errorDescription: String? {
        switch self {
        case .notRunning:
            return "Capture One is not running. Please open Capture One and try again."
        case .noDocument:
            return "No document is open in Capture One. Open the session that contains the master files."
        case .nothingSelected:
            return "No images are selected in Capture One. Select the variants you want matched, then press the button again."
        case .automationDenied:
            return "macOS blocked CropJones from controlling Capture One. Allow it in System Settings > Privacy & Security > Automation."
        case .psdEditingDisabled:
            return "Editing PSDs is disabled in Capture One. Turn it on in Capture One Settings > Image > Editing > Enable PSD."
        case .scriptFailed(let m):
            if m.contains("45") && m.localizedCaseInsensitiveContains("rotation") {
                return "Capture One rejected the rotation: it only accepts angles between -45 and +45 degrees. The crop was clamped to the closest equivalent; try re-matching this variant."
            }
            return "Capture One reported an error: \(m)"
        }
    }

    var needsAutomationPane: Bool { if case .automationDenied = self { return true }; return false }
}

/// Talks to Capture One through exactly TWO batch AppleScript calls:
/// (1) fetch selected variants, (2) apply approved crops.
final class CaptureOneBridge: @unchecked Sendable {
    static let fieldSep = "\u{1F}"   // unit separator between fields
    static let rowSep = "\n"

    /// Resolve the *running* Capture One by bundle id (the user may have
    /// "Capture One.app" or "Capture One 21.app" open; name-based tells hit
    /// the wrong instance and raise a spurious -600).
    private func tellTarget() -> String {
        let apps = NSWorkspace.shared.runningApplications.filter {
            ($0.localizedName ?? "").localizedCaseInsensitiveContains("capture one") ||
            ($0.bundleIdentifier ?? "").localizedCaseInsensitiveContains("captureone")
        }
        if let bid = apps.first?.bundleIdentifier, !bid.isEmpty {
            return "tell application id \"\(bid)\""
        }
        return "tell application \"Capture One\""
    }

    // MARK: - Batch call 1: selected variants (id | name | posix path | w | h)
    private var captureOneIsRunning: Bool {
        !NSWorkspace.shared.runningApplications.filter {
            ($0.localizedName ?? "").localizedCaseInsensitiveContains("capture one")
        }.isEmpty
    }

    func fetchSelectedVariants(includeAll: Bool = false) throws -> [MasterVariant] {
        guard captureOneIsRunning else { throw CaptureOneError.notRunning }
        // "selected variants of current document" is deprecated/hidden in the C1
        // dictionary and raises -1728; filter by the public `selected` flag instead.
        let selector = includeAll ? "variants of current document" : "(variants of current document whose selected is true)"
        let source = """
        \(tellTarget())
            set txt to ""
            repeat with v in (\(selector))
                set vid to id of v as text
                set pi to parent image of v
                set nm to name of pi
                set pth to path of pi
                set dims to dimensions of pi
                set w to item 1 of dims
                set h to item 2 of dims
                set adj to adjustments of v
                set rr to rotation of adj as text
                set oo to orientation of adj as text
                set txt to txt & vid & "|f|" & nm & "|f|" & pth & "|f|" & w & "|f|" & h & "|f|" & rr & "|f|" & oo & "\n"
            end repeat
            return txt
        end tell
        """
        let raw = try run(source: source)
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CaptureOneError.nothingSelected }
        var result: [MasterVariant] = []
        for line in raw.components(separatedBy: CaptureOneBridge.rowSep) {
            let f = line.components(separatedBy: "|f|")
            guard f.count >= 5, let w = Int(f[3]), let h = Int(f[4]) else { continue }
            // AppleScript `as text` may render decimals with a locale comma.
            func num(_ i: Int) -> Double {
                guard i < f.count else { return 0 }
                return Double(f[i].replacingOccurrences(of: ",", with: ".")) ?? 0
            }
            result.append(MasterVariant(variantID: f[0], name: f[1], path: f[2], width: w, height: h,
                                        rotation: num(5), orientation: num(6)))
        }
        if result.isEmpty { throw CaptureOneError.nothingSelected }
        return result
    }

    // MARK: - Batch call 2: apply crops by variant id (skipped entirely in Dry Run)
    /// Applies crops and returns per-variant read-back: variantID -> written values.
    /// The read happens inside the SAME AppleScript run (no extra round trip) so we
    /// can tell the user when Capture One silently altered a crop — it does clamp
    /// crops to the IMAGE bounds even though the canvas is tilt-expanded, which is
    /// exactly how a rotated crop can look right in the preview yet land wrong.
    func applyCrops(_ items: [(variantID: String, crop: CropGeometry, fullWidth: Int, fullHeight: Int)]) throws -> [String: [Double]] {
        guard captureOneIsRunning else { throw CaptureOneError.notRunning }
        // NOTE: do NOT wrap writes in `try / on error errText number errNum`
        // inside the tell blocks — Capture One's dictionary parsing rejects it
        // with -2741. Bounds safety comes from captureOneCrop clamping and
        // from validate(); a genuine failure aborts the batch with a clear
        // message, which is better than silently half-applying.
        var body = "        set verifyOut to \"\\n\"\n"
        for it in items {
            let c = it.crop
            body += """
            set v to first variant whose id is "\(it.variantID)"
            -- RESET first: clear any pre-existing tilt, quarter turn, locked
            -- crop shape and out-of-image crop, then select the whole canvas.
            -- Verified live on C1 16.9: "Unconstrained" is the built-in free
            -- ratio name; "" and `missing value` are both rejected (-50/-1700).
            set adj to adjustments of v
            set rotation of adj to 0
            set orientation of adj to 0
            set crop aspect ratio of v to "Unconstrained"
            set crop outside image of v to false
            set crop of v to {\(it.fullWidth / 2), \(it.fullHeight / 2), \(it.fullWidth), \(it.fullHeight)}

            """
            let ori = Int(c.orientationDegrees.rounded()) % 360
            if ori != 0 {
                body += "set orientation of adj to \(ori)\n            "
            }
            let deg = max(-45.0, min(45.0, c.rotationDegrees))
            if abs(deg) >= 0.15 {
                body += "set rotation of adj to \(String(format: "%.3f", deg))\n            "
            }
            // Write the crop LAST: our coordinates live in the FINAL
            // (post-rotation, tilt-expanded) canvas frame — exactly like
            // cropping manually in C1 after rotating. Writing earlier made
            // C1 clamp out-of-bounds values on quarter-turned masters.
            body += "set crop of v to {\(c.centerX), \(c.centerY), \(c.width), \(c.height)}\n            "
            // Read back what C1 actually kept.
            body += """
            set c2 to crop of v
            set verifyOut to verifyOut & "\(it.variantID)" & sep & ((item 1 of c2) as text) & sep & ((item 2 of c2) as text) & sep & ((item 3 of c2) as text) & sep & ((item 4 of c2) as text) & sep & ((rotation of adj) as text) & sep & ((orientation of adj) as text) & "\n"

            """
        }
        let script = """
        \(tellTarget())
            tell current document
            set sep to "\u{1F}"
        \(body)        return verifyOut
        end tell
        end tell
        """
        let out = try run(source: script)
        return Self.parseVerify(out)
    }

    /// "id\u{1F}cx\u{1F}cy\u{1F}w\u{1F}h\u{1F}rot\u{1F}ori" rows -> dictionary.
    static func parseVerify(_ text: String) -> [String: [Double]] {
        var result: [String: [Double]] = [:]
        for line in text.split(separator: "\n") {
            let f = line.split(separator: "\u{1F}", omittingEmptySubsequences: false)
            guard f.count >= 7, let id = String(f[0]) as String?, !id.isEmpty else { continue }
            let nums = f[1...6].map { Double(String($0).replacingOccurrences(of: ",", with: ".")) ?? 0 }
            result[id] = nums
        }
        return result
    }

    // MARK: - Execution + friendly error mapping
    @discardableResult
    private func run(source: String) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", source]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { throw CaptureOneError.scriptFailed(error.localizedDescription) }
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8) ?? ""
        switch p.terminationStatus {
        case 0:
            return text
        default:
            let msg = text.trimmingCharacters(in: .whitespacesAndNewlines)
            // A live -600 from osascript while C1 IS running means macOS is
            // hiding the target: automation permission was denied.
            if msg.contains("-600"), !captureOneIsRunning { throw CaptureOneError.notRunning }
            if msg.contains("-600") { throw CaptureOneError.automationDenied }
            if msg.contains("-1743") || msg.localizedCaseInsensitiveContains("not allowed") ||
               msg.localizedCaseInsensitiveContains("authorized to control") {
                throw CaptureOneError.automationDenied
            }
            if msg.localizedCaseInsensitiveContains("PSD") {
                throw CaptureOneError.psdEditingDisabled
            }
            if msg.contains("-1728") || msg.localizedCaseInsensitiveContains("can’t get document") ||
               msg.localizedCaseInsensitiveContains("can't get document") {
                throw CaptureOneError.noDocument
            }
            throw CaptureOneError.scriptFailed(msg.isEmpty ? "osascript exit \(p.terminationStatus)" : msg)
        }
    }

    /// Opens System Settings straight at the Automation pane.
    static func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }
}
