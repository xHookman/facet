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

    /// Apps with a colour first (hue, then saturation, then brightness); the rest
    /// by bundle id, so the order is always deterministic.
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
        guard a > 0 else { return nil }
        let r = min(CGFloat(px[0]) / 255.0 / a, 1)
        let g = min(CGFloat(px[1]) / 255.0 / a, 1)
        let b = min(CGFloat(px[2]) / 255.0 / a, 1)

        var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0
        UIColor(red: r, green: g, blue: b, alpha: 1).getHue(&h, saturation: &s, brightness: &v, alpha: nil)
        return IconHSB(h: Double(h), s: Double(s), v: Double(v))
    }
}
