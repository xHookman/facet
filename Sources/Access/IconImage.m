// SPDX-License-Identifier: GPL-3.0-only
//
//  IconImage.m
//

#import "IconImage.h"
#import <objc/message.h>

UIImage * _Nullable FacetAppIconImage(NSString *bundleID) {
    if (bundleID.length == 0) return nil;

    // +[UIImage _applicationIconImageForBundleIdentifier:format:scale:]
    // format 2 == the Home Screen icon size (same value WQ Files uses).
    SEL sel = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:");
    if (![UIImage respondsToSelector:sel]) return nil;

    UIImage *(*send)(id, SEL, NSString *, int, CGFloat) =
        (UIImage *(*)(id, SEL, NSString *, int, CGFloat))objc_msgSend;
    UIImage *img = send([UIImage class], sel, bundleID, 2, (CGFloat)2.0);

    if (!img || !img.CGImage) return nil;
    return img;
}
