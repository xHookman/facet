// SPDX-License-Identifier: GPL-3.0-only
//
//  ThemeIconRenderer.swift
//  Prepares a theme icon as a square PNG for a Home Screen tile:
//  aspect-fit (or fill), centred, transparent background, sRGB, exact pixel size.
//
//  • ImageIO + CoreGraphics only (no UIKit): safe on any thread, testable on macOS.
//  • Large sources are downsampled while decoding (no full-size bitmap in memory).
//  • EXIF orientation is applied.
//  • Corrupt / truncated / empty / absurd images throw a typed error;
//    `render(candidates:)` falls back to the next variant.
//

import Foundation
import ImageIO
import CoreGraphics

public enum ThemeIconRenderer {

    public enum Mode: Equatable {
        /// Whole image visible, transparent margins if not square (v1 behaviour).
        case fit
        /// Square fully covered, overflow cropped (centred).
        case fill
    }

    public enum RenderError: Error, Equatable {
        case unreadable                 // not an image, truncated, or no frame
        case tooSmall(width: Int, height: Int)
        case tooLarge(width: Int, height: Int)
        case fullyTransparent
        case drawingFailed
        case encodingFailed
        case noCandidates
    }

    public struct Options: Equatable {
        /// Output side in PIXELS (180 = 60 pt @3x).
        public var side: Int = 180
        public var mode: Mode = .fit
        /// Sources smaller than this are rejected (they would look blurry).
        public var minSourceSide: Int = 16
        /// Decompression-bomb guard (pixels in the source).
        public var maxSourcePixels: Int = 64_000_000
        /// Extra transparent margin around the image, as a fraction of `side` (0…0.4).
        public var padding: Double = 0

        public init(side: Int = 180, mode: Mode = .fit, minSourceSide: Int = 16,
                    maxSourcePixels: Int = 64_000_000, padding: Double = 0) {
            self.side = side; self.mode = mode; self.minSourceSide = minSourceSide
            self.maxSourcePixels = maxSourcePixels; self.padding = padding
        }
    }

    // MARK: Public API

    /// Load the image at `url` and return a square PNG (v1-compatible signature).
    public static func render(_ url: URL, side: Int = 180) -> Data? {
        try? renderPNG(url, options: Options(side: side))
    }

    /// Square PNG, or a typed error explaining why the file can't be used.
    public static func renderPNG(_ url: URL, options: Options = .init()) throws -> Data {
        try encodePNG(try renderImage(url, options: options))
    }

    /// Tries each file in order (e.g. `ThemeMatch.Covered.candidates`) and
    /// returns the first that renders. Throws the first error if all fail.
    public static func renderPNG(candidates: [URL], options: Options = .init()) throws -> Data {
        var firstError: Error?
        for url in candidates {
            do { return try renderPNG(url, options: options) }
            catch { if firstError == nil { firstError = error } }
        }
        throw firstError ?? RenderError.noCandidates
    }

    /// Same as `renderPNG` but returns the CGImage (wrap with UIImage(cgImage:scale:orientation:)).
    public static func renderImage(_ url: URL, options: Options = .init()) throws -> CGImage {
        let side = max(1, min(options.side, 2048))
        let srcOpts = [kCGImageSourceShouldCache: false] as CFDictionary

        // 1) Open and validate WITHOUT decoding.
        guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts),
              CGImageSourceGetStatus(src) == .statusComplete,
              CGImageSourceGetCount(src) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, srcOpts) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              w > 0, h > 0
        else { throw RenderError.unreadable }

        if min(w, h) < options.minSourceSide { throw RenderError.tooSmall(width: w, height: h) }
        if w.multipliedReportingOverflow(by: h).overflow || w * h > options.maxSourcePixels {
            throw RenderError.tooLarge(width: w, height: h)
        }

        // 2) Decode, downsampled to what we need, orientation applied.
        //    MaxPixelSize bounds the LONGEST side; ImageIO never upscales.
        let padding = max(0, min(options.padding, 0.4))
        let box = Double(side) * (1 - 2 * padding)
        let longest = Double(max(w, h)), shortest = Double(min(w, h))
        let needed = options.mode == .fit ? box : box * longest / shortest
        let thumbOpts = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(needed.rounded(.up))),
        ] as CFDictionary
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts),
              decoded.width > 0, decoded.height > 0
        else { throw RenderError.unreadable }

        // 3) Draw into a transparent sRGB RGBA canvas of exactly side × side pixels.
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw RenderError.drawingFailed }

        let canvas = CGRect(x: 0, y: 0, width: side, height: side)
        ctx.clear(canvas)
        ctx.interpolationQuality = .high
        ctx.setShouldAntialias(true)
        let inner = canvas.insetBy(dx: CGFloat(Double(side) * padding), dy: CGFloat(Double(side) * padding))
        let target = placement(CGSize(width: decoded.width, height: decoded.height), in: inner, mode: options.mode)
        ctx.clip(to: inner)
        ctx.draw(decoded, in: target)

        // 4) Reject images that came out fully transparent.
        if isFullyTransparent(ctx) { throw RenderError.fullyTransparent }

        guard let out = ctx.makeImage() else { throw RenderError.drawingFailed }
        return out
    }

    // MARK: Helpers

    /// Aspect-fit or aspect-fill rect of `size` centred in `box`.
    static func placement(_ size: CGSize, in box: CGRect, mode: Mode) -> CGRect {
        guard size.width > 0, size.height > 0 else { return box }
        let sx = box.width / size.width, sy = box.height / size.height
        let scale = mode == .fit ? min(sx, sy) : max(sx, sy)
        let w = size.width * scale, h = size.height * scale
        return CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h)
    }

    private static func isFullyTransparent(_ ctx: CGContext) -> Bool {
        guard let data = ctx.data else { return false }
        let bytes = data.bindMemory(to: UInt8.self, capacity: ctx.bytesPerRow * ctx.height)
        for y in 0..<ctx.height {
            let row = y * ctx.bytesPerRow
            for x in 0..<ctx.width where bytes[row + x * 4 + 3] != 0 { return false }
        }
        return true
    }

    static func encodePNG(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil)
        else { throw RenderError.encodingFailed }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw RenderError.encodingFailed }
        return data as Data
    }
}
