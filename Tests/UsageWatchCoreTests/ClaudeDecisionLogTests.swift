import Foundation
import Testing
import UsageWatchModels
@testable import UsageWatchCore

@Suite("Claude decision log")
struct ClaudeDecisionLogTests {
    @Test("writes one line per decision and reads it back")
    func writesOneLinePerDecision() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ClaudeDecisionLog(path: directory.appending(path: "claude-decision-log.jsonl"))
        let first = entry(outcome: .notTriggered)
        let second = entry(outcome: .switched)

        try log.append(first)
        try log.append(second)

        let lines = try Data(contentsOf: log.path).split(separator: 0x0A)
        #expect(lines.count == 2)
        #expect(try log.entries() == [first, second])
    }

    @Test("pins the decision line shape and keeps secrets out")
    func pinsTheLineShape() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ClaudeDecisionLog(path: directory.appending(path: "claude-decision-log.jsonl"))

        try log.append(entry(outcome: .switched))

        let line = try #require(try Data(contentsOf: log.path).split(separator: 0x0A).first)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
        #expect(Set(object.keys) == [
            "schema_version", "time", "host", "trigger", "active_account_uuid",
            "accounts", "thresholds", "blocks", "outcome", "target_account_uuid",
            "triggered_windows", "attempt_id",
        ])
        let account = try #require((object["accounts"] as? [[String: Any]])?.first)
        #expect(Set(account.keys) == [
            "account_uuid", "email", "is_active", "freshness",
            "five_hour", "weekly", "fable", "blocked_until",
        ])
        #expect(object["outcome"] as? String == "switched")
        #expect(object["trigger"] as? String == "poll")
        #expect(object["triggered_windows"] as? [String] == ["fiveHour"])
        #expect((object["thresholds"] as? [String: Any])?["five_hour"] as? Double == 97)
        #expect(String(describing: object).contains("token") == false)
        #expect(String(describing: object).contains("refresh") == false)
    }

    @Test("rotates once at the size limit")
    func rotatesOnceAtTheSizeLimit() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "claude-decision-log.jsonl")
        let previous = directory.appending(path: "claude-decision-log.1.jsonl")
        let log = ClaudeDecisionLog(path: path, rotateAtBytes: 2 << 20)
        let filler = Data(repeating: 0x61, count: 2 << 20)
        try filler.write(to: path)

        try log.append(entry(outcome: .notTriggered))

        #expect(try Data(contentsOf: path).split(separator: 0x0A).count == 1)
        #expect(try Data(contentsOf: previous) == filler)

        try log.append(entry(outcome: .switched))

        #expect(try Data(contentsOf: path).split(separator: 0x0A).count == 2)
        #expect(try Data(contentsOf: previous) == filler)
    }

    @Test("rotation overwrites an existing previous generation")
    func survivesAnUnreadablePreviousGeneration() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "claude-decision-log.jsonl")
        let previous = directory.appending(path: "claude-decision-log.1.jsonl")
        let log = ClaudeDecisionLog(path: path, rotateAtBytes: 16)
        try Data("stale".utf8).write(to: previous)
        try Data(repeating: 0x61, count: 64).write(to: path)

        try log.append(entry(outcome: .notTriggered))

        #expect(try Data(contentsOf: path).split(separator: 0x0A).count == 1)
        #expect(try Data(contentsOf: previous).count == 64)
    }

    @Test("keeps the log folder private")
    func keepsTheLogFolderPrivate() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let nested = directory.appending(path: "support", directoryHint: .isDirectory)
        let log = ClaudeDecisionLog(path: nested.appending(path: "claude-decision-log.jsonl"))

        try log.append(entry(outcome: .notTriggered))

        let permissions = try FileManager.default
            .attributesOfItem(atPath: nested.path)[.posixPermissions] as? Int
        #expect(permissions == 0o700)
    }

    @Test("skips a line it cannot read instead of losing the file")
    func skipsUnreadableLines() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "claude-decision-log.jsonl")
        let log = ClaudeDecisionLog(path: path)
        try log.append(entry(outcome: .switched))
        let handle = try FileHandle(forWritingTo: path)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"trunc\n".utf8))
        try handle.close()

        #expect(try log.entries().count == 1)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func entry(outcome: ClaudeDecisionOutcome) -> ClaudeDecisionLogEntry {
        ClaudeDecisionLogEntry(
            time: Date(timeIntervalSince1970: 1_800_000_000),
            host: "box",
            trigger: .poll,
            activeAccountUUID: "pilot",
            accounts: [ClaudeDecisionAccount(
                accountUUID: "pilot",
                email: "pilot@example.com",
                isActive: true,
                freshness: .fresh,
                fiveHour: 53,
                weekly: 52,
                fable: 98,
                blockedUntil: Date(timeIntervalSince1970: 1_800_018_000)
            )],
            thresholds: ClaudeThresholds(fiveHour: 97, weekly: 97),
            blocks: [],
            outcome: outcome,
            targetAccountUUID: "alex",
            triggeredWindows: [.fiveHour],
            attemptID: "pilot:alex:fiveHour"
        )
    }
}
