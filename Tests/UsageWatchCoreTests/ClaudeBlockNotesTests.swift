import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Claude block notes")
struct ClaudeBlockNotesTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("pins the block note line shape")
    func pinsTheNoteLineShape() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }

        try fixture.file.append(note(resetsAt: now.addingTimeInterval(3_600)))

        let line = try #require(try Data(contentsOf: fixture.path).split(separator: 0x0A).first)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
        #expect(Set(object.keys) == [
            "schema_version", "time", "account_uuid", "limit_type", "resets_at", "resets_at_source",
        ])
        #expect(object["limit_type"] as? String == "five_hour")
        #expect(object["resets_at"] as? String == "2027-01-15T09:00:00Z")
        #expect(object["resets_at_source"] as? String == "transcript")
    }

    @Test("collapses identical notes into one block")
    func collapsesIdenticalNotesIntoOneBlock() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        let stormed = note(resetsAt: now.addingTimeInterval(3_600))
        for _ in 0..<12 {
            try fixture.file.append(stormed)
        }

        #expect(fixture.file.blocks(now: now).count == 1)
    }

    @Test("drops a block whose reset has arrived")
    func dropsExpiredBlocks() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        try fixture.file.append(note(accountUUID: "past", resetsAt: now.addingTimeInterval(-1)))
        try fixture.file.append(note(accountUUID: "now", resetsAt: now))
        try fixture.file.append(note(accountUUID: "future", resetsAt: now.addingTimeInterval(1)))

        #expect(fixture.file.blocks(now: now).map(\.accountUUID) == ["future"])
    }

    @Test("keeps the newest observation time of a collapsed group")
    func keepsTheNewestObservationTime() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        let resetsAt = now.addingTimeInterval(3_600)
        for age in [300.0, 60.0, 5.0] {
            try fixture.file.append(note(time: now.addingTimeInterval(-age), resetsAt: resetsAt))
        }

        let blocks = fixture.file.blocks(now: now)
        #expect(blocks.count == 1)
        #expect(blocks.first?.observedAt == now.addingTimeInterval(-5))
    }

    @Test("keeps both windows when one account is blocked twice")
    func keepsBothWindowsForOneAccount() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        try fixture.file.append(note(limitType: .fiveHour, resetsAt: now.addingTimeInterval(3_600)))
        try fixture.file.append(note(limitType: .sevenDay, resetsAt: now.addingTimeInterval(86_400)))

        #expect(fixture.file.blocks(now: now).count == 2)
    }

    @Test("reads a limit type it does not know as unknown")
    func readsAnUnknownLimitTypeAsUnknown() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        try fixture.write(
            #"{"account_uuid":"pilot","limit_type":"quantum","resets_at":"2027-01-15T09:00:00Z","resets_at_source":"transcript","schema_version":1,"time":"2027-01-15T07:59:00Z"}"#
        )

        let blocks = fixture.file.blocks(now: now)
        #expect(blocks.count == 1)
        #expect(blocks.first?.limitType == .unknown)
    }

    @Test("skips a line it cannot read")
    func skipsUnreadableLines() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        try fixture.file.append(note(resetsAt: now.addingTimeInterval(3_600)))
        try fixture.append(#"{"trunc"#)

        #expect(fixture.file.blocks(now: now).count == 1)
    }

    @Test("keys the badge lookup case-insensitively, latest reset first")
    func keysBlockedUntilCaseInsensitively() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        try fixture.file.append(note(accountUUID: "Pilot-UUID", resetsAt: now.addingTimeInterval(3_600)))
        try fixture.file.append(note(
            accountUUID: "pilot-uuid",
            limitType: .sevenDay,
            resetsAt: now.addingTimeInterval(7_200)
        ))

        let blocked = fixture.file.blockedUntil(now: now)

        #expect(blocked["pilot-uuid"] == now.addingTimeInterval(7_200))
        #expect(blocked.count == 1)
    }

    @Test("reads a missing file as no blocks")
    func readsAMissingFileAsNoBlocks() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }

        #expect(fixture.file.notes().isEmpty)
        #expect(fixture.file.blocks(now: now).isEmpty)
    }

    @Test("compacts a large file only when nothing has been written lately")
    func compactsOnlyWhenLargeAndQuiet() throws {
        let quiet = try BlockNotesFixture()
        defer { quiet.remove() }
        try quiet.fill(expired: 600, live: 1, newestAge: 300, now: now)
        let before = try Data(contentsOf: quiet.path).count

        quiet.file.compactIfNeeded(now: now)

        #expect(try Data(contentsOf: quiet.path).count < before)
        #expect(quiet.file.notes().count == 1)
        #expect(quiet.file.blocks(now: now).count == 1)

        let busy = try BlockNotesFixture()
        defer { busy.remove() }
        try busy.fill(expired: 600, live: 1, newestAge: 10, now: now)
        let untouched = try Data(contentsOf: busy.path)

        busy.file.compactIfNeeded(now: now)

        #expect(try Data(contentsOf: busy.path) == untouched)
    }

    @Test("drops expired notes from a small file too, so old blocks never linger")
    func dropsExpiredNotesFromASmallFile() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        // The laptop on 10-11: two notes from 10-07 next to today's live block.
        try fixture.fill(expired: 2, live: 1, newestAge: 300, now: now)

        fixture.file.compactIfNeeded(now: now)

        #expect(fixture.file.notes().map(\.accountUUID) == ["live-0"])
    }

    @Test("leaves a file with only live notes untouched")
    func leavesLiveNotesAlone() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        try fixture.fill(expired: 0, live: 2, newestAge: 300, now: now)
        let before = try FileManager.default.attributesOfItem(atPath: fixture.path.path)[.systemFileNumber] as? Int

        fixture.file.compactIfNeeded(now: now)

        let after = try FileManager.default.attributesOfItem(atPath: fixture.path.path)[.systemFileNumber] as? Int
        // Same inode: no atomic rewrite happened.
        #expect(before == after)
        #expect(fixture.file.notes().count == 2)
    }

    private func note(
        accountUUID: String = "pilot",
        limitType: ClaudeLimitType = .fiveHour,
        time: Date? = nil,
        resetsAt: Date
    ) -> ClaudeBlockNote {
        ClaudeBlockNote(
            time: time ?? now.addingTimeInterval(-60),
            accountUUID: accountUUID,
            limitType: limitType,
            resetsAt: resetsAt,
            resetsAtSource: .transcript
        )
    }
}

final class BlockNotesFixture {
    let directory: URL
    let path: URL
    let file: ClaudeBlockNotesFile

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        path = directory.appending(path: "claude-block-notes.jsonl")
        file = ClaudeBlockNotesFile(path: path)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    func write(_ line: String) throws {
        try Data("\(line)\n".utf8).write(to: path)
    }

    func append(_ line: String) throws {
        let handle = try FileHandle(forWritingTo: path)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\(line)\n".utf8))
        try handle.close()
    }

    /// `expired` dead notes then `live` ones, with `newestAge` seconds since the last write.
    func fill(expired: Int, live: Int, newestAge: TimeInterval, now: Date) throws {
        for index in 0..<expired {
            try file.append(ClaudeBlockNote(
                time: now.addingTimeInterval(-newestAge - Double(expired - index)),
                accountUUID: "expired-\(index)",
                limitType: .fiveHour,
                resetsAt: now.addingTimeInterval(-1),
                resetsAtSource: .default
            ))
        }
        for index in 0..<live {
            try file.append(ClaudeBlockNote(
                time: now.addingTimeInterval(-newestAge),
                accountUUID: "live-\(index)",
                limitType: .fiveHour,
                resetsAt: now.addingTimeInterval(3_600),
                resetsAtSource: .transcript
            ))
        }
    }
}
