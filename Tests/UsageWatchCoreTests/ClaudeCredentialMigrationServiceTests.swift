import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Claude credential migration")
struct ClaudeCredentialMigrationServiceTests {
    @Test("readiness checks files without touching Keychain")
    func checksReadinessWithoutKeychain() async throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }
        let secrets = MigrationSecretStore(values: [:])
        let service = ClaudeCredentialMigrationService(
            legacySecrets: secrets,
            vault: fixture.vault,
            keychainAccount: "tester",
            lockPath: fixture.root.appending(path: "switch.lock")
        )

        let results = await service.readiness(profiles: [fixture.profile])

        #expect(results.first?.status == .migrationRequired)
        #expect(await secrets.nonInteractiveReads.isEmpty)
    }

    @Test("copies an accessible legacy profile without deleting it")
    func copiesWithoutDeleting() async throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }
        let legacyKey = SecretKey(service: fixture.profile.keychainService, account: "tester")
        let secrets = MigrationSecretStore(values: [legacyKey: fixture.credential])
        let service = ClaudeCredentialMigrationService(
            legacySecrets: secrets,
            vault: fixture.vault,
            keychainAccount: "tester",
            lockPath: fixture.root.appending(path: "switch.lock")
        )

        let results = await service.migrate(profiles: [fixture.profile])

        #expect(results == [.init(accountUUID: fixture.profile.accountUUID, status: .migrated)])
        #expect(try await fixture.vault.load(accountUUID: fixture.profile.accountUUID) == fixture.credential)
        #expect(await secrets.nonInteractiveReads == [legacyKey])
        #expect(await secrets.deletes.isEmpty)
        #expect(await secrets.interactiveReads.isEmpty)
    }

    @Test("does not touch Keychain when the file profile already exists")
    func skipsExistingFile() async throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }
        try await fixture.vault.save(fixture.credential, accountUUID: fixture.profile.accountUUID)
        let secrets = MigrationSecretStore(values: [:])
        let service = ClaudeCredentialMigrationService(
            legacySecrets: secrets,
            vault: fixture.vault,
            keychainAccount: "tester",
            lockPath: fixture.root.appending(path: "switch.lock")
        )

        let results = await service.migrate(profiles: [fixture.profile])

        #expect(results.first?.status == .ready)
        #expect(await secrets.nonInteractiveReads.isEmpty)
    }

    @Test("reports reauthentication instead of requesting interactive access")
    func reportsReauthentication() async throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }
        let secrets = MigrationSecretStore(values: [:])
        let service = ClaudeCredentialMigrationService(
            legacySecrets: secrets,
            vault: fixture.vault,
            keychainAccount: "tester",
            lockPath: fixture.root.appending(path: "switch.lock")
        )

        let results = await service.migrate(profiles: [fixture.profile])

        #expect(results.first?.status == .reauthenticationRequired)
        #expect(await secrets.interactiveReads.isEmpty)
    }

    @Test("captures the active profile from Claude's shared credential")
    func capturesActiveProfile() async throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }
        let shared = MigrationSharedStore(data: Data(
            #"{"claudeAiOauth":{"accessToken":"live-access","refreshToken":"live-refresh"},"mcpOAuth":{"preserved":true}}"#.utf8
        ))
        let state = MigrationStateStore(data: Data("""
        {"oauthAccount":{"accountUuid":"\(fixture.profile.accountUUID)","emailAddress":"\(fixture.profile.email)"}}
        """.utf8))
        let secrets = MigrationSecretStore(values: [:])
        let service = ClaudeCredentialMigrationService(
            legacySecrets: secrets,
            vault: fixture.vault,
            keychainAccount: "tester",
            lockPath: fixture.root.appending(path: "switch.lock"),
            sharedCredentials: shared,
            state: state
        )

        let results = await service.migrate(profiles: [fixture.profile])

        #expect(results.first?.status == .migrated)
        let stored = try #require(try await fixture.vault.load(accountUUID: fixture.profile.accountUUID))
        #expect(String(decoding: stored, as: UTF8.self).contains("live-access"))
        #expect(await secrets.nonInteractiveReads.isEmpty)
    }

    @Test("captures nothing when a sign-in lands while the Keychain is read")
    func skipsCaptureWhenIdentityChanges() async throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }
        let other = ClaudeProfile(
            accountUUID: "bbbbbbbb-0000-4000-8000-000000000002",
            email: "other@example.com",
            keychainService: "legacy-other"
        )
        let state = MigrationStateStore(data: Data("""
        {"oauthAccount":{"accountUuid":"\(fixture.profile.accountUUID)","emailAddress":"\(fixture.profile.email)"}}
        """.utf8))
        // Claude Code signs in to `other` right after Burn reads the Keychain, which still
        // held the first account's tokens.
        let shared = MigrationSharedStore(
            data: Data(#"{"claudeAiOauth":{"accessToken":"live-access","refreshToken":"live-refresh"}}"#.utf8),
            afterRead: {
                await state.replace(Data("""
                {"oauthAccount":{"accountUuid":"\(other.accountUUID)","emailAddress":"\(other.email)"}}
                """.utf8))
            }
        )
        let service = ClaudeCredentialMigrationService(
            legacySecrets: MigrationSecretStore(values: [:]),
            vault: fixture.vault,
            keychainAccount: "tester",
            lockPath: fixture.root.appending(path: "switch.lock"),
            sharedCredentials: shared,
            state: state
        )

        let results = await service.migrate(profiles: [fixture.profile, other])

        #expect(results.map(\.status) == [.reauthenticationRequired, .reauthenticationRequired])
        #expect(try await fixture.vault.load(accountUUID: fixture.profile.accountUUID) == nil)
        #expect(try await fixture.vault.load(accountUUID: other.accountUUID) == nil)
    }

    @Test("falls back to the legacy copy when the live capture is refused")
    func fallsBackToLegacyWhenCaptureRefused() async throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }
        let other = ClaudeProfile(
            accountUUID: "bbbbbbbb-0000-4000-8000-000000000002",
            email: "other@example.com",
            keychainService: "legacy-other"
        )
        let legacy = Data("""
        {"schema_version":1,"account_uuid":"\(other.accountUUID)","email":"\(other.email)","claude_ai_oauth":{"accessToken":"legacy-access","refreshToken":"legacy-refresh"},"oauth_account":{"accountUuid":"\(other.accountUUID)","emailAddress":"\(other.email)"}}
        """.utf8)
        let state = MigrationStateStore(data: Data("""
        {"oauthAccount":{"accountUuid":"\(fixture.profile.accountUUID)","emailAddress":"\(fixture.profile.email)"}}
        """.utf8))
        // A sign-in to `other` lands right after the Keychain read, so the live capture is refused.
        let shared = MigrationSharedStore(
            data: Data(#"{"claudeAiOauth":{"accessToken":"live-access","refreshToken":"live-refresh"}}"#.utf8),
            afterRead: {
                await state.replace(Data("""
                {"oauthAccount":{"accountUuid":"\(other.accountUUID)","emailAddress":"\(other.email)"}}
                """.utf8))
            }
        )
        let service = ClaudeCredentialMigrationService(
            legacySecrets: MigrationSecretStore(values: [SecretKey(service: other.keychainService, account: "tester"): legacy]),
            vault: fixture.vault,
            keychainAccount: "tester",
            lockPath: fixture.root.appending(path: "switch.lock"),
            sharedCredentials: shared,
            state: state
        )

        let results = await service.migrate(profiles: [fixture.profile, other])

        #expect(results.map(\.status) == [.reauthenticationRequired, .migrated])
        #expect(try await fixture.vault.load(accountUUID: fixture.profile.accountUUID) == nil)
        #expect(try await fixture.vault.load(accountUUID: other.accountUUID) == legacy)
    }
}

private final class MigrationFixture {
    let root: URL
    let profile = ClaudeProfile(
        accountUUID: "aaaaaaaa-0000-4000-8000-000000000001",
        email: "test@example.com",
        keychainService: "legacy-profile"
    )
    let credential: Data
    let vault: FileClaudeCredentialVault

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        credential = Data("""
        {"schema_version":1,"account_uuid":"\(profile.accountUUID)","email":"\(profile.email)","claude_ai_oauth":{"accessToken":"access","refreshToken":"refresh"},"oauth_account":{"accountUuid":"\(profile.accountUUID)","emailAddress":"\(profile.email)"}}
        """.utf8)
        vault = FileClaudeCredentialVault(directory: root.appending(path: "credentials"))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private actor MigrationSecretStore: SecretStore {
    private let values: [SecretKey: Data]
    private(set) var nonInteractiveReads: [SecretKey] = []
    private(set) var interactiveReads: [SecretKey] = []
    private(set) var deletes: [SecretKey] = []

    init(values: [SecretKey: Data]) { self.values = values }

    func read(_ key: SecretKey) -> Data? {
        interactiveReads.append(key)
        return values[key]
    }

    func write(_ value: Data, for key: SecretKey) {}

    func delete(_ key: SecretKey) {
        deletes.append(key)
    }

    func readWithoutInteraction(_ key: SecretKey) -> Data? {
        nonInteractiveReads.append(key)
        return values[key]
    }
}

private actor MigrationSharedStore: ClaudeSharedCredentialStoring {
    private var data: Data
    /// Runs once, after the first read has taken its value, where a peer can act.
    private var afterRead: (@Sendable () async -> Void)?
    init(data: Data, afterRead: (@Sendable () async -> Void)? = nil) {
        self.data = data
        self.afterRead = afterRead
    }
    func read() async -> Data {
        let value = data
        if let hook = afterRead {
            afterRead = nil
            await hook()
        }
        return value
    }
    func write(_ data: Data) { self.data = data }
}

private actor MigrationStateStore: ClaudeStateStoring {
    private var data: Data
    init(data: Data) { self.data = data }
    func read() -> Data { data }
    func write(_ data: Data) { self.data = data }
    /// Rewrites the file as a peer would.
    func replace(_ data: Data) { self.data = data }
}
