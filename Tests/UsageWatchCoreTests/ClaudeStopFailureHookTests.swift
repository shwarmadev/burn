import Foundation
import Testing
import UsageWatchModels
@testable import UsageWatchCore

@Suite("Claude stop-failure hook")
struct ClaudeStopFailureHookTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("takes the limit from the newest matching transcript record")
    func readsTheLimitFromTheNewestTranscriptRecord() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        let transcript = """
        {"isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"five_hour","resetsAt":\(Int(now.timeIntervalSince1970) + 1_800)}}
        {"isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"seven_day_opus","resetsAt":\(Int(now.timeIntervalSince1970) + 7_200)}}
        """

        let outcome = fixture.record(transcript: transcript, now: now)

        #expect(outcome == .noted)
        let note = try #require(fixture.notes.notes().last)
        #expect(note.limitType == .sevenDayOpus)
        #expect(note.resetsAt == now.addingTimeInterval(7_200))
        #expect(note.resetsAtSource == .transcript)
        #expect(note.accountUUID == "pilot")
    }

    @Test("ignores transcript records that are not a rate limit")
    func ignoresNonRateLimitRecords() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        let transcript = """
        {"isApiErrorMessage":false,"error":"rate_limit","quotaLimits":{"rateLimitType":"seven_day","resetsAt":\(Int(now.timeIntervalSince1970) + 7_200)}}
        {"isApiErrorMessage":true,"error":"overloaded","quotaLimits":{"rateLimitType":"seven_day","resetsAt":\(Int(now.timeIntervalSince1970) + 7_200)}}
        """

        _ = fixture.record(transcript: transcript, now: now)

        let note = try #require(fixture.notes.notes().last)
        #expect(note.resetsAtSource == .default)
    }

    @Test("accepts a reset as epoch seconds or as an ISO string")
    func acceptsEpochSecondsAndISOResets() throws {
        let epoch = try HookFixture()
        defer { epoch.remove() }
        let iso = try HookFixture()
        defer { iso.remove() }

        _ = epoch.record(
            transcript: #"{"isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"five_hour","resetsAt":1800003600}}"#,
            now: now
        )
        _ = iso.record(
            transcript: #"{"isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"five_hour","resetsAt":"2027-01-15T09:00:00Z"}}"#,
            now: now
        )

        #expect(epoch.notes.notes().last?.resetsAt == now.addingTimeInterval(3_600))
        #expect(iso.notes.notes().last?.resetsAt == now.addingTimeInterval(3_600))
    }

    @Test("falls back to the cached five-hour reset the app wrote")
    func fallsBackToTheCachedFiveHourReset() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        try fixture.writeCache(fiveHourResetsAt: now.addingTimeInterval(7_200))
        // The app writes this file with a plain JSONEncoder, so dates are reference-date
        // seconds. A hand-typed ISO fixture would pass against a shape nothing writes.
        let raw = try #require(String(data: try Data(contentsOf: fixture.cachePath), encoding: .utf8))
        #expect(raw.contains("2027-") == false)

        _ = fixture.record(transcript: "", now: now)

        let note = try #require(fixture.notes.notes().last)
        #expect(note.limitType == .fiveHour)
        #expect(note.resetsAt == now.addingTimeInterval(7_200))
        #expect(note.resetsAtSource == .cache)
    }

    @Test("ignores a cached reset that is in the past or further out than five hours")
    func ignoresACachedResetThatIsPastOrTooFar() throws {
        for offset in [-60.0, 9 * 3_600.0] {
            let fixture = try HookFixture()
            defer { fixture.remove() }
            try fixture.writeCache(fiveHourResetsAt: now.addingTimeInterval(offset))

            _ = fixture.record(transcript: "", now: now)

            #expect(fixture.notes.notes().last?.resetsAtSource == .default)
        }
    }

    @Test("defaults to a one hour block when nothing is known")
    func defaultsToOneHourWhenNothingIsKnown() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }

        _ = fixture.record(transcript: "", now: now)

        let note = try #require(fixture.notes.notes().last)
        #expect(note.resetsAt == now.addingTimeInterval(3_600))
        #expect(note.resetsAtSource == .default)
        #expect(note.limitType == .fiveHour)
    }

    @Test("clamps an absurd reset back to the default")
    func clampsAnAbsurdResetToTheDefault() throws {
        let tooLate = try HookFixture()
        defer { tooLate.remove() }
        let farFuture = try HookFixture()
        defer { farFuture.remove() }

        _ = tooLate.record(
            transcript: #"{"isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"five_hour","resetsAt":\#(Int(now.timeIntervalSince1970) + 9 * 3_600)}}"#,
            now: now
        )
        _ = farFuture.record(
            transcript: #"{"isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"seven_day","resetsAt":\#(Int(now.timeIntervalSince1970) + 30 * 86_400)}}"#,
            now: now
        )

        #expect(tooLate.notes.notes().last?.resetsAt == now.addingTimeInterval(3_600))
        #expect(tooLate.notes.notes().last?.resetsAtSource == .default)
        #expect(farFuture.notes.notes().last?.resetsAt == now.addingTimeInterval(3_600))
        #expect(farFuture.notes.notes().last?.resetsAtSource == .default)
    }

    @Test("blames the account Claude Code has live, and writes nothing without one")
    func usesTheActiveAccountFromClaudeState() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        _ = fixture.record(transcript: "", now: now)
        #expect(fixture.notes.notes().last?.accountUUID == "pilot")

        let broken = try HookFixture(state: "{ not json")
        defer { broken.remove() }
        #expect(broken.record(transcript: "", now: now) == .noActiveAccount)
        #expect(broken.notes.notes().isEmpty)

        let missing = try HookFixture(state: nil)
        defer { missing.remove() }
        #expect(missing.record(transcript: "", now: now) == .noActiveAccount)
        #expect(missing.notes.notes().isEmpty)
    }

    @Test("skips a note that raced a swap")
    func skipsANoteThatRacedASwap() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        try fixture.writeSwitchLine(to: "pilot", outcome: "switched", time: now.addingTimeInterval(-3))

        #expect(fixture.record(transcript: "", now: now) == .swapRaced)
        #expect(fixture.notes.notes().isEmpty)
    }

    @Test("writes the note when the last swap is old")
    func writesTheNoteWhenTheLastSwapIsOld() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        try fixture.writeSwitchLine(to: "pilot", outcome: "switched", time: now.addingTimeInterval(-60))

        #expect(fixture.record(transcript: "", now: now) == .noted)
        #expect(fixture.notes.notes().count == 1)
    }

    @Test("writes the note when the last swap failed")
    func writesTheNoteWhenTheLastSwapFailed() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        try fixture.writeSwitchLine(to: "pilot", outcome: "switch_busy", time: now.addingTimeInterval(-1))

        #expect(fixture.record(transcript: "", now: now) == .noted)
        #expect(fixture.notes.notes().count == 1)
    }

    @Test("reads only the tail of a huge swap log")
    func readsOnlyTheTailOfAHugeSwitchLog() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        for index in 0..<8_000 {
            try fixture.writeSwitchLine(
                to: "filler-\(index)",
                outcome: "switched",
                time: now.addingTimeInterval(-86_400)
            )
        }
        try fixture.writeSwitchLine(to: "pilot", outcome: "switched", time: now.addingTimeInterval(-3))
        #expect(try Data(contentsOf: fixture.switchLogPath).count > 1 << 20)

        #expect(fixture.switchLog.lastEntry()?.toAccountUUID == "pilot")
    }

    @Test("keeps a complete line when the tail lands exactly on a newline")
    func keepsACompleteLineOnANewlineBoundary() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        try fixture.writeSwitchLine(to: "older", outcome: "switched", time: now.addingTimeInterval(-600))
        let afterFirst = try Data(contentsOf: fixture.switchLogPath).count
        try fixture.writeSwitchLine(to: "pilot", outcome: "switched", time: now.addingTimeInterval(-60))
        let total = try Data(contentsOf: fixture.switchLogPath).count

        // The window starts on the newline that ends the previous line, so the last line
        // is whole and must not be mistaken for a fragment.
        #expect(fixture.switchLog.lastEntry(maxBytes: total - afterFirst)?.toAccountUUID == "pilot")
    }

    @Test("reads a wide enough tail by default")
    func readsAWideEnoughTailByDefault() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        // One line longer than the old 4 KiB window. Anything narrower sees only a
        // fragment, decides the log is unreadable, and skips the swap race check.
        try fixture.writeSwitchLine(
            to: String(repeating: "pilot", count: 1_200),
            outcome: "switched",
            time: now.addingTimeInterval(-3)
        )

        #expect(fixture.switchLog.lastEntry()?.outcome == "switched")
    }

    @Test("finds when an account last took over")
    func findsWhenAnAccountTookOver() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }

        #expect(fixture.switchLog.lastSwitch(toAccountUUID: "pilot") == nil)

        try fixture.writeSwitchLine(to: "pilot", outcome: "switched", time: now.addingTimeInterval(-600))
        try fixture.writeSwitchLine(to: "alex", outcome: "switched", time: now.addingTimeInterval(-300))
        try fixture.writeSwitchLine(to: "pilot", outcome: "switch_busy", time: now.addingTimeInterval(-100))

        #expect(fixture.switchLog.lastSwitch(toAccountUUID: "PILOT") == now.addingTimeInterval(-600))
        #expect(fixture.switchLog.lastSwitch(toAccountUUID: "nobody") == nil)
        // Outside the tail window the log simply has no record of it.
        #expect(fixture.switchLog.lastSwitch(toAccountUUID: "pilot", maxBytes: 16) == nil)
    }

    @Test("writes a note only with positive evidence of a rate limit")
    func requiresPositiveEvidenceOfARateLimit() throws {
        // Nothing says this was a limit: the matcher alone is not evidence, because a
        // mis-scoped matcher would sideline a healthy account on every ordinary failure.
        let empty = try HookFixture()
        defer { empty.remove() }
        #expect(empty.recorder.record(payload: Data(), transcriptReader: { _ in nil }, now: now) == .notRateLimited)
        #expect(empty.notes.notes().isEmpty)

        let garbage = try HookFixture()
        defer { garbage.remove() }
        #expect(
            garbage.recorder.record(payload: Data("not json".utf8), transcriptReader: { _ in nil }, now: now)
                == .notRateLimited
        )
        #expect(garbage.notes.notes().isEmpty)

        let other = try HookFixture()
        defer { other.remove() }
        #expect(
            other.recorder.record(
                payload: Data(#"{"hook_event_name":"StopFailure","error":"overloaded"}"#.utf8),
                transcriptReader: { _ in nil },
                now: now
            ) == .notRateLimited
        )
        #expect(other.notes.notes().isEmpty)
    }

    @Test("accepts the payload or the transcript as evidence")
    func acceptsEitherSourceAsEvidence() throws {
        let fromPayload = try HookFixture()
        defer { fromPayload.remove() }
        #expect(fromPayload.record(transcript: "", now: now) == .noted)
        #expect(fromPayload.notes.notes().last?.resetsAtSource == .default)

        let fromTranscript = try HookFixture()
        defer { fromTranscript.remove() }
        let record = #"{"isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"five_hour","resetsAt":1800003600}}"#
        #expect(
            fromTranscript.recorder.record(
                payload: Data(#"{"hook_event_name":"StopFailure","transcript_path":"/tmp/t.jsonl"}"#.utf8),
                transcriptReader: { _ in Data(record.utf8) },
                now: now
            ) == .noted
        )
        #expect(fromTranscript.notes.notes().last?.resetsAtSource == .transcript)
    }

    @Test("reports a note it could not write instead of claiming success")
    func reportsAFailedWrite() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        // A directory where the notes file should be: append can never succeed.
        try FileManager.default.createDirectory(at: fixture.notesPath, withIntermediateDirectories: true)

        #expect(fixture.record(transcript: "", now: now) == .writeFailed)
    }

    @Test("keeps the notes folder private")
    func keepsTheNotesFolderPrivate() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        let nested = fixture.directory.appending(path: "support", directoryHint: .isDirectory)
        let notes = ClaudeBlockNotesFile(path: nested.appending(path: "claude-block-notes.jsonl"))

        try notes.append(ClaudeBlockNote(
            time: now,
            accountUUID: "pilot",
            limitType: .fiveHour,
            resetsAt: now.addingTimeInterval(3_600),
            resetsAtSource: .default
        ))

        let permissions = try FileManager.default
            .attributesOfItem(atPath: nested.path)[.posixPermissions] as? Int
        #expect(permissions == 0o700)
    }

    @Test("stores no conversation text")
    func storesNoConversationText() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        let payload = #"""
        {"hook_event_name":"StopFailure","error":"rate_limit","transcript_path":"/tmp/t.jsonl","cwd":"/secret/workspace","last_assistant_message":"the-secret-sentence","session_id":"abc"}
        """#
        let transcript = #"""
        {"isApiErrorMessage":true,"error":"rate_limit","message":{"content":"another-secret-sentence"},"quotaLimits":{"rateLimitType":"five_hour","resetsAt":1800003600}}
        """#

        _ = fixture.recorder.record(
            payload: Data(payload.utf8),
            transcriptReader: { _ in Data(transcript.utf8) },
            now: now
        )

        let written = try #require(String(data: try Data(contentsOf: fixture.notesPath), encoding: .utf8))
        #expect(written.contains("the-secret-sentence") == false)
        #expect(written.contains("another-secret-sentence") == false)
        #expect(written.contains("/secret/workspace") == false)
        #expect(written.contains("abc") == false)
    }

    @Test("reads only the tail of a huge transcript")
    func readsOnlyTheTailOfAHugeTranscript() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        let record = #"{"isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"five_hour","resetsAt":1800003600}}"#
        let filler = String(repeating: "{\"filler\":\"\(String(repeating: "x", count: 200))\"}\n", count: 10_000)

        let atEnd = fixture.directory.appending(path: "tail.jsonl")
        try Data("\(filler)\(record)\n".utf8).write(to: atEnd)
        let atStart = fixture.directory.appending(path: "head.jsonl")
        try Data("\(record)\n\(filler)".utf8).write(to: atStart)

        let tail = try #require(ClaudeStopFailureHook.tail(of: atEnd))
        #expect(ClaudeStopFailureHook.limit(inTranscript: tail)?.type == .fiveHour)
        let head = try #require(ClaudeStopFailureHook.tail(of: atStart))
        #expect(ClaudeStopFailureHook.limit(inTranscript: head) == nil)
    }
}

private final class HookFixture {
    let directory: URL
    let notesPath: URL
    let switchLogPath: URL
    let statePath: URL
    let cachePath: URL
    let notes: ClaudeBlockNotesFile
    let switchLog: ClaudeSwitchLog
    let recorder: ClaudeBlockNoteRecorder

    init(state: String? = #"{"oauthAccount":{"accountUuid":"pilot"}}"#) throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        notesPath = directory.appending(path: "claude-block-notes.jsonl")
        switchLogPath = directory.appending(path: "claude-switch-log.jsonl")
        statePath = directory.appending(path: ".claude.json")
        cachePath = directory.appending(path: "native-claude-cache.json")
        notes = ClaudeBlockNotesFile(path: notesPath)
        switchLog = ClaudeSwitchLog(path: switchLogPath)
        recorder = ClaudeBlockNoteRecorder(
            notes: notes,
            switchLog: switchLog,
            statePath: statePath,
            cachePath: cachePath
        )
        if let state {
            try Data(state.utf8).write(to: statePath)
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    func record(transcript: String, now: Date) -> ClaudeBlockNoteOutcome {
        recorder.record(
            payload: Data(#"{"hook_event_name":"StopFailure","error":"rate_limit","transcript_path":"/tmp/t.jsonl"}"#.utf8),
            transcriptReader: { _ in transcript.isEmpty ? nil : Data(transcript.utf8) },
            now: now
        )
    }

    /// Written the way `ClaudeAccountService` writes it: a plain `JSONEncoder`, so dates
    /// are seconds since the 2001 reference date rather than ISO strings.
    func writeCache(fiveHourResetsAt: Date) throws {
        let cache = CacheMirror(
            schemaVersion: 1,
            accounts: ["pilot": CachedMirror(
                usage: ClaudeUsageSnapshot(
                    fiveHour: UsageWindow(utilization: 100, resetsAt: fiveHourResetsAt),
                    weekly: nil,
                    fable: nil
                ),
                updatedAt: Date(timeIntervalSince1970: 1_799_999_000)
            )]
        )
        try JSONEncoder().encode(cache).write(to: cachePath)
    }

    func writeSwitchLine(to accountUUID: String, outcome: String, time: Date) throws {
        try switchLog.append(ClaudeSwitchLogEntry(
            time: time,
            host: "test-host",
            fromAccountUUID: "other",
            fromEmail: "other@example.com",
            toAccountUUID: accountUUID,
            toEmail: "\(accountUUID)@example.com",
            reason: .manual,
            outcome: outcome,
            sessionsNotified: true
        ))
    }
}

private struct CacheMirror: Codable {
    let schemaVersion: Int
    let accounts: [String: CachedMirror]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case accounts
    }
}

private struct CachedMirror: Codable {
    let usage: ClaudeUsageSnapshot
    let updatedAt: Date
}
