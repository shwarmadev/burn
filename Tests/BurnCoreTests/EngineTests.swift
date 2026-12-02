// The engine's Swift host: the file reads Factory's code makes through the shims, the vault cut, the store ops in
// memoryStore's order, the spend move, and a whole tick through JavaScriptCore with a fake fetch.
import Foundation
import JavaScriptCore
import Testing

@testable import BurnCore

let MIN: Ms = 60_000
let DAY: Ms = 86_400_000
let APPLE_EPOCH: Double = 978_307_200
let NOW: Ms = 1_793_156_400_000  // 2026-10-28T03:00:00Z
let TOKEN = "sk-ant-oat01-TEST-SECRET"

func tempDir() -> String {
    let d = join(NSTemporaryDirectory(), "burn-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
    return d
}

func write(_ path: String, _ text: String) {
    try! FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try! Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

func json(_ v: Any) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: v, options: [.sortedKeys]), as: UTF8.self) }

/// A Control folder as engine.test.ts builds it: c1 (Claude) and x1 (Codex), a saved login for c1.
func fcDir(_ at: Ms, claude: Double = 40, five: Double = 10, codex: Double = 20, dir: String = tempDir()) -> String {
    let apple = { (ms: Ms) in ms / 1000 - APPLE_EPOCH }
    let meter = { (p: Double) -> [String: Any] in ["utilization": p, "resetsAt": apple(at + 3 * DAY)] }
    write(join(dir, "config.json"), json([
        "claude_profiles": [["account_uuid": "c1", "email": "anna@example.com"]],
        "codex": ["active_account_id": "x1", "profiles": [["account_id": "x1", "email": "cara@example.com", "plan": "pro"]]],
    ]))
    write(join(dir, "native-claude-cache.json"), json(["accounts": ["c1": ["updatedAt": apple(at), "usage": ["weekly": meter(claude), "fiveHour": meter(five)]]]]))
    write(join(dir, "native-codex-cache.json"), json(["accounts": ["x1": ["updatedAt": apple(at), "usage": ["weekly": meter(codex)]]]]))
    write(join(dir, "credentials", "claude", "c1.json"), json(["claudeAiOauth": ["accessToken": TOKEN, "refreshToken": "REFRESH-SECRET", "expiresAt": at + DAY]]))
    write(join(dir, "credentials", "codex", "x1.json"), json(["tokens": ["access_token": "CODEX-SECRET"]]))
    return dir
}

/// A bare context with the file host, for calling it as Factory's shims do.
func fileContext(_ fc: String? = nil) -> JSContext {
    let ctx = JSContext()!
    let h = JSValue(newObjectIn: ctx)!
    for (k, f) in fileHost(credentials: fc.map { join($0, "credentials") }, vault: fc.map { join($0, "credentials", "claude") }) { h.setObject(f, forKeyedSubscript: k as NSString) }
    ctx.setObject(h, forKeyedSubscript: "__burn" as NSString)
    ctx.exceptionHandler = { _, e in Issue.record("JS threw \(e?.toString() ?? "?")") }
    return ctx
}

final class Calls: @unchecked Sendable {
    var requests: [URLRequest] = []
    var logs: [String] = []
}

@Suite struct FileHostTests {
    @Test func `reads bytes into a typed array view at its offset`() {
        let dir = tempDir()
        write(join(dir, "f.txt"), "0123456789")
        let ctx = fileContext()
        ctx.setObject(join(dir, "f.txt"), forKeyedSubscript: "path" as NSString)
        let got = ctx.evaluateScript("""
            const whole = new Uint8Array(8); const view = whole.subarray(2);
            const n = __burn.readInto(path, view, 1, 3, 4);
            JSON.stringify([n, Array.from(whole)])
            """)!.toString()
        // "456" lands at view[1], whole[3].
        #expect(got == "[3,[0,0,0,52,53,54,0,0]]")
        #expect(ctx.evaluateScript("__burn.readInto(path, new Uint8Array(4), 0, 4, 8)")!.toInt32() == 2)
    }

    @Test func `lists, stats and decodes as Node does`() {
        let dir = tempDir()
        write(join(dir, "b.jsonl"), "x")
        write(join(dir, "sub", "a.jsonl"), "yy")
        let ctx = fileContext()
        ctx.setObject(dir, forKeyedSubscript: "dir" as NSString)
        let list = ctx.evaluateScript("JSON.stringify(__burn.readDir(dir).sort((a, b) => a.name < b.name ? -1 : 1).map((e) => [e.name, e.dir]))")!.toString()
        #expect(list == #"[["b.jsonl",false],["sub",true]]"#)
        #expect(ctx.evaluateScript("__burn.readDir(dir + '/nope')")!.isNull)
        let st = ctx.evaluateScript("__burn.stat(dir + '/sub/a.jsonl')")!
        #expect(st.objectForKeyedSubscript("size").toInt32() == 2)
        let mtime = (try! FileManager.default.attributesOfItem(atPath: join(dir, "sub", "a.jsonl"))[.modificationDate] as! Date).timeIntervalSince1970 * 1000
        #expect(abs(st.objectForKeyedSubscript("mtimeMs").toDouble() - mtime) < 1)
        #expect(ctx.evaluateScript("__burn.stat(dir).dir")!.toBool())
        #expect(ctx.evaluateScript("__burn.exists(dir + '/b.jsonl') && !__burn.exists(dir + '/c')")!.toBool())
        // Invalid UTF-8 decodes to U+FFFD, as Buffer.toString does; a view decodes only its own bytes.
        #expect(ctx.evaluateScript("__burn.utf8(new Uint8Array([0x61, 0xe2, 0x9c, 0x93, 0xff, 0x62]))")!.toString() == "a\u{2713}\u{FFFD}b")
        #expect(ctx.evaluateScript("__burn.utf8(new Uint8Array([0x61, 0x62, 0x63, 0x64]).subarray(1, 3))")!.toString() == "bc")
    }

    @Test func `cuts the vault to the access token and reads nothing else under credentials`() {
        let fc = fcDir(NOW)
        let ctx = fileContext(fc)
        ctx.setObject(fc, forKeyedSubscript: "fc" as NSString)
        let vault = ctx.evaluateScript("__burn.readText(fc + '/credentials/claude/c1.json')")!.toString()!
        #expect(vault.contains(TOKEN))
        #expect(!vault.contains("REFRESH-SECRET"))
        #expect(json(try! JSONSerialization.jsonObject(with: Data(vault.utf8))) == json(["claudeAiOauth": ["accessToken": TOKEN, "expiresAt": NOW + DAY]]))
        #expect(ctx.evaluateScript("__burn.readText(fc + '/credentials/codex/x1.json')")!.isNull)
        #expect(ctx.evaluateScript("__burn.readText(fc + '/config.json')")!.toString().contains("c1"))
        // No byte reads under credentials at all.
        var threw = false
        ctx.exceptionHandler = { _, _ in threw = true }
        ctx.evaluateScript("__burn.readInto(fc + '/credentials/claude/c1.json', new Uint8Array(10), 0, 10, 0)")
        #expect(threw)
    }
}

@Suite struct StoreOpTests {
    func sample(_ at: Ms, _ kind: String, _ id: String, stale: Bool = false, week: Double? = 12.5) -> [String: Any] {
        ["at": at, "kind": kind, "accountId": id, "label": id, "weekPct": week.map { $0 as Any } ?? NSNull(), "weekResetsAt": NSNull(), "fiveHourPct": 0.1 + 0.2,
         "stale": stale, "resetsLeft": NSNull(), "plan": NSNull()]
    }

    @Test func `samples come back by time then insert order, filtered and pruned`() throws {
        let db = Store.memory()
        _ = try storeOp(db, "samples.put", [sample(NOW, "claude", "b"), sample(NOW - MIN, "codex", "x", stale: true, week: nil), sample(NOW, "claude", "a")])
        let all = try storeOp(db, "samples.range", ["from": NOW - DAY, "to": NOW + 1]) as! [[String: Any]]
        #expect(all.map { $0["accountId"] as! String } == ["x", "b", "a"])
        #expect(all[0]["stale"] as? Bool == true)
        #expect(all[0]["weekPct"] is NSNull)
        #expect((all[1]["fiveHourPct"] as! NSNumber).doubleValue == 0.1 + 0.2)
        #expect((try storeOp(db, "samples.range", ["kind": "claude", "from": NOW - DAY, "to": NOW]) as! [Any]).isEmpty)
        #expect((try storeOp(db, "samples.range", ["kind": "claude", "from": NOW - DAY, "to": NOW + 1]) as! [Any]).count == 2)
        _ = try storeOp(db, "samples.prune", ["before": NOW])
        #expect((try storeOp(db, "samples.range", ["from": 0, "to": NOW + 1]) as! [Any]).count == 2)
    }

    @Test func `spend comes back per account from a time, limitUsd only when set`() throws {
        let db = Store.memory()
        _ = try storeOp(db, "spend.put", ["account": "c1", "at": NOW, "usedUsd": 12.34, "limitUsd": 200])
        _ = try storeOp(db, "spend.put", ["account": "c1", "at": NOW - DAY, "usedUsd": 1])
        _ = try storeOp(db, "spend.put", ["account": "c2", "at": NOW, "usedUsd": 5])
        let rows = try storeOp(db, "spend.range", ["account": "c1", "from": NOW - 2 * DAY]) as! [[String: Any]]
        #expect(rows.count == 2)
        #expect(rows[0]["limitUsd"] == nil)
        #expect((rows[1]["usedUsd"] as! NSNumber).doubleValue == 12.34)
        #expect((rows[1]["limitUsd"] as! NSNumber).doubleValue == 200)
    }
}

@Suite struct EngineTests {
    func engine(_ fc: String, _ db: Store = .memory(), answer: @escaping @Sendable (URLRequest) -> (Int, String) = { _ in (500, "{}") }) throws -> (Engine, Calls) {
        let calls = Calls()
        let fetch: Fetch = { req in
            calls.requests.append(req)
            try await Task.sleep(nanoseconds: 1_000_000)  // answers later, as a real request does
            let (status, body) = answer(req)
            return (status, Data(body.utf8))
        }
        let e = try Engine(db: db, fcDir: fc, codexHome: join(fc, "no-codex"), fetch: fetch, log: { kind, data in calls.logs.append("\(kind) \(data)") })
        return (e, calls)
    }

    func parse(_ s: String) -> [String: Any] { try! JSONSerialization.jsonObject(with: Data(s.utf8)) as! [String: Any] }

    @Test func `ticks through JavaScriptCore: samples, credits and both reports, no secret anywhere`() async throws {
        let fc = fcDir(NOW)
        let (e, calls) = try engine(fc)
        let first = parse(try await e.tick(NOW))
        #expect(first["did"] as? [String: Double] == ["sampled": 2])
        #expect(first["title"] as? String == "C ? X ?")
        let reports = first["reports"] as! [String: [String: Any]]
        for (kind, id) in [("claude", "c1"), ("codex", "x1")] {
            let report = parse(reports[kind]!["report"] as! String)
            #expect((report["accounts"] as! [[String: Any]]).map { $0["id"] as! String } == [id])
            #expect(report["nowEst"] is NSNull)
            #expect(reports[kind]!["computedAt"] as? Double == NOW)
        }
        #expect(calls.requests.map { $0.url!.absoluteString } == ["https://api.anthropic.com/api/oauth/usage?cedar_ember=1"])
        #expect(calls.requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer \(TOKEN)")
        #expect(calls.requests[0].timeoutInterval == 20)
        let seen = try await e.tick(NOW + MIN) + calls.logs.joined()
        for secret in [TOKEN, "REFRESH-SECRET", "CODEX-SECRET", "@example.com"] { #expect(!seen.contains(secret)) }
        #expect(parse(try await e.tick(NOW + 2 * MIN))["did"] is NSNull)
        #expect(parse(try await e.tick(NOW + 5 * MIN))["did"] as? [String: Double] == ["sampled": 2])
        #expect(calls.requests.count == 1)  // credits every 30 minutes
    }

    @Test func `keeps samples in Burn's store across restarts`() async throws {
        let path = join(tempDir(), "burn.db")
        let fc = fcDir(NOW)
        _ = try await engine(fc, try Store(path: path)).0.tick(NOW)
        let db = try Store(path: path)
        #expect(try db.all("SELECT * FROM usage_samples").count == 2)
        _ = try await engine(fc, db).0.tick(NOW + 5 * MIN)
        #expect(try db.all("SELECT * FROM usage_samples").count == 4)
    }

    @Test func `moves old spend_history to spend_usd once, in US$`() throws {
        let db = Store.memory()
        try db.run("INSERT INTO spend_history (account_id, hour, at, used_minor, peak_minor, limit_minor, currency, decimals, enabled) VALUES ('c1', 0, 1000, 12345, NULL, 50000, 'AUD', 2, 1)")
        try db.run("INSERT INTO spend_history (account_id, hour, at, used_minor, peak_minor, limit_minor, currency, decimals, enabled) VALUES ('c1', 3600000, 3601000, 500, NULL, NULL, 'USD', 2, 1)")
        try db.run("INSERT INTO spend_history (account_id, hour, at, used_minor, peak_minor, limit_minor, currency, decimals, enabled) VALUES ('c1', 7200000, 7201000, 500, NULL, NULL, 'EUR', 2, 1)")
        _ = try engine(tempDir(), db)
        let rows = try db.all("SELECT * FROM spend_usd ORDER BY at")
        // A$123.45 at 0.66 US$ per A$; EUR has no rate, so it is left out (toUsd).
        #expect(rows.map { [$0.double("at")!, $0.double("used_usd")!, $0.double("limit_usd") ?? -1] } == [[1000, 81.48, 330], [3_601_000, 5, -1]])
        _ = try engine(tempDir(), db)
        #expect(try db.all("SELECT * FROM spend_usd").count == 2)
    }

    @Test func `folds the laptop's tails and answers their upTo, an answer ending an away`() throws {
        let (e, _) = try engine(tempDir())
        #expect(try e.addPeer("null", since: 0) == nil)
        try e.peerAway()
        #expect(try e.addPeer(#"{"upTo":\#(NOW),"claude":[[\#(NOW - MIN),1.5]],"codex":[]}"#, since: 0) == NOW)
        try e.setOwn(#"{"upTo":\#(NOW),"claude":[],"codex":[]}"#)
    }
}

@Suite struct TokenTests {
    @Test func `reads this machine's logs as minutes, and the laptop sends a tail`() throws {
        let home = tempDir()
        let at = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: (NOW - 5 * MIN) / 1000))
        let line = json(["type": "assistant", "timestamp": at, "message": ["id": "m1", "model": "claude-opus-5-5", "usage": ["input_tokens": 1_000_000, "output_tokens": 0]]])
        write(join(home, "projects", "p", "s.jsonl"), line + "\n" + line + "\n")
        let reader = try TokenReader(claudeDir: join(home, "projects"), codexHome: join(home, "codex"), log: { _, _ in })
        #expect(try reader.since(0) == "null")
        let minute = (NOW - 5 * MIN) / MIN * MIN
        #expect(try reader.read(NOW) == #"{"upTo":\#(Int64(NOW)),"claude":[[\#(Int64(minute)),4]],"codex":[]}"#)
        let data = Data(try reader.read(NOW).utf8)
        let none = try JSONSerialization.jsonObject(with: Data(try minutesSince(data, minute + 1).utf8)) as! [String: Any]
        #expect((none["claude"] as! [Any]).isEmpty && none["upTo"] as? Double == NOW)
        let tail = try JSONSerialization.jsonObject(with: Data(try minutesSince(data, minute).utf8)) as! [String: Any]
        #expect((tail["claude"] as! [[Double]]) == [[minute, 4]])
    }

    @Test func `a reader or sampler that stopped reads as stale`() {
        #expect(stale(upTo: nil, now: NOW) == nil)
        #expect(stale(upTo: NOW - 2 * MIN, now: NOW) == nil)
        #expect(stale(upTo: NOW - staleAfter, now: NOW) == nil)
        #expect(stale(upTo: NOW - 25 * MIN, now: NOW) == "last read 25 min ago")
    }
}

/// engine/burn/peer.ts through JavaScriptCore: the laptop reads with its own logins, the box's sampler merges what it sent.
@Suite struct PeerReadingTests {
    /// Anthropic's usage answer: 200 for `good`'s token, 401 for any other.
    static func fetch(good: String, _ calls: Calls) -> Fetch {
        { req in
            calls.requests.append(req)
            let ok = req.value(forHTTPHeaderField: "Authorization") == "Bearer \(good)"
            return ok ? (200, Data(#"{"seven_day":{"utilization":70},"cedar_ember":{"grants":[]},"extra_usage":{"is_enabled":true,"used_credits":500,"monthly_limit":50000,"currency":"USD","decimal_places":2}}"#.utf8)) : (401, Data("{}".utf8))
        }
    }

    func report(_ tick: String, _ kind: String) -> [String: Any] {
        let reports = (try! JSONSerialization.jsonObject(with: Data(tick.utf8)) as! [String: Any])["reports"] as! [String: [String: Any]]
        return try! JSONSerialization.jsonObject(with: Data((reports[kind]!["report"] as! String).utf8)) as! [String: Any]
    }

    @Test func `the box reads an account its login cannot from the laptop, and only numbers cross`() async throws {
        // The laptop read c1 a minute ago with a working login; the box's reading is two days old and its login has expired.
        let laptopDir = fcDir(NOW - MIN, claude: 70, codex: 30)
        write(join(laptopDir, "credentials", "claude", "c1.json"), json(["claudeAiOauth": ["accessToken": "LAPTOP-SECRET", "refreshToken": "LAPTOP-REFRESH", "expiresAt": NOW + DAY]]))
        let laptopCalls = Calls()
        let reader = try ReadingsReader(fcDir: laptopDir, fetch: Self.fetch(good: "LAPTOP-SECRET", laptopCalls), log: { _, _ in })
        let readings = try await reader.read(NOW)
        #expect(atOf(readings) == NOW)
        #expect(laptopCalls.requests.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer LAPTOP-SECRET"])
        for secret in ["LAPTOP-SECRET", "LAPTOP-REFRESH", "CODEX-SECRET", "@example.com"] { #expect(!readings.contains(secret)) }

        let boxDir = fcDir(NOW - 2 * DAY, claude: 0, codex: 20)
        let calls = Calls()
        let db = Store.memory()
        let e = try Engine(db: db, fcDir: boxDir, codexHome: join(boxDir, "no-codex"), fetch: Self.fetch(good: "LAPTOP-SECRET", calls), log: { _, _ in })
        try e.setPeer(readings)
        let tick = try await e.tick(NOW)
        let c1 = (report(tick, "claude")["accounts"] as! [[String: Any]])[0]
        #expect(c1["pct"] as? Double == 70)
        #expect(c1["leftOut"] is NSNull)
        #expect(c1["resetsLeft"] as? Double == 0)
        #expect(((report(tick, "codex")["accounts"] as! [[String: Any]])[0])["pct"] as? Double == 30)
        // The box's own login has expired (fcDir saves it for a day) and no keychain is passed, so nothing is sent; c1
        // took the laptop's check and its spend is stored.
        #expect(calls.requests.isEmpty)
        #expect(try db.all("SELECT * FROM spend_usd").count == 1)
        #expect(try db.all("SELECT week_pct, stale FROM usage_samples WHERE kind = 'claude'").map { [$0.double("week_pct")!, $0.double("stale")!] } == [[70, 0]])
        #expect(!tick.contains("LAPTOP-SECRET") && !tick.contains(TOKEN))
    }

    @Test func `the box's sampler checks an account whose saved login expired with the Claude CLI's keychain token`() async throws {
        let boxDir = fcDir(NOW - MIN, claude: 70, codex: 30)
        write(join(boxDir, "credentials", "claude", "c1.json"), json(["claudeAiOauth": ["accessToken": "OLD-SECRET", "expiresAt": NOW - MIN]]))
        let calls = Calls()
        let good = Self.fetch(good: "LIVE-SECRET", calls)
        let fetch: Fetch = { req in
            guard req.url?.path == "/api/oauth/profile" else { return try await good(req) }
            calls.requests.append(req)
            return (200, Data(#"{"account":{"uuid":"c1"}}"#.utf8))
        }
        let live: LiveClaude = { json(["claudeAiOauth": ["accessToken": "LIVE-SECRET", "expiresAt": NOW + DAY]]) }
        let e = try Engine(db: Store.memory(), fcDir: boxDir, codexHome: join(boxDir, "no-codex"), fetch: fetch, live: live, log: { _, _ in })
        let tick = try await e.tick(NOW)
        #expect(calls.requests.map { [$0.url!.path, $0.value(forHTTPHeaderField: "Authorization")!] } == [["/api/oauth/profile", "Bearer LIVE-SECRET"], ["/api/oauth/usage", "Bearer LIVE-SECRET"]])
        #expect(((report(tick, "claude")["accounts"] as! [[String: Any]])[0]["check"] as? [String: Any])?["pct"] as? Double == 70)
        for secret in ["LIVE-SECRET", "OLD-SECRET"] { #expect(!tick.contains(secret)) }
    }

    @Test func `atOf is when the readings or report were written, nil for null or junk`() {
        #expect(atOf(#"{"at":\#(NOW),"claude":null,"codex":null,"credits":null}"#) == NOW)
        #expect(atOf("null") == nil)
        #expect(atOf("junk") == nil)
    }
}

/// The laptop as a fake: readings and token tails as given, or unreachable (an ssh failure).
final class FakePeer: Peer, @unchecked Sendable {
    let overlap: Ms = 10 * MIN
    var reachable = true
    var readingsJSON = "null"
    var tail = "null"
    var asked: [Ms] = []
    func fetch(since: Ms) throws -> String {
        asked.append(since)
        guard reachable else { throw EngineError(description: "ssh laptop: exit 255 timed out") }
        return tail
    }
    func readings() throws -> String {
        guard reachable else { throw EngineError(description: "ssh laptop: exit 255 timed out") }
        return readingsJSON
    }
}

@Suite struct SamplerTests {
    func sampler(_ peer: FakePeer) throws -> Sampler {
        let dir = fcDir(NOW - MIN, claude: 40, codex: 30)
        let e = try Engine(db: Store.memory(), fcDir: dir, codexHome: join(dir, "no-codex"), fetch: { _ in (401, Data("{}".utf8)) }, log: { _, _ in })
        let home = tempDir()
        let tokens = try TokenReader(claudeDir: join(home, "projects"), codexHome: join(home, "codex"), log: { _, _ in })
        return Sampler(engine: e, tokens: tokens, peer: peer, log: { _, _ in })
    }

    func object(_ json: String) -> [String: Any] { try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any] }

    @Test func `writes the report with when and what to say, and the laptop's readings go in`() async throws {
        let peer = FakePeer()
        peer.readingsJSON = #"{"at":\#(NOW),"claude":null,"codex":null,"credits":null}"#
        let r = object(try await sampler(peer).tick(NOW))
        #expect(r["at"] as? Double == NOW)
        #expect(r["notes"] as? [String] == [])
        #expect(r["title"] as? String == "C ? X ?")
        #expect((r["reports"] as? [String: Any])?["claude"] is [String: Any])
    }

    @Test func `says when the laptop's reader stopped or cannot be reached, and samples on`() async throws {
        let peer = FakePeer()
        peer.readingsJSON = #"{"at":\#(NOW - 25 * MIN),"claude":null,"codex":null,"credits":null}"#
        let s = try sampler(peer)
        #expect(object(try await s.tick(NOW))["notes"] as? [String] == ["Laptop readings: last read 25 min ago"])
        peer.reachable = false
        let r = object(try await s.tick(NOW + MIN))
        #expect(r["notes"] as? [String] == ["Laptop readings: ssh laptop: exit 255 timed out"])
        #expect((r["reports"] as? [String: Any])?["claude"] is [String: Any])
    }

    @Test func `fetches the laptop's minutes from a week back, then from its upTo; an unreachable laptop keeps the ask`() async throws {
        let peer = FakePeer()
        let s = try sampler(peer)
        peer.reachable = false
        await s.refreshTokens(NOW)
        peer.reachable = true
        peer.tail = #"{"upTo":\#(NOW - 2 * MIN),"claude":[],"codex":[]}"#
        await s.refreshTokens(NOW + 5 * MIN)
        await s.refreshTokens(NOW + 10 * MIN)
        #expect(peer.asked == [NOW - 7 * DAY - 10 * MIN, NOW + 5 * MIN - 7 * DAY - 10 * MIN, NOW - 12 * MIN])
    }

    @Test func `report puts at and notes first and keeps the tick's text`() {
        #expect(report(#"{"did":null,"title":"C 1.0 X 2.0"}"#, at: 5, notes: ["a \"b\""]) == #"{"at":5,"notes":["a \"b\""],"did":null,"title":"C 1.0 X 2.0"}"#)
        #expect(report("{}", at: 5, notes: []) == #"{"at":5,"notes":[]}"#)
    }
}
