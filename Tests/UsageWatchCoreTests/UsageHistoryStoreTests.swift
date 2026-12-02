import Foundation
import Testing
@testable import UsageWatchCore

@Suite("SQLite usage history")
struct UsageHistoryStoreTests {
    @Test("aggregates 30-day records and deduplicates copied Claude requests")
    func aggregatesWithoutDuplicates() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try UsageHistoryStore(path: directory.appending(path: "history.sqlite"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let claude = UsageRecord(
            provider: .claude,
            timestamp: now.addingTimeInterval(-60),
            model: "claude-opus",
            sessionID: "claude-session",
            tokens: .init(uncachedInput: 10, cachedInput: 20, cacheCreation: 5, output: 3),
            reportedCostUSD: 0.25,
            dedupeKey: "message:request"
        )
        let codex = UsageRecord(
            provider: .codex,
            timestamp: now.addingTimeInterval(-30),
            model: "gpt-test",
            sessionID: "codex-session",
            tokens: .init(uncachedInput: 40, cachedInput: 60, output: 25, reasoning: 10),
            reportedCostUSD: nil,
            dedupeKey: nil
        )

        try await store.replaceRecords(from: "/one.jsonl", with: [claude, codex])
        try await store.replaceRecords(from: "/copied.jsonl", with: [claude])
        let summary = try await store.summary(now: now, timeZone: TimeZone(secondsFromGMT: 0)!)

        #expect(summary.sessions == 2)
        #expect(summary.totalCostUSD == 0.25)
        #expect(summary.unpricedRecords == 1)
        #expect(summary.totals == .init(uncachedInput: 50, cachedInput: 80, cacheCreation: 5, output: 28, reasoning: 10))
        let claudeDay = summary.dailyCosts.first { $0.provider == .claude && $0.costUSD == 0.25 }
        let codexDay = summary.dailyCosts.first {
            $0.provider == .codex && $0.day == claudeDay?.day
        }
        #expect(claudeDay?.tokens == 38)
        #expect(codexDay?.tokens == 125)
    }

    @Test("prunes records outside the retention window")
    func prunesOldRecords() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try UsageHistoryStore(path: directory.appending(path: "history.sqlite"))
        let cutoff = Date(timeIntervalSince1970: 1_800_000_000)
        let old = UsageRecord.fixture(timestamp: cutoff.addingTimeInterval(-1))
        let retained = UsageRecord.fixture(timestamp: cutoff)
        try await store.replaceRecords(from: "/history.jsonl", with: [old, retained])

        try await store.pruneRecords(before: cutoff)

        #expect(try await store.recordCount() == 1)
    }

    @Test("reprices unchanged records when model rates become available")
    func repricesStoredRecords() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try UsageHistoryStore(path: directory.appending(path: "history.sqlite"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let record = UsageRecord(
            provider: .codex,
            timestamp: now,
            model: "openai/gpt-test",
            sessionID: "session",
            tokens: .init(uncachedInput: 10, cachedInput: 5, output: 2),
            reportedCostUSD: nil,
            dedupeKey: nil
        )
        try await store.replaceRecords(from: "/codex.jsonl", with: [record])

        try await store.reprice(using: [
            "gpt-test": .init(input: 0.1, output: 0.2, cacheRead: 0.01, cacheCreation: 0.1),
        ])
        let summary = try await store.summary(now: now, timeZone: TimeZone(secondsFromGMT: 0)!)

        #expect(abs(summary.totalCostUSD - 1.45) < 0.000_001)
        #expect(summary.unpricedRecords == 0)
    }
}

private extension UsageRecord {
    static func fixture(timestamp: Date) -> Self {
        Self(
            provider: .claude,
            timestamp: timestamp,
            model: "claude-test",
            sessionID: "session",
            tokens: .init(uncachedInput: 1),
            reportedCostUSD: 0.01,
            dedupeKey: nil
        )
    }
}
