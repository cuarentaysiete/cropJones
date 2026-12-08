import Foundation
import ImageIO
import CoreGraphics

struct DecodedImage {
    let fullWidth: Int          // real master pixel size
    let fullHeight: Int
    let smallWidth: Int         // downscaled analysis buffer (<= 2000 px long side)
    let smallHeight: Int
    let gray: [UInt8]           // 8-bit grayscale, row-major, stride == smallWidth
}

enum ImageLoaderError: LocalizedError {
    case cannotOpen(URL)
    case noDimensions(URL)
    case decodeFailed(String)

    var errorDescription: String? {
        switch self {
        case .cannotOpen(let u): return "Could not open \(u.lastPathComponent). Try converting it or check the file."
        case .noDimensions(let u): return "Could not read pixel dimensions of \(u.lastPathComponent)."
        case .decodeFailed(let m): return m
        }
    }
}

/// Native ImageIO loader: reads full dimensions from properties and builds a
/// downscaled 8-bit grayscale buffer in memory (works on 16-bit PSD/TIFF/RAW).
final class ImageLoader: @unchecked Sendable {
    static let maxPixelSize = 2000

    func load(url: URL) throws -> DecodedImage {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw ImageLoaderError.cannotOpen(url)
        }
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let fw = props[kCGImagePropertyPixelWidth] as? Int,
              let fh = props[kCGImagePropertyPixelHeight] as? Int else {
            throw ImageLoaderError.noDimensions(url)
        }

        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,   // bake EXIF rotation
            kCGImageSourceThumbnailMaxPixelSize: Self.maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOptions as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw ImageLoaderError.decodeFailed("Could not decode pixels of \(url.lastPathComponent).")
        }

        if thumb.width >= fw && thumb.height >= fh {
            // No thumbnail produced; decode full image but keep our own scale rule below.
            return try grayBuffer(from: thumb, fullWidth: fw, fullHeight: fh)
        }
        return try grayBuffer(from: thumb, fullWidth: fw, fullHeight: fh)
    }

    /// Draw any CGImage into a device-gray context sized to the image, then
    /// resample down to <= maxPixelSize if needed.
    private func grayBuffer(from image: CGImage, fullWidth: Int, fullHeight: Int) throws -> DecodedImage {
        var w = image.width, h = image.height
        let longSide = max(w, h)
        if longSide > Self.maxPixelSize {
            let s = Double(Self.maxPixelSize) / Double(longSide)
            w = max(1, Int(round(Double(w) * s)))
            h = max(1, Int(round(Double(h) * s)))
        }
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            throw ImageLoaderError.decodeFailed("Memory layout error while decoding.")
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let base = ctx.data else {
            throw ImageLoaderError.decodeFailed("Could not build grayscale buffer.")
        }
        let buf = Data(bytes: base, count: w * h)
        return DecodedImage(fullWidth: fullWidth, fullHeight: fullHeight,
                            smallWidth: w, smallHeight: h, gray: [UInt8](buf))
    }

    /// Last-resort fallback for exotic files: convert with `sips` to JPEG, then reload.
    func loadWithSIPSFallback(url: URL) throws -> DecodedImage {
        do {
            return try load(url: url)
        } catch {
            let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("cropjones_\(UUID().uuidString).jpg")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
            p.arguments = ["-s", "format", "jpeg", "--resampleWidth",
                           "\(Self.maxPixelSize)", url.path, "--out", tmp.path]
            try p.run()
            p.waitUntilExit()
            defer { try? FileManager.default.removeItem(at: tmp) }
            guard p.terminationStatus == 0 else { throw error }
            return try load(url: tmp)
        }
    }
}
