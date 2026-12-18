//
//  IconColorSort.swift  (v2)
//  Sorts Home Screen app icons by the dominant colour of their icon,
//  producing a "rainbow" order.
//
//  Changes from v1:
//    • Colour analysis in OKLab / OKLCH (perceptual) instead of HSB.
//      OKLCH chroma shrinks naturally for very dark / very light pixels, so
//      dark shadows no longer vote for random hues.
//    • FIX: v1 rejected every pixel with brightness > 0.98, i.e. every pure vivid
//      colour (#FF3B30 red, #FF9500 orange, #FFCC00 yellow, #007AFF blue, #FF2D55
//      pink all have V = 1.0). Those icons lost their main colour.
//    • Explicit classification: chromatic / multicolour / neutral / none.
//      (v1 re-derived "neutral" from the averaged colour's saturation, so a logo on
//      white could land in the rainbow with a muddy average hue.)
//    • Multicolour detection (Google, Photos, Fitness…) → own group.
//    • Sort in 15° hue slices, then light → dark, instead of raw hue → s → v
//      (with continuous hue, s and v almost never decided anything).
//    • Exact rounded-corner mask; safe bitmap buffer (v1 passed `&buf` to
//      CGContext, a pointer that is only valid for the duration of that call).
//
//  Colour source, in order:
//    1. The system-provided icon for Apple's built-in apps.
//    2. The App Store artwork via the public iTunes Lookup API, for other apps.
//  Apps with no obtainable icon yield no colour and sort last.
//

import UIKit

// Implemented separately (a small Objective-C helper): returns the icon image for
// one of Apple's built-in apps, or nil for other apps. Stub for context.
func appIconImage(_ bundleID: String) -> UIImage? { nil }

/// Which key a sort orders by.
enum SortKey {
    case name
    case color
}

// MARK: - Colour model

struct IconColor {
    enum Kind: Int { case chromatic = 0, multicolor = 1, neutral = 2 }
    let kind: Kind
    /// Representative colour, OKLCH. L 0…1, C ≈ 0…0.37, h in degrees [0, 360).
    let L: Double
    let C: Double
    let h: Double
    /// Number of significant hue peaks (1 for a plain colour icon).
    let peaks: Int
    /// Share of the icon's surface counted as "coloured" (diagnostics / tuning).
    let coloredShare: Double

    /// Same colour in HSB, for code that still expects v1's values.
    var hsb: IconHSB {
        let (r, g, b) = oklabToSRGB(L: L, a: C * cos(h * .pi / 180), b: C * sin(h * .pi / 180))
        var hh: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0
        UIColor(red: r, green: g, blue: b, alpha: 1).getHue(&hh, saturation: &s, brightness: &v, alpha: nil)
        return IconHSB(h: Double(hh), s: Double(s), v: Double(v))
    }
}

/// Kept for compatibility with v1 callers.
struct IconHSB {
    let h: Double
    let s: Double
    let v: Double
}

/// All tuning knobs in one place. Values are OKLCH-based starting points.
struct IconColorThresholds {
    /// A pixel is "coloured" at chroma ≥ this. ~0.03 barely tinted, ~0.08 clearly coloured.
    var pixelMinChroma = 0.05
    /// Below this lightness hue is meaningless. Chroma already collapses for dark
    /// pixels, so this floor can stay low (a dark navy background still counts).
    var pixelMinL = 0.15
    /// Icon is neutral (white/grey/black) when less than this share of it is coloured.
    var minColoredShare = 0.22
    /// Multicolour logos on white/black (Google, Fitness) often have only
    /// 15–30 % coloured surface: they are tested for multicolour down to this share.
    var multicolorMinColoredShare = 0.10
    /// A hue peak "counts" if it holds ≥ this share of the coloured pixels.
    var peakShare = 0.12
    /// Multicolour needs ≥ this many significant peaks…
    var multicolorPeaks = 3
    /// …AND a main peak smaller than this share…
    var multicolorMaxMainShare = 0.45
    /// …AND the colours must NOT fit in one 120° arc for ≥ this share
    /// (otherwise it's a gradient/analogous icon, e.g. Instagram: keep it chromatic).
    var gradientArcShare = 0.75
    /// Rainbow starts at this OKLCH hue. OKLCH red ≈ 29°, pink ≈ 0–15°,
    /// magenta ≈ 330°: 0° puts pinks at the very end next to magenta.
    var hueCut = 0.0
    /// Hue slice width for sorting (degrees).
    var hueSlice = 15.0
}

// MARK: - Index

enum IconColorIndex {
    static var thresholds = IconColorThresholds()

    private static var cache: [String: IconColor?] = [:]   // .some(nil) => resolved, no colour
    private static var source: [String: String] = [:]      // "device" / "appstore" / "none"
    private static let lock = NSLock()

    /// Cached colour, or nil when the app has no usable colour (or isn't resolved yet).
    static func color(for id: String) -> IconColor? {
        lock.lock(); defer { lock.unlock() }
        return cache[id] ?? nil
    }

    /// v1-compatible accessor.
    static func hsb(for id: String) -> IconHSB? { color(for: id)?.hsb }

    /// Order: chromatic rainbow → multicolour → neutral (light → dark) → no colour.
    static func less(_ a: String, _ b: String) -> Bool {
        let ka = sortKey(color(for: a)), kb = sortKey(color(for: b))
        if ka.group != kb.group { return ka.group < kb.group }
        if ka.slice != kb.slice { return ka.slice < kb.slice }
        if ka.tie != kb.tie { return ka.tie < kb.tie }
        return a < b
    }

    private static func sortKey(_ c: IconColor?) -> (group: Int, slice: Int, tie: Double) {
        guard let c else { return (3, 0, 0) }
        let t = thresholds
        switch c.kind {
        case .chromatic:
            let h = (c.h - t.hueCut + 360).truncatingRemainder(dividingBy: 360)
            return (0, Int(h / t.hueSlice), -c.L)     // within a slice: light → dark
        case .multicolor:
            return (1, -c.peaks, -c.L)                // most "rainbow" first
        case .neutral:
            return (2, 0, -c.L)                       // white → black
        }
    }

    /// Resolve the colour of every id BEFORE sorting (the comparator only reads
    /// the cache). Must be called off the main thread — it blocks on network.
    static func warmUp(_ ids: [String]) {
        var todo: [String] = []
        lock.lock()
        for id in ids where cache[id] == nil { todo.append(id) }
        lock.unlock()
        guard !todo.isEmpty else { return }

        // 1) System-provided icons (local, fast). Apple's built-in apps resolve here.
        var needNet: [String] = []
        for id in todo {
            if let img = mainThreadIcon(id), let c = analyze(img) {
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

        // 3) Download the artworks in parallel, compute the colour.
        let q = DispatchQueue(label: "iconcolor", attributes: .concurrent)
        let group = DispatchGroup()
        let sem = DispatchSemaphore(value: 6)
        for id in needNet {
            guard let u = artwork[id] else { store(id, nil, "none"); continue }
            sem.wait(); group.enter()
            q.async {
                var c: IconColor?
                if let d = syncData(u), let img = UIImage(data: d) { c = analyze(img) }
                store(id, c, c == nil ? "none" : "appstore")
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
            if let c = color(for: bid) {
                let kind = ["chroma", "multi", "neutre"][c.kind.rawValue]
                let v = c.hsb
                lines.append(String(format: "%@ [%@] %@ L=%.2f C=%.3f h=%.0f° col=%.0f%% pics=%d | H=%.0f° S=%.0f%% V=%.0f%%",
                                    name, src, kind, c.L, c.C, c.h, c.coloredShare * 100, c.peaks,
                                    v.h * 360, v.s * 100, v.v * 100))
            } else {
                lines.append("\(name) [\(src)] — (no colour)")
            }
        }
        let header = "Icon color-sort v2 — \(apps.count) apps: device=\(dev), appstore=\(appst), none=\(non)"
        let text = ([header] + lines).joined(separator: "\n")
        DispatchQueue.main.async { UIPasteboard.general.string = text }
    }

    // MARK: - helpers

    private static func store(_ id: String, _ c: IconColor?, _ src: String) {
        lock.lock(); cache[id] = .some(c); source[id] = src; lock.unlock()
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
        if Thread.isMainThread { return appIconImage(bundleID) }
        var result: UIImage?
        DispatchQueue.main.sync { result = appIconImage(bundleID) }
        return result
    }

    // MARK: - Analysis

    private struct Lab { var L: Double; var a: Double; var b: Double
        var C: Double { (a * a + b * b).squareRoot() }
        var h: Double { let d = atan2(b, a) * 180 / .pi; return d < 0 ? d + 360 : d }
    }

    /// 32×32 sRGB pixels inside the rounded-rect icon shape, in OKLab.
    private static func pixels(_ image: UIImage) -> [Lab] {
        guard let cg = image.cgImage,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return [] }
        let n = 32
        guard let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8,
                                  bytesPerRow: n * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return [] }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        guard let data = ctx.data else { return [] }
        let buf = data.bindMemory(to: UInt8.self, capacity: n * n * 4)

        // iOS icon corner radius ≈ 22.4 % of the side (+0.5 px margin for antialiasing).
        // Some icons come back with opaque black corners: this drops exactly those.
        let side = Double(n), r = 0.2237 * side + 0.5
        var out: [Lab] = []
        out.reserveCapacity(n * n)
        for y in 0..<n {
            for x in 0..<n {
                let px = Double(x) + 0.5, py = Double(y) + 0.5
                let dx = max(r - px, 0, px - (side - r))
                let dy = max(r - py, 0, py - (side - r))
                if dx * dx + dy * dy > r * r { continue }
                let i = (y * n + x) * 4
                let a = Double(buf[i + 3]) / 255
                if a < 0.5 { continue }
                out.append(srgbToOKLab(min(Double(buf[i]) / 255 / a, 1),
                                       min(Double(buf[i + 1]) / 255 / a, 1),
                                       min(Double(buf[i + 2]) / 255 / a, 1)))
            }
        }
        return out
    }

    /// Dominant colour by SURFACE (one vote per coloured pixel), with
    /// multicolour detection. Returns nil only when the image is unusable.
    private static func analyze(_ image: UIImage) -> IconColor? {
        let t = thresholds
        let px = pixels(image)
        guard !px.isEmpty else { return nil }

        let colored = px.filter { $0.C >= t.pixelMinChroma && $0.L >= t.pixelMinL }
        let share = Double(colored.count) / Double(px.count)

        func neutral() -> IconColor {
            let m = mean(px)
            return IconColor(kind: .neutral, L: m.L, C: m.C, h: m.h, peaks: 0, coloredShare: share)
        }
        if share < t.multicolorMinColoredShare || colored.isEmpty { return neutral() }

        // Circular hue histogram, 36 × 10°, lightly smoothed.
        let bins = 36
        var hist = [Double](repeating: 0, count: bins)
        var binOf = [Int](repeating: 0, count: colored.count)
        for (k, p) in colored.enumerated() {
            let b = min(bins - 1, Int(p.h / 10))
            binOf[k] = b; hist[b] += 1
        }
        let total = Double(colored.count)
        var work = (0..<bins).map { i in
            0.25 * hist[(i + bins - 1) % bins] + 0.5 * hist[i] + 0.25 * hist[(i + 1) % bins]
        }

        // Extract peaks one by one; each claims ±30° (7 bins) around its maximum.
        var peaks: [(share: Double, members: [Lab])] = []
        var claimed = Set<Int>()
        while peaks.count < 6 {
            guard let top = work.indices.max(by: { work[$0] < work[$1] }), work[top] > 0 else { break }
            let window = Set((-3...3).map { (top + $0 + bins) % bins }).subtracting(claimed)
            claimed.formUnion(window)
            for b in window { work[b] = 0 }
            let members = colored.indices.filter { window.contains(binOf[$0]) }.map { colored[$0] }
            let s = Double(members.count) / total
            if !peaks.isEmpty && s < t.peakShare { break }
            peaks.append((s, members))
        }
        guard let main = peaks.first else { return neutral() }
        let significant = peaks.filter { $0.share >= t.peakShare }.count

        // Best coverage of any contiguous 120° arc (12 bins): high = gradient, not multicolour.
        var bestArc = 0.0
        for start in 0..<bins {
            var s = 0.0
            for k in 0..<12 { s += hist[(start + k) % bins] }
            bestArc = max(bestArc, s / total)
        }

        // Representative colour = OKLab mean of the main peak's pixels.
        let rep = mean(main.members)

        if significant >= t.multicolorPeaks
            && main.share < t.multicolorMaxMainShare
            && bestArc < t.gradientArcShare {
            return IconColor(kind: .multicolor, L: rep.L, C: rep.C, h: rep.h,
                             peaks: significant, coloredShare: share)
        }
        if share < t.minColoredShare { return neutral() }
        return IconColor(kind: .chromatic, L: rep.L, C: rep.C, h: rep.h,
                         peaks: significant, coloredShare: share)
    }

    private static func mean(_ px: [Lab]) -> Lab {
        var s = Lab(L: 0, a: 0, b: 0)
        for p in px { s.L += p.L; s.a += p.a; s.b += p.b }
        let n = Double(max(px.count, 1))
        return Lab(L: s.L / n, a: s.a / n, b: s.b / n)
    }

    private static func srgbToOKLab(_ r: Double, _ g: Double, _ b: Double) -> Lab {
        func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let r = lin(r), g = lin(g), b = lin(b)
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        return Lab(L: 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                   a: 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                   b: 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }
}

/// OKLab → sRGB (0…1, clamped).
func oklabToSRGB(L: Double, a: Double, b: Double) -> (Double, Double, Double) {
    let l = pow(L + 0.3963377774 * a + 0.2158037573 * b, 3)
    let m = pow(L - 0.1055613458 * a - 0.0638541728 * b, 3)
    let s = pow(L - 0.0894841775 * a - 1.2914855480 * b, 3)
    func gam(_ c: Double) -> Double {
        let c = min(max(c, 0), 1)
        return c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055
    }
    return (gam( 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
            gam(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
            gam(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s))
}
