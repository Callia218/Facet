// SPDX-License-Identifier: GPL-3.0-only
//
//  FacetPasteboardTCC.swift
//  Reads and writes the per-app "Paste from Other Apps" (clipboard) permission,
//  which iOS stores as the TCC service `kTCCServicePasteboard` in the user TCC
//  database. Granting = inserting an `auth_value = 2` row for an app's bundle
//  ID; reverting = deleting the row (so iOS prompts again).
//
//  The database lives on the writable data volume and is owned by the user, so
//  Facet rewrites it through the Terminus/KRW file path (chown + truncating
//  write, with an ftruncate-grow fallback because adding rows can grow the file,
//  which the plain in-place writer cannot do).
//

import Foundation
import SQLite3

// SQLite wants to copy bound text immediately, not hold our transient pointer.
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum PasteboardAuth: Int32 {
    case denied = 0
    case unknown = 1   // not present → iOS prompts ("Ask")
    case allowed = 2
    case limited = 3
}

enum FacetPasteboardTCC {
    static let service = "kTCCServicePasteboard"
    static let dbPath = "/var/mobile/Library/TCC/TCC.db"

    struct Result {
        let ok: Bool
        let changed: Int
        let message: String
    }

    // MARK: - Read

    /// bundleID → auth_value for the pasteboard service. Apps not present mean
    /// "Ask" (iOS prompts). Returns nil if the database could not be read.
    static func currentGrants() -> [String: PasteboardAuth]? {
        guard let data = ToolBackendRegistry.shared.readFile(at: dbPath) else { return nil }
        guard let tmp = writeTemp(data) else { return nil }
        defer { try? FileManager.default.removeItem(atPath: tmp) }

        var db: OpaquePointer?
        guard sqlite3_open_v2(tmp, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            sqlite3_close(db); return nil
        }
        defer { sqlite3_close(db) }

        var out: [String: PasteboardAuth] = [:]
        var stmt: OpaquePointer?
        let sql = "SELECT client, auth_value FROM access WHERE service = ?;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, service, -1, SQLITE_TRANSIENT)
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0) {
                    let client = String(cString: c)
                    let v = sqlite3_column_int(stmt, 1)
                    out[client] = PasteboardAuth(rawValue: v) ?? .unknown
                }
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    // MARK: - Write

    /// Grant (allow = true) or revert-to-Ask (allow = false) the pasteboard
    /// permission for the given bundle IDs, then rewrite the database on disk.
    static func apply(_ bundleIDs: [String], allow: Bool) -> Result {
        guard !bundleIDs.isEmpty else { return Result(ok: false, changed: 0, message: "no apps selected") }
        guard let data = ToolBackendRegistry.shared.readFile(at: dbPath) else {
            return Result(ok: false, changed: 0, message: "cannot read TCC.db — activate system file access")
        }
        guard let tmp = writeTemp(data) else {
            return Result(ok: false, changed: 0, message: "staging copy failed")
        }
        defer {
            try? FileManager.default.removeItem(atPath: tmp)
            try? FileManager.default.removeItem(atPath: tmp + "-wal")
            try? FileManager.default.removeItem(atPath: tmp + "-shm")
        }

        var db: OpaquePointer?
        guard sqlite3_open_v2(tmp, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return Result(ok: false, changed: 0, message: "open TCC.db failed")
        }

        let columns = tableColumns(db, table: "access")
        guard columns.contains("service"), columns.contains("client"), columns.contains("auth_value") else {
            sqlite3_close(db)
            return Result(ok: false, changed: 0, message: "unexpected TCC schema")
        }

        var changed = 0
        var failure: String?
        sqlite3_exec(db, "BEGIN;", nil, nil, nil)
        for bid in bundleIDs {
            let okRow = allow ? upsertAllow(db, columns: columns, client: bid)
                              : deleteGrant(db, client: bid)
            if okRow { changed += 1 }
            else if failure == nil {
                failure = String(cString: sqlite3_errmsg(db))
            }
        }
        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
        // Merge the WAL back into the main file so a single-file write is complete.
        sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
        sqlite3_close(db)

        if changed == 0 {
            return Result(ok: false, changed: 0, message: failure ?? "no rows written")
        }

        guard let newData = FileManager.default.contents(atPath: tmp) else {
            return Result(ok: false, changed: 0, message: "re-read staged db failed")
        }
        let (err, info) = writeBack(newData, to: dbPath)
        if let err {
            return Result(ok: false, changed: changed, message: "db write failed: \(err)")
        }
        return Result(ok: true, changed: changed,
                      message: "\(allow ? "allowed" : "reverted") \(changed) app(s) · \(info)")
    }

    // MARK: - SQLite helpers

    private static func tableColumns(_ db: OpaquePointer, table: String) -> Set<String> {
        var cols: Set<String> = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 1) { cols.insert(String(cString: c)) }
            }
        }
        sqlite3_finalize(stmt)
        return cols
    }

    /// INSERT OR REPLACE a fully-allowed pasteboard row, filling only the
    /// columns that exist in this iOS version's `access` table.
    private static func upsertAllow(_ db: OpaquePointer, columns: Set<String>, client: String) -> Bool {
        let now = Int(Date().timeIntervalSince1970)
        // Candidate column → value (as a bound parameter). Order is preserved.
        let candidates: [(String, Binding)] = [
            ("service", .text(service)),
            ("client", .text(client)),
            ("client_type", .int(0)),               // 0 = bundle identifier
            ("auth_value", .int(Int(PasteboardAuth.allowed.rawValue))),
            ("auth_reason", .int(2)),               // user consent
            ("auth_version", .int(1)),
            ("csreq", .null),
            ("policy_id", .null),
            ("indirect_object_identifier_type", .int(0)),
            ("indirect_object_identifier", .text("UNUSED")),
            ("flags", .int(0)),
            ("last_modified", .int(now)),
            ("pid", .null),
            ("pid_version", .null),
            ("boot_uuid", .text("UNUSED")),
            ("last_reminded", .int(0)),
        ]
        let present = candidates.filter { columns.contains($0.0) }
        let colList = present.map { $0.0 }.joined(separator: ", ")
        let placeholders = present.map { _ in "?" }.joined(separator: ", ")
        let sql = "INSERT OR REPLACE INTO access (\(colList)) VALUES (\(placeholders));"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt); return false
        }
        defer { sqlite3_finalize(stmt) }
        for (i, item) in present.enumerated() {
            let idx = Int32(i + 1)
            switch item.1 {
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, SQLITE_TRANSIENT)
            case .int(let n): sqlite3_bind_int64(stmt, idx, Int64(n))
            case .null: sqlite3_bind_null(stmt, idx)
            }
        }
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private static func deleteGrant(_ db: OpaquePointer, client: String) -> Bool {
        var stmt: OpaquePointer?
        let sql = "DELETE FROM access WHERE service = ? AND client = ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt); return false
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, service, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, client, -1, SQLITE_TRANSIENT)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private enum Binding { case text(String), int(Int), null }

    // MARK: - Reload

    /// Best-effort: SIGKILL the user's tccd so it reloads the rewritten database
    /// (same-uid kill needs no privilege). launchd relaunches it on demand. If
    /// this returns false, a reboot still applies the change.
    @discardableResult
    static func reloadTCCD() -> Bool {
        var killedAny = false
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        if sysctl(&mib, 4, nil, &size, nil, 0) != 0 || size == 0 { return false }
        let count = size / MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count + 8)
        if sysctl(&mib, 4, &procs, &size, nil, 0) != 0 { return false }
        let actual = size / MemoryLayout<kinfo_proc>.stride
        let me = getuid()
        for i in 0..<actual {
            var p = procs[i]
            let name = withUnsafeBytes(of: &p.kp_proc.p_comm) { raw -> String in
                let ptr = raw.bindMemory(to: CChar.self).baseAddress!
                return String(cString: ptr)
            }
            if name == "tccd" && p.kp_eproc.e_ucred.cr_uid == me {
                if kill(p.kp_proc.p_pid, SIGKILL) == 0 { killedAny = true }
            }
        }
        return killedAny
    }

    // MARK: - File staging / write-back

    private static func writeTemp(_ data: Data) -> String? {
        let path = NSTemporaryDirectory() + "facet_tcc_\(UUID().uuidString).db"
        return (try? data.write(to: URL(fileURLWithPath: path))) == nil ? nil : path
    }

    /// Owner-then-truncating write with an ftruncate-grow fallback, so the TCC
    /// database can grow when rows are added. Mirrors the car-icon writer.
    private static func writeBack(_ data: Data, to path: String) -> (err: String?, info: String) {
        var f0: NSString?
        _ = FacetKRWIssueSandboxTokens([path], &f0)
        var f2: NSString?
        _ = FacetKRWFileOwnPath(path, getuid(), getgid(), &f2)

        func writeAll(_ fd: Int32) -> Bool {
            data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                var off = 0
                while off < raw.count {
                    let n = write(fd, base + off, raw.count - off)
                    if n <= 0 { return false }
                    off += n
                }
                return true
            }
        }

        let fd = open(path, O_WRONLY | O_TRUNC | O_NOFOLLOW)
        if fd >= 0 {
            let ok = writeAll(fd)
            fsync(fd); _ = fcntl(fd, F_FULLFSYNC); close(fd)
            return ok ? (nil, "real-open") : ("write failed", "")
        }
        let openErr = errno
        let (handle, _) = KRWUnlockedDescriptor.open(path)
        if let handle {
            let gfd = handle.fd
            var ok = false
            if ftruncate(gfd, off_t(data.count)) == 0 {
                lseek(gfd, 0, SEEK_SET)
                ok = writeAll(gfd)
                fsync(gfd); _ = fcntl(gfd, F_FULLFSYNC)
            }
            handle.closeAll()
            if ok { return (nil, "ftruncate-grow") }
        }
        let r = KRWSystemToolBackend.writeDirectly(data, to: path)
        if !r.ok { return ("open EPERM(\(openErr)); fallback: \(r.message)", "") }
        return (nil, "fileglob-fallback")
    }
}
