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

    /// Runs Levels 1 & 2 over the records in place. Returns updated records;
    /// anything still `.none` needs the visual fallback.
    static func applyNameAndTokenCascade(records: [MatchRecord],
                                         references: [ReferenceFile]) -> [MatchRecord] {
        var recs = records
        var remainingRefs = Set(references.map { $0.url.path })
        let refByName = Dictionary(uniqueKeysWithValues: references.map { ($0.name.lowercased(), $0) })

        // Level 1: exact base name
        for i in recs.indices {
            let key = baseName(recs[i].masterName)
            if let ref = refByName.first(where: { baseName($0.key) == key })?.value,
               remainingRefs.contains(ref.url.path) {
                recs[i].referenceURL = ref.url
                recs[i].referenceName = ref.name
                recs[i].matchType = .exactName
                recs[i].confidence = 1.0
                recs[i].isSelected = true
                remainingRefs.remove(ref.url.path)
            }
        }

        // Level 2: unique shared capture token
        var refTokens: [String: Set<String>] = [:]   // token -> ref paths
        for ref in references where remainingRefs.contains(ref.url.path) {
            for t in tokens(from: ref.name) { refTokens[t, default: []].insert(ref.url.path) }
        }
        for i in recs.indices where recs[i].matchType == .none {
            let masterTok = tokens(from: recs[i].masterName)
            var candidates: [String] = []
            for t in masterTok {
                // token must be unique on the reference side
                if let owners = refTokens[t], owners.count == 1, let path = owners.first {
                    candidates.append(path)
                }
            }
            let unique = Set(candidates)
            if unique.count == 1, let path = unique.first,
               let ref = references.first(where: { $0.url.path == path }),
               remainingRefs.contains(path) {
                recs[i].referenceURL = ref.url
                recs[i].referenceName = ref.name
                recs[i].matchType = .idMatch
                recs[i].confidence = 0.9
                recs[i].isSelected = true
                remainingRefs.remove(path)
            }
        }
        return recs
    }

    /// Level 3: SIFT visual fallback for one master against all still-unclaimed refs.
    /// Picks the candidate with the highest valid RANSAC inlier count.
    static func visualMatch(for record: MatchRecord,
                            masterDecoded: DecodedImage,
                            candidateRefs: [(ReferenceFile, DecodedImage)],
                            engine: VisionEngine) -> (ReferenceFile, VisualMatchResult)? {
        var best: (ReferenceFile, VisualMatchResult)?
        for (ref, refDecoded) in candidateRefs {
            guard let result = engine.match(reference: refDecoded, againstMaster: masterDecoded) else { continue }
            if best == nil || result.inliers > best!.1.inliers {
                best = (ref, result)
            }
        }
        return best
    }
}
