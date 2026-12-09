import Foundation

/// Bridges the Objective-C++ OpenCV wrapper into Swift-friendly values.
struct VisionEngine {
    let minGoodMatches: Int
    let minInliers: Int

    init(minGoodMatches: Int = 15, minInliers: Int = FileMatcher.minVisualInliers) {
        self.minGoodMatches = minGoodMatches
        self.minInliers = minInliers
    }

    func match(reference ref: DecodedImage, againstMaster master: DecodedImage) -> VisualMatchResult? {
        let matcher = OpenCVMatcher()
        let refData = Data(ref.gray)
        let masData = Data(master.gray)
        guard let out = matcher.matchReferenceGray(refData, width: ref.smallWidth, height: ref.smallHeight,
                                                   againstMasterGray: masData, width: master.smallWidth,
                                                   height: master.smallHeight,
                                                   masterFullWidth: master.fullWidth,
                                                   masterFullHeight: master.fullHeight,
                                                   minGoodMatches: minGoodMatches,
                                                   minInliers: minInliers) else { return nil }
        return VisualMatchResult(inliers: out.inliers, confidence: out.confidence,
                                 xMin: out.xMin, xMax: out.xMax, yMin: out.yMin, yMax: out.yMax,
                                 rotationDegrees: out.rotationDegrees,
                                 orientationDegrees: out.orientationDegrees,
                                 quadXY: out.quadXY.map { $0.doubleValue },
                                 quadConvex: out.quadConvex,
                                 areaFraction: out.areaFraction, aspectClose: out.aspectClose)
    }
}

/// 3-tier heuristic cascade: exact name -> capture token -> SIFT visual.
enum FileMatcher {
    static let minVisualInliers = 20

    // MARK: Level 1 — case-insensitive base name
    static func baseName(_ fileName: String) -> String {
        (fileName as NSString).deletingPathExtension.lowercased()
    }

    // MARK: Level 2 — numeric / capture tokens
    /// Significant tokens: `9056_27`, `img_4021`, or any run of 4+ digits.
    static func tokens(from fileName: String) -> Set<String> {
        let s = fileName.lowercased()
        var out = Set<String>()
        let pairRe = try? NSRegularExpression(pattern: "(?:[a-z]+)?\\d+_\\d+")
        pairRe?.matches(in: s, range: NSRange(s.startIndex..., in: s)).forEach {
            if let r = Range($0.range, in: s) { out.insert(String(s[r])) }
        }
        let longRe = try? NSRegularExpression(pattern: "\\d{4,}")
        longRe?.matches(in: s, range: NSRange(s.startIndex..., in: s)).forEach {
            if let r = Range($0.range, in: s) { out.insert(String(s[r])) }
        }
        return out
    }

    /// Master format quality: when several variants of the same shot exist
    /// (e.g. a JPEG proxy and the TIFF/RAW master), every one of them may pair
    /// with the SAME reference — pairing is no longer exclusive, so a JPEG that
    /// happens to be listed first cannot starve the TIFF out of its crop.
    static func masterQuality(_ fileName: String) -> Int {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "dng", "raw": return 3
        case "psd", "tif", "tiff": return 2
        default: return 1   // jpg/png/etc.
        }
    }

    /// Runs Levels 1, 1b & 2 over the records in place. Returns updated records;
    /// anything still `.none` needs the visual fallback.
    static func applyNameAndTokenCascade(records: [MatchRecord],
                                         references: [ReferenceFile]) -> [MatchRecord] {
        var recs = records
        let refBases = references.map { (base: baseName($0.name), ref: $0) }

        func assign(_ i: Int, _ ref: ReferenceFile, _ type: MatchType, _ conf: Double) {
            recs[i].referenceURL = ref.url
            recs[i].referenceName = ref.name
            recs[i].matchType = type
            recs[i].confidence = conf
            recs[i].isSelected = true
        }

        // Level 1: exact base name (non-exclusive: siblings can share the ref)
        for i in recs.indices {
            let key = baseName(recs[i].masterName)
            if let hit = refBases.first(where: { $0.base == key }) {
                assign(i, hit.ref, .exactName, 1.0)
            }
        }

        // Level 1b: prefix pairing. References often carry suffixes
        // (`SCAN_..._0088-crop_reference.JPG`, `img_8945_A.jpg`). Pick the
        // candidate whose base name is closest in length to the master's, so
        // `img_8945` prefers `img_8945.jpg` over `img_8945_A.jpg`.
        for i in recs.indices where recs[i].matchType == .none {
            let key = baseName(recs[i].masterName)
            let hits = refBases.filter { $0.base.hasPrefix(key) || key.hasPrefix($0.base) }
            if let best = hits.min(by: { abs($0.base.count - key.count) < abs($1.base.count - key.count) }) {
                assign(i, best.ref, .exactName, 0.95)
            }
        }

        // Level 2: shared capture token, resolved to the closest-named ref
        var refTokens: [String: Set<String>] = [:]   // token -> ref paths
        for ref in references {
            for t in tokens(from: ref.name) { refTokens[t, default: []].insert(ref.url.path) }
        }
        for i in recs.indices where recs[i].matchType == .none {
            let masterTok = tokens(from: recs[i].masterName)
            var candidates: Set<String> = []
            for t in masterTok {
                if let owners = refTokens[t], owners.count == 1, let path = owners.first {
                    candidates.insert(path)
                }
            }
            if candidates.count == 1, let path = candidates.first,
               let ref = references.first(where: { $0.url.path == path }) {
                assign(i, ref, .idMatch, 0.9)
            }
        }
        return recs
    }

    /// Level 3: SIFT visual fallback for one master against still-unclaimed refs
    /// that share at least one numeric token with the master name. Without a
    /// shared token the candidate is skipped entirely — this stops the app from
    /// analyzing every JPG in the folder against every variant and cross-pairing
    /// unrelated files. Picks the candidate with the highest valid inlier count.
    static func visualMatch(for record: MatchRecord,
                            masterDecoded: DecodedImage,
                            candidateRefs: [(ReferenceFile, DecodedImage)],
                            engine: VisionEngine) -> (ReferenceFile, VisualMatchResult)? {
        let masterTok = tokens(from: record.masterName)
        var best: (ReferenceFile, VisualMatchResult)?
        for (ref, refDecoded) in candidateRefs {
            guard !masterTok.isDisjoint(with: tokens(from: ref.name)) else { continue }
            guard let result = engine.match(reference: refDecoded, againstMaster: masterDecoded) else { continue }
            if best == nil || result.inliers > best!.1.inliers {
                best = (ref, result)
            }
        }
        return best
    }
}
