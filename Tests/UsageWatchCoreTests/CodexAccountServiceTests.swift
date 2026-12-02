import Foundation
import Testing
import UsageWatchModels
@testable import UsageWatchCore

@Suite("Codex account service")
struct CodexAccountServiceTests {
    @Test("polls inactive credentials in isolation and leaves the live credential unchanged")
    func pollsWithoutMutatingLiveHome() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let secrets = CodexServiceSecretStore()
        let vault = CodexCredentialVault(secrets: secrets, keychainAccount: "tester")
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        await secrets.resetOperations()
        let service = CodexAccountService(
            vault: vault,
            api: StubCodexAPI(),
            configurationStore: ConfigurationStore(path: fixture.configPath),
            baseHome: fixture.baseHome,
            cachePath: fixture.cachePath
        )

        let accounts = await service.accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.map(\.freshness) == [.fresh, .fresh])
        #expect(accounts[0].isActive)
        #expect(accounts[1].weekly?.utilization == 25)
        #expect(accounts[0].resetCreditExpiries == StubCodexAPI.activeExpiries)
        #expect(accounts[1].resetCreditExpiries == nil)
        #expect(accounts.allSatisfy { $0.issue == nil })
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == fixture.activeCredential)
        #expect(await secrets.interactiveOperations.isEmpty)
        #expect(await secrets.nonInteractiveOperations.filter { $0 == "read" }.count == 1)
        #expect(await secrets.nonInteractiveOperations.filter { $0 == "write" }.count == 2)
    }

    @Test(
        "reports safe per-account failures",
        arguments: [
            (CodexAppServerError.timedOut, CodexUsageIssue.timedOut),
            (.signedOut, .signedOut),
            (.unsupportedAccount, .unsupportedAccount),
        ]
    )
    func reportsSafeRefreshFailures(error: CodexAppServerError, issue: CodexUsageIssue) async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let secrets = CodexServiceSecretStore()
        let vault = CodexCredentialVault(secrets: secrets, keychainAccount: "tester")
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let service = CodexAccountService(
            vault: vault,
            api: FailingCodexAPI(error: error),
            configurationStore: ConfigurationStore(path: fixture.configPath),
            baseHome: fixture.baseHome,
            cachePath: fixture.cachePath
        )

        let accounts = await service.accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.map(\.freshness) == [.unavailable, .unavailable])
        #expect(accounts.map(\.issue) == [issue, issue])
    }

    @Test("keeps credit expiries in the usage cache for stale reads")
    func cachesResetCreditExpiries() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = CodexCredentialVault(secrets: CodexServiceSecretStore(), keychainAccount: "tester")
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let store = ConfigurationStore(path: fixture.configPath)
        let fresh = CodexAccountService(
            vault: vault, api: StubCodexAPI(), configurationStore: store,
            baseHome: fixture.baseHome, cachePath: fixture.cachePath
        )
        _ = await fresh.accounts(configuration: fixture.configuration, now: fixture.now)
        let stale = CodexAccountService(
            vault: vault, api: FailingCodexAPI(), configurationStore: store,
            baseHome: fixture.baseHome, cachePath: fixture.cachePath
        )

        let accounts = await stale.accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.map(\.freshness) == [.stale, .stale])
        #expect(accounts[0].resetCreditExpiries == StubCodexAPI.activeExpiries)
        #expect(accounts[1].resetCreditExpiries == nil)
    }

    @Test("switches the shared credential and records the active account")
    func switchesCredential() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let secrets = CodexServiceSecretStore()
        let vault = CodexCredentialVault(secrets: secrets, keychainAccount: "tester")
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        await secrets.resetOperations()
        let credentialChanges = RecordingCredentialChanges()
        let service = CodexAccountService(
            vault: vault,
            api: StubCodexAPI(),
            configurationStore: ConfigurationStore(path: fixture.configPath),
            baseHome: fixture.baseHome,
            cachePath: fixture.cachePath,
            credentialChanges: credentialChanges
        )

        try await service.switchCodex(
            to: fixture.configuration.codexProfiles[1],
            configuration: fixture.configuration
        )

        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == fixture.targetCredential)
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "target")
        #expect(try await vault.loadWithoutInteraction(accountID: "active") == fixture.activeCredential)
        #expect(await credentialChanges.operations == ["prepare", "commit"])
        #expect(await secrets.interactiveOperations.isEmpty)
    }

    @Test("rolls back the credential and cancels session refresh when validation fails")
    func cancelsRefreshAfterRollback() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let secrets = CodexServiceSecretStore()
        let vault = CodexCredentialVault(secrets: secrets, keychainAccount: "tester")
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let credentialChanges = RecordingCredentialChanges()
        let service = CodexAccountService(
            vault: vault,
            api: WrongIdentityCodexAPI(),
            configurationStore: ConfigurationStore(path: fixture.configPath),
            baseHome: fixture.baseHome,
            cachePath: fixture.cachePath,
            credentialChanges: credentialChanges
        )

        await #expect(throws: CodexAccountServiceError.identityMismatch) {
            try await service.switchCodex(
                to: fixture.configuration.codexProfiles[1],
                configuration: fixture.configuration
            )
        }

        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == fixture.activeCredential)
        #expect(await credentialChanges.operations == ["prepare", "cancel"])
    }

    @Test("aborts before mutation when the live credential cannot be read")
    func preservesUnreadableCredentialPath() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let authPath = fixture.baseHome.appending(path: "auth.json")
        try FileManager.default.removeItem(at: authPath)
        try FileManager.default.createDirectory(at: authPath, withIntermediateDirectories: false)
        let vault = CodexCredentialVault(
            secrets: CodexServiceSecretStore(),
            keychainAccount: "tester"
        )
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let credentialChanges = RecordingCredentialChanges()
        let service = CodexAccountService(
            vault: vault,
            api: StubCodexAPI(),
            configurationStore: ConfigurationStore(path: fixture.configPath),
            baseHome: fixture.baseHome,
            cachePath: fixture.cachePath,
            credentialChanges: credentialChanges
        )

        var didThrow = false
        do {
            try await service.switchCodex(
                to: fixture.configuration.codexProfiles[1],
                configuration: fixture.configuration
            )
        } catch {
            didThrow = true
        }

        #expect(didThrow)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: authPath.path, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
        #expect(await credentialChanges.operations.isEmpty)
    }

    @Test("resets the active account from an access-token-only copy of the live login")
    func resetsActiveAccount() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let live = resetLogin(account: "active", expiresIn: 86_400, from: fixture.now)
        try live.write(to: fixture.baseHome.appending(path: "auth.json"))
        let secrets = CodexServiceSecretStore()
        let vault = CodexCredentialVault(secrets: secrets, keychainAccount: "tester")
        let api = RecordingCodexAPI(outcome: .reset)
        let service = CodexAccountService(
            vault: vault,
            api: api,
            configurationStore: ConfigurationStore(path: fixture.configPath),
            baseHome: fixture.baseHome,
            cachePath: fixture.cachePath,
            now: { [now = fixture.now] in now }
        )

        let outcome = try await service.resetCredit(
            profile: fixture.configuration.codexProfiles[0],
            configuration: fixture.configuration
        )

        #expect(outcome == .reset)
        let homes = await api.consumeHomes
        #expect(homes.count == 1)
        #expect(homes.first != fixture.baseHome)
        #expect(!FileManager.default.fileExists(atPath: homes[0].path))
        #expect(try await api.credentialsSeen.map(Self.tokens) == [Self.tokens(Self.resetOnly(live))])
        // The live login is byte-identical and nothing was saved to the vault.
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == live)
        #expect(await secrets.nonInteractiveOperations.filter { $0 == "write" }.isEmpty)
        #expect(await secrets.interactiveOperations.isEmpty)
    }

    @Test("resets a standby account from an access-token-only copy of its vaulted login")
    func resetsStandbyAccount() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let stored = resetLogin(account: "target", expiresIn: 86_400, from: fixture.now)
        let secrets = CodexServiceSecretStore()
        let vault = CodexCredentialVault(secrets: secrets, keychainAccount: "tester")
        try await vault.save(accountID: "target", credential: stored)
        await secrets.resetOperations()
        let api = RecordingCodexAPI(outcome: .nothingToReset)
        let service = CodexAccountService(
            vault: vault,
            api: api,
            configurationStore: ConfigurationStore(path: fixture.configPath),
            baseHome: fixture.baseHome,
            cachePath: fixture.cachePath,
            now: { [now = fixture.now] in now }
        )

        let outcome = try await service.resetCredit(
            profile: fixture.configuration.codexProfiles[1],
            configuration: fixture.configuration
        )

        #expect(outcome == .nothingToReset)
        let homes = await api.consumeHomes
        #expect(homes.count == 1)
        #expect(homes.first != fixture.baseHome)
        #expect(try await api.credentialsSeen.map(Self.tokens) == [Self.tokens(Self.resetOnly(stored))])
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == fixture.activeCredential)
        #expect(!FileManager.default.fileExists(atPath: homes[0].path))
        // The copy the API rewrote is never saved back over the vaulted login.
        #expect(try await vault.loadWithoutInteraction(accountID: "target") == stored)
        #expect(await secrets.nonInteractiveOperations.filter { $0 == "write" }.isEmpty)
        #expect(await secrets.interactiveOperations.isEmpty)
    }

    @Test(
        "refuses every reset whose access token expires too soon or is unreadable, before sending anything",
        arguments: [-1.0, 30.0, 90.0, 599.0, 600.0, nil] as [TimeInterval?], [0, 1, 2]
    )
    /// `expiresIn`: already expired, inside Codex's own 5 minute refresh window (30, 90),
    /// inside the 10 minute margin (599, 600), or no `exp` claim. `path`: 0 manual reset of
    /// the active account, 1 manual reset of a standby account, 2 automatic reset.
    func refusesExpiredAccessToken(expiresIn: TimeInterval?, path: Int) async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let account = path == 1 ? "target" : "active"
        let login = resetLogin(account: account, expiresIn: expiresIn, from: fixture.now)
        try login.write(to: fixture.baseHome.appending(path: "auth.json"))
        let vault = CodexCredentialVault(secrets: CodexServiceSecretStore(), keychainAccount: "tester")
        try await vault.save(accountID: account, credential: login)
        let manual = RecordingCodexAPI(outcome: .reset)
        let automatic = AutomaticIdentityAPI()
        let service = CodexAccountService(
            vault: vault,
            api: path == 2 ? automatic as any CodexAccountAPI : manual,
            configurationStore: ConfigurationStore(path: fixture.configPath),
            baseHome: fixture.baseHome,
            cachePath: fixture.cachePath,
            now: { [now = fixture.now] in now }
        )
        let profile = fixture.configuration.codexProfiles[path == 1 ? 1 : 0]

        await #expect(throws: CodexResetError.accessTokenExpiresSoon, "expiresIn \(String(describing: expiresIn)), path \(path)") {
            if path == 2 {
                try await notSentReason {
                    _ = try await service.resetCredit(profile: profile, configuration: fixture.configuration,
                        requestID: "stable", expectedExpiry: Date(timeIntervalSince1970: 1_800_100_000))
                }
            } else {
                _ = try await service.resetCredit(profile: profile, configuration: fixture.configuration)
            }
        }
        #expect(await manual.consumeHomes.isEmpty)
        #expect(await automatic.calls == 0)
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == login)
        #expect(try await vault.loadWithoutInteraction(accountID: account) == login)
    }

    @Test(
        "resets need more than 10 minutes left on the access token",
        arguments: [(599.0, false), (600.0, false), (601.0, true), (3_600.0, true)]
    )
    func resetMarginBoundary(expiresIn: TimeInterval, allowed: Bool) throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let login = resetLogin(account: "active", expiresIn: expiresIn, from: now)
        if allowed {
            _ = try CodexAccountService.resetOnlyCredential(login, now: now)
        } else {
            #expect(throws: CodexResetError.accessTokenExpiresSoon) {
                try CodexAccountService.resetOnlyCredential(login, now: now)
            }
        }
    }

    @Test(
        "every reset path sends with 601 seconds left on the access token",
        arguments: [0, 1, 2]
    )
    func resetsJustOutsideMargin(path: Int) async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let account = path == 1 ? "target" : "active"
        let login = resetLogin(account: account, expiresIn: 601, from: fixture.now)
        try login.write(to: fixture.baseHome.appending(path: "auth.json"))
        let vault = CodexCredentialVault(secrets: CodexServiceSecretStore(), keychainAccount: "tester")
        try await vault.save(accountID: account, credential: login)
        let manual = RecordingCodexAPI(outcome: .reset)
        let automatic = AutomaticIdentityAPI()
        let service = CodexAccountService(
            vault: vault,
            api: path == 2 ? automatic as any CodexAccountAPI : manual,
            configurationStore: ConfigurationStore(path: fixture.configPath),
            baseHome: fixture.baseHome,
            cachePath: fixture.cachePath,
            now: { [now = fixture.now] in now }
        )
        let profile = fixture.configuration.codexProfiles[path == 1 ? 1 : 0]

        let outcome: CodexResetCreditOutcome
        if path == 2 {
            outcome = try await service.resetCredit(profile: profile, configuration: fixture.configuration,
                requestID: "stable", expectedExpiry: Date(timeIntervalSince1970: 1_800_100_000))
        } else {
            outcome = try await service.resetCredit(profile: profile, configuration: fixture.configuration)
        }
        #expect(outcome == .reset)
        #expect(await manual.consumeHomes.count + automatic.calls == 1)
    }

    @Test(
        "a login inside the automatic check margin opens no reset entry, and the reset runs once it is renewed",
        arguments: [30.0, 601.0, 720.0, 1_200.0]
    )
    /// 30s is refused by every margin; 601s passes the send margin but not the check (the
    /// round 2 race); 720s is 12 minutes; 1_200s is the check margin itself.
    func automaticResetWaitsForRenewal(expiresIn: TimeInterval) async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let configuration = try UsageWatchConfiguration.decode(Data(
            #"{"usage_only":false,"codex":{"active_account_id":"active","profiles":[{"account_id":"active","email":"active@example.com","plan":"pro"}]}}"#.utf8
        ))
        let vault = CodexCredentialVault(secrets: CodexServiceSecretStore(), keychainAccount: "tester")
        try await vault.save(accountID: "active", credential: resetLogin(account: "active", expiresIn: expiresIn, from: fixture.now))
        let api = AutomaticIdentityAPI()
        let service = CodexAccountService(vault: vault, api: api,
            configurationStore: ConfigurationStore(path: fixture.configPath), baseHome: fixture.baseHome,
            cachePath: fixture.cachePath, now: { [now = fixture.now] in now })
        let directory = fixture.directory.appending(path: "resets", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"enabled":true,"ownerHost":"test-host"}"#.utf8)
            .write(to: directory.appending(path: "automatic-reset-config.json"))
        let reportPath = directory.appending(path: "report.json")
        let journalPath = directory.appending(path: "automatic-reset-journal.json")
        let resets = AutomaticResetService(directory: directory, reportPath: reportPath,
            executor: ProviderResetExecutor(directory: directory, codex: service), host: "test-host")
        let creditExpiry = fixture.now.addingTimeInterval(2 * 86_400)

        try Self.dueReport(account: "active", expires: creditExpiry, computedAt: fixture.now).write(to: reportPath)
        #expect(await resets.run(configuration: configuration, now: fixture.now) == false)
        #expect(await api.calls == 0)
        let journal = try? JSONSerialization.jsonObject(with: Data(contentsOf: journalPath)) as? [String: Any]
        #expect(journal?.isEmpty ?? true, "no journal entry for a reset that was never sent")
        let status = try JSONSerialization.jsonObject(
            with: Data(contentsOf: directory.appending(path: "automatic-reset-status.json"))) as? [String: Any]
        #expect(status?["outcome"] as? String == "waiting_for_token_renewal")

        // The poll renews the login, well after the 10 minute window an entry would have had.
        try await vault.save(accountID: "active", credential: resetLogin(account: "active", expiresIn: 86_400, from: fixture.now))
        let later = fixture.now.addingTimeInterval(3_600)
        try Self.dueReport(account: "active", expires: creditExpiry, computedAt: later).write(to: reportPath)
        #expect(await resets.run(configuration: configuration, now: later))
        #expect(await api.calls == 1)
        #expect(await api.refreshToken == "")
    }

    @Test(
        "the automatic check needs more than the send margin plus the retry window",
        arguments: [(1_260.0, false), (1_261.0, true)]
    )
    func automaticCheckBoundary(expiresIn: TimeInterval, allowed: Bool) async throws {
        #expect(CodexAccountService.automaticCheckMargin == CodexAccountService.resetTokenMargin + AutomaticResetService.retryWindow + 60)
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = CodexCredentialVault(secrets: CodexServiceSecretStore(), keychainAccount: "tester")
        try await vault.save(accountID: "active", credential: resetLogin(account: "active", expiresIn: expiresIn, from: fixture.now))
        let service = CodexAccountService(vault: vault, api: AutomaticIdentityAPI(),
            configurationStore: ConfigurationStore(path: fixture.configPath), baseHome: fixture.baseHome,
            cachePath: fixture.cachePath, now: { [now = fixture.now] in now })
        let profile = fixture.configuration.codexProfiles[0]
        if allowed {
            try await service.checkAutomaticReset(profile: profile)
        } else {
            await #expect(throws: CodexResetError.accessTokenExpiresSoon) {
                try await service.checkAutomaticReset(profile: profile)
            }
        }
    }

    @Test("a login that expires between the check and the send closes its entry as not sent")
    func refusalAfterCheckClosesEntry() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        // Every read moves the clock 15 minutes, as if the work before each send were slow.
        let clock = TestClock(fixture.now, step: 900)
        let vault = CodexCredentialVault(secrets: CodexServiceSecretStore(), keychainAccount: "tester")
        try await vault.save(accountID: "active", credential: resetLogin(account: "active", expiresIn: 1_400, from: fixture.now))
        let api = AutomaticIdentityAPI()
        let service = CodexAccountService(vault: vault, api: api,
            configurationStore: ConfigurationStore(path: fixture.configPath), baseHome: fixture.baseHome,
            cachePath: fixture.cachePath, now: { clock.read() })
        let (resets, directory) = try Self.automaticResets(fixture, service: service)

        // The check passes (1,400s left), then the send is refused (500s left).
        let first = try await Self.tick(resets, directory: directory, at: fixture.now)
        #expect(first.outcome == "waiting_for_token_renewal")
        #expect(first.journal.isEmpty)
        let second = try await Self.tick(resets, directory: directory, at: fixture.now.addingTimeInterval(700))
        #expect(second.outcome == "waiting_for_token_renewal")
        #expect(second.journal.isEmpty)
        #expect(await api.calls == 0)

        try await vault.save(accountID: "active", credential: resetLogin(account: "active", expiresIn: 86_400, from: fixture.now))
        let renewed = try await Self.tick(resets, directory: directory, at: fixture.now.addingTimeInterval(3_600))
        #expect(renewed.changed)
        #expect(renewed.outcome == "reset")
        #expect(await api.calls == 1)
    }

    @Test("a retry at the end of the window still sends when the work before it drifts the clock")
    func retryAtWindowEndStillSends() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let clock = TestClock(fixture.now)
        let vault = CodexCredentialVault(secrets: CodexServiceSecretStore(), keychainAccount: "tester")
        try await vault.save(accountID: "active", credential: resetLogin(
            account: "active", expiresIn: CodexAccountService.automaticCheckMargin + 1, from: fixture.now))
        let api = FlakyAutomaticAPI()
        let service = CodexAccountService(vault: vault, api: api,
            configurationStore: ConfigurationStore(path: fixture.configPath), baseHome: fixture.baseHome,
            cachePath: fixture.cachePath, now: { clock.read() })
        let (resets, directory) = try Self.automaticResets(fixture, service: service)

        let first = try await Self.tick(resets, directory: directory, at: fixture.now)
        #expect(first.outcome == "retry_pending", "the first send may have landed")
        // The last retry in the window, with 5 seconds of work before its send.
        let last = fixture.now.addingTimeInterval(599)
        clock.set(last.addingTimeInterval(5))
        let retry = try await Self.tick(resets, directory: directory, at: last)
        #expect(retry.changed)
        #expect(retry.outcome == "reset")
        let ids = await api.requestIDs
        #expect(ids.count == 2)
        #expect(ids.first == ids.last, "the retry reuses the request ID")
    }

    /// A real `AutomaticResetService` over `service`, enabled for this host.
    private static func automaticResets(_ fixture: CodexServiceFixture, service: CodexAccountService) throws
        -> (AutomaticResetService, URL) {
        let directory = fixture.directory.appending(path: "resets", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"enabled":true,"ownerHost":"test-host"}"#.utf8)
            .write(to: directory.appending(path: "automatic-reset-config.json"))
        let resets = AutomaticResetService(directory: directory, reportPath: directory.appending(path: "report.json"),
            executor: ProviderResetExecutor(directory: directory, codex: service), host: "test-host")
        return (resets, directory)
    }

    /// One automatic tick at `time` with a current recommendation to reset the active account.
    private static func tick(_ resets: AutomaticResetService, directory: URL, at time: Date) async throws
        -> (changed: Bool, outcome: String?, journal: [String: Any]) {
        let configuration = try UsageWatchConfiguration.decode(Data(
            #"{"usage_only":false,"codex":{"active_account_id":"active","profiles":[{"account_id":"active","email":"active@example.com","plan":"pro"}]}}"#.utf8
        ))
        try dueReport(account: "active", expires: Date(timeIntervalSince1970: 1_800_000_000 + 2 * 86_400), computedAt: time)
            .write(to: directory.appending(path: "report.json"))
        let changed = await resets.run(configuration: configuration, now: time)
        let status = try JSONSerialization.jsonObject(
            with: Data(contentsOf: directory.appending(path: "automatic-reset-status.json"))) as? [String: Any]
        let journal = (try? Data(contentsOf: directory.appending(path: "automatic-reset-journal.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        return (changed, status?["outcome"] as? String, journal)
    }

    /// A current-burn report recommending that `account`'s credit be spent now.
    private static func dueReport(account: String, expires: Date, computedAt: Date) throws -> Data {
        let report = try JSONSerialization.data(withJSONObject: ["kind": "codex", "ledger": ["credits": [[
            "account": account, "expires": expires.timeIntervalSince1970 * 1000,
            "atBurn": computedAt.timeIntervalSince1970 * 1000,
        ]]]])
        return try JSONSerialization.data(withJSONObject: ["reports": ["codex": [
            "computedAt": computedAt.timeIntervalSince1970 * 1000,
            "report": String(decoding: report, as: UTF8.self),
        ]]])
    }

    @Test("the reset copy blanks only the refresh token")
    func resetCopyKeepsEverythingElse() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let login = resetLogin(account: "active", expiresIn: 3_600, from: now)

        let copy = try CodexAccountService.resetOnlyCredential(login, now: now)

        var expected = try #require(JSONSerialization.jsonObject(with: login) as? [String: Any])
        var tokens = try #require(expected["tokens"] as? [String: Any])
        tokens["refresh_token"] = ""
        expected["tokens"] = tokens
        let actual = try #require(JSONSerialization.jsonObject(with: copy) as? [String: Any])
        #expect(NSDictionary(dictionary: actual).isEqual(to: expected))
    }

    @Test("refuses to reset a standby account without a vaulted credential")
    func rejectsResetWithoutCredential() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = CodexCredentialVault(secrets: CodexServiceSecretStore(), keychainAccount: "tester")
        let api = RecordingCodexAPI(outcome: .reset)
        let service = CodexAccountService(
            vault: vault,
            api: api,
            configurationStore: ConfigurationStore(path: fixture.configPath),
            baseHome: fixture.baseHome,
            cachePath: fixture.cachePath
        )

        await #expect(throws: CodexAccountServiceError.credentialUnavailable) {
            try await service.resetCredit(
                profile: fixture.configuration.codexProfiles[1],
                configuration: fixture.configuration
            )
        }
        #expect(await api.consumeHomes.isEmpty)
    }

    @Test("automatic reset isolates and verifies the target even when the live account changed")
    func automaticResetIdentity() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = CodexCredentialVault(secrets: CodexServiceSecretStore(), keychainAccount: "tester")
        let credential = resetLogin(account: "active", expiresIn: 86_400, from: fixture.now)
        try await vault.save(accountID: "active", credential: credential)
        let api = AutomaticIdentityAPI()
        let service = CodexAccountService(vault: vault, api: api,
            configurationStore: ConfigurationStore(path: fixture.configPath), baseHome: fixture.baseHome,
            cachePath: fixture.cachePath, now: { [now = fixture.now] in now })
        let result = try await service.resetCredit(profile: fixture.configuration.codexProfiles[0],
            configuration: fixture.configuration, requestID: "stable",
            expectedExpiry: Date(timeIntervalSince1970: 1_800_100_000))
        #expect(result == .reset)
        #expect(await api.accountID == "active")
        #expect(await api.home != fixture.baseHome)
        #expect(await api.refreshToken == "")
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == fixture.activeCredential)
        #expect(try await vault.loadWithoutInteraction(accountID: "active") == credential)
        try await vault.save(accountID: "target", credential: credential)
        await #expect(throws: CodexAppServerError.unsupportedAccount) {
            try await notSentReason {
                _ = try await service.resetCredit(profile: fixture.configuration.codexProfiles[1],
                    configuration: fixture.configuration, requestID: "other",
                    expectedExpiry: Date(timeIntervalSince1970: 1_800_100_000))
            }
        }
        #expect(await api.calls == 1)
    }

    /// The `tokens` object of a login, for comparing logins regardless of key order.
    private static func tokens(_ login: Data) throws -> NSDictionary {
        let document = try JSONSerialization.jsonObject(with: login) as? [String: Any]
        return NSDictionary(dictionary: document?["tokens"] as? [String: Any] ?? [:])
    }

    private static func resetOnly(_ login: Data) throws -> Data {
        var document = try JSONSerialization.jsonObject(with: login) as? [String: Any] ?? [:]
        var tokens = document["tokens"] as? [String: Any] ?? [:]
        tokens["refresh_token"] = ""
        document["tokens"] = tokens
        return try JSONSerialization.data(withJSONObject: document)
    }
}

/// A fake Codex login for `account` whose access token expires `expiresIn` seconds after `now`.
/// A nil `expiresIn` leaves out the `exp` claim.
private func resetLogin(account: String, expiresIn: TimeInterval?, from now: Date) -> Data {
    let expiry = expiresIn.map { #","exp":\#(Int(now.timeIntervalSince1970 + $0))"# } ?? ""
    let claims = Data(
        #"{"chatgpt_account_id":"\#(account)"\#(expiry)}"#.utf8
    ).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    return Data(#"""
    {"OPENAI_API_KEY":null,"last_refresh":"2027-01-15T00:00:00Z","tokens":{"id_token":"e30.\#(claims).sig","access_token":"e30.\#(claims).sig","refresh_token":"real-refresh-\#(account)","account_id":"\#(account)"}}
    """#.utf8)
}

private final class CodexServiceFixture {
    let directory: URL
    let baseHome: URL
    let configPath: URL
    let cachePath: URL
    let activeCredential = Data(#"{"tokens":{"access_token":"active-token"}}"#.utf8)
    let targetCredential = Data(#"{"tokens":{"access_token":"target-token"}}"#.utf8)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let configuration: UsageWatchConfiguration

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        baseHome = directory.appending(path: "codex", directoryHint: .isDirectory)
        configPath = directory.appending(path: "config.json")
        cachePath = directory.appending(path: "codex-cache.json")
        try FileManager.default.createDirectory(at: baseHome, withIntermediateDirectories: true)
        try activeCredential.write(to: baseHome.appending(path: "auth.json"))
        try Data(
            #"{"codex":{"active_account_id":"active","profiles":[{"account_id":"active","email":"active@example.com","plan":"pro"},{"account_id":"target","email":"target@example.com","plan":"pro"}]}}"#.utf8
        ).write(to: configPath)
        configuration = try ConfigurationStore(path: configPath).load()
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

private actor CodexServiceSecretStore: SecretStore {
    private var values: [SecretKey: Data] = [:]
    private(set) var interactiveOperations: [String] = []
    private(set) var nonInteractiveOperations: [String] = []

    func resetOperations() {
        interactiveOperations = []
        nonInteractiveOperations = []
    }

    func read(_ key: SecretKey) -> Data? {
        interactiveOperations.append("read")
        return values[key]
    }

    func write(_ value: Data, for key: SecretKey) {
        interactiveOperations.append("write")
        values[key] = value
    }

    func delete(_ key: SecretKey) {
        interactiveOperations.append("delete")
        values[key] = nil
    }

    func readWithoutInteraction(_ key: SecretKey) -> Data? {
        nonInteractiveOperations.append("read")
        return values[key]
    }

    func writeWithoutInteraction(_ value: Data, for key: SecretKey) {
        nonInteractiveOperations.append("write")
        values[key] = value
    }
}

private struct StubCodexAPI: CodexAccountAPI {
    static let activeExpiries = [
        Date(timeIntervalSince1970: 1_800_100_000),
        Date(timeIntervalSince1970: 1_800_200_000),
    ]

    func read(home: URL) async throws -> CodexReadResult {
        let credential = try Data(contentsOf: home.appending(path: "auth.json"))
        let isTarget = String(decoding: credential, as: UTF8.self).contains("target-token")
        return CodexReadResult(
            identity: .init(
                accountID: isTarget ? "target" : "active",
                email: isTarget ? "target@example.com" : "active@example.com",
                plan: "pro"
            ),
            usage: .init(
                shortWindow: .init(utilization: isTarget ? 15 : 40, resetsAt: nil),
                weekly: .init(utilization: isTarget ? 25 : 50, resetsAt: nil),
                availableResetCredits: isTarget ? 1 : 2,
                resetCreditExpiries: isTarget ? nil : Self.activeExpiries
            )
        )
    }

    func consumeResetCredit(home: URL) async throws -> CodexResetCreditOutcome {
        throw CodexAppServerError.requestFailed
    }
}

/// Records consume calls and rewrites auth.json so vault rotation can be asserted.
private actor RecordingCodexAPI: CodexAccountAPI {
    static let rotatedCredential = Data(#"{"tokens":{"access_token":"rotated-token"}}"#.utf8)
    private let outcome: CodexResetCreditOutcome
    private(set) var consumeHomes: [URL] = []
    private(set) var credentialsSeen: [Data] = []

    init(outcome: CodexResetCreditOutcome) {
        self.outcome = outcome
    }

    func read(home: URL) async throws -> CodexReadResult {
        throw CodexAppServerError.requestFailed
    }

    func consumeResetCredit(home: URL) async throws -> CodexResetCreditOutcome {
        let authPath = home.appending(path: "auth.json")
        consumeHomes.append(home)
        credentialsSeen.append(try Data(contentsOf: authPath))
        try Self.rotatedCredential.write(to: authPath)
        return outcome
    }
}

private struct FailingCodexAPI: CodexAccountAPI {
    var error = CodexAppServerError.timedOut

    func read(home: URL) async throws -> CodexReadResult {
        throw error
    }

    func consumeResetCredit(home: URL) async throws -> CodexResetCreditOutcome {
        throw error
    }
}

private struct WrongIdentityCodexAPI: CodexAccountAPI {
    func read(home: URL) async throws -> CodexReadResult {
        CodexReadResult(
            identity: .init(accountID: "somebody-else", email: "wrong@example.com", plan: "pro"),
            usage: .init(shortWindow: nil, weekly: nil, availableResetCredits: 0)
        )
    }

    func consumeResetCredit(home: URL) async throws -> CodexResetCreditOutcome {
        throw CodexAppServerError.requestFailed
    }
}

private actor RecordingCredentialChanges: CodexCredentialChangeRecording {
    private(set) var operations: [String] = []

    func prepareCredentialChange() throws -> CodexCredentialChangeHandle {
        operations.append("prepare")
        return CodexCredentialChangeHandle()
    }

    func commitCredentialChange(_ change: CodexCredentialChangeHandle) {
        operations.append("commit")
    }

    func cancelCredentialChange(_ change: CodexCredentialChangeHandle) {
        operations.append("cancel")
    }
}


/// Automatic resets mark a refusal before sending as `ResetNotSent`. Rethrows its reason,
/// and records an issue when the refusal was not marked.
private func notSentReason(_ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch let notSent as ResetNotSent {
        throw notSent.reason
    } catch {
        Issue.record("refused before sending, but not marked ResetNotSent: \(error)")
        throw error
    }
}

/// A clock tests move by hand. Each read advances it by `step`, to model slow work.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private let step: TimeInterval
    init(_ start: Date, step: TimeInterval = 0) {
        current = start
        self.step = step
    }
    func set(_ date: Date) { lock.withLock { current = date } }
    func read() -> Date {
        lock.withLock {
            defer { current += step }
            return current
        }
    }
}

/// Times out on the first automatic send, so that send may have landed, then resets.
private actor FlakyAutomaticAPI: CodexAccountAPI {
    private(set) var requestIDs: [String] = []
    func read(home: URL) async throws -> CodexReadResult { throw CodexAppServerError.requestFailed }
    func consumeResetCredit(home: URL) async throws -> CodexResetCreditOutcome { throw CodexAppServerError.requestFailed }
    func consumeResetCredit(home: URL, requestID: String, expectedExpiry: Date) async throws -> CodexResetCreditOutcome {
        requestIDs.append(requestID)
        if requestIDs.count == 1 { throw CodexAppServerError.timedOut }
        return .reset
    }
}

private actor AutomaticIdentityAPI: CodexAccountAPI {
    var accountID: String?
    var refreshToken: String?
    var home: URL?
    var calls = 0
    func read(home: URL) async throws -> CodexReadResult { throw CodexAppServerError.requestFailed }
    func consumeResetCredit(home: URL) async throws -> CodexResetCreditOutcome { throw CodexAppServerError.requestFailed }
    func consumeResetCredit(home: URL, requestID: String, expectedExpiry: Date) async throws -> CodexResetCreditOutcome {
        calls += 1
        self.home = home
        let login = try Data(contentsOf: home.appending(path: "auth.json"))
        accountID = try CodexIdentity.accountID(fromCredential: login)
        refreshToken = (try JSONSerialization.jsonObject(with: login) as? [String: Any])
            .flatMap { $0["tokens"] as? [String: Any] }?["refresh_token"] as? String
        return .reset
    }
}
