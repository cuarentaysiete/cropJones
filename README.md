<p align="center">
  <img src="screenshots/screenshot_app.png" alt="Release build artifact" width="520">
</p>

<p align="center">
  <a href="https://github.com/cuarentaysiete/cropJones/releases/tag/v1.0.10"><img src="https://img.shields.io/badge/release-v1.0.10-blue?logo=github" alt="release"></a>
  <img src="https://img.shields.io/badge/platform-macOS%2013%2B%20(universal%20arm64%20%2BX86_64)-lightgrey?logo=apple" alt="platform">
  <img src="https://img.shields.io/badge/Swift-5-orange?logo=swift" alt="swift">
  <img src="https://img.shields.io/badge/C%2B%2B%20/%20OpenCV-5.0-blueviolet?logo=cplusplus" alt="opencv">
  <img src="https://img.shields.io/badge/Capture%20One-tested%20on%2016.9-informational?logo=data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciLz4=" alt="capture one">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="license"></a>
</p>

# CropJones

Native macOS app (SwiftUI + OpenCV C++) that transfers **crop metadata** from
downscaled reference JPGs onto the master files (PSD / TIFF / PNG / RAW) of the
variants currently selected in **Capture One**. Built for retouching studio
workflows where the retoucher receives cropped JPGs and the master files must carry the
exact same crop non-destructively.

- Zero runtime dependencies: no Python, no Homebrew. OpenCV is linked as a
  **static xcframework inside the .app** (19 MB universal binary).
- **No Apple Vision** — it fails on aggressive crops. Matching is
  **SIFT + BFMatcher + RANSAC**, tuned for soft studio gradients.
- Exactly **two batch AppleScript calls** to Capture One (fetch selection /
  apply crops) — never one call per variant.
- Non-destructive: only writes C1 crop rectangle + rotation metadata.
- macOS 13+ · AppleScript-tested against Capture One 16.9.

<p align="center">
  <em>Editorial batch — six scanned TIFF masters paired with their crop
  references, all at 100% confidence. The preview bakes the projected crop
  into the master thumbnail: green = kept, red = cut away, plus the
  reference itself for side-by-side checking.</em><br>
  <img src="screenshots/example1.png" alt="Example match 1" width="100%"><br>
  <em>A portrait crop transferred onto a landscape scan.</em><br>
  <img src="screenshots/example2.png" alt="Example match 2" width="100%"><br>
  <em>A tilted reference (−5.1°): the preview draws the projected quad
  polygon instead of an axis-aligned box, so you see exactly which pixels
  survive.</em><br>
  <img src="screenshots/example3.png" alt="Example match 3" width="100%"><br>
  <em>RAW masters (Canon CR2) with the three matching tiers visible in one
  run — Exact Name, ID Match and Visual Match — including a quarter-turned
  variant (285.1°).</em><br>
  <img src="screenshots/example4.png" alt="RAW masters, mixed match tiers" width="100%"><br>
  <em>Crops applied in Capture One — the same editorial session after
  Apply; crops and tilts land on every variant.</em><br>
  <img src="screenshots/C1_crops.png" alt="Crops applied in Capture One" width="100%"><br>
</p>

## Workflow (4 steps, one window)

1. **Reference folder** — drop the folder of cropped JPGs or press *Choose*.
2. **Match** — select the master variants in Capture One, press
   *Match with Capture One Selection*. A bounded `TaskGroup` runs the cascade
   per variant with live progress + Cancel:
   `exact name → unique capture token (9056_27, IMG_4021, any 4+ digit run) →
   SIFT visual match`.
3. **Review** — table badges show match type; confidence dot green ≥ 70 %,
   yellow ≥ 40 %, red below. Selecting a row shows the master thumbnail with
   the crop baked in: **green = kept, red = cut away**, next to the reference.
   The *Format* menu above the table selects or deselects every row of one
   master extension at a time (TIFF / JPG / DNG …), which matters when the
   same shot exists in several formats and you only want the crops written
   onto one of them.
4. **Dry Run / Apply** — Dry Run simulates everything and exports a CSV
   without touching Capture One. Apply asks confirmation above 25 variants.

## Requirements

- macOS 13+, Xcode 15+ to build.
- **Prebuilt binary**: [Releases → CropJones-1.0.10.zip](https://github.com/cuarentaysiete/cropJones/releases/tag/v1.0.10)
  (universal Release build; unzip, move to `/Applications`, allow the one-time
  Automation prompt).
- `Vendor/opencv2.xcframework` — **not committed** (155 MB). Fetch it:

  ```bash
  mkdir -p Vendor && cd Vendor
  # OpenCV 5.0.0, macos-arm64_x86_64 slice (static lib, includes SIFT/RANSAC)
  curl -L -o aruco.zip "https://github.com/pomidorus/aruco-master-opencv/releases/download/5.0.0-3/opencv-xcframework.zip"
  unzip aruco.zip && rm aruco.zip   # yields opencv2.xcframework
  ```

  If that asset moved, any macOS xcframework build of OpenCV ≥ 4.9 with SIFT
  works; the wrapper uses v5 module names (`features`, `calib`, `geometry`).

## Project structure

```
CropJones/
├── App/
│   ├── CropJonesApp.swift      @main, window config
│   └── AppModel.swift          @MainActor orchestrator; RunContext
│                               (thread-safe cancel/progress), RecordUpdate
│                               batching, concurrency = CPU cores
├── Models/Models.swift         MatchRecord, MasterVariant, CropGeometry,
│                               MatchMethod, MatchStatus
├── Services/
│   ├── ImageLoader.swift       ImageIO decode → gray ≤2000 px buffer,
│   │                           @unchecked Sendable
│   ├── FileMatcher.swift       name/token cascade, minVisualInliers = 20
│   └── CaptureOneBridge.swift  osascript runner, bundle-ID targeting,
│                               error mapping (-600/-1743/-1728/PSD), Sendable
├── Vision/
│   ├── OpenCVMatcher.h/.mm     SIFT + BFMatcher + RANSAC + similarity fit
│   └── CropGeometry            top-left px → C1 {centerX,centerY,w,h}
├── UI/
│   ├── ContentView.swift       4-step layout, drop zone, Table, alerts
│   ├── MatchRowView.swift      row badge/confidence/tick
│   └── CropPreviewView.swift   bitmap-composited overlays (see UI notes)
├── CropJones.icns              app icon (source: ./screenshots/icon.jpeg)
Info.plist                      custom (GENERATE_INFOPLIST_FILE = NO)
CropJones.xcodeproj             hand-written, PBXFileSystemSynchronizedRootGroup
cropJones.xcworkspace           open this
```

## Visual matching pipeline (`Vision/OpenCVMatcher.mm`)

1. Both images decoded by ImageIO to grayscale analysis buffers ≤ 2000 px
   long side (`ImageLoader.maxPixelSize`).
2. **SIFT** tuned for smooth studio tones — defaults found too few keypoints
   on gradient backgrounds:
   `cv::SIFT::create(/*nfeatures*/4000, /*octaveLayers*/5, /*contrast*/0.01,
   /*edgeThreshold*/20)`.
3. BFMatcher (L2, non-flann) + Lowe ratio **0.70**; need ≥ 15 good matches.
4. `findHomography` RANSAC, reprojection threshold scaled to buffer size:
   `max(2.0, 2.5·W/1000)` px; need ≥ 20 inliers.
5. **Spatial coverage guard**: inliers must span ≥ 2 quadrants of the
   reference frame (< 2 → match rejected; exactly 2 → confidence ×0.7).
   A one-sided point cluster extrapolates corners badly — this was the root
   cause of "almost right but slightly off" crops.
6. The 8-DOF homography is only used for inlier selection. The final model is
   a **similarity fit** (`estimateAffinePartial2D`, 4 DOF = rotation + uniform
   scale + translation, RANSAC thr `max(1.0, 1.5·W/1000)` px) over the inlier
   set — studio shots are near-similarity and low-DOF models extrapolate the
   JPG corners far more accurately. Falls back to the homography if the fit
   fails.
7. Rotation from the linear part averaging both columns:
   `atan2(M₁₀−M₀₁, M₀₀+M₁₁)`. **Capture One stores two separate values**:
   `orientation` (integer quarter-turns 0/90/180/270, clockwise — what
   *rotate left/right* buttons change) and `rotation` (fine tilt, hard-limited
   to ±45°). The fitted ref→master angle is the **negative** of C1's CW display
   angle, so we negate it, snap near quarter turns (4° tolerance), then split:
   `q = round(Θ/90)` → orientation, `f = Θ − q·90` (|f| ≤ 45 guaranteed) → rotation.
8. The four projected corners are **un-rotated about their centroid** by that
   angle, producing an axis-aligned rect in the master's *native* (unrotated)
   space, clamped to `[0,W]×[0,H]`, convexity-checked.

### Capture One coordinate conversion (`CropGeometry.captureOneCrop`)

C1 crop = integer `{centerX, centerY, width, height}`, origin **bottom-left**.
Top-left-space rect → C1: `centerY = fullH − (yMin+yMax)/2`. For ±90° the
rect swaps w↔h and the center reflects per rotation sign; ±180° inverts the
center before the bottom-left flip. This single function is the only place
coordinates are converted.

## Capture One integration (`Services/CaptureOneBridge.swift`)

Two batch scripts only, run through `/usr/bin/osascript`:

- **Fetch**: `(variants of current document whose selected is true)` → per
  variant `id | name | parent-image path | dimensions`, fields joined with
  `\u{1F}`, rows with explicit `\n` string concatenation.
- **Apply**: one script for all ticked variants. Per variant:
  `set adj to adjustments of v` → rotation 0 → full-image crop (reset) →
  our crop → our rotation. Reset order matters: rotation first so the
  full-frame reset operates on the unrotated canvas.

### AppleScript lessons learned (each cost a debugging round)

| Pitfall | Fix |
|---|---|
| Two C1 installs share `CFBundleName` | target by **bundle id** resolved from `NSWorkspace.runningApplications` (`tell application id "com.captureone.captureone16"`) |
| Every script needs the `tell application id …` wrapper | `applyCrops` once shipped without it → -2741 "Expected end of line but found class name" because `current document` ran against the default context |
| `selected variants of current document` raises -1728 | use `whose selected is true` filter |
| `list as text` joins rows with commas | explicit `txt & … & "\n"` concatenation in the repeat loop |
| `set rotation of adjustments of v to X` raises -2741 | two-step: `set adj to adjustments of v` / `set rotation of adj to X` |
| rotation lives on `adjustments`, not `variant` | confirmed via `sdef`; also `orientation`, `flip` there |
| `full path of parent image` invalid | property is `path` |
| -600 "Application isn't running" while C1 runs | automation permission denied → mapped to a clear UI error, checked against `captureOneIsRunning` |
| PSD masters | require *Enable PSD* under C1 Settings → Image → Editing; error surfaced as `psdEditingDisabled` |

## UI implementation notes

- Overlays are **baked into the bitmap** (`CGContext` composite), never
  SwiftUI overlays: a GeometryReader-positioned quad drifted on window
  resize. One NSImage = image + annotation can't desync.
- The red "cut away" mask fills the whole master, then untouched pixels are
  re-drawn clipped to the crop rect, then green tint + border.
- The REFERENCE capsule is drawn into the reference bitmap with CoreText
  (font size proportional to image); a floating label would detach on resize.
- Reference JPEGs decode as color thumbnails ≤ 1000 px (loading full-size
  masters/JPEGs into memory was wasteful).
- Rows are `Button(.plain)` wrappers so selection works reliably.
- All error/banner text uses `.textSelection(.enabled)` so users can copy
  exact messages.

## Build & Release

```bash
xcodebuild -project CropJones.xcodeproj -scheme CropJones \
  -configuration Release -destination "platform=macOS" build
```

- Signing is **ad-hoc** (`CODE_SIGN_IDENTITY = "-"`, no developer identity).
  macOS re-prompts the Automation permission whenever the binary changes —
  install once to `/Applications`, allow C1 control, keep using that copy.
- `OTHER_LDFLAGS` carries an explicit `-framework opencv2`; automatic
  linking does not resolve the static xcframework slice.
- OpenCV 5 note: the umbrella `opencv2/opencv.hpp` does **not** pull
  `geometry.hpp` / `features.hpp` — the wrapper includes them explicitly.

## Troubleshooting

- **"Application isn't running" but C1 is open** → Automation prompt was
  denied: System Settings → Privacy & Security → Automation → allow.
- **A row fails visually** → honest failure (too few inliers / < 2 quadrants).
  Try selecting the variant again with more of the JPG visible, or rely on
  filename tokens.
- **Crop looks offset in C1 vs preview** → check the master's *orientation*
  metadata path; report the row name + confidence and inspect the quad.

## Changelog — v1.0 (2026-12-08)

- Initial public release: full SwiftUI app + Objective-C++ OpenCV wrapper,
  hand-written project, app icon, prebuilt universal binary in Releases.
- Matching: SIFT tuned for studio gradients (octaveLayers 5, contrast 0.01),
  Lowe ratio 0.70, size-scaled RANSAC thresholds, quadrant-coverage guard
  (≥ 2 quadrants of the reference frame), final **similarity fit**
  (estimateAffinePartial2D) instead of raw homography for corner projection.
- Capture One bridge: bundle-ID targeting, two batch scripts only, rotation
  written through `adjustments` (two-step syntax), reset-before-write order.
- UI: crop overlays and REFERENCE badge composited into bitmaps (no drift on
  window resize), red mask marks the cut-away area, large accent buttons,
  selectable error text.
- v1.0.1: rotations > 45° folded into C1's allowed range; preview shows the
  rotated quad; spinner + "Capture One must be open" notice added.
- v1.0.2: **rotation direction fixed** — C1's `orientation` (quarter turns) and
  `rotation` (±45 fine tilt) are now written separately with the correct
  CW-positive sign; preview draws the projected quad polygon on the native
  master instead of an axis-aligned rect.
- v1.0.3: **crop displacement eliminated for RAW masters**. Root cause found by
  pixel-comparing CropJones exports against the hand-cropped reference JPGs:
  OpenCV projected corners into the *decoded* pixel frame (e.g. ImageIO's
  6264×4180 for a Canon CR2) while Capture One interprets crop coordinates in
  its own *canvas* frame after lens trim / black-border removal (6101×4067).
  The ~2.2 % scale mismatch produced a systematic center shift that grew with
  distance from the origin — exactly the "slight displacement" seen on RAWs
  (PSD/TIFF masters were unaffected because their frames coincide). Now every
  projected quad is proportionally remapped from the decoded frame into C1's
  canvas frame (`dimensions of parent image`) before conversion, and all apply
  / bounds-check math uses those C1 dimensions. Verified against the
  `colorchecker_chart_test_v3` set: residual offsets drop from 2–7 % of the
  crop size to sub-pixel.
- v1.0.4: **final displacement fix — translation, not scaling**. Re-measuring
  the v1.0.3 exports against the hand-cropped refs showed the center was now
  exact but every crop ~2 % too small: the decoded RAW frame (6240×4160) and
  C1's canvas share the *same pixel density* — the canvas is simply the decoded
  frame trimmed by symmetric black/lens margins (e.g. −139×−93 px total).
  The remap therefore translates native geometry by half the margin difference
  ((canvasW−decodedW)/2, (canvasH−decodedH)/2) instead of scaling it. PSD/TIFF
  masters are unaffected (zero shift).
- v1.0.5: **rotated masters fixed — un-rotate the canvas before mapping**.
  Capture One reports `dimensions of parent image` in the *rotated display*
  space: a fine tilt expands the canvas to the rotated image's bounding box
  and a quarter turn swaps width/height. Apply resets rotation to 0 first,
  so crops must live in the *unrotated* frame. The fetch script now also
  reads `rotation` and `orientation` from `adjustments`; CropJones inverts
  the bbox expansion (`uW = (W·cos f − H·sin f)/cos²f−sin²f`, axis swap for
  ±90) to recover the true canvas — e.g. img_8946's tilted 6536×4756 maps
  back to exactly 6101×4068, and the predicted crop (cx 2073, w 3264,
  h 2176) matches the hand-made Capture One values within 1 px.
- v1.0.6: **rotated-crop transfer fixed — write the crop LAST, in the final
  canvas frame**. Pixel-comparing fresh exports against the hand-cropped
  refs showed two bugs: (a) on quarter-turned masters (img_8945, orientation
  270) CropJones computed crop coordinates for the rotated display canvas but
  wrote them while the canvas was still unrotated — C1 silently clamped the
  out-of-bounds center and the variant kept its old crop; (b) on tilted
  masters (img_8946) relying on C1 to relocate a pre-written crop left a
  ~2–3 % center drift. C1 actually interprets `crop` in the CURRENT
  post-rotation canvas (the manual portrait crop h=4497 > unrotated 4067
  proves it). Apply now resets rotation/orientation → full-image crop →
  sets orientation + fine tilt → writes the crop last, with coordinates in
  the tilt-expanded final canvas W_F = uW·|cos f| + uH·|sin f| (verified:
  6101×4067 @ q270+f15.125 → 5518×6951, exactly what C1 reports). Live
  AppleScript round-trip on img_8945 stores {2147,4953,1809,1206} with no
  error; the new img_8946 prediction lands on the ideal center derived from
  export pixel-offsets.
- v1.0.7: **small tilts (1–4°) are no longer erased**. The editorial_test_v2
  scan batch exposed the root cause: the quarter-turn snap in the matcher
  tested `|θ − q·90| < 4°` for *every* q — including q = 0 — so any genuine
  tilt under 4° was snapped to exactly 0°, the crop quad was never un-tilted,
  and its bounding box came out inflated (e.g. a −2.34° reference produced
  a 1707×1357 untilted crop instead of the true 1660×1291). The snap now
  fires only near real quarter turns (q ≠ 0). Full-resolution ground-truth
  verification of all six editorial cases confirms the matcher itself was
  always correct (uniform scale 1.333, stable angles +5.06°/−2.34°, crops
  inside master bounds); the CLI harness running the exact app pipeline now
  reproduces those values within ±1 px on every case. Apply also gained
  per-variant `try / on error` blocks so one rejected write can no longer
  abort the whole batch — failures are collected and reported per variant.
  Live Apply test on SCAN_DAY03_EDITORIAL_0304 (tilt 2.34°): C1 accepts
  rotation + final-canvas crop {1041,722,1651,1284}, exit 0, no errors.

- v1.0.8: **three production bugs fixed**. (1) The Apply script emitted
  `-2741 syntax error` because per-variant `try / on error errText number errNum`
  blocks confuse Capture One's dictionary parser; the handler is gone and each
  variant now writes plainly inside a single `tell current document`. Bounds
  safety comes from clamping in `CropGeometry.captureOneCrop`, not from
  AppleScript error catching. (2) Matching no longer analyzes every reference
  JPG against every variant: a new prefix tier pairs masters with suffixed
  refs (`SCAN_..._0088` ↔ `SCAN_..._0088-crop_reference.JPG`, `img_8945` ↔
  `img_8945_A.jpg`) deterministically, and the SIFT visual fallback only
  considers refs sharing a numeric token with the master name, so unrelated
  files in the folder cannot cross-pair. (3) Dry Run falsely reported
  "crop exceeds image bounds" for off-center crops (0088, 0219): the check
  used `w/2 + max(cx, W−cx) > W`, which fails whenever the crop touches an
  edge asymmetrically even when fully inside. Replaced with a plain edge test
  (`cx ± w/2` and `cy ± h/2` within the final canvas).

- v1.0.9: **multi-format masters are all recognized**. The name cascade used to
  *consume* each reference, so when an image existed as both a JPEG and a
  TIFF/RAW variant, whichever record was listed first claimed the ref and the
  other one never got analyzed (TIFF silently left unmatched). Pairing is now
  non-exclusive — every variant independently pairs with its reference by exact
  base name, closest prefix (`img_8945` prefers `img_8945.jpg` over
  `img_8945_A.jpg`), or unique numeric token, so all formats receive their
  crop. A new optional checkbox, "Only match the highest-quality version",
  additionally skips plain JPEG/PNG records when a RAW/TIFF/PSD sibling of the
  same shot is present.

- v1.0.10: **bulk selection by file format**. The "highest-quality only" toggle
  is gone; Step 3 now has a *Format* menu listing every master extension found
  in the results with its row count — "Select all TIFF (12)", "Deselect all
  JPG (4)", plus Select/Deselect all. Lets you apply crops to one format at a
  time when the same shots exist as JPEG, TIFF and RAW variants.
