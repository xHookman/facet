// SPDX-License-Identifier: GPL-3.0-only
//
//  ThemeMatcher.swift
//  Maps a parsed theme pack against the list of installed app bundle ids.
//
//  • Exact match first; then a case-insensitive fallback (themes often get the
//    casing wrong, e.g. "com.burbn.Instagram" vs "com.burbn.instagram"), only
//    when it is unambiguous.
//  • Keeps the order of `installed`, ignores duplicates.
//  • Also reports the theme icons that match no installed app.
//

import Foundation

public struct ThemeMatch {
    public struct Covered: Equatable {
        /// Installed app's bundle id (as given in `installed`).
        public let bundleID: String
        /// Key used in the theme (differs from `bundleID` only by case).
        public let themeKey: String
        /// Best file first, then fallbacks (try them in order when rendering).
        public let candidates: [URL]
        public var icon: URL { candidates[0] }
        public var matchedIgnoringCase: Bool { themeKey != bundleID }
    }

    /// Installed apps the theme has an icon for, in `installed` order.
    public let covered: [Covered]
    /// Installed apps the theme does not cover (keep their current icon).
    public let uncovered: [String]
    /// Theme icons for apps that aren't installed, sorted.
    public let unused: [String]

    /// Share of installed apps the theme covers (0…1).
    public var coverage: Double {
        let total = covered.count + uncovered.count
        return total == 0 ? 0 : Double(covered.count) / Double(total)
    }
}

public enum ThemeMatcher {

    public static func match(installed: [String], pack: ThemePack) -> ThemeMatch {
        let themeKeys = Array(pack.variants.keys)

        // lower-cased key → theme keys with that spelling (to detect ambiguity)
        var byLower: [String: [String]] = [:]
        for key in themeKeys { byLower[key.lowercased(), default: []].append(key) }

        var covered: [ThemeMatch.Covered] = []
        var uncovered: [String] = []
        var usedKeys = Set<String>()
        var seen = Set<String>()

        for id in installed where seen.insert(id).inserted {
            let key: String?
            if pack.variants[id] != nil {
                key = id
            } else if let keys = byLower[id.lowercased()], keys.count == 1 {
                key = keys[0]
            } else {
                key = nil
            }

            if let key, let variants = pack.variants[key], !variants.isEmpty {
                covered.append(.init(bundleID: id, themeKey: key, candidates: variants.map(\.url)))
                usedKeys.insert(key)
            } else {
                uncovered.append(id)
            }
        }

        let unused = themeKeys.filter { !usedKeys.contains($0) }.sorted()
        return ThemeMatch(covered: covered, uncovered: uncovered, unused: unused)
    }
}
