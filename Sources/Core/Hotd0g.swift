// SPDX-License-Identifier: GPL-3.0-only
//
//  Hotd0g.swift
//  Swift wrapper over the AirBeep hotd0g shim (Hotd0gShim.{h,m}).
//
//  The shim reconnects after an interrupted/invalidated XPC connection and
//  writes files in place with open(O_WRONLY|O_TRUNC) instead of Foundation's
//  atomic temp-file + rename, which the granted sandbox extension does not
//  always cover. Facet's status-bar and call-tone tools go through it.
//

import Foundation
import Darwin

enum Hotd0gError: LocalizedError {
    case xpc(String)
    case access(String)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .xpc(let s):
            let lower = s.lowercased()
            if Hotd0g.bundleMismatch()
                || lower.contains("interrupted")
                || lower.contains("invalidated")
                || lower.contains("4097")
                || lower.contains("could not create") {
                return L("Signing / Bundle ID mismatch: the system helper rejected the XPC connection. Set the app's Bundle ID to match your certificate's App ID when signing, or install via SideStore / AltStore / LiveContainer / a wildcard certificate.")
            }
            return L("Could not reach the helper service: ") + s
        case .access(let s): return L("Could not obtain access: ") + s
        case .io(let s): return L("Read/write failed: ") + s
        }
    }
}

enum Hotd0g {
    // The Objective-C transport has one pending XPC reply/error slot. All
    // features share it, so a per-feature lock cannot prevent overlapping calls.
    // Recursive locking keeps grant + create/remove sequences together when
    // they call another wrapper method on the same worker thread.
    private static let transportLock = NSRecursiveLock()

    private static func withTransportLock<T>(_ operation: () throws -> T) rethrows -> T {
        transportLock.lock()
        defer { transportLock.unlock() }
        return try operation()
    }

    // MARK: - Dictionary helpers

    private static func dict(_ value: Any?) -> [String: Any] {
        if let d = value as? [String: Any] { return d }
        if let d = value as? NSDictionary {
            var out: [String: Any] = [:]
            for (k, v) in d { if let k = k as? String { out[k] = v } }
            return out
        }
        return [:]
    }

    private static func check(_ result: [String: Any]) throws {
        if result["ok"] as? Bool == true { return }
        let stage = result["stage"] as? String ?? "?"
        let detail = result["detail"] as? String ?? "unknown"
        switch stage {
        case "connect", "interrupted", "timeout": throw Hotd0gError.xpc(detail)
        case "open", "read", "write": throw Hotd0gError.io(detail)
        default: throw Hotd0gError.access(detail)
        }
    }

    // MARK: - External sandbox tokens (blobswap / hotd0g helper compatibility)

    private static let tokenDefaultsKey = "Facet.sandboxTokens.v1"
    private static let tokenLock = NSLock()
    private static var consumedRoots: Set<String> = []

    static var activeTokenPaths: [String] {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        return consumedRoots.sorted()
    }

    static var savedTokenStrings: [String] {
        UserDefaults.standard.stringArray(forKey: tokenDefaultsKey) ?? []
    }

    private static func extractPath(from token: String) -> String? {
        let parts = token.split(separator: ";")
        guard let last = parts.last else { return nil }
        let path = String(last).trimmingCharacters(in: .whitespacesAndNewlines)
        return path.hasPrefix("/") ? path : nil
    }

    private static func normalizePath(_ path: String) -> String {
        var p = path
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        if p.hasPrefix("/var/") { p = "/private" + p }
        return p
    }

    static func hasTokenCoverage(for path: String) -> Bool {
        if isUnsandboxed { return true }
        let target = normalizePath(path)
        tokenLock.lock()
        let roots = consumedRoots
        tokenLock.unlock()
        for root in roots {
            if target == root || target.hasPrefix(root + "/") {
                return true
            }
        }
        return false
    }

    /// Consumes any previously saved external sandbox tokens on launch.
    @discardableResult
    static func consumeSavedTokens() -> [String] {
        let saved = savedTokenStrings
        guard !saved.isEmpty else { return [] }
        var okRoots: Set<String> = []
        for raw in saved {
            if hd_consume_token(raw) >= 0, let p = extractPath(from: raw) {
                okRoots.insert(normalizePath(p))
            }
        }
        tokenLock.lock()
        consumedRoots.formUnion(okRoots)
        let all = consumedRoots.sorted()
        tokenLock.unlock()
        return all
    }

    /// Parses one or more newline-separated sandbox-extension tokens (e.g. copied
    /// from YangJiiii/blobswap), consumes them immediately, and persists valid ones.
    @discardableResult
    static func importTokens(_ raw: String) -> (consumed: Int, paths: [String]) {
        let candidates = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var validTokens = savedTokenStrings
        var consumedCount = 0
        var addedPaths: [String] = []

        for tok in candidates {
            if hd_consume_token(tok) >= 0 {
                consumedCount += 1
                if let p = extractPath(from: tok) {
                    let norm = normalizePath(p)
                    tokenLock.lock()
                    consumedRoots.insert(norm)
                    tokenLock.unlock()
                    addedPaths.append(norm)
                }
                if !validTokens.contains(tok) {
                    validTokens.append(tok)
                }
            }
        }
        if consumedCount > 0 {
            UserDefaults.standard.set(validTokens, forKey: tokenDefaultsKey)
        }
        return (consumedCount, addedPaths)
    }

    static func clearImportedTokens() {
        UserDefaults.standard.removeObject(forKey: tokenDefaultsKey)
        tokenLock.lock()
        consumedRoots.removeAll()
        tokenLock.unlock()
    }

    // MARK: - Activation helper (issue tokens for other Bundle IDs)

    /// Roots granted and issued by the activation helper, matching
    /// YangJiiii/blobswap's hotd0g helper.
    static let helperRoots = [
        "/private/var/mobile/Containers/Data/Application",
        "/private/var/mobile/Media",
        "/private/var/mobile/Library",
    ]

    private static let helperTokenDefaultsKey = "Facet.helperToken.v1"
    private static var helperActivatedFlag = false

    static var isHelperActivatedThisSession: Bool {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        return helperActivatedFlag
    }

    static var lastHelperToken: String {
        get { UserDefaults.standard.string(forKey: helperTokenDefaultsKey) ?? "" }
        set {
            if newValue.isEmpty {
                UserDefaults.standard.removeObject(forKey: helperTokenDefaultsKey)
                tokenLock.lock()
                helperActivatedFlag = false
                tokenLock.unlock()
            } else {
                UserDefaults.standard.set(newValue, forKey: helperTokenDefaultsKey)
            }
        }
    }

    struct HelperActivationResult {
        let tokens: [String]
        let paths: [String]
        let errors: [String]

        var combinedToken: String { tokens.joined(separator: "\n") }
        var succeeded: Bool { !tokens.isEmpty }
    }

    /// Grants the three supported roots and issues transferable read-write
    /// sandbox-extension tokens that another Bundle ID can consume through
    /// `importTokens(_:)`. Mirrors the activation helper in
    /// YangJiiii/blobswap, so a different Bundle ID (including another Facet
    /// build) can run alongside this one on a single explicit App ID profile.
    static func activateHelper() -> HelperActivationResult {
        var tokens: [String] = []
        var paths: [String] = []
        var errors: [String] = []

        for root in helperRoots {
            var resolved = normalizePath(root)
            if !hasTokenCoverage(for: root) {
                let grant = withTransportLock { dict(hd_grant_path(root)) }
                guard grant["ok"] as? Bool == true else {
                    let detail = grant["detail"] as? String ?? "unknown"
                    errors.append(root + ": " + detail)
                    continue
                }
                if let granted = grant["path"] as? String, !granted.isEmpty {
                    resolved = normalizePath(granted)
                }
            }
            guard let token = hd_issue_token(resolved), !token.isEmpty else {
                errors.append(root + ": " + L("Could not issue token."))
                continue
            }
            if hd_consume_token(token) < 0 {
                errors.append(root + ": " + L("Issued token could not be consumed."))
                continue
            }
            tokens.append(token)
            paths.append(resolved)
        }

        let combined = tokens.joined(separator: "\n")
        if !combined.isEmpty {
            lastHelperToken = combined
            tokenLock.lock()
            helperActivatedFlag = true
            tokenLock.unlock()
        }
        return HelperActivationResult(tokens: tokens, paths: paths, errors: errors)
    }

    // MARK: - Connection

    @discardableResult
    static func connect() -> Bool {
        if isUnsandboxed || !activeTokenPaths.isEmpty { return true }
        return withTransportLock { dict(hd_connect())["ok"] as? Bool == true }
    }

    /// True when the binary carries the TrollStore no-sandbox entitlement, so
    /// every system path is reachable with a plain syscall and hotd0g's XPC
    /// grant dance is unnecessary. Probed once against a directory no sandboxed
    /// app can open and no hotd0g token ever covers, so token order can't fool it.
    static let isUnsandboxed: Bool = {
        let fd = open("/private/var/mobile", O_RDONLY | O_DIRECTORY)
        if fd >= 0 { close(fd); return true }
        return false
    }()

    static func grant(_ path: String) throws {
        if isUnsandboxed { return }
        if hasTokenCoverage(for: path) { return }
        try withTransportLock { try check(dict(hd_grant_path(path))) }
    }

    // MARK: - File I/O

    /// Reads a whole file, or nil when it does not exist.
    static func readOptional(_ path: String) throws -> Data? {
        if hasTokenCoverage(for: path) {
            var fd: Int32 = -1
            repeat { fd = open(path, O_RDONLY) } while fd < 0 && errno == EINTR
            if fd < 0 {
                if errno == ENOENT { return nil }
                throw Hotd0gError.io(String(cString: strerror(errno)) + " (open)")
            }
            defer { close(fd) }
            var out = Data()
            var buf = [UInt8](repeating: 0, count: 16384)
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n < 0 && errno == EINTR { continue }
                if n > 0 {
                    out.append(contentsOf: buf[0..<n])
                } else if n == 0 {
                    break
                } else {
                    throw Hotd0gError.io(String(cString: strerror(errno)) + " (read)")
                }
            }
            return out
        }
        return try withTransportLock {
            let result = dict(hd_read_file(path))
            if result["ok"] as? Bool == true { return result["data"] as? Data ?? Data() }
            if (result["errnoValue"] as? NSNumber)?.int32Value == ENOENT { return nil }
            try check(result)
            return nil
        }
    }

    private static func writeDescriptor(_ fd: Int32, _ data: Data) throws {
        var writeErrno: Int32 = 0
        var ok = true
        data.withUnsafeBytes { raw in
            var remaining = raw.count
            var base = raw.baseAddress
            while remaining > 0 {
                guard let ptr = base else { break }
                let n = Darwin.write(fd, ptr, remaining)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 {
                    writeErrno = n < 0 ? errno : EIO
                    ok = false
                    break
                }
                remaining -= n
                base = ptr.advanced(by: n)
            }
        }
        if !ok {
            throw Hotd0gError.io(String(cString: strerror(writeErrno)) + " (write)")
        }
        var truncRes: Int32 = 0
        repeat { truncRes = Darwin.ftruncate(fd, off_t(data.count)) } while truncRes < 0 && errno == EINTR
        guard truncRes == 0 else {
            throw Hotd0gError.io(String(cString: strerror(errno)) + " (ftruncate)")
        }
        var syncRes: Int32 = 0
        repeat { syncRes = Darwin.fsync(fd) } while syncRes < 0 && errno == EINTR
        guard syncRes == 0 else {
            throw Hotd0gError.io(String(cString: strerror(errno)) + " (fsync)")
        }
    }

    /// Writes in place without pre-truncating on open (truncates only after all
    /// bytes land, retrying on EINTR). The file must already exist.
    static func write(_ path: String, _ data: Data) throws {
        if hasTokenCoverage(for: path) {
            var fd: Int32 = -1
            repeat { fd = open(path, O_WRONLY) } while fd < 0 && errno == EINTR
            guard fd >= 0 else {
                throw Hotd0gError.io(String(cString: strerror(errno)) + " (open)")
            }
            var needsClose = true
            defer { if needsClose { close(fd) } }
            setNoProtection(fd, (path as NSString).lastPathComponent)
            try writeDescriptor(fd, data)
            needsClose = false
            guard close(fd) == 0 else {
                throw Hotd0gError.io(String(cString: strerror(errno)) + " (close)")
            }
            return
        }
        try withTransportLock { try check(dict(hd_write_file(path, data))) }
    }

    /// Writes, creating the file if needed: grant the parent directory, then
    /// open with O_CREAT (without O_TRUNC so a failed write does not zero out
    /// an existing file before bytes are written).
    static func writeCreating(_ path: String, _ data: Data) throws {
        try withTransportLock {
            let dir = (path as NSString).deletingLastPathComponent
            try grant(dir)
            try openWriteCreate(path, data, regrantDir: dir)
        }
    }

    /// Open with O_CREAT. fcntl can't move an existing file off its protection class on
    /// this FileProvider-brokered path (it returns success but the class stays C), so new
    /// files are created directly in class D instead. Falls back to a plain open if the
    /// dprotected call isn't available. The WebClip extension builds Hotd0g too but
    /// doesn't link the shim, so it keeps the plain open.
    private static func openCreate(_ path: String) -> Int32 {
        var fd: Int32 = -1
        #if WIDGET_EXTENSION
        repeat { fd = open(path, O_CREAT | O_WRONLY, 0o644) } while fd < 0 && errno == EINTR
        #else
        repeat { fd = facet_open_dprotected(path, O_CREAT | O_WRONLY, protectionClassNone, 0o644) } while fd < 0 && errno == EINTR
        if fd < 0, errno != EACCES, errno != EPERM {
            repeat { fd = open(path, O_CREAT | O_WRONLY, 0o644) } while fd < 0 && errno == EINTR
        }
        #endif
        return fd
    }

    private static func openWriteCreate(_ path: String, _ data: Data, regrantDir dir: String) throws {
        var fd = openCreate(path)
        if fd < 0, errno == EACCES || errno == EPERM {
            try grant(dir)
            fd = openCreate(path)
        }
        guard fd >= 0 else {
            throw Hotd0gError.io(String(cString: strerror(errno)) + " (open)")
        }
        var needsClose = true
        defer { if needsClose { close(fd) } }
        setNoProtection(fd, (path as NSString).lastPathComponent)
        try writeDescriptor(fd, data)
        needsClose = false
        guard close(fd) == 0 else {
            throw Hotd0gError.io(String(cString: strerror(errno)) + " (close)")
        }
    }

    private static let fSetProtectionClass: Int32 = 64
    private static let fGetProtectionClass: Int32 = 63
    private static let protectionClassNone: Int32 = 4  // PROTECTION_CLASS_D

    /// Drop a file or directory's data protection to class D (none) so it stays readable
    /// at a cold boot, before the first unlock. Without it SpringBoard can't read a
    /// WebClip's icon — or traverse its directory — when it builds the Home Screen, so it
    /// shows grey placeholders until a respring. Reads the class back and logs on
    /// mismatch, since this can only be checked on-device. Best-effort: the device is
    /// unlocked while applying, so the change is allowed.
    private static func setNoProtection(_ fd: Int32, _ label: String) {
        let set = fcntl(fd, fSetProtectionClass, protectionClassNone)
        let got = fcntl(fd, fGetProtectionClass)
        if set != 0 || got != protectionClassNone {
            FacetLog.shared.append("[protection] \(label): set=\(set) errno=\(errno) class=\(got) (want \(protectionClassNone))")
        }
    }

    /// A directory in class C can't be traversed before first unlock, so its files are
    /// unreachable at a cold boot even when they're class D themselves. Drop the class on
    /// the directory too.
    private static func setDirNoProtection(_ path: String, _ label: String) {
        let fd = open(path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        setNoProtection(fd, label)
    }

    /// Transactional write with byte-for-byte readback verification and automatic
    /// rollback to the prior file state if writing or verification fails.
    static func writeVerified(_ path: String, _ data: Data, creating: Bool) throws {
        try withTransportLock {
            let previous = try readOptional(path)
            do {
                if creating {
                    try writeCreating(path, data)
                } else {
                    try write(path, data)
                }
                guard let actual = try readOptional(path), actual == data else {
                    throw Hotd0gError.io("readback mismatch after writing \((path as NSString).lastPathComponent)")
                }
            } catch {
                if let previous {
                    try? writeCreating(path, previous)
                } else if creating {
                    try? remove(path)
                }
                throw error
            }
        }
    }

    /// Removes a file after granting its parent directory.
    static func remove(_ path: String) throws {
        try withTransportLock {
            let dir = (path as NSString).deletingLastPathComponent
            try grant(dir)
            if unlink(path) != 0, errno != ENOENT {
                throw Hotd0gError.io(String(cString: strerror(errno)) + " (unlink)")
            }
        }
    }

    /// Grants access to the nearest existing ancestor and creates `path` (including intermediate directories).
    static func ensureDirectory(_ path: String) throws {
        let norm = normalizePath(path)
        var probe = norm
        while probe.count > 1 {
            var st = stat()
            if stat(probe, &st) == 0 {
                try? grant(probe)
                break
            }
            let parent = (probe as NSString).deletingLastPathComponent
            if parent == probe { break }
            try? grant(parent)
            probe = parent
        }
        try? grant("/private/var/mobile/Library")

        let comps = norm.split(separator: "/").map(String.init)
        var current = ""
        for comp in comps {
            current += "/" + comp
            var st = stat()
            if stat(current, &st) == 0 { continue }
            if mkdir(current, 0o755) != 0 && errno != EEXIST {
                let parent = (current as NSString).deletingLastPathComponent
                try? grant(parent)
                if mkdir(current, 0o755) != 0 && errno != EEXIST {
                    throw Hotd0gError.io("mkdir \((current as NSString).lastPathComponent): " + String(cString: strerror(errno)))
                }
            }
        }
        setDirNoProtection(norm, "dir \((norm as NSString).lastPathComponent)")
    }

    static func fileExists(_ path: String) -> Bool {
        let norm = normalizePath(path)
        let dir = (norm as NSString).deletingLastPathComponent
        try? grant(dir)
        var st = stat()
        if stat(norm, &st) == 0 { return true }
        try? grant("/private/var/mobile/Library")
        return stat(norm, &st) == 0
    }

    static func modificationDate(_ path: String) -> Date? {
        let norm = normalizePath(path)
        let dir = (norm as NSString).deletingLastPathComponent
        try? grant(dir)
        var st = stat()
        if stat(norm, &st) != 0 {
            try? grant("/private/var/mobile/Library")
            guard stat(norm, &st) == 0 else { return nil }
        }
        let sec = TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000
        return Date(timeIntervalSince1970: sec)
    }

    static func listDirectory(_ path: String) -> [String] {
        let norm = normalizePath(path)
        try? grant(norm)
        var dp = opendir(norm)
        if dp == nil {
            try? grant((norm as NSString).deletingLastPathComponent)
            try? grant("/private/var/mobile/Library")
            dp = opendir(norm)
        }
        guard let dirp = dp else { return [] }
        defer { closedir(dirp) }
        var out: [String] = []
        while let ent = readdir(dirp) {
            let name = withUnsafePointer(to: ent.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(ent.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." {
                out.append(name)
            }
        }
        return out.sorted()
    }

    static func removeDirectoryRecursive(_ path: String) {
        let norm = normalizePath(path)
        let dir = (norm as NSString).deletingLastPathComponent
        try? grant(dir)
        try? grant("/private/var/mobile/Library")
        var st = stat()
        guard lstat(norm, &st) == 0 else { return }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            for child in listDirectory(norm) {
                removeDirectoryRecursive(norm + "/" + child)
            }
            _ = rmdir(norm)
        } else {
            _ = unlink(norm)
        }
    }

    // MARK: - Immutable flag

    static func isLocked(_ path: String) -> Bool? {
        withTransportLock {
            let result = dict(hd_file_flags(path))
            guard result["ok"] as? Bool == true else { return nil }
            return (result["locked"] as? NSNumber)?.boolValue
        }
    }

    static func setLocked(_ path: String, _ locked: Bool) throws {
        try withTransportLock { try check(dict(hd_set_file_locked(path, locked))) }
    }

    // MARK: - Diagnostics / logging

    static func signingSummary() -> String {
        withTransportLock { dict(hd_signing_info())["summary"] as? String ?? "unknown" }
    }

    /// True when the signature's application-identifier belongs to another app.
    /// siriactionsd refuses such clients with 4097 on the first message, which
    /// looks like a permission bug but is really a signing-profile mismatch.
    static func bundleMismatch() -> Bool {
        withTransportLock {
            (dict(hd_signing_info())["bundleMismatch"] as? NSNumber)?.boolValue ?? false
        }
    }

    private static var loggerInstalled = false
    static func installLogger() {
        withTransportLock {
            guard !loggerInstalled else { return }
            loggerInstalled = true
            hd_set_logger { _, message in
                // The callback can arrive on an XPC thread while another thread
                // holds transportLock. Keep logging independent of that lock;
                // append enqueues its UI update without waiting for the main actor.
                guard let message else { return }
                FacetLog.shared.append("[hotd0g] " + String(cString: message))
            }
        }
    }
}
