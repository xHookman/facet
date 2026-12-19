// SPDX-License-Identifier: GPL-3.0-only
//
//  IconThemeStore.swift
//  Custom app icons via WebClips (`ApplicationBundleIdentifier`) + automatic
//  in-place swap in SpringBoard's `IconState.plist` so the original app icon
//  moves to the App Library automatically on NeoSpring respring.
//

import Foundation
import UIKit
import Darwin

enum IconThemeError: LocalizedError {
    case invalidInput(String)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .invalidInput(let s): return s
        case .io(let s): return L("Read/write failed: ") + s
        }
    }
}

struct HomeScreenApp: Identifiable, Hashable {
    let bundleID: String
    let displayName: String

    var id: String { bundleID }
}

struct ThemedIconRecord: Identifiable, Codable, Equatable {
    let id: UUID
    let bundleID: String
    let webclipID: String
    let title: String
    let hideOriginal: Bool
    let createdAt: Date
}

final class IconThemeStore {
    static let shared = IconThemeStore()

    private let fm = FileManager.default
    private let libraryRoot = "/private/var/mobile/Library"
    private let webClipsDir = "/private/var/mobile/Library/WebClips"
    private let iconStatePath = "/private/var/mobile/Library/SpringBoard/IconState.plist"
    private let desiredIconStatePath = "/private/var/mobile/Library/SpringBoard/DesiredIconState.plist"

    private let inPlaceBasePath = "/private/var/mobile/Library/SpringBoard/.facet-icontheme"

    private var legacyBaseDir: URL {
        fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Facet/IconTheme", isDirectory: true)
    }

    private var baseDir: URL {
        URL(fileURLWithPath: inPlaceBasePath, isDirectory: true)
    }

    private var backupsDir: URL {
        baseDir.appendingPathComponent("Backups", isDirectory: true)
    }

    private var thumbnailsDir: URL {
        baseDir.appendingPathComponent("Thumbnails", isDirectory: true)
    }

    private var recordsURL: URL {
        baseDir.appendingPathComponent("records.json")
    }

    private var iconStateBackupURL: URL {
        backupsDir.appendingPathComponent("IconState.plist")
    }

    private var desiredIconStateBackupURL: URL {
        backupsDir.appendingPathComponent("DesiredIconState.plist")
    }

    private func migrateLegacyIfNeeded() {
        guard fm.fileExists(atPath: legacyBaseDir.path) else { return }
        try? Hotd0g.grant(libraryRoot)
        try? Hotd0g.ensureDirectory(backupsDir.path)
        try? Hotd0g.ensureDirectory(thumbnailsDir.path)
        let pairs: [(URL, String)] = [
            (legacyBaseDir.appendingPathComponent("records.json"), recordsURL.path),
            (legacyBaseDir.appendingPathComponent("Backups/IconState.plist"), iconStateBackupURL.path),
            (legacyBaseDir.appendingPathComponent("Backups/DesiredIconState.plist"), desiredIconStateBackupURL.path),
        ]
        for (src, dst) in pairs where fm.fileExists(atPath: src.path) {
            if !Hotd0g.fileExists(dst), let data = try? Data(contentsOf: src) {
                try? Hotd0g.writeCreating(dst, data)
            }
            if Hotd0g.fileExists(dst) {
                try? fm.removeItem(at: src)
            }
        }
        let legacyThumbs = legacyBaseDir.appendingPathComponent("Thumbnails", isDirectory: true)
        if let items = try? fm.contentsOfDirectory(at: legacyThumbs, includingPropertiesForKeys: nil) {
            for item in items {
                let dst = thumbnailsDir.appendingPathComponent(item.lastPathComponent).path
                if !Hotd0g.fileExists(dst), let data = try? Data(contentsOf: item) {
                    try? Hotd0g.writeCreating(dst, data)
                }
                if Hotd0g.fileExists(dst) {
                    try? fm.removeItem(at: item)
                }
            }
        }
    }

    var hasLayoutBackup: Bool {
        migrateLegacyIfNeeded()
        return Hotd0g.fileExists(iconStateBackupURL.path)
    }

    var backupDate: Date? {
        migrateLegacyIfNeeded()
        return Hotd0g.modificationDate(iconStateBackupURL.path)
    }

    // MARK: - Records & Thumbnails

    func loadRecords() -> [ThemedIconRecord] {
        (try? readRecords()) ?? []
    }

    /// A failed read must never turn into an empty list during a mutation.
    private func readRecords() throws -> [ThemedIconRecord] {
        migrateLegacyIfNeeded()
        guard let data = try Hotd0g.readOptional(recordsURL.path) else {
            return []
        }
        let list = try JSONDecoder().decode([ThemedIconRecord].self, from: data)
        guard list.allSatisfy({ !$0.webclipID.isEmpty && !$0.webclipID.contains("/") }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return list.sorted { $0.createdAt > $1.createdAt }
    }

    private func saveRecords(_ records: [ThemedIconRecord]) throws {
        try Hotd0g.ensureDirectory(baseDir.path)
        let data = try JSONEncoder().encode(records)
        try Hotd0g.writeCreating(recordsURL.path, data)
    }

    func thumbnailData(for record: ThemedIconRecord) -> Data? {
        migrateLegacyIfNeeded()
        let url = thumbnailsDir.appendingPathComponent("\(record.webclipID).png")
        if let thumb = (try? Hotd0g.readOptional(url.path)) ?? nil {
            return thumb
        }
        let clipIcon = "\(webClipsDir)/\(record.webclipID).webclip/icon.png"
        return (try? Hotd0g.readOptional(clipIcon)) ?? nil
    }

    private func saveThumbnail(_ pngData: Data, webclipID: String) {
        try? Hotd0g.ensureDirectory(thumbnailsDir.path)
        let url = thumbnailsDir.appendingPathComponent("\(webclipID).png")
        try? Hotd0g.writeCreating(url.path, pngData)
    }

    private func removeThumbnail(webclipID: String) {
        let url = thumbnailsDir.appendingPathComponent("\(webclipID).png")
        try? Hotd0g.remove(url.path)
    }

    // MARK: - Scan Home Screen Apps from IconState.plist

    func scanHomeScreenApps() throws -> [HomeScreenApp] {
        try Hotd0g.grant(libraryRoot)
        guard let data = fm.contents(atPath: iconStatePath),
              let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = obj as? [String: Any] else {
            throw IconThemeError.io("IconState.plist could not be read")
        }
        var found: [String] = []
        var seen = Set<String>()

        func collect(_ value: Any?) {
            if let str = value as? String {
                // Skip WebClip 32-hex IDs; keep standard reverse-DNS bundle IDs.
                if str.contains("."), seen.insert(str).inserted {
                    found.append(str)
                }
            } else if let arr = value as? [Any] {
                for item in arr { collect(item) }
            } else if let d = value as? [String: Any] {
                if let sub = d["iconLists"] { collect(sub) }
            }
        }

        collect(dict["buttonBar"])
        collect(dict["iconLists"])

        return found.map { id in
            HomeScreenApp(bundleID: id, displayName: Self.friendlyName(for: id))
        }
    }

    // MARK: - Apply Custom Icon

    func apply(bundleID: String, title: String, iconPNG: Data, hideOriginal: Bool,
               log: (String) -> Void) throws -> ThemedIconRecord {
        let cleanID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty, cleanID.contains(".") else {
            throw IconThemeError.invalidInput(L("Enter a valid Bundle ID (for example com.tencent.xin)."))
        }
        guard !cleanTitle.isEmpty else {
            throw IconThemeError.invalidInput(L("Enter a display name for the icon."))
        }

        try Hotd0g.grant(libraryRoot)
        try backupIconStateIfNeeded(log)

        // Reuse existing webclip if this bundleID was already themed.
        var records = try readRecords()
        let existingIndex = records.firstIndex { $0.bundleID == cleanID }
        let webclipID = existingIndex.map { records[$0].webclipID }
            ?? UUID().uuidString.replacingOccurrences(of: "-", with: "")

        // 1. Grant /private/var/mobile/Library/WebClips directly (if it exists) before mkdir
        try ensureDirectory(webClipsDir)
        do {
            try Hotd0g.grant(webClipsDir)
            log("granted \(webClipsDir)")
        } catch {
            log("direct WebClips grant failed (\(error.localizedDescription)), using Library lease")
        }
        let clipDir = "\(webClipsDir)/\(webclipID).webclip"
        do {
            try ensureDirectory(clipDir)
        } catch {
            var st = stat()
            if stat(webClipsDir, &st) == 0 {
                log(String(format: "WebClips stat: uid=%d gid=%d mode=%o flags=0x%x",
                           st.st_uid, st.st_gid, st.st_mode & 0o7777, st.st_flags))
            }
            throw error
        }

        // 2. Write icon.png
        let iconPath = "\(clipDir)/icon.png"
        try writeRawFile(iconPath, data: iconPNG)
        log("wrote \(webclipID).webclip/icon.png (\(iconPNG.count)B)")

        // SpringBoard launches the app from ApplicationBundleIdentifier. A WebClip
        // still needs a URL, which it hands to the app on launch: a real web address
        // bounces to Safari and a made-up scheme makes some apps try to parse it, so
        // we leave it empty — nothing to open, the app just comes to the front.
        let info: [String: Any] = [
            "ApplicationBundleIdentifier": cleanID,
            "Title": cleanTitle,
            "FullScreen": true,
            "ClassicMode": false,
            "IconIsPrecomposed": true,
            "IconIsScreenShotBased": false,
            "RemovalDisallowed": false,
            "URL": "",
        ]
        guard let infoData = try? PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0) else {
            throw IconThemeError.io("could not encode WebClip Info.plist")
        }
        try writeRawFile("\(clipDir)/Info.plist", data: infoData)
        log("wrote \(webclipID).webclip/Info.plist → \(cleanID)")

        // 4. Update IconState.plist (+ DesiredIconState.plist if present)
        if hideOriginal {
            let swapped = try swapInIconState(from: cleanID, to: webclipID, appendIfMissing: true,
                                              ignore: cleanID, log: log)
            log(swapped ? "replaced \(cleanID) in place with \(webclipID)" : "added \(webclipID) to home screen")
        } else {
            _ = try appendToIconStateIfAbsent(webclipID, log: log)
            log("added \(webclipID) to home screen (kept original)")
        }

        let record = ThemedIconRecord(
            id: existingIndex.map { records[$0].id } ?? UUID(),
            bundleID: cleanID,
            webclipID: webclipID,
            title: cleanTitle,
            hideOriginal: hideOriginal,
            createdAt: Date()
        )
        if let idx = existingIndex {
            records[idx] = record
        } else {
            records.insert(record, at: 0)
        }
        try saveRecords(records)
        saveThumbnail(iconPNG, webclipID: webclipID)
        return record
    }

    // MARK: - Restore Single / All

    func restore(_ record: ThemedIconRecord, log: (String) -> Void) throws {
        try Hotd0g.grant(libraryRoot)
        let clipDir = "\(webClipsDir)/\(record.webclipID).webclip"
        var records = try readRecords()
        guard records.contains(where: { $0.id == record.id && $0.webclipID == record.webclipID }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }

        if record.hideOriginal {
            _ = try swapInIconState(from: record.webclipID, to: record.bundleID, appendIfMissing: false,
                                    unignore: record.bundleID, log: log)
            log("restored \(record.bundleID) in IconState.plist")
        } else {
            try removeFromIconState(record.webclipID, log: log)
            log("removed \(record.webclipID) from IconState.plist")
        }

        try removeWebClipDirectory(clipDir)
        log("removed \(record.webclipID).webclip")
        records.removeAll { $0.id == record.id }
        try saveRecords(records)
        removeThumbnail(webclipID: record.webclipID)
    }

    func restoreAll(log: (String) -> Void) throws {
        try Hotd0g.grant(libraryRoot)
        migrateLegacyIfNeeded()
        let records = try readRecords()
        // Validate both snapshots before deleting any clips or their recovery records.
        guard let primary = try Hotd0g.readOptional(iconStateBackupURL.path) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let desired = try Hotd0g.readOptional(desiredIconStateBackupURL.path)
        _ = try StoredFile.dictionary(primary, at: iconStateBackupURL)
        if let desired {
            _ = try StoredFile.dictionary(desired, at: desiredIconStateBackupURL)
        }
        try writeRawFile(iconStatePath, data: primary)
        log("restored original IconState.plist")
        if let desired {
            try writeRawFile(desiredIconStatePath, data: desired)
            log("restored original DesiredIconState.plist")
        }

        for rec in records {
            try removeWebClipDirectory("\(webClipsDir)/\(rec.webclipID).webclip")
            removeThumbnail(webclipID: rec.webclipID)
        }
        log("removed \(records.count) WebClip(s)")
        try saveRecords([])
        try? Hotd0g.remove(iconStateBackupURL.path)
        try? Hotd0g.remove(desiredIconStateBackupURL.path)
    }

    // MARK: - IconState.plist Helpers

    private func backupIconStateIfNeeded(_ log: (String) -> Void) throws {
        migrateLegacyIfNeeded()
        try Hotd0g.ensureDirectory(backupsDir.path)
        for (path, data, _) in try layouts() {
            let url = path == iconStatePath ? iconStateBackupURL : desiredIconStateBackupURL
            if let saved = try Hotd0g.readOptional(url.path) {
                _ = try StoredFile.dictionary(saved, at: url)
                continue
            }
            try Hotd0g.writeCreating(url.path, data)
            log("backed up \(url.lastPathComponent) (\(data.count)B)")
        }
    }

    /// Only the secondary layout may be absent. Decode both before any edits.
    private func layouts() throws -> [(String, Data, [String: Any])] {
        var result: [(String, Data, [String: Any])] = []
        for path in [iconStatePath, desiredIconStatePath] {
            let url = URL(fileURLWithPath: path)
            guard let data = try StoredFile.readIfPresent(url) else {
                if path == iconStatePath {
                    throw CocoaError(.fileReadNoSuchFile)
                }
                continue
            }
            result.append((path, data, try StoredFile.dictionary(data, at: url)))
        }
        return result
    }

    /// Swap one identifier for another across the layout. `ignore`, if set, is added
    /// to the root `ignored` list; `unignore`, if set, is removed from it. SpringBoard
    /// re-adds any installed app that is neither on a page nor in `ignored`, so a
    /// hidden original must be listed there to stay in the App Library only.
    private func swapInIconState(from oldID: String, to newID: String,
                                 appendIfMissing: Bool,
                                 ignore: String? = nil, unignore: String? = nil,
                                 log: (String) -> Void) throws -> Bool {
        var swappedPrimary = false
        for (path, _, layout) in try layouts() {
            var dict = layout

            var replaced = false
            if let bar = dict["buttonBar"] {
                dict["buttonBar"] = replaceValue(bar, from: oldID, to: newID, replaced: &replaced)
            }
            if let lists = dict["iconLists"] {
                dict["iconLists"] = replaceValue(lists, from: oldID, to: newID, replaced: &replaced)
            }

            if let ignore { setIgnored(&dict, id: ignore, present: true) }
            if let unignore { setIgnored(&dict, id: unignore, present: false) }

            if !replaced && appendIfMissing && !containsIdentifier(dict, id: newID) {
                var pages = (dict["iconLists"] as? [Any]) ?? []
                if var lastPage = pages.last as? [Any] {
                    lastPage.append(newID)
                    pages[pages.count - 1] = lastPage
                } else {
                    pages.append([newID])
                }
                dict["iconLists"] = pages
            }

            guard let encoded = try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0) else {
                throw IconThemeError.io("could not encode \((path as NSString).lastPathComponent)")
            }
            try writeRawFile(path, data: encoded)
            if path == iconStatePath { swappedPrimary = replaced }
        }
        return swappedPrimary
    }

    private func appendToIconStateIfAbsent(_ newID: String, log: (String) -> Void) throws -> Bool {
        for (path, _, layout) in try layouts() {
            var dict = layout
            if containsIdentifier(dict, id: newID) { continue }
            var pages = (dict["iconLists"] as? [Any]) ?? []
            if var lastPage = pages.last as? [Any] {
                lastPage.append(newID)
                pages[pages.count - 1] = lastPage
            } else {
                pages.append([newID])
            }
            dict["iconLists"] = pages
            guard let encoded = try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0) else {
                throw IconThemeError.io("could not encode \((path as NSString).lastPathComponent)")
            }
            try writeRawFile(path, data: encoded)
        }
        return true
    }

    private func removeFromIconState(_ targetID: String, log: (String) -> Void) throws {
        for (path, _, layout) in try layouts() {
            var dict = layout
            if let bar = dict["buttonBar"] {
                dict["buttonBar"] = removeValue(bar, target: targetID)
            }
            if let lists = dict["iconLists"] {
                dict["iconLists"] = removeValue(lists, target: targetID)
            }
            let encoded = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
            try writeRawFile(path, data: encoded)
        }
    }

    /// Add or remove `id` in the root `ignored` list (apps kept off the Home Screen,
    /// in the App Library only). Entries are usually bundle-id strings, but some
    /// layouts wrap them in a dict keyed by an identifier field, so match either.
    private func setIgnored(_ dict: inout [String: Any], id: String, present: Bool) {
        var ignored = (dict["ignored"] as? [Any]) ?? []
        let has = ignored.contains { ignoredID($0) == id }
        if present, !has {
            if let template = ignored.first as? [String: Any],
               let key = template.keys.first(where: { $0.lowercased().contains("identifier") }) {
                ignored.append([key: id])
            } else {
                ignored.append(id)
            }
        } else if !present, has {
            ignored.removeAll { ignoredID($0) == id }
        }
        dict["ignored"] = ignored
    }

    private func ignoredID(_ entry: Any) -> String? {
        if let s = entry as? String { return s }
        if let d = entry as? [String: Any] {
            for (k, v) in d where k.lowercased().contains("identifier") {
                if let s = v as? String { return s }
            }
        }
        return nil
    }

    private func replaceValue(_ value: Any, from oldID: String, to newID: String, replaced: inout Bool) -> Any {
        if let str = value as? String {
            if str == oldID {
                replaced = true
                return newID
            }
            return str
        }
        if let arr = value as? [Any] {
            return arr.map { replaceValue($0, from: oldID, to: newID, replaced: &replaced) }
        }
        if var d = value as? [String: Any], let sub = d["iconLists"] {
            d["iconLists"] = replaceValue(sub, from: oldID, to: newID, replaced: &replaced)
            return d
        }
        return value
    }

    private func removeValue(_ value: Any, target: String) -> Any {
        if let arr = value as? [Any] {
            return arr.compactMap { item -> Any? in
                if let str = item as? String, str == target { return nil }
                return removeValue(item, target: target)
            }
        }
        if var d = value as? [String: Any], let sub = d["iconLists"] {
            d["iconLists"] = removeValue(sub, target: target)
            return d
        }
        return value
    }

    private func containsIdentifier(_ value: Any, id: String) -> Bool {
        if let str = value as? String { return str == id }
        if let arr = value as? [Any] { return arr.contains { containsIdentifier($0, id: id) } }
        if let d = value as? [String: Any] {
            return d.values.contains { containsIdentifier($0, id: id) }
        }
        return false
    }

    // MARK: - Low-level File Helpers

    private func ensureDirectory(_ path: String) throws {
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue { return }
        if mkdir(path, 0o755) != 0, errno != EEXIST {
            throw IconThemeError.io("mkdir \(path): \(String(cString: strerror(errno)))")
        }
    }

    private func writeRawFile(_ path: String, data: Data) throws {
        let fd = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        guard fd >= 0 else {
            throw IconThemeError.io("\((path as NSString).lastPathComponent): \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        var ok = true
        data.withUnsafeBytes { raw in
            var remaining = raw.count
            var base = raw.baseAddress
            while remaining > 0 {
                let n = Darwin.write(fd, base, remaining)
                if n <= 0 { ok = false; break }
                remaining -= n
                base = base?.advanced(by: n)
            }
        }
        if !ok || fsync(fd) != 0 {
            throw IconThemeError.io("write \((path as NSString).lastPathComponent): \(String(cString: strerror(errno)))")
        }
    }

    private func removeWebClipDirectory(_ dir: String) throws {
        guard fm.fileExists(atPath: dir) else {
            // A prior attempt may have removed this clip before saving the records.
            return
        }
        // The WebClips directory lives under /var/mobile/Library, so deletion must go through
        // hotd0g (which grants the parent and unlinks); plain FileManager here is EPERM ("no access").
        try? Hotd0g.grant(webClipsDir)
        Hotd0g.removeDirectoryRecursive(dir)
        if fm.fileExists(atPath: dir) {
            throw IconThemeError.io("could not remove \((dir as NSString).lastPathComponent)")
        }
    }

    // MARK: - Friendly App Name Lookup

    /// The app's user-facing name for an icon label. Resolved by `AppName`: a cached
    /// App Store name, a built-in Apple app name, or a readable bundle-id fallback.
    /// Call `AppName.resolve(_:)` first (off the main thread) to fill the cache.
    static func friendlyName(for bundleID: String) -> String {
        AppName.name(for: bundleID)
    }
}

@MainActor
final class IconThemeModel: ObservableObject {
    @Published var records: [ThemedIconRecord] = []
    @Published var homeApps: [HomeScreenApp] = []
    @Published var busy = false
    @Published var busyTitle = ""
    @Published var log: [String] = []
    @Published var alertMessage: String?
    @Published var offerRespring = false

    var hasLayoutBackup: Bool { IconThemeStore.shared.hasLayoutBackup }
    var backupDate: Date? { IconThemeStore.shared.backupDate }

    init() {
        records = IconThemeStore.shared.loadRecords()
    }

    func refreshApps() async {
        let apps: [HomeScreenApp] = await Task.detached(priority: .userInitiated) {
            (try? IconThemeStore.shared.scanHomeScreenApps()) ?? []
        }.value
        homeApps = apps
        records = IconThemeStore.shared.loadRecords()
    }

    func apply(bundleID: String, title: String, iconPNG: Data, hideOriginal: Bool) async {
        guard !busy else { return }
        busy = true
        busyTitle = L("Applying custom icon…")
        log = []
        let collector = LineCollector(tag: "icons")
        let result: Result<ThemedIconRecord, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let rec = try IconThemeStore.shared.apply(
                    bundleID: bundleID, title: title, iconPNG: iconPNG,
                    hideOriginal: hideOriginal, log: { collector.add($0) }
                )
                return .success(rec)
            } catch {
                collector.add("[Err] \(error.localizedDescription)")
                return .failure(error)
            }
        }.value
        busy = false
        log = collector.snapshot
        records = IconThemeStore.shared.loadRecords()
        switch result {
        case .success:
            offerRespring = true
            alertMessage = L("Custom icon applied. Refresh SpringBoard to see it on your Home Screen.")
        case .failure(let error):
            offerRespring = false
            alertMessage = L("Failed: ") + error.localizedDescription
        }
    }

    func restore(_ record: ThemedIconRecord) async {
        guard !busy else { return }
        busy = true
        busyTitle = L("Restoring…")
        log = []
        let collector = LineCollector(tag: "icons")
        let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            do {
                try IconThemeStore.shared.restore(record, log: { collector.add($0) })
                return .success(())
            } catch {
                collector.add("[Err] \(error.localizedDescription)")
                return .failure(error)
            }
        }.value
        busy = false
        log = collector.snapshot
        records = IconThemeStore.shared.loadRecords()
        switch result {
        case .success:
            offerRespring = true
            alertMessage = L("Original app icon restored. Refresh SpringBoard to apply.")
        case .failure(let error):
            offerRespring = false
            alertMessage = L("Failed: ") + error.localizedDescription
        }
    }

    func restoreAll() async {
        guard !busy else { return }
        busy = true
        busyTitle = L("Restoring…")
        log = []
        let collector = LineCollector(tag: "icons")
        let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            do {
                try IconThemeStore.shared.restoreAll(log: { collector.add($0) })
                return .success(())
            } catch {
                collector.add("[Err] \(error.localizedDescription)")
                return .failure(error)
            }
        }.value
        busy = false
        log = collector.snapshot
        records = IconThemeStore.shared.loadRecords()
        switch result {
        case .success:
            offerRespring = true
            alertMessage = L("All custom icons removed and original layout restored. Refresh SpringBoard to apply.")
        case .failure(let error):
            offerRespring = false
            alertMessage = L("Failed: ") + error.localizedDescription
        }
    }
}
