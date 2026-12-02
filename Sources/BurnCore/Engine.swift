// Runs Burn's engine (engine/, embedded as EngineJS.swift): the pace logic Burn owns, in JavaScriptCore.
// This file is the host it calls (engine/burn/host.ts): read-only file reads, Burn's SQLite store, the no-cache
// credit fetch and the log. Each JSContext runs on its own serial queue; nothing else touches it.
// Safety, as before the engine:
// - Files are only opened for reading. Control's Claude vault comes back cut to accessToken and expiresAt, and
//   nothing else under its credentials folder can be read at all.
// - Tokens are never stored, logged or refreshed: credits.ts sends the access token on one request (noStoreSession).
import BurnProfile
import Darwin
import Foundation
import JavaScriptCore

public struct EngineError: Error, CustomStringConvertible {
    public let description: String
}

/// GET with headers, answering the status and body. URLSession in the app; tests pass a fake.
public typealias Fetch = @Sendable (URLRequest) async throws -> (status: Int, body: Data)

public let urlSessionFetch: Fetch = { req in
    let (data, res) = try await noStoreSession.data(for: req)
    return ((res as? HTTPURLResponse)?.statusCode ?? 0, data)
}

/// A session that keeps nothing on disk. URLSession.shared caches each request, Bearer header included, in
/// ~/Library/Caches/<app>/Cache.db, which would store the token.
let noStoreSession: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.urlCache = nil
    c.httpCookieStorage = nil
    c.httpShouldSetCookies = false
    c.urlCredentialStorage = nil
    c.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    return URLSession(configuration: c)
}()

/// One JavaScriptCore context with engine.js loaded and the host installed, used only on `queue`.
final class JS: @unchecked Sendable {
    let queue: DispatchQueue
    let context: JSContext
    let api: JSValue
    private var thrown: JSValue?

    /// `queue`: the one the context runs on, which `fetchBlock` answers on.
    init(queue: DispatchQueue, host: [String: Any]) throws {
        self.queue = queue
        guard let ctx = JSContext() else { throw EngineError(description: "no JavaScriptCore context") }
        context = ctx
        let h = JSValue(newObjectIn: ctx)!
        for (k, f) in host { h.setObject(f, forKeyedSubscript: k as NSString) }
        ctx.setObject(h, forKeyedSubscript: "__burn" as NSString)
        var thrown: JSValue?
        ctx.exceptionHandler = { _, e in thrown = e }
        ctx.evaluateScript(engineJS, withSourceURL: URL(string: "burn://engine.js"))
        if let e = thrown { throw EngineError(description: "engine.js: \(e)") }
        guard let api = ctx.objectForKeyedSubscript("burnEngine"), api.isObject else { throw EngineError(description: "engine.js set no burnEngine") }
        self.api = api
        ctx.exceptionHandler = { [weak self] _, e in self?.thrown = e }
    }

    /// `f` on the queue, throwing what the JavaScript threw.
    func sync<T>(_ f: () throws -> T) throws -> T {
        try queue.sync {
            thrown = nil
            let r = try f()
            if let e = thrown { throw EngineError(description: "\(e)") }
            return r
        }
    }

    /// Calls `method` on `target`, which answers a promise of a string, and waits for it off the queue.
    func await(_ target: @escaping () -> JSValue, _ method: String, _ args: [Any]) async throws -> String {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            queue.async { [self] in
                thrown = nil
                let p = target().invokeMethod(method, withArguments: args)
                if let e = thrown { return cont.resume(throwing: EngineError(description: "\(e)")) }
                let ok: @convention(block) (JSValue) -> Void = { v in cont.resume(returning: v.toString()) }
                let fail: @convention(block) (JSValue) -> Void = { e in
                    cont.resume(throwing: EngineError(description: e.objectForKeyedSubscript("stack")?.toString() ?? e.toString()))
                }
                p?.invokeMethod("then", withArguments: [JSValue(object: ok, in: context)!, JSValue(object: fail, in: context)!])
            }
        }
    }
}

/// Throws `message` into the calling JavaScript (a store or argument fault) and answers null.
private func jsThrow(_ message: String) -> Any {
    if let ctx = JSContext.current() { ctx.exception = JSValue(newErrorFromMessage: message, in: ctx) }
    return NSNull()
}

/// The bytes of a typed array argument: Factory's Buffers (shims/globals.ts BurnBuffer) are Uint8Arrays.
private func bytes(_ v: JSValue) -> UnsafeMutableRawBufferPointer? {
    guard let ctx = JSContext.current()?.jsGlobalContextRef, let ref = v.jsValueRef, JSValueIsObject(ctx, ref) else { return nil }
    let obj = JSValueToObject(ctx, ref, nil)
    guard JSValueGetTypedArrayType(ctx, ref, nil) == kJSTypedArrayTypeUint8Array, let base = JSObjectGetTypedArrayBytesPtr(ctx, obj, nil) else { return nil }
    // The pointer is the backing buffer's start: a view (subarray) begins its byte offset in.
    return UnsafeMutableRawBufferPointer(start: base + JSObjectGetTypedArrayByteOffset(ctx, obj, nil), count: JSObjectGetTypedArrayByteLength(ctx, obj, nil))
}

/// The file host: what Factory's node:fs calls need (engine/burn/shims/fs.ts). `credentials`: Control's
/// credentials folder; `vault`: its Claude part, the one place under it that can be read, cut to the access token.
func fileHost(credentials: String?, vault: String?) -> [String: Any] {
    let inside = { (path: String, dir: String?) in dir.map { path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") } ?? false }
    let exists: @convention(block) (String) -> Bool = { path in statOf(path) != nil }
    let readText: @convention(block) (String) -> Any = { path in
        guard let data = FileManager.default.contents(atPath: path) else { return NSNull() }
        if inside(path, vault) { return vaultText(data) ?? NSNull() }
        if inside(path, credentials) { return NSNull() }
        return String(decoding: data, as: UTF8.self)
    }
    let readDir: @convention(block) (String) -> Any = { path in
        guard let d = opendir(path) else { return NSNull() }
        defer { closedir(d) }
        var out: [[String: Any]] = []
        while let e = readdir(d) {
            let name = withUnsafeBytes(of: e.pointee.d_name) { raw in
                String(decoding: raw.prefix(Int(e.pointee.d_namlen)), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            out.append(["name": name, "dir": e.pointee.d_type == DT_DIR])
        }
        return out
    }
    let statFile: @convention(block) (String) -> Any = { path in
        guard let st = statOf(path) else { return NSNull() }
        // Node's mtimeMs: seconds * 1e3 + nanoseconds / 1e6, in doubles.
        let mtimeMs = Double(st.st_mtimespec.tv_sec) * 1e3 + Double(st.st_mtimespec.tv_nsec) / 1e6
        return ["size": Double(st.st_size), "mtimeMs": mtimeMs, "dir": (st.st_mode & S_IFMT) == S_IFDIR]
    }
    let readInto: @convention(block) (String, JSValue, Double, Double, Double) -> Any = { path, buf, offset, length, position in
        if inside(path, credentials) { return jsThrow("EACCES: Burn reads no credentials file this way") }
        guard let b = bytes(buf), offset >= 0, length >= 0, offset + length <= Double(b.count), position >= 0 else { return jsThrow("readInto: bad arguments") }
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return jsThrow("ENOENT: no such file or directory, '\(path)'") }
        defer { close(fd) }
        var done = 0
        let want = Int(length)
        while done < want {
            let n = pread(fd, b.baseAddress! + Int(offset) + done, want - done, off_t(position) + off_t(done))
            if n <= 0 { break }
            done += n
        }
        return Double(done)
    }
    let utf8: @convention(block) (JSValue) -> String = { v in bytes(v).map { String(decoding: $0, as: UTF8.self) } ?? "" }
    return ["exists": exists, "readText": readText, "readDir": readDir, "stat": statFile, "readInto": readInto, "utf8": utf8]
}

/// The host for code that checks credits (Engine, ReadingsReader): the file host with Control's vault cut, the
/// no-cache fetch, answered on `queue` (the context's), and the log. `live`: the Claude CLI's keychain token, cut as
/// the vault is (the box's sampler only; the laptop never reads its keychain).
func vaultHost(fcDir: String, fetch: @escaping Fetch, queue: DispatchQueue, log: @escaping @Sendable (String, String) -> Void, live: LiveClaude? = nil) -> [String: Any] {
    let credentials = join(fcDir, "credentials")
    var host = fileHost(credentials: credentials, vault: join(credentials, "claude"))
    let fetchJS: @convention(block) (String, String, Double, JSValue) -> Void = { url, headers, timeoutMs, done in
        guard let u = URL(string: url) else { return }
        var req = URLRequest(url: u, timeoutInterval: timeoutMs / 1000)
        for (k, v) in (try? JSONSerialization.jsonObject(with: Data(headers.utf8)) as? [String: String]) ?? [:] { req.setValue(v, forHTTPHeaderField: k) }
        let box = UncheckedBox(done)
        Task {
            do {
                let (status, body) = try await fetch(req)
                queue.async { box.value.call(withArguments: [status, String(decoding: body, as: UTF8.self), NSNull()]) }
            } catch {
                let m = "\(error.localizedDescription)"
                queue.async { box.value.call(withArguments: [0, NSNull(), m]) }
            }
        }
    }
    let logJS: @convention(block) (String, String) -> Void = { kind, data in log(kind, data) }
    host["fetch"] = fetchJS
    host["log"] = logJS
    if let live {
        let liveJS: @convention(block) () -> Any = { live() ?? NSNull() }
        host["liveClaude"] = liveJS
    }
    return host
}

/// The Claude CLI's credentials (cut to accessToken and expiresAt, as vaultText cuts), or nil when unreadable.
public typealias LiveClaude = @Sendable () -> String?

/// Factory's readLiveClaude (credits.ts): the login keychain's "Claude Code-credentials", the item the Claude CLI
/// itself reads, through `security` with a 10 s limit. Read-only; works only in the GUI session (a LaunchAgent). The
/// item comes back cut, so the refresh token never reaches the engine; the token is never stored or logged.
public let keychainClaude: LiveClaude = {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    p.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
    let out = Pipe()
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let limit = DispatchWorkItem { p.terminate() }
    DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: limit)
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    limit.cancel()
    return p.terminationStatus == 0 ? vaultText(data) : nil
}

/// stat(2), following links as Node's statSync and existsSync do.
private func statOf(_ path: String) -> stat? {
    var st = stat()
    return stat(path, &st) == 0 ? st : nil
}

/// A vault file cut to what credits.ts reads (tokenOf): accessToken and expiresAt, under the key it had. Nil when it
/// holds neither layout. The refresh token never reaches the engine.
func vaultText(_ data: Data) -> String? {
    guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    var out: [String: Any] = [:]
    for key in ["claude_ai_oauth", "claudeAiOauth"] {
        guard let o = j[key] as? [String: Any] else { continue }
        var cut: [String: Any] = [:]
        if let t = o["accessToken"] as? String { cut["accessToken"] = t }
        if let e = o["expiresAt"] as? NSNumber { cut["expiresAt"] = e }
        out[key] = cut
    }
    guard !out.isEmpty, let d = try? JSONSerialization.data(withJSONObject: out) else { return nil }
    return String(decoding: d, as: UTF8.self)
}

/// What a JS value from the store bridge holds: a number (NSNumber) or null.
private func num(_ v: Any?) -> Value { (v as? NSNumber).map { .real($0.doubleValue) } ?? .null }
private func str(_ v: Any?) -> Value { (v as? String).map { .text($0) } ?? .null }
private func jsValue(_ v: Value) -> Any {
    switch v {
    case .null: NSNull()
    case .int(let i): NSNumber(value: Double(i))
    case .real(let d): NSNumber(value: d)
    case .text(let s): s
    }
}

/// Factory's PaceStore ops (engine/burn/store.ts) on Burn's SQLite, in memoryStore's order: samples by time then
/// insert order, spend by time then insert order.
func storeOp(_ db: Store, _ op: String, _ arg: Any?) throws -> Any {
    let a = arg as? [String: Any] ?? [:]
    switch op {
    case "samples.put":
        try db.tx {
            for r in arg as? [[String: Any]] ?? [] {
                try db.run(
                    "INSERT INTO usage_samples (at, kind, account_id, label, week_pct, week_resets_at, five_hour_pct, stale, resets_left, plan) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                    num(r["at"]), str(r["kind"]), str(r["accountId"]), str(r["label"]), num(r["weekPct"]), num(r["weekResetsAt"]), num(r["fiveHourPct"]),
                    .int((r["stale"] as? Bool) == true ? 1 : 0), num(r["resetsLeft"]), str(r["plan"]))
            }
        }
        return NSNull()
    case "samples.range":
        var sql = "SELECT * FROM usage_samples WHERE at >= ? AND at < ?"
        var args: [Value?] = [num(a["from"]), num(a["to"])]
        if let kind = a["kind"] as? String {
            sql += " AND kind = ?"
            args.append(.text(kind))
        }
        return try db.all(sql + " ORDER BY at, id", args).map { r -> [String: Any] in
            [
                "at": jsValue(r["at"]), "kind": jsValue(r["kind"]), "accountId": jsValue(r["account_id"]), "label": jsValue(r["label"]), "weekPct": jsValue(r["week_pct"]),
                "weekResetsAt": jsValue(r["week_resets_at"]), "fiveHourPct": jsValue(r["five_hour_pct"]), "stale": r.double("stale") == 1,
                "resetsLeft": jsValue(r["resets_left"]), "plan": jsValue(r["plan"]),
            ]
        }
    case "samples.prune":
        try db.run("DELETE FROM usage_samples WHERE at < ?", num(a["before"]))
        return NSNull()
    case "spend.put":
        try db.run("INSERT INTO spend_usd (account, at, used_usd, limit_usd) VALUES (?, ?, ?, ?)", str(a["account"]), num(a["at"]), num(a["usedUsd"]), num(a["limitUsd"]))
        return NSNull()
    case "spend.range":
        return try db.all("SELECT * FROM spend_usd WHERE account = ? AND at >= ? ORDER BY at, rowid", str(a["account"]), num(a["from"])).map { r -> [String: Any] in
            var row: [String: Any] = ["account": jsValue(r["account"]), "at": jsValue(r["at"]), "usedUsd": jsValue(r["used_usd"])]
            if r["limit_usd"] != .null { row["limitUsd"] = jsValue(r["limit_usd"]) }
            return row
        }
    default:
        throw EngineError(description: "unknown store op \(op)")
    }
}

/// The pace sampler (engine/burn/engine.ts createEngine) over Burn's store. `tick` once a minute; it samples every 5.
public final class Engine: @unchecked Sendable {
    let js: JS
    let db: Store
    private let engine: JSValue

    /// `live`: the Claude CLI's keychain login for an account whose saved one has expired (the box's sampler passes
    /// keychainClaude, as Factory's runner reads it); nil reads none.
    public init(db: Store, fcDir: String, codexHome: String, fetch: @escaping Fetch = urlSessionFetch, live: LiveClaude? = nil, log: @escaping @Sendable (String, String) -> Void) throws {
        self.db = db
        let queue = DispatchQueue(label: "burn.engine")
        var host = vaultHost(fcDir: fcDir, fetch: fetch, queue: queue, log: log, live: live)
        let store: @convention(block) (String, JSValue) -> Any = { op, arg in
            do { return try storeOp(db, op, arg.toObject()) } catch { return jsThrow("store \(op): \(error)") }
        }
        host["store"] = store
        js = try JS(queue: queue, host: host)
        let api = js.api
        engine = try js.sync { api.invokeMethod("createEngine", withArguments: [["fcDir": fcDir, "codexHome": codexHome]])! }
        try migrateSpend()
    }

    /// This machine's token minutes (TokenReader.read), for the next sample's estimators.
    public func setOwn(_ json: String) throws {
        try js.sync { _ = engine.invokeMethod("setOwn", withArguments: [json]) }
    }

    /// Folds what the laptop sent for `since` into its held minutes and ends any away; answers their upTo (nil before any).
    @discardableResult
    public func addPeer(_ json: String, since: Ms) throws -> Ms? {
        try js.sync {
            let v = engine.invokeMethod("addPeer", withArguments: [json, since])
            return v.flatMap { $0.isNumber ? $0.toDouble() : nil }
        }
    }

    /// ssh could not reach the laptop (asleep or away): its minutes count as read up to now until it answers (tokens.ts).
    public func peerAway() throws {
        try js.sync { _ = engine.invokeMethod("peerAway", withArguments: []) }
    }

    /// What the laptop's reader read of its Control (`burn readings`, engine/burn/peer.ts), from the next sample on.
    public func setPeer(_ json: String) throws {
        try js.sync { _ = engine.invokeMethod("setPeer", withArguments: [json]) }
    }

    /// Samples when due; answers `{did, reports: {claude, codex}}` (engine.ts tick) as JSON.
    public func tick(_ now: Ms) async throws -> String {
        try await js.await({ [engine] in engine }, "tick", [now])
    }

    /// Once: old Burn's spend_history (minor units, any currency) into spend_usd, through Factory's toUsd. The old table stays.
    func migrateSpend() throws {
        guard try db.get("SELECT 1 AS x FROM spend_usd LIMIT 1") == nil else { return }
        let rows = try db.all("SELECT * FROM spend_history ORDER BY at, rowid").map { r -> [String: Any] in
            [
                "account": jsValue(r["account_id"]), "hour": jsValue(r["hour"]), "at": jsValue(r["at"]), "usedMinor": jsValue(r["used_minor"]), "peakMinor": jsValue(r["peak_minor"]),
                "limitMinor": jsValue(r["limit_minor"]), "currency": jsValue(r["currency"]), "decimals": jsValue(r["decimals"]), "enabled": r.double("enabled") == 1,
            ]
        }
        guard !rows.isEmpty else { return }
        let api = js.api
        let usd = try js.sync { api.invokeMethod("spendToUsd", withArguments: [rows])?.toArray() ?? [] }
        try db.tx { for r in usd { _ = try storeOp(db, "spend.put", r) } }
    }
}

/// This machine's agent token logs as minutes (engine/burn/engine.ts createTokens), on its own queue: the first read
/// of a week of logs takes a while and must not hold up the sampler.
public final class TokenReader: @unchecked Sendable {
    let js: JS
    private let reader: JSValue

    public init(claudeDir: String, codexHome: String, log: @escaping @Sendable (String, String) -> Void) throws {
        var host = fileHost(credentials: nil, vault: nil)
        let logJS: @convention(block) (String, String) -> Void = { kind, data in log(kind, data) }
        host["log"] = logJS
        js = try JS(queue: DispatchQueue(label: "burn.tokens"), host: host)
        let api = js.api
        reader = try js.sync { api.invokeMethod("createTokens", withArguments: [["claudeDir": claudeDir, "codexHome": codexHome]])! }
    }

    /// Reads what was appended since the last read; answers the whole week's minutes as JSON.
    public func read(_ now: Ms) throws -> String {
        try js.sync { reader.invokeMethod("read", withArguments: [now]).toString() }
    }

    /// The last read's minutes at or after `since`, as JSON (null before the first read).
    public func since(_ since: Ms) throws -> String {
        try js.sync { reader.invokeMethod("since", withArguments: [since]).toString() }
    }
}

/// The laptop's side of engine/burn/peer.ts (engine.ts createReadingsReader), for `burn reader`: this machine's
/// Control caches, and every 30 minutes a credits check with its own logins (the vault cut, never refreshed).
/// No keychain read: the laptop never reads its keychain.
public final class ReadingsReader: @unchecked Sendable {
    let js: JS
    private let reader: JSValue

    public init(fcDir: String, fetch: @escaping Fetch = urlSessionFetch, log: @escaping @Sendable (String, String) -> Void) throws {
        let queue = DispatchQueue(label: "burn.readings")
        js = try JS(queue: queue, host: vaultHost(fcDir: fcDir, fetch: fetch, queue: queue, log: log))
        let api = js.api
        reader = try js.sync { api.invokeMethod("createReadingsReader", withArguments: [["fcDir": fcDir]])! }
    }

    /// readings.json as of `now`: only usage numbers, never a token.
    public func read(_ now: Ms) async throws -> String {
        try await js.await({ [reader] in reader }, "read", [now])
    }
}

/// Carries a JSValue to the engine's queue, where alone it is used.
struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// The build profiles this binary was built from: the sha256 of the profile file behind its Swift values
/// (BuildProfile.profileDigest) and behind its engine (engine/build.mjs), each as a marker. `burn profile`
/// prints them, and scripts/check-burn-profile.sh finds them in a built `burn`.
public let builtProfiles = [BuildProfile.profileDigest, engineProfileDigest] // Not found? Stale EngineJS.swift: cd engine && node build.mjs
