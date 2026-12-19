// SPDX-License-Identifier: GPL-3.0-only
//
//  ThemeApply.swift
//  Applies a whole icon-theme pack on top of the per-app custom-icon mechanism in
//  IconThemeStore: for every installed app the theme covers, render its icon and
//  create a WebClip that hides the original. restoreAll() removes the whole set and
//  brings the original layout back.
//

import Foundation

extension IconThemeStore {

    struct ThemeApplyOutcome {
        var applied = 0
        var failed: [(bundleID: String, reason: String)] = []
    }

    /// Apply every covered app from a matched theme. This reuses `apply(_:)`, so the
    /// one-time IconState backup and the per-icon validation already apply; a failure
    /// part-way through is recoverable with `restoreAll()`.
    func applyTheme(_ match: ThemeMatch, iconSide: Int = 180,
                    log: (String) -> Void) -> ThemeApplyOutcome {
        var outcome = ThemeApplyOutcome()
        let options = ThemeIconRenderer.Options(side: iconSide)
        // Fetch real app names once, up front, so every label is correct.
        AppName.resolve(match.covered.map(\.bundleID))
        for covered in match.covered {
            do {
                let png = try ThemeIconRenderer.renderPNG(candidates: covered.candidates, options: options)
                _ = try apply(bundleID: covered.bundleID,
                              title: Self.friendlyName(for: covered.bundleID),
                              iconPNG: png, hideOriginal: true, log: log)
                outcome.applied += 1
            } catch {
                outcome.failed.append((covered.bundleID, error.localizedDescription))
                log("[skip] \(covered.bundleID): \(error.localizedDescription)")
            }
        }
        return outcome
    }
}
