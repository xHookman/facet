// SPDX-License-Identifier: GPL-3.0-only
//
//  ThemeArchive.swift
//  Unpacks an imported theme .zip into a temporary folder for ThemePackParser.
//  Extraction uses ZIPFoundation; the path-safety checks have no dependency.
//

import Foundation
#if canImport(ZIPFoundation)
import ZIPFoundation
#endif

public enum ThemeArchiveError: Error, Equatable {
    case unreadableArchive
    case unsafePath(String)
    case tooManyEntries
    case tooLarge
}

public enum ThemeArchive {

    public static var maxEntries = 10_000
    public static var maxEntryBytes: Int64 = 50 * 1024 * 1024
    public static var maxTotalBytes: Int64 = 500 * 1024 * 1024

    /// Where imports are unpacked (one UUID sub-folder per import).
    public static func importsFolder() throws -> URL {
        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
        return caches.appendingPathComponent("ThemeImports", isDirectory: true)
    }

    // MARK: Path safety (no dependency)

    /// Destination of an archive entry inside `root`, or nil when the entry would
    /// escape it ("zip slip": "../x", "a/../../x", "C:x"…) or is empty.
    /// Leading "/" is treated as relative. Backslashes are treated as separators.
    public static func safeDestination(for entryPath: String, in root: URL) -> URL? {
        let normalized = entryPath.replacingOccurrences(of: "\\", with: "/")
        var parts: [String] = []
        for comp in normalized.split(separator: "/", omittingEmptySubsequences: true) {
            if comp == "." { continue }
            if comp == ".." || comp.contains("\u{0}") { return nil }
            parts.append(String(comp))
        }
        guard let first = parts.first else { return nil }
        if first.count == 2, first.hasSuffix(":") { return nil }          // "C:"

        var url = root
        for p in parts { url.appendPathComponent(p) }
        let rootPath = root.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard url.standardizedFileURL.path.hasPrefix(prefix) else { return nil }
        return url
    }

    /// Entries the parser can use: PNGs and Info.plist, never macOS metadata.
    public static func isWanted(_ entryPath: String) -> Bool {
        let parts = entryPath.replacingOccurrences(of: "\\", with: "/").split(separator: "/")
        guard let last = parts.last else { return false }
        if parts.contains("__MACOSX") || last.hasPrefix("._") || last.hasPrefix(".") { return false }
        let lower = last.lowercased()
        return lower.hasSuffix(".png") || last == "Info.plist"
    }

    // MARK: Extraction (needs ZIPFoundation)

    #if canImport(ZIPFoundation)
    /// Unzips `zipURL` into a fresh folder and returns it, for
    /// `ThemePackParser.parse(directory:)`. Only PNGs and Info.plist are written;
    /// unsafe or unwanted entries are skipped. The folder is removed if it throws.
    public static func extract(_ zipURL: URL, into parent: URL? = nil) throws -> URL {
        let fm = FileManager.default
        let base = try parent ?? importsFolder()
        let dest = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)

        do {
            let archive: Archive
            do { archive = try Archive(url: zipURL, accessMode: .read) }
            catch { throw ThemeArchiveError.unreadableArchive }

            var count = 0
            var total: Int64 = 0
            for entry in archive {
                count += 1
                guard count <= maxEntries else { throw ThemeArchiveError.tooManyEntries }

                // Keep only PNGs and Info.plist; skip anything else before the path
                // check so one odd entry can't fail the whole import.
                guard entry.type == .file, isWanted(entry.path) else { continue }

                // Skip, don't abort, on a path that escapes the destination (zip slip).
                guard let target = safeDestination(for: entry.path, in: dest) else { continue }

                // Declared sizes can lie, but they still stop a naive zip bomb early.
                let size = Int64(entry.uncompressedSize)
                total += size
                guard size <= maxEntryBytes, total <= maxTotalBytes else { throw ThemeArchiveError.tooLarge }

                try fm.createDirectory(at: target.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                _ = try archive.extract(entry, to: target)      // CRC32 checked by default
            }
            return dest
        } catch {
            try? fm.removeItem(at: dest)
            throw error
        }
    }
    #endif

    /// Deletes every unpacked import (e.g. at launch, or after icons are applied).
    public static func purgeImports() {
        guard let folder = try? importsFolder() else { return }
        try? FileManager.default.removeItem(at: folder)
    }
}
