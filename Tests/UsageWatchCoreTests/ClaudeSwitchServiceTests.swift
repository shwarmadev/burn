import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Claude switch transaction")
struct ClaudeSwitchServiceTests {
    @Test("switches atomically while preserving unrelated Claude data")
    func successfulSwitch() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()

        let result = try await fixture.service.switchAccount(
            to: fixture.target,
            enrolledProfiles: [fixture.active, fixture.target],
            reason: .manual,
            now: fixture.now
        )

        #expect(result == .switched(accountUUID: fixture.target.accountUUID, email: fixture.target.email))
        let shared = try await fixture.shared.read()
        let state = try await fixture.state.read()
        #expect(string("claudeAiOauth.accessToken", in: shared) == "target-access")
        #expect(string("mcpOAuth.marker", in: shared) == "keep-shared")
        #expect(string("oauthAccount.accountUuid", in: state) == fixture.target.accountUUID)
        #expect(string("preferences.marker", in: state) == "keep-state")
        let outgoing = try #require(try await fixture.vault.load(accountUUID: fixture.active.accountUUID))
        #expect(string("claude_ai_oauth.accessToken", in: outgoing) == "active-access")
        #expect(await fixture.api.requestedUsageTokens == ["target-access"])
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    @Test("tells running sessions and logs the swap with from, to and why")
    func signalsAndLogsSwitch() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let triggers = [ClaudeSwitchTrigger(window: .fiveHour, utilization: 93)]

        _ = try await fixture.service.switchAccount(
            to: fixture.target,
            enrolledProfiles: [fixture.active, fixture.target],
            reason: .automatic(triggers),
            now: fixture.now
        )

        #expect(fixture.signal.signalCount == 1)
        #expect(try fixture.log.entries() == [ClaudeSwitchLogEntry(
            time: fixture.now,
            host: "test-host",
            fromAccountUUID: fixture.active.accountUUID,
            fromEmail: fixture.active.email,
            toAccountUUID: fixture.target.accountUUID,
            toEmail: fixture.target.email,
            reason: .automatic(triggers),
            outcome: "switched",
            sessionsNotified: true
        )])
    }

    @Test("logs a limit block swap with its window and no triggers")
    func logsALimitBlockSwap() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()

        _ = try await fixture.service.switchAccount(
            to: fixture.target,
            enrolledProfiles: [fixture.active, fixture.target],
            reason: .limitBlock(.sevenDayOpus),
            now: fixture.now
        )

        let line = try #require(try Data(contentsOf: fixture.log.path).split(separator: 0x0A).last)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
        #expect(object["reason"] as? String == "limit_block")
        #expect(object["limit_type"] as? String == "seven_day_opus")
        #expect(object["triggers"] == nil)
    }

    @Test("keeps the swap and logs it when running sessions cannot be told")
    func keepsSwitchWhenSignalFails() async throws {
        let fixture = try SwitchFixture(signalFails: true)
        defer { fixture.remove() }
        try await fixture.prepare()

        let result = try await fixture.service.switchAccount(
            to: fixture.target,
            enrolledProfiles: [fixture.active, fixture.target],
            reason: .manual,
            now: fixture.now
        )

        #expect(result == .switched(accountUUID: fixture.target.accountUUID, email: fixture.target.email))
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "target-access")
        let entry = try #require(try fixture.log.entries().first)
        #expect(entry.outcome == "switched")
        #expect(entry.reason == "manual")
        #expect(entry.sessionsNotified == false)
    }

    @Test("logs a failed swap without telling running sessions")
    func logsFailureWithoutSignal() async throws {
        let fixture = try SwitchFixture(failStateWriteNumber: 1)
        defer { fixture.remove() }
        try await fixture.prepare()

        await #expect(throws: ClaudeSwitchError.activationFailed(.claudeStateWrite)) {
            _ = try await fixture.service.switchAccount(
                to: fixture.target,
                enrolledProfiles: [fixture.active, fixture.target],
                reason: .command,
                now: fixture.now
            )
        }

        #expect(fixture.signal.signalCount == 0)
        let entries = try fixture.log.entries()
        #expect(entries.map(\.outcome) == ["activation_failed_claudeStateWrite"])
        #expect(entries.first?.reason == "command")
        #expect(entries.first?.fromEmail == fixture.active.email)
        #expect(entries.first?.sessionsNotified == nil)
    }

    @Test("a sign-in is logged and signalled without touching the credential files")
    func recordsSignIn() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        let sharedBefore = try await fixture.shared.read()

        await fixture.service.recordSignIn(
            to: fixture.target,
            from: fixture.active.accountUUID,
            enrolledProfiles: [fixture.active, fixture.target],
            now: fixture.now
        )

        #expect(fixture.signal.signalCount == 1)
        #expect(try await fixture.shared.read() == sharedBefore)
        let entry = try #require(try fixture.log.entries().first)
        #expect(entry.reason == "sign_in")
        #expect(entry.outcome == "signed_in")
        #expect(entry.fromEmail == fixture.active.email)
        #expect(entry.toEmail == fixture.target.email)
        #expect(entry.sessionsNotified == true)
    }

    @Test("neither signals nor logs when the target is already active")
    func ignoresAlreadyActive() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }

        let result = try await fixture.service.switchAccount(
            to: fixture.active,
            enrolledProfiles: [fixture.active, fixture.target],
            reason: .manual,
            now: fixture.now
        )

        #expect(result == .alreadyActive(accountUUID: fixture.active.accountUUID, email: fixture.active.email))
        #expect(fixture.signal.signalCount == 0)
        #expect(try fixture.log.entries().isEmpty)
    }

    @Test("rolls both live files back when activation fails")
    func rollsBackFailure() async throws {
        let fixture = try SwitchFixture(failStateWriteNumber: 1)
        defer { fixture.remove() }
        try await fixture.prepare()
        let originalShared = try await fixture.shared.read()
        let originalState = try await fixture.state.read()

        await #expect(throws: ClaudeSwitchError.activationFailed(.claudeStateWrite)) {
            _ = try await fixture.service.switchAccount(
                to: fixture.target,
                enrolledProfiles: [fixture.active, fixture.target],
                reason: .manual,
                now: fixture.now
            )
        }

        #expect(try await fixture.shared.read() == originalShared)
        #expect(try await fixture.state.read() == originalState)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    @Test("reports shared credential verification failures precisely and rolls back")
    func reportsSharedVerificationFailure() async throws {
        let fixture = try SwitchFixture(ignoreSharedWriteNumbers: [1])
        defer { fixture.remove() }
        try await fixture.prepare()
        let originalShared = try await fixture.shared.read()
        let originalState = try await fixture.state.read()

        await #expect(throws: ClaudeSwitchError.activationFailed(.sharedCredentialVerification)) {
            _ = try await fixture.service.switchAccount(
                to: fixture.target,
                enrolledProfiles: [fixture.active, fixture.target],
                reason: .manual,
                now: fixture.now
            )
        }

        #expect(try await fixture.shared.read() == originalShared)
        #expect(try await fixture.state.read() == originalState)
    }

    @Test("reports Claude state verification failures precisely and rolls back")
    func reportsStateVerificationFailure() async throws {
        let fixture = try SwitchFixture(ignoreStateWriteNumbers: [1])
        defer { fixture.remove() }
        try await fixture.prepare()
        let originalShared = try await fixture.shared.read()
        let originalState = try await fixture.state.read()

        await #expect(throws: ClaudeSwitchError.activationFailed(.claudeStateVerification)) {
            _ = try await fixture.service.switchAccount(
                to: fixture.target,
                enrolledProfiles: [fixture.active, fixture.target],
                reason: .manual,
                now: fixture.now
            )
        }

        #expect(try await fixture.shared.read() == originalShared)
        #expect(try await fixture.state.read() == originalState)
    }

    @Test("writing Claude state does not change its parent directory permissions")
    func stateWritePreservesParentPermissions() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        let store = FileClaudeStateStore(path: root.appending(path: ".claude.json"))

        try await store.write(Data("{}".utf8))

        let attributes = try FileManager.default.attributesOfItem(atPath: root.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o755)
    }

    @Test("keeps recovery journal and blocks more switching when rollback is uncertain")
    func blocksAfterUncertainRollback() async throws {
        let fixture = try SwitchFixture(failStateWriteNumber: 1, failSharedWriteNumbers: [2])
        defer { fixture.remove() }
        try await fixture.prepare()

        await #expect(throws: ClaudeSwitchError.recoveryRequired) {
            _ = try await fixture.service.switchAccount(
                to: fixture.target,
                enrolledProfiles: [fixture.active, fixture.target],
                reason: .manual,
                now: fixture.now
            )
        }
        #expect(FileManager.default.fileExists(atPath: fixture.journal.path))
        let readsBeforeRetry = await fixture.shared.readCount
        await #expect(throws: ClaudeSwitchError.recoveryRequired) {
            _ = try await fixture.service.switchAccount(
                to: fixture.target,
                enrolledProfiles: [fixture.active, fixture.target],
                reason: .manual,
                now: fixture.now
            )
        }
        #expect(await fixture.shared.readCount == readsBeforeRetry)
    }

    @Test("refreshes an expiring target before activation")
    func refreshesTarget() async throws {
        let fixture = try SwitchFixture(targetExpiresAt: 1)
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.api.setRefreshed(ClaudeOAuthCredential(
            accessToken: "refreshed-access",
            refreshToken: "rotated-refresh",
            expiresAtMilliseconds: 1_900_000_000_000
        ))

        _ = try await fixture.service.switchAccount(
            to: fixture.target,
            enrolledProfiles: [fixture.active, fixture.target],
            reason: .manual,
            now: fixture.now
        )

        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "refreshed-access")
        #expect(string("claude_ai_oauth.refreshToken", in: try await fixture.vault.load(accountUUID: fixture.target.accountUUID)) == "rotated-refresh")
        // Exactly one refresh, and its result is what got saved and activated.
        #expect(await fixture.api.refreshCount == 1)
    }

    @Test("a rate-limited check still switches, because the token was accepted")
    func rateLimitedCheckStillSwitches() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.api.setUsageError(.httpStatus(429))

        let result = try await fixture.service.switchAccount(
            to: fixture.target,
            enrolledProfiles: [fixture.active, fixture.target],
            reason: .limitBlock(.fiveHour),
            now: fixture.now
        )

        #expect(result == .switched(accountUUID: fixture.target.accountUUID, email: fixture.target.email))
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "target-access")
    }

    private static let targetCheckCases: [(ProviderAPIError?, ProviderAPIError?, ClaudeSwitchError)] = [
        (.httpStatus(401), nil, .targetUnavailable),
        (nil, .invalidGrant, .targetUnavailable),
        (.httpStatus(500), nil, .targetCheckFailed),
        (.invalidResponse, nil, .targetCheckFailed),
        (nil, .httpStatus(429), .targetCheckFailed),
    ]

    @Test("only a refused sign-in asks for a new one; anything else is a failed check", arguments: targetCheckCases)
    func classifiesTargetCheckFailures(
        usageError: ProviderAPIError?,
        refreshError: ProviderAPIError?,
        expected: ClaudeSwitchError
    ) async throws {
        let fixture = try SwitchFixture(targetExpiresAt: refreshError == nil ? nil : 1)
        defer { fixture.remove() }
        try await fixture.prepare()
        if let usageError { await fixture.api.setUsageError(usageError) }
        if let refreshError { await fixture.api.setRefreshError(refreshError) }

        await #expect(throws: expected) {
            _ = try await fixture.service.switchAccount(
                to: fixture.target,
                enrolledProfiles: [fixture.active, fixture.target],
                reason: .manual,
                now: fixture.now
            )
        }
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "active-access")
        #expect(try fixture.log.entries().last?.outcome == expected.code)
    }

    @Test("captures the live credential of an enrolled active account into the vault")
    func capturesActiveCredential() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }

        let captured = try await fixture.service.captureActiveCredential(
            enrolledProfiles: [fixture.active, fixture.target]
        )

        #expect(captured)
        let stored = try #require(try await fixture.vault.load(accountUUID: fixture.active.accountUUID))
        #expect(string("claude_ai_oauth.accessToken", in: stored) == "active-access")
        #expect(string("oauth_account.emailAddress", in: stored) == fixture.active.email)
    }

    @Test("skips capture when the active account is not enrolled")
    func skipsCaptureForUnknownActiveAccount() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }

        let captured = try await fixture.service.captureActiveCredential(
            enrolledProfiles: [fixture.target]
        )

        #expect(!captured)
        #expect(try await fixture.vault.load(accountUUID: fixture.active.accountUUID) == nil)
    }

    @Test("capture saves nothing when .claude.json cannot be read again after the Keychain")
    func captureRefusesUnreadableIdentity() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let before = try await fixture.vaultCopies()
        await fixture.state.failReads([2])

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            try await fixture.service.captureActiveCredential(enrolledProfiles: [fixture.active, fixture.target])
        }
        #expect(try await fixture.vaultCopies() == before)
    }

    @Test("capture saves nothing when a sign-in lands while the Keychain is read")
    func captureRefusesIdentityChangedMidCapture() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let before = try await fixture.vaultCopies()
        // Claude Code signs in to the target right after Burn reads the Keychain. The tokens
        // read are the old account's; saved under the target's name they would replace its copy.
        await fixture.signInLandsAfterKeychainRead()

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            try await fixture.service.captureActiveCredential(enrolledProfiles: [fixture.active, fixture.target])
        }
        #expect(try await fixture.vaultCopies() == before)
    }

    @Test("a switch stops before saving anything when .claude.json names another account at capture")
    func switchRefusesMismatchedIdentity() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let before = try await fixture.vaultCopies()
        await fixture.signInLandsAfterKeychainRead()
        let sharedAfterSignIn = Data(#"{"claudeAiOauth":{"accessToken":"signed-in-access","refreshToken":"signed-in-refresh"}}"#.utf8)

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            try await fixture.service.switchAccount(
                to: fixture.target,
                enrolledProfiles: [fixture.active, fixture.target],
                reason: .manual,
                now: fixture.now
            )
        }
        #expect(try await fixture.vaultCopies() == before)
        // The sign-in that landed stays live: nothing replaced it.
        #expect(try await fixture.shared.read() == sharedAfterSignIn)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    @Test("capture refuses, not skips, when .claude.json names no one before the Keychain read and an enrolled account after it")
    func captureRefusesIdentityAppearingMidCapture() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let before = try await fixture.vaultCopies()
        let state = fixture.state
        let active = fixture.active
        await state.replace(Data(#"{"preferences":{"marker":"keep-state"}}"#.utf8))
        await fixture.shared.setAfterRead {
            await state.replace(Data("""
            {"oauthAccount":{"accountUuid":"\(active.accountUUID)","emailAddress":"\(active.email)"}}
            """.utf8))
        }

        // "Nothing to capture" here would let a sign-in replace an enrolled login unsaved.
        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            try await fixture.service.captureActiveCredential(enrolledProfiles: [fixture.active, fixture.target])
        }
        #expect(try await fixture.vaultCopies() == before)
    }

    @Test("a bad .claude.json read refuses as unverified, so the next attempt switches")
    func switchRetriesAfterABadRead() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        // Read 1 is the switch's first `.claude.json` read; read 2 is its ownership check.
        await fixture.state.failReads([2])

        // The coordinator retries `liveIdentityUnverified` next poll instead of latching it.
        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            try await fixture.service.switchAccount(
                to: fixture.target,
                enrolledProfiles: [fixture.active, fixture.target],
                reason: .manual,
                now: fixture.now
            )
        }
        let result = try await fixture.service.switchAccount(
            to: fixture.target,
            enrolledProfiles: [fixture.active, fixture.target],
            reason: .manual,
            now: fixture.now
        )
        #expect(result == .switched(accountUUID: fixture.target.accountUUID, email: fixture.target.email))
    }

    @Test("a sign-in to a third account that lands while the target refresh waits is refused and stays live")
    func signInDuringTargetRefreshStaysLive() async throws {
        let fixture = try SwitchFixture(targetExpiresAt: 1)
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.api.setRefreshed(ClaudeOAuthCredential(
            accessToken: "refreshed-access",
            refreshToken: "rotated-refresh",
            expiresAtMilliseconds: 1_900_000_000_000
        ))
        let other = ClaudeProfile(
            accountUUID: "66666666-0000-4000-8000-000000000003",
            email: "other@example.com",
            keychainService: "legacy-other"
        )
        let otherShared = Data(#"{"claudeAiOauth":{"accessToken":"other-access","refreshToken":"other-refresh"}}"#.utf8)
        let otherState = Data("""
        {"oauthAccount":{"accountUuid":"\(other.accountUUID)","emailAddress":"\(other.email)"}}
        """.utf8)
        let activeBefore = try await fixture.vault.load(accountUUID: fixture.active.accountUUID)
        let shared = fixture.shared
        let state = fixture.state
        await fixture.api.setDuringRefresh {
            await shared.replace(otherShared)
            await state.replace(otherState)
        }

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            try await fixture.service.switchAccount(
                to: fixture.target,
                enrolledProfiles: [fixture.active, fixture.target, other],
                reason: .manual,
                now: fixture.now
            )
        }
        // The new sign-in stays live, byte for byte, and nothing was saved under its name or the old one.
        #expect(try await fixture.shared.read() == otherShared)
        #expect(try await fixture.state.read() == otherState)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
        #expect(try await fixture.vault.load(accountUUID: fixture.active.accountUUID) == activeBefore)
        #expect(try await fixture.vault.load(accountUUID: other.accountUUID) == nil)
        // By design: the target's rotated tokens are its only valid copy, so they are kept.
        #expect(await fixture.api.refreshCount == 1)
        #expect(string("claude_ai_oauth.refreshToken", in: try await fixture.vault.load(accountUUID: fixture.target.accountUUID)) == "rotated-refresh")
    }

    @Test("capture refuses when .claude.json is malformed on the first read", arguments: [
        #"{"oauthAccount":{"accountUuid":"#,
        "",
    ])
    func captureRefusesMalformedFirstRead(malformed: String) async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let before = try await fixture.vaultCopies()
        let state = fixture.state
        await state.replace(Data(malformed.utf8))
        // The file then parses with no account: "nothing to capture" only if the first read counted as none.
        await fixture.shared.setAfterRead {
            await state.replace(Data(#"{"preferences":{"marker":"keep-state"}}"#.utf8))
        }

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            try await fixture.service.captureActiveCredential(enrolledProfiles: [fixture.active, fixture.target])
        }
        #expect(try await fixture.vaultCopies() == before)
    }

    @Test("capture refuses when .claude.json is malformed on the second read")
    func captureRefusesMalformedSecondRead() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let before = try await fixture.vaultCopies()
        let state = fixture.state
        await state.replace(Data(#"{"preferences":{"marker":"keep-state"}}"#.utf8))
        await fixture.shared.setAfterRead {
            await state.replace(Data(#"{"oauthAccount":{"accountUu"#.utf8))
        }

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            try await fixture.service.captureActiveCredential(enrolledProfiles: [fixture.active, fixture.target])
        }
        #expect(try await fixture.vaultCopies() == before)
    }

    @Test("as on main, an oauthAccount with no accountUuid is nothing to capture, even with no profiles")
    func captureSkipsUUIDLessAccount() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let before = try await fixture.vaultCopies()
        await fixture.state.replace(Data(#"{"oauthAccount":{"emailAddress":"someone@example.com"}}"#.utf8))

        // False lets Add go on to sign in, as main does. A tracked gap, not a refusal.
        #expect(try await fixture.service.captureActiveCredential(enrolledProfiles: []) == false)
        #expect(try await fixture.vaultCopies() == before)
    }

    @Test("a same-account token rotation while the target refresh waits still switches")
    func sameAccountRotationStillSwitches() async throws {
        let fixture = try SwitchFixture(targetExpiresAt: 1)
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.api.setRefreshed(ClaudeOAuthCredential(
            accessToken: "refreshed-access",
            refreshToken: "rotated-refresh",
            expiresAtMilliseconds: 1_900_000_000_000
        ))
        let shared = fixture.shared
        // Claude Code refreshes the active account's own tokens; `.claude.json` still names it.
        await fixture.api.setDuringRefresh {
            await shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"active-access-2","refreshToken":"active-refresh-2"},"mcpOAuth":{"marker":"keep-shared"}}"#.utf8))
        }

        let result = try await fixture.service.switchAccount(
            to: fixture.target,
            enrolledProfiles: [fixture.active, fixture.target],
            reason: .manual,
            now: fixture.now
        )
        #expect(result == .switched(accountUUID: fixture.target.accountUUID, email: fixture.target.email))
        // fe56b88's Keychain reads only: the switch's first read and activation's verification.
        #expect(await fixture.shared.readCount == 2)
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "refreshed-access")
        #expect(await fixture.api.refreshCount == 1)
    }

    @Test("as on main, a Keychain payload that is not JSON refuses even when .claude.json names no one")
    func captureRefusesMalformedKeychainPayload() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let before = try await fixture.vaultCopies()
        await fixture.state.replace(Data(#"{"oauthAccount":{"emailAddress":"someone@example.com"}}"#.utf8))
        await fixture.shared.replace(Data("not json".utf8))

        // Main throws the JSON parse error itself here; any throw keeps Add/Reauth from going on.
        await #expect(throws: (any Error).self) {
            try await fixture.service.captureActiveCredential(enrolledProfiles: [fixture.active, fixture.target])
        }
        #expect(try await fixture.vaultCopies() == before)
    }

    @Test("capture still returns false when .claude.json parses on both reads and names no one")
    func captureSkipsWhenNoIdentity() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let before = try await fixture.vaultCopies()
        await fixture.state.replace(Data(#"{"preferences":{"marker":"keep-state"}}"#.utf8))

        #expect(try await fixture.service.captureActiveCredential(enrolledProfiles: [fixture.active, fixture.target]) == false)
        #expect(try await fixture.vaultCopies() == before)
    }

    // MARK: Reauth of the active account

    @Test("the live login is usable only when it reads, has both tokens and has not expired, using a check read")
    func liveLoginUsable() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        let active = fixture.active.accountUUID
        let future = Int64(fixture.now.timeIntervalSince1970 * 1_000) + 60_000
        let past = Int64(fixture.now.timeIntervalSince1970 * 1_000) - 1

        #expect(await fixture.service.liveLoginUsable(of: active, now: fixture.now), "no expiry is not expired")
        await fixture.shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"a","refreshToken":"r","expiresAt":\#(future)}}"#.utf8))
        #expect(await fixture.service.liveLoginUsable(of: active, now: fixture.now))
        await fixture.shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"a","refreshToken":"r","expiresAt":\#(past)}}"#.utf8))
        #expect(!(await fixture.service.liveLoginUsable(of: active, now: fixture.now)), "expired")
        await fixture.shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"a"}}"#.utf8))
        #expect(!(await fixture.service.liveLoginUsable(of: active, now: fixture.now)), "no refresh token")
        await fixture.shared.replace(Data("not json".utf8))
        #expect(!(await fixture.service.liveLoginUsable(of: active, now: fixture.now)), "not JSON")
        await fixture.shared.failReads(StubFailure.expected)
        #expect(!(await fixture.service.liveLoginUsable(of: active, now: fixture.now)), "unreadable")
        #expect(await fixture.shared.readCount == 0, "a check must not latch the real store off")
        #expect(await fixture.shared.checkReadCount == 6)
    }

    @Test("a dead live login is judged only for the account .claude.json names; any other reads as usable")
    func liveLoginUsableOnlyForNamedAccount() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        await fixture.shared.failReads(StubFailure.expected)
        #expect(!(await fixture.service.liveLoginUsable(of: fixture.active.accountUUID.uppercased(), now: fixture.now)), "case does not matter")
        // A poll switched to the target while the reauth waited: its login was never judged.
        #expect(await fixture.service.liveLoginUsable(of: fixture.target.accountUUID, now: fixture.now))
        await fixture.state.failReads([3])
        #expect(await fixture.service.liveLoginUsable(of: fixture.active.accountUUID, now: fixture.now), "unreadable .claude.json proves nothing")
        await fixture.state.replace(Data(#"{"preferences":{}}"#.utf8))
        #expect(await fixture.service.liveLoginUsable(of: fixture.active.accountUUID, now: fixture.now), "no account named")
    }

    @Test("before an active reauth a readable live login is saved, even a dead one")
    func captureBeforeReauthSavesReadableLogin() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()

        let saved = try await fixture.service.captureBeforeReauth(
            of: fixture.active.accountUUID,
            enrolledProfiles: [fixture.active, fixture.target]
        )

        #expect(saved != nil)
        let stored = try #require(try await fixture.vault.load(accountUUID: fixture.active.accountUUID))
        #expect(string("claude_ai_oauth.accessToken", in: stored) == "active-access")
    }

    @Test("before an active reauth an expired access token is still saved: its refresh token may work")
    func captureBeforeReauthKeepsExpiredLogin() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let past = Int64(fixture.now.timeIntervalSince1970 * 1_000) - 1
        await fixture.shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"expired-access","refreshToken":"still-good","expiresAt":\#(past)}}"#.utf8))

        #expect(try await fixture.service.captureBeforeReauth(of: fixture.active.accountUUID, enrolledProfiles: [fixture.active, fixture.target]) != nil)
        let stored = try #require(try await fixture.vault.load(accountUUID: fixture.active.accountUUID))
        #expect(string("claude_ai_oauth.refreshToken", in: stored) == "still-good")
    }

    @Test("before an active reauth a store turned off by an old failure reads once more, so a valid login is kept")
    func captureBeforeReauthRetriesTurnedOffStore() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.shared.failReads(ClaudeSharedCredentialError.disabled)
        await fixture.shared.setRetryClears()

        #expect(try await fixture.service.captureBeforeReauth(of: fixture.active.accountUUID, enrolledProfiles: [fixture.active, fixture.target]) != nil)
        #expect(await fixture.shared.retryCount == 1)
        let stored = try #require(try await fixture.vault.load(accountUUID: fixture.active.accountUUID))
        #expect(string("claude_ai_oauth.accessToken", in: stored) == "active-access")
    }

    @Test("before an active reauth an unreadable or unusable live login is skipped: nothing valid to keep",
          arguments: ["unreadable", "not json", "no tokens"])
    func captureBeforeReauthSkipsUnusableLogin(_ shape: String) async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        // A vault copy from an earlier capture, which a skipped capture must leave alone.
        #expect(try await fixture.service.captureActiveCredential(enrolledProfiles: [fixture.active, fixture.target]))
        let before = try await fixture.vaultCopies()
        switch shape {
        case "unreadable": await fixture.shared.failReads(ClaudeSharedCredentialError.unavailable)
        case "not json": await fixture.shared.replace(Data("not json".utf8))
        default: await fixture.shared.replace(Data(#"{"mcpOAuth":{"marker":"keep-shared"}}"#.utf8))
        }

        let saved = try await fixture.service.captureBeforeReauth(
            of: fixture.active.accountUUID,
            enrolledProfiles: [fixture.active, fixture.target]
        )

        #expect(saved == nil)
        #expect(try await fixture.vaultCopies() == before)
    }

    @Test("before an active reauth, .claude.json naming another account stops it and saves nothing")
    func captureBeforeReauthRefusesAnotherAccount() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let before = try await fixture.vaultCopies()

        // The poll saw `target` as active, but a switch has since made `active` live.
        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            try await fixture.service.captureBeforeReauth(
                of: fixture.target.accountUUID,
                enrolledProfiles: [fixture.active, fixture.target]
            )
        }
        // Even with an unreadable Keychain, the identity check comes first.
        await fixture.shared.failReads(ClaudeSharedCredentialError.unavailable)
        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            try await fixture.service.captureBeforeReauth(
                of: fixture.target.accountUUID,
                enrolledProfiles: [fixture.active, fixture.target]
            )
        }
        #expect(try await fixture.vaultCopies() == before)
    }

    @Test("an unenrolled account signed in between the identity check and the capture stops the reauth before it signs in")
    func reauthenticateRefusesUnenrolledAccountLandingMidCapture() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let before = try await fixture.vaultCopies()
        let shared = fixture.shared
        let state = fixture.state
        await shared.setAfterRetry {
            await shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"other-only","refreshToken":"other-only"}}"#.utf8))
            await state.replace(Data(#"{"oauthAccount":{"accountUuid":"cccccccc-0000-4000-8000-000000000003","emailAddress":"other@example.com"}}"#.utf8))
        }
        let started = SignInProbe()

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            try await fixture.service.reauthenticate(
                fixture.active,
                previousAccountUUID: fixture.active.accountUUID,
                enrolledProfiles: [fixture.active, fixture.target],
                now: fixture.now
            ) { started.mark() }
        }
        #expect(!started.marked, "the other account's login was never signed over")
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "other-only")
        #expect(try await fixture.vaultCopies() == before)
    }

    @Test("before an active reauth, an unreadable .claude.json or a sign-in landing mid-read stops it")
    func captureBeforeReauthRefusesUnverifiedIdentity() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let before = try await fixture.vaultCopies()
        await fixture.state.failReads([1])
        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            try await fixture.service.captureBeforeReauth(of: fixture.active.accountUUID, enrolledProfiles: [fixture.active, fixture.target])
        }
        await fixture.signInLandsAfterKeychainRead()
        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            try await fixture.service.captureBeforeReauth(of: fixture.active.accountUUID, enrolledProfiles: [fixture.active, fixture.target])
        }
        #expect(try await fixture.vaultCopies() == before)
    }

    @Test("a held switch lock stops a reauth before it captures or signs in")
    func reauthenticateBusy() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let before = try await fixture.vaultCopies()
        let lock = try ApplicationLock.acquire(at: fixture.root.appending(path: "switch.lock"))
        defer { lock.release() }
        let started = SignInProbe()

        await #expect(throws: ClaudeSwitchError.busy) {
            try await fixture.service.reauthenticate(
                fixture.active,
                previousAccountUUID: fixture.active.accountUUID,
                enrolledProfiles: [fixture.active, fixture.target],
                now: fixture.now
            ) { started.mark() }
        }
        #expect(!started.marked)
        #expect(try await fixture.vaultCopies() == before)
    }

    @Test("the switch lock is held through the sign-in, so a switch or follow-peer cannot swap the login meanwhile")
    func reauthenticateHoldsLockThroughSignIn() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let lockPath = fixture.root.appending(path: "switch.lock")
        let shared = fixture.shared
        let probe = SignInProbe()

        try await fixture.service.reauthenticate(
            fixture.active,
            previousAccountUUID: fixture.active.accountUUID,
            enrolledProfiles: [fixture.active, fixture.target],
            now: fixture.now
        ) {
            do {
                let other = try ApplicationLock.acquire(at: lockPath)
                other.release()
            } catch ApplicationLockError.alreadyRunning {
                probe.mark()
            }
            await shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"new-access","refreshToken":"new-refresh"}}"#.utf8))
        }

        #expect(probe.marked, "the lock was held during the sign-in")
        let after = try ApplicationLock.acquire(at: lockPath)
        after.release()
    }

    @Test("an interrupted switch's journal is replayed before the reauth captures, so it cannot replay over the new login later")
    func reauthenticateRecoversJournalFirst() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let journalShared = Data(#"{"claudeAiOauth":{"accessToken":"journal-access","refreshToken":"journal-refresh"}}"#.utf8)
        let journalState = Data(#"{"oauthAccount":{"accountUuid":"\#(fixture.active.accountUUID)","emailAddress":"\#(fixture.active.email)"}}"#.utf8)
        try Data("""
            {"schema_version":1,"shared_credentials":"\(journalShared.base64EncodedString())","claude_state":"\(journalState.base64EncodedString())"}
            """.utf8).write(to: fixture.journal)
        let shared = fixture.shared
        let vault = fixture.vault
        let active = fixture.active

        try await fixture.service.reauthenticate(
            fixture.active,
            previousAccountUUID: fixture.active.accountUUID,
            enrolledProfiles: [fixture.active, fixture.target],
            now: fixture.now
        ) {
            let saved = try await vault.load(accountUUID: active.accountUUID)
            #expect(string("claude_ai_oauth.accessToken", in: saved) == "journal-access", "recovered, then captured")
            await shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"new-access","refreshToken":"new-refresh"}}"#.utf8))
        }

        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "new-access")
    }

    @Test("a journal that cannot be replayed blocks the reauth before it signs in, as it blocks a switch")
    func reauthenticateBlockedByBadJournal() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        try Data("not json".utf8).write(to: fixture.journal)
        let started = SignInProbe()

        for _ in 0..<2 {
            await #expect(throws: ClaudeSwitchError.recoveryRequired) {
                try await fixture.service.reauthenticate(
                    fixture.active,
                    previousAccountUUID: fixture.active.accountUUID,
                    enrolledProfiles: [fixture.active, fixture.target],
                    now: fixture.now
                ) { started.mark() }
            }
        }
        #expect(!started.marked)
        #expect(FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    @Test("after a sign-in the new live login is saved under the account, after telling the store")
    func saveSignInStoresNewLogin() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.shared.failReads(ClaudeSharedCredentialError.disabled)
        await fixture.shared.setRetryClears()
        await fixture.shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"new-access","refreshToken":"new-refresh"}}"#.utf8))

        try await fixture.service.saveSignIn(of: fixture.active.accountUUID, enrolledProfiles: [fixture.active, fixture.target])

        #expect(await fixture.shared.retryCount == 1)
        let stored = try #require(try await fixture.vault.load(accountUUID: fixture.active.accountUUID))
        #expect(string("claude_ai_oauth.accessToken", in: stored) == "new-access")
        #expect(string("oauth_account.accountUuid", in: stored) == fixture.active.accountUUID)
    }

    @Test("after a sign-in, a live login naming another account is not saved")
    func saveSignInRefusesAnotherAccount() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let before = try await fixture.vaultCopies()

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            try await fixture.service.saveSignIn(of: fixture.target.accountUUID, enrolledProfiles: [fixture.active, fixture.target])
        }
        await fixture.shared.replace(Data("not json".utf8))
        await #expect(throws: (any Error).self) {
            try await fixture.service.saveSignIn(of: fixture.active.accountUUID, enrolledProfiles: [fixture.active, fixture.target])
        }
        #expect(try await fixture.vaultCopies() == before)
    }

    // MARK: The whole reauth, with a fake sign-in standing in for `claude auth login`

    @Test("active reauth with an unreadable live login: signs in, saves the new login, stays active, tells sessions")
    func reauthenticatesActiveAccountWithUnreadableLogin() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        // The Keychain item cannot be read, even on the retry, until the CLI rewrites it.
        await fixture.shared.failReads(ClaudeSharedCredentialError.unavailable)
        let shared = fixture.shared
        let vault = fixture.vault
        let active = fixture.active

        try await fixture.service.reauthenticate(
            fixture.active,
            previousAccountUUID: fixture.active.accountUUID,
            enrolledProfiles: [fixture.active, fixture.target],
            now: fixture.now
        ) {
            let saved = try await vault.load(accountUUID: active.accountUUID)
            #expect(saved == nil, "nothing readable was saved")
            await shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"new-access","refreshToken":"new-refresh"}}"#.utf8))
            await shared.failReads(nil)
        }

        #expect(await fixture.shared.retryCount == 2, "once before the capture, once after the sign-in")
        let stored = try #require(try await fixture.vault.load(accountUUID: fixture.active.accountUUID))
        #expect(string("claude_ai_oauth.accessToken", in: stored) == "new-access")
        let live = try await fixture.shared.read()
        #expect(string("claudeAiOauth.accessToken", in: live) == "new-access", "vault and live agree")
        #expect(try ClaudeCredentialDocuments.profileOAuth(in: stored) == ClaudeCredentialDocuments.sharedOAuth(in: live), "the whole login, not just the access token")
        #expect(try ClaudeCredentialDocuments.activeAccountUUID(in: await fixture.state.read()) == fixture.active.accountUUID, "the account stays active")
        #expect(fixture.signal.signalCount == 1)
        let entry = try #require(try fixture.log.entries().last)
        #expect(entry.fromAccountUUID == fixture.active.accountUUID)
        #expect(entry.toAccountUUID == fixture.active.accountUUID)
        #expect(entry.reason == "sign_in")
        #expect(entry.outcome == "signed_in")
        #expect(try await fixture.vault.load(accountUUID: fixture.target.accountUUID) != nil, "the other account's copy is untouched")
    }

    @Test("active reauth with a dead but readable login saves it before signing in")
    func reauthenticatesActiveAccountSavesDeadLoginFirst() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let shared = fixture.shared
        let vault = fixture.vault
        let active = fixture.active

        try await fixture.service.reauthenticate(
            fixture.active,
            previousAccountUUID: fixture.active.accountUUID,
            enrolledProfiles: [fixture.active, fixture.target],
            now: fixture.now
        ) {
            let saved = try await vault.load(accountUUID: active.accountUUID)
            #expect(string("claude_ai_oauth.accessToken", in: saved) == "active-access", "captured before the login was replaced")
            await shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"new-access","refreshToken":"new-refresh"}}"#.utf8))
        }

        let stored = try #require(try await fixture.vault.load(accountUUID: fixture.active.accountUUID))
        #expect(string("claude_ai_oauth.accessToken", in: stored) == "new-access")
    }

    @Test("standby reauth keeps main's capture of the outgoing account and then saves the new login")
    func reauthenticatesStandbyAccount() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let shared = fixture.shared
        let state = fixture.state
        let target = fixture.target

        try await fixture.service.reauthenticate(
            fixture.target,
            previousAccountUUID: fixture.active.accountUUID,
            enrolledProfiles: [fixture.active, fixture.target],
            now: fixture.now
        ) {
            await shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"target-new","refreshToken":"target-new-refresh"}}"#.utf8))
            await state.replace(Data(#"{"oauthAccount":{"accountUuid":"\#(target.accountUUID)","emailAddress":"\#(target.email)"}}"#.utf8))
        }

        let outgoing = try #require(try await fixture.vault.load(accountUUID: fixture.active.accountUUID))
        #expect(string("claude_ai_oauth.accessToken", in: outgoing) == "active-access")
        let signedIn = try #require(try await fixture.vault.load(accountUUID: fixture.target.accountUUID))
        #expect(string("claude_ai_oauth.accessToken", in: signedIn) == "target-new", "main left the old copy here")
        let entry = try #require(try fixture.log.entries().last)
        #expect(entry.fromAccountUUID == fixture.active.accountUUID)
        #expect(entry.toAccountUUID == fixture.target.accountUUID)
    }

    @Test("a failed sign-in saves nothing more, logs nothing and tells no session")
    func reauthenticateStopsOnFailedSignIn() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()

        await #expect(throws: ProviderAuthenticatorError.timedOut) {
            try await fixture.service.reauthenticate(
                fixture.active,
                previousAccountUUID: fixture.active.accountUUID,
                enrolledProfiles: [fixture.active, fixture.target],
                now: fixture.now
            ) {
                throw ProviderAuthenticatorError.timedOut
            }
        }
        #expect(await fixture.shared.retryCount == 1, "only the retry before the capture")
        #expect(fixture.signal.signalCount == 0)
        #expect(try fixture.log.entries().isEmpty)
    }

    @Test("a refused capture never starts the sign-in")
    func reauthenticateNeverSignsInAfterRefusedCapture() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let started = SignInProbe()

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            // The poll said `target` was live; `.claude.json` names `active` now.
            try await fixture.service.reauthenticate(
                fixture.target,
                previousAccountUUID: fixture.target.accountUUID,
                enrolledProfiles: [fixture.active, fixture.target],
                now: fixture.now
            ) { started.mark() }
        }
        #expect(!started.marked)
    }

    @Test("a sign-in that leaves another account live is not saved, logged or signalled")
    func reauthenticateRefusesToSaveAnotherAccount() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let state = fixture.state
        let shared = fixture.shared
        let target = fixture.target
        let before = try await fixture.vault.load(accountUUID: fixture.target.accountUUID)

        await #expect(throws: ProviderAuthenticatorError.credentialUnavailable) {
            try await fixture.service.reauthenticate(
                fixture.active,
                previousAccountUUID: fixture.active.accountUUID,
                enrolledProfiles: [fixture.active, fixture.target],
                now: fixture.now
            ) {
                await shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"other","refreshToken":"other"}}"#.utf8))
                await state.replace(Data(#"{"oauthAccount":{"accountUuid":"\#(target.accountUUID)"}}"#.utf8))
            }
        }
        let stored = try #require(try await fixture.vault.load(accountUUID: fixture.active.accountUUID))
        #expect(string("claude_ai_oauth.accessToken", in: stored) == "active-access", "only the pre-sign-in capture")
        #expect(try await fixture.vault.load(accountUUID: fixture.target.accountUUID) == before)
        #expect(fixture.signal.signalCount == 0)
        #expect(try fixture.log.entries().isEmpty)
    }

    // MARK: A sign-in that failed after another account's login landed is undone

    /// What Claude writes when someone signs in as `profile` (a wrong-account code).
    private static func landSignIn(of profile: ClaudeProfile, access: String, in fixture: SwitchFixture) async {
        await fixture.shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"\#(access)","refreshToken":"\#(access)-refresh"},"mcpOAuth":{"marker":"keep-shared"}}"#.utf8))
        await fixture.state.replace(Data(#"{"oauthAccount":{"accountUuid":"\#(profile.accountUUID)","emailAddress":"\#(profile.email)"},"preferences":{"marker":"changed-meanwhile"}}"#.utf8))
    }

    @Test("another enrolled account signed in: its login is saved, the previous one put back, logged and signalled")
    func undoesSignInToAnotherEnrolledAccount() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()

        await #expect(throws: ProviderAuthenticatorError.identityMismatch) {
            try await fixture.service.reauthenticate(
                fixture.active,
                previousAccountUUID: fixture.active.accountUUID,
                enrolledProfiles: [fixture.active, fixture.target],
                now: fixture.now
            ) {
                await Self.landSignIn(of: fixture.target, access: "target-fresh", in: fixture)
                throw ProviderAuthenticatorError.identityMismatch
            }
        }

        let saved = try #require(try await fixture.vault.load(accountUUID: fixture.target.accountUUID))
        #expect(string("claude_ai_oauth.accessToken", in: saved) == "target-fresh", "the landed login is kept")
        let live = try await fixture.shared.read()
        #expect(string("claudeAiOauth.accessToken", in: live) == "active-access", "the previous login is back")
        #expect(string("mcpOAuth.marker", in: live) == "keep-shared")
        let state = try await fixture.state.read()
        #expect(try ClaudeCredentialDocuments.activeAccountUUID(in: state) == fixture.active.accountUUID)
        #expect(string("preferences.marker", in: state) == "changed-meanwhile", "only oauthAccount is replaced")
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
        #expect(fixture.signal.signalCount == 1)
        let entry = try #require(try fixture.log.entries().last)
        #expect(entry.fromAccountUUID == fixture.target.accountUUID)
        #expect(entry.toAccountUUID == fixture.active.accountUUID)
        #expect(entry.reason == "sign_in")
        #expect(entry.outcome == "previous_restored")
    }

    @Test("a standby reauth whose own account landed but then failed puts the previous account back")
    func undoesLandedStandbySignIn() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()

        await #expect(throws: ProviderAuthenticatorError.timedOut) {
            try await fixture.service.reauthenticate(
                fixture.target,
                previousAccountUUID: fixture.active.accountUUID,
                enrolledProfiles: [fixture.active, fixture.target],
                now: fixture.now
            ) {
                await Self.landSignIn(of: fixture.target, access: "target-fresh", in: fixture)
                throw ProviderAuthenticatorError.timedOut
            }
        }
        let saved = try await fixture.vault.load(accountUUID: fixture.target.accountUUID)
        #expect(string("claude_ai_oauth.accessToken", in: saved) == "target-fresh")
        #expect(try ClaudeCredentialDocuments.activeAccountUUID(in: await fixture.state.read()) == fixture.active.accountUUID)
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "active-access")
    }

    @Test("an unenrolled account signed in: its login is never replaced, and the answer says so")
    func keepsUnenrolledLogin() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let stranger = ClaudeProfile(accountUUID: "cccccccc-0000-4000-8000-000000000003", email: "stranger@example.com", keychainService: "x")

        await #expect(throws: ClaudeSwitchError.previousLoginNotRestored) {
            try await fixture.service.reauthenticate(
                fixture.active,
                previousAccountUUID: fixture.active.accountUUID,
                enrolledProfiles: [fixture.active, fixture.target],
                now: fixture.now
            ) {
                await Self.landSignIn(of: stranger, access: "stranger-access", in: fixture)
                throw ProviderAuthenticatorError.identityMismatch
            }
        }
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "stranger-access")
        #expect(try ClaudeCredentialDocuments.activeAccountUUID(in: await fixture.state.read()) == stranger.accountUUID)
        let stored = try await fixture.vault.load(accountUUID: fixture.active.accountUUID)
        #expect(string("claude_ai_oauth.accessToken", in: stored) == "active-access", "the previous login is safe in the vault")
        #expect(fixture.signal.signalCount == 0)
        #expect(try fixture.log.entries().isEmpty)
    }

    @Test("nothing captured before the sign-in: the landed login stays and is saved, and the answer says so")
    func cannotRestoreUnreadablePrevious() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.shared.failReads(ClaudeSharedCredentialError.unavailable)
        let shared = fixture.shared

        await #expect(throws: ClaudeSwitchError.previousLoginNotRestored) {
            try await fixture.service.reauthenticate(
                fixture.active,
                previousAccountUUID: fixture.active.accountUUID,
                enrolledProfiles: [fixture.active, fixture.target],
                now: fixture.now
            ) {
                await shared.failReads(nil)
                await Self.landSignIn(of: fixture.target, access: "target-fresh", in: fixture)
                throw ProviderAuthenticatorError.identityMismatch
            }
        }
        #expect(try ClaudeCredentialDocuments.activeAccountUUID(in: await fixture.state.read()) == fixture.target.accountUUID)
        let saved = try await fixture.vault.load(accountUUID: fixture.target.accountUUID)
        #expect(string("claude_ai_oauth.accessToken", in: saved) == "target-fresh", "a valid login is never lost")
    }

    @Test("a wrong code changes nothing live, so nothing is written, logged or signalled")
    func wrongCodeTouchesNothing() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let before = try await fixture.vault.load(accountUUID: fixture.target.accountUUID)

        await #expect(throws: ProviderAuthenticatorError.loginFailed) {
            try await fixture.service.reauthenticate(
                fixture.target,
                previousAccountUUID: fixture.active.accountUUID,
                enrolledProfiles: [fixture.active, fixture.target],
                now: fixture.now
            ) {
                throw ProviderAuthenticatorError.loginFailed
            }
        }
        #expect(await fixture.shared.writeCount == 0)
        #expect(await fixture.state.writeCount == 0)
        #expect(try await fixture.vault.load(accountUUID: fixture.target.accountUUID) == before)
        let captured = try await fixture.vault.load(accountUUID: fixture.active.accountUUID)
        #expect(string("claude_ai_oauth.accessToken", in: captured) == "active-access", "only the pre-sign-in capture")
        #expect(fixture.signal.signalCount == 0)
        #expect(try fixture.log.entries().isEmpty)
    }

    @Test("a standby reauth that signed the previous account in afresh keeps the fresh login")
    func keepsFreshPreviousLogin() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()

        await #expect(throws: ProviderAuthenticatorError.identityMismatch) {
            try await fixture.service.reauthenticate(
                fixture.target,
                previousAccountUUID: fixture.active.accountUUID,
                enrolledProfiles: [fixture.active, fixture.target],
                now: fixture.now
            ) {
                await Self.landSignIn(of: fixture.active, access: "active-fresh", in: fixture)
                throw ProviderAuthenticatorError.identityMismatch
            }
        }
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "active-fresh", "never overwritten with the older copy")
        #expect(await fixture.shared.writeCount == 0)
        #expect(try fixture.log.entries().isEmpty)
    }

    @Test("a login that changes again before the put-back is saved first, and the previous one goes back over it")
    func savesTheLoginItOverwrites() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()

        await #expect(throws: ProviderAuthenticatorError.identityMismatch) {
            try await fixture.service.reauthenticate(
                fixture.active,
                previousAccountUUID: fixture.active.accountUUID,
                enrolledProfiles: [fixture.active, fixture.target],
                now: fixture.now
            ) {
                await Self.landSignIn(of: fixture.target, access: "target-fresh", in: fixture)
                // Claude Code refreshes the landed login after the sign-in failed, before the
                // put-back reads it (the undo's retry comes first).
                await fixture.shared.setAfterRetry {
                    await Self.landSignIn(of: fixture.target, access: "target-newer", in: fixture)
                }
                throw ProviderAuthenticatorError.identityMismatch
            }
        }
        let saved = try await fixture.vault.load(accountUUID: fixture.target.accountUUID)
        #expect(string("claude_ai_oauth.accessToken", in: saved) == "target-newer", "the login overwritten is the one saved")
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "active-access")
    }

    @Test("a login that changes between the put-back's save and its write is left live, not overwritten")
    func leavesALoginThatChangedMidPutBack() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()

        await #expect(throws: ClaudeSwitchError.previousLoginNotRestored) {
            try await fixture.service.reauthenticate(
                fixture.active,
                previousAccountUUID: fixture.active.accountUUID,
                enrolledProfiles: [fixture.active, fixture.target],
                now: fixture.now
            ) {
                await Self.landSignIn(of: fixture.target, access: "target-fresh", in: fixture)
                // The put-back reads the landed login; Claude Code writes a newer one right after.
                await fixture.shared.setAfterRetry {
                    await fixture.shared.setAfterRead {
                        await Self.landSignIn(of: fixture.target, access: "target-newer", in: fixture)
                    }
                }
                throw ProviderAuthenticatorError.identityMismatch
            }
        }
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "target-newer", "the newer login is never overwritten unsaved")
        #expect(await fixture.shared.writeCount == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
        #expect(try fixture.log.entries().isEmpty)
    }

    @Test("a put-back whose write fails rolls back to what landed and says the previous login is not back")
    func putBackWriteFailsRollsBack() async throws {
        let fixture = try SwitchFixture(failSharedWriteNumbers: [1])
        defer { fixture.remove() }
        try await fixture.prepare()

        await #expect(throws: ClaudeSwitchError.previousLoginNotRestored) {
            try await fixture.service.reauthenticate(
                fixture.active,
                previousAccountUUID: fixture.active.accountUUID,
                enrolledProfiles: [fixture.active, fixture.target],
                now: fixture.now
            ) {
                await Self.landSignIn(of: fixture.target, access: "target-fresh", in: fixture)
                throw ProviderAuthenticatorError.identityMismatch
            }
        }
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "target-fresh")
        #expect(try ClaudeCredentialDocuments.activeAccountUUID(in: await fixture.state.read()) == fixture.target.accountUUID)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
        #expect(fixture.signal.signalCount == 0)
    }

    @Test("a put-back whose rollback fails too blocks switching, as a switch does")
    func putBackRollbackFailsBlocks() async throws {
        let fixture = try SwitchFixture(failSharedWriteNumbers: [1, 2])
        defer { fixture.remove() }
        try await fixture.prepare()

        await #expect(throws: ClaudeSwitchError.recoveryRequired) {
            try await fixture.service.reauthenticate(
                fixture.active,
                previousAccountUUID: fixture.active.accountUUID,
                enrolledProfiles: [fixture.active, fixture.target],
                now: fixture.now
            ) {
                await Self.landSignIn(of: fixture.target, access: "target-fresh", in: fixture)
                throw ProviderAuthenticatorError.identityMismatch
            }
        }
        #expect(FileManager.default.fileExists(atPath: fixture.journal.path), "the journal is left for recovery")
        await #expect(throws: ClaudeSwitchError.recoveryRequired) {
            try await fixture.service.switchAccount(to: fixture.target, enrolledProfiles: [fixture.active, fixture.target], reason: .manual, now: fixture.now)
        }
    }
}

private final class SignInProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var marked: Bool { lock.withLock { value } }
    func mark() { lock.withLock { value = true } }
}

/// Also used by the coordinator's end-to-end reauth test.
final class SwitchFixture: Sendable {
    let root: URL
    let journal: URL
    let active = ClaudeProfile(
        accountUUID: "aaaaaaaa-0000-4000-8000-000000000001",
        email: "active@example.com",
        keychainService: "legacy-active"
    )
    let target = ClaudeProfile(
        accountUUID: "bbbbbbbb-0000-4000-8000-000000000002",
        email: "target@example.com",
        keychainService: "legacy-target"
    )
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let vault: FileClaudeCredentialVault
    let shared: StubSharedClaudeCredentialStore
    let state: StubClaudeStateStore
    let api: SwitchStubClaudeAPI
    let signal: StubSessionSignal
    let log: ClaudeSwitchLog
    let service: ClaudeSwitchService
    private let targetCredential: Data

    init(
        targetExpiresAt: Int64? = nil,
        failStateWriteNumber: Int? = nil,
        failSharedWriteNumbers: Set<Int> = [],
        ignoreStateWriteNumbers: Set<Int> = [],
        ignoreSharedWriteNumbers: Set<Int> = [],
        signalFails: Bool = false
    ) throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        journal = root.appending(path: "switch-journal.json")
        vault = FileClaudeCredentialVault(directory: root.appending(path: "credentials"))
        shared = StubSharedClaudeCredentialStore(
            data: Data(#"{"claudeAiOauth":{"accessToken":"active-access","refreshToken":"active-refresh"},"mcpOAuth":{"marker":"keep-shared"}}"#.utf8),
            failingWriteNumbers: failSharedWriteNumbers,
            ignoredWriteNumbers: ignoreSharedWriteNumbers
        )
        state = StubClaudeStateStore(
            data: Data("""
            {"oauthAccount":{"accountUuid":"\(active.accountUUID)","emailAddress":"\(active.email)"},"preferences":{"marker":"keep-state"}}
            """.utf8),
            failingWriteNumber: failStateWriteNumber,
            ignoredWriteNumbers: ignoreStateWriteNumbers
        )
        api = SwitchStubClaudeAPI()
        signal = StubSessionSignal(fails: signalFails)
        log = ClaudeSwitchLog(path: root.appending(path: "switch-log.jsonl"))
        service = ClaudeSwitchService(
            vault: vault,
            sharedCredentials: shared,
            state: state,
            api: api,
            lockPath: root.appending(path: "switch.lock"),
            journalPath: journal,
            sessionSignal: signal,
            log: log,
            host: "test-host"
        )
        targetCredential = Data("""
            {"schema_version":1,"account_uuid":"\(target.accountUUID)","email":"\(target.email)","claude_ai_oauth":{"accessToken":"target-access","refreshToken":"target-refresh","expiresAt":\(targetExpiresAt.map(String.init) ?? "1900000000000")},"oauth_account":{"accountUuid":"\(target.accountUUID)","emailAddress":"\(target.email)"}}
            """.utf8)
    }

    func prepare() async throws {
        try await vault.save(targetCredential, accountUUID: target.accountUUID)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    /// Both accounts' vault files, byte for byte (nil when absent).
    func vaultCopies() async throws -> [Data?] {
        [
            try await vault.load(accountUUID: active.accountUUID),
            try await vault.load(accountUUID: target.accountUUID),
        ]
    }

    /// A Claude Code sign-in to the target lands right after Burn's next Keychain read.
    func signInLandsAfterKeychainRead() async {
        let state = state
        let shared = shared
        let target = target
        await shared.setAfterRead {
            await shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"signed-in-access","refreshToken":"signed-in-refresh"}}"#.utf8))
            await state.replace(Data("""
            {"oauthAccount":{"accountUuid":"\(target.accountUUID)","emailAddress":"\(target.email)"}}
            """.utf8))
        }
    }
}

actor StubSharedClaudeCredentialStore: ClaudeSharedCredentialStoring {
    private var data: Data
    private let failingWriteNumbers: Set<Int>
    private let ignoredWriteNumbers: Set<Int>
    private(set) var writeCount = 0
    private(set) var readCount = 0
    private(set) var checkReadCount = 0
    /// How many times Burn let the store read again after a failure.
    private(set) var retryCount = 0
    /// Reads throw while set, as an unreadable or deleted Keychain item does.
    private var readError: (any Error)?
    /// Runs once, after the next read has taken its value, where a peer can act.
    private var afterRead: (@Sendable () async -> Void)?

    init(data: Data, failingWriteNumbers: Set<Int>, ignoredWriteNumbers: Set<Int>) {
        self.data = data
        self.failingWriteNumbers = failingWriteNumbers
        self.ignoredWriteNumbers = ignoredWriteNumbers
    }

    func setAfterRead(_ hook: @escaping @Sendable () async -> Void) { afterRead = hook }

    /// Swaps the live login as a peer would, without counting as Burn's write.
    func replace(_ data: Data) { self.data = data }

    func failReads(_ error: (any Error)?) { readError = error }

    private var retryClearsReadError = false
    /// A retry clears a read failure, as the real store turned off over a Keychain that works
    /// again: the retried read succeeds.
    func setRetryClears() { retryClearsReadError = true }

    private var afterRetry: (@Sendable () async -> Void)?
    /// Runs once, at the next retry: between the reauth's identity check and its capture.
    func setAfterRetry(_ hook: @escaping @Sendable () async -> Void) { afterRetry = hook }

    func retryReads() async {
        retryCount += 1
        if retryClearsReadError { readError = nil }
        if let hook = afterRetry {
            afterRetry = nil
            await hook()
        }
    }

    func checkRead() async throws -> Data {
        checkReadCount += 1
        if let readError { throw readError }
        return data
    }

    func read() async throws -> Data {
        readCount += 1
        if let readError { throw readError }
        let value = data
        if let hook = afterRead {
            afterRead = nil
            await hook()
        }
        return value
    }

    func write(_ data: Data) throws {
        writeCount += 1
        if failingWriteNumbers.contains(writeCount) { throw StubFailure.expected }
        if ignoredWriteNumbers.contains(writeCount) { return }
        self.data = data
    }
}

actor StubClaudeStateStore: ClaudeStateStoring {
    private var data: Data
    private let failingWriteNumber: Int?
    private let ignoredWriteNumbers: Set<Int>
    private(set) var writeCount = 0

    init(data: Data, failingWriteNumber: Int?, ignoredWriteNumbers: Set<Int>) {
        self.data = data
        self.failingWriteNumber = failingWriteNumber
        self.ignoredWriteNumbers = ignoredWriteNumbers
    }

    private var readCount = 0
    private var failingReadNumbers: Set<Int> = []

    func failReads(_ numbers: Set<Int>) { failingReadNumbers = numbers }

    /// Rewrites the file as a peer would, without counting as Burn's write.
    func replace(_ data: Data) { self.data = data }

    func read() throws -> Data {
        readCount += 1
        if failingReadNumbers.contains(readCount) { throw StubFailure.expected }
        return data
    }

    func write(_ data: Data) throws {
        writeCount += 1
        if writeCount == failingWriteNumber { throw StubFailure.expected }
        if ignoredWriteNumbers.contains(writeCount) { return }
        self.data = data
    }
}

actor SwitchStubClaudeAPI: ClaudeUsageAPI {
    private var refreshed: ClaudeOAuthCredential?
    private var usageError: ProviderAPIError?
    private var refreshError: ProviderAPIError?
    private(set) var requestedUsageTokens: [String] = []
    private(set) var refreshCount = 0
    /// Runs once, while the next refresh is waiting on the network, where a peer can act.
    private var duringRefresh: (@Sendable () async -> Void)?

    func setRefreshed(_ value: ClaudeOAuthCredential) { refreshed = value }
    func setDuringRefresh(_ hook: @escaping @Sendable () async -> Void) { duringRefresh = hook }
    func setUsageError(_ value: ProviderAPIError) { usageError = value }
    func setRefreshError(_ value: ProviderAPIError) { refreshError = value }

    func usage(accessToken: String) throws -> ClaudeUsageSnapshot {
        requestedUsageTokens.append(accessToken)
        if let usageError { throw usageError }
        return ClaudeUsageSnapshot(fiveHour: nil, weekly: nil, fable: nil)
    }

    func refresh(_ credential: ClaudeOAuthCredential, now: Date) async throws -> ClaudeOAuthCredential {
        refreshCount += 1
        if let hook = duringRefresh {
            duringRefresh = nil
            await hook()
        }
        if let refreshError { throw refreshError }
        guard let refreshed else { throw StubFailure.expected }
        return refreshed
    }
}

final class StubSessionSignal: ClaudeSessionSignaling, @unchecked Sendable {
    private let lock = NSLock()
    private let fails: Bool
    private var count = 0

    init(fails: Bool) { self.fails = fails }

    var signalCount: Int { lock.withLock { count } }

    func credentialsChanged() throws {
        lock.withLock { count += 1 }
        if fails { throw StubFailure.expected }
    }
}

enum StubFailure: Error { case expected }

private func string(_ keyPath: String, in data: Data?) -> String? {
    guard
        let data,
        var value = try? JSONSerialization.jsonObject(with: data)
    else { return nil }
    for key in keyPath.split(separator: ".").map(String.init) {
        guard let object = value as? [String: Any], let next = object[key] else { return nil }
        value = next
    }
    return value as? String
}
