import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Claude running-session signal and swap log")
struct ClaudeSessionSignalTests {
    @Test("creates a private placeholder when Claude Code has no credentials file")
    func createsMissingFile() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: ".credentials.json")

        try ClaudeCredentialsFileSignal(configDirectory: directory).credentialsChanged()

        #expect(try Data(contentsOf: file) == Data("{}".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test("moves the modification time of an existing file without changing its content")
    func touchesExistingFile() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: ".credentials.json")
        let content = Data(#"{"keep":"me"}"#.utf8)
        try content.write(to: file)
        let old = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)

        try ClaudeCredentialsFileSignal(configDirectory: directory).credentialsChanged()

        #expect(try Data(contentsOf: file) == content)
        let modified = try #require(
            try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        )
        #expect(modified.timeIntervalSinceNow > -60)
    }

    @Test("touches a symlink itself rather than the file it points at")
    func touchesSymlinkNotTarget() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appending(path: "real.json")
        try Data("{}".utf8).write(to: target)
        let old = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(
            at: directory.appending(path: ".credentials.json"),
            withDestinationURL: target
        )

        try ClaudeCredentialsFileSignal(configDirectory: directory).credentialsChanged()

        let targetModified = try #require(
            try FileManager.default.attributesOfItem(atPath: target.path)[.modificationDate] as? Date
        )
        #expect(targetModified == old)
    }

    @Test("fails loudly when the config folder is missing")
    func failsWithoutFolder() {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        #expect(throws: POSIXError.self) {
            try ClaudeCredentialsFileSignal(configDirectory: directory).credentialsChanged()
        }
    }

    @Test("appends one private JSON line per swap and reads them back in order")
    func logRoundTrip() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ClaudeSwitchLog(path: directory.appending(path: "nested/claude-switch-log.jsonl"))
        let first = ClaudeSwitchLogEntry(
            time: Date(timeIntervalSince1970: 1_800_000_000),
            host: "box",
            fromAccountUUID: "a",
            fromEmail: "a@example.com",
            toAccountUUID: "b",
            toEmail: "b@example.com",
            reason: .automatic([ClaudeSwitchTrigger(window: .weekly, utilization: 97.5)]),
            outcome: "switched",
            sessionsNotified: true
        )
        let second = ClaudeSwitchLogEntry(
            time: Date(timeIntervalSince1970: 1_800_000_060),
            host: "box",
            fromAccountUUID: nil,
            fromEmail: nil,
            toAccountUUID: "a",
            toEmail: "a@example.com",
            reason: .manual,
            outcome: "switch_busy",
            sessionsNotified: nil
        )

        try log.append(first)
        try log.append(second)

        #expect(try log.entries() == [first, second])
        let text = try String(contentsOf: log.path, encoding: .utf8)
        #expect(text.split(separator: "\n").count == 2)
        #expect(text.contains(#""reason":"automatic""#))
        #expect(text.contains(#""time":"2027-01-15T08:00:00Z""#))
        let attributes = try FileManager.default.attributesOfItem(atPath: log.path.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }
}

private func temporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}
