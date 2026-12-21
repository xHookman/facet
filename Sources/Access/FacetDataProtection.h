// SPDX-License-Identifier: GPL-3.0-only
//
//  FacetDataProtection.h
//  Create a file with an explicit data-protection class. open_dprotected_np lives in
//  libSystem but isn't exported by Swift's Darwin module, and it's variadic (the mode
//  argument), so it has to be called from C to get the arm64 calling convention right.
//

#import <sys/types.h>

/// Like open(path, flags, mode) but sets the file's data-protection class at creation.
/// protectionClass 4 = PROTECTION_CLASS_D (NSFileProtectionNone). Returns a file
/// descriptor, or -1 with errno set.
int facet_open_dprotected(const char *path, int flags, int protectionClass, mode_t mode);
