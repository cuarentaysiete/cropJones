import Foundation
import SwiftUI
import AppKit

/// Thread-safe cancellation + progress counters shared with detached workers.
final class RunContext: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false
    private var _done = 0
    private var totalValue: Int

    init(total: Int) { self.totalValue = total }

    var total: Int { lock.lock(); defer { lock.unlock() }; return totalValue }

    var cancelled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _cancelled }
    }
    func cancel() { lock.lock(); _cancelled = true; lock.unlock() }
    func bump() { lock.lock(); _done += 1; lock.unlock() }
    func setTotal(_ t: Int) { lock.lock(); totalValue = t; lock.unlock() }
    var done: Int { lock.lock(); defer { lock.unlock() }; return _done }
}

@MainActor
final class AppModel: ObservableObject {
    // MARK: Published UI state
    @Published var referenceFolder: URL?
    @Published var referenceCount: Int = 0
    @Published var records: [MatchRecord] = []
    @Published var selectedRecordID: String?
    @Published var busy = false
    @Published var progressDone = 0
    @Published var progressTotal = 0
    @Published var statusText = ""
    @Published var dryRun = true
    @Published var includeAllVariants = false
    /// When several variants of the same shot exist (JPEG proxy + TIFF/RAW
    /// master), every format now pairs with its reference independently.
    /// Turn this on to additionally drop the low-quality JPEG records so the
    /// crop is only written onto the RAW/TIFF/PSD master.
    @Published var preferHighQualityMaster = false
    @Published var bannerText: String?
    @Published var errorMessage: String?
    @Published var errorNeedsAutomationPane = false
    @Published var confirmApplyCount: Int?
    @Published var summaryText: String?

    private var ctx: RunContext?
    let loader = ImageLoader()
    let bridge = CaptureOneBridge()

    var checkedCount: Int { records.filter { $0.isSelected && $0.crop != nil }.count }

    func cancel() { ctx?.cancel() }

    // MARK: - Step 1: reference folder
    func setReferenceFolder(_ url: URL) {
        guard url.hasDirectoryPath else { return }
        referenceFolder = url
        let refs = scanReferences(in: url)
        referenceCount = refs.count
        records = []
        bannerText = nil
        summaryText = nil
    }

    nonisolated func scanReferences(in url: URL) -> [ReferenceFile] {
        let jpgs = (try? FileManager.default.contentsOfDirectory(at: url,
                    includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return jpgs.filter { ["jpg", "jpeg"].contains($0.pathExtension.lowercased()) }
            .map { ReferenceFile(url: $0) }
    }

    // MARK: - Step 2: fetch from Capture One + analyze
    func runAnalysis() {
        guard !busy, let folder = referenceFolder else { return }
        busy = true
        errorMessage = nil
        errorNeedsAutomationPane = false
        bannerText = nil
        summaryText = nil
        let includeAll = includeAllVariants
        let preferHQ = preferHighQualityMaster
        let newCtx = RunContext(total: 0)
        ctx = newCtx

        Task.detached(priority: .userInitiated) { [loader, bridge] in
            do {
                let variants = try bridge.fetchSelectedVariants(includeAll: includeAll)
                let refs = self.scanReferences(in: folder)   // nonisolated func
                await MainActor.run {
                    newCtx.setTotal(variants.count)
                    self.progressTotal = variants.count
                    self.progressDone = 0
                    self.statusText = "Matching \(variants.count) files..."
                }

                // Decode references (sequential, cheap).
                var decodedRefs: [String: DecodedImage] = [:]
                for r in refs where !newCtx.cancelled {
                    decodedRefs[r.url.path] = try? loader.loadWithSIPSFallback(url: r.url)
                }
                let refsSnapshot = refs
                let decodedSnapshot = decodedRefs

                var recs = variants.map { v in
                    // Store the UNROTATED canvas frame: Apply resets rotation to 0
                    // before writing crops, so all geometry lives in that space.
                    let d = v.unrotatedDims
                    return MatchRecord(variantID: v.variantID, masterName: v.name, masterPath: v.path,
                                fullWidth: d.w, fullHeight: d.h)
                }
                recs = FileMatcher.applyNameAndTokenCascade(records: recs, references: refsSnapshot)
                if preferHQ {
                    // Group by base name; if any sibling is RAW/TIFF/PSD, mark
                    // the plain JPEG/PNG ones as skipped instead of matching them.
                    var bestQuality: [String: Int] = [:]
                    for r in recs {
                        let k = FileMatcher.baseName(r.masterName)
                        bestQuality[k] = max(bestQuality[k] ?? 0, FileMatcher.masterQuality(r.masterName))
                    }
                    for i in recs.indices where FileMatcher.masterQuality(recs[i].masterName) < (bestQuality[FileMatcher.baseName(recs[i].masterName)] ?? 1) {
                        recs[i].status = .failed
                        recs[i].note = "Skipped: a higher-quality version of this image is in the selection."
                    }
                }

                // Geometry is needed for EVERY pair: name/token only decides
                // WHICH reference to analyze against. Records with nothing to
                // analyze fail immediately and are counted up front so the
                // progress bar always reaches 100%.
                let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
                let engine = VisionEngine()
                let hasAnyRef = !decodedSnapshot.isEmpty
                // Refs already claimed by name/token cascade — exclude from visual fallback.
                let claimedRefPaths = Set(recs.compactMap { $0.referenceURL?.path })
                let unclaimedRefs = refsSnapshot.filter { !claimedRefPaths.contains($0.url.path) }
                let hasUnclaimedRefs = !unclaimedRefs.isEmpty
                var needGeometry: [Int] = []
                var skipped = 0
                for i in recs.indices {
                    if recs[i].status == .failed { newCtx.bump(); continue }   // already skipped by HQ filter
                    if recs[i].referenceURL != nil || hasUnclaimedRefs { needGeometry.append(i) }
                    else {
                        recs[i].status = .failed
                        recs[i].note = "No reference JPGs found in folder."
                        newCtx.bump(); skipped += 1
                    }
                }
                _ = skipped
                await MainActor.run { self.records = recs; self.progressDone = newCtx.done }

                let recsFixed = recs
                await parallelForEach(items: needGeometry, concurrency: cores) { idx in
                    if newCtx.cancelled { return }
                    let rec = recsFixed[idx]
                    guard let masterDecoded = try? loader.loadWithSIPSFallback(
                            url: URL(fileURLWithPath: rec.masterPath)) else {
                        newCtx.bump()
                        return
                    }
                    var update: RecordUpdate?
                    if let refURL = rec.referenceURL,
                       let ref = refsSnapshot.first(where: { $0.url == refURL }) {
                        // Paired by name/token: compute geometry against that ref only.
                        var rd = decodedSnapshot[ref.url.path]
                        if rd == nil { rd = try? loader.loadWithSIPSFallback(url: ref.url) }
                        if let rd, let result = engine.match(reference: rd, againstMaster: masterDecoded) {
                            // OpenCV projects into the DECODED pixel frame; Capture One
                            // works in its own canvas frame (RAW: lens trim / margins).
                            // Remap the quad proportionally into C1 space.
                            let c1W = rec.fullWidth, c1H = rec.fullHeight
                            let res = result.remapped(toW: c1W, toH: c1H,
                                                      fromW: masterDecoded.fullWidth,
                                                      fromH: masterDecoded.fullHeight)
                            let crop = CropGeometry.captureOneCrop(from: res,
                                                                   fullW: c1W,
                                                                   fullH: c1H)
                            update = RecordUpdate(idx: idx, referenceName: ref.name, referenceURL: ref.url,
                                                  confidence: max(result.confidence, 0.9),
                                                  rotation: result.orientationDegrees + result.rotationDegrees,
                                                  crop: crop, selectedByDefault: true,
                                                  keepExistingMatchType: true, failureReason: nil,
                                                  inliers: result.inliers,
                                                  previewRect: CGRect(x: result.xMin, y: result.yMin,
                                                                      width: result.xMax - result.xMin,
                                                                      height: result.yMax - result.yMin),
                                                  previewQuad: result.quadXY)
                        } else {
                            update = RecordUpdate(idx: idx, referenceName: ref.name, referenceURL: ref.url,
                                                  confidence: 0, rotation: 0, crop: nil,
                                                  selectedByDefault: false, keepExistingMatchType: true,
                                                  failureReason: "Paired by name, but crop geometry could not be computed.",
                                                  inliers: 0, previewRect: nil, previewQuad: nil)
                        }
                    } else {
                        // Visual fallback: exclude refs already claimed by name/token.
                        let candidates = refsSnapshot.compactMap { ref -> (ReferenceFile, DecodedImage)? in
                            guard !claimedRefPaths.contains(ref.url.path) else { return nil }
                            guard let d = decodedSnapshot[ref.url.path] else { return nil }
                            return (ref, d)
                        }
                        if let (bestRef, result) = FileMatcher.visualMatch(for: rec, masterDecoded: masterDecoded,
                                                                           candidateRefs: candidates, engine: engine) {
                            let c1W = rec.fullWidth, c1H = rec.fullHeight
                            let res = result.remapped(toW: c1W, toH: c1H,
                                                      fromW: masterDecoded.fullWidth,
                                                      fromH: masterDecoded.fullHeight)
                            let crop = CropGeometry.captureOneCrop(from: res,
                                                                   fullW: c1W,
                                                                   fullH: c1H)
                            update = RecordUpdate(idx: idx, referenceName: bestRef.name, referenceURL: bestRef.url,
                                                  confidence: result.confidence, rotation: result.orientationDegrees + result.rotationDegrees,
                                                  crop: crop, selectedByDefault: result.confidence >= 0.6,
                                                  keepExistingMatchType: false, failureReason: nil,
                                                  inliers: result.inliers,
                                                  previewRect: CGRect(x: result.xMin, y: result.yMin,
                                                                      width: result.xMax - result.xMin,
                                                                      height: result.yMax - result.yMin),
                                                  previewQuad: result.quadXY)
                        }
                    }
                    newCtx.bump()
                    let done = newCtx.done
                    await MainActor.run {
                        if let u = update { self.applyUpdate(u) }
                        self.progressDone = done
                        self.statusText = "Analyzing \(done) of \(newCtx.total) files..."
                    }
                }

                await MainActor.run {
                    self.busy = false
                    self.statusText = newCtx.cancelled ? "Cancelled." : "Review results below before applying."
                }
            } catch {
                await MainActor.run {
                    self.busy = false
                    self.errorMessage = error.localizedDescription
                    self.errorNeedsAutomationPane = (error as? CaptureOneError)?.needsAutomationPane ?? false
                }
            }
        }
    }

    struct RecordUpdate {
        let idx: Int
        let referenceName: String
        let referenceURL: URL
        let confidence: Double
        let rotation: Double
        let crop: CropGeometry?
        let selectedByDefault: Bool
        let keepExistingMatchType: Bool
        let failureReason: String?
        let inliers: Int
        let previewRect: CGRect?
        let previewQuad: [Double]?
    }

    private func applyUpdate(_ u: RecordUpdate) {
        guard u.idx < records.count else { return }
        records[u.idx].referenceName = u.referenceName
        records[u.idx].referenceURL = u.referenceURL
        if !u.keepExistingMatchType { records[u.idx].matchType = .visualMatch }
        records[u.idx].confidence = u.confidence
        records[u.idx].rotation = u.rotation
        records[u.idx].note = "inliers \(u.inliers)"
        if let reason = u.failureReason {
            records[u.idx].status = .failed
            records[u.idx].note = reason
            return
        }
        records[u.idx].crop = u.crop
        records[u.idx].previewRect = u.previewRect
        records[u.idx].previewQuad = u.previewQuad
        records[u.idx].isSelected = u.selectedByDefault
        records[u.idx].status = .matched
    }

    // MARK: - Step 4: dry run / apply
    func runDryRunOrApply() {
        guard !busy else { return }
        let checked = records.filter { $0.isSelected && $0.crop != nil }
        if !dryRun && checked.count > 25 { confirmApplyCount = checked.count; return }
        executeAction(checked: checked)
    }

    func confirmedApply() {
        confirmApplyCount = nil
        executeAction(checked: records.filter { $0.isSelected && $0.crop != nil })
    }

    private func executeAction(checked: [MatchRecord]) {
        busy = true
        errorMessage = nil
        let isDry = dryRun
        let bridge = self.bridge
        Task.detached(priority: .userInitiated) {
            if isDry {
                let problems = Self.validate(checked: checked)
                await MainActor.run {
                    self.busy = false
                    self.summaryText = problems.isEmpty
                        ? "Dry run OK for \(checked.count) variants. No changes were made to Capture One."
                        : "Dry run found \(problems.count) problem(s):\n" + problems.joined(separator: "\n")
                }
            } else {
                let items = checked.compactMap { r -> (variantID: String, crop: CropGeometry, fullWidth: Int, fullHeight: Int)? in
                    guard let c = r.crop, r.fullWidth > 0, r.fullHeight > 0 else { return nil }
                    return (r.variantID, c, r.fullWidth, r.fullHeight)
                }
                do {
                    try bridge.applyCrops(items)
                    await MainActor.run {
                        self.busy = false
                        let ids = Set(items.map { $0.variantID })
                        for i in self.records.indices where ids.contains(self.records[i].variantID) {
                            self.records[i].status = .applied
                        }
                        self.bannerText = "Applied \(items.count) crops successfully."
                    }
                } catch {
                    await MainActor.run {
                        self.busy = false
                        self.errorMessage = error.localizedDescription
                        self.errorNeedsAutomationPane = (error as? CaptureOneError)?.needsAutomationPane ?? false
                    }
                }
            }
        }
    }

    /// Dry-run validation: geometry bounds only (variant existence is implied by the table).
    nonisolated static func validate(checked: [MatchRecord]) -> [String] {
        var problems: [String] = []
        for r in checked {
            guard let c = r.crop else { continue }
            if c.width < 1 || c.height < 1 { problems.append("\(r.masterName): crop too small") }
            // Crop lives in the FINAL (post-rotation) canvas; validate there.
            let q = Int((c.orientationDegrees / 90.0).rounded()) % 4
            var uW = Double(r.fullWidth), uH = Double(r.fullHeight)
            if q == 1 || q == 3 || q == -1 || q == -3 { swap(&uW, &uH) }
            let f = abs(c.rotationDegrees) * .pi / 180.0
            let wF = uW * cos(f) + uH * sin(f)
            let hF = uW * sin(f) + uH * cos(f)
            // Plain edge test: a crop is in bounds iff both edges sit inside
            // the canvas. The old `w/2 + max(cx, W-cx) > W` formula flagged
            // perfectly valid off-center crops as "exceeds image bounds".
            let left  = Double(c.centerX) - Double(c.width)  / 2
            let right = Double(c.centerX) + Double(c.width)  / 2
            let bot   = Double(c.centerY) - Double(c.height) / 2   // bottom-left origin
            let top   = Double(c.centerY) + Double(c.height) / 2
            if left < -1 || right > wF + 1 || bot < -1 || top > hF + 1 {
                problems.append("\(r.masterName): crop exceeds image bounds")
            }
        }
        return problems
    }

    // MARK: - CSV report
    func exportDryRunReport() {
        var lines = ["capture_one_file,matched_reference,confidence,center_x,center_y,width,height,orientation,fine_rotation"]
        for r in records where r.isSelected {
            let c = r.crop
            lines.append([r.masterName, r.referenceName ?? "", String(format: "%.2f", r.confidence),
                          c.map { "\($0.centerX)" } ?? "", c.map { "\($0.centerY)" } ?? "",
                          c.map { "\($0.width)" } ?? "", c.map { "\($0.height)" } ?? "",
                          String(format: "%.0f", r.crop?.orientationDegrees ?? 0),
                          String(format: "%.2f", r.crop?.rotationDegrees ?? 0)].joined(separator: ","))
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "cropjones_dry_run_report.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? lines.joined(separator: "\n").data(using: .utf8)?.write(to: url)
    }
}

// MARK: - Bounded TaskGroup helper
func parallelForEach<T: Sendable>(items: [T], concurrency: Int,
                                  work: @escaping @Sendable (T) async -> Void) async {
    await withTaskGroup(of: Void.self) { group in
        var iterator = items.makeIterator()
        var pending = items.count
        func spawnNext() {
            guard pending > 0, let item = iterator.next() else { return }
            pending -= 1
            group.addTask { await work(item) }
        }
        for _ in 0..<min(concurrency, items.count) { spawnNext() }
        while pending > 0 {
            await group.next()
            spawnNext()
        }
    }
}
