import SwiftUI

/// B) Hand-decided crop editor.
///
/// The user draws or types a kept-area rectangle over the master thumbnail and
/// optionally sets a quarter turn + fine tilt. Everything is stored in the
/// master's UNROTATED full-res pixel space (`ManualCropDraft`), which is the
/// same space the matcher produces, so committing reuses the existing Capture
/// One conversion instead of duplicating coordinate math.
struct ManualCropEditor: View {
    @ObservedObject var model: AppModel
    let variantID: String

    @State private var draft: ManualCropDraft = ManualCropDraft(
        rect: CGRect(x: 0, y: 0, width: 100, height: 100), orientation: 0, fine: 0)
    @State private var masterImage: NSImage?
    @State private var refImage: NSImage?
    @State private var masterFullSize: CGSize = .zero
    /// Cached so dragging never recomputes layout maths from scratch.
    @State private var cachedDisplay: CGSize = CGSize(width: Self.boxW, height: Self.boxH)
    @State private var cachedScale: CGFloat = 1
    @State private var loading = true
    @State private var errorText: String?

    /// Fixed drawing box: the mapping between view points and master pixels is
    /// computed once from these constants, so resizing the window cannot make
    /// the overlay drift away from the picture (the bug that killed the old
    /// GeometryReader-based preview).
    private static let boxW: CGFloat = 360
    private static let boxH: CGFloat = 270

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            HStack(alignment: .top, spacing: 14) {
                canvas
                controls
            }
            footer
        }
        .padding(16)
        .frame(width: 760)
        .task { await prepare() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Set crop manually").font(.headline)
            if let rec = record {
                Text("\(rec.masterName) — \(rec.fullWidth)×\(rec.fullHeight) px canvas")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("Drag the green box, or its corners, to mark the area to keep. Values are unrotated master pixels; the quarter turn / tilt only relocate the centre, so the kept size stays exactly what you draw.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var record: MatchRecord? {
        model.records.first { $0.variantID == variantID }
    }

    // MARK: - Drawing surface

    /// Fit the master into the fixed box, keeping aspect ratio. Recomputed only
    /// when the picture loads, so a drag cannot re-enter this code.
    private var displaySize: CGSize { cachedDisplay }

    /// master pixels -> view points
    private var scale: CGFloat { cachedScale }

    private func refreshLayout() {
        guard masterFullSize.width > 1, masterFullSize.height > 1 else {
            cachedDisplay = CGSize(width: Self.boxW, height: Self.boxH)
            cachedScale = 1
            return
        }
        let k = min(Self.boxW / masterFullSize.width, Self.boxH / masterFullSize.height)
        cachedDisplay = CGSize(width: (masterFullSize.width * k).rounded(),
                               height: (masterFullSize.height * k).rounded())
        cachedScale = cachedDisplay.width / masterFullSize.width
    }

    private func toView(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX * scale, y: r.minY * scale, width: r.width * scale, height: r.height * scale)
    }

    private func toMaster(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x / scale, y: p.y / scale)
    }

    private func toMaster(_ s: CGSize) -> CGSize {
        CGSize(width: s.width / scale, height: s.height / scale)
    }

    private var canvas: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topLeading) {
                Color(nsColor: .black).opacity(0.25)
                if let img = masterImage {
                    Image(nsImage: img).resizable().interpolation(.medium)
                }
                // Cut-away tint OUTSIDE the kept rect: one path with two
                // subpaths filled with the even-odd rule punches the hole.
                cutaway
                keptBorder
                handles
            }
            .frame(width: displaySize.width, height: displaySize.height)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
            .help("Green box = kept area")

            if let rec = record, rec.referenceName != nil {
                HStack(spacing: 6) {
                    Text("reference:").font(.caption2).foregroundStyle(.secondary)
                    if let r = refImage {
                        Image(nsImage: r).resizable().scaledToFit().frame(maxHeight: 54)
                    }
                    Text(rec.referenceName ?? "").font(.caption2).lineLimit(1)
                }
            }
            if let errorText {
                Text(errorText).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .frame(width: Self.boxW + 8, alignment: .leading)
    }

    private var keptRectView: Path {
        Path { p in p.addRect(toView(draft.rect)) }
    }

    /// Shade everything outside the kept rect with four strips. (An even-odd
    /// `Path.fill(_:fillRule:)` is not available on the deployment target.)
    private var cutaway: some View {
        let v = toView(draft.rect)
        let red = Color.red.opacity(0.28)
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(red)
                .frame(width: displaySize.width, height: max(v.minY, 0))
                .offset(y: 0)
            Rectangle().fill(red)
                .frame(width: displaySize.width, height: max(displaySize.height - v.maxY, 0))
                .offset(y: v.maxY)
            Rectangle().fill(red)
                .frame(width: max(v.minX, 0), height: max(v.height, 0))
                .offset(x: 0, y: v.minY)
            Rectangle().fill(red)
                .frame(width: max(displaySize.width - v.maxX, 0), height: max(v.height, 0))
                .offset(x: v.maxX, y: v.minY)
        }
        .allowsHitTesting(false)
    }

    private var keptBorder: some View {
        keptRectView.stroke(Color.green.opacity(0.9), lineWidth: 2).allowsHitTesting(false)
    }

    /// Four corner handles plus a draggable body. Each gesture works in view
    /// points and converts to master pixels, clamped to the canvas.
    private var handles: some View {
        let v = toView(draft.rect)
        return ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(Color.white.opacity(0.001))   // hit-testable body
                .frame(width: max(v.width - 24, 12), height: max(v.height - 24, 12))
                .offset(x: v.minX + 12, y: v.minY + 12)
                .gesture(DragGesture(coordinateSpace: .local)
                    .onChanged { g in moveBody(by: g.translation) }
                    .onEnded { _ in commitBody() })
            corner(at: CGPoint(x: v.minX, y: v.minY), .minXminY)
            corner(at: CGPoint(x: v.maxX, y: v.minY), .maxXminY)
            corner(at: CGPoint(x: v.maxX, y: v.maxY), .maxXmaxY)
            corner(at: CGPoint(x: v.minX, y: v.maxY), .minXmaxY)
        }
    }

    enum Corner { case minXminY, maxXminY, maxXmaxY, minXmaxY }

    @ViewBuilder
    private func corner(at point: CGPoint, _ which: Corner) -> some View {
        Circle().fill(Color.green).frame(width: 12, height: 12)
            .overlay(Circle().stroke(Color.white.opacity(0.8), lineWidth: 1))
            .offset(x: point.x - 6, y: point.y - 6)
            .gesture(DragGesture(coordinateSpace: .local)
                .onChanged { g in resize(which, to: CGPoint(x: point.x + g.translation.width,
                                                            y: point.y + g.translation.height)) }
                .onEnded { _ in normalize() })
    }

    @State private var dragStart: CGRect?

    private func moveBody(by translation: CGSize) {
        if dragStart == nil { dragStart = draft.rect }
        guard let s = dragStart else { return }
        let t = toMaster(translation)
        var r = s.offsetBy(dx: t.width, dy: t.height)
        r = CGRect(x: min(max(r.minX, 0), masterFullSize.width - s.width),
                   y: min(max(r.minY, 0), masterFullSize.height - s.height),
                   width: s.width, height: s.height)
        draft.rect = r
    }

    private func commitBody() { dragStart = nil }

    private func resize(_ which: Corner, to p: CGPoint) {
        let m = toMaster(p)
        let lim = CGPoint(x: min(max(m.x, 0), masterFullSize.width),
                          y: min(max(m.y, 0), masterFullSize.height))
        var r = draft.rect
        switch which {
        case .minXminY: r = CGRect(x: lim.x, y: lim.y, width: max(r.maxX - lim.x, 20), height: max(r.maxY - lim.y, 20))
        case .maxXminY: r = CGRect(x: r.minX, y: lim.y, width: max(lim.x - r.minX, 20), height: max(r.maxY - lim.y, 20))
        case .maxXmaxY: r = CGRect(x: r.minX, y: r.minY, width: max(lim.x - r.minX, 20), height: max(lim.y - r.minY, 20))
        case .minXmaxY: r = CGRect(x: lim.x, y: r.minY, width: max(r.maxX - lim.x, 20), height: max(lim.y - r.minY, 20))
        }
        draft.rect = r
    }

    private func normalize() { dragStart = nil }


    // MARK: - Numeric controls

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Group {
                field("Left", value: $draft.rect.origin.x, px: true)
                field("Top", value: $draft.rect.origin.y, px: true)
                field("Width", value: $draft.rect.size.width, px: true)
                field("Height", value: $draft.rect.size.height, px: true)
            }
            Divider()
            Picker("Quarter turn", selection: $draft.orientation) {
                Text("0°").tag(0.0)
                Text("90° CW").tag(90.0)
                Text("180°").tag(180.0)
                Text("270° CW").tag(270.0)
            }.pickerStyle(.radioGroup).horizontalRadioGroupLayout()
            VStack(alignment: .leading, spacing: 2) {
                Text("Fine tilt: \(String(format: "%.1f°", draft.fine))").font(.caption)
                Slider(value: $draft.fine, in: -45...45, step: 0.1)
                    .frame(width: 200)
                Text("Capture One only accepts ±45° here; anything larger belongs in the quarter turn.").font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            resultReadout
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func field(_ label: String, value: Binding<CGFloat>, px: Bool) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.caption).frame(width: 46, alignment: .leading)
            TextField("", value: Binding<Double>(
                get: { Double(value.wrappedValue.rounded()) },
                set: { value.wrappedValue = CGFloat($0) }),
                format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: 96)
                .onSubmit { clampRect() }
            if px { Text("px").font(.caption2).foregroundStyle(.secondary) }
        }
    }

    /// What will actually be written to Capture One, recomputed live.
    private var resultReadout: some View {
        let g = draft.geometry(fullW: Int(masterFullSize.width), fullH: Int(masterFullSize.height))
        return VStack(alignment: .leading, spacing: 3) {
            Text("Will write to Capture One").font(.caption.bold())
            Text("crop { cx \(g.centerX), cy \(g.centerY), w \(g.width), h \(g.height) } · orientation \(Int(g.orientationDegrees)) · rotation \(String(format: "%.2f", g.rotationDegrees))")
                .font(.system(.caption2, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if g.width < 1 || g.height < 1 {
                Text("Rectangle is empty.").font(.caption2).foregroundStyle(.red)
            }
        }
    }

    private var footer: some View {
        HStack {
            Button("Cancel") { model.editingVariantID = nil }
                .keyboardShortcut(.cancelAction)
            Spacer()
            Button("Fill whole canvas") {
                draft.rect = CGRect(x: 0, y: 0, width: masterFullSize.width, height: masterFullSize.height)
            }
            Button(draftButtonTitle) {
                model.commitManualCrop(variantID: variantID, draft: draft)
            }
            .buttonStyle(.borderedProminent).tint(.accentColor)
            .keyboardShortcut(.defaultAction)
            .disabled(masterFullSize.width < 2 || draft.rect.width < 2 || draft.rect.height < 2)
        }
    }

    private var draftButtonTitle: String {
        record?.isManual == true ? "Update crop" : "Use this crop"
    }

    // MARK: - Loading / defaults

    /// Cheap integer-factor downscale with a single CGContext draw.
    static func shrink(_ cg: CGImage, maxSide: CGFloat) -> CGImage {
        let side = max(1, min(cg.width, cg.height, Int(maxSide)))
        let k = CGFloat(side) / CGFloat(max(cg.width, cg.height))
        if k >= 1 { return cg }
        let w = max(1, Int(CGFloat(cg.width) * k)), h = max(1, Int(CGFloat(cg.height) * k))
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return cg }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? cg
    }

    private func clampRect() {
        guard masterFullSize.width > 1 else { return }
        var r = draft.rect
        r.origin.x = min(max(r.minX, 0), masterFullSize.width - 2)
        r.origin.y = min(max(r.minY, 0), masterFullSize.height - 2)
        r.size.width = min(max(r.width, 2), masterFullSize.width - r.minX)
        r.size.height = min(max(r.height, 2), masterFullSize.height - r.minY)
        draft.rect = r
    }

    @MainActor
    private func prepare() async {
        guard loading else { return }
        defer { loading = false }
        guard let rec = model.records.first(where: { $0.variantID == variantID }) else {
            errorText = "This row disappeared from the table."
            return
        }
        masterFullSize = CGSize(width: rec.fullWidth, height: rec.fullHeight)
        refreshLayout()

        // Start from whatever the matcher found (or the whole canvas if nothing).
        if let q = rec.previewQuad, q.count == 8 {
            let xs = [q[0], q[2], q[4], q[6]], ys = [q[1], q[3], q[5], q[7]]
            let r = CGRect(x: xs.min() ?? 0, y: ys.min() ?? 0,
                           width: (xs.max() ?? 0) - (xs.min() ?? 0),
                           height: (ys.max() ?? 0) - (ys.min() ?? 0))
            draft.rect = r.intersection(CGRect(origin: .zero, size: masterFullSize)) ?? r
        } else if let pr = rec.previewRect {
            draft.rect = pr.intersection(CGRect(origin: .zero, size: masterFullSize)) ?? pr
        } else {
            draft.rect = CGRect(x: 0, y: 0, width: masterFullSize.width, height: masterFullSize.height)
        }
        draft.orientation = (rec.orientation / 90.0).rounded() * 90
        draft.fine = rec.fineRotation

        let path = rec.masterPath
        let refURL = rec.referenceURL
        let loader = model.loader
        let m: NSImage? = await Task.detached(priority: .userInteractive) { () -> NSImage? in
            guard let d = try? loader.loadWithSIPSFallback(url: URL(fileURLWithPath: path)),
                  let cg = CropPreviewView.makeCGImage(d) else { return nil }
            // Drawing a 2000 px bitmap with .high interpolation inside a 360 pt
            // box re-samples ~2.6 M pixels on EVERY drag frame — that is the
            // choppy cursor. Bake it down to 2x the box once instead.
            let small = ManualCropEditor.shrink(cg, maxSide: Self.boxH * 2)
            return NSImage(cgImage: small, size: NSSize(width: small.width / 2, height: small.height / 2))
        }.value
        masterImage = m
        refreshLayout()
        if m == nil { errorText = "Could not decode \(path as NSString).lastPathComponent for display; you can still type values." }

        if let ru = refURL {
            let rp = ru.path
            let r: NSImage? = await Task.detached(priority: .userInteractive) { () -> NSImage? in
                guard let d = try? loader.load(url: URL(fileURLWithPath: rp)),
                      let cg = CropPreviewView.makeCGImage(d) else { return nil }
                let small = ManualCropEditor.shrink(cg, maxSide: 240)
                return NSImage(cgImage: small, size: NSSize(width: small.width / 2, height: small.height / 2))
            }.value
            refImage = r
        }
    }
}
