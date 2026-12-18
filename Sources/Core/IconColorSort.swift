// SPDX-License-Identifier: GPL-3.0-only
//
//  IconColorSort.swift
//  Sort Home Screen apps by the dominant colour of their icon (hue → saturation
//  → brightness), the classic Appabetical behaviour.
//
//  Colour source, in order:
//    1. On-device icon API (works for system apps on iOS 26/27).
//    2. App Store artwork via the iTunes Lookup API (for third-party apps whose
//       icon iOS withholds from an unprivileged caller).
//  Sideloaded / non-App-Store apps yield no colour and sort last.
//

import UIKit

/// Which key a `.sort` plan orders by.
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
    private static var cache: [String: IconHSB] = [:]   // h < 0  => resolved, no colour
    private static var source: [String: String] = [:]   // "device" / "appstore" / "none"
    private static let lock = NSLock()
    private static let none = IconHSB(h: -1, s: 0, v: 0)

    /// Cached colour, or nil when the app has no usable colour.
    static func hsb(for id: String) -> IconHSB? {
        lock.lock(); defer { lock.unlock() }
        guard let c = cache[id] else { return nil }
        return c.h < 0 ? nil : c
    }

    /// Below this saturation an icon reads as white/grey/black, not as a colour:
    /// its hue is just noise, so it must not be mixed into the rainbow.
    private static let chromaMin = 0.20

    /// Order: chromatic icons first as a hue rainbow, then the neutral
    /// (white/grey/black) icons together light→dark, then apps with no colour.
    static func less(_ a: String, _ b: String) -> Bool {
        let ca = hsb(for: a), cb = hsb(for: b)
        let ra = rank(ca), rb = rank(cb)
        if ra != rb { return ra < rb }
        switch ra {
        case 0: // chromatic: by hue, then saturation, then brightness
            let x = ca!, y = cb!
            if x.h != y.h { return x.h < y.h }
            if x.s != y.s { return x.s < y.s }
            if x.v != y.v { return x.v < y.v }
            return a < b
        case 1: // neutral: brightest (white) → darkest (black)
            let x = ca!, y = cb!
            if x.v != y.v { return x.v > y.v }
            return a < b
        default: // no colour available
            return a < b
        }
    }

    // 0 = chromatic, 1 = neutral (white/grey/black), 2 = no colour.
    private static func rank(_ c: IconHSB?) -> Int {
        guard let c = c else { return 2 }
        return c.s < chromaMin ? 1 : 0
    }

    /// Resolve the colour of every id BEFORE sorting (the comparator only reads
    /// the cache). Must be called off the main thread — it blocks on network.
    static func warmUp(_ ids: [String]) {
        var todo: [String] = []
        lock.lock()
        for id in ids where cache[id] == nil { todo.append(id) }
        lock.unlock()
        guard !todo.isEmpty else { return }

        // 1) On-device icons (local, fast). System apps resolve here.
        var needNet: [String] = []
        for id in todo {
            if let img = mainThreadIcon(id), let c = averageHSB(img) {
                store(id, c, "device")
            } else {
                needNet.append(id)
            }
        }
        guard !needNet.isEmpty else { return }

        // 2) Batch App Store lookups (≤20 bundle ids per request) → artwork URL.
        var artwork: [String: URL] = [:]
        var i = 0
        while i < needNet.count {
            let chunk = Array(needNet[i ..< min(i + 20, needNet.count)])
            i += 20
            let joined = chunk.joined(separator: ",")
            guard let url = URL(string: "https://itunes.apple.com/lookup?bundleId=\(joined)&country=FR"),
                  let data = syncData(url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [[String: Any]] else { continue }
            for r in results {
                guard let bid = r["bundleId"] as? String else { continue }
                let s = (r["artworkUrl100"] as? String) ?? (r["artworkUrl60"] as? String)
                if let s, let u = URL(string: s) { artwork[bid] = u }
            }
        }

        // 3) Download the artworks in parallel, compute the average colour.
        let q = DispatchQueue(label: "facet.iconcolor", attributes: .concurrent)
        let group = DispatchGroup()
        let sem = DispatchSemaphore(value: 6)
        for id in needNet {
            guard let u = artwork[id] else { store(id, none, "none"); continue }
            sem.wait(); group.enter()
            q.async {
                var hsb: IconHSB?
                if let d = syncData(u), let img = UIImage(data: d) { hsb = averageHSB(img) }
                store(id, hsb ?? none, hsb == nil ? "none" : "appstore")
                sem.signal(); group.leave()
            }
        }
        group.wait()
    }

    /// Debug: copy each app's colour + its source to the clipboard.
    static func copyDiagnostics(_ apps: [(String, String)]) {
        var dev = 0, appst = 0, non = 0
        var lines: [String] = []
        for (name, bid) in apps {
            let src = sourceOf(bid)
            switch src {
            case "device": dev += 1
            case "appstore": appst += 1
            default: non += 1
            }
            if let c = hsb(for: bid) {
                lines.append(String(format: "%@ [%@] H=%.0f° S=%.0f%% V=%.0f%%",
                                    name, src, c.h * 360, c.s * 100, c.v * 100))
            } else {
                lines.append("\(name) [\(src)] — (no colour)")
            }
        }
        let header = "Facet color-sort — \(apps.count) apps: device=\(dev), appstore=\(appst), none=\(non)"
        let text = ([header] + lines).joined(separator: "\n")
        DispatchQueue.main.async { UIPasteboard.general.string = text }
    }

    // MARK: - helpers

    private static func store(_ id: String, _ c: IconHSB, _ src: String) {
        lock.lock(); cache[id] = c; source[id] = src; lock.unlock()
    }

    private static func sourceOf(_ id: String) -> String {
        lock.lock(); defer { lock.unlock() }
        return source[id] ?? "none"
    }

    private static func syncData(_ url: URL) -> Data? {
        let sem = DispatchSemaphore(value: 0)
        var out: Data?
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        URLSession.shared.dataTask(with: req) { d, _, _ in out = d; sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 10)
        return out
    }

    private static func mainThreadIcon(_ bundleID: String) -> UIImage? {
        if Thread.isMainThread { return FacetAppIconImage(bundleID) }
        var result: UIImage?
        DispatchQueue.main.sync { result = FacetAppIconImage(bundleID) }
        return result
    }

    // The icon's *dominant* colour, not its average: the hue that covers the most
    // surface wins (so Weather sorts by its blue sky, not a muddy warm average).
    // An icon whose colourful area is small (a logo on white) stays low-saturation
    // and falls into the neutral bucket, as a person would expect.
    private static func averageHSB(_ image: UIImage) -> IconHSB? {
        guard let cg = image.cgImage else { return nil }
        let n = 32
        var buf = [UInt8](repeating: 0, count: n * n * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: &buf, width: n, height: n, bitsPerComponent: 8,
                                  bytesPerRow: n * 4, space: space, bitmapInfo: info) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))

        let bins = 36
        var binCos = [Double](repeating: 0, count: bins)
        var binSin = [Double](repeating: 0, count: bins)
        var binS = [Double](repeating: 0, count: bins)
        var binV = [Double](repeating: 0, count: bins)
        var binW = [Double](repeating: 0, count: bins)
        var chromatic = 0, opaque = 0
        var ar = 0.0, ag = 0.0, ab = 0.0   // overall average for the neutral fallback

        // iOS hands back system-app icons with opaque BLACK corners (the rounded
        // mask filled in), which drags brightness and saturation down. Skip the
        // corner regions — they're masked off on screen anyway.
        let centre = Double(n - 1) / 2.0
        let cornerLimit = Double(n) * 0.36

        var idx = 0
        while idx < n * n {
            let x = idx % n, y = idx / n
            let dx = abs(Double(x) - centre), dy = abs(Double(y) - centre)
            if dx > cornerLimit && dy > cornerLimit { idx += 1; continue }
            let i = idx * 4
            let a = Double(buf[i + 3]) / 255.0
            if a > 0.3 {
                opaque += 1
                let r = min(Double(buf[i]) / 255.0 / a, 1)
                let g = min(Double(buf[i + 1]) / 255.0 / a, 1)
                let b = min(Double(buf[i + 2]) / 255.0 / a, 1)
                ar += r; ag += g; ab += b
                var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0
                UIColor(red: r, green: g, blue: b, alpha: 1).getHue(&h, saturation: &s, brightness: &v, alpha: nil)
                if s >= 0.33 && v >= 0.12 && v <= 0.98 {
                    chromatic += 1
                    let bin = min(bins - 1, Int(Double(h) * Double(bins)))
                    // Weight by SURFACE (one vote per pixel), not by saturation, so the
                    // colour covering the most area wins — a small vivid symbol no longer
                    // outvotes a large softer background (Weather's sky beats its sun).
                    let w = 1.0
                    let ang = Double(h) * 2 * .pi
                    binCos[bin] += cos(ang) * w
                    binSin[bin] += sin(ang) * w
                    binS[bin] += Double(s) * w
                    binV[bin] += Double(v) * w
                    binW[bin] += w
                }
            }
            idx += 1
        }
        guard opaque > 0 else { return nil }

        // Dominant colour only when a real portion of the icon is colourful.
        if Double(chromatic) >= Double(opaque) * 0.25 {
            var best = 0, bestSum = -1.0
            for c in 0..<bins {
                let s = binW[c] + binW[(c + bins - 1) % bins] + binW[(c + 1) % bins]
                if s > bestSum { bestSum = s; best = c }
            }
            let window = [(best + bins - 1) % bins, best, (best + 1) % bins]
            var w = 0.0, cosSum = 0.0, sinSum = 0.0, sSum = 0.0, vSum = 0.0
            for c in window { w += binW[c]; cosSum += binCos[c]; sinSum += binSin[c]; sSum += binS[c]; vSum += binV[c] }
            if w > 0 {
                var hue = atan2(sinSum, cosSum) / (2 * .pi)
                if hue < 0 { hue += 1 }
                return IconHSB(h: hue, s: sSum / w, v: vSum / w)
            }
        }

        // Neutral / low-colour icon: overall average (low saturation → neutral bucket).
        let r = ar / Double(opaque), g = ag / Double(opaque), b = ab / Double(opaque)
        var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0
        UIColor(red: r, green: g, blue: b, alpha: 1).getHue(&h, saturation: &s, brightness: &v, alpha: nil)
        return IconHSB(h: Double(h), s: Double(s), v: Double(v))
    }
}
