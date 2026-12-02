import Foundation
import Testing
import UsageWatchModels
@testable import UsageWatchCore

@Suite("Automatic reset scheduling")
struct AutomaticResetServiceTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func configuration() throws -> UsageWatchConfiguration {
        try UsageWatchConfiguration.decode(Data(#"{"usage_only":false,"claude_profiles":[{"account_uuid":"claude-1","email":"fixture@example.com","keychain_service":"fixture"}],"codex":{"profiles":[{"account_id":"codex-1","email":"fixture@example.com","plan":"pro"}]}}"#.utf8))
    }
    func report(at: Date, due: Double?, count: Int = 1, account: String = "codex-1") throws -> Data {
        let credits: [[String: Any]] = (0..<count).map { _ in [
            "account": account, "expires": (now.timeIntervalSince1970 + 86_400) * 1000,
            "atBurn": due.map { $0 as Any } ?? NSNull()
        ] }
        let value = try JSONSerialization.data(withJSONObject: ["kind": "codex", "ledger": ["credits": credits]])
        return try JSONSerialization.data(withJSONObject: ["reports": ["codex": [
            "computedAt": at.timeIntervalSince1970 * 1000, "report": String(decoding: value, as: UTF8.self)
        ]]])
    }
    private func fixture(executor: ResetFixtureExecutor) throws -> (URL, AutomaticResetService) {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"enabled":true,"ownerHost":"test-host"}"#.utf8).write(to: dir.appending(path: "automatic-reset-config.json"))
        let path = dir.appending(path: "report.json")
        try report(at: now, due: now.timeIntervalSince1970 * 1000).write(to: path)
        return (dir, AutomaticResetService(directory: dir, reportPath: path, executor: executor, host: "test-host"))
    }

    @Test("only current, due, enrolled recommendations qualify")
    func filtersRecommendations() throws {
        let config = try configuration()
        #expect(try AutomaticResetService.candidates(data: report(at: now, due: now.timeIntervalSince1970 * 1000), configuration: config, now: now).count == 1)
        #expect(try AutomaticResetService.candidates(data: report(at: now, due: nil), configuration: config, now: now).isEmpty)
        #expect(try AutomaticResetService.candidates(data: report(at: now, due: now.timeIntervalSince1970 * 1000 + 1), configuration: config, now: now).isEmpty)
        #expect(try AutomaticResetService.candidates(data: report(at: now.addingTimeInterval(-601), due: 0), configuration: config, now: now).isEmpty)
        #expect(try AutomaticResetService.candidates(data: report(at: now, due: 0, account: "unknown"), configuration: config, now: now).isEmpty)
    }

    @Test("completed reset survives restart and does not spend twice")
    func persistsCompletedReset() async throws {
        let executor = ResetFixtureExecutor()
        let (dir, service) = try fixture(executor: executor)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try configuration()
        #expect(await service.run(configuration: config, now: now))
        let restarted = AutomaticResetService(directory: dir, reportPath: dir.appending(path: "report.json"), executor: executor, host: "test-host")
        #expect(await restarted.run(configuration: config, now: now.addingTimeInterval(120)) == false)
        #expect(await executor.ids.count == 1)
    }

    @Test("ambiguous result retries the same request ID, never a second logical spend")
    func stableRetry() async throws {
        let executor = ResetFixtureExecutor(failFirst: true)
        let (dir, service) = try fixture(executor: executor)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try configuration()
        #expect(await service.run(configuration: config, now: now) == false)
        #expect(await service.run(configuration: config, now: now.addingTimeInterval(30)) == false)
        #expect(await service.run(configuration: config, now: now.addingTimeInterval(61)))
        let ids = await executor.ids
        #expect(ids.count == 2)
        #expect(ids[0] == ids[1])
    }

    @Test("not ready is reconsidered when the provider becomes ready")
    func retriesUnspentOpportunity() async throws {
        let executor = ResetFixtureExecutor(notReadyFirst: true)
        let (dir, service) = try fixture(executor: executor)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try configuration()
        #expect(await service.run(configuration: config, now: now) == false)
        #expect(await service.run(configuration: config, now: now.addingTimeInterval(61)))
        #expect(await executor.ids.count == 2)
    }

    @Test("non-owner machine never consumes credits")
    func singleOwner() async throws {
        let executor = ResetFixtureExecutor()
        let (dir, _) = try fixture(executor: executor)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = AutomaticResetService(directory: dir, reportPath: dir.appending(path: "report.json"), executor: executor, host: "other-host")
        #expect(await service.run(configuration: try configuration(), now: now) == false)
        #expect(await executor.ids.isEmpty)
    }

    @Test("a reset refused before sending opens no entry, and an open entry keeps retrying its request ID")
    func checksBeforeOpeningEntry() async throws {
        let executor = ResetFixtureExecutor(failFirst: true)
        let (dir, service) = try fixture(executor: executor)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try configuration()
        let journalPath = dir.appending(path: "automatic-reset-journal.json")

        await executor.setRefusal(CodexResetError.accessTokenExpiresSoon)
        #expect(await service.run(configuration: config, now: now) == false)
        #expect(await executor.ids.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: journalPath.path))

        await executor.setRefusal(nil)
        #expect(await service.run(configuration: config, now: now.addingTimeInterval(61)) == false)
        #expect(await executor.checks == 2)

        // The open entry is not checked again: it retries with the same request ID.
        await executor.setRefusal(CodexResetError.accessTokenExpiresSoon)
        #expect(await service.run(configuration: config, now: now.addingTimeInterval(122)))
        let ids = await executor.ids
        #expect(ids.count == 2)
        #expect(ids.first == ids.last)
        #expect(await executor.checks == 2)
    }

    @Test("a refused check opens no entry and records why; only a login problem says reauth")
    func refusalOutcomes() async throws {
        let cases: [(any Error, String)] = [
            (CodexResetError.codexUnavailable, "codex_unavailable"),
            (CodexResetError.accessTokenExpiresSoon, "waiting_for_token_renewal"),
            (CodexAccountServiceError.credentialUnavailable, "reauthentication_required"),
            (LockedKeychain(), "temporarily_unavailable"),
        ]
        for (error, outcome) in cases {
            let executor = ResetFixtureExecutor()
            await executor.setRefusal(error)
            let (dir, service) = try fixture(executor: executor)
            defer { try? FileManager.default.removeItem(at: dir) }
            #expect(await service.run(configuration: try configuration(), now: now) == false)
            #expect(await executor.ids.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "automatic-reset-journal.json").path))
            #expect(try Self.outcome(in: dir) == outcome, "\(error)")
        }
    }

    @Test("without a Codex binary an automatic reset is codex_unavailable, not reauthentication_required")
    func missingCodexIsNotReauth() async throws {
        let (dir, _) = try fixture(executor: ResetFixtureExecutor())
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = AutomaticResetService(directory: dir, reportPath: dir.appending(path: "report.json"),
            executor: ProviderResetExecutor(directory: dir, codex: NoCodexService()), host: "test-host")
        #expect(await service.run(configuration: try configuration(), now: now) == false)
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "automatic-reset-journal.json").path))
        #expect(try Self.outcome(in: dir) == "codex_unavailable")
    }

    private static func outcome(in dir: URL) throws -> String? {
        let status = try JSONSerialization.jsonObject(
            with: Data(contentsOf: dir.appending(path: "automatic-reset-status.json"))) as? [String: Any]
        return status?["outcome"] as? String
    }

    @Test("multiple credits at the same expiry remain distinguishable")
    func sameExpiryCredits() async throws {
        let executor = ResetFixtureExecutor()
        let (dir, service) = try fixture(executor: executor)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try configuration()
        try report(at: now, due: 0, count: 2).write(to: dir.appending(path: "report.json"))
        #expect(await service.run(configuration: config, now: now))
        try report(at: now, due: 0, count: 1).write(to: dir.appending(path: "report.json"))
        #expect(await service.run(configuration: config, now: now.addingTimeInterval(61)))
        let ids = await executor.ids
        #expect(ids.count == 2)
        #expect(ids[0] != ids[1])
    }
}

private actor ResetFixtureExecutor: AutomaticResetExecuting {
    var ids: [String] = []
    var checks = 0
    private var refusal: (any Error)?
    let failFirst: Bool
    let notReadyFirst: Bool
    init(failFirst: Bool = false, notReadyFirst: Bool = false) {
        self.failFirst = failFirst; self.notReadyFirst = notReadyFirst
    }
    func setRefusal(_ refusal: (any Error)?) { self.refusal = refusal }
    func check(_ candidate: ResetCandidate, configuration: UsageWatchConfiguration) throws {
        checks += 1
        if let refusal { throw refusal }
    }
    func execute(_ candidate: ResetCandidate, configuration: UsageWatchConfiguration,
                 requestID: String) async throws -> AutomaticResetResult {
        ids.append(requestID)
        if failFirst && ids.count == 1 { throw URLError(.timedOut) }
        if notReadyFirst && ids.count == 1 { return .notReady }
        return .reset
    }
}

/// Like Control's stand-in when the Codex binary is missing: only the required members, so
/// `checkAutomaticReset` is the protocol default.
private struct NoCodexService: CodexAccountServicing {
    func accounts(configuration: UsageWatchConfiguration, now: Date) async -> [CodexAccountUsage] { [] }
    func switchCodex(to target: CodexProfile, configuration: UsageWatchConfiguration) async throws {
        throw CodexAppServerError.requestFailed
    }
    func resetCredit(profile: CodexProfile, configuration: UsageWatchConfiguration) async throws -> CodexResetCreditOutcome {
        throw CodexAppServerError.requestFailed
    }
}

/// Stands in for a Keychain read that fails while the Keychain is locked.
private struct LockedKeychain: Error {}
