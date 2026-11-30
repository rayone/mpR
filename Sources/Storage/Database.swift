import Foundation
import SQLite3

/// Minimal SQLite wrapper (system libsqlite3, no packages). One connection, serialised by a
/// lock; WAL mode so readers never block the writer. All statements are parameterised.
final class Database: @unchecked Sendable {
    struct Failure: LocalizedError { var errorDescription: String? }
    enum Value { case int(Int64), double(Double), text(String), blob(Data), null }

    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()

    init(path: String) throws {
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw Failure(errorDescription: "Cannot open database: \(String(cString: sqlite3_errmsg(db)))")
        }
        try exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON; PRAGMA busy_timeout=5000;")
    }
    deinit { sqlite3_close_v2(db) }

    func exec(_ sql: String) throws {
        lock.lock(); defer { lock.unlock() }
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let m = err.map { String(cString: $0) } ?? "unknown"; sqlite3_free(err)
            throw Failure(errorDescription: "SQL error: \(m)")
        }
    }

    @discardableResult
    func run(_ sql: String, _ args: [Value] = []) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        let st = try prepare(sql, args); defer { sqlite3_finalize(st) }
        let rc = sqlite3_step(st)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw Failure(errorDescription: "SQL error: \(String(cString: sqlite3_errmsg(db)))") }
        return Int(sqlite3_changes(db))
    }

    func query<T>(_ sql: String, _ args: [Value] = [], _ map: (Row) -> T) throws -> [T] {
        lock.lock(); defer { lock.unlock() }
        let st = try prepare(sql, args); defer { sqlite3_finalize(st) }
        var out: [T] = []
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_ROW { out.append(map(Row(st: st!))) }
            else if rc == SQLITE_DONE { break }
            else { throw Failure(errorDescription: "SQL error: \(String(cString: sqlite3_errmsg(db)))") }
        }
        return out
    }

    private var depth = 0

    /// Runs `body` in one transaction: all of it commits or none of it does. Re-entrant: a
    /// nested call joins the outer transaction, and an error anywhere rolls back everything.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        if depth > 0 { return try body() }
        try exec("BEGIN IMMEDIATE")
        depth = 1
        defer { depth = 0 }
        do { let r = try body(); try exec("COMMIT"); return r }
        catch { try? exec("ROLLBACK"); throw error }
    }

    /// The schema version stored in the file. Throws when the read fails, so a locked or damaged database is not mistaken for a new one.
    var userVersion: Int {
        get throws { try query("PRAGMA user_version") { Int($0.int(0)) }.first ?? 0 }
    }
    func setUserVersion(_ v: Int) throws { try exec("PRAGMA user_version=\(v)") }

    private func prepare(_ sql: String, _ args: [Value]) throws -> OpaquePointer? {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else {
            throw Failure(errorDescription: "SQL prepare: \(String(cString: sqlite3_errmsg(db)))")
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, a) in args.enumerated() {
            let n = Int32(i + 1)
            switch a {
            case .int(let v): sqlite3_bind_int64(st, n, v)
            case .double(let v): sqlite3_bind_double(st, n, v)
            case .text(let v): sqlite3_bind_text(st, n, v, -1, transient)
            case .blob(let v):
                // An empty Data has no base address, which would bind NULL; bind a zero-length blob instead.
                if v.isEmpty { sqlite3_bind_zeroblob(st, n, 0) }
                else { _ = v.withUnsafeBytes { sqlite3_bind_blob(st, n, $0.baseAddress, Int32(v.count), transient) } }
            case .null: sqlite3_bind_null(st, n)
            }
        }
        return st
    }

    struct Row {
        let st: OpaquePointer
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(st, i) }
        func double(_ i: Int32) -> Double { sqlite3_column_double(st, i) }
        func text(_ i: Int32) -> String { sqlite3_column_text(st, i).map { String(cString: $0) } ?? "" }
        func blob(_ i: Int32) -> Data {
            guard let p = sqlite3_column_blob(st, i) else { return Data() }
            return Data(bytes: p, count: Int(sqlite3_column_bytes(st, i)))
        }
        func isNull(_ i: Int32) -> Bool { sqlite3_column_type(st, i) == SQLITE_NULL }
    }
}
