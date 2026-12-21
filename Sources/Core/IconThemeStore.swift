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
    // Older records only saved the requested mode, not what each layout contained.
    var replacedLayouts: [String]? = nil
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
    fileprivate func readRecords() throws -> [ThemedIconRecord] {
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

    /// Every app we can theme: the real bundle ids still on a page, plus the ones
    /// already themed (whose slots now hold a WebClip, so the scan can't see them).
    /// Without the second set, re-theming can't find apps that are already themed.
    func homeScreenBundleIDs() -> [String] {
        var ids = Set((try? scanHomeScreenApps())?.map(\.bundleID) ?? [])
        for record in loadRecords() { ids.insert(record.bundleID) }
        return Array(ids)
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
        let existed = Hotd0g.fileExists(clipDir)
        let iconPath = "\(clipDir)/icon.png"
        let infoPath = "\(clipDir)/Info.plist"
        let originalIcon = try Hotd0g.readOptional(iconPath)
        let originalInfo = try Hotd0g.readOptional(infoPath)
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

        // Each batch item commits independently. If a later step fails, undo
        // this item's assets without removing a previously installed theme.
        var committed = false
        defer {
            if !committed {
                do {
                    if existed {
                        for (path, original) in [(iconPath, originalIcon), (infoPath, originalInfo)] {
                            if let original {
                                try writeRawFile(path, data: original)
                            } else if Hotd0g.fileExists(path) {
                                try Hotd0g.remove(path)
                            }
                        }
                    } else {
                        try removeWebClipDirectory(clipDir)
                    }
                } catch {
                    log("WebClip rollback failed: \(error.localizedDescription)")
                }
            }
        }

        try writeRawFile(iconPath, data: iconPNG)
        log("wrote \(webclipID).webclip/icon.png (\(iconPNG.count)B)")

        // 3. Write Info.plist. ApplicationBundleIdentifier launches the app directly.
        // The URL key is omitted on purpose: an empty string is still a URL that iOS
        // hands to the app on launch, which some apps mishandle (error banners, a blank
        // Safari tab, or a crash). With no URL key there is nothing to hand over, and
        // the app just opens. SpringBoard accepts the clip without it.
        let info: [String: Any] = [
            "ApplicationBundleIdentifier": cleanID,
            "Title": cleanTitle,
            "FullScreen": true,
            "ClassicMode": false,
            "IconIsPrecomposed": true,
            "IconIsScreenShotBased": false,
            "RemovalDisallowed": false,
        ]
        guard let infoData = try? PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0) else {
            throw IconThemeError.io("could not encode WebClip Info.plist")
        }
        try writeRawFile(infoPath, data: infoData)
        log("wrote \(webclipID).webclip/Info.plist → \(cleanID)")

        // Make the clip readable before first unlock. The files are created with the
        // default "protected until first unlock" class, so at a cold boot SpringBoard
        // builds its icon cache before it can read icon.png and shows a grey
        // placeholder until a respring. Safari's own clips use no protection.
        setProtectionNone(clipDir)
        setProtectionNone(iconPath)
        setProtectionNone(infoPath)

        let previous = existingIndex.map { records[$0] }
        var record = ThemedIconRecord(
            id: previous?.id ?? UUID(),
            bundleID: cleanID,
            webclipID: webclipID,
            title: cleanTitle,
            hideOriginal: hideOriginal,
            createdAt: Date()
        )
        try updateLayouts(bundle: cleanID, clip: webclipID, previous: previous, hide: hideOriginal) { replaced in
            record.replacedLayouts = replaced
            if let idx = existingIndex {
                records[idx] = record
            } else {
                records.insert(record, at: 0)
            }
            try saveRecords(records)
        }
        committed = true
        saveThumbnail(iconPNG, webclipID: webclipID)
        return record
    }

    // MARK: - Restore Single / All

    func restore(_ record: ThemedIconRecord, log: (String) -> Void) throws {
        try Hotd0g.grant(libraryRoot)
        let clipDir = "\(webClipsDir)/\(record.webclipID).webclip"
        var records = try readRecords()
        guard let current = records.first(where: { $0.id == record.id && $0.webclipID == record.webclipID }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        try updateLayouts(bundle: current.bundleID, clip: current.webclipID,
                          previous: current, hide: nil)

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
        // The snapshot can predate a clean state (e.g. taken after an earlier restore
        // left hidden apps in `ignored`). Un-hide every app we hid, or restoring would
        // leave them in the App Library with their WebClips gone.
        let hidden = Set(records.map(\.bundleID))
        func unhidden(_ data: Data, at url: URL) throws -> Data {
            var layout = try StoredFile.dictionary(data, at: url)
            for id in hidden { setIgnored(&layout, id: id, present: false) }
            return try PropertyListSerialization.data(fromPropertyList: layout, format: .binary, options: 0)
        }
        let primaryOut = try unhidden(primary, at: iconStateBackupURL)
        let desiredOut = try desired.map { try unhidden($0, at: desiredIconStateBackupURL) }
        try writeRawFile(iconStatePath, data: primaryOut)
        log("restored original IconState.plist")
        if let desiredOut {
            try writeRawFile(desiredIconStatePath, data: desiredOut)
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
            guard let data = try Hotd0g.readOptional(path) else {
                if path == iconStatePath {
                    throw CocoaError(.fileReadNoSuchFile)
                }
                continue
            }
            result.append((path, data, try StoredFile.dictionary(data, at: url)))
        }
        return result
    }

    /// A nil mode removes only the managed clip, preserving later user edits.
    private func updateLayouts(
        bundle: String, clip: String, previous: ThemedIconRecord?, hide: Bool?,
        commit: ([String]) throws -> Void = { _ in }
    ) throws {
        var replaced: [String] = []
        var writes: [(path: String, original: Data, edited: Data)] = []
        for (path, original, layout) in try layouts() {
            let name = (path as NSString).lastPathComponent
            let displaced: Bool
            if let known = previous?.replacedLayouts {
                displaced = known.contains(name)
            } else if previous?.hideOriginal == true {
                // Infer legacy placement from the snapshot only if it exists.
                let url = backupsDir.appendingPathComponent(name)
                if let bytes = try Hotd0g.readOptional(url.path) {
                    displaced = IconLayout.contains(bundle, in: try StoredFile.dictionary(bytes, at: url))
                } else {
                    displaced = true
                }
            } else {
                displaced = false
            }
            var edited = layout
            if IconLayout.update(&edited, bundle: bundle, clip: clip,
                                 wasReplaced: displaced, hideOriginal: hide) {
                replaced.append(name)
            }
            // SpringBoard re-adds any installed app that is on no page and not in the
            // root `ignored` list, which otherwise brings a hidden original back on a
            // new page after a respring. List it in `ignored` while hidden; drop it
            // when restoring (hide == nil) or when the original stays visible.
            setIgnored(&edited, id: bundle, present: hide == true)
            let bytes = try PropertyListSerialization.data(fromPropertyList: edited, format: .binary, options: 0)
            guard bytes.starts(with: Data("bplist00".utf8)),
                  let verified = try? StoredFile.dictionary(bytes, at: URL(fileURLWithPath: path)),
                  let lists = verified["iconLists"] as? [Any], !lists.isEmpty else {
                throw IconThemeError.io("IconState preflight check rejected malformed layout")
            }
            writes.append((path, original, bytes))
        }
        // Keep both layouts recoverable until the record has also been saved.
        var attempted = 0
        do {
            for write in writes {
                attempted += 1
                try writeRawFile(write.path, data: write.edited)
            }
            try commit(replaced)
        } catch {
            for write in writes.prefix(attempted).reversed() {
                try? writeRawFile(write.path, data: write.original)
            }
            throw error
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

    // MARK: - Low-level File Helpers

    private func ensureDirectory(_ path: String) throws {
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue { return }
        if mkdir(path, 0o755) != 0, errno != EEXIST {
            throw IconThemeError.io("mkdir \(path): \(String(cString: strerror(errno)))")
        }
    }

    /// Best-effort: drop data protection so the file is readable before first unlock.
    /// If the sandbox refuses, the icon just stays grey until a respring (as before).
    private func setProtectionNone(_ path: String) {
        try? fm.setAttributes([.protectionKey: FileProtectionType.none], ofItemAtPath: path)
    }

    private func writeRawFile(_ path: String, data: Data) throws {
        do {
            try Hotd0g.writeVerified(path, data, creating: true)
        } catch {
            throw IconThemeError.io("\((path as NSString).lastPathComponent): \(error.localizedDescription)")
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

    static func friendlyName(for bundleID: String) -> String {
        let known: [String: String] = [
            "com.tencent.xin": "WeChat · 微信",
            "com.tencent.mqq": "QQ",
            "com.alipay.iphoneclient": "Alipay · 支付宝",
            "com.ss.iphone.ugc.Aweme": "Douyin · 抖音",
            "com.zhiliaoapp.musically": "TikTok",
            "com.xingin.discover": "Xiaohongshu · 小红书",
            "tv.danmaku.bilianime": "Bilibili · 哔哩哔哩",
            "com.taobao.taobao4iphone": "Taobao · 淘宝",
            "com.360buy.jdmobile": "JD · 京东",
            "com.sina.weibo": "Weibo · 微博",
            "com.netease.cloudmusic": "NetEase Music · 网易云音乐",
            "com.tencent.QQMusic": "QQ Music · QQ音乐",
            "com.autonavi.amap": "Amap · 高德地图",
            "com.baidu.map": "Baidu Maps · 百度地图",
            "ph.telegra.Telegraph": "Telegram",
            "com.atebits.Tweetie2": "X",
            "com.burbn.instagram": "Instagram",
            "com.google.ios.youtube": "YouTube",
            "com.apple.Preferences": "Settings · 设置",
            "com.apple.mobilephone": "Phone · 电话",
            "com.apple.MobileSMS": "Messages · 信息",
            "com.apple.mobilesafari": "Safari",
            "com.apple.mobileslideshow": "Photos · 照片",
            "com.apple.camera": "Camera · 相机",
            "com.apple.Music": "Music · 音乐",
            "com.apple.AppStore": "App Store",
            "com.apple.Passbook": "Wallet · 钱包",
            "com.apple.mobilemail": "Mail · 邮件",
            "com.apple.mobilenotes": "Notes · 备忘录",
            "com.apple.mobilecal": "Calendar · 日历",
            "com.apple.mobiletimer": "Clock · 时钟",
            "com.apple.weather": "Weather · 天气",
            "com.apple.Maps": "Maps · 地图",
            "com.apple.DocumentsApp": "Files · 文件",
            "com.apple.shortcuts": "Shortcuts · 快捷指令",
            "com.apple.calculator": "Calculator · 计算器",
            "com.apple.Health": "Health · 健康",
            "com.apple.facetime": "FaceTime",
        ]
        if let name = known[bundleID] {
            // The curated entries are bilingual ("Photos · 照片"); keep the Latin part
            // so labels aren't a mix of scripts.
            return name.components(separatedBy: " · ").first?
                .trimmingCharacters(in: .whitespaces) ?? name
        }
        // Everything outside the curated table: App Store name (when resolved),
        // Apple's built-in apps, then a readable bundle-id fallback.
        return AppName.name(for: bundleID)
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
        let icon = IconImport(id: bundleID, title: title, png: iconPNG)
        await applyBatch([icon], hideOriginal: hideOriginal)
    }

    /// Serialize writes to the same layouts. Stop on failure and keep earlier records restorable.
    func applyBatch(_ icons: [IconImport], hideOriginal: Bool) async {
        guard !busy, !icons.isEmpty else { return }
        busy = true
        log = []
        offerRespring = false
        busyTitle = L("Applying custom icons…")
        let collector = LineCollector(tag: "icons")
        let items = icons.map { (id: $0.id, title: $0.title, png: $0.png) }
        let outcome = await Task.detached(priority: .userInitiated) {
            IconThemeStore.shared.applyIcons(items, hideOriginal: hideOriginal,
                                             log: { collector.add($0) })
        }.value
        await refreshApps()
        busy = false
        log = collector.snapshot
        offerRespring = outcome.applied > 0
        var message = "\(outcome.applied) " + L("icon(s) applied.")
        if !outcome.failed.isEmpty { message += " \(outcome.failed.count) " + L("skipped.") }
        message += " " + L("Refresh SpringBoard to see them.")
        alertMessage = message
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

    func restoreAll(originalLayout: Bool = true) async {
        guard !busy else { return }
        busy = true
        busyTitle = L("Restoring…")
        log = []
        let collector = LineCollector(tag: "icons")
        let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let store = IconThemeStore.shared
                if originalLayout {
                    try store.restoreAll(log: { collector.add($0) })
                } else {
                    for record in try store.readRecords() {
                        try store.restore(record, log: { collector.add($0) })
                    }
                }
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
            if originalLayout {
                alertMessage = L("All custom icons removed and original layout restored. Refresh SpringBoard to apply.")
            } else {
                alertMessage = L("Custom icons removed. Refresh SpringBoard to apply.")
            }
        case .failure(let error):
            offerRespring = false
            alertMessage = L("Failed: ") + error.localizedDescription
        }
    }
}
