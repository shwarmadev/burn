// Parity, Burn's side: the app's Engine (the bundle in JavaScriptCore, Burn's SQLite store) ticked on the frozen
// inputs (BURN_PARITY_DIR, set by the parity run) as the run's Factory side ticks Factory's sampler: the
// same fake vault and credit answers, the same token minutes (the laptop's; the box's empty), the same tick times.
// Writes burn.jsonl for the run's compare step. Skipped without BURN_PARITY_DIR.
import Foundation
import Testing

@testable import BurnCore

@Suite struct ParityTests {
    static let dir = ProcessInfo.processInfo.environment["BURN_PARITY_DIR"] ?? ""

    @Test(.enabled(if: !dir.isEmpty)) func `ticks Burn's engine on the snapshot and writes burn.jsonl`() async throws {
        let dir = Self.dir
        let meta = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: join(dir, "meta.json")))) as? [String: Any]
        let at = try #require(meta?["at"] as? Double)
        // Each token's answer, as bytes (Sendable), from answers.json; anything else is a 401, as common.ts fakeFetch.
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: join(dir, "answers.json")))) as? [String: Any] ?? [:]
        let answers = try raw.mapValues { try JSONSerialization.data(withJSONObject: $0) }
        let fetch: Fetch = { req in
            let token = (req.value(forHTTPHeaderField: "Authorization") ?? "").replacingOccurrences(of: "Bearer ", with: "")
            guard let body = answers[token] else { return (401, Data("{}".utf8)) }
            return (200, body)
        }
        // Burn's own copy of the store, so the snapshot's stays as it was for a rerun.
        let db = join(dir, "burn-swift.db")
        try? FileManager.default.removeItem(atPath: db)
        try FileManager.default.copyItem(atPath: join(dir, "burn.db"), toPath: db)
        let engine = try Engine(db: Store(path: db), fcDir: join(dir, "fc"), codexHome: join(dir, "codex"), fetch: fetch, log: { _, _ in })
        try engine.setOwn(String(decoding: try Data(contentsOf: URL(fileURLWithPath: join(dir, "tokens.json"))), as: UTF8.self))
        try engine.addPeer(#"{"upTo":\#(Int64(at)),"claude":[],"codex":[]}"#, since: at)

        var lines: [String] = []
        for i in 0..<13 {
            let now = at + Double(i) * 5 * 60_000
            let tick = try JSONSerialization.jsonObject(with: Data(try await engine.tick(now).utf8)) as? [String: Any] ?? [:]
            lines.append(json(["now": now, "did": tick["did"] ?? NSNull(), "reports": tick["reports"] ?? NSNull()]))
        }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: join(dir, "burn.jsonl")))
    }
}
