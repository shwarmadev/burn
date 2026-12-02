// When ControlRunner calls each ControlExtension hook. The runner is built on a scratch home
// whose config.json starts invalid, so its authorization check fails before any Keychain read.
import Foundation
import Testing
import UsageWatchCore
import UsageWatchModels
@testable import BurnControl

@MainActor
final class SpyExtension: ControlExtension {
    private(set) var calls: [String] = []
    private(set) var changes: [UsageOnlyChange] = []
    private(set) var usageOnly: (@MainActor () -> Bool)?
    private(set) weak var owner: AnyObject?
    var canRecheckCodexSessions = true

    var credentialChanges: (any CodexCredentialChangeRecording)? {
        calls.append("credentialChanges")
        return nil
    }

    var codexSwitchHeld: @Sendable () -> Bool {
        calls.append("codexSwitchHeld")
        return { false }
    }

    func start(owner: AnyObject, usageOnly: @escaping @MainActor () -> Bool) {
        calls.append("start")
        self.owner = owner
        self.usageOnly = usageOnly
    }

    func didRefresh(_ snapshot: UsageWatchSnapshot) async {
        calls.append("didRefresh")
    }

    func usageOnlyChanged(_ change: UsageOnlyChange) async {
        changes.append(change)
    }

    nonisolated func cancelTasks() {}

    private(set) var handled: [ControlAction] = []
    /// What `handle` answers; nil means "not mine".
    var answer: (ok: Bool, message: String)?
    /// When set, `handle` waits here until the test resumes it.
    var gate: CheckedContinuation<Void, Never>?
    var holdsHandle = false

    func handle(_ action: ControlAction) async -> (ok: Bool, message: String)? {
        handled.append(action)
        if holdsHandle {
            await withCheckedContinuation { gate = $0 }
        }
        return answer
    }

    var status = ControlExtensionStatus(restartStatus: nil, codexSessions: nil, isBusy: false)

    func clear() {
        calls = []
        changes = []
    }
}

// A set CODEX_HOME would point the runner at the real Codex folder.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["CODEX_HOME"] == nil))
struct ControlExtensionTests {
    let paths = AppPaths(home: FileManager.default.temporaryDirectory.appending(path: "burn-extension-\(UUID().uuidString)"))
    let spy = SpyExtension()

    init() throws {
        try FileManager.default.createDirectory(at: paths.support, withIntermediateDirectories: true)
        try corruptConfiguration()
    }

    func corruptConfiguration() throws {
        try Data("not json".utf8).write(to: paths.configuration)
    }

    func resetConfiguration() throws {
        try FileManager.default.removeItem(at: paths.configuration)
    }

    /// Builds the runner and waits for its authorization task to fail on the invalid config.
    func makeRunner() async throws -> ControlRunner {
        // `probesHost: false` keeps the real CLIs and this Mac's process list out of reach.
        let runner = ControlRunner(paths: paths, automaticResets: false, controlExtension: spy, probesHost: false)
        for _ in 0..<500 where runner.status == .starting {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(runner.status != .starting)
        return runner
    }

    @Test func readsSetupHooksBeforeStart() async throws {
        let runner = try await makeRunner()
        // No codex binary is found, so only the authenticator reads `credentialChanges`.
        #expect(spy.calls == ["credentialChanges", "codexSwitchHeld", "start"])
        #expect(spy.owner === runner)
        try resetConfiguration()
        await runner.setUsageOnly(false)
        #expect(spy.usageOnly?() == false)
        try FileManager.default.removeItem(at: paths.home)
    }

    @Test func disablingReportsSaved() async throws {
        let runner = try await makeRunner()
        try resetConfiguration()
        spy.clear()
        await runner.setUsageOnly(false)
        #expect(spy.changes == [.saved(false)])
        try FileManager.default.removeItem(at: paths.home)
    }

    @Test func enablingReportsWillEnableThenSaved() async throws {
        let runner = try await makeRunner()
        try resetConfiguration()
        await runner.setUsageOnly(false)
        spy.clear()
        await runner.setUsageOnly(true)
        #expect(spy.changes == [.willEnable, .saved(true)])
        try FileManager.default.removeItem(at: paths.home)
    }

    @Test func failedEnableReportsWillEnableThenFailed() async throws {
        let runner = try await makeRunner()
        try resetConfiguration()
        await runner.setUsageOnly(false)
        try corruptConfiguration()
        spy.clear()
        await runner.setUsageOnly(true)
        #expect(spy.changes == [.willEnable, .enableFailed])
        #expect(runner.usageOnly == false)
        try FileManager.default.removeItem(at: paths.home)
    }

    @Test func outsideChangeReportsSyncedOnlyWhenItDiffers() async throws {
        let runner = try await makeRunner()
        spy.clear()
        await runner.syncUsageOnly(true)
        await runner.syncUsageOnly(false)
        await runner.syncUsageOnly(false)
        #expect(spy.changes == [.synced(false)])
        #expect(runner.usageOnly == false)
        try FileManager.default.removeItem(at: paths.home)
    }

    /// Another copy holds the lock, so setup never completes: no start, and only `willEnable`.
    @Test func failedSetupSkipsStartAndSetupOnlyChanges() async throws {
        let held = try ApplicationLock.acquire(at: paths.applicationLock)
        let runner = try await makeRunner()
        #expect(runner.status == .failed)
        #expect(spy.calls.isEmpty)
        try resetConfiguration()
        await runner.setUsageOnly(false)
        #expect(spy.changes.isEmpty)
        try corruptConfiguration()
        await runner.setUsageOnly(true)
        #expect(spy.changes == [.willEnable])
        held.release()
        try FileManager.default.removeItem(at: paths.home)
    }
}
