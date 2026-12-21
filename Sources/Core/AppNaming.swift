// SPDX-License-Identifier: GPL-3.0-only
//
//  AppNaming.swift
//  Resolves the user-facing name of an app from its bundle id, for the label of a
//  themed WebClip. Running inside LiveContainer, LSApplicationProxy returns either an
//  internal name ("Mobile Slideshow") or nothing, so names come from two reliable
//  sources instead: a small table for Apple's built-in apps (which the App Store
//  catalogue doesn't list) and the App Store lookup (trackName) for everything else.
//

import Foundation

enum AppStoreRegion {
    /// Two-letter App Store country for lookups: the device's region, so names and
    /// artwork match the store the user's apps came from. Falls back to US.
    static var code: String {
        let region = Locale.current.region?.identifier ?? "US"
        return region.count == 2 ? region.lowercased() : "us"
    }
}

enum AppName {
    private static var cache: [String: String] = [:]
    private static let lock = NSLock()

    /// Apple's built-in apps, which never appear in the App Store lookup.
    private static let system: [String: String] = [
        "com.apple.mobileslideshow": "Photos",
        "com.apple.camera": "Camera",
        "com.apple.Preferences": "Settings",
        "com.apple.mobilephone": "Phone",
        "com.apple.MobileSMS": "Messages",
        "com.apple.mobilesafari": "Safari",
        "com.apple.Music": "Music",
        "com.apple.AppStore": "App Store",
        "com.apple.Passbook": "Wallet",
        "com.apple.mobilemail": "Mail",
        "com.apple.mobilenotes": "Notes",
        "com.apple.mobilecal": "Calendar",
        "com.apple.mobiletimer": "Clock",
        "com.apple.weather": "Weather",
        "com.apple.Maps": "Maps",
        "com.apple.DocumentsApp": "Files",
        "com.apple.shortcuts": "Shortcuts",
        "com.apple.calculator": "Calculator",
        "com.apple.Health": "Health",
        "com.apple.facetime": "FaceTime",
        "com.apple.reminders": "Reminders",
        "com.apple.findmy": "Find My",
        "com.apple.Fitness": "Fitness",
        "com.apple.Home": "Home",
        "com.apple.tv": "TV",
        "com.apple.podcasts": "Podcasts",
        "com.apple.news": "News",
        "com.apple.stocks": "Stocks",
        "com.apple.VoiceMemos": "Voice Memos",
        "com.apple.MobileAddressBook": "Contacts",
        "com.apple.compass": "Compass",
        "com.apple.measure": "Measure",
        "com.apple.Magnifier": "Magnifier",
        "com.apple.freeform": "Freeform",
        "com.apple.iBooks": "Books",
        "com.apple.mobilecal.widget": "Calendar",
        "com.apple.tips": "Tips",
        "com.apple.translate": "Translate",
    ]

    /// Fetch and cache names for every id that isn't already known. Call once, off the
    /// main thread, before reading names for a batch of apps.
    static func resolve(_ ids: [String]) {
        var todo: [String] = []
        lock.lock()
        for id in ids where cache[id] == nil && system[id] == nil {
            if !todo.contains(id) { todo.append(id) }
        }
        lock.unlock()
        guard !todo.isEmpty else { return }

        var i = 0
        while i < todo.count {
            let chunk = Array(todo[i ..< min(i + 20, todo.count)])
            i += 20
            let joined = chunk.joined(separator: ",")
            guard let url = URL(string: "https://itunes.apple.com/lookup?bundleId=\(joined)&country=\(AppStoreRegion.code)"),
                  let data = syncData(url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [[String: Any]] else { continue }
            for r in results {
                guard let bid = r["bundleId"] as? String,
                      let track = r["trackName"] as? String else { continue }
                let name = shorten(track)
                if !name.isEmpty {
                    lock.lock(); cache[bid] = name; lock.unlock()
                }
            }
        }
    }

    /// The best name known for an id right now: cached App Store name, built-in app
    /// name, or a readable fallback built from the bundle id. Never does any I/O.
    static func name(for bundleID: String) -> String {
        lock.lock(); let cached = cache[bundleID]; lock.unlock()
        if let cached { return cached }
        if let sys = system[bundleID] { return sys }
        return fallback(for: bundleID)
    }

    // MARK: - Helpers

    /// App Store names often carry a tagline ("Doctolib – Médecin, RDV, Santé"); keep
    /// the part before the first separator, which matches the home-screen label.
    private static func shorten(_ track: String) -> String {
        let separators = [" - ", " – ", " — ", ": ", " | "]
        var name = track
        for sep in separators {
            if let r = name.range(of: sep) { name = String(name[..<r.lowerBound]) }
        }
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Capitalised last meaningful component of the id, skipping filler like "www"
    /// or "ios" so "fr.doctolib.www" reads as "Doctolib" rather than "Www".
    private static func fallback(for bundleID: String) -> String {
        let parts = bundleID.split(separator: ".").map(String.init)
        let skip: Set<String> = ["www", "ios", "iphone", "ipad", "app", "mobile", "com", "fr", "org", "net", "io"]
        let pick = parts.reversed().first { !skip.contains($0.lowercased()) } ?? parts.last ?? bundleID
        return pick.prefix(1).uppercased() + pick.dropFirst()
    }

    private static func syncData(_ url: URL) -> Data? {
        var result: Data?
        let sem = DispatchSemaphore(value: 0)
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        URLSession.shared.dataTask(with: req) { data, _, _ in
            result = data; sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 10)
        return result
    }
}
