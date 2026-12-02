import Foundation
import Testing
@testable import UsageWatchCore
import UsageWatchModels

@Suite("Claude account service")
struct ClaudeAccountServiceTests {
    @Test("polls every profile and refreshes only expiring credentials")
    func pollsAndRefreshesProfiles() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(value: Data(
            #"{"claudeAiOauth":{"accessToken":"active-token","refreshToken":"active-refresh","expiresAt":1900000000000}}"#.utf8
        ))
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(
                #"{"schema_version":1,"account_uuid":"inactive","email":"inactive@example.com","claude_ai_oauth":{"accessToken":"old-token","refreshToken":"inactive-refresh","expiresAt":1},"oauth_account":{"accountUuid":"inactive","emailAddress":"inactive@example.com"}}"#.utf8
            ),
        ])
        let api = StubClaudeAPI(
            usageByToken: [
                "active-token": .init(
                    fiveHour: .init(utilization: 20, resetsAt: nil),
                    weekly: .init(utilization: 80, resetsAt: nil),
                    fable: nil
                ),
                "new-token": .init(
                    fiveHour: .init(utilization: 10, resetsAt: nil),
                    weekly: .init(utilization: 30, resetsAt: nil),
                    fable: nil
                ),
            ],
            refreshed: .init(
                accessToken: "new-token",
                refreshToken: "rotated-refresh",
                expiresAtMilliseconds: 1_900_000_000_000
            )
        )

        let accounts = await fixture.service(vault: vault, shared: shared, api: api).accounts(
            configuration: fixture.configuration,
            now: fixture.now
        )

        #expect(accounts.map(\.freshness) == [.fresh, .fresh])
        #expect(accounts.first?.isActive == true)
        #expect(accounts.last?.weekly?.utilization == 30)
        #expect(await shared.value == Data(
            #"{"claudeAiOauth":{"accessToken":"active-token","refreshToken":"active-refresh","expiresAt":1900000000000}}"#.utf8
        ))
        // The active profile's own read, and the guard's check before the standby refresh.
        #expect(await shared.readCount == 2)
        #expect(await shared.checkReadCount == 1)
        #expect(await shared.writeCount == 0)
        #expect(await vault.writes == ["inactive"])
        #expect(await api.refreshedTokens == ["old-token"])
    }

    @Test("never refreshes the live login, so it cannot race Claude Code and revoke it")
    func neverRefreshesActiveCredential() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(value: Data(
            #"{"claudeAiOauth":{"accessToken":"active-token","refreshToken":"active-refresh","expiresAt":1}}"#.utf8
        ))
        let api = StubClaudeAPI(refreshed: .init(
            accessToken: "new-token",
            refreshToken: "rotated-refresh",
            expiresAtMilliseconds: 1_900_000_000_000
        ))

        let accounts = await fixture.service(
            vault: MemoryClaudeCredentialVault(values: [:]),
            shared: shared,
            api: api
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.first { $0.accountUUID == "active" }?.freshness == .unavailable)
        #expect(await api.refreshedTokens.isEmpty)
        #expect(await shared.writeCount == 0)
    }

    @Test("matches the live login whatever the UUID case, so its vault twin is never refreshed")
    func matchesLiveLoginAcrossUUIDCase() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        // The state names the live login in upper case and with an email no profile has, so only
        // a case-insensitive UUID match can tell it apart from its vault copy.
        try Data(#"{"oauthAccount":{"accountUuid":"ACTIVE","emailAddress":"renamed@example.com"}}"#.utf8)
            .write(to: fixture.state)
        let expiring = #"{"claudeAiOauth":{"accessToken":"active-token","refreshToken":"active-refresh","expiresAt":1}}"#
        let shared = MemorySharedCredentialStore(value: Data(expiring.utf8))
        let api = StubClaudeAPI(refreshed: .init(
            accessToken: "new-token",
            refreshToken: "rotated-refresh",
            expiresAtMilliseconds: 1_900_000_000_000
        ))

        let accounts = await fixture.service(
            vault: MemoryClaudeCredentialVault(values: [
                "active": Data(expiring.replacingOccurrences(of: "claudeAiOauth", with: "claude_ai_oauth").utf8),
            ]),
            shared: shared,
            api: api
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.first { $0.accountUUID == "active" }?.isActive == true)
        #expect(await api.refreshedTokens.isEmpty)
    }

    @Test("a token refused outright marks the sign-in rejected, live or not")
    func unauthorizedUsageIsRejected() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(value: Data(
            #"{"claudeAiOauth":{"accessToken":"active-token","refreshToken":"r","expiresAt":1900000000000}}"#.utf8
        ))
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"inactive-token","refreshToken":"r","expiresAt":1900000000000}}"#.utf8),
        ])

        let accounts = await fixture.service(
            vault: vault,
            shared: shared,
            api: StubClaudeAPI(usageError: .httpStatus(401))
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.map(\.freshness) == [.rejected, .rejected])
    }

    @Test("rate limiting or an outage on the usage read is not a dead sign-in", arguments: [429, 500, 503])
    func transientUsageFailureIsNotRejected(status: Int) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(value: Data(
            #"{"claudeAiOauth":{"accessToken":"active-token","refreshToken":"r","expiresAt":1900000000000}}"#.utf8
        ))
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"inactive-token","refreshToken":"r","expiresAt":1900000000000}}"#.utf8),
        ])

        let accounts = await fixture.service(
            vault: vault,
            shared: shared,
            api: StubClaudeAPI(usageError: .httpStatus(status))
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.map(\.freshness) == [.unavailable, .unavailable])
    }

    @Test("uses the last successful snapshot when a later poll fails")
    func fallsBackToStaleSnapshot() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(value: Data(
            #"{"claudeAiOauth":{"accessToken":"active-token","refreshToken":"refresh"}}"#.utf8
        ))
        let vault = MemoryClaudeCredentialVault(values: [:])
        let successfulAPI = StubClaudeAPI(usageByToken: [
            "active-token": .init(
                fiveHour: .init(utilization: 42, resetsAt: nil),
                weekly: nil,
                fable: nil
            ),
        ])
        _ = await fixture.service(vault: vault, shared: shared, api: successfulAPI).accounts(
            configuration: fixture.configuration,
            now: fixture.now
        )

        let accounts = await fixture.service(
            vault: vault,
            shared: shared,
            api: StubClaudeAPI()
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.first?.freshness == .stale)
        #expect(accounts.first?.fiveHour?.utilization == 42)
    }

    @Test("a refresh token the server rejects asks for a new sign-in")
    func rejectedRefreshNeedsReauthentication() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(value: liveKeychain)
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"old","refreshToken":"superseded","expiresAt":1}}"#.utf8),
        ])

        let accounts = await fixture.service(
            vault: vault,
            shared: shared,
            api: StubClaudeAPI(refreshError: .invalidGrant)
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.first { $0.accountUUID == "inactive" }?.freshness == .rejected)
        #expect(await vault.writes.isEmpty)
    }

    @Test("a vault copy that cannot be read is malformed, not stale, even with cached numbers", arguments: [
        #"{"claude_ai_oauth":{"accessToken":"live"}}"#,
        "not json",
    ])
    func brokenVaultCopyIsMalformed(broken: String) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(value: Data())
        _ = await fixture.service(
            vault: MemoryClaudeCredentialVault(values: [
                "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"live","refreshToken":"refresh"}}"#.utf8),
            ]),
            shared: shared,
            api: StubClaudeAPI(usageByToken: [
                "live": .init(fiveHour: .init(utilization: 42, resetsAt: nil), weekly: nil, fable: nil),
            ])
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        let accounts = await fixture.service(
            vault: MemoryClaudeCredentialVault(values: ["inactive": Data(broken.utf8)]),
            shared: shared,
            api: StubClaudeAPI()
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        let inactive = accounts.first { $0.accountUUID == "inactive" }
        #expect(inactive?.freshness == .malformed)
        #expect(inactive?.fiveHour?.utilization == 42)
    }

    @Test("a missing vault copy is malformed, not stale, even with cached numbers")
    func missingVaultCopyIsMalformed() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(value: Data())
        _ = await fixture.service(
            vault: MemoryClaudeCredentialVault(values: [
                "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"live","refreshToken":"refresh"}}"#.utf8),
            ]),
            shared: shared,
            api: StubClaudeAPI(usageByToken: [
                "live": .init(fiveHour: .init(utilization: 42, resetsAt: nil), weekly: nil, fable: nil),
            ])
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        let accounts = await fixture.service(
            vault: MemoryClaudeCredentialVault(values: [:]),
            shared: shared,
            api: StubClaudeAPI()
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        let inactive = accounts.first { $0.accountUUID == "inactive" }
        #expect(inactive?.freshness == .malformed)
        #expect(inactive?.fiveHour?.utilization == 42)
    }

    @Test(
        "a copy the file store rejects is never picked; the next account is, with no loop back",
        arguments: [false, true]
    )
    func fileStoreRejectedCopyIsNeverPicked(nextIsPaidFallback: Bool) async throws {
        let active = "11111111-1111-4111-8111-111111111111"
        let broken = "22222222-2222-4222-8222-222222222222"
        let next = "33333333-3333-4333-8333-333333333333"
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "credentials/claude", directoryHint: .isDirectory)
        let vault = FileClaudeCredentialVault(directory: directory)
        let state = root.appending(path: ".claude.json")
        let configuration = try UsageWatchConfiguration.decode(Data(
            #"{"claude_profiles":[{"account_uuid":"\#(active)","email":"active@example.com","keychain_service":"a"},{"account_uuid":"\#(broken)","email":"broken@example.com","keychain_service":"b"},{"account_uuid":"\#(next)","email":"next@example.com","keychain_service":"n"}]}"#.utf8
        ))
        let paidFallback = nextIsPaidFallback ? next : nil
        let thresholds = ClaudeThresholds(fiveHour: 97, weekly: 97)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func signIn(_ uuid: String) throws {
            try Data(#"{"oauthAccount":{"accountUuid":"\#(uuid)","emailAddress":"x@example.com"}}"#.utf8)
                .write(to: state)
        }
        func service(_ shared: MemorySharedCredentialStore, _ usage: [String: Double]) -> ClaudeAccountService {
            ClaudeAccountService(
                vault: vault,
                sharedCredentials: shared,
                api: StubClaudeAPI(usageByToken: usage.mapValues {
                    .init(fiveHour: .init(utilization: $0, resetsAt: nil), weekly: nil, fable: nil)
                }),
                statePath: state,
                cachePath: root.appending(path: "cache.json"),
                lockPath: root.appending(path: "switch.lock")
            )
        }
        try await vault.save(vaultCredential(uuid: broken, token: "broken"), accountUUID: broken)
        try await vault.save(vaultCredential(uuid: next, token: "next"), accountUUID: next)
        try signIn(active)
        let activeLogin = MemorySharedCredentialStore(
            value: Data(#"{"claudeAiOauth":{"accessToken":"active","refreshToken":"r"}}"#.utf8)
        )

        // A healthy poll caches the broken account as the emptiest, then its copy goes bad on disk.
        _ = await service(activeLogin, ["active": 99, "broken": 0, "next": 50])
            .accounts(configuration: configuration, now: now)
        try Data("not json".utf8).write(to: directory.appending(path: "\(broken).json"))

        let full = await service(activeLogin, ["active": 99, "next": 50])
            .accounts(configuration: configuration, now: now)
        #expect(full.first { $0.accountUUID == broken }?.freshness == .malformed)
        #expect(full.first { $0.accountUUID == broken }?.fiveHour?.utilization == 0)
        let first = ClaudeAccountSelector.select(
            accounts: full,
            thresholds: thresholds,
            paidFallbackAccountUUID: paidFallback,
            now: now
        )
        #expect(first.recommendation?.accountUUID == next)
        #expect(first.isPaidFallback == nextIsPaidFallback)

        // After the switch the new account fills up too. The broken copy is the only one with
        // cached room, and it must still never be picked.
        try signIn(next)
        let nextLogin = MemorySharedCredentialStore(
            value: Data(#"{"claudeAiOauth":{"accessToken":"next","refreshToken":"r"}}"#.utf8)
        )
        let later = now.addingTimeInterval(300)
        let afterSwitch = await service(nextLogin, ["active": 99, "next": 99])
            .accounts(configuration: configuration, now: later)
        #expect(afterSwitch.first { $0.accountUUID == broken }?.freshness == .malformed)
        let second = ClaudeAccountSelector.select(
            accounts: afterSwitch,
            thresholds: thresholds,
            paidFallbackAccountUUID: paidFallback,
            activeSince: now,
            now: later
        )
        #expect(second.recommendation == nil)
    }

    @Test("a copy the file store cannot read at all is malformed, not stale, even with cached numbers")
    func unreadableFileStoreCopyIsMalformed() async throws {
        let active = "11111111-1111-4111-8111-111111111111"
        let inactive = "22222222-2222-4222-8222-222222222222"
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "credentials/claude", directoryHint: .isDirectory)
        let vault = FileClaudeCredentialVault(directory: directory)
        let state = root.appending(path: ".claude.json")
        try Data(#"{"oauthAccount":{"accountUuid":"\#(active)"}}"#.utf8).write(to: state)
        let configuration = try UsageWatchConfiguration.decode(Data(
            #"{"claude_profiles":[{"account_uuid":"\#(active)","email":"active@example.com","keychain_service":"a"},{"account_uuid":"\#(inactive)","email":"inactive@example.com","keychain_service":"i"}]}"#.utf8
        ))
        let shared = MemorySharedCredentialStore(
            value: Data(#"{"claudeAiOauth":{"accessToken":"active","refreshToken":"r"}}"#.utf8)
        )
        func service(_ usage: [String: Double]) -> ClaudeAccountService {
            ClaudeAccountService(
                vault: vault,
                sharedCredentials: shared,
                api: StubClaudeAPI(usageByToken: usage.mapValues {
                    .init(fiveHour: .init(utilization: $0, resetsAt: nil), weekly: nil, fable: nil)
                }),
                statePath: state,
                cachePath: root.appending(path: "cache.json"),
                lockPath: root.appending(path: "switch.lock")
            )
        }
        try await vault.save(vaultCredential(uuid: inactive, token: "inactive"), accountUUID: inactive)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        _ = await service(["active": 99, "inactive": 0]).accounts(configuration: configuration, now: now)

        // A directory where the copy should be: the read itself fails, before any validation.
        let copy = directory.appending(path: "\(inactive).json")
        try FileManager.default.removeItem(at: copy)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: false)

        let accounts = await service(["active": 99]).accounts(configuration: configuration, now: now)
        let broken = accounts.first { $0.accountUUID == inactive }
        #expect(broken?.freshness == .malformed)
        #expect(broken?.fiveHour?.utilization == 0)
        #expect(ClaudeAccountSelector.select(
            accounts: accounts,
            thresholds: ClaudeThresholds(fiveHour: 97, weekly: 97),
            now: now
        ).recommendation == nil)
    }

    @Test("a rejected sign-in keeps the last numbers on screen")
    func rejectedRefreshKeepsCachedUsage() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(value: liveKeychain)
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"live","refreshToken":"refresh"}}"#.utf8),
        ])
        _ = await fixture.service(
            vault: vault,
            shared: shared,
            api: StubClaudeAPI(usageByToken: [
                "live": .init(fiveHour: .init(utilization: 42, resetsAt: nil), weekly: nil, fable: nil),
            ])
        ).accounts(configuration: fixture.configuration, now: fixture.now)
        await vault.save(
            Data(#"{"claude_ai_oauth":{"accessToken":"live","refreshToken":"superseded","expiresAt":1}}"#.utf8),
            accountUUID: "inactive"
        )

        let accounts = await fixture.service(
            vault: vault,
            shared: shared,
            api: StubClaudeAPI(refreshError: .invalidGrant)
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        let inactive = accounts.first { $0.accountUUID == "inactive" }
        #expect(inactive?.freshness == .rejected)
        #expect(inactive?.fiveHour?.utilization == 42)
    }

    @Test("a refresh outage or bad request is not treated as a dead sign-in", arguments: [400, 401, 429, 500, 503])
    func transientRefreshFailureIsNotRejected(status: Int) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(value: liveKeychain)
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"old","refreshToken":"refresh","expiresAt":1}}"#.utf8),
        ])

        let accounts = await fixture.service(
            vault: vault,
            shared: shared,
            api: StubClaudeAPI(refreshError: ProviderAPIError.httpStatus(status))
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.first { $0.accountUUID == "inactive" }?.freshness == .unavailable)
    }

    @Test("an expiring live login is left to Claude Code and never marked rejected")
    func activeRefreshRejectionIsNotRejected() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(value: Data(
            #"{"claudeAiOauth":{"accessToken":"old","refreshToken":"superseded","expiresAt":1}}"#.utf8
        ))
        let vault = MemoryClaudeCredentialVault(values: [:])

        let api = StubClaudeAPI(refreshError: .invalidGrant)
        let accounts = await fixture.service(
            vault: vault,
            shared: shared,
            api: api
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.first { $0.accountUUID == "active" }?.freshness == .unavailable)
        #expect(await api.refreshedTokens.isEmpty)
    }

    @Test("nothing is marked rejected while the active account is unknown", arguments: [
        "{}",
        #"{"oauthAccount":{"accountUuid":"","emailAddress":""}}"#,
    ])
    func unknownActiveIdentityIsNotRejected(state: String) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        try Data(state.utf8).write(to: fixture.state)
        let shared = MemorySharedCredentialStore(value: Data())
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"old","refreshToken":"superseded","expiresAt":1}}"#.utf8),
        ])

        let api = StubClaudeAPI(refreshError: .invalidGrant)
        let accounts = await fixture.service(
            vault: vault,
            shared: shared,
            api: api
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.first { $0.accountUUID == "inactive" }?.freshness == .unavailable)
        // Any vault copy could be the live login's superseded twin, so none is refreshed.
        #expect(await api.refreshedTokens.isEmpty)
    }

    @Test("a refresh that fails without an HTTP status is not treated as a dead sign-in")
    func nonHTTPRefreshFailureIsNotRejected() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(value: liveKeychain)
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"old","refreshToken":"refresh","expiresAt":1}}"#.utf8),
        ])

        let accounts = await fixture.service(
            vault: vault,
            shared: shared,
            api: StubClaudeAPI(refreshError: .invalidCredential)
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.first { $0.accountUUID == "inactive" }?.freshness == .unavailable)
    }

    @Test("an unknown freshness decodes as stale so older viewers keep working")
    func unknownFreshnessDecodesAsStale() throws {
        let decoded = try JSONDecoder().decode([UsageFreshness].self, from: Data(#"["fresh","rejected","future-state"]"#.utf8))
        #expect(decoded == [.fresh, .rejected, .stale])
    }

    @Test(
        "never refreshes a vault copy holding a live Keychain token, whatever its label",
        arguments: [
            // Split login, no journal: `.claude.json` names active, the Keychain holds inactive's
            // login, and inactive's vault copy is that same login.
            (#"{"accessToken":"standby-token","refreshToken":"standby-refresh","expiresAt":1}"#,
             #"{"accessToken":"standby-token","refreshToken":"standby-refresh","expiresAt":1}"#),
            // Mislabeled copy: the live login (active's) filed under inactive's name.
            (#"{"accessToken":"active-token","refreshToken":"active-refresh","expiresAt":1900000000000}"#,
             #"{"accessToken":"active-token","refreshToken":"active-refresh","expiresAt":1}"#),
            // Only the access token matches.
            (#"{"accessToken":"shared-token","refreshToken":"live-refresh","expiresAt":1900000000000}"#,
             #"{"accessToken":"shared-token","refreshToken":"copy-refresh","expiresAt":1}"#),
            // Only the refresh token matches.
            (#"{"accessToken":"live-token","refreshToken":"shared-refresh","expiresAt":1900000000000}"#,
             #"{"accessToken":"copy-token","refreshToken":"shared-refresh","expiresAt":1}"#),
            // A partial Keychain document holding only the refresh token.
            (#"{"refreshToken":"shared-refresh"}"#,
             #"{"accessToken":"copy-token","refreshToken":"shared-refresh","expiresAt":1}"#),
        ]
    )
    func neverRefreshesCopyHoldingLiveToken(live: String, copy: String) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let keychain = Data(#"{"claudeAiOauth":\#(live)}"#.utf8)
        let shared = MemorySharedCredentialStore(value: keychain)
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":\#(copy)}"#.utf8),
        ])
        let api = StubClaudeAPI(refreshed: .init(
            accessToken: "new-token",
            refreshToken: "rotated-refresh",
            expiresAtMilliseconds: 1_900_000_000_000
        ))

        let accounts = await fixture.service(vault: vault, shared: shared, api: api)
            .accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.first { $0.accountUUID == "inactive" }?.freshness == .unavailable)
        #expect(await api.refreshedTokens.isEmpty)
        #expect(await vault.writes.isEmpty)
        #expect(await shared.writeCount == 0)
        #expect(await shared.value == keychain)
    }

    @Test("no standby refresh while the Keychain cannot be read or names no token", arguments: [
        nil,
        "",
        "not json",
        "{}",
        #"{"claudeAiOauth":{}}"#,
        #"{"claudeAiOauth":{"accessToken":"","refreshToken":""}}"#,
    ])
    func unreadableKeychainBlocksStandbyRefresh(keychain: String?) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(
            value: Data((keychain ?? "").utf8),
            readFails: keychain == nil
        )
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"old","refreshToken":"refresh","expiresAt":1}}"#.utf8),
        ])
        let api = StubClaudeAPI(refreshed: .init(
            accessToken: "new-token",
            refreshToken: "rotated-refresh",
            expiresAtMilliseconds: 1_900_000_000_000
        ))

        let accounts = await fixture.service(vault: vault, shared: shared, api: api)
            .accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.first { $0.accountUUID == "inactive" }?.freshness == .unavailable)
        #expect(await api.refreshedTokens.isEmpty)
        #expect(await vault.writes.isEmpty)
    }

    @Test("no standby refresh when the live login changes during the poll")
    func liveLoginChangedDuringPollBlocksRefresh() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let configuration = try UsageWatchConfiguration.decode(Data(
            #"{"claude_profiles":[{"account_uuid":"active","email":"active@example.com","keychain_service":"claude-plan-watch:claude:active"},{"account_uuid":"inactive","email":"inactive@example.com","keychain_service":"claude-plan-watch:claude:inactive"},{"account_uuid":"third","email":"third@example.com","keychain_service":"claude-plan-watch:claude:third"}]}"#.utf8
        ))
        // Reads: the active profile, the first guard check, then (renewed by Claude Code) the second.
        let shared = MemorySharedCredentialStore(value: liveKeychain, laterValue: Data(
            #"{"claudeAiOauth":{"accessToken":"renewed-token","refreshToken":"renewed-refresh","expiresAt":1900000000000}}"#.utf8
        ), changesAfterRead: 2)
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"old","refreshToken":"refresh","expiresAt":1}}"#.utf8),
            "third": Data(#"{"claude_ai_oauth":{"accessToken":"third-old","refreshToken":"third-refresh","expiresAt":1}}"#.utf8),
        ])
        let api = StubClaudeAPI(refreshed: .init(
            accessToken: "new-token",
            refreshToken: "rotated-refresh",
            expiresAtMilliseconds: 1_900_000_000_000
        ))

        let accounts = await fixture.service(vault: vault, shared: shared, api: api)
            .accounts(configuration: configuration, now: fixture.now)

        #expect(await shared.readCount == 3)
        #expect(await api.refreshedTokens == ["old"])
        #expect(await vault.writes == ["inactive"])
        #expect(accounts.first { $0.accountUUID == "third" }?.freshness == .unavailable)
    }

    @Test("no standby refresh when `.claude.json` changes during the poll")
    func identityChangedDuringPollBlocksRefresh() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let state = fixture.state
        // A peer switch rewrites `.claude.json` while the poll is between reads.
        let shared = MemorySharedCredentialStore(value: liveKeychain, onLaterRead: {
            try? Data(#"{"oauthAccount":{"accountUuid":"inactive","emailAddress":"inactive@example.com"}}"#.utf8)
                .write(to: state)
        })
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"old","refreshToken":"refresh","expiresAt":1}}"#.utf8),
        ])
        let api = StubClaudeAPI(refreshed: .init(
            accessToken: "new-token",
            refreshToken: "rotated-refresh",
            expiresAtMilliseconds: 1_900_000_000_000
        ))

        _ = await fixture.service(vault: vault, shared: shared, api: api)
            .accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(await api.refreshedTokens.isEmpty)
        #expect(await vault.writes.isEmpty)
    }

    @Test("a copy the guard refuses keeps its numbers but is never a switch target")
    func guardRefusedCopyIsNotSwitchTarget() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(value: liveKeychain)
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"inactive-token","refreshToken":"inactive-refresh","expiresAt":1900000000000}}"#.utf8),
        ])
        let api = StubClaudeAPI(usageByToken: [
            "active-token": .init(fiveHour: .init(utilization: 99, resetsAt: nil), weekly: .init(utilization: 10, resetsAt: nil), fable: nil),
            "inactive-token": .init(fiveHour: .init(utilization: 5, resetsAt: nil), weekly: .init(utilization: 5, resetsAt: nil), fable: nil),
        ])
        _ = await fixture.service(vault: vault, shared: shared, api: api)
            .accounts(configuration: fixture.configuration, now: fixture.now)
        // The copy now shares the live access token, with a refresh token that may be revoked.
        // Main would refresh it, see it rejected and never pick it.
        await vault.save(
            Data(#"{"claude_ai_oauth":{"accessToken":"active-token","refreshToken":"dead-refresh","expiresAt":1}}"#.utf8),
            accountUUID: "inactive"
        )

        let accounts = await fixture.service(vault: vault, shared: shared, api: api)
            .accounts(configuration: fixture.configuration, now: fixture.now)

        let inactive = accounts.first { $0.accountUUID == "inactive" }
        #expect(inactive?.freshness == .unavailable)
        #expect(inactive?.fiveHour?.utilization == 5)
        #expect(await api.refreshedTokens.isEmpty)
        let outcome = ClaudeAccountSelector.select(
            accounts: accounts,
            thresholds: ClaudeThresholds(fiveHour: 90, weekly: 90),
            now: fixture.now
        )
        #expect(outcome.recommendation == nil)
    }

    @Test("a guard check that times out leaves the Keychain usable for the active read and later polls")
    func guardCheckFailureIsScopedToThePoll() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        // Call 1 is the active read; call 2, the guard's check, times out.
        let runner = TimesOutOnceRunner(output: liveKeychain, failingCall: 2)
        let shared = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"old","refreshToken":"refresh","expiresAt":1}}"#.utf8),
        ])
        let usage = ClaudeUsageSnapshot(fiveHour: .init(utilization: 20, resetsAt: nil), weekly: nil, fable: nil)
        let api = StubClaudeAPI(
            usageByToken: ["active-token": usage, "new-token": usage],
            refreshed: .init(accessToken: "new-token", refreshToken: "rotated", expiresAtMilliseconds: 1_900_000_000_000)
        )
        let service = ClaudeAccountService(
            vault: vault,
            sharedCredentials: shared,
            api: api,
            statePath: fixture.state,
            cachePath: fixture.cache,
            lockPath: fixture.directory.appending(path: "switch.lock")
        )

        // The guard's check times out: no standby refresh, but the store is not turned off.
        let first = await service.accounts(configuration: fixture.configuration, now: fixture.now)
        #expect(first.first { $0.accountUUID == "active" }?.freshness == .fresh)
        #expect(await api.refreshedTokens.isEmpty)
        // The next poll checks again and refreshes the standby copy.
        let second = await service.accounts(configuration: fixture.configuration, now: fixture.now)
        #expect(second.first { $0.accountUUID == "active" }?.freshness == .fresh)
        #expect(await api.refreshedTokens == ["old"])
    }

    @Test("a shared store already off refreshes an independent standby copy as main does")
    func storeOffFallsBackToMain() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        // Call 1, the active read, times out and turns the store off until restart.
        let runner = TimesOutOnceRunner(output: liveKeychain, failingCall: 1)
        let shared = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"old","refreshToken":"refresh","expiresAt":1}}"#.utf8),
        ])
        let usage = ClaudeUsageSnapshot(fiveHour: .init(utilization: 20, resetsAt: nil), weekly: nil, fable: nil)
        let api = StubClaudeAPI(
            usageByToken: ["new-token": usage],
            refreshed: .init(accessToken: "new-token", refreshToken: "rotated", expiresAtMilliseconds: 1_900_000_000_000)
        )
        let service = ClaudeAccountService(
            vault: vault,
            sharedCredentials: shared,
            api: api,
            statePath: fixture.state,
            cachePath: fixture.cache,
            lockPath: fixture.directory.appending(path: "switch.lock")
        )

        let accounts = await service.accounts(configuration: fixture.configuration, now: fixture.now)
        #expect(accounts.first { $0.accountUUID == "inactive" }?.freshness == .fresh)
        #expect(await api.refreshedTokens == ["old"])
        #expect(await vault.writes == ["inactive"])
        // No retry and no prompt: the Keychain is not asked again once the store is off.
        #expect(await runner.calls == 1)
    }

    @Test("the active profile reads the Keychain fresh, not the guard's earlier snapshot")
    func activeReadIsFresh() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        // The expiring standby comes first, so the guard reads the Keychain before the active
        // profile does. Claude Code renews the live login in between; the old token is refused.
        let configuration = try UsageWatchConfiguration.decode(Data(
            #"{"claude_profiles":[{"account_uuid":"inactive","email":"inactive@example.com","keychain_service":"claude-plan-watch:claude:inactive"},{"account_uuid":"active","email":"active@example.com","keychain_service":"claude-plan-watch:claude:active"}]}"#.utf8
        ))
        let shared = MemorySharedCredentialStore(
            value: Data(#"{"claudeAiOauth":{"accessToken":"expired-token","refreshToken":"old-refresh","expiresAt":1900000000000}}"#.utf8),
            laterValue: liveKeychain
        )
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"inactive-token","refreshToken":"inactive-refresh","expiresAt":1}}"#.utf8),
        ])
        let usage = ClaudeUsageSnapshot(fiveHour: .init(utilization: 20, resetsAt: nil), weekly: nil, fable: nil)
        let api = StubClaudeAPI(
            usageByToken: ["active-token": usage, "inactive-token": usage],
            rejectedTokens: ["expired-token"]
        )

        let accounts = await fixture.service(vault: vault, shared: shared, api: api)
            .accounts(configuration: configuration, now: fixture.now)

        #expect(await shared.checkReadCount == 1)
        // A 401 on the stale snapshot would read as rejected and switch away from a healthy login.
        #expect(accounts.first { $0.accountUUID == "active" }?.freshness == .fresh)
    }

    @Test("a guard-refused paid fallback is no target and never asks for a new sign-in")
    func guardRefusedPaidFallbackIsNotReauth() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(value: liveKeychain)
        // The paid fallback's copy shares the live access token, so the guard refuses it.
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"active-token","refreshToken":"paid-refresh","expiresAt":1}}"#.utf8),
        ])
        let api = StubClaudeAPI(usageByToken: [
            "active-token": .init(fiveHour: .init(utilization: 99, resetsAt: nil), weekly: .init(utilization: 10, resetsAt: nil), fable: nil),
        ])

        let accounts = await fixture.service(vault: vault, shared: shared, api: api)
            .accounts(configuration: fixture.configuration, now: fixture.now)

        let paid = accounts.first { $0.accountUUID == "inactive" }
        #expect(paid?.freshness == .unavailable)
        let outcome = ClaudeAccountSelector.select(
            accounts: accounts,
            thresholds: ClaudeThresholds(fiveHour: 90, weekly: 90),
            paidFallbackAccountUUID: "inactive",
            now: fixture.now
        )
        #expect(outcome.recommendation == nil)
        // "Could not be verified", not "needs to be reauthenticated": no reauth decision or alert.
        #expect(outcome == .paidFallbackUnavailable)
    }

    @Test("no guard Keychain read when no standby copy needs a refresh")
    func noGuardReadWithoutExpiringStandby() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(value: liveKeychain)
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"inactive-token","refreshToken":"inactive-refresh","expiresAt":1900000000000}}"#.utf8),
        ])

        _ = await fixture.service(vault: vault, shared: shared, api: StubClaudeAPI())
            .accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(await shared.checkReadCount == 0)
        #expect(await shared.readCount == 1)
    }

    @Test("takes no guard snapshot when every profile is the live login")
    func noSnapshotWithoutStandbyProfiles() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(value: liveKeychain)
        let configuration = try UsageWatchConfiguration.decode(Data(
            #"{"claude_profiles":[{"account_uuid":"active","email":"active@example.com","keychain_service":"claude-plan-watch:claude:active"}]}"#.utf8
        ))

        _ = await fixture.service(
            vault: MemoryClaudeCredentialVault(values: [:]),
            shared: shared,
            api: StubClaudeAPI()
        ).accounts(configuration: configuration, now: fixture.now)

        #expect(await shared.checkReadCount == 0)
        #expect(await shared.readCount == 1)
    }

    @Test("reads the live identity under the switch lock, so a peer swap just before it cannot fool the poll")
    func readsActiveIdentityUnderLock() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = MemorySharedCredentialStore(value: liveKeychain)
        // Inactive's vault copy is expiring, so the poll would refresh it if it took it for a standby.
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"old-token","refreshToken":"inactive-refresh","expiresAt":1}}"#.utf8),
        ])
        let usage = ClaudeUsageSnapshot(
            fiveHour: .init(utilization: 10, resetsAt: nil),
            weekly: .init(utilization: 30, resetsAt: nil),
            fable: nil
        )
        let api = StubClaudeAPI(
            usageByToken: ["inactive-live-token": usage, "new-token": usage],
            refreshed: .init(accessToken: "new-token", refreshToken: "rotated", expiresAtMilliseconds: 1_900_000_000_000)
        )
        let statePath = fixture.state
        // A peer switch to inactive lands after the poll starts and before it takes the lock.
        let service = ClaudeAccountService(
            vault: vault,
            sharedCredentials: shared,
            api: api,
            statePath: fixture.state,
            cachePath: fixture.cache,
            lockPath: fixture.directory.appending(path: "switch.lock"),
            beforeLock: {
                try? Data(#"{"oauthAccount":{"accountUuid":"inactive","emailAddress":"inactive@example.com"}}"#.utf8)
                    .write(to: statePath)
                await shared.replace(Data(
                    #"{"claudeAiOauth":{"accessToken":"inactive-live-token","refreshToken":"inactive-live-refresh","expiresAt":1900000000000}}"#.utf8
                ))
            }
        )

        let accounts = await service.accounts(configuration: fixture.configuration, now: fixture.now)
        let inactive = accounts.first { $0.accountUUID == "inactive" }
        let active = accounts.first { $0.accountUUID == "active" }

        // Refreshing the live login's vault twin would rotate the token Claude Code holds.
        #expect(await api.refreshedTokens.isEmpty)
        #expect(await vault.writes.isEmpty)
        // The live login's usage lands on the account that is live, not on the one before the swap.
        #expect(inactive?.isActive == true)
        #expect(inactive?.freshness == .fresh)
        #expect(inactive?.fiveHour?.utilization == 10)
        #expect(active?.isActive == false)
        #expect(active?.fiveHour == nil)
    }

    @Test("does not read credentials while a switch owns the shared lock")
    func skipsCredentialReadsDuringSwitch() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let lock = try ApplicationLock.acquire(at: fixture.directory.appending(path: "switch.lock"))
        defer { lock.release() }
        let shared = MemorySharedCredentialStore(value: Data())
        let vault = MemoryClaudeCredentialVault(values: [:])

        let accounts = await fixture.service(
            vault: vault,
            shared: shared,
            api: StubClaudeAPI()
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.allSatisfy { $0.freshness == .unavailable })
        #expect(await shared.readCount == 0)
    }
}

private final class ClaudeServiceFixture {
    let directory: URL
    let state: URL
    let cache: URL
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let configuration: UsageWatchConfiguration

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        state = directory.appending(path: ".claude.json")
        cache = directory.appending(path: "cache.json")
        try Data(
            #"{"oauthAccount":{"accountUuid":"active","emailAddress":"active@example.com"}}"#.utf8
        ).write(to: state)
        configuration = try UsageWatchConfiguration.decode(Data(
            #"{"claude_profiles":[{"account_uuid":"active","email":"active@example.com","keychain_service":"claude-plan-watch:claude:active"},{"account_uuid":"inactive","email":"inactive@example.com","keychain_service":"claude-plan-watch:claude:inactive"}]}"#.utf8
        ))
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    func service(
        vault: MemoryClaudeCredentialVault,
        shared: MemorySharedCredentialStore,
        api: StubClaudeAPI
    ) -> ClaudeAccountService {
        ClaudeAccountService(
            vault: vault,
            sharedCredentials: shared,
            api: api,
            statePath: state,
            cachePath: cache,
            lockPath: directory.appending(path: "switch.lock")
        )
    }
}

private actor MemoryClaudeCredentialVault: ClaudeCredentialVault {
    private var values: [String: Data]
    private(set) var writes: [String] = []

    init(values: [String: Data]) {
        self.values = values
    }

    func load(accountUUID: String) -> Data? {
        values[accountUUID]
    }

    func save(_ credential: Data, accountUUID: String) {
        writes.append(accountUUID)
        values[accountUUID] = credential
    }
}

private actor MemorySharedCredentialStore: ClaudeSharedCredentialStoring {
    private(set) var value: Data
    private(set) var readCount = 0
    private(set) var checkReadCount = 0
    private(set) var writeCount = 0
    private let readFails: Bool
    /// What every read after the first `changesAfterRead` returns, as if the live login changed mid-poll.
    private let laterValue: Data?
    private let changesAfterRead: Int
    /// Runs on every read after the first, where a peer can act between the poll's reads.
    private let onLaterRead: (@Sendable () -> Void)?

    init(
        value: Data,
        readFails: Bool = false,
        laterValue: Data? = nil,
        changesAfterRead: Int = 1,
        onLaterRead: (@Sendable () -> Void)? = nil
    ) {
        self.value = value
        self.readFails = readFails
        self.laterValue = laterValue
        self.changesAfterRead = changesAfterRead
        self.onLaterRead = onLaterRead
    }

    func read() throws -> Data {
        readCount += 1
        if readFails { throw CommandRunnerError.timedOut }
        if readCount > 1 { onLaterRead?() }
        if readCount > changesAfterRead, let laterValue { value = laterValue }
        return value
    }

    /// Counted on its own and on `readCount`, in the same sequence as `read()`.
    func checkRead() throws -> Data {
        checkReadCount += 1
        return try read()
    }

    func write(_ data: Data) {
        writeCount += 1
        value = data
    }

    /// Swaps the live login as a peer would, without counting as Burn's own write.
    func replace(_ data: Data) {
        value = data
    }
}

private actor StubClaudeAPI: ClaudeUsageAPI {
    private let usageByToken: [String: ClaudeUsageSnapshot]
    private let refreshed: ClaudeOAuthCredential?
    private let refreshError: ProviderAPIError?
    private let usageError: ProviderAPIError?
    /// Tokens the usage call refuses with a 401.
    private let rejectedTokens: Set<String>
    private(set) var refreshedTokens: [String] = []

    init(
        usageByToken: [String: ClaudeUsageSnapshot] = [:],
        refreshed: ClaudeOAuthCredential? = nil,
        refreshError: ProviderAPIError? = nil,
        usageError: ProviderAPIError? = nil,
        rejectedTokens: Set<String> = []
    ) {
        self.usageByToken = usageByToken
        self.refreshed = refreshed
        self.refreshError = refreshError
        self.usageError = usageError
        self.rejectedTokens = rejectedTokens
    }

    func usage(accessToken: String) throws -> ClaudeUsageSnapshot {
        if let usageError { throw usageError }
        if rejectedTokens.contains(accessToken) { throw ProviderAPIError.httpStatus(401) }
        guard let usage = usageByToken[accessToken] else {
            throw ProviderAPIError.invalidCredential
        }
        return usage
    }

    func refresh(_ credential: ClaudeOAuthCredential, now: Date) throws -> ClaudeOAuthCredential {
        refreshedTokens.append(credential.accessToken)
        if let refreshError { throw refreshError }
        guard let refreshed else {
            throw ProviderAPIError.invalidCredential
        }
        return refreshed
    }
}

/// A copy in the shape `FileClaudeCredentialVault` accepts.
private func vaultCredential(uuid: String, token: String) -> Data {
    Data(
        #"{"schema_version":1,"account_uuid":"\#(uuid)","claude_ai_oauth":{"accessToken":"\#(token)","refreshToken":"r"},"oauth_account":{"accountUuid":"\#(uuid)"}}"#.utf8
    )
}

/// A readable live login that is none of the vault copies above.
private let liveKeychain = Data(
    #"{"claudeAiOauth":{"accessToken":"active-token","refreshToken":"active-refresh","expiresAt":1900000000000}}"#.utf8
)

/// A `security` stand-in whose call number `failingCall` times out and whose others return `output`.
private actor TimesOutOnceRunner: SecureCommandRunning {
    private let output: Data
    private let failingCall: Int
    private(set) var calls = 0

    init(output: Data, failingCall: Int) {
        self.output = output
        self.failingCall = failingCall
    }

    func run(_ request: CommandRequest) throws -> CommandResult {
        calls += 1
        if calls == failingCall { throw CommandRunnerError.timedOut }
        return CommandResult(standardOutput: output, exitCode: 0)
    }
}
