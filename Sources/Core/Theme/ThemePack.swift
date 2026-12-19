// SPDX-License-Identifier: GPL-3.0-only
//
//  ThemePack.swift
//  Parses an imported icon-theme folder (already unzipped) into
//  app bundle identifier → icon image variants (best first).
//
//  Supported layouts (case-insensitive folder names, any nesting depth):
//    <root>/IconBundles/<bundleID>[-large][@2x|@3x][~iphone|~ipad].png
//    <root>/Bundles/<bundleID>[…].png                       (flat, same naming)
//    <root>/Bundles/<bundleID>/[App]Icon[…].png             (WinterBoard style)
//  <root> is the folder that contains IconBundles/ or Bundles/. One import may
//  hold several themes (A.theme/, B.theme/): see `parseAll`.
//
//  Ignored: __MACOSX/, hidden and AppleDouble files ("._x.png"), symlinks,
//  files outside the icon folders, non-PNG files.
//
//  Foundation + ImageIO only (no UIKit): runs off the main thread and in
//  macOS unit tests.
//

import Foundation
import ImageIO

// MARK: - Model

public struct ThemeIconVariant: Hashable {
    public let url: URL
    /// Scale read from the file name (@2x → 2, @3x → 3, none → 1).
    public let nameScale: Int
    /// "-large" suffix (iOS 7+ icon size in Anemone/SnowBoard themes).
    public let isLarge: Bool
    /// "~ipad" suffix.
    public let isPad: Bool
    /// Pixel width/height read from the file header (no decoding);
    /// nil when the file isn't a readable image.
    public let pixelWidth: Int?
    public let pixelHeight: Int?

    public var isReadable: Bool { pixelWidth != nil && pixelHeight != nil }
    public var pixelSide: Int { min(pixelWidth ?? 0, pixelHeight ?? 0) }
}

public struct ThemePack {
    /// Display name: Info.plist of the theme if present, else the folder name.
    public let name: String
    /// Folder that contains IconBundles/ or Bundles/.
    public let rootURL: URL
    /// bundle identifier (as spelled in the theme) → variants, best first.
    /// Unreadable (corrupt) files are kept last, as a final fallback.
    public let variants: [String: [ThemeIconVariant]]

    /// bundle identifier → best file. Same shape as v1's `icons`.
    public var icons: [String: URL] { variants.compactMapValues { $0.first?.url } }
    public var bundleIDs: [String] { variants.keys.sorted() }
    public var count: Int { variants.count }
}

public enum ThemePackError: Error, Equatable {
    case notADirectory
    /// No IconBundles/ or Bundles/ folder with at least one usable icon.
    case noIcons
}

// MARK: - Parser

public enum ThemePackParser {

    /// Safety limits against pathological archives.
    public static var maxFiles = 20_000
    public static var maxDepth = 10

    /// Parse the import and return the theme with the most icons.
    public static func parse(directory: URL) throws -> ThemePack {
        let all = try parseAll(directory: directory)
        // parseAll never returns an empty array without throwing.
        return all.max { ($0.count, $1.rootURL.path) < ($1.count, $0.rootURL.path) }!
    }

    /// Parse every theme found in the import (one per folder holding
    /// IconBundles/ or Bundles/), sorted by name.
    public static func parseAll(directory: URL) throws -> [ThemePack] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
            throw ThemePackError.notADirectory
        }
        let base = directory.standardizedFileURL.resolvingSymlinksInPath()

        // root path → bundleID → variants
        var found: [String: (root: URL, icons: [String: [ThemeIconVariant]])] = [:]

        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let walker = fm.enumerator(at: base, includingPropertiesForKeys: keys,
                                         options: [.skipsHiddenFiles]) else {
            throw ThemePackError.notADirectory
        }

        var seen = 0
        for case let url as URL in walker {
            seen += 1
            if seen > maxFiles { break }
            let values = try? url.resourceValues(forKeys: Set(keys))
            let name = url.lastPathComponent

            if values?.isDirectory == true {
                if name == "__MACOSX" || walker.level > maxDepth { walker.skipDescendants() }
                continue
            }
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else { continue }
            guard !name.hasPrefix("._"), url.pathExtension.lowercased() == "png" else { continue }

            guard let hit = classify(url) else { continue }
            let variant = makeVariant(url, parsed: hit.parsed)
            var entry = found[hit.root.path] ?? (root: hit.root, icons: [:])
            entry.icons[hit.bundleID, default: []].append(variant)
            found[hit.root.path] = entry
        }

        let packs: [ThemePack] = found.values.compactMap { entry in
            let ranked = entry.icons.mapValues { $0.sorted(by: isBetter) }
            guard !ranked.isEmpty else { return nil }
            return ThemePack(name: themeName(root: entry.root, importRoot: base),
                             rootURL: entry.root, variants: ranked)
        }
        guard !packs.isEmpty else { throw ThemePackError.noIcons }
        return packs.sorted { ($0.name, $0.rootURL.path) < ($1.name, $1.rootURL.path) }
    }

    // MARK: Classification

    struct ParsedName: Equatable {
        let bundleID: String
        let scale: Int
        let isLarge: Bool
        let isPad: Bool
    }

    /// Decide whether `url` is a theme icon, and for which bundle id.
    private static func classify(_ url: URL) -> (root: URL, bundleID: String, parsed: ParsedName)? {
        let parent = url.deletingLastPathComponent()
        let parentName = parent.lastPathComponent.lowercased()
        let stem = url.deletingPathExtension().lastPathComponent

        // <root>/IconBundles/<id>.png  or  <root>/Bundles/<id>.png
        if parentName == "iconbundles" || parentName == "bundles" {
            guard let p = parseName(stem) else { return nil }
            return (parent.deletingLastPathComponent(), p.bundleID, p)
        }

        // <root>/Bundles/<id>/[App]Icon….png
        let grand = parent.deletingLastPathComponent()
        if grand.lastPathComponent.lowercased() == "bundles" {
            let folderID = parent.lastPathComponent
            guard isValidBundleID(folderID),
                  let p = parseName(stem, requireValidID: false) else { return nil }
            let lower = p.bundleID.lowercased()
            guard lower.hasPrefix("icon") || lower.hasPrefix("appicon") else { return nil }
            return (grand.deletingLastPathComponent(), folderID,
                    ParsedName(bundleID: folderID, scale: p.scale, isLarge: p.isLarge, isPad: p.isPad))
        }

        // Generic layout: <folder>/<bundleID>[-large][@Nx].png — used by Felicity and
        // many packs that have no IconBundles/ folder. The icons sit directly in a
        // named variant folder. Require a dotted bundle id so ordinary images
        // (icon.png, background.png, preview.png) aren't taken for app icons. The
        // folder holding the PNGs is the theme root, so each variant is its own pack.
        if let p = parseName(stem), p.bundleID.contains(".") {
            return (parent, p.bundleID, p)
        }
        return nil
    }

    /// "com.app-large@3x~iphone" → ("com.app", 3, large, !pad).
    /// Suffixes may come in any order; casing of the id is preserved.
    static func parseName(_ stem: String, requireValidID: Bool = true) -> ParsedName? {
        var s = stem
        var scale = 1, large = false, pad = false

        /// Removes `suffix` (case-insensitive) from the end of `s`; true if it did.
        func strip(_ suffix: String) -> Bool {
            guard let r = s.range(of: suffix, options: [.caseInsensitive, .anchored, .backwards]) else { return false }
            s.removeSubrange(r)
            return true
        }

        var changed = true
        while changed && !s.isEmpty {
            changed = false
            if strip("~ipad") { pad = true; changed = true; continue }
            if strip("~iphone") { changed = true; continue }
            if strip("-large") { large = true; changed = true; continue }
            // "@2x", "@3X"…
            if let at = s.lastIndex(of: "@") {
                let tail = Array(s[s.index(after: at)...])
                if tail.count == 2, tail[1] == "x" || tail[1] == "X",
                   let n = Int(String(tail[0])), (1...4).contains(n) {
                    s = String(s[..<at]); scale = n; changed = true
                }
            }
        }
        if requireValidID { guard isValidBundleID(s) else { return nil } }
        else { guard !s.isEmpty else { return nil } }
        return ParsedName(bundleID: s, scale: scale, isLarge: large, isPad: pad)
    }

    /// Loose check: letters, digits, ".", "-", "_"; must start with a letter or digit.
    static func isValidBundleID(_ s: String) -> Bool {
        guard let first = s.unicodeScalars.first,
              CharacterSet.alphanumerics.contains(first), s.count <= 255 else { return false }
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        return s.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    // MARK: Ranking

    private static func makeVariant(_ url: URL, parsed: ParsedName) -> ThemeIconVariant {
        var w: Int?, h: Int?
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        if let src = CGImageSourceCreateWithURL(url as CFURL, opts),
           CGImageSourceGetCount(src) > 0,
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, opts) as? [CFString: Any] {
            w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
            h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
            if (w ?? 0) <= 0 || (h ?? 0) <= 0 { w = nil; h = nil }
        }
        return ThemeIconVariant(url: url, nameScale: parsed.scale, isLarge: parsed.isLarge,
                                isPad: parsed.isPad, pixelWidth: w, pixelHeight: h)
    }

    /// Readable first; then real pixel size; then name hints; then path (deterministic).
    static func isBetter(_ a: ThemeIconVariant, _ b: ThemeIconVariant) -> Bool {
        if a.isReadable != b.isReadable { return a.isReadable }
        if a.pixelSide != b.pixelSide { return a.pixelSide > b.pixelSide }
        if a.isPad != b.isPad { return !a.isPad }
        if a.isLarge != b.isLarge { return a.isLarge }
        if a.nameScale != b.nameScale { return a.nameScale > b.nameScale }
        return a.url.path < b.url.path
    }

    // MARK: Name

    private static let nameKeys = ["ThemeName", "Name", "CFBundleDisplayName", "CFBundleName", "PackageName"]

    /// Looks for Info.plist in the theme root, then each parent up to the import
    /// folder; falls back to the root folder's name without ".theme".
    private static func themeName(root: URL, importRoot: URL) -> String {
        var dir = root.standardizedFileURL
        let stop = importRoot.standardizedFileURL.path
        while true {
            if let name = plistName(in: dir) { return name }
            if dir.path == stop || dir.path.count <= stop.count { break }
            dir = dir.deletingLastPathComponent()
        }
        let folder = root.standardizedFileURL
        var base = folder.lastPathComponent
        if ["iconbundles", "bundles"].contains(base.lowercased()) { base = folder.deletingLastPathComponent().lastPathComponent }
        let trimmed = (base as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Thème" : trimmed
    }

    private static func plistName(in dir: URL) -> String? {
        let url = dir.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: url), data.count < 1_000_000,
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        for key in nameKeys {
            if let v = (dict[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
                return String(v.prefix(80))
            }
        }
        return nil
    }
}
