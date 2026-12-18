// SPDX-License-Identifier: GPL-3.0-only
//
//  IconColorSort.swift
//  Sort Home Screen apps by the dominant colour of their icon (hue → saturation
//  → brightness), the classic Appabetical behaviour. The icon comes from the
//  system icon API (FacetAppIconImage), never from the app bundle, so it works
//  under hotd0g exactly like WQ Files' icon display.
//

import UIKit

/// Which key a `.sort` plan orders by. `.name` keeps Facet's existing A→Z / Z→A
/// behaviour; `.color` is the new icon-hue sort.
enum OrganizerSortKey {
    case name
    case color
}

struct IconHSB {
    let h: Double
    let s: Double
    let v: Double
}

enum IconColorIndex {
    private static var cache: [String: IconHSB] = [:]
    private static var noIcon: Set<String> = []
    private static let lock = NSLock()

    /// Average icon colour as HSB, computed once per id per session. nil when iOS
    /// returns no usable icon (those ids sort last, then by name, so the result
    /// stays deterministic).
    static func hsb(for bundleID: String) -> IconHSB? {
        lock.lock()
        if let hit = cache[bundleID] { lock.unlock(); return hit }
        if noIcon.contains(bundleID) { lock.unlock(); return nil }
        lock.unlock()

        let value = mainThreadIcon(bundleID).flatMap(Self.averageHSB)

        lock.lock()
        if let value { cache[bundleID] = value } else { noIcon.insert(bundleID) }
        lock.unlock()
        return value
    }

    /// Ordering used by both the preview and the apply step so they always agree:
    /// apps with a colour first (hue, then saturation, then brightness), the rest
    /// by bundle id.
    static func less(_ a: String, _ b: String) -> Bool {
        switch (hsb(for: a), hsb(for: b)) {
        case let (x?, y?):
            if x.h != y.h { return x.h < y.h }
            if x.s != y.s { return x.s < y.s }
            if x.v != y.v { return x.v < y.v }
            return a < b
        case (_?, nil): return true
        case (nil, _?): return false
        case (nil, nil): return a < b
        }
    }

    /// Debug: copy each app's computed icon colour (in sorted order) to the
    /// clipboard, so the exact HSB values can be inspected after a color sort.
    static func copyDiagnostics(_ apps: [(String, String)]) {
        var lines = ["Facet color-sort — \(apps.count) apps (sorted order):"]
        for (name, bundleID) in apps {
            if let c = hsb(for: bundleID) {
                lines.append(String(format: "%@ — H=%.0f° S=%.0f%% V=%.0f%%",
                                    name, c.h * 360, c.s * 100, c.v * 100))
            } else {
                lines.append("\(name) — (no icon)")
            }
        }
        let text = lines.joined(separator: "\n")
        DispatchQueue.main.async { UIPasteboard.general.string = text }
    }

    // UIKit's icon call waits on the main thread, so fetch there (sync) when we're
    // on a background queue — the sort runs inside Task.detached.
    private static func mainThreadIcon(_ bundleID: String) -> UIImage? {
        if Thread.isMainThread { return FacetAppIconImage(bundleID) }
        var result: UIImage?
        DispatchQueue.main.sync { result = FacetAppIconImage(bundleID) }
        return result
    }

    /// Draw the icon into a single pixel: that pixel is its average colour.
    private static func averageHSB(_ image: UIImage) -> IconHSB? {
        guard let cg = image.cgImage else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8,
                                  bytesPerRow: 4, space: space, bitmapInfo: info) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))

        let a = CGFloat(px[3]) / 255.0
        guard a > 0 else { return nil } // fully transparent → no meaningful colour
        // Un-premultiply so transparent corners don't drag the average toward black.
        let r = min(CGFloat(px[0]) / 255.0 / a, 1)
        let g = min(CGFloat(px[1]) / 255.0 / a, 1)
        let b = min(CGFloat(px[2]) / 255.0 / a, 1)

        var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0
        UIColor(red: r, green: g, blue: b, alpha: 1).getHue(&h, saturation: &s, brightness: &v, alpha: nil)
        return IconHSB(h: Double(h), s: Double(s), v: Double(v))
    }
}
