// SPDX-License-Identifier: GPL-3.0-only
//
//  GlossApply.swift
//  Gives every Home Screen app its own official icon with the iOS 6 gloss on top.
//  Icons come from the App Store (1024 px artwork); Apple apps that aren't on the
//  Store fall back to the icon iOS renders for them.
//

import UIKit

enum AppArtwork {
    private static let cacheDir: URL = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FacetArtwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private static func cachePath(_ id: String) -> URL {
        cacheDir.appendingPathComponent(id).appendingPathExtension("png")
    }

    /// Official App Store icon for each id that has one. Downloaded icons are cached
    /// on disk, so a flaky run only misses a few and re-running fills the gaps until
    /// coverage is complete (iTunes/the CDN rate-limit large bursts). Call off the
    /// main thread.
    static func fetch(_ ids: [String]) -> [String: UIImage] {
        var images: [String: UIImage] = [:]
        var missing: [String] = []
        for id in ids {
            if let data = try? Data(contentsOf: cachePath(id)), let image = UIImage(data: data) {
                images[id] = image
            } else {
                missing.append(id)
            }
        }
        guard !missing.isEmpty else { return images }

        // Look up only the uncached apps, in small chunks.
        var urls: [String: URL] = [:]
        for start in stride(from: 0, to: missing.count, by: 20) {
            let chunk = missing[start ..< min(start + 20, missing.count)].joined(separator: ",")
            guard let url = URL(string: "https://itunes.apple.com/lookup?bundleId=\(chunk)&country=\(AppStoreRegion.code)"),
                  let data = get(url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [[String: Any]] else { continue }
            for r in results {
                // Use the artwork URL as iTunes gives it (512 px is plenty for a
                // 180 px icon). Rewriting it to a 1024 png 404s for apps whose master
                // is a different size or a jpg, which dropped those icons.
                guard let bid = r["bundleId"] as? String,
                      let art = (r["artworkUrl512"] as? String) ?? (r["artworkUrl100"] as? String),
                      let url = URL(string: art) else { continue }
                urls[bid] = url
            }
        }

        // Download at low concurrency (bursts get rate-limited), caching each success.
        let lock = NSLock()
        let group = DispatchGroup()
        let slots = DispatchSemaphore(value: 3)
        for (id, url) in urls {
            slots.wait()
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                if let data = get(url), let image = UIImage(data: data) {
                    try? data.write(to: cachePath(id))
                    lock.lock(); images[id] = image; lock.unlock()
                }
                slots.signal()
                group.leave()
            }
        }
        group.wait()
        return images
    }

    /// The icon iOS draws for the app (used for Apple apps that aren't on the Store).
    static func deviceIcon(_ id: String) -> UIImage? {
        if Thread.isMainThread { return FacetAppIconImage(id) }
        var image: UIImage?
        DispatchQueue.main.sync { image = FacetAppIconImage(id) }
        return image
    }

    private static func get(_ url: URL) -> Data? {
        // Retry transient failures: a single dropped request used to lose a whole
        // 20-app lookup chunk, leaving those apps (often a full Home Screen page)
        // un-themed.
        for attempt in 0..<3 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.6 * Double(attempt)) }
            var result: Data?
            let done = DispatchSemaphore(value: 0)
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            URLSession.shared.dataTask(with: request) { data, response, _ in
                if (response as? HTTPURLResponse)?.statusCode == 200 { result = data }
                done.signal()
            }.resume()
            _ = done.wait(timeout: .now() + 20)
            if let result { return result }
        }
        return nil
    }
}

extension IconThemeStore {
    /// Render each app's real icon with the gloss on top, ready for `applyIcons`.
    /// Icons come from the App Store artwork, or the icon iOS renders for Apple apps.
    func glossyImports(for ids: [String], options: GlossEffect.Options = .init(),
                       log: (String) -> Void) -> [(id: String, title: String, png: Data)] {
        AppName.resolve(ids)
        let artwork = AppArtwork.fetch(ids)
        log("App Store icons: \(artwork.count) of \(ids.count)")

        var imports: [(id: String, title: String, png: Data)] = []
        for id in ids {
            guard let icon = artwork[id] ?? AppArtwork.deviceIcon(id),
                  let png = GlossEffect.render(icon, options: options) else {
                log("[skip] \(id): no icon found")
                continue
            }
            imports.append((id, Self.friendlyName(for: id), png))
        }
        return imports
    }
}
