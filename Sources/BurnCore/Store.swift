// Burn's own SQLite store: the engine's samples and spend (Engine.swift storeOp), in Factory's core shapes.
import Foundation
import SQLite3

public enum Value: Sendable, Equatable {
    case null, int(Int64), real(Double), text(String)
    public var double: Double? {
        switch self {
        case .int(let i): Double(i)
        case .real(let d): d
        default: nil
        }
    }
    public var string: String? { if case .text(let s) = self { s } else { nil } }
}

public struct Row {
    let values: [String: Value]
    public subscript(_ key: String) -> Value { values[key] ?? .null }
    public func double(_ key: String) -> Double? { self[key].double }
    public func string(_ key: String) -> String? { self[key].string }
}

public struct StoreError: Error, CustomStringConvertible {
    public let description: String
}

private let TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public final class Store {
    let db: OpaquePointer

    /// usage_samples is Factory's samples table (core's samples, store.ts Sample), kept from before the engine so its
    /// history stands. spend_usd is core's spend table (US$, store.ts SpendUsd). spend_history is only read, once, to
    /// fill spend_usd (Engine.migrateSpend). Older tables in an existing burn.db are left as they are.
    public static let schema = """
        CREATE TABLE IF NOT EXISTS usage_samples (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          at INTEGER NOT NULL,
          kind TEXT NOT NULL CHECK (kind IN ('claude', 'codex')),
          account_id TEXT NOT NULL,
          label TEXT NOT NULL,
          week_pct REAL,
          week_resets_at INTEGER,
          five_hour_pct REAL,
          stale INTEGER NOT NULL,
          resets_left INTEGER,
          plan TEXT
        );
        CREATE INDEX IF NOT EXISTS usage_samples_by_at ON usage_samples (at);
        CREATE TABLE IF NOT EXISTS spend_history (
          account_id TEXT NOT NULL,
          hour INTEGER NOT NULL,
          at INTEGER NOT NULL,
          used_minor INTEGER NOT NULL,
          peak_minor INTEGER,
          limit_minor INTEGER,
          currency TEXT NOT NULL,
          decimals INTEGER NOT NULL,
          enabled INTEGER NOT NULL,
          PRIMARY KEY (account_id, hour)
        );
        CREATE TABLE IF NOT EXISTS spend_usd (
          account TEXT NOT NULL,
          at INTEGER NOT NULL,
          used_usd REAL NOT NULL,
          limit_usd REAL
        );
        CREATE INDEX IF NOT EXISTS spend_usd_by_account ON spend_usd (account, at);
        """

    /// Opens (creating) Burn's store, or with `readOnly` someone else's database without touching it.
    public init(path: String, readOnly: Bool = false) throws {
        var h: OpaquePointer?
        let flags = readOnly ? (SQLITE_OPEN_READONLY | SQLITE_OPEN_URI) : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        let name = readOnly ? "file:\(path)?mode=ro" : path
        guard sqlite3_open_v2(name, &h, flags, nil) == SQLITE_OK, let h else {
            let msg = h.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close(h)
            throw StoreError(description: "\(path): \(msg)")
        }
        db = h
        sqlite3_busy_timeout(db, 5000)
        if !readOnly {
            if path != ":memory:" { try exec("PRAGMA journal_mode = WAL") }
            try exec(Store.schema)
        }
    }

    /// An empty store in memory (tests, the parity replay).
    public static func memory() -> Store { try! Store(path: ":memory:") }

    deinit { sqlite3_close(db) }

    public func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "error"
            sqlite3_free(err)
            throw StoreError(description: msg)
        }
    }

    private func prepare(_ sql: String, _ args: [Value?]) throws -> OpaquePointer {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let st else {
            throw StoreError(description: String(cString: sqlite3_errmsg(db)))
        }
        for (i, a) in args.enumerated() {
            let n = Int32(i + 1)
            switch a ?? .null {
            case .null: sqlite3_bind_null(st, n)
            case .int(let v): sqlite3_bind_int64(st, n, v)
            case .real(let v): sqlite3_bind_double(st, n, v)
            case .text(let v): sqlite3_bind_text(st, n, v, -1, TRANSIENT)
            }
        }
        return st
    }

    /// Every row of a query.
    public func all(_ sql: String, _ args: Value?...) throws -> [Row] { try all(sql, args) }
    public func all(_ sql: String, _ args: [Value?]) throws -> [Row] {
        let st = try prepare(sql, args)
        defer { sqlite3_finalize(st) }
        var rows: [Row] = []
        let n = sqlite3_column_count(st)
        let names = (0..<n).map { String(cString: sqlite3_column_name(st, $0)) }
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw StoreError(description: String(cString: sqlite3_errmsg(db))) }
            var values: [String: Value] = [:]
            for i in 0..<n {
                let v: Value =
                    switch sqlite3_column_type(st, i) {
                    case SQLITE_INTEGER: .int(sqlite3_column_int64(st, i))
                    case SQLITE_FLOAT: .real(sqlite3_column_double(st, i))
                    case SQLITE_TEXT: .text(String(cString: sqlite3_column_text(st, i)))
                    default: .null
                    }
                values[names[Int(i)]] = v
            }
            rows.append(Row(values: values))
        }
        return rows
    }

    public func get(_ sql: String, _ args: Value?...) throws -> Row? { try all(sql, args).first }

    /// Runs a statement; returns the rows it changed.
    @discardableResult
    public func run(_ sql: String, _ args: Value?...) throws -> Int { try run(sql, args) }
    @discardableResult
    public func run(_ sql: String, _ args: [Value?]) throws -> Int {
        let st = try prepare(sql, args)
        defer { sqlite3_finalize(st) }
        let rc = sqlite3_step(st)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw StoreError(description: String(cString: sqlite3_errmsg(db))) }
        return Int(sqlite3_changes(db))
    }

    /// `body` in one transaction: all of it or none.
    public func tx<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let r = try body()
            try exec("COMMIT")
            return r
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
}

// Bind helpers: a JS number is a Double, and SQLite keeps a whole Double in an INTEGER column as an integer.
extension Value {
    public static func n(_ d: Double?) -> Value { d.map { .real($0) } ?? .null }
    public static func i(_ i: Int?) -> Value { i.map { .int(Int64($0)) } ?? .null }
    public static func s(_ s: String?) -> Value { s.map { .text($0) } ?? .null }
}
