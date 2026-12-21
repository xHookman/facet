// SPDX-License-Identifier: GPL-3.0-only
//
//  ToolsView.swift
//  The Tools home: one row per tool.
//

import SwiftUI

struct ToolsView: View {
    @EnvironmentObject private var model: AppModel

    // Each section's rows, sorted by localized title length (short → long) at render time.
    private var systemTools: [ToolEntry] {
        ToolEntry.sortedByTitle([
            ToolEntry(icon: "dot.radiowaves.left.and.right",
                      title: L("AirDrop"),
                      detail: L("Keep “Everyone” permanently without 10-min limit"),
                      destination: AnyView(AirDropTool())),
            ToolEntry(icon: "applewatch.radiowaves.left.and.right",
                      title: L("Watch Pairing"),
                      detail: L("Unlock cross-version watchOS & legacy Watch pairing"),
                      destination: AnyView(WatchPairingTool())),
            ToolEntry(icon: "drop.halffull",
                      title: L("Liquid Glass"),
                      detail: L("Per-surface rim highlights, glass Dock & legacy apps"),
                      destination: AnyView(LiquidGlassTool())),
            ToolEntry(icon: "car.fill",
                      title: L("CarPlay Wallpaper"),
                      detail: L("Replace CarPlay Dark & Light wallpapers"),
                      destination: AnyView(CarPlayWallpaperTool())),
            ToolEntry(icon: "circle.grid.3x3.fill",
                      title: L("Passcode Theme"),
                      detail: L("Customize system passcode key artwork"),
                      destination: AnyView(LockScreenTool(refreshSpringBoard: { model.respring() }))),
            ToolEntry(icon: "square.grid.2x2",
                      title: L("Custom App Icons"),
                      detail: L("Replace icons & auto-hide originals"),
                      destination: AnyView(IconThemeTool())),
            ToolEntry(icon: "paintpalette",
                      title: L("Icon Themes"),
                      detail: L("Import an icon pack & apply it at once"),
                      destination: AnyView(ThemePackTool())),
            ToolEntry(icon: "sparkles",
                      title: L("AI Home Organizer"),
                      detail: L("AI grouping, sorting & layout snapshots"),
                      destination: AnyView(HomeOrganizerTool())),
            ToolEntry(icon: "app.badge",
                      title: L("App Badges"),
                      detail: L("Customize or clear Home Screen red badges"),
                      destination: AnyView(BadgeTool())),
            ToolEntry(icon: "cellularbars",
                      title: L("Status Bar"),
                      detail: L("Carrier, battery and bars (dual-SIM)"),
                      destination: AnyView(StatusBarTool())),
            ToolEntry(icon: "camera.aperture",
                      title: L("Camera"),
                      detail: L("Hidden camera switches"),
                      destination: AnyView(SpringBoardTool(domains: [.camera], titleKey: "Camera"))),
            ToolEntry(icon: "slider.horizontal.3",
                      title: L("System Tweaks"),
                      detail: L("Hidden preference toggles"),
                      destination: AnyView(SpringBoardTool(domains: [.springboard, .globalPreferences, .coreAnimation, .pasteboard, .accessibility, .safari, .softwareUpdateServices, .mobileSoftwareUpdate, .coreMotion, .chronod], titleKey: "System Tweaks"))),
            ToolEntry(icon: "waveform",
                      title: L("Call Recording Tones"),
                      detail: L("Silence the disclosure beeps"),
                      destination: AnyView(CallToneTool())),
        ])
    }

    private var utilityTools: [ToolEntry] {
        ToolEntry.sortedByTitle([
            ToolEntry(icon: "arrow.clockwise",
                      title: L("Refresh SpringBoard"),
                      detail: L("Reload the home screen to apply system changes"),
                      action: { model.respring() }),
            ToolEntry(icon: "arrow.left.arrow.right",
                      title: L("Transfer settings"),
                      detail: L("Import or export settings and presets"),
                      destination: AnyView(SettingsTransfer())),
            ToolEntry(icon: "terminal",
                      title: L("Session Log"),
                      detail: L("What each operation did"),
                      destination: AnyView(LogView())),
        ])
    }

    var body: some View {
        List {
            Section(L("Wallet")) {
                NavigationLink {
                    WalletCardTool()
                } label: {
                    ToolRow(icon: "creditcard",
                            title: L("Wallet Card Face"),
                            detail: L("Replace pass artwork"))
                }
            }

            Section(L("System")) {
                ForEach(systemTools) { tool in
                    toolRow(tool)
                }
            }

            Section {
                ForEach(utilityTools) { tool in
                    toolRow(tool)
                }
            }
        }
        .navigationTitle(Brand.name)
    }

    @ViewBuilder
    private func toolRow(_ tool: ToolEntry) -> some View {
        if let destination = tool.destination {
            NavigationLink {
                destination
            } label: {
                ToolRow(icon: tool.icon, title: tool.title, detail: tool.detail)
            }
        } else if let action = tool.action {
            Button(action: action) {
                ToolRow(icon: tool.icon, title: tool.title, detail: tool.detail)
            }
        }
    }
}

/// One tool row's data; sorted by title length within its section.
private struct ToolEntry: Identifiable {
    let id = UUID()
    let icon: String
    let title: String
    let detail: String
    var destination: AnyView?
    var action: (() -> Void)?

    init(icon: String, title: String, detail: String, destination: AnyView? = nil, action: (() -> Void)? = nil) {
        self.icon = icon
        self.title = title
        self.detail = detail
        self.destination = destination
        self.action = action
    }

    /// Short → long by the title's actual rendered width (so "AI 整理桌面" sorts by how wide it
    /// really is, not its raw character count), keeping the original order for ties.
    static func sortedByTitle(_ entries: [ToolEntry]) -> [ToolEntry] {
        let font = UIFont.preferredFont(forTextStyle: .body)
        func width(_ s: String) -> CGFloat {
            (s as NSString).size(withAttributes: [.font: font]).width
        }
        return entries.enumerated()
            .sorted { lhs, rhs in
                let lw = width(lhs.element.title)
                let rw = width(rhs.element.title)
                if abs(lw - rw) > 0.5 { return lw < rw }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }
}

struct ToolRow: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 34, height: 34)
                .facetGlassSurface(cornerRadius: 10)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
    }
}
