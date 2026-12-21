// SPDX-License-Identifier: GPL-3.0-only
//
//  HomeOrganizerStore.swift
//  AI & local Home Screen layout organizer directly over SpringBoard's
//  IconState.plist via hotd0g (no pairing file or VPN tunnel needed).
//  All backups & snapshots live in-place under SpringBoard/.facet-organizer
//  so they survive deleting and reinstalling Facet.
//  Prompt architecture & conservation checks inspired by Baby (ios151/Scripting).
//

import Foundation
import SwiftUI

enum HomeOrganizerError: LocalizedError {
    case io(String)
    case api(String)
    case conservation(String)

    var errorDescription: String? {
        switch self {
        case .io(let s): return s
        case .api(let s): return s
        case .conservation(let s): return s
        }
    }
}

enum HomePageSlot: Hashable {
    case app
    case folder(Int)
    case widget(Int) // approximate cell span (4 for small, 8 for medium, 16 for large)
}

struct HomePageSummary: Identifiable, Hashable {
    let index: Int // 0-based page index
    let looseApps: [HomeScreenApp]
    let folderCount: Int
    let folderAppCount: Int
    let widgetCount: Int
    let slots: [HomePageSlot]

    var id: Int { index }
    var totalApps: Int { looseApps.count + folderAppCount }
    /// Icons actually occupying the grid (a folder is one icon, not its contents).
    var iconCount: Int { looseApps.count + folderCount + widgetCount }
}

struct OrganizerFolderPlan: Identifiable, Hashable {
    let id = UUID()
    var name: String
    var apps: [HomeScreenApp]
}

enum OrganizerActionKind: String {
    case group
    case sort
    case dissolve
    case none
}

struct OrganizerPlan: Identifiable {
    let id = UUID()
    let action: OrganizerActionKind
    let descending: Bool
    /// Set to true whenever the AI saw apps inside existing folders. The old
    /// folders must be dissolved before the plan is applied, otherwise those
    /// apps are not in the working pool and the plan silently loses them.
    var dissolveFolders: Bool
    let selectedPages: [Int]
    let folders: [OrganizerFolderPlan]
    let remainingLoose: [HomeScreenApp]
    let summaryText: String
    /// For `.sort` plans: order by name (default) or by icon colour.
    var sortKey: OrganizerSortKey = .name
}

struct OrganizerChatMessage: Identifiable {
    let id = UUID()
    let isUser: Bool
    var text: String
    var reasoning: String?
    var plan: OrganizerPlan?
    /// Seconds the model spent in reasoning, for the "Thought for Ns" label.
    var thinkingSeconds: Int = 0
    /// A failed turn, rendered with a warning glyph instead of an emoji.
    var isError: Bool = false
    /// Quick-reply options the model offered; tapping one sends it as the next turn.
    var options: [String] = []
    /// Preview layout computed once when the message arrives, so the chat never re-packs 200+
    /// apps on every redraw (which froze the UI during streaming).
    var previewPages: [HomePageSummary] = []
}

struct LayoutSnapshot: Identifiable, Codable, Equatable {
    let id: UUID
    let name: String
    let createdAt: Date
    let pageCount: Int
    let appCount: Int
    var isAuto: Bool

    init(id: UUID, name: String, createdAt: Date, pageCount: Int, appCount: Int, isAuto: Bool = false) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.pageCount = pageCount
        self.appCount = appCount
        self.isAuto = isAuto
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        pageCount = try c.decode(Int.self, forKey: .pageCount)
        appCount = try c.decode(Int.self, forKey: .appCount)
        isAuto = try c.decodeIfPresent(Bool.self, forKey: .isAuto) ?? false
    }
}

struct OrganizerAPIHeader: Codable, Equatable, Identifiable {
    var id: UUID
    var name: String
    var value: String
    var enabled: Bool

    init(id: UUID = UUID(), name: String = "", value: String = "", enabled: Bool = true) {
        self.id = id
        self.name = name
        self.value = value
        self.enabled = enabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        value = try c.decodeIfPresent(String.self, forKey: .value) ?? ""
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }
}

struct OrganizerAPIConfig: Codable, Equatable {
    var baseURL: String = "https://api.openai.com/v1"
    var apiKey: String = ""
    var model: String = "gpt-4o-mini"
    var stylePrompt: String = HomeOrganizerStore.defaultStylePrompt

    // MARK: Advanced settings

    /// Extra request headers (e.g. `x-opencode-session`, `User-Agent`). Applied after the built-in
    /// `Authorization` / `Content-Type` headers, so a header with the same name overrides the default.
    var customHeaders: [OrganizerAPIHeader] = []
    /// Request timeout in seconds (clamped to 5...600 when used).
    var timeoutSeconds: Int = 150
    /// When false the request asks for `stream: false` and parses a single JSON response.
    var streamEnabled: Bool = true
    /// Explicit temperature override. When nil, 0.3 is sent unless the model is a reasoner/o-series model.
    var temperature: Double? = nil
    /// Optional `top_p` sampling parameter.
    var topP: Double? = nil
    /// Optional `max_tokens` parameter.
    var maxTokens: Int? = nil
    /// Path appended to the normalized Base URL when fetching `/models`. A full http(s) URL overrides the Base URL entirely.
    var modelsPath: String = "/models"
    /// Raw JSON object merged into the chat request body (overriding top-level keys when duplicated).
    var extraBodyJSON: String = ""

    var isConfigured: Bool {
        !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var effectiveTimeout: TimeInterval {
        TimeInterval(min(max(timeoutSeconds, 5), 600))
    }

    enum CodingKeys: String, CodingKey {
        case baseURL, apiKey, model, stylePrompt
        case customHeaders, timeoutSeconds, streamEnabled, temperature, topP, maxTokens, modelsPath, extraBodyJSON
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Older saved configs only contain the four basic fields; every advanced field falls back to its default.
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? "https://api.openai.com/v1"
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? "gpt-4o-mini"
        stylePrompt = try c.decodeIfPresent(String.self, forKey: .stylePrompt) ?? HomeOrganizerStore.defaultStylePrompt
        customHeaders = try c.decodeIfPresent([OrganizerAPIHeader].self, forKey: .customHeaders) ?? []
        timeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .timeoutSeconds) ?? 150
        streamEnabled = try c.decodeIfPresent(Bool.self, forKey: .streamEnabled) ?? true
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature)
        topP = try c.decodeIfPresent(Double.self, forKey: .topP)
        maxTokens = try c.decodeIfPresent(Int.self, forKey: .maxTokens)
        modelsPath = try c.decodeIfPresent(String.self, forKey: .modelsPath) ?? "/models"
        extraBodyJSON = try c.decodeIfPresent(String.self, forKey: .extraBodyJSON) ?? ""
    }
}

final class HomeOrganizerStore {
    static let shared = HomeOrganizerStore()

    private let fm = FileManager.default
    private let libraryRoot = "/private/var/mobile/Library"
    private let springBoardDir = "/private/var/mobile/Library/SpringBoard"
    private let iconStatePath = "/private/var/mobile/Library/SpringBoard/IconState.plist"
    private let desiredIconStatePath = "/private/var/mobile/Library/SpringBoard/DesiredIconState.plist"

    private let inPlaceBasePath = "/private/var/mobile/Library/SpringBoard/.facet-organizer"
    private var backupDirPath: String { inPlaceBasePath + "/Backups" }
    private var snapshotsDirPath: String { inPlaceBasePath + "/Snapshots" }
    private var snapshotsIndexPath: String { inPlaceBasePath + "/snapshots.json" }
    private var originalBackupPath: String { backupDirPath + "/IconState.plist" }
    private var originalDesiredBackupPath: String { backupDirPath + "/DesiredIconState.plist" }

    private var legacyBaseDir: URL {
        fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Facet/HomeOrganizer", isDirectory: true)
    }

    private let apiConfigKey = "Facet.homeOrganizer.apiConfig.v1"
    static let folderNameLimit = 12
    private static let maxAutoBackups = 25

    static let defaultStylePrompt = """
    你是 iPhone 主屏整理助手，在一个整理工具里和用户对话。
    分文件夹时：
    - 用户没指定时，文件夹数量控制在 4 到 12 个；每个文件夹至少 2 个 App。
    - 实在不好归类、或者只有它一个同类的 App，不要放进任何文件夹。
    - 文件夹名用简体中文，简短直观，不超过 12 个字符，不要用表情符号，并按文件夹名字数从少到多排列。
    - 按 App 的实际用途分类；拿不准的根据 bundle ID 判断开发商和用途。
    - 用户要调整上一版方案时，在上一版的基础上改，并给出改完后的完整方案。
    回复用简体中文，一到三句话，语气友好、直接。
    """

    static let fixedProtocol = """
    以下是程序的固定规则，与上面的要求冲突时以这里为准：
    每一轮只输出一个 JSON 对象，不要输出任何其他文字，不要用 Markdown 代码块包起来。
    格式：{"reply": "…", "action": "…", "descending": false, "dissolveFolders": false, "folders": [{"name": "…", "apps": [1, 2]}], "options": []}
    - reply：给用户看的简短回复（1~3句话），说明你打算怎么做；做不到的要求直说做不到。
    - action：只能是 group、sort、dissolve、ask、none 之一。
      * group：把列出的 App 分进新建的文件夹，folders 里给出这一轮要建的全部文件夹（每个元素为 {"name": "文件夹名", "apps": [编号数组]}）。如果用户只要整理某一类（例如“把社交软件放一起”），folders 里只放那一类，不要顺手把其他 App 也分组。
      * sort：把选中页的散放 App 按名称排序（由程序执行，folders 填 []）。
      * dissolve：解散选中页上所有已有文件夹（由程序执行，folders 填 []）。
      * ask：当一个要求有多种做法、或你暂时做不到但有替代方案时，用它向用户反问。reply 里写清楚问题，options 里给 2~4 个简短的可选项（每个不超过 14 字），folders 填 []。用户会看到这些选项按钮，点一个就当作下一轮发给你；也可以自己打字。能直接照做时就别用 ask，别没事找事地反问。
      * none：仅聊天/解释，不改动布局（folders 填 []）。
    - options：仅 action 为 ask 时填，是给用户点选的若干候选回答（字符串数组）；其他 action 填 []。
    - descending：仅 action 为 sort 时有效，true 为 Z→A 倒序，false 为 A→Z 正序。
    - dissolveFolders：是否先把选中页已有文件夹拆开再整理（用户提到解散/拆开/重新全部分类时填 true；如果本次应用列表包含原本在文件夹里的 App，也就是开关“同时拆开并整理已有文件夹”已开启，也必须填 true）。
    - folders：只能使用下方列表里存在的数字编号，每个编号最多出现一次，文件夹名不超过 12 个字符。

    关于页数与容量（重要）：
    - 每页是 4×6＝24 个格子。一个 App 或文件夹占 1 格（文件夹内部能装很多 App，每 9 个一屏、可多屏）；小组件按大小占格：小号 4 格、中号 8 格、大号 16 格。
    - 程序会把小组件、文件夹、剩余散放 App 全部重新打包、按格子紧凑铺到选中页上（小组件也会跟着重排，不钉死在原页），装不满的页自动消失、页数随之减少。
    - 因此你完全可以通过「建足够多的文件夹」把东西压进更少的页：当用户要求「弄成 N 页 / 压到 N 页 / 更紧凑」时，用 action=group，把几乎所有 App 都分进文件夹，使总占格（文件夹数 + 散放 App 数 + 小组件占格）不超过 N×24，就能落到 N 页以内。不要回答做不到——这是支持的。
    - 例：要压到 2 页、共 180 个 App 且无小组件，建约 20 个文件夹（每个约 9 个 App），占 20 格远小于 2×24=48，轻松落进两页。
    """

    /// Deterministically orders folders from fewest characters to most characters,
    /// preserving relative order for equal-length names.
    static func sortFoldersByNameLength(_ folders: [OrganizerFolderPlan]) -> [OrganizerFolderPlan] {
        folders.enumerated().sorted { lhs, rhs in
            let lc = lhs.element.name.count
            let rc = rhs.element.name.count
            if lc != rc { return lc < rc }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// Simulates how the selected pages will look after `plan` is applied, for visual preview.
    /// Mirrors applyPlan: widgets and kept folders join the stream and everything is packed by
    /// grid cells (4×6 = 24/page) so the preview's page count matches the real result.
    static func simulatePreviewPages(plan: OrganizerPlan, currentPages: [HomePageSummary]) -> [HomePageSummary] {
        let pageMap = Dictionary(uniqueKeysWithValues: currentPages.map { ($0.index, $0) })
        let sortedSelected = plan.selectedPages.sorted().filter { pageMap[$0] != nil }
        guard !sortedSelected.isEmpty else { return [] }

        let dissolving = plan.action == .dissolve || plan.dissolveFolders
        var widgetSlots: [HomePageSlot] = []
        var existingFolderSlots: [HomePageSlot] = []
        for idx in sortedSelected {
            guard let page = pageMap[idx] else { continue }
            for slot in page.slots {
                switch slot {
                case .widget: widgetSlots.append(slot)
                case .folder: if !dissolving { existingFolderSlots.append(slot) }
                case .app: break
                }
            }
        }

        var newFolderSlots: [HomePageSlot] = []
        if plan.action == .group {
            for f in sortFoldersByNameLength(plan.folders) where !f.apps.isEmpty {
                newFolderSlots.append(.folder(max(1, min(9, f.apps.count))))
            }
        }
        let looseSlots = Array(repeating: HomePageSlot.app, count: plan.remainingLoose.count)

        // Same stream order as applyPlan: widgets, then (built folders), then existing folders, then loose.
        let stream: [HomePageSlot]
        switch plan.action {
        case .group: stream = widgetSlots + newFolderSlots + existingFolderSlots + looseSlots
        case .sort, .dissolve: stream = widgetSlots + existingFolderSlots + looseSlots
        case .none: stream = []
        }

        func span(_ s: HomePageSlot) -> Int {
            if case .widget(let n) = s { return min(max(n, 1), 24) }
            return 1
        }

        // Greedy cell packing into 24-cell pages.
        var pageChunks: [[HomePageSlot]] = []
        var current: [HomePageSlot] = []
        var used = 0
        for slot in stream {
            let s = span(slot)
            if used + s > 24 && !current.isEmpty {
                pageChunks.append(current); current = []; used = 0
            }
            current.append(slot); used += s
        }
        if !current.isEmpty { pageChunks.append(current) }

        var out: [HomePageSummary] = []
        var pageIdxQueue = sortedSelected
        var extraIdx = (currentPages.map(\.index).max() ?? 0) + 1
        for chunk in pageChunks {
            let idx: Int
            if !pageIdxQueue.isEmpty { idx = pageIdxQueue.removeFirst() } else { idx = extraIdx; extraIdx += 1 }
            let appSlots = chunk.reduce(0) { if case .app = $1 { return $0 + 1 }; return $0 }
            let fCount = chunk.reduce(0) { if case .folder = $1 { return $0 + 1 }; return $0 }
            let fApps = chunk.reduce(0) { if case .folder(let n) = $1 { return $0 + n }; return $0 }
            let wCount = chunk.reduce(0) { if case .widget = $1 { return $0 + 1 }; return $0 }
            out.append(HomePageSummary(
                index: idx,
                looseApps: Array(repeating: HomeScreenApp(bundleID: "app", displayName: ""), count: appSlots),
                folderCount: fCount,
                folderAppCount: fApps,
                widgetCount: wCount,
                slots: chunk
            ))
        }
        return out
    }

    private func migrateLegacyIfNeeded() {
        guard fm.fileExists(atPath: legacyBaseDir.path) else { return }
        try? ensureAccess()
        try? Hotd0g.ensureDirectory(backupDirPath)
        try? Hotd0g.ensureDirectory(snapshotsDirPath)

        let pairs: [(URL, String)] = [
            (legacyBaseDir.appendingPathComponent("Backups/IconState.plist"), originalBackupPath),
            (legacyBaseDir.appendingPathComponent("Backups/DesiredIconState.plist"), originalDesiredBackupPath),
            (legacyBaseDir.appendingPathComponent("snapshots.json"), snapshotsIndexPath),
        ]
        for (src, dst) in pairs where fm.fileExists(atPath: src.path) {
            if !Hotd0g.fileExists(dst), let data = try? Data(contentsOf: src) {
                try? Hotd0g.writeCreating(dst, data)
            }
            if Hotd0g.fileExists(dst) {
                try? fm.removeItem(at: src)
            }
        }
        let legacySnaps = legacyBaseDir.appendingPathComponent("Snapshots", isDirectory: true)
        if let items = try? fm.contentsOfDirectory(at: legacySnaps, includingPropertiesForKeys: nil) {
            for item in items {
                let dst = snapshotsDirPath + "/" + item.lastPathComponent
                if !Hotd0g.fileExists(dst), let data = try? Data(contentsOf: item) {
                    try? Hotd0g.writeCreating(dst, data)
                }
                if Hotd0g.fileExists(dst) {
                    try? fm.removeItem(at: item)
                }
            }
        }
    }

    var hasOriginalBackup: Bool {
        migrateLegacyIfNeeded()
        return Hotd0g.fileExists(originalBackupPath)
    }

    var originalBackupDate: Date? {
        migrateLegacyIfNeeded()
        return Hotd0g.modificationDate(originalBackupPath)
    }

    // MARK: - API Config Persistence

    func loadAPIConfig() -> OrganizerAPIConfig {
        guard let data = UserDefaults.standard.data(forKey: apiConfigKey),
              let cfg = try? JSONDecoder().decode(OrganizerAPIConfig.self, from: data) else {
            return OrganizerAPIConfig()
        }
        return cfg
    }

    func saveAPIConfig(_ cfg: OrganizerAPIConfig) {
        if let data = try? JSONEncoder().encode(cfg) {
            UserDefaults.standard.set(data, forKey: apiConfigKey)
        }
    }

    // MARK: - IconState Read & Classification

    private func ensureAccess() throws {
        do {
            try Hotd0g.grant(springBoardDir)
        } catch {
            try Hotd0g.grant(libraryRoot)
        }
    }

    private func readIconStateDict() throws -> (dict: [String: Any], raw: Data) {
        try ensureAccess()
        guard let raw = try Hotd0g.readOptional(iconStatePath),
              let obj = try? PropertyListSerialization.propertyList(from: raw, options: [], format: nil),
              let dict = obj as? [String: Any] else {
            throw HomeOrganizerError.io(L("Could not read IconState.plist."))
        }
        return (dict, raw)
    }

    private func isFolder(_ item: Any) -> Bool {
        guard let d = item as? [String: Any] else { return false }
        // Only a genuine folder (listType == "folder"). A widget Smart Stack also carries
        // `displayName` + an inner `iconLists`, so the old heuristic misread it as a folder and
        // dissolve would silently drop its widgets. Treat anything that isn't a real folder as a
        // widget (atomic: moved whole, counted by widgetCount, never pulled apart).
        return (d["listType"] as? String) == "folder"
    }

    private func isWidget(_ item: Any) -> Bool {
        guard let d = item as? [String: Any] else { return false }
        return !isFolder(d)
    }

    /// Grid cells an item occupies: a widget by its size, everything else (app/folder) one cell.
    private func cellSpan(_ item: Any) -> Int {
        guard isWidget(item) else { return 1 }
        let grid = ((item as? [String: Any])?["gridSize"] as? String)?.lowercased() ?? "small"
        return grid.contains("large") ? 16 : (grid.contains("medium") ? 8 : 4)
    }

    /// Packs an ordered item stream into pages, greedily, by grid cells (4×6 = 24 per page).
    /// Widgets count by their span, so the resulting page count reflects the real layout.
    private func packIntoPages(_ items: [Any], cellsPerPage: Int = 24) -> [[Any]] {
        var pages: [[Any]] = []
        var current: [Any] = []
        var used = 0
        for item in items {
            let span = min(cellSpan(item), cellsPerPage)
            if used + span > cellsPerPage && !current.isEmpty {
                pages.append(current)
                current = []
                used = 0
            }
            current.append(item)
            used += span
        }
        if !current.isEmpty { pages.append(current) }
        return pages
    }

    private func extractApps(from item: Any) -> [String] {
        if let s = item as? String {
            return [s]
        }
        if let d = item as? [String: Any], isFolder(d), let pages = d["iconLists"] as? [[Any]] {
            return pages.flatMap { page in page.flatMap { extractApps(from: $0) } }
        }
        return []
    }

    /// Total number of widget items across all pages (widgets must never be lost or duplicated).
    private func widgetCount(in iconLists: [[Any]]) -> Int {
        iconLists.reduce(0) { acc, page in
            acc + page.reduce(0) { $0 + (isWidget($1) ? 1 : 0) }
        }
    }

    /// Rejects any layout SpringBoard could choke on: wrong element types, folders without an
    /// inner `iconLists`, an empty page, or no pages at all. Returns a reason when invalid.
    private func structureProblem(in iconLists: [[Any]]) -> String? {
        guard !iconLists.isEmpty else { return "empty iconLists" }
        for (p, page) in iconLists.enumerated() {
            if page.isEmpty { return "page \(p) is empty" }
            for item in page {
                if item is String { continue }
                guard let d = item as? [String: Any] else { return "page \(p): non-string, non-dict item" }
                if isFolder(d) {
                    guard d["iconLists"] is [[Any]] else { return "page \(p): folder without inner iconLists" }
                }
                // widget dicts pass through unchanged; any other dict is treated as a widget and kept as-is
            }
        }
        return nil
    }

    private func allAppMultiset(in dict: [String: Any]) -> [String: Int] {
        var counts: [String: Int] = [:]
        func walk(_ v: Any?) {
            if let s = v as? String {
                counts[s, default: 0] += 1
            } else if let arr = v as? [Any] {
                for item in arr { walk(item) }
            } else if let d = v as? [String: Any] {
                if let sub = d["iconLists"] { walk(sub) }
            }
        }
        walk(dict["buttonBar"])
        walk(dict["iconLists"])
        return counts
    }

    func scanPages() throws -> [HomePageSummary] {
        migrateLegacyIfNeeded()
        let (dict, _) = try readIconStateDict()
        guard let iconLists = dict["iconLists"] as? [[Any]] else { return [] }
        return iconLists.enumerated().map { idx, page in
            var loose: [HomeScreenApp] = []
            var folderCount = 0
            var folderAppCount = 0
            var widgetCount = 0
            var slots: [HomePageSlot] = []
            for item in page {
                if let bid = item as? String {
                    loose.append(HomeScreenApp(bundleID: bid, displayName: IconThemeStore.friendlyName(for: bid)))
                    slots.append(.app)
                } else if isFolder(item) {
                    folderCount += 1
                    let c = extractApps(from: item).count
                    folderAppCount += c
                    slots.append(.folder(max(1, min(9, c))))
                } else if isWidget(item) {
                    widgetCount += 1
                    let grid = ((item as? [String: Any])?["gridSize"] as? String)?.lowercased() ?? "small"
                    let span = grid.contains("large") ? 16 : (grid.contains("medium") ? 8 : 4)
                    slots.append(.widget(span))
                }
            }
            return HomePageSummary(
                index: idx,
                looseApps: loose,
                folderCount: folderCount,
                folderAppCount: folderAppCount,
                widgetCount: widgetCount,
                slots: slots
            )
        }
    }

    /// Collects apps from selected pages (loose only, or including folder contents when includeFolders is true).
    func collectApps(on pages: [Int], includeFolders: Bool) throws -> [HomeScreenApp] {
        let (dict, _) = try readIconStateDict()
        guard let iconLists = dict["iconLists"] as? [[Any]] else { return [] }
        let selected = Set(pages)
        var result: [HomeScreenApp] = []
        for (idx, page) in iconLists.enumerated() where selected.contains(idx) {
            for item in page {
                if let bid = item as? String {
                    result.append(HomeScreenApp(bundleID: bid, displayName: IconThemeStore.friendlyName(for: bid)))
                } else if includeFolders, isFolder(item) {
                    for bid in extractApps(from: item) {
                        result.append(HomeScreenApp(bundleID: bid, displayName: IconThemeStore.friendlyName(for: bid)))
                    }
                }
            }
        }
        return result
    }

    /// Builds a previewable plan for local quick actions (Sort A→Z, Sort Z→A, Dissolve Folders) without writing to disk yet.
    func buildQuickPlan(_ action: OrganizerActionKind, descending: Bool, selectedPages: [Int],
                        sortKey: OrganizerSortKey = .name) throws -> OrganizerPlan {
        let sortedPages = selectedPages.sorted()
        guard !sortedPages.isEmpty else {
            throw HomeOrganizerError.io(L("Select at least one page."))
        }
        let includeFolders = (action == .dissolve)
        var apps = try collectApps(on: sortedPages, includeFolders: includeFolders)
        if action == .sort {
            if sortKey == .color {
                IconColorIndex.warmUp(apps.map { $0.bundleID })
                apps.sort { IconColorIndex.less($0.bundleID, $1.bundleID) }
                IconColorIndex.copyDiagnostics(apps.map { ($0.displayName, $0.bundleID) })
            } else {
                apps.sort { a, b in
                    let cmp = a.displayName.localizedStandardCompare(b.displayName)
                    return descending ? (cmp == .orderedDescending) : (cmp == .orderedAscending)
                }
            }
        }
        let summary: String
        switch action {
        case .sort:
            summary = sortKey == .color
                ? L("Sort apps by icon color")
                : (descending ? L("Sort apps (Z → A)") : L("Sort apps (A → Z)"))
        case .dissolve:
            summary = L("Dissolve all folders on selected pages")
        default:
            summary = ""
        }
        return OrganizerPlan(
            action: action,
            descending: descending,
            dissolveFolders: action == .dissolve,
            selectedPages: sortedPages,
            folders: [],
            remainingLoose: apps,
            summaryText: summary,
            sortKey: sortKey
        )
    }

    // MARK: - Apply Plan with Auto In-Place Backup & Conservation Verification

    private func backupOriginalIfNeeded(rawIconState: Data, log: (String) -> Void) throws {
        migrateLegacyIfNeeded()
        guard !Hotd0g.fileExists(originalBackupPath) else { return }
        try Hotd0g.ensureDirectory(backupDirPath)
        try Hotd0g.writeCreating(originalBackupPath, rawIconState)
        if let desired = try? Hotd0g.readOptional(desiredIconStatePath) {
            try? Hotd0g.writeCreating(originalDesiredBackupPath, desired)
        }
        log("backed up initial IconState.plist in-place (\(rawIconState.count)B)")
    }

    private func autoBackupLabel(for plan: OrganizerPlan) -> String {
        switch plan.action {
        case .group:
            return L("Auto Backup · AI Grouping")
        case .sort:
            return plan.sortKey == .color
                ? L("Auto Backup · Sort by Color")
                : (plan.descending ? L("Auto Backup · Sort Z → A") : L("Auto Backup · Sort A → Z"))
        case .dissolve:
            return L("Auto Backup · Dissolve Folders")
        case .none:
            return L("Auto Backup")
        }
    }

    private func recordAutoBackup(for plan: OrganizerPlan, dict: [String: Any], raw: Data, log: (String) -> Void) throws {
        let pages = (dict["iconLists"] as? [[Any]])?.count ?? 0
        let appCount = allAppMultiset(in: dict).values.reduce(0, +)
        let snap = LayoutSnapshot(
            id: UUID(),
            name: autoBackupLabel(for: plan),
            createdAt: Date(),
            pageCount: pages,
            appCount: appCount,
            isAuto: true
        )
        try Hotd0g.ensureDirectory(snapshotsDirPath)
        try Hotd0g.writeCreating("\(snapshotsDirPath)/\(snap.id.uuidString).plist", raw)
        if let desired = (try? Hotd0g.readOptional(desiredIconStatePath)) ?? nil {
            try? Hotd0g.writeCreating("\(snapshotsDirPath)/\(snap.id.uuidString).desired.plist", desired)
        }

        var list = loadSnapshots()
        list.insert(snap, at: 0)

        // Prune oldest auto-backups beyond maxAutoBackups while keeping all manual snapshots
        var autoSeen = 0
        var kept: [LayoutSnapshot] = []
        for item in list {
            if item.isAuto {
                autoSeen += 1
                if autoSeen <= Self.maxAutoBackups {
                    kept.append(item)
                } else {
                    try? Hotd0g.remove("\(snapshotsDirPath)/\(item.id.uuidString).plist")
                    try? Hotd0g.remove("\(snapshotsDirPath)/\(item.id.uuidString).desired.plist")
                }
            } else {
                kept.append(item)
            }
        }
        try saveSnapshotsIndex(kept)
        log("auto-backed up pre-change layout '\(snap.name)'")
    }

    private func makeFolderDict(name: String, bundleIDs: [String]) -> [String: Any] {
        let cleanName = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.folderNameLimit))
        // SpringBoard folders hold up to 9 icons per inner page (3x3)
        var innerPages: [[String]] = []
        var cursor = 0
        while cursor < bundleIDs.count {
            let end = min(cursor + 9, bundleIDs.count)
            innerPages.append(Array(bundleIDs[cursor..<end]))
            cursor = end
        }
        return [
            "displayName": cleanName.isEmpty ? "Folder" : cleanName,
            "iconLists": innerPages,
            "listType": "folder",
        ]
    }

    func applyPlan(_ plan: OrganizerPlan, log: (String) -> Void) throws {
        guard plan.action != .none else { return }
        let (origDict, raw) = try readIconStateDict()
        guard var iconLists = origDict["iconLists"] as? [[Any]] else {
            throw HomeOrganizerError.io(L("IconState.plist has no pages."))
        }

        let beforeMultiset = allAppMultiset(in: origDict)
        let selectedSet = Set(plan.selectedPages).filter { $0 >= 0 && $0 < iconLists.count }
        guard !selectedSet.isEmpty else {
            throw HomeOrganizerError.io(L("Select at least one page."))
        }
        let sortedSelected = selectedSet.sorted()
        log("plan action=\(plan.action.rawValue) descending=\(plan.descending) dissolve=\(plan.dissolveFolders) pages=\(sortedSelected) newFolders=\(plan.folders.count)")
        if !plan.folders.isEmpty {
            log("new folders: " + plan.folders.map { "\($0.name)(\($0.apps.count))" }.joined(separator: ", "))
        }

        // Pull everything off the selected pages into one pool. Widgets and (unless dissolving)
        // existing folders travel with the apps, so they get repacked too instead of pinning pages.
        var widgets: [Any] = []
        var existingFolders: [Any] = []
        var pool: [String] = []

        for pageIdx in sortedSelected {
            for item in iconLists[pageIdx] {
                if let bid = item as? String {
                    pool.append(bid)
                } else if isFolder(item) {
                    if plan.action == .dissolve || plan.dissolveFolders {
                        pool.append(contentsOf: extractApps(from: item))
                    } else {
                        existingFolders.append(item)
                    }
                } else {
                    widgets.append(item) // widget — moved/repacked, not pinned to its page
                }
            }
        }

        // Build new items to distribute across selected pages. Widgets lead each layout.
        var newItems: [Any] = widgets
        switch plan.action {
        case .dissolve:
            newItems += pool
        case .sort:
            let sortedApps: [String]
            if plan.sortKey == .color {
                IconColorIndex.warmUp(pool)
                sortedApps = pool.sorted { IconColorIndex.less($0, $1) }
            } else {
                sortedApps = pool.sorted { a, b in
                    let na = IconThemeStore.friendlyName(for: a)
                    let nb = IconThemeStore.friendlyName(for: b)
                    let cmp = na.localizedStandardCompare(nb)
                    return plan.descending ? (cmp == .orderedDescending) : (cmp == .orderedAscending)
                }
            }
            newItems += existingFolders + sortedApps
        case .group:
            // Strict conservation: only move apps actually present in `pool`, each at most once
            var remainingCounts: [String: Int] = [:]
            for bid in pool { remainingCounts[bid, default: 0] += 1 }

            let orderedFolders = Self.sortFoldersByNameLength(plan.folders)
            var builtFolders: [Any] = []
            for folder in orderedFolders {
                var picked: [String] = []
                for app in folder.apps {
                    if let c = remainingCounts[app.bundleID], c > 0 {
                        remainingCounts[app.bundleID] = c - 1
                        picked.append(app.bundleID)
                    }
                }
                if !picked.isEmpty {
                    builtFolders.append(makeFolderDict(name: folder.name, bundleIDs: picked))
                }
            }

            // Append any ungrouped apps in original order
            var leftover: [String] = []
            for bid in pool {
                if let c = remainingCounts[bid], c > 0 {
                    remainingCounts[bid] = c - 1
                    leftover.append(bid)
                }
            }
            newItems += builtFolders + existingFolders + leftover
        case .none:
            return
        }

        // Pack everything (widgets by their span) into as few pages as fit, then write those pages
        // onto the selected slots in order; selected pages left over collapse, overflow appends.
        let packed = packIntoPages(newItems)
        var packCursor = 0
        for pageIdx in sortedSelected {
            iconLists[pageIdx] = packCursor < packed.count ? packed[packCursor] : []
            packCursor += 1
        }
        while packCursor < packed.count {
            iconLists.append(packed[packCursor])
            packCursor += 1
        }
        iconLists = iconLists.filter { !$0.isEmpty }

        var nextDict = origDict
        nextDict["iconLists"] = iconLists

        // Strict conservation check: exact same multiset of bundle IDs across entire Home Screen!
        let afterMultiset = allAppMultiset(in: nextDict)
        guard beforeMultiset == afterMultiset else {
            throw HomeOrganizerError.conservation(L("Safety check failed: app count mismatch. Aborted without writing."))
        }

        // Widgets must survive the repack intact (the app multiset check ignores them).
        let origIconLists = (origDict["iconLists"] as? [[Any]]) ?? []
        guard widgetCount(in: origIconLists) == widgetCount(in: iconLists) else {
            throw HomeOrganizerError.conservation(L("Safety check failed: widget count mismatch. Aborted without writing."))
        }

        // Structural sanity: never hand SpringBoard a malformed layout (bad types, broken folders,
        // empty pages, or zero pages) — that's the only thing here that could risk a boot loop.
        if let problem = structureProblem(in: iconLists) {
            log("structure check failed: \(problem)")
            throw HomeOrganizerError.conservation(L("Safety check failed: invalid layout structure. Aborted without writing."))
        }
        // nextDict is a copy of origDict with only `iconLists` replaced, so Dock/buttonBar and every
        // other key carry over verbatim — the write never touches anything but the icon layout.

        try backupOriginalIfNeeded(rawIconState: raw, log: log)
        try recordAutoBackup(for: plan, dict: origDict, raw: raw, log: log)

        let encoded = try PropertyListSerialization.data(fromPropertyList: nextDict, format: .binary, options: 0)
        guard encoded.starts(with: Data("bplist00".utf8)),
              let checkDict = try? StoredFile.dictionary(encoded, at: URL(fileURLWithPath: iconStatePath)),
              let checkLists = checkDict["iconLists"] as? [[Any]], !checkLists.isEmpty else {
            throw HomeOrganizerError.conservation(L("Safety check failed: invalid layout structure. Aborted without writing."))
        }
        try Hotd0g.writeVerified(iconStatePath, encoded, creating: true)
        log("wrote + verified IconState.plist (\(encoded.count)B)")

        let existedDesired = ((try? Hotd0g.readOptional(desiredIconStatePath)) ?? nil) != nil
        log("DesiredIconState existed=\(existedDesired)")
        if existedDesired {
            do {
                try Hotd0g.writeVerified(desiredIconStatePath, encoded, creating: true)
                log("synced + verified DesiredIconState.plist")
            } catch {
                log("failed to sync DesiredIconState.plist: \(error.localizedDescription)")
            }
        }
    }

    func restoreOriginal(log: (String) -> Void) throws {
        migrateLegacyIfNeeded()
        guard let raw = try Hotd0g.readOptional(originalBackupPath) else {
            throw HomeOrganizerError.io(L("No original layout backup found."))
        }
        _ = try StoredFile.dictionary(raw, at: URL(fileURLWithPath: originalBackupPath))
        try ensureAccess()
        try Hotd0g.writeVerified(iconStatePath, raw, creating: true)
        if let desired = (try? Hotd0g.readOptional(originalDesiredBackupPath)) ?? nil,
           (try? StoredFile.dictionary(desired, at: URL(fileURLWithPath: originalDesiredBackupPath))) != nil {
            try? Hotd0g.writeVerified(desiredIconStatePath, desired, creating: true)
        }
        log("restored + verified initial IconState.plist (\(raw.count)B)")
    }

    // MARK: - In-Place Layout Snapshots

    func loadSnapshots() -> [LayoutSnapshot] {
        migrateLegacyIfNeeded()
        guard let data = (try? Hotd0g.readOptional(snapshotsIndexPath)) ?? nil,
              let list = try? JSONDecoder().decode([LayoutSnapshot].self, from: data) else {
            return []
        }
        return list.sorted { $0.createdAt > $1.createdAt }
    }

    private func saveSnapshotsIndex(_ list: [LayoutSnapshot]) throws {
        try Hotd0g.ensureDirectory(inPlaceBasePath)
        let data = try JSONEncoder().encode(list)
        try Hotd0g.writeCreating(snapshotsIndexPath, data)
    }

    func saveSnapshot(name: String, log: (String) -> Void) throws -> LayoutSnapshot {
        let (dict, raw) = try readIconStateDict()
        let pages = (dict["iconLists"] as? [[Any]])?.count ?? 0
        let appCount = allAppMultiset(in: dict).values.reduce(0, +)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let snap = LayoutSnapshot(
            id: UUID(),
            name: trimmed.isEmpty ? L("Snapshot") : trimmed,
            createdAt: Date(),
            pageCount: pages,
            appCount: appCount,
            isAuto: false
        )
        try Hotd0g.ensureDirectory(snapshotsDirPath)
        try Hotd0g.writeCreating("\(snapshotsDirPath)/\(snap.id.uuidString).plist", raw)
        if let desired = (try? Hotd0g.readOptional(desiredIconStatePath)) ?? nil {
            try? Hotd0g.writeCreating("\(snapshotsDirPath)/\(snap.id.uuidString).desired.plist", desired)
        }
        var list = loadSnapshots()
        list.insert(snap, at: 0)
        try saveSnapshotsIndex(list)
        log("saved in-place snapshot '\(snap.name)' (\(pages) pages, \(appCount) apps)")
        return snap
    }

    func restoreSnapshot(_ snap: LayoutSnapshot, log: (String) -> Void) throws {
        migrateLegacyIfNeeded()
        let filePath = "\(snapshotsDirPath)/\(snap.id.uuidString).plist"
        guard let raw = try Hotd0g.readOptional(filePath) else {
            throw HomeOrganizerError.io(L("Snapshot file not found."))
        }
        let (_, currentRaw) = try readIconStateDict()
        try backupOriginalIfNeeded(rawIconState: currentRaw, log: log)
        try Hotd0g.writeCreating(iconStatePath, raw)
        let desiredSnapPath = "\(snapshotsDirPath)/\(snap.id.uuidString).desired.plist"
        if let desiredRaw = (try? Hotd0g.readOptional(desiredSnapPath)) ?? nil {
            try? Hotd0g.writeCreating(desiredIconStatePath, desiredRaw)
        } else if (try? Hotd0g.readOptional(desiredIconStatePath)) != nil {
            try? Hotd0g.writeCreating(desiredIconStatePath, raw)
        }
        log("restored snapshot '\(snap.name)'")
    }

    func deleteSnapshot(_ snap: LayoutSnapshot) {
        migrateLegacyIfNeeded()
        try? Hotd0g.remove("\(snapshotsDirPath)/\(snap.id.uuidString).plist")
        try? Hotd0g.remove("\(snapshotsDirPath)/\(snap.id.uuidString).desired.plist")
        let list = loadSnapshots().filter { $0.id != snap.id }
        try? saveSnapshotsIndex(list)
    }

    // MARK: - Request Helpers (shared by chat + model list)

    /// Trims whitespace/trailing slashes and drops a trailing `/chat/completions` so callers can append
    /// their own path (`/chat/completions`, `/models`, custom models path, ...).
    private func normalizedBaseURL(_ raw: String) -> String {
        var base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        if base.hasSuffix("/chat/completions") {
            base = String(base.dropLast("/chat/completions".count))
        }
        return base
    }

    private static func isValidHeaderName(_ name: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        return !name.isEmpty && name.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// Applies the default Authorization header, then every enabled custom header (which may override it),
    /// and the configured request timeout.
    private func applyRequestHeaders(_ req: inout URLRequest, config: OrganizerAPIConfig) {
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        for header in config.customHeaders where header.enabled {
            let name = header.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.isValidHeaderName(name) else { continue }
            let value = header.value
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
            req.setValue(value, forHTTPHeaderField: name)
        }
        req.timeoutInterval = config.effectiveTimeout
    }

    // MARK: - Fetch Available Models (/models)

    func fetchModels(config: OrganizerAPIConfig) async throws -> [String] {
        let rawBase = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawBase.isEmpty, !key.isEmpty else {
            throw HomeOrganizerError.api(L("Enter Base URL and API Key first."))
        }
        let base = normalizedBaseURL(rawBase)
        let path = config.modelsPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerPath = path.lowercased()
        let urlString: String
        if lowerPath.hasPrefix("http://") || lowerPath.hasPrefix("https://") {
            urlString = path
        } else {
            let suffix = path.isEmpty ? "/models" : (path.hasPrefix("/") ? path : "/" + path)
            urlString = base + suffix
        }
        guard let url = URL(string: urlString) else {
            throw HomeOrganizerError.api(L("Invalid API URL."))
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        applyRequestHeaders(&req, config: config)

        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw HomeOrganizerError.api("HTTP \(http.statusCode): \(msg.prefix(160))")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HomeOrganizerError.api(L("Could not parse model list."))
        }
        // OpenAI-style `{ "data": [{ "id": ... }] }`, with a fallback for `{ "models": [{ "id"/"name": ... }] }`.
        let arr = (obj["data"] as? [[String: Any]]) ?? (obj["models"] as? [[String: Any]]) ?? []
        let ids = arr.compactMap { ($0["id"] as? String) ?? ($0["name"] as? String) }.filter { !$0.isEmpty }.sorted()
        guard !ids.isEmpty else {
            if obj["data"] == nil && obj["models"] == nil {
                throw HomeOrganizerError.api(L("Could not parse model list."))
            }
            throw HomeOrganizerError.api(L("No models returned by server."))
        }
        return ids
    }

    // MARK: - Reasoning (<think>) Splitter

    /// Separates `<think>...</think>` blocks from content (supporting both live unclosed `<think>` and closed `</think>`).
    static func extractThinking(from rawContent: String, explicitReasoning: String) -> (reasoning: String, cleanContent: String) {
        var tagReasoning = ""
        var clean = rawContent

        if let openRange = clean.range(of: "<think>") {
            let before = String(clean[..<openRange.lowerBound])
            let afterOpen = String(clean[openRange.upperBound...])
            if let closeRange = afterOpen.range(of: "</think>") {
                tagReasoning = String(afterOpen[..<closeRange.lowerBound])
                clean = before + String(afterOpen[closeRange.upperBound...])
            } else {
                // Still streaming inside <think>
                tagReasoning = afterOpen
                clean = before
            }
        }

        let r1 = explicitReasoning.trimmingCharacters(in: .whitespacesAndNewlines)
        let r2 = tagReasoning.trimmingCharacters(in: .whitespacesAndNewlines)
        let combined: String
        if !r1.isEmpty && !r2.isEmpty {
            combined = r1 + "\n" + r2
        } else {
            combined = r1.isEmpty ? r2 : r1
        }
        return (combined, clean.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - OpenAI-Compatible SSE Streaming Client (with Reasoning / Thinking Support)

    func requestAIOrganize(
        config: OrganizerAPIConfig,
        selectedPages: [Int],
        apps: [HomeScreenApp],
        history: [OrganizerChatMessage],
        userMessage: String,
        images: [Data] = [],
        widgetPageNumbers: [Int] = [],
        onStreamUpdate: @escaping @Sendable (_ reasoning: String, _ content: String) -> Void
    ) async throws -> (reply: String, reasoning: String?, plan: OrganizerPlan?, options: [String]) {
        guard config.isConfigured else {
            throw HomeOrganizerError.api(L("Configure API Base URL, API Key and Model first."))
        }

        let endpoint = normalizedBaseURL(config.baseURL) + "/chat/completions"
        guard let url = URL(string: endpoint) else {
            throw HomeOrganizerError.api(L("Invalid API URL."))
        }

        let style = config.stylePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let systemPrompt = (style.isEmpty ? Self.defaultStylePrompt : style) + "\n\n" + Self.fixedProtocol

        let appLines = apps.enumerated().map { idx, app in
            "\(idx + 1). \(app.displayName) (\(app.bundleID))"
        }.joined(separator: "\n")

        let widgetNote = widgetPageNumbers.isEmpty
            ? "选中页里没有桌面小组件。"
            : "注意：第 \(widgetPageNumbers.map(String.init).joined(separator: "、")) 页上有桌面小组件。小组件会和图标一起重新排布（不会钉死在原页），但它占格子：小号占 4 格、中号 8 格、大号 16 格（每页 24 格）。估算页数时把这些小组件占的格子算进去。"

        let contextHeader = """
        当前选中的主屏页码（从 1 开始）：\(selectedPages.map { String($0 + 1) }.joined(separator: ", "))
        \(widgetNote)
        以下是选中页上待整理的 App 列表（共 \(apps.count) 个）：
        \(appLines)
        """

        var messages: [[String: Any]] = [
            ["role": "system", "content": systemPrompt],
            ["role": "user", "content": contextHeader],
            ["role": "assistant", "content": #"{"reply":"已收到应用列表，请告诉我你想怎么整理。","action":"none","descending":false,"dissolveFolders":false,"folders":[]}"#],
        ]

        // Include recent conversation turns (max 6, excluding reasoning_content per DeepSeek R1 spec)
        for turn in history.suffix(6) {
            messages.append([
                "role": turn.isUser ? "user" : "assistant",
                "content": turn.text,
            ])
        }
        // The final user turn carries any reference images as OpenAI-style multimodal content parts.
        if images.isEmpty {
            messages.append(["role": "user", "content": userMessage])
        } else {
            var parts: [[String: Any]] = [["type": "text", "text": userMessage]]
            for data in images {
                let b64 = data.base64EncodedString()
                parts.append([
                    "type": "image_url",
                    "image_url": ["url": "data:image/jpeg;base64,\(b64)"],
                ])
            }
            messages.append(["role": "user", "content": parts])
        }

        let modelID = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        var body: [String: Any] = [
            "model": modelID,
            "messages": messages,
            "stream": config.streamEnabled,
        ]
        // Explicit advanced temperature overrides the default. DeepSeek reasoner & o1/o3 models may
        // reject or ignore temperature, so the default is omitted for them.
        let lowerModel = modelID.lowercased()
        if let temperature = config.temperature {
            body["temperature"] = temperature
        } else if !lowerModel.contains("reasoner") && !lowerModel.hasPrefix("o1") && !lowerModel.hasPrefix("o3") {
            body["temperature"] = 0.3
        }
        if let topP = config.topP {
            body["top_p"] = topP
        }
        if let maxTokens = config.maxTokens {
            body["max_tokens"] = maxTokens
        }
        // Extra body JSON is merged last so it can override any field above (e.g. reasoning effort,
        // response_format, temperature for exotic models, ...).
        let extraJSON = config.extraBodyJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        if !extraJSON.isEmpty {
            guard let extraData = extraJSON.data(using: .utf8),
                  let extraObj = try? JSONSerialization.jsonObject(with: extraData, options: [.fragmentsAllowed]) as? [String: Any] else {
                throw HomeOrganizerError.api(L("Extra body JSON must be a JSON object."))
            }
            for (k, v) in extraObj {
                body[k] = v
            }
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyRequestHeaders(&req, config: config)
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        var accumulatedContent = ""
        var accumulatedReasoning = ""

        if config.streamEnabled {
            let (bytes, response) = try await URLSession.shared.bytes(for: req)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                var errText = ""
                for try await line in bytes.lines {
                    errText += line
                    if errText.count > 300 { break }
                }
                throw HomeOrganizerError.api("HTTP \(http.statusCode): \(errText.prefix(200))")
            }

            var nonSSELines: [String] = []
            var sawSSE = false

            for try await line in bytes.lines {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                guard trimmed.hasPrefix("data:") else {
                    if !sawSSE { nonSSELines.append(trimmed) }
                    continue
                }
                sawSSE = true
                let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { break }
                guard let data = payload.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let choices = obj["choices"] as? [[String: Any]],
                      let delta = choices.first?["delta"] as? [String: Any] else {
                    continue
                }
                let rChunk = (delta["reasoning_content"] as? String)
                    ?? (delta["reasoning"] as? String)
                    ?? ""
                let cChunk = (delta["content"] as? String) ?? ""

                if !rChunk.isEmpty || !cChunk.isEmpty {
                    accumulatedReasoning += rChunk
                    accumulatedContent += cChunk
                    let split = Self.extractThinking(from: accumulatedContent, explicitReasoning: accumulatedReasoning)
                    onStreamUpdate(split.reasoning, split.cleanContent)
                }
            }

            // Fallback if a proxy returned non-streaming JSON despite stream=true
            if !sawSSE && accumulatedContent.isEmpty && !nonSSELines.isEmpty {
                let joined = nonSSELines.joined(separator: "\n")
                if let data = joined.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let choices = obj["choices"] as? [[String: Any]],
                   let message = choices.first?["message"] as? [String: Any] {
                    accumulatedReasoning = (message["reasoning_content"] as? String)
                        ?? (message["reasoning"] as? String)
                        ?? ""
                    accumulatedContent = (message["content"] as? String) ?? ""
                }
            }
        } else {
            // Non-streaming mode (stream: false): parse a single JSON response.
            let (data, response) = try await URLSession.shared.data(for: req)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let msg = String(data: data, encoding: .utf8) ?? ""
                throw HomeOrganizerError.api("HTTP \(http.statusCode): \(msg.prefix(200))")
            }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = obj["choices"] as? [[String: Any]],
                  let first = choices.first else {
                let msg = String(data: data, encoding: .utf8) ?? ""
                throw HomeOrganizerError.api(L("Could not parse AI response.") + (msg.isEmpty ? "" : ": \(msg.prefix(160))"))
            }
            if let message = first["message"] as? [String: Any] {
                accumulatedReasoning = (message["reasoning_content"] as? String)
                    ?? (message["reasoning"] as? String)
                    ?? ""
                accumulatedContent = (message["content"] as? String) ?? ""
            } else if let text = first["text"] as? String {
                accumulatedContent = text
            }
            let split = Self.extractThinking(from: accumulatedContent, explicitReasoning: accumulatedReasoning)
            onStreamUpdate(split.reasoning, split.cleanContent)
        }

        let finalSplit = Self.extractThinking(from: accumulatedContent, explicitReasoning: accumulatedReasoning)
        let parsed = try parseAIResponse(finalSplit.cleanContent, selectedPages: selectedPages, apps: apps)
        let finalReasoning = finalSplit.reasoning.isEmpty ? nil : finalSplit.reasoning
        return (parsed.reply, finalReasoning, parsed.plan, parsed.options)
    }

    private func parseAIResponse(
        _ raw: String,
        selectedPages: [Int],
        apps: [HomeScreenApp]
    ) throws -> (reply: String, plan: OrganizerPlan?, options: [String]) {
        // No JSON at all → the model answered conversationally (common on multi-turn follow-ups).
        // Show it as a plain reply instead of erroring, so the chat keeps going.
        guard let start = raw.firstIndex(of: "{"),
              let end = raw.lastIndex(of: "}"),
              start <= end else {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return (text.isEmpty ? L("Plan ready.") : text, nil, [])
        }
        let jsonStr = String(raw[start...end])
        guard let data = jsonStr.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // Looked like JSON but didn't parse → fall back to the raw prose rather than hard-failing.
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return (text.isEmpty ? L("Plan ready.") : text, nil, [])
        }

        let reply = (dict["reply"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? L("Plan ready.")
        let actionStr = (dict["action"] as? String)?.lowercased() ?? "none"
        let action = OrganizerActionKind(rawValue: actionStr) ?? .none
        let descending = (dict["descending"] as? Bool) ?? false
        let dissolveFolders = (dict["dissolveFolders"] as? Bool) ?? false
        // Optional quick-reply chips, offered when the model asks the user to choose a path.
        let options: [String] = ((dict["options"] as? [Any])?.compactMap {
            ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        } ?? []).filter { !$0.isEmpty }.prefix(4).map { $0 }

        guard action != .none else {
            return (reply, nil, options)
        }

        if action == .sort {
            let sortedApps = apps.sorted { a, b in
                let cmp = a.displayName.localizedStandardCompare(b.displayName)
                return descending ? (cmp == .orderedDescending) : (cmp == .orderedAscending)
            }
            let plan = OrganizerPlan(
                action: .sort,
                descending: descending,
                dissolveFolders: dissolveFolders,
                selectedPages: selectedPages,
                folders: [],
                remainingLoose: sortedApps,
                summaryText: descending ? L("Sort apps (Z → A)") : L("Sort apps (A → Z)")
            )
            return (reply, plan, options)
        }

        if action == .dissolve {
            let plan = OrganizerPlan(
                action: .dissolve,
                descending: false,
                dissolveFolders: true,
                selectedPages: selectedPages,
                folders: [],
                remainingLoose: apps,
                summaryText: L("Dissolve all folders on selected pages")
            )
            return (reply, plan, options)
        }

        // action == .group: sanitize folder definitions & sort by folder name length ascending
        var usedIndices = Set<Int>()
        var folders: [OrganizerFolderPlan] = []
        if let rawFolders = dict["folders"] as? [[String: Any]] {
            for f in rawFolders {
                let rawName = (f["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let name = String(rawName.prefix(Self.folderNameLimit))
                guard !name.isEmpty else { continue }
                let nums = (f["apps"] as? [Any])?.compactMap { v -> Int? in
                    if let n = v as? Int { return n }
                    if let s = v as? String { return Int(s) }
                    return nil
                } ?? []
                var picked: [HomeScreenApp] = []
                for n in nums {
                    let idx = n - 1
                    if idx >= 0 && idx < apps.count && usedIndices.insert(idx).inserted {
                        picked.append(apps[idx])
                    }
                }
                if !picked.isEmpty {
                    folders.append(OrganizerFolderPlan(name: name, apps: picked))
                }
            }
        }

        let sortedFolders = Self.sortFoldersByNameLength(folders)
        let remaining = apps.enumerated().compactMap { idx, app in
            usedIndices.contains(idx) ? nil : app
        }

        guard !sortedFolders.isEmpty else {
            return (reply, nil, options)
        }

        let plan = OrganizerPlan(
            action: .group,
            descending: false,
            dissolveFolders: dissolveFolders,
            selectedPages: selectedPages,
            folders: sortedFolders,
            remainingLoose: remaining,
            summaryText: String(format: L("%d folders · %d apps grouped"), sortedFolders.count, usedIndices.count)
        )
        return (reply, plan, options)
    }
}

@MainActor
final class HomeOrganizerModel: ObservableObject {
    @Published var pages: [HomePageSummary] = []
    @Published var selectedPages: Set<Int> = []
    @Published var snapshots: [LayoutSnapshot] = []
    @Published var apiConfig: OrganizerAPIConfig = HomeOrganizerStore.shared.loadAPIConfig()
    @Published var messages: [OrganizerChatMessage] = []
    @Published var streamingReasoning = ""
    @Published var streamingText = ""
    @Published var isGenerating = false
    /// Seconds elapsed in the current reasoning phase, driven by a 1s ticker while thinking.
    @Published var thinkingElapsed = 0
    private var thinkingTimer: Timer?
    private var thinkingStart: Date?
    /// Throttles streaming UI updates so a fast token stream doesn't re-run the whole view body
    /// (and every miniature Canvas) on each chunk.
    private var lastStreamUIUpdate = Date.distantPast
    @Published var includeFoldersForAI = false
    @Published var previewingPlan: OrganizerPlan?

    @Published var availableModels: [String] = []
    @Published var isFetchingModels = false
    @Published var modelFetchError: String?

    @Published var busy = false
    @Published var busyTitle = ""
    @Published var log: [String] = []
    @Published var alertMessage: String?
    @Published var suggestRespring = false
    @Published var loaded = false

    private var streamTask: Task<Result<(String, String?, OrganizerPlan?, [String]), Error>, Never>?

    var hasOriginalBackup: Bool { HomeOrganizerStore.shared.hasOriginalBackup }
    var originalBackupDate: Date? { HomeOrganizerStore.shared.originalBackupDate }

    func refreshSnapshots() {
        snapshots = HomeOrganizerStore.shared.loadSnapshots()
    }

    func load(force: Bool = false) async {
        guard force || !loaded else { return }
        busy = true
        busyTitle = L("Scanning Home Screen…")
        let result: Result<([HomePageSummary], [LayoutSnapshot]), Error> = await Task.detached(priority: .userInitiated) {
            do {
                let p = try HomeOrganizerStore.shared.scanPages()
                let s = HomeOrganizerStore.shared.loadSnapshots()
                return .success((p, s))
            } catch {
                return .failure(error)
            }
        }.value
        busy = false
        switch result {
        case .success(let (p, s)):
            withAnimation(.snappy(duration: 0.22)) {
                pages = p
                snapshots = s
                if selectedPages.isEmpty {
                    selectedPages = Set(p.map(\.index))
                } else {
                    let valid = selectedPages.intersection(Set(p.map(\.index)))
                    selectedPages = valid.isEmpty ? Set(p.map(\.index)) : valid
                }
            }
            loaded = true
        case .failure(let err):
            alertMessage = L("Failed: ") + err.localizedDescription
        }
    }

    func saveAPIConfig() {
        HomeOrganizerStore.shared.saveAPIConfig(apiConfig)
    }

    func fetchModels() async {
        guard !isFetchingModels else { return }
        isFetchingModels = true
        modelFetchError = nil
        saveAPIConfig()
        let cfg = apiConfig
        do {
            let ids = try await HomeOrganizerStore.shared.fetchModels(config: cfg)
            availableModels = ids
            if apiConfig.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let first = ids.first {
                apiConfig.model = first
            }
            saveAPIConfig()
        } catch {
            modelFetchError = error.localizedDescription
        }
        isFetchingModels = false
    }

    /// Prepares a preview plan for local quick actions so the user always previews before applying.
    func prepareQuickActionPreview(_ action: OrganizerActionKind, descending: Bool = false,
                                   sortKey: OrganizerSortKey = .name) async {
        let sorted = selectedPages.sorted()
        guard !sorted.isEmpty else {
            alertMessage = L("Select at least one page.")
            return
        }
        let result: Result<OrganizerPlan, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let plan = try HomeOrganizerStore.shared.buildQuickPlan(
                    action,
                    descending: descending,
                    selectedPages: sorted,
                    sortKey: sortKey
                )
                return .success(plan)
            } catch {
                return .failure(error)
            }
        }.value
        switch result {
        case .success(let plan):
            previewingPlan = plan
        case .failure(let err):
            alertMessage = L("Failed: ") + err.localizedDescription
        }
    }

    func applyPlan(_ plan: OrganizerPlan) async {
        guard !busy else { return }
        busy = true
        busyTitle = L("Updating Home Screen…")
        let collector = LineCollector(tag: "organizer")
        let result: Result<([HomePageSummary], [LayoutSnapshot]), Error> = await Task.detached(priority: .userInitiated) {
            do {
                try HomeOrganizerStore.shared.applyPlan(plan) { collector.add($0) }
                let newPages = try HomeOrganizerStore.shared.scanPages()
                let newSnaps = HomeOrganizerStore.shared.loadSnapshots()
                return .success((newPages, newSnaps))
            } catch {
                collector.add("[Err] \(error.localizedDescription)")
                return .failure(error)
            }
        }.value
        busy = false
        log = collector.snapshot
        switch result {
        case .success(let (newPages, newSnaps)):
            withAnimation(.snappy(duration: 0.25)) {
                pages = newPages
                snapshots = newSnaps
                let valid = selectedPages.intersection(Set(newPages.map(\.index)))
                selectedPages = valid.isEmpty ? Set(newPages.map(\.index)) : valid
            }
            loaded = true
            suggestRespring = true
            alertMessage = L("Home Screen layout updated. Refresh SpringBoard to apply.")
        case .failure(let err):
            suggestRespring = false
            alertMessage = L("Failed: ") + err.localizedDescription
        }
    }

    func sendPrompt(_ text: String, images: [Data] = []) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isGenerating else { return }
        let sorted = selectedPages.sorted()
        guard !sorted.isEmpty else {
            alertMessage = L("Select at least one page.")
            return
        }
        guard apiConfig.isConfigured else {
            alertMessage = L("Configure API Base URL, API Key and Model first.")
            return
        }

        messages.append(OrganizerChatMessage(isUser: true, text: trimmed, reasoning: nil, plan: nil))
        isGenerating = true
        streamingReasoning = ""
        streamingText = ""
        thinkingTimer?.invalidate()
        thinkingTimer = nil
        thinkingStart = nil
        thinkingElapsed = 0
        lastStreamUIUpdate = .distantPast

        let cfg = apiConfig
        let hist = Array(messages.dropLast())
        let includeFolders = includeFoldersForAI
        // 1-based page numbers among the selection that carry widgets (can't be collapsed away).
        let widgetPageNumbers = pages
            .filter { sorted.contains($0.index) && $0.widgetCount > 0 }
            .map { $0.index + 1 }
            .sorted()

        // Keep the request alive for the grace period after the app is backgrounded, so a quick
        // switch away doesn't immediately drop the stream with "network connection lost".
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "FacetOrganizerStream")

        let task = Task.detached(priority: .userInitiated) { () -> Result<(String, String?, OrganizerPlan?, [String]), Error> in
            do {
                let apps = try HomeOrganizerStore.shared.collectApps(on: sorted, includeFolders: includeFolders)
                guard !apps.isEmpty else {
                    throw HomeOrganizerError.io(L("No apps found on the selected pages."))
                }
                let res = try await HomeOrganizerStore.shared.requestAIOrganize(
                    config: cfg,
                    selectedPages: sorted,
                    apps: apps,
                    history: hist,
                    userMessage: trimmed,
                    images: images,
                    widgetPageNumbers: widgetPageNumbers,
                    onStreamUpdate: { reasoning, content in
                        Task { @MainActor in
                            guard !Task.isCancelled else { return }
                            if !reasoning.isEmpty { self.beginThinkingIfNeeded() }
                            if !content.isEmpty, self.thinkingTimer != nil { self.freezeThinking() }
                            // Coalesce rapid chunks: refresh the UI at most ~10x/s. The final
                            // reply is rendered from the message, so dropped frames are harmless.
                            let now = Date()
                            guard now.timeIntervalSince(self.lastStreamUIUpdate) >= 0.1 else { return }
                            self.lastStreamUIUpdate = now
                            self.streamingReasoning = reasoning
                            self.streamingText = content
                        }
                    }
                )
                // The switch means the AI was given the contents of existing
                // folders. Apply the plan as if the user asked to dissolve them,
                // even when the model forgot to set dissolveFolders itself.
                if includeFolders, let plan = res.plan {
                    var amended = plan
                    amended.dissolveFolders = true
                    return .success((res.reply, res.reasoning, amended, res.options))
                }
                return .success(res)
            } catch {
                return .failure(error)
            }
        }
        streamTask = task
        let result = await task.value
        streamTask = nil
        freezeThinking()
        if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask) }

        let partialReasoning = streamingReasoning
        let secs = thinkingElapsed
        isGenerating = false
        streamingReasoning = ""
        streamingText = ""

        switch result {
        case .success(let (reply, reasoning, plan, options)):
            FacetLog.shared.append("[organizer] AI parsed: action=\(plan?.action.rawValue ?? "none"), folders=\(plan?.folders.count ?? 0), reply=\(reply.prefix(80))")
            var msg = OrganizerChatMessage(isUser: false, text: reply, reasoning: reasoning, plan: plan, thinkingSeconds: secs, options: options)
            if let plan {
                msg.previewPages = HomeOrganizerStore.simulatePreviewPages(plan: plan, currentPages: pages)
            }
            messages.append(msg)
        case .failure(let err):
            if err is CancellationError || (err as NSError).code == NSURLErrorCancelled {
                if !partialReasoning.isEmpty {
                    messages.append(OrganizerChatMessage(
                        isUser: false,
                        text: L("Generation stopped."),
                        reasoning: partialReasoning,
                        plan: nil,
                        thinkingSeconds: secs
                    ))
                }
                return
            }
            messages.append(OrganizerChatMessage(isUser: false, text: err.localizedDescription, reasoning: nil, plan: nil, isError: true))
        }
    }

    private func beginThinkingIfNeeded() {
        guard thinkingTimer == nil, thinkingStart == nil else { return }
        let start = Date()
        thinkingStart = start
        thinkingElapsed = 0
        thinkingTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let start = self.thinkingStart else { return }
                self.thinkingElapsed = Int(Date().timeIntervalSince(start))
            }
        }
    }

    private func freezeThinking() {
        thinkingTimer?.invalidate()
        thinkingTimer = nil
        if let start = thinkingStart {
            thinkingElapsed = max(thinkingElapsed, Int(Date().timeIntervalSince(start).rounded()))
        }
    }

    func stopGenerating() {
        streamTask?.cancel()
        streamTask = nil
    }

    func saveSnapshot(name: String) async {
        guard !busy else { return }
        busy = true
        busyTitle = L("Saving snapshot…")
        let collector = LineCollector(tag: "organizer")
        let result: Result<[LayoutSnapshot], Error> = await Task.detached(priority: .userInitiated) {
            do {
                _ = try HomeOrganizerStore.shared.saveSnapshot(name: name) { collector.add($0) }
                return .success(HomeOrganizerStore.shared.loadSnapshots())
            } catch {
                return .failure(error)
            }
        }.value
        busy = false
        log = collector.snapshot
        switch result {
        case .success(let snaps):
            snapshots = snaps
        case .failure(let err):
            alertMessage = L("Failed: ") + err.localizedDescription
        }
    }

    func restoreSnapshot(_ snap: LayoutSnapshot) async {
        guard !busy else { return }
        busy = true
        busyTitle = L("Restoring snapshot…")
        let collector = LineCollector(tag: "organizer")
        let result: Result<([HomePageSummary], [LayoutSnapshot]), Error> = await Task.detached(priority: .userInitiated) {
            do {
                try HomeOrganizerStore.shared.restoreSnapshot(snap) { collector.add($0) }
                let p = try HomeOrganizerStore.shared.scanPages()
                let s = HomeOrganizerStore.shared.loadSnapshots()
                return .success((p, s))
            } catch {
                return .failure(error)
            }
        }.value
        busy = false
        log = collector.snapshot
        switch result {
        case .success(let (newPages, newSnaps)):
            withAnimation(.snappy(duration: 0.25)) {
                pages = newPages
                snapshots = newSnaps
                selectedPages = Set(newPages.map(\.index))
            }
            loaded = true
            suggestRespring = true
            alertMessage = L("Layout snapshot restored. Refresh SpringBoard to apply.")
        case .failure(let err):
            suggestRespring = false
            alertMessage = L("Failed: ") + err.localizedDescription
        }
    }

    func deleteSnapshot(_ snap: LayoutSnapshot) {
        HomeOrganizerStore.shared.deleteSnapshot(snap)
        snapshots = HomeOrganizerStore.shared.loadSnapshots()
    }

    func restoreOriginal() async {
        guard !busy else { return }
        busy = true
        busyTitle = L("Restoring…")
        let collector = LineCollector(tag: "organizer")
        let result: Result<([HomePageSummary], [LayoutSnapshot]), Error> = await Task.detached(priority: .userInitiated) {
            do {
                try HomeOrganizerStore.shared.restoreOriginal { collector.add($0) }
                let p = try HomeOrganizerStore.shared.scanPages()
                let s = HomeOrganizerStore.shared.loadSnapshots()
                return .success((p, s))
            } catch {
                return .failure(error)
            }
        }.value
        busy = false
        log = collector.snapshot
        switch result {
        case .success(let (newPages, newSnaps)):
            withAnimation(.snappy(duration: 0.25)) {
                pages = newPages
                snapshots = newSnaps
                selectedPages = Set(newPages.map(\.index))
            }
            loaded = true
            suggestRespring = true
            alertMessage = L("Original Home Screen layout restored. Refresh SpringBoard to apply.")
        case .failure(let err):
            suggestRespring = false
            alertMessage = L("Failed: ") + err.localizedDescription
        }
    }
}
