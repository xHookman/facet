// SPDX-License-Identifier: GPL-3.0-only
//
//  GlossApply.swift
//  Gives every Home Screen app its own official icon with the iOS 6 gloss on top.
//  Icons come from the App Store (1024 px artwork); Apple apps that aren't on the
//  Store fall back to the icon iOS renders for them.
//

import UIKit

enum AppArtwork {
    /// Official App Store icon for each id that has one, downloaded in parallel.
    /// Blocks on the network: call off the main thread.
    static func fetch(_ ids: [String]) -> [String: UIImage] {
        var urls: [String: URL] = [:]
        for start in stride(from: 0, to: ids.count, by: 20) {
            let chunk = ids[start ..< min(start + 20, ids.count)].joined(separator: ",")
            guard let url = URL(string: "https://itunes.apple.com/lookup?bundleId=\(chunk)&country=FR"),
                  let data = get(url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [[String: Any]] else { continue }
            for r in results {
                guard let bid = r["bundleId"] as? String,
                      var art = (r["artworkUrl512"] as? String) ?? (r["artworkUrl100"] as? String) else { continue }
                // Apple's CDN serves any size: ask for the 1024 px master.
                if let range = art.range(of: #"/\d+x\d+bb\.(png|jpg)$"#, options: .regularExpression) {
                    art.replaceSubrange(range, with: "/1024x1024bb.png")
                }
                urls[bid] = URL(string: art)
            }
        }

        var images: [String: UIImage] = [:]
        let lock = NSLock()
        let group = DispatchGroup()
        let slots = DispatchSemaphore(value: 6)
        for (id, url) in urls {
            slots.wait()
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                if let data = get(url), let image = UIImage(data: data) {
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
    /// Apply the gloss to each app's real icon. Reuses `apply(…)`, so the layout backup,
    /// hidden originals and Remove Theme all work as for a theme pack.
    func applyGlossy(to ids: [String], options: GlossEffect.Options = .init(),
                     log: (String) -> Void) -> ThemeApplyOutcome {
        AppName.resolve(ids)
        let artwork = AppArtwork.fetch(ids)
        log("App Store icons: \(artwork.count) of \(ids.count)")

        var outcome = ThemeApplyOutcome()
        for id in ids {
            guard let icon = artwork[id] ?? AppArtwork.deviceIcon(id),
                  let png = GlossEffect.render(icon, options: options) else {
                outcome.failed.append((id, "no icon"))
                log("[skip] \(id): no icon found")
                continue
            }
            do {
                _ = try apply(bundleID: id, title: Self.friendlyName(for: id),
                              iconPNG: png, hideOriginal: true, log: log)
                outcome.applied += 1
            } catch {
                outcome.failed.append((id, error.localizedDescription))
                log("[skip] \(id): \(error.localizedDescription)")
            }
        }
        return outcome
    }
}
