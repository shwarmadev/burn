import Foundation
import Testing
import UsageWatchModels
@testable import UsageWatchCore

/// Contract with the engine: `CodexAccountService` polls a stub app-server and writes its real
/// cache file, which must equal the checked-in fixture that engine/burn/codex-cache-contract.test.ts
/// reads. Renaming a field or changing the envelope fails here until the fixture and engine follow.
@Suite("Codex cache contract")
struct CodexCacheContractTests {
    static let accountID = "00000000-0000-4000-8000-00000000c0de"
    /// App-server payload: a 5 hour primary and a weekly secondary, unix seconds.
    static let appServer = #"{"rateLimits":{"primary":{"usedPercent":42.5,"windowDurationMins":300,"resetsAt":1793307200},"secondary":{"usedPercent":17,"windowDurationMins":10080,"resetsAt":1793707200}},"rateLimitResetCredits":{"availableCount":1,"credits":[{"id":"credit-1","status":"available","expiresAt":1793807200}]}}"#

    private static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appending(path: "../../engine/burn/test/fixtures/native-codex-cache.json")
        .standardized

    @Test("the cache CodexAccountService writes matches the fixture the engine reads")
    func matchesFixture() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let baseHome = directory.appending(path: "codex", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: baseHome, withIntermediateDirectories: true)
        try Data(#"{"tokens":{"access_token":"fixture-token"}}"#.utf8).write(to: baseHome.appending(path: "auth.json"))
        let configPath = directory.appending(path: "config.json")
        try Data(
            #"{"codex":{"active_account_id":"\#(Self.accountID)","profiles":[{"account_id":"\#(Self.accountID)","email":"codex@example.com","plan":"pro"}]}}"#.utf8
        ).write(to: configPath)
        let cachePath = directory.appending(path: "native-codex-cache.json")
        let store = ConfigurationStore(path: configPath)
        let service = CodexAccountService(
            vault: CodexCredentialVault(secrets: MemorySecretStore(), keychainAccount: "tester"),
            api: FixtureCodexAPI(),
            configurationStore: store,
            baseHome: baseHome,
            cachePath: cachePath
        )

        let accounts = await service.accounts(
            configuration: try store.load(),
            now: Date(timeIntervalSinceReferenceDate: 814_990_000)
        )

        #expect(accounts.map(\.freshness) == [.fresh])
        // Compared as decoded objects, so key order and whitespace cannot flake.
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: cachePath)) as? NSDictionary
        let expected = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixture)) as? NSDictionary
        #expect(written != nil)
        #expect(written == expected)
    }

    @Test("fiveHour is set only for a 300 minute window; shortWindow keeps any sub-week window")
    func fiveHourNeedsThreeHundredMinutes() throws {
        let fifteen = try CodexUsageSnapshot.decode(Data(
            #"{"rateLimits":{"primary":{"usedPercent":60,"windowDurationMins":15,"resetsAt":1793307200},"secondary":{"usedPercent":17,"windowDurationMins":10080,"resetsAt":1793707200}}}"#.utf8
        ))
        #expect(fifteen.shortWindow?.utilization == 60)
        #expect(fifteen.fiveHour == nil)

        let both = try CodexUsageSnapshot.decode(Data(
            #"{"rateLimits":{"primary":{"usedPercent":60,"windowDurationMins":15,"resetsAt":1793307200},"secondary":{"usedPercent":30,"windowDurationMins":300,"resetsAt":1793307200}}}"#.utf8
        ))
        #expect(both.shortWindow?.utilization == 60)
        #expect(both.fiveHour?.utilization == 30)

        let unknown = try CodexUsageSnapshot.decode(Data(
            #"{"rateLimits":{"primary":{"usedPercent":60,"resetsAt":1793307200},"secondary":null}}"#.utf8
        ))
        #expect(unknown.shortWindow?.utilization == 60)
        #expect(unknown.fiveHour == nil)
    }

    @Test("a cache written before fiveHour existed still decodes")
    func decodesOlderCache() throws {
        let old = try JSONDecoder().decode(
            CodexUsageSnapshot.self,
            from: Data(#"{"shortWindow":{"utilization":10,"resetsAt":815000000},"weekly":null}"#.utf8)
        )
        #expect(old.shortWindow?.utilization == 10)
        #expect(old.fiveHour == nil)
    }
}

private struct FixtureCodexAPI: CodexAccountAPI {
    func read(home: URL) async throws -> CodexReadResult {
        CodexReadResult(
            identity: .init(accountID: CodexCacheContractTests.accountID, email: "codex@example.com", plan: "pro"),
            usage: try CodexUsageSnapshot.decode(Data(CodexCacheContractTests.appServer.utf8))
        )
    }

    func consumeResetCredit(home: URL) async throws -> CodexResetCreditOutcome {
        throw CodexAppServerError.requestFailed
    }
}

private actor MemorySecretStore: SecretStore {
    private var values: [SecretKey: Data] = [:]
    func read(_ key: SecretKey) -> Data? { values[key] }
    func write(_ value: Data, for key: SecretKey) { values[key] = value }
    func delete(_ key: SecretKey) { values[key] = nil }
}
