// SPDX-License-Identifier: GPL-3.0-only
//
//  GlossEffect.swift
//  The iOS 6 look over an app's real icon: light from above, the classic shine
//  across the top half and a bevel along the rounded edge. The artwork itself is
//  left untouched; everything is drawn on top of it.
//

import UIKit

enum GlossEffect {
    struct Options {
        var shine = 1.0
        var light = 1.0
        var bevel = 1.0
        var side = 180

        /// One knob for all three layers.
        init(intensity: Double = 1.0) {
            shine = intensity; light = intensity; bevel = intensity
        }
    }

    /// iOS's app-icon corner radius, as a fraction of the side.
    private static let cornerRadius: CGFloat = 0.2237

    static func render(_ icon: UIImage, options: Options = .init()) -> Data? {
        let s = CGFloat(options.side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: s, height: s), format: format)

        return renderer.pngData { ctx in
            let c = ctx.cgContext
            let full = CGRect(x: 0, y: 0, width: s, height: s)

            // Icons are opaque on iOS; flatten any transparency onto white.
            UIColor.white.setFill()
            c.fill(full)
            c.interpolationQuality = .high
            icon.draw(in: full)

            // 1. Lit from above.
            let light = options.light
            fill(c, from: 0, to: s, [(0, white, 0.16 * light), (0.45, white, 0),
                                     (0.6, black, 0), (1, black, 0.22 * light)])

            // 2. The shine: a white cap whose lower edge is a wide arc dipping to mid-height.
            c.saveGState()
            let rx = 1.02 * s, ry = 0.86 * s
            c.addEllipse(in: CGRect(x: 0.5 * s - rx, y: -0.36 * s - ry, width: 2 * rx, height: 2 * ry))
            c.clip()
            fill(c, from: 0, to: 0.5 * s, [(0, white, 0.55 * options.shine), (1, white, 0.14 * options.shine)])
            c.restoreGState()

            // 3. Bevel along the rounded mask: light rim on top, shaded rim at the bottom.
            let bevel = options.bevel
            let lw = 0.03 * s
            c.saveGState()
            c.addPath(UIBezierPath(roundedRect: full.insetBy(dx: lw / 2, dy: lw / 2),
                                   cornerRadius: cornerRadius * s - lw / 2).cgPath)
            c.setLineWidth(lw)
            c.replacePathWithStrokedPath()
            c.clip()
            fill(c, from: 0, to: s, [(0, white, 0.65 * bevel), (0.25, white, 0.10 * bevel),
                                     (0.45, white, 0), (0.55, black, 0),
                                     (0.7, black, 0.05 * bevel), (1, black, 0.40 * bevel)])
            c.restoreGState()

            // 4. Soft shade along the very bottom.
            fill(c, from: 0.88 * s, to: s, [(0, black, 0), (1, black, 0.16 * bevel)])
        }
    }

    // MARK: - Helpers

    private static let white: CGFloat = 1
    private static let black: CGFloat = 0

    /// Vertical gradient over the current clip. Each stop is (location, grey level, alpha).
    private static func fill(_ c: CGContext, from y0: CGFloat, to y1: CGFloat,
                             _ stops: [(CGFloat, CGFloat, Double)]) {
        let components = stops.flatMap { [$0.1, $0.1, $0.1, CGFloat(min(1, max(0, $0.2)))] }
        guard let gradient = CGGradient(colorSpace: CGColorSpaceCreateDeviceRGB(),
                                        colorComponents: components,
                                        locations: stops.map(\.0), count: stops.count) else { return }
        c.drawLinearGradient(gradient, start: CGPoint(x: 0, y: y0), end: CGPoint(x: 0, y: y1),
                             options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
}
