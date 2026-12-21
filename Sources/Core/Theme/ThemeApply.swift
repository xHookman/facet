// SPDX-License-Identifier: GPL-3.0-only
//
//  ThemeApply.swift
//  The shared batch-apply core on top of IconThemeStore's per-app custom-icon
//  mechanism, plus the renderer that turns a matched theme pack into icons for it.
//  The glossy flow and the loose-PNG batch go through the same `applyIcons`.
//

import Foundation

extension IconThemeStore {

    struct ThemeApplyOutcome {
        var applied = 0
        var failed: [(bundleID: String, reason: String)] = []
    }

    /// Apply a batch of pre-rendered icons, skipping any that fail instead of stopping.
    /// Reuses `apply(_:)`, so the one-time IconState backup and per-icon validation
    /// apply, and the whole set is recoverable with `restoreAll()`.
    func applyIcons(_ icons: [(id: String, title: String, png: Data)],
                    hideOriginal: Bool, log: (String) -> Void) -> ThemeApplyOutcome {
        var outcome = ThemeApplyOutcome()
        for icon in icons {
            do {
                _ = try apply(bundleID: icon.id, title: icon.title,
                              iconPNG: icon.png, hideOriginal: hideOriginal, log: log)
                outcome.applied += 1
            } catch {
                outcome.failed.append((icon.id, error.localizedDescription))
                log("[skip] \(icon.id): \(error.localizedDescription)")
            }
        }
        return outcome
    }

    /// Render the icons a matched theme pack covers, ready for `applyIcons`.
    func packImports(_ match: ThemeMatch, iconSide: Int = 180,
                     log: (String) -> Void) -> [(id: String, title: String, png: Data)] {
        AppName.resolve(match.covered.map(\.bundleID))
        let options = ThemeIconRenderer.Options(side: iconSide)
        var imports: [(id: String, title: String, png: Data)] = []
        for covered in match.covered {
            guard let png = try? ThemeIconRenderer.renderPNG(candidates: covered.candidates, options: options) else {
                log("[skip] \(covered.bundleID): could not render icon")
                continue
            }
            imports.append((covered.bundleID, Self.friendlyName(for: covered.bundleID), png))
        }
        return imports
    }
}
