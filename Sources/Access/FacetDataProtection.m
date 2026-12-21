// SPDX-License-Identifier: GPL-3.0-only
//
//  FacetDataProtection.m
//

#import "FacetDataProtection.h"
#import <sys/fcntl.h>

extern int open_dprotected_np(const char *path, int flags, int protection_class, int dpflags, ...);

int facet_open_dprotected(const char *path, int flags, int protectionClass, mode_t mode) {
    return open_dprotected_np(path, flags, protectionClass, 0, mode);
}
