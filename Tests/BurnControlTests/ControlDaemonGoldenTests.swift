// Byte-for-byte pins on status.json and the ops answers as ControlDaemon builds them, from a
// real runner on a scratch home with a stub extension. They must pass unchanged while the
// daemon's ops reads move from ControlRunner forwarders to ControlExtension.
import Foundation
import Testing
import UsageWatchCore
import UsageWatchModels
@testable import BurnControl

// A set CODEX_HOME would point the runner at the real Codex folder.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["CODEX_HOME"] == nil))
struct ControlDaemonGoldenTests {
    let paths = AppPaths(home: FileManager.default.temporaryDirectory.appending(path: "burn-daemon-\(UUID().uuidString)"))
    let spy = SpyExtension()

    init() throws {
        try FileManager.default.createDirectory(at: paths.support, withIntermediateDirectories: true)
        // Invalid config makes the authorization check fail before any Keychain read.
        try Data("not json".utf8).write(to: paths.configuration)
    }

    func makeDaemon() async throws -> (ControlDaemon, ControlRunner) {
        // `probesHost: false` keeps the real CLIs and this Mac's process list out of reach.
        let runner = ControlRunner(paths: paths, automaticResets: false, controlExtension: spy, probesHost: false)
        for _ in 0..<500 where runner.status == .starting {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(runner.status != .starting)
        let folder = ControlFolder(directory: paths.home.appending(path: "control", directoryHint: .isDirectory), names: .public)
        return (ControlDaemon(paths: paths, folder: folder, runner: runner), runner)
    }

    func statusJSON(_ daemon: ControlDaemon) throws -> String {
        try #require(String(data: JSONEncoder.control.encode(daemon.currentStatus()), encoding: .utf8))
    }

    @Test func statusJSONFromDaemon() async throws {
        let (daemon, _) = try await makeDaemon()
        let json = try statusJSON(daemon)
        #expect(json == Self.goldenStatus)
        try FileManager.default.removeItem(at: paths.home)
    }

    @Test func statusJSONFromDaemonUsageOnlyOff() async throws {
        let (daemon, runner) = try await makeDaemon()
        try FileManager.default.removeItem(at: paths.configuration)
        await runner.setUsageOnly(false)
        let json = try statusJSON(daemon)
        #expect(json == Self.goldenStatusUsageOnlyOff)
        try FileManager.default.removeItem(at: paths.home)
    }

    @Test func recheckCodexSessionsAnswers() async throws {
        let (daemon, runner) = try await makeDaemon()
        let on = await daemon.handle(ControlRequest(id: "r1", action: .recheckCodexSessions))
        #expect(on == ControlResponse(id: "r1", ok: false, message: "Usage-only mode is on."))
        try FileManager.default.removeItem(at: paths.configuration)
        await runner.setUsageOnly(false)
        let off = await daemon.handle(ControlRequest(id: "r2", action: .recheckCodexSessions))
        #expect(off == ControlResponse(id: "r2", ok: true, message: "Rechecking Codex sessions."))
        try FileManager.default.removeItem(at: paths.home)
    }

    /// The public burn-control (NoControlExtension) has nothing to recheck, so it says so,
    /// whatever usage-only is.
    @Test func recheckCodexSessionsWithoutOps() async throws {
        spy.canRecheckCodexSessions = false
        let (daemon, runner) = try await makeDaemon()
        let on = await daemon.handle(ControlRequest(id: "r1", action: .recheckCodexSessions))
        #expect(on == ControlResponse(id: "r1", ok: false, message: "Codex session checks are not available here."))
        try FileManager.default.removeItem(at: paths.configuration)
        await runner.setUsageOnly(false)
        let off = await daemon.handle(ControlRequest(id: "r2", action: .recheckCodexSessions))
        #expect(off == ControlResponse(id: "r2", ok: false, message: "Codex session checks are not available here."))
        #expect(spy.handled.isEmpty)
        #expect(!NoControlExtension().canRecheckCodexSessions)
        try FileManager.default.removeItem(at: paths.home)
    }

    @Test func updateHostAnswersWithoutOps() async throws {
        let (daemon, runner) = try await makeDaemon()
        let on = await daemon.handle(ControlRequest(id: "u1", action: .updateHost))
        #expect(on == ControlResponse(id: "u1", ok: false, message: "Host updates are not available here."))
        try FileManager.default.removeItem(at: paths.configuration)
        await runner.setUsageOnly(false)
        let off = await daemon.handle(ControlRequest(id: "u2", action: .updateHost))
        #expect(off == ControlResponse(id: "u2", ok: false, message: "Host updates are not available here."))
        try FileManager.default.removeItem(at: paths.home)
    }

    /// Setup fails on the invalid config, so no accounts; the stub extension has no ops.
    @Test func statusJSONCarriesExtensionStatus() async throws {
        let (daemon, _) = try await makeDaemon()
        spy.status = ControlExtensionStatus(restartStatus: "Updating the host and restarting it.", codexSessions: "2 sessions need attention.", isBusy: true)
        let json = try statusJSON(daemon)
        #expect(json == Self.goldenStatus
            .replacingOccurrences(of: "\"busy\" : false", with: "\"busy\" : true")
            .replacingOccurrences(of: "  \"isSwitching\"", with: "  \"codexSessions\" : \"2 sessions need attention.\",\n  \"isSwitching\"")
            .replacingOccurrences(of: "  \"state\"", with: "  \"restartStatus\" : \"Updating the host and restarting it.\",\n  \"state\""))
        try FileManager.default.removeItem(at: paths.home)
    }

    @Test func updateHostAnswersFromExtension() async throws {
        let (daemon, _) = try await makeDaemon()
        spy.answer = (true, "Updating the host and restarting it.")
        let response = await daemon.handle(ControlRequest(id: "u1", action: .updateHost))
        #expect(response == ControlResponse(id: "u1", ok: true, message: "Updating the host and restarting it."))
        #expect(spy.handled == [.updateHost])
        try FileManager.default.removeItem(at: paths.home)
    }

    /// The recheck runs in a runner task, which holds the runner (and so its application
    /// lock) until the recheck ends, even after the daemon lets go.
    @Test func recheckTaskHoldsTheRunner() async throws {
        var made: (ControlDaemon, ControlRunner)? = try await makeDaemon()
        weak let runner = made?.1
        try FileManager.default.removeItem(at: paths.configuration)
        await made?.1.setUsageOnly(false)
        spy.holdsHandle = true
        let response = await made?.0.handle(ControlRequest(id: "r1", action: .recheckCodexSessions))
        #expect(response == ControlResponse(id: "r1", ok: true, message: "Rechecking Codex sessions."))
        for _ in 0..<500 where spy.gate == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let gate = try #require(spy.gate)
        #expect(spy.handled == [.recheckCodexSessions])
        made = nil
        #expect(runner != nil)
        gate.resume()
        for _ in 0..<500 where runner != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(runner == nil)
        try FileManager.default.removeItem(at: paths.home)
    }

    /// No poll has landed (setup failed on the invalid config), so there is nothing to judge:
    /// no notice and no state file, rather than treating "no accounts" as "all forgotten".
    @Test func signInCheckWaitsForFirstPoll() async throws {
        let runner = ControlRunner(paths: paths, automaticResets: false, controlExtension: spy, probesHost: false)
        let folder = ControlFolder(directory: paths.home.appending(path: "control", directoryHint: .isDirectory), names: .public)
        try FileManager.default.createDirectory(at: folder.directory, withIntermediateDirectories: true)
        var notices: [SignInNotice] = []
        let daemon = ControlDaemon(paths: paths, folder: folder, runner: runner) { notices.append($0) }
        #expect(runner.snapshot == nil)
        daemon.checkSignIns()
        #expect(notices.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder.signInAlerts.path))
        try FileManager.default.removeItem(at: paths.home)
    }

    @Test func recheckSkipsTheExtensionInUsageOnly() async throws {
        let (daemon, _) = try await makeDaemon()
        _ = await daemon.handle(ControlRequest(id: "r1", action: .recheckCodexSessions))
        try await Task.sleep(for: .milliseconds(50))
        #expect(spy.handled.isEmpty)
        try FileManager.default.removeItem(at: paths.home)
    }

    static let goldenStatus = """
        {
          "authorization" : "checking",
          "busy" : false,
          "claudeAccounts" : [

          ],
          "claudeBlockedUntil" : {

          },
          "claudeHook" : "unknown",
          "codexAccounts" : [

          ],
          "isSwitching" : false,
          "message" : "Usage Watch configuration is invalid.",
          "state" : "failed",
          "usageOnly" : true
        }
        """
    static let goldenStatusUsageOnlyOff = """
        {
          "authorization" : "checking",
          "busy" : false,
          "claudeAccounts" : [

          ],
          "claudeBlockedUntil" : {

          },
          "claudeHook" : "unknown",
          "codexAccounts" : [

          ],
          "isSwitching" : false,
          "state" : "failed",
          "usageOnly" : false
        }
        """
}
