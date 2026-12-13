import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Claude block note watcher")
struct ClaudeBlockNoteWatcherTests {
    @Test("does not fire at start when there is no file")
    func doesNotFireAtStartWithNoFile() async throws {
        let probe = ReactionProbe()
        let watcher = watcher(path: try scratch().appending(path: "missing.jsonl"), probe: probe)
        await watcher.start()
        defer { Task { await watcher.stop() } }

        try await Task.sleep(for: .milliseconds(200))

        #expect(await probe.count == 0)
    }

    @Test("fires once at start when notes are already on disk")
    func firesOnceAtStartWithAnExistingFile() async throws {
        // A block written while the app was down must still be honoured on the next launch.
        let path = try scratch().appending(path: "notes.jsonl")
        try Data("one\n".utf8).write(to: path)
        let probe = ReactionProbe()
        let watcher = watcher(path: path, probe: probe)
        await watcher.start()
        defer { Task { await watcher.stop() } }

        try await probe.wait(for: 1)
        try await Task.sleep(for: .milliseconds(200))

        #expect(await probe.count == 1)
    }

    @Test("stops when nothing holds the watcher any more")
    func stopsWhenTheOwnerIsGone() async throws {
        let path = try scratch().appending(path: "notes.jsonl")
        try Data("one\n".utf8).write(to: path)
        let probe = ReactionProbe()
        var watcher: ClaudeBlockNoteWatcher? = watcher(path: path, probe: probe)
        await watcher?.start()

        try await probe.wait(for: 1)
        watcher = nil
        try await Task.sleep(for: .milliseconds(100))
        let frozen = await probe.count
        try Data("one\ntwo\n".utf8).write(to: path)
        try await Task.sleep(for: .milliseconds(200))

        #expect(await probe.count == frozen)
    }

    @Test("fires when the file appears after launch")
    func firesWhenTheFileAppearsAfterLaunch() async throws {
        let path = try scratch().appending(path: "notes.jsonl")
        let probe = ReactionProbe()
        let watcher = watcher(path: path, probe: probe)
        await watcher.start()
        defer { Task { await watcher.stop() } }

        try await Task.sleep(for: .milliseconds(60))
        try Data("one\n".utf8).write(to: path)

        try await probe.wait(for: 1)
    }

    @Test("fires when the file is appended to")
    func firesWhenTheFileIsAppendedTo() async throws {
        let path = try scratch().appending(path: "notes.jsonl")
        try Data("one\n".utf8).write(to: path)
        let probe = ReactionProbe()
        let watcher = watcher(path: path, probe: probe)
        await watcher.start()
        defer { Task { await watcher.stop() } }

        try await probe.wait(for: 1)
        try Data("one\ntwo\n".utf8).write(to: path)

        try await probe.wait(for: 2)
    }

    @Test("fires when the file is rotated or shrinks")
    func firesWhenTheFileIsRotatedOrShrinks() async throws {
        let path = try scratch().appending(path: "notes.jsonl")
        try Data("one\ntwo\n".utf8).write(to: path)
        let probe = ReactionProbe()
        let watcher = watcher(path: path, probe: probe)
        await watcher.start()
        defer { Task { await watcher.stop() } }

        try await probe.wait(for: 1)
        try Data("x\n".utf8).write(to: path)

        try await probe.wait(for: 2)
    }

    @Test("does not fire while nothing changes")
    func doesNotFireWhileNothingChanges() async throws {
        let path = try scratch().appending(path: "notes.jsonl")
        try Data("one\n".utf8).write(to: path)
        let probe = ReactionProbe()
        let watcher = watcher(path: path, probe: probe)
        await watcher.start()
        defer { Task { await watcher.stop() } }

        try await probe.wait(for: 1)
        try await Task.sleep(for: .milliseconds(200))

        #expect(await probe.count == 1)
    }

    @Test("retries while the app is too busy to react")
    func retriesWhileTheAppIsBusy() async throws {
        let path = try scratch().appending(path: "notes.jsonl")
        try Data("one\n".utf8).write(to: path)
        let probe = ReactionProbe(handledFrom: 3)
        let ticks = TickCounter()
        // Waits on ticks, not wall-clock time: in a loaded parallel run the watcher's loop
        // can go seconds without being scheduled, so a fixed sleep proves nothing.
        let watcher = ClaudeBlockNoteWatcher(path: path, interval: .milliseconds(20), sleep: { interval in
            await ticks.finish()
            try await Task.sleep(for: interval)
        }) {
            await probe.react()
        }
        await watcher.start()
        defer { Task { await watcher.stop() } }

        // Two refusals must be retried without the file changing again.
        try await probe.wait(for: 3)
        // Once handled it must go quiet: each further tick is another chance to fire again.
        try await ticks.wait(for: await ticks.count + 5)

        #expect(await probe.count == 3)
    }

    @Test("stops on cancellation")
    func stopsOnCancellation() async throws {
        let path = try scratch().appending(path: "notes.jsonl")
        try Data("one\n".utf8).write(to: path)
        let probe = ReactionProbe()
        let watcher = watcher(path: path, probe: probe)
        await watcher.start()

        try await probe.wait(for: 1)
        await watcher.stop()
        let frozen = await probe.count
        try Data("one\ntwo\n".utf8).write(to: path)
        try await Task.sleep(for: .milliseconds(200))

        #expect(await probe.count == frozen)
    }

    private func watcher(path: URL, probe: ReactionProbe) -> ClaudeBlockNoteWatcher {
        ClaudeBlockNoteWatcher(path: path, interval: .milliseconds(20)) {
            await probe.react()
        }
    }

    private func scratch() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

/// Counts reactions, and can refuse the first few the way a busy refresh does.
private actor ReactionProbe {
    private(set) var count = 0
    private let handledFrom: Int

    init(handledFrom: Int = 1) {
        self.handledFrom = handledFrom
    }

    func react() -> Bool {
        count += 1
        return count >= handledFrom
    }

    /// The deadline only stops a stalled watcher hanging the run. It sits far above any
    /// real tick because a loaded parallel run can starve the loop for seconds.
    func wait(for target: Int, timeout: Duration = .seconds(60)) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while count < target {
            guard ContinuousClock.now < deadline else {
                Issue.record("watcher reached \(count) reactions, expected \(target)")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Counts finished watcher ticks through the watcher's injected sleep, so a test can wait
/// for the watcher to make progress instead of for time to pass.
private actor TickCounter {
    private(set) var count = 0

    func finish() {
        count += 1
    }

    func wait(for target: Int, timeout: Duration = .seconds(60)) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while count < target {
            guard ContinuousClock.now < deadline else {
                Issue.record("watcher finished \(count) ticks, expected \(target)")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
