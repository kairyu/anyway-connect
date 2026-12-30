import Foundation
import Security

// ── Is an installed root file this build's? ──────────────────────────────────
//
// The root copies under /usr/local/libexec/anyway-connect don't update when the app
// does, and an old wrapper or forwarder serving a newer app is exactly what the
// support-file check exists to catch. What counts as "the same file" differs by kind:
//
// - The scripts (route-wrapper.sh, vpnc-script) are copied verbatim, so their bytes
//   are their content.
// - The DNS forwarder is a signed executable, and its bytes are not its content.
//   build-app.sh signs it with `--timestamp`, and the CMS blob inside the signature
//   carries the signing time and Apple's timestamp token. A rebuild from unchanged
//   sources produces the same code, the same code directory and the same cdhash, but
//   a few hundred bytes of different signature: an app-only change made the installed
//   forwarder look stale, and live updates were refused until the user clicked Update.
//
// So the forwarder is compared by its code directory hash, which covers every code
// page, the identifier, the team, the flags and the entitlements, but not the
// signature that wraps it. The installed copy must also validate against that hash,
// so its pages are checked as well, not only the hash it claims.
enum SupportFileIdentity {

    /// A script copied verbatim: byte-identical.
    static func sameScript(bundled: String?, installed: String) -> Bool {
        guard let bundled, let x = FileManager.default.contents(atPath: bundled),
              let y = FileManager.default.contents(atPath: installed) else { return false }
        return x == y
    }

    /// A signed executable: byte-identical, or the same code signed again. False when
    /// either file is missing or the bundled one has no readable signature.
    ///
    /// Settings polls this every 2 s on the main thread, and once the bytes differ (the
    /// steady state after any app-only rebuild) the signature validation costs about
    /// 10 ms. So the answer is kept per pair of paths while both files' identity is
    /// unchanged: device, inode, size, and modification and status-change times to the
    /// nanosecond. Replacing either file, or writing to it in place, changes at least
    /// one of those, and the next call checks again.
    static func sameExecutable(bundled: String?, installed: String) -> Bool {
        guard let bundled else { return false }
        let key = bundled + "\u{0}" + installed
        // Stamped before the check, so a file changed while it runs is checked again.
        let b = FileStamp(bundled), i = FileStamp(installed)
        if let b, let i {
            lock.lock()
            let hit = cache[key]
            lock.unlock()
            if let hit, hit.bundled == b, hit.installed == i { return hit.same }
        }
        let same = checkExecutable(bundled: bundled, installed: installed)
        lock.lock()
        uncachedChecks += 1
        if let b, let i { cache[key] = Cached(bundled: b, installed: i, same: same) } else { cache[key] = nil }
        lock.unlock()
        return same
    }
    /// How many sameExecutable calls did the full check rather than answer from the
    /// cache; for the test.
    private(set) static var uncachedChecks = 0
    /// What identifies a file's current contents without reading them.
    private struct FileStamp: Equatable {
        var dev: Int64, ino: UInt64, size: Int64
        var mtime: timespec, ctime: timespec
        init?(_ path: String) {
            var st = stat()
            guard stat(path, &st) == 0 else { return nil }
            dev = Int64(st.st_dev); ino = UInt64(st.st_ino); size = Int64(st.st_size)
            mtime = st.st_mtimespec; ctime = st.st_ctimespec
        }
        static func == (a: FileStamp, b: FileStamp) -> Bool {
            a.dev == b.dev && a.ino == b.ino && a.size == b.size
                && a.mtime.tv_sec == b.mtime.tv_sec && a.mtime.tv_nsec == b.mtime.tv_nsec
                && a.ctime.tv_sec == b.ctime.tv_sec && a.ctime.tv_nsec == b.ctime.tv_nsec
        }
    }
    private struct Cached { var bundled: FileStamp, installed: FileStamp, same: Bool }
    private static var cache: [String: Cached] = [:]
    private static let lock = NSLock()
    private static func checkExecutable(bundled: String, installed: String) -> Bool {
        guard let x = FileManager.default.contents(atPath: bundled),
              let y = FileManager.default.contents(atPath: installed) else { return false }
        if x == y { return true }
        guard let cd = cdhash(bundled) else { return false }
        return validates(installed, cdhash: cd)
    }

    /// The code directory hash signed into the file at `path`.
    static func cdhash(_ path: String) -> Data? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
                == errSecSuccess,
              let cd = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
              !cd.isEmpty else { return nil }
        return cd
    }

    /// The file at `path` carries a valid signature whose cdhash is `cdhash`: its
    /// pages match its code directory, and that directory is this one.
    private static func validates(_ path: String, cdhash: Data) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code else { return false }
        let hex = cdhash.map { String(format: "%02x", $0) }.joined()
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString("cdhash H\"\(hex)\"" as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}
