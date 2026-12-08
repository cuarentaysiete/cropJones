import SwiftUI
import ImageIO
import CoreText

/// Side-by-side visual inspector. The crop rectangle is composited INTO the
/// master thumbnail bitmap once (native pixels), so the overlay can never
/// drift when the window is resized. Both panes get equal width.
struct CropPreviewView: View {
    @EnvironmentObject var model: AppModel
    @State private var masterImage: NSImage?
    @State private var refImage: NSImage?
    @State private var loadedFor: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Visual crop preview").font(.headline)
            if let rec = selectedRecord {
                HStack(alignment: .center, spacing: 12) {
                    pane(masterImage, loading: rec.crop != nil || masterImage != nil, label: nil)
                    pane(refImage, loading: rec.referenceURL != nil, label: nil)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Text("\(rec.masterName)  ←  \(rec.referenceName ?? "no match")   " +
                     "\(Int(rec.confidence * 100))%  |  rotation \(String(format: "%.1f°", rec.rotation))")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Spacer()
                Text("Select a row in the table to preview its crop.")
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: model.selectedRecordID) { await loadImages() }
    }

    private var selectedRecord: MatchRecord? {
        guard let id = model.selectedRecordID else { return nil }
        return model.records.first(where: { $0.id == id })
    }

    @ViewBuilder
    private func pane(_ img: NSImage?, loading: Bool, label: String?) -> some View {
        ZStack(alignment: .topLeading) {
            if let img {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("No reference").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay(alignment: .topLeading) {
            if let label {
                Text(label).font(.caption2.bold()).foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(Color.black.opacity(0.65), in: Capsule())
                    .padding(6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func loadImages() async {
        guard let rec = selectedRecord else { masterImage = nil; refImage = nil; return }
        loadedFor = rec.id
        let loader = model.loader
        let masterURL = URL(fileURLWithPath: rec.masterPath)
        let refURL = rec.referenceURL
        let rect = rec.previewRect
        let trustworthy = rec.confidence >= 0.7
        let m: NSImage? = await Task.detached(priority: .userInteractive) { () -> NSImage? in
            guard let d = try? loader.load(url: masterURL),
                  let cg = Self.makeCGImage(d) else { return nil }
            if let rect {
                if let baked = Self.bake(rect: rect, into: cg,
                                         fullWidth: d.fullWidth, fullHeight: d.fullHeight,
                                         degrees: rec.rotation,
                                         green: trustworthy) {
                    return NSImage(cgImage: baked, size: NSSize(width: cg.width, height: cg.height))
                }
            }
            return NSImage(cgImage: cg, size: NSSize(width: d.smallWidth, height: d.smallHeight))
        }.value
        masterImage = m
        let r: NSImage? = await Task.detached(priority: .userInteractive) { () -> NSImage? in
            guard let refURL,
                  let src = CGImageSourceCreateWithURL(refURL as CFURL, nil) else { return nil }
            let opts = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: 1000] as CFDictionary
            guard let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts) else { return nil }
            let img = Self.bakeBadge(into: thumb) ?? thumb
            return NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height))
        }.value
        refImage = r
    }

    /// Re-decode just enough pixels to draw the preview (thumbnail only).
    static func makeCGImage(_ decoded: DecodedImage) -> CGImage? {
        let data = Data(decoded.gray)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: decoded.smallWidth, height: decoded.smallHeight,
                       bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: decoded.smallWidth,
                       space: CGColorSpaceCreateDeviceGray(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Draw the crop quad rotated by `degrees` about the rect center, matching
    /// what C1 will do with the crop+rotation pair. Full-res top-left coords.
    static func bake(rect: CGRect, into cg: CGImage, fullWidth: Int, fullHeight: Int,
                     degrees: Double, green: Bool) -> CGImage? {
        let w = cg.width, h = cg.height
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let sx = CGFloat(w) / CGFloat(max(fullWidth, 1))
        let sy = CGFloat(h) / CGFloat(max(fullHeight, 1))
        let r = CGRect(x: rect.minX * sx,
                       y: CGFloat(h) - rect.maxY * sy,
                       width: rect.width * sx, height: rect.height * sy)
        let color = green ? NSColor.systemGreen : NSColor.systemRed
        let path = CGMutablePath()
        var quad: [CGPoint] = []
        if abs(degrees) >= 0.15 {
            let c = CGPoint(x: r.midX, y: r.midY)
            let a = -degrees * .pi / 180   // C1 rotates CCW; CG is bottom-left
            let cosA = cos(a), sinA = sin(a)
            quad = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                    CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)].map { pt in
                let dx = pt.x - c.x, dy = pt.y - c.y
                return CGPoint(x: c.x + dx * cosA - dy * sinA, y: c.y + dx * sinA + dy * cosA)
            }
            path.move(to: quad[0])
            for pt in quad.dropFirst() { path.addLine(to: pt) }
            path.closeSubpath()
        } else {
            path.addRect(r)
        }
        // RED mask = everything that will be CUT AWAY (whole bitmap minus quad).
        let maskPath = CGMutablePath()
        maskPath.addRect(CGRect(x: 0, y: 0, width: w, height: h))
        if abs(degrees) >= 0.15 {
            maskPath.addPath(path)
            ctx.setFillColor(NSColor.systemRed.withAlphaComponent(0.22).cgColor)
            ctx.addPath(maskPath)
            ctx.fillPath(using: .evenOdd)
        } else {
            ctx.setFillColor(NSColor.systemRed.withAlphaComponent(0.22).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
        // Re-draw untouched pixels inside the crop path, tint + border.
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.restoreGState()
        ctx.setFillColor(color.withAlphaComponent(0.10).cgColor)
        ctx.addPath(path); ctx.fillPath()
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(2)
        ctx.addPath(path); ctx.strokePath()
        return ctx.makeImage()
    }

    

    /// Draw the REFERENCE capsule INTO the bitmap so it stays glued to the
    /// image at every window size (a SwiftUI overlay floats in the pane).
    static func bakeBadge(into cg: CGImage) -> CGImage? {
        let w = cg.width, h = cg.height
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let fs = CGFloat(max(10, min(28, w / 22)))
        let font = NSFont.systemFont(ofSize: fs, weight: .bold)
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: "REFERENCE",
            attributes: [.font: font, .foregroundColor: NSColor.white]))
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let tw = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        let padx = fs * 0.55, pady = fs * 0.3
        let bw = tw + padx * 2, bh = ascent + descent + pady * 2
        let inset = max(6, fs * 0.4)
        // CG origin is bottom-left; badge sits at the TOP-left of the image.
        let rect = CGRect(x: inset, y: CGFloat(h) - inset - bh, width: bw, height: bh)
        let radius = bh / 2
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.65).cgColor)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.fillPath()
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: rect.minX + padx, y: rect.minY + pady + descent)
        CTLineDraw(line, ctx)
        return ctx.makeImage()
    }
}
