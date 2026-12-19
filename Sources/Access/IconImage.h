// SPDX-License-Identifier: GPL-3.0-only
//
//  IconImage.h
//  The system-rendered icon for an installed app, via the private UIImage
//  selector LaunchServices exposes. No file access, no entitlement — the same
//  route WQ Files uses to show real icons under hotd0g.
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Returns the home-screen icon for a bundle identifier, or nil if iOS has none
/// (or only a placeholder). Safe to call for any id, including WebClip ids.
UIImage * _Nullable FacetAppIconImage(NSString *bundleID);

/// The app's user-facing localized name (e.g. "Photos", "Doctolib") from
/// LaunchServices, or nil if LaunchServices has none for this id.
NSString * _Nullable FacetAppDisplayName(NSString *bundleID);

/// The app's first registered URL scheme (e.g. "doctolib"), or nil if it has
/// none. Used so a launcher WebClip's fallback URL opens the app, not Safari.
NSString * _Nullable FacetAppURLScheme(NSString *bundleID);

NS_ASSUME_NONNULL_END
