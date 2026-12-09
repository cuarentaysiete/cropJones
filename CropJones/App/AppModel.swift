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
    @Published var bannerText: String?
    @Published var errorMessage: String?
    @Published var errorNeedsAutomationPane = false
    @Published var confirmApplyCount: Int?
    @Published var summaryText: String?

    private var ctx: RunContext?
    let loader = ImageLoader()
    let bridge = CaptureOneBridge()

    var checkedCount: Int { records.filter { $0.isSelected && $0.crop != nil }.count }

    /// Master file extensions present in the results, with row counts, so the
    /// UI can offer "select / deselect every TIFF (or JPG, or DNG…)" in one go.
    var availableFormats: [(ext: String, count: Int)] {
        var counts: [String: Int] = [:]
        for r in records {
            let e = (r.masterPath as NSString).pathExtension.lowercased()
            counts[e, default: 0] += 1
        }
        return counts.map { ($0.key, $0.value) }.sorted { $0.count > $1.count }
    }

    func setSelection(format ext: String, selected: Bool) {
        for i in records.indices where (records[i].masterPath as NSString).pathExtension.lowercased() == ext {
            records[i].isSelected = selected
        }
    }

    /// Whether every / some / none of the rows with this extension are checked.
    enum SelectionState { case none, some, all }

    func formatSelectionState(_ ext: String) -> SelectionState {
        let rows = records.filter { ($0.masterPath as NSString).pathExtension.lowercased() == ext }
        if rows.isEmpty { return .none }
        if rows.allSatisfy({ $0.isSelected }) { return .all }
        return rows.contains(where: { $0.isSelected }) ? .some : .none
    }

    /// Toggle a whole format in one click: on -> off, off (or partial) -> on.
    func toggleFormat(_ ext: String) {
        let turnOn = formatSelectionState(ext) != .all
        for i in records.indices where (records[i].masterPath as NSString).pathExtension.lowercased() == ext {
            records[i].isSelected = turnOn
        }
    }

    func setSelectionAll(selected: Bool) {
        for i in records.indices { records[i].isSelected = selected }
    }

    /// Reference JPGs found in the dropped folder, kept so the UI can offer
    /// them in the "assign reference by hand" menu even after matching ended.
    @Published var referenceFiles: [ReferenceFile] = []
    /// Row currently shown in the manual crop editor (variantID).
    @Published var editingVariantID: String? = nil

    func cancel() { ctx?.cancel() }

    // MARK: - Manual overrides (A: pairing, B: crop)

    func recordIndex(_ variantID: String) -> Int? { records.firstIndex { $0.variantID == variantID } }

    /// A) Pair this master with a reference the matcher did not pick, then
    /// recompute geometry against it. If SIFT still cannot solve the crop, the
    /// pairing is kept and the row says so — the manual editor is then the way in.
    func assignReference(variantID: String, to refURL: URL) {
        guard let idx = recordIndex(variantID), !busy else { return }
        records[idx].referenceURL = refURL
        records[idx].referenceName = refURL.lastPathComponent
        records[idx].matchType = .manualPair
        records[idx].isManual = true
        records[idx].status = .pending
        records[idx].note = "Recomputing…"
        computeGeometry(idx: idx, markManual: true)
    }

    /// A) Re-run visual matching for one row against every reference in the
    /// folder (used when the automatic pass ran out of time or was cancelled).
    func retryVisualMatch(variantID: String) {
        guard let idx = recordIndex(variantID), !busy else { return }
        records[idx].status = .pending
        records[idx].note = "Searching…"
        computeGeometry(idx: idx, markManual: false)
    }

    /// A) Drop the pairing and any crop back to the untouched state.
    func clearPairing(variantID: String) {
        guard let idx = recordIndex(variantID) else { return }
        records[idx].referenceName = nil
        records[idx].referenceURL = nil
        records[idx].matchType = .none
        records[idx].confidence = 0
        records[idx].rotation = 0
        records[idx].crop = nil
        records[idx].previewRect = nil
        records[idx].previewQuad = nil
        records[idx].isSelected = false
        records[idx].isManual = false
        records[idx].status = .noMatch
        records[idx].note = ""
    }

    /// B) Accept a hand-drawn / hand-typed crop for a row.
    func commitManualCrop(variantID: String, draft: ManualCropDraft) {
        guard let idx = recordIndex(variantID) else { return }
        let rec = records[idx]
        guard rec.fullWidth > 0, rec.fullHeight > 0 else {
            records[idx].note = "Capture One reported no canvas size for this variant."
            return
        }
        let crop = draft.geometry(fullW: rec.fullWidth, fullH: rec.fullHeight)
        records[idx].crop = crop
        records[idx].orientation = draft.orientation
        records[idx].fineRotation = draft.fine
        records[idx].rotation = draft.orientation + draft.fine
        records[idx].previewRect = draft.rect
        records[idx].previewQuad = nil
        records[idx].matchType = .manualCrop
        records[idx].isManual = true
        records[idx].isSelected = true
        records[idx].status = .matched
        records[idx].note = "Manual crop"
        editingVariantID = nil
    }

    /// Shared single-row geometry pass used by assign/retry. Runs off the main
    /// actor so a big RAW decode never freezes the table.
    private func computeGeometry(idx: Int, markManual: Bool) {
        guard idx < records.count else { return }
        let rec = records[idx]
        let loader = self.loader
        let refs = self.referenceFiles
        busy = true
        Task.detached(priority: .userInitiated) { [loader] in
            let engine = VisionEngine()
            let outcome = Self.solveSingle(record: rec, references: refs, loader: loader, engine: engine)
            await MainActor.run {
                self.busy = false
                guard let i = self.recordIndex(rec.variantID) else { return }
                self.applySingle(i: i, outcome: outcome, markManual: markManual)
            }
        }
    }

    /// Decode master + candidate references and try each until one solves.
    nonisolated static func solveSingle(record rec: MatchRecord,
                                        references: [ReferenceFile],
                                        loader: ImageLoader,
                                        engine: VisionEngine) -> SingleOutcome {
        guard let masterDecoded = try? loader.loadWithSIPSFallback(url: URL(fileURLWithPath: rec.masterPath))
        else { return .decodeFailed }
        let c1W = rec.fullWidth, c1H = rec.fullHeight
        // Preferred pair first (explicit assignment), then every other reference.
        let ordered: [ReferenceFile] = rec.referenceURL.map { u in
            references.filter { $0.url == u } + references.filter { $0.url != u }
        } ?? references
        for ref in ordered {
            guard let rd = try? loader.loadWithSIPSFallback(url: ref.url) else { continue }
            guard let result = engine.match(reference: rd, againstMaster: masterDecoded) else { continue }
            let res = result.remapped(toW: c1W, toH: c1H,
                                      fromW: masterDecoded.fullWidth, fromH: masterDecoded.fullHeight)
            let crop = CropGeometry.captureOneCrop(from: res, fullW: c1W, fullH: c1H)
            return .solved(ref: ref, result: result, crop: crop,
                           rect: CGRect(x: res.xMin, y: res.yMin,
                                        width: res.xMax - res.xMin, height: res.yMax - res.yMin),
                           quad: res.quadXY)
        }
        return .noGeometry(masterDecoded: masterDecoded)
    }

    enum SingleOutcome {
        case decodeFailed
        case noGeometry(masterDecoded: DecodedImage)
        case solved(ref: ReferenceFile, result: VisualMatchResult, crop: CropGeometry,
                    rect: CGRect, quad: [Double])
    }

    private func applySingle(i: Int, outcome: SingleOutcome, markManual: Bool) {
        switch outcome {
        case .decodeFailed:
            records[i].status = .failed
            records[i].note = "Could not decode the master file. Convert it to TIFF/PNG and retry."
        case .noGeometry:
            records[i].status = .failed
            records[i].note = markManual
                ? "Paired by hand, but the crop could not be matched. Use 'Set crop manually…'."
                : "No reference in the folder produced enough feature matches."
        case .solved(let ref, let result, let crop, let rect, let quad):
            records[i].referenceName = ref.name
            records[i].referenceURL = ref.url
            records[i].confidence = max(result.confidence, markManual ? 0.9 : result.confidence)
            records[i].orientation = result.orientationDegrees
            records[i].fineRotation = result.rotationDegrees
            records[i].rotation = result.orientationDegrees + result.rotationDegrees
            records[i].crop = crop
            records[i].previewRect = rect
            records[i].previewQuad = quad
            records[i].status = .matched
            records[i].isSelected = true
            records[i].note = markManual ? "Hand-paired · inliers \(result.inliers)"
                                         : "inliers \(result.inliers)"
            if markManual { records[i].isManual = true; records[i].matchType = .manualPair }
        }
    }

    // MARK: - Step 1: reference folder
    func setReferenceFolder(_ url: URL) {
        guard url.hasDirectoryPath else { return }
        referenceFolder = url
        let refs = scanReferences(in: url)
        referenceCount = refs.count
        referenceFiles = refs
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
        let newCtx = RunContext(total: 0)
        ctx = newCtx

        Task.detached(priority: .userInitiated) { [loader, bridge] in
            do {
                let variants = try bridge.fetchSelectedVariants(includeAll: includeAll)
                let refs = self.scanReferences(in: folder)   // nonisolated func
                await MainActor.run { self.referenceFiles = refs }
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
        if let c = u.crop {
            records[u.idx].orientation = c.orientationDegrees
            records[u.idx].fineRotation = c.rotationDegrees
        }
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
                    let written = try bridge.applyCrops(items)
                    // Compare what C1 reports back with what we intended to write.
                    let drift = Self.verifyDrift(items: items, written: written, records: checked)
                    await MainActor.run {
                        self.busy = false
                        let ids = Set(items.map { $0.variantID })
                        for i in self.records.indices where ids.contains(self.records[i].variantID) {
                            self.records[i].status = .applied
                        }
                        if drift.isEmpty {
                            self.bannerText = "Applied \(items.count) crops successfully (verified in Capture One)."
                        } else {
                            self.summaryText = "Applied \(items.count) crops, but Capture One changed \(drift.count) of them:\n"
                                + drift.joined(separator: "\n")
                        }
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

    /// Reports rows where Capture One stored something different from what we
    /// sent. Tolerance is 2 px; a quarter-turned crop that C1 clamps to the
    /// image bounds shows up here instead of passing silently.
    nonisolated static func verifyDrift(items: [(variantID: String, crop: CropGeometry, fullWidth: Int, fullHeight: Int)],
                                        written: [String: [Double]],
                                        records: [MatchRecord]) -> [String] {
        guard !written.isEmpty else { return [] }   // older C1 builds may not echo
        var out: [String] = []
        for it in items {
            guard let got = written[it.variantID] else { continue }
            let c = it.crop
            let name = records.first { $0.variantID == it.variantID }?.masterName ?? it.variantID
            let want = [Double(c.centerX), Double(c.centerY), Double(c.width), Double(c.height)]
            let deltas = zip(got[0...3], want).map { abs($0 - $1) }
            let rotDelta = abs(got[4] - c.rotationDegrees)
            let oriDelta = abs(got[5] - c.orientationDegrees)
            if deltas.contains(where: { $0 > 2 }) || rotDelta > 0.05 || oriDelta > 0.5 {
                out.append("\(name): wrote {\(want[0].rounded())} · {\(want[1].rounded())} · {\(want[2].rounded())} · {\(want[3].rounded())}, C1 kept {\(got[0].rounded())} · {\(got[1].rounded())} · {\(got[2].rounded())} · {\(got[3].rounded())} (rot \(String(format: "%.2f", got[4]))°, ori \(Int(got[5]))°)")
            }
        }
        return out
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
        var lines = ["capture_one_file,matched_reference,source,confidence,center_x,center_y,width,height,orientation,fine_rotation"]
        for r in records where r.isSelected {
            let c = r.crop
            lines.append([r.masterName, r.referenceName ?? "", r.matchType.rawValue,
                          String(format: "%.2f", r.confidence),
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
