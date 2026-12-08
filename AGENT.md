# Project Specification: CropJones (Native macOS App)

## 1. Objective
Build **CropJones**, a lightweight, self-contained, resilient native macOS application (**SwiftUI + OpenCV C++**) designed for non-technical studio/retouching users.

**Core Workflow:**
Users receive cropped, downscaled reference JPGs (without crop metadata) from a client or art director and need to apply those exact crops **non-destructively as metadata** to the corresponding master files (16-bit PSDs, TIFFs, PNGs, or RAW files) inside **Capture One**.

---

## 2. Architecture & Resilience Principles
* **Target OS:** macOS 13.0 (Ventura) or later — avoid bleeding-edge macOS 15/26-only APIs so the app remains stable and compatible across studio machines.
* **Tech Stack:**
  * **UI & App Logic:** Swift + SwiftUI (AppKit bridges only where needed for folder pickers or drag-and-drop).
  * **Image Loading:** Native Apple `ImageIO` (`CGImageSource`) to read full dimensions and generate downscaled 8-bit grayscale/RGB buffers in memory (supports 16-bit PSDs, TIFFs, and macOS-supported RAW formats without spawning temporary disk files). Include a fallback to `sips` only if `CGImageSource` fails on an exotic file.
  * **Computer Vision Engine:** **OpenCV (`opencv2.xcframework`)** integrated via a clean **Objective-C++ (`.mm`) wrapper** exposing a simple Swift-friendly API. Use **SIFT + BFMatcher + RANSAC Homography** (do NOT use Apple Vision, as it is unreliable on aggressive crops).
  * **Capture One Integration:** Native `NSAppleScript` / `osascript` batch execution.
* **Self-Contained:** Zero external runtime dependencies (no Python, no Homebrew, no external CLI tools required on the user's machine). Bundle `opencv2.xcframework` directly inside the `.app`.
* **Concurrency:** Run image decoding and SIFT matching asynchronously on background threads (`TaskGroup` / `OperationQueue` capped to CPU core count) so the UI never freezes.

---

## 3. User Interface (Simple & Non-Expert Friendly)
Design a clean, single-window macOS utility with clear visual states and zero jargon:

1. **Step 1 — Reference Folder Drop Zone:**
   * A clear drag-and-drop area + "Choose Reference JPG Folder..." button.
   * Shows the selected folder name and count of JPG/JPEG files found.
   * *Note:* There is **no** second folder picker. Master files are fetched directly from the user's active selection in Capture One.

2. **Step 2 — Fetch & Analyze Button:**
   * Primary button: **"Match with Capture One Selection"**.
   * Displays a clean progress bar with status text (e.g., *"Analyzing 4 of 12 files..."*) and a Cancel button.

3. **Step 3 — Review Table & Visual Inspector (Before Applying):**
   * Displays a simple table of results so the user can verify matches before touching Capture One:
     * **Checkbox** (checked by default for high-confidence matches, unchecked for low-confidence/unmatched).
     * **Capture One File** (filename).
     * **Matched Reference JPG** (filename, or *"No match found"*).
     * **Match Type** (badge: `Exact Name`, `ID Match`, or `Visual Match`).
     * **Confidence** (percentage/indicator based on RANSAC inlier ratio, color-coded green/yellow/red).
     * **Rotation Detected** (e.g., `0.0°` or `-1.4°`).
   * **Visual Crop Preview (Popover or Split Pane):** Clicking any row shows a side-by-side preview: the downscaled master image with the calculated crop rectangle (and rotation) overlaid in bright green/red next to the reference JPG, so the user can spot-check accuracy visually.

4. **Step 4 — Dry Run Mode & Apply Action:**
   * Include a prominent **"Dry Run (No Changes to Capture One)"** toggle right next to the primary action button.
   * **When Dry Run is ON:**
     * The primary button reads **"Run Dry Run (Simulate)"**.
     * Executing it **never** modifies `crop` or `rotation` in Capture One.
     * Instead, it validates that every checked variant exists in Capture One, checks crop bounds against full image dimensions, and generates a clear summary (with an optional button to **"Export Dry Run Report (CSV)"** listing filename, matched JPG, confidence, and calculated `{centerX, centerY, width, height, rotation}`).
   * **When Dry Run is OFF:**
     * The primary button reads **"Apply Crops to Capture One"** (shows count of checked items).
     * For large batches (e.g., > 25 images), show a brief confirmation alert before applying.
     * After completion, show a clear summary banner (e.g., *"Applied 9 crops successfully"*).

5. **Friendly Error Handling:**
   * Detect and display plain-English guidance if:
     * Capture One is not running.
     * No variants are selected in Capture One.
     * macOS Automation permission for Capture One was denied (include a button to open System Settings > Privacy & Security > Automation).
     * Editing PSDs is disabled in Capture One (remind user: *Capture One Settings > Image > Editing > Enable PSD*).

---

## 4. Heuristic File Matching (3-Level Cascade)
Reference JPGs and Capture One masters often have different prefixes, dates, or tags (e.g., `261203_Client_HD_9056_27.psd` vs. `261120_Client_2#2_9056_27.jpg`). Implement a 3-tier matching cascade:

1. **Level 1 — Exact Base Name:** Case-insensitive match of filename without extension.
2. **Level 2 — Numeric / Capture Token Match:** Extract significant numeric/alphanumeric capture tokens (e.g., regex `\d+_\d+` or trailing/shared 4+ digit sequences like `7376_06`, `IMG_4021`). Match if a unique shared token exists between a C1 master and a reference JPG.
3. **Level 3 — Visual Fallback (SIFT):** Only for C1 variants that failed Levels 1 & 2, compare their SIFT descriptors against remaining unmatched JPGs and pick the candidate with the highest valid RANSAC inlier count (above a strict minimum threshold, e.g., ≥ 15 inliers) to avoid false positives on similar studio shots.

---

## 5. Computer Vision Engine (Objective-C++ / OpenCV)
Implement an `OpenCVMatcher` class bridged to Swift:

1. **Downscaling for Speed:** Decode the master image via `CGImageSourceCreateThumbnailAtIndex` with `kCGImageSourceThumbnailMaxPixelSize` set to `1600` px (preserving aspect ratio). Record the exact full pixel dimensions (`fullWidth`, `fullHeight`) from `CGImageSourceCopyPropertiesAtIndex`.
2. **SIFT Alignment:**
   * Convert both reference JPG and downscaled master to 8-bit grayscale `cv::Mat`.
   * Run `cv::SIFT::create()` on both images.
   * Match descriptors with `cv::BFMatcher` (`knnMatch`, `k=2`) and Lowe's ratio test (`0.7`).
   * Require at least 10 good matches; compute `cv::findHomography(srcPts, dstPts, cv::RANSAC, 5.0, inliersMask)`.
3. **Corner Projection & Scaling:**
   * Project the 4 corners of the reference JPG (`(0,0)`, `(0,h)`, `(w,h)`, `(w,0)`) onto the downscaled master using `cv::perspectiveTransform`.
   * Scale projected coordinates back to the master's full resolution (`scaleX = fullWidth / smallWidth`, `scaleY = fullHeight / smallHeight`).
   * Clamp coordinates to `[0, fullWidth]` and `[0, fullHeight]`.
4. **Rotation Extraction:**
   * Extract the rotation angle in degrees from the homography matrix `M` (`atan2(M[1,0], M[0,0]) * 180 / PI`).
   * If `abs(angle) < 0.15`, treat as `0.0` to avoid unnecessary micro-rotations.
5. **Confidence Score:**
   * Calculate confidence from the number of RANSAC inliers and geometric sanity checks (e.g., projected quad must be convex, area > 1% of master, aspect ratio close to the reference JPG's aspect ratio).

---

## 6. Capture One Integration (CRITICAL Coordinate System)

### Verified Coordinate System (macOS Capture One)
Capture One's AppleScript `crop` property uses **integer pixels** `{centerX, centerY, width, height}` where:
* **Origin `(0, 0)` is the BOTTOM-LEFT corner of the image.**
* `X` increases from **left to right**.
* `Y` increases from **bottom to top**.

Given OpenCV's top-left pixel coordinates (`xMin, xMax, yMin, yMax`) scaled to full master dimensions (`fullW, fullH`):
```swift
let cropW = Int(round(xMax - xMin))
let cropH = Int(round(yMax - yMin))
let centerX = Int(round((xMin + xMax) / 2.0))
let centerY = Int(round(Double(fullH) - ((yMin + yMax) / 2.0)))
```

### Batch AppleScript Calls (Performance)
Avoid calling `osascript` in a loop per image. Use **only two batch calls**:

1. **Fetch Selected Variants:**
   Query `selected variants` of `current document` (fallback to `variants of current document` only if user explicitly toggles it, otherwise prompt user to select images). Return a structured delimiter-separated list containing:
   * Variant `id`
   * Parent image `name`
   * Parent image `path` (POSIX path)
   * Parent image `dimensions` (`width, height`)

2. **Apply Approved Crops (Skipped in Dry Run):**
   Generate a single AppleScript block that iterates over the approved list, locates each variant by `id` (or `name`), and sets:
   * `set crop of v to {centerX, centerY, cropW, cropH}`
   * `set rotation of v to angle` (only if `angle != 0.0`)

---

## 7. Deliverables & Project Structure
Provide a clean, buildable Xcode project (`CropJones.xcodeproj`) with:
* `App/CropJonesApp.swift` — App entry point.
* `UI/ContentView.swift`, `UI/MatchRowView.swift` & `UI/CropPreviewView.swift` — SwiftUI interface + visual overlay preview.
* `Services/CaptureOneBridge.swift` — Batch AppleScript communication & permission handling.
* `Services/FileMatcher.swift` — 3-level heuristic matching engine.
* `Services/ImageLoader.swift` — Native `CGImageSource` loader (16-bit PSD/RAW/TIFF/JPG).
* `Vision/OpenCVMatcher.h` & `Vision/OpenCVMatcher.mm` — Objective-C++ SIFT + Homography wrapper.
* `Info.plist` — Properly configured with `NSAppleEventsUsageDescription` explaining why Capture One automation is needed.
* `README.md` — Clear instructions on where to place `opencv2.xcframework` (or how to fetch it via SPM/script) and how to build & export the standalone `.app`.