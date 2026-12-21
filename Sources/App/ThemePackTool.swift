// SPDX-License-Identifier: GPL-3.0-only
//
//  ThemePackTool.swift
//  Import an icon-theme .zip and apply it in one go: every installed app the
//  theme covers gets a themed WebClip that hides the original. Removal reuses
//  IconThemeStore's restore-all.
//

import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ThemePackModel: ObservableObject {
    struct Preview {
        let name: String
        let match: ThemeMatch
        let installedCount: Int
    }

    @Published var busy = false
    @Published var busyTitle = ""
    @Published var log: [String] = []
    @Published var alertMessage: String?
    @Published var offerRespring = false
    @Published var preview: Preview?
    @Published var records: [ThemedIconRecord] = []
    @Published var hasBackup = false

    func refresh() {
        records = IconThemeStore.shared.loadRecords()
        hasBackup = IconThemeStore.shared.hasLayoutBackup
    }

    func importTheme(_ url: URL) async {
        guard !busy else { return }
        busy = true
        busyTitle = L("Reading theme…")
        log = []
        let result: Result<Preview, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                // Copy the picked file into our own storage first — a security-scoped /
                // sandboxed URL (e.g. via LiveContainer) often can't be opened in place.
                let data = try Data(contentsOf: url)
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString).appendingPathExtension("zip")
                try data.write(to: tmp)
                defer { try? FileManager.default.removeItem(at: tmp) }
                let dir = try ThemeArchive.extract(tmp)
                let pack = try ThemePackParser.parse(directory: dir)
                let installed = (try? IconThemeStore.shared.scanHomeScreenApps())?.map(\.bundleID) ?? []
                let match = ThemeMatcher.match(installed: installed, pack: pack)
                return .success(Preview(name: pack.name, match: match, installedCount: installed.count))
            } catch {
                return .failure(error)
            }
        }.value
        busy = false
        switch result {
        case .success(let p) where p.match.covered.isEmpty:
            preview = nil
            alertMessage = L("This theme doesn't match any of your installed apps.")
        case .success(let p):
            preview = p
        case .failure(let error):
            preview = nil
            alertMessage = Self.describe(error)
        }
    }

    /// Human-readable reason for an import failure.
    static func describe(_ error: Error) -> String {
        switch error {
        case ThemeArchiveError.unreadableArchive:
            return L("This .zip is unreadable — likely an incomplete or corrupt download. Try downloading it again.")
        case ThemeArchiveError.tooManyEntries, ThemeArchiveError.tooLarge:
            return L("This theme archive is too large.")
        case ThemeArchiveError.unsafePath:
            return L("This theme archive contains an unsafe file path.")
        case ThemePackError.noIcons:
            return L("No app icons found in this theme (it needs PNG files named by bundle id, e.g. com.apple.camera.png).")
        case ThemePackError.notADirectory:
            return L("Couldn't open the extracted theme folder.")
        default:
            return L("Couldn't read the theme: ") + error.localizedDescription
        }
    }

    func applyPreview() async {
        guard !busy, let preview else { return }
        busy = true
        busyTitle = L("Applying theme…")
        log = []
        let collector = LineCollector(tag: "theme")
        let match = preview.match
        let outcome = await Task.detached(priority: .userInitiated) {
            let store = IconThemeStore.shared
            let imports = store.packImports(match, log: { collector.add($0) })
            return store.applyIcons(imports, hideOriginal: true, log: { collector.add($0) })
        }.value
        busy = false
        log = collector.snapshot
        self.preview = nil
        refresh()
        ThemeArchive.purgeImports()
        offerRespring = outcome.applied > 0
        var message = "\(outcome.applied) " + L("icon(s) applied.")
        if !outcome.failed.isEmpty { message += " \(outcome.failed.count) " + L("skipped.") }
        message += " " + L("Refresh SpringBoard to see them.")
        alertMessage = message
    }

    func applyGlossy(intensity: Double) async {
        guard !busy else { return }
        busy = true
        busyTitle = L("Applying glossy icons…")
        log = []
        let collector = LineCollector(tag: "gloss")
        let outcome = await Task.detached(priority: .userInitiated) {
            let store = IconThemeStore.shared
            // Already-themed apps show their WebClip on the Home Screen: map back to the app.
            let appForClip = Dictionary(store.loadRecords().map { ($0.webclipID, $0.bundleID) },
                                        uniquingKeysWith: { first, _ in first })
            var ids: [String] = []
            for app in (try? store.scanHomeScreenApps()) ?? [] {
                let id = appForClip[app.bundleID] ?? app.bundleID
                // Real apps have a dotted bundle id; other WebClips don't.
                if id.contains("."), !ids.contains(id) { ids.append(id) }
            }
            let imports = store.glossyImports(for: ids, options: .init(intensity: intensity),
                                              log: { collector.add($0) })
            return store.applyIcons(imports, hideOriginal: true, log: { collector.add($0) })
        }.value
        busy = false
        log = collector.snapshot
        refresh()
        offerRespring = outcome.applied > 0
        var message = "\(outcome.applied) " + L("icon(s) applied.")
        if !outcome.failed.isEmpty { message += " \(outcome.failed.count) " + L("skipped.") }
        message += " " + L("Refresh SpringBoard to see them.")
        alertMessage = message
    }

    func restoreAll() async {
        guard !busy else { return }
        busy = true
        busyTitle = L("Restoring…")
        log = []
        let collector = LineCollector(tag: "theme")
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
        refresh()
        switch result {
        case .success:
            offerRespring = true
            alertMessage = L("Theme removed and original layout restored. Refresh SpringBoard to apply.")
        case .failure(let error):
            offerRespring = false
            alertMessage = L("Failed: ") + error.localizedDescription
        }
    }
}

struct ThemePackTool: View {
    @EnvironmentObject private var app: AppModel
    @StateObject private var model = ThemePackModel()
    @State private var showImporter = false
    @State private var confirmRestore = false
    @State private var glossIntensity = 1.0

    var body: some View {
        List {
            Section {
                Button {
                    showImporter = true
                } label: {
                    Label(L("Import Theme (.zip)"), systemImage: "square.and.arrow.down")
                }
                .disabled(model.busy)
            } footer: {
                Text(L("Import an icon theme pack. Each matching app gets a themed WebClip and its original is hidden."))
            }

            if let preview = model.preview {
                Section(L("Preview")) {
                    LabeledContent(L("Theme"), value: preview.name)
                    LabeledContent(L("Matching apps"),
                                   value: "\(preview.match.covered.count) / \(preview.installedCount)")
                    Button {
                        Task { await model.applyPreview() }
                    } label: {
                        Label(L("Apply Theme"), systemImage: "checkmark.circle")
                    }
                    .disabled(model.busy || preview.match.covered.isEmpty)
                }
            }

            Section {
                VStack(alignment: .leading) {
                    Text(L("Intensity")) + Text(String(format: " %.0f%%", glossIntensity * 100))
                        .foregroundColor(.secondary)
                    Slider(value: $glossIntensity, in: 0.5...1.5, step: 0.1)
                }
                Button {
                    Task { await model.applyGlossy(intensity: glossIntensity) }
                } label: {
                    Label(L("Apply to All Apps"), systemImage: "sparkles")
                }
                .disabled(model.busy)
            } header: {
                Text(L("Glossy Icons (iOS 6)"))
            } footer: {
                Text(L("Uses each app's current official icon from the App Store and adds the iOS 6 shine and bevel on top."))
            }

            if model.hasBackup || !model.records.isEmpty {
                Section {
                    Button(role: .destructive) {
                        confirmRestore = true
                    } label: {
                        Label(L("Remove Theme & Restore Layout"), systemImage: "arrow.uturn.backward")
                    }
                    .disabled(model.busy)
                } footer: {
                    Text(L("After a refresh, iOS puts the original apps back on new pages at the end of the Home Screen. To hide them, press and hold an empty spot, tap the row of page dots, and uncheck those pages — the apps stay in the App Library and in Search."))
                }
            }
        }
        .navigationTitle(L("Icon Packs & Glossy"))
        .navigationBarTitleDisplayMode(.inline)
        .task { model.refresh() }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.zip]) { result in
            if case .success(let url) = result {
                Task { await model.importTheme(url) }
            }
        }
        .overlay { if model.busy { BusyOverlay(title: model.busyTitle, log: model.log) } }
        .animation(.easeInOut(duration: 0.18), value: model.busy)
        .alert(Brand.name, isPresented: Binding(
            get: { model.alertMessage != nil },
            set: { if !$0 { model.alertMessage = nil; model.offerRespring = false } }
        )) {
            if model.offerRespring {
                Button(L("Refresh SpringBoard")) {
                    model.alertMessage = nil
                    model.offerRespring = false
                    app.respring()
                }
                Button(L("Later"), role: .cancel) {
                    model.alertMessage = nil
                    model.offerRespring = false
                }
            } else {
                Button(L("OK")) { model.alertMessage = nil }
            }
        } message: {
            Text(model.alertMessage ?? "")
        }
        .background(
            Color.clear.alert(L("Remove theme?"), isPresented: $confirmRestore) {
                Button(L("Remove"), role: .destructive) {
                    Task { await model.restoreAll() }
                }
                Button(L("Cancel"), role: .cancel) {}
            } message: {
                Text(L("This removes all Facet WebClips and restores your original Home Screen layout."))
            }
        )
    }
}
