import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Incremental transcript index")
struct UsageHistoryIndexerTests {
    @Test("indexes a Claude transcript into SQLite")
    func indexesClaudeTranscript() async throws {
        let fixture = try IndexFixture()
        defer { fixture.remove() }
        let transcript = fixture.claudeRoot.appending(path: "session.jsonl")
        try Data((claudeLine(input: 10, output: 3) + "\n").utf8).write(to: transcript)
        try markRecent(transcript)
        let store = try UsageHistoryStore(path: fixture.database)
        let indexer = UsageHistoryIndexer(
            store: store,
            claudeRoots: [fixture.claudeRoot],
            codexRoots: []
        )

        let result = try await indexer.refresh(
            now: Date(timeIntervalSince1970: 1_800_000_000),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )

        #expect(result.summary.sessions == 1)
        #expect(result.summary.totals.processed == 13)
        #expect(result.diagnostics.scannedFiles == 1)
        #expect(result.diagnostics.bytesRead > 0)
    }

    @Test("reads only newly appended transcript bytes after the first scan")
    func indexesOnlyAppendedBytes() async throws {
        let fixture = try IndexFixture()
        defer { fixture.remove() }
        let transcript = fixture.claudeRoot.appending(path: "session.jsonl")
        try Data((claudeLine(input: 10, output: 3) + "\n").utf8).write(to: transcript)
        try markRecent(transcript)
        let store = try UsageHistoryStore(path: fixture.database)
        let indexer = UsageHistoryIndexer(
            store: store,
            claudeRoots: [fixture.claudeRoot],
            codexRoots: []
        )
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try await indexer.refresh(now: now, timeZone: TimeZone(secondsFromGMT: 0)!)
        let appended = Data((claudeLine(input: 20, output: 4) + "\n").utf8)
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        try handle.write(contentsOf: appended)
        try handle.close()
        try markRecent(transcript)

        let result = try await indexer.refresh(now: now, timeZone: TimeZone(secondsFromGMT: 0)!)

        #expect(result.summary.totals.processed == 37)
        #expect(result.diagnostics.bytesRead == appended.count)
    }

    @Test("removes deleted transcript contributions on the next successful scan")
    func removesDeletedTranscript() async throws {
        let fixture = try IndexFixture()
        defer { fixture.remove() }
        let transcript = fixture.claudeRoot.appending(path: "session.jsonl")
        try Data((claudeLine(input: 10, output: 3) + "\n").utf8).write(to: transcript)
        try markRecent(transcript)
        let store = try UsageHistoryStore(path: fixture.database)
        let indexer = UsageHistoryIndexer(
            store: store,
            claudeRoots: [fixture.claudeRoot],
            codexRoots: []
        )
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try await indexer.refresh(now: now, timeZone: TimeZone(secondsFromGMT: 0)!)
        try FileManager.default.removeItem(at: transcript)

        let result = try await indexer.refresh(now: now, timeZone: TimeZone(secondsFromGMT: 0)!)

        #expect(result.summary.sessions == 0)
        #expect(result.summary.totals.processed == 0)
    }

    @Test("counts an incomplete JSONL record only after its newline arrives")
    func waitsForCompleteLine() async throws {
        let fixture = try IndexFixture()
        defer { fixture.remove() }
        let transcript = fixture.claudeRoot.appending(path: "session.jsonl")
        let complete = claudeLine(input: 10, output: 3) + "\n"
        let pending = claudeLine(input: 20, output: 4)
        try Data((complete + pending).utf8).write(to: transcript)
        try markRecent(transcript)
        let store = try UsageHistoryStore(path: fixture.database)
        let indexer = UsageHistoryIndexer(
            store: store,
            claudeRoots: [fixture.claudeRoot],
            codexRoots: []
        )
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let first = try await indexer.refresh(now: now, timeZone: TimeZone(secondsFromGMT: 0)!)
        #expect(first.summary.totals.processed == 13)
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\n".utf8))
        try handle.close()
        try markRecent(transcript)

        let second = try await indexer.refresh(now: now, timeZone: TimeZone(secondsFromGMT: 0)!)
        #expect(second.summary.totals.processed == 37)
    }

    @Test("does not scan transcript files older than the 30-day window")
    func skipsOldFiles() async throws {
        let fixture = try IndexFixture()
        defer { fixture.remove() }
        let transcript = fixture.claudeRoot.appending(path: "old.jsonl")
        try Data((claudeLine(input: 10, output: 3) + "\n").utf8).write(to: transcript)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
            ofItemAtPath: transcript.path
        )
        let store = try UsageHistoryStore(path: fixture.database)
        let indexer = UsageHistoryIndexer(
            store: store,
            claudeRoots: [fixture.claudeRoot],
            codexRoots: []
        )

        let result = try await indexer.refresh(
            now: Date(timeIntervalSince1970: 1_800_000_000),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )

        #expect(result.diagnostics.scannedFiles == 0)
        #expect(result.diagnostics.bytesRead == 0)
    }

    @Test("streams large transcripts through a bounded read buffer")
    func streamsLargeTranscript() async throws {
        let fixture = try IndexFixture()
        defer { fixture.remove() }
        let transcript = fixture.claudeRoot.appending(path: "large.jsonl")
        let lines = (0..<5_000).map { index in
            claudeLine(input: index + 1, output: 1)
        }.joined(separator: "\n") + "\n"
        try Data(lines.utf8).write(to: transcript)
        try markRecent(transcript)
        let store = try UsageHistoryStore(path: fixture.database)
        let indexer = UsageHistoryIndexer(
            store: store,
            claudeRoots: [fixture.claudeRoot],
            codexRoots: []
        )

        let result = try await indexer.refresh(
            now: Date(timeIntervalSince1970: 1_800_000_000),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )

        #expect(result.diagnostics.maximumReadBufferBytes < Data(lines.utf8).count / 4)
        #expect(result.diagnostics.maximumRecordBatchCount <= 500)
        #expect(result.summary.sessions == 1)
    }

    /// A reboot remounts the APFS volume under a new `st_dev`. Nothing about the file changed,
    /// so the checkpoint must still be reused instead of re-importing every transcript.
    @Test("reuses an unchanged transcript after the device number changes")
    func reusesTranscriptAcrossDeviceChange() async throws {
        let fixture = try IndexFixture()
        defer { fixture.remove() }
        let transcript = fixture.claudeRoot.appending(path: "session.jsonl")
        try Data((claudeLine(input: 10, output: 3) + "\n").utf8).write(to: transcript)
        try markRecent(transcript)
        let store = try UsageHistoryStore(path: fixture.database)
        let indexer = UsageHistoryIndexer(
            store: store,
            claudeRoots: [fixture.claudeRoot],
            codexRoots: []
        )
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = try await indexer.refresh(now: now, timeZone: TimeZone(secondsFromGMT: 0)!)
        #expect(first.diagnostics.scannedFiles == 1)

        let resolved = transcript.resolvingSymlinksInPath().path
        let stored = try #require(try await store.checkpoint(for: resolved))
        let rebooted = stored.device &+ 5
        try await store.saveCheckpoint(stored.rebound(to: rebooted))

        let second = try await indexer.refresh(now: now, timeZone: TimeZone(secondsFromGMT: 0)!)

        #expect(second.diagnostics.reusedFiles == 1)
        #expect(second.diagnostics.scannedFiles == 0)
        #expect(second.diagnostics.bytesRead == 0)
        #expect(second.summary.totals.processed == first.summary.totals.processed)
        // The stale device is refreshed in place, so an existing database heals itself.
        let healed = try #require(try await store.checkpoint(for: resolved))
        #expect(healed.device != rebooted)
    }

    @Test("keeps the read buffer bounded when a single line exceeds the cap")
    func boundsOverlongLines() async throws {
        let fixture = try IndexFixture()
        defer { fixture.remove() }
        let transcript = fixture.claudeRoot.appending(path: "session.jsonl")
        let cap = 64 * 1_024
        // One junk line far larger than the cap, wrapped by two real usage lines. The junk is
        // skipped, but the offset must still advance past it so the trailing line is parsed.
        var payload = Data((claudeLine(input: 10, output: 3) + "\n").utf8)
        payload.append(Data(repeating: 0x78, count: cap * 4))
        payload.append(Data("\n".utf8))
        payload.append(Data((claudeLine(input: 20, output: 4) + "\n").utf8))
        try payload.write(to: transcript)
        try markRecent(transcript)
        let store = try UsageHistoryStore(path: fixture.database)
        let indexer = UsageHistoryIndexer(
            store: store,
            claudeRoots: [fixture.claudeRoot],
            codexRoots: [],
            maximumLineBytes: cap
        )

        let result = try await indexer.refresh(
            now: Date(timeIntervalSince1970: 1_800_000_000),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )

        // Both real records survive the skipped junk line.
        #expect(result.summary.totals.processed == 37)
        // Peak buffer is one chunk past the cap, never the whole line.
        #expect(result.diagnostics.maximumReadBufferBytes <= cap * 2)
        #expect(result.diagnostics.bytesRead == Int64(payload.count))
    }

    /// A first run has no checkpoints at all, so every file is imported. Memory must stay flat
    /// across the whole sweep rather than scaling with the corpus.
    @Test("keeps the first full index bounded across many transcripts")
    func boundsFirstFullIndex() async throws {
        let fixture = try IndexFixture()
        defer { fixture.remove() }
        var totalBytes = 0
        for file in 0..<20 {
            let transcript = fixture.claudeRoot.appending(path: "session-\(file).jsonl")
            let lines = (0..<400).map { claudeLine(input: $0 + 1, output: 1) }
                .joined(separator: "\n") + "\n"
            let data = Data(lines.utf8)
            totalBytes += data.count
            try data.write(to: transcript)
            try markRecent(transcript)
        }
        let store = try UsageHistoryStore(path: fixture.database)
        let indexer = UsageHistoryIndexer(
            store: store,
            claudeRoots: [fixture.claudeRoot],
            codexRoots: []
        )
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let first = try await indexer.refresh(now: now, timeZone: TimeZone(secondsFromGMT: 0)!)

        #expect(first.diagnostics.scannedFiles == 20)
        #expect(first.diagnostics.bytesRead == Int64(totalBytes))
        // Flat in the corpus size: one read chunk plus the partial line it ends on.
        #expect(first.diagnostics.maximumReadBufferBytes <= 128 * 1_024)
        #expect(first.diagnostics.maximumRecordBatchCount <= 500)

        // Second sweep touches nothing.
        let second = try await indexer.refresh(now: now, timeZone: TimeZone(secondsFromGMT: 0)!)
        #expect(second.diagnostics.reusedFiles == 20)
        #expect(second.diagnostics.scannedFiles == 0)
        #expect(second.diagnostics.bytesRead == 0)
    }
}

private final class IndexFixture {
    let directory: URL
    let claudeRoot: URL
    let database: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        claudeRoot = directory.appending(path: "claude", directoryHint: .isDirectory)
        database = directory.appending(path: "history.sqlite")
        try FileManager.default.createDirectory(at: claudeRoot, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

private func claudeLine(input: Int, output: Int) -> String {
    """
    {"type":"assistant","timestamp":"2027-01-15T07:59:00Z","sessionId":"session-1","requestId":"request-\(input)","message":{"id":"message-\(input)","model":"claude-opus","usage":{"input_tokens":\(input),"output_tokens":\(output)}}}
    """
}

private func markRecent(_ path: URL) throws {
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: 1_800_000_000)],
        ofItemAtPath: path.path
    )
}
