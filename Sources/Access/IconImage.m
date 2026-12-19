// SPDX-License-Identifier: GPL-3.0-only
//
//  IconImage.m
//  App-icon resolution cascade (approach adapted from WQ Files):
//    1. UIKit private icon API (_applicationIconImageForBundleIdentifier:format:scale:)
//    2. detect and reject the system's blank placeholder icon
//    3. fall back to LSApplicationProxy iconDataForVariant:, which still returns a
//       rendered icon on versions where the UIKit call only yields the placeholder
//  Reads no app bundles, so it needs no extra file access.
//

#import "IconImage.h"
#import <objc/message.h>

@interface UIImage (FacetPrivate)
+ (UIImage *)_applicationIconImageForBundleIdentifier:(NSString *)bid format:(int)fmt scale:(CGFloat)scale;
@end

// 12x12 RGBA fingerprint of an icon, to recognise iOS's blank placeholder.
static NSData *facet_icon_fingerprint(UIImage *img) {
    const size_t s = 12;
    uint8_t px[12 * 12 * 4] = {0};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, s, s, 8, s * 4, cs,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return nil;
    if (img.CGImage) CGContextDrawImage(ctx, CGRectMake(0, 0, s, s), img.CGImage);
    CGContextRelease(ctx);
    return [NSData dataWithBytes:px length:sizeof(px)];
}

static BOOL facet_fingerprints_match(NSData *a, NSData *b) {
    if (!a || !b || a.length != b.length) return NO;
    const uint8_t *x = a.bytes, *y = b.bytes;
    unsigned long diff = 0;
    for (NSUInteger i = 0; i < a.length; i++) diff += (unsigned long)abs((int)x[i] - (int)y[i]);
    return diff / a.length < 8;
}

static UIImage *facet_raw_icon(NSString *bundleID) {
    SEL sel = @selector(_applicationIconImageForBundleIdentifier:format:scale:);
    if (![UIImage respondsToSelector:sel]) return nil;
    CGFloat scale = 2.0;
    if (NSThread.isMainThread) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:UIWindowScene.class] &&
                scene.activationState == UISceneActivationStateForegroundActive) {
                scale = ((UIWindowScene *)scene).screen.scale;
                break;
            }
        }
    }
    // Request the light variant: in Dark Mode the API otherwise returns the dark /
    // tinted icon (iOS 18+), which is dim and desaturated and throws off colour analysis.
    __block UIImage *img = nil;
    void (^fetch)(void) = ^{
        img = [UIImage _applicationIconImageForBundleIdentifier:bundleID format:2 scale:scale];
    };
    if (@available(iOS 17.0, *)) {
        UITraitCollection *light = [UITraitCollection traitCollectionWithUserInterfaceStyle:UIUserInterfaceStyleLight];
        [light performAsCurrentTraitCollection:fetch];
    } else {
        fetch();
    }
    return img;
}

// LaunchServices keeps a rendered copy of every icon for SpringBoard.
static UIImage *facet_ls_proxy_icon(NSString *bundleID) {
    Class cls = NSClassFromString(@"LSApplicationProxy");
    SEL factory = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (!cls || ![cls respondsToSelector:factory]) return nil;
    id proxy = ((id (*)(id, SEL, id))objc_msgSend)(cls, factory, bundleID);
    if (!proxy) return nil;
    SEL plain = NSSelectorFromString(@"iconDataForVariant:");
    SEL withOptions = NSSelectorFromString(@"iconDataForVariant:withOptions:");
    NSArray *variants = @[@2, @1, @0];
    for (NSNumber *variant in variants) {
        id data = nil;
        @try {
            if ([proxy respondsToSelector:plain])
                data = ((id (*)(id, SEL, int))objc_msgSend)(proxy, plain, variant.intValue);
            else if ([proxy respondsToSelector:withOptions])
                data = ((id (*)(id, SEL, int, id))objc_msgSend)(proxy, withOptions, variant.intValue, nil);
        } @catch (NSException *__unused ex) {
            return nil;
        }
        if (![data isKindOfClass:NSData.class] || [data length] < 64) continue;
        UIImage *image = [UIImage imageWithData:data];
        if (image.CGImage) return image;
    }
    return nil;
}

NSString * _Nullable FacetAppDisplayName(NSString *bundleID) {
    if (bundleID.length == 0) return nil;
    Class cls = NSClassFromString(@"LSApplicationProxy");
    SEL factory = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (!cls || ![cls respondsToSelector:factory]) return nil;
    id proxy = ((id (*)(id, SEL, id))objc_msgSend)(cls, factory, bundleID);
    if (!proxy) return nil;
    // Prefer the user-facing localized name; fall back to the raw name.
    for (NSString *selName in @[@"localizedName", @"localizedNameForContext:", @"itemName"]) {
        SEL sel = NSSelectorFromString(selName);
        if (![proxy respondsToSelector:sel]) continue;
        id name = nil;
        @try {
            if ([selName hasSuffix:@":"])
                name = ((id (*)(id, SEL, id))objc_msgSend)(proxy, sel, nil);
            else
                name = ((id (*)(id, SEL))objc_msgSend)(proxy, sel);
        } @catch (NSException *__unused ex) { continue; }
        if ([name isKindOfClass:NSString.class] && [name length] > 0) return name;
    }
    return nil;
}

NSString * _Nullable FacetAppURLScheme(NSString *bundleID) {
    if (bundleID.length == 0) return nil;
    Class cls = NSClassFromString(@"LSApplicationProxy");
    SEL factory = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (!cls || ![cls respondsToSelector:factory]) return nil;
    id proxy = ((id (*)(id, SEL, id))objc_msgSend)(cls, factory, bundleID);
    if (!proxy) return nil;
    SEL sel = NSSelectorFromString(@"claimedURLSchemes");
    if (![proxy respondsToSelector:sel]) return nil;
    id schemes = nil;
    @try { schemes = ((id (*)(id, SEL))objc_msgSend)(proxy, sel); }
    @catch (NSException *__unused ex) { return nil; }
    if (![schemes isKindOfClass:NSArray.class]) return nil;
    for (id s in schemes) {
        if ([s isKindOfClass:NSString.class] && [s length] > 0) return s;
    }
    return nil;
}

UIImage * _Nullable FacetAppIconImage(NSString *bundleID) {
    if (bundleID.length == 0) return nil;

    UIImage *raw = facet_raw_icon(bundleID);

    // Fingerprint iOS's placeholder (the icon it draws for a non-existent app).
    static NSData *placeholder;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        placeholder = facet_icon_fingerprint(facet_raw_icon(@"com.facet.__no_such_app__"));
    });

    if (raw && raw.CGImage) {
        NSData *fp = facet_icon_fingerprint(raw);
        if (!(placeholder && facet_fingerprints_match(fp, placeholder))) {
            return raw; // a real, non-placeholder icon
        }
    }

    // UIKit only gave a placeholder (or nothing) — try LaunchServices.
    UIImage *proxy = facet_ls_proxy_icon(bundleID);
    if (proxy) return proxy;

    return nil; // no real colour available → this app sorts last
}
