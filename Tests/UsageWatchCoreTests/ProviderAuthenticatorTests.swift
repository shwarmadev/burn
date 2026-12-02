import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Provider reauthentication")
struct ProviderAuthenticatorTests {
    @Test("Claude login uses the private browser and verifies the selected UUID")
    func reauthenticatesClaude() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let state = root.appending(path: ".claude.json")
        let profile = ClaudeProfile(
            accountUUID: "aaaaaaaa-0000-4000-8000-000000000001",
            email: "pilot@example.com",
            keychainService: "legacy"
        )
        let runner = ClaudeLoginRunner(state: state, profile: profile)
        let authenticator = ProviderAuthenticator(
            codexBinary: nil,
            codexAPI: nil,
            codexVault: nil,
            codexHome: root,
            claudeBinary: URL(filePath: "/test/claude"),
            claudeState: state,
            browserLauncher: URL(filePath: "/test/private-browser")
        )

        try await authenticator.reauthenticateClaude(profile, runner: runner)

        let call = try #require(await runner.calls.first)
        #expect(call.arguments == ["auth", "login", "--claudeai", "--email", profile.email])
        #expect(call.environment["BROWSER"] == "/test/private-browser")
    }

    @Test("Codex enrolment signs in to a scratch home, saves the vault copy, and returns the identity")
    func enrolsCodexAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let codexHome = root.appending(path: "codex", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        let liveCredential = Data(#"{"tokens":{"access_token":"live-token"}}"#.utf8)
        try liveCredential.write(to: codexHome.appending(path: "auth.json"))
        let secrets = EnrolmentSecretStore()
        let runner = CodexLoginRunner()
        let authenticator = ProviderAuthenticator(
            codexBinary: URL(filePath: "/test/codex"),
            codexAPI: EnrolmentCodexAPI(),
            codexVault: CodexCredentialVault(secrets: secrets, keychainAccount: "tester"),
            codexHome: codexHome
        )

        let profile = try await authenticator.enrollCodex(runner: runner)

        #expect(profile == CodexProfile(accountID: "new-id", email: "new@example.com", plan: "plus"))
        let call = try #require(await runner.calls.first)
        #expect(call.arguments == ["login"])
        let scratch = try #require(call.environment["CODEX_HOME"])
        #expect(scratch != codexHome.path)
        let key = CodexCredentialVault.key(accountID: "new-id", keychainAccount: "tester")
        #expect(await secrets.read(key) == Data(#"{"tokens":{"access_token":"new-token"}}"#.utf8))
        #expect(try Data(contentsOf: codexHome.appending(path: "auth.json")) == liveCredential)
    }

    @Test("Codex enrolment saves nothing when the identity cannot be read")
    func codexEnrolmentFailsSafely() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = EnrolmentSecretStore()
        let authenticator = ProviderAuthenticator(
            codexBinary: URL(filePath: "/test/codex"),
            codexAPI: FailingEnrolmentCodexAPI(),
            codexVault: CodexCredentialVault(secrets: secrets, keychainAccount: "tester"),
            codexHome: root
        )

        await #expect(throws: CodexAppServerError.unsupportedAccount) {
            try await authenticator.enrollCodex(runner: CodexLoginRunner())
        }
        #expect(await secrets.isEmpty)
    }

    @Test("active Codex reauthentication records the live credential change without interactive Keychain access")
    func activeCodexReauthenticationRefreshesSessions() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let codexHome = root.appending(path: "codex", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        let oldCredential = Data(#"{"tokens":{"access_token":"old-token"}}"#.utf8)
        try oldCredential.write(to: codexHome.appending(path: "auth.json"))
        let secrets = EnrolmentSecretStore()
        let changes = AuthenticatorCredentialChanges()
        let authenticator = ProviderAuthenticator(
            codexBinary: URL(filePath: "/test/codex"),
            codexAPI: EnrolmentCodexAPI(),
            codexVault: CodexCredentialVault(secrets: secrets, keychainAccount: "tester"),
            codexHome: codexHome,
            credentialChanges: changes
        )

        let changed = try await authenticator.reauthenticateCodex(
            .init(accountID: "new-id", email: "new@example.com", plan: "plus"),
            runner: CodexLoginRunner(),
            isActive: true
        )

        #expect(changed)
        #expect(try Data(contentsOf: codexHome.appending(path: "auth.json")) == Data(
            #"{"tokens":{"access_token":"new-token"}}"#.utf8
        ))
        #expect(await changes.operations == ["prepare", "commit"])
        #expect(await secrets.interactiveWrites == 0)
        #expect(await secrets.nonInteractiveWrites == 1)
    }

    @Test("failed active credential write cancels the pending session refresh")
    func activeCodexWriteFailureCancelsRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let codexHome = root.appending(path: "codex", directoryHint: .isDirectory)
        let invalidAuthPath = codexHome.appending(path: "auth.json", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: invalidAuthPath, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: invalidAuthPath.appending(path: "entry"))
        let changes = AuthenticatorCredentialChanges()
        let authenticator = ProviderAuthenticator(
            codexBinary: URL(filePath: "/test/codex"),
            codexAPI: EnrolmentCodexAPI(),
            codexVault: CodexCredentialVault(secrets: EnrolmentSecretStore(), keychainAccount: "tester"),
            codexHome: codexHome,
            credentialChanges: changes
        )

        await #expect(throws: (any Error).self) {
            _ = try await authenticator.reauthenticateCodex(
                .init(accountID: "new-id", email: "new@example.com", plan: "plus"),
                runner: CodexLoginRunner(),
                isActive: true
            )
        }

        #expect(await changes.operations == ["prepare", "cancel"])
    }

    @Test("Claude enrolment signs in without a preset email and returns the active identity")
    func enrolsClaudeAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let state = root.appending(path: ".claude.json")
        let expected = ClaudeProfile(
            accountUUID: "bbbbbbbb-0000-4000-8000-000000000002",
            email: "new@example.com",
            keychainService: "claude-plan-watch:claude:bbbbbbbb-0000-4000-8000-000000000002"
        )
        let runner = ClaudeLoginRunner(state: state, profile: expected)
        let authenticator = ProviderAuthenticator(
            codexBinary: nil,
            codexAPI: nil,
            codexVault: nil,
            codexHome: root,
            claudeBinary: URL(filePath: "/test/claude"),
            claudeState: state,
            browserLauncher: URL(filePath: "/test/private-browser")
        )

        let profile = try await authenticator.enrollClaude(runner: runner)

        #expect(profile == expected)
        let call = try #require(await runner.calls.first)
        #expect(call.arguments == ["auth", "login", "--claudeai"])
        #expect(call.environment["BROWSER"] == "/test/private-browser")
    }

    @Test("Claude enrolment fails when sign-in leaves no active account")
    func claudeEnrolmentRequiresIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let state = root.appending(path: ".claude.json")
        let authenticator = ProviderAuthenticator(
            codexBinary: nil,
            codexAPI: nil,
            codexVault: nil,
            codexHome: root,
            claudeBinary: URL(filePath: "/test/claude"),
            claudeState: state,
            browserLauncher: URL(filePath: "/test/private-browser")
        )

        await #expect(throws: ProviderAuthenticatorError.credentialUnavailable) {
            try await authenticator.enrollClaude(runner: EmptyClaudeLoginRunner(state: state))
        }
    }
}

private actor EmptyClaudeLoginRunner: LoginCommandRunning {
    private let state: URL

    init(state: URL) {
        self.state = state
    }

    func run(executable: URL, arguments: [String], environment: [String: String]) throws {
        try Data(#"{"oauthAccount":{}}"#.utf8).write(to: state)
    }
}

/// Simulates `codex login` by writing a fresh credential into the requested `CODEX_HOME`.
private actor CodexLoginRunner: LoginCommandRunning {
    struct Call: Sendable {
        let arguments: [String]
        let environment: [String: String]
    }

    private(set) var calls: [Call] = []

    func run(executable: URL, arguments: [String], environment: [String: String]) throws {
        calls.append(Call(arguments: arguments, environment: environment))
        let home = URL(filePath: environment["CODEX_HOME"] ?? "/nonexistent")
        try Data(#"{"tokens":{"access_token":"new-token"}}"#.utf8)
            .write(to: home.appending(path: "auth.json"))
    }
}

private struct EnrolmentCodexAPI: CodexAccountAPI {
    func read(home: URL) async throws -> CodexReadResult {
        let credential = try Data(contentsOf: home.appending(path: "auth.json"))
        guard String(decoding: credential, as: UTF8.self).contains("new-token") else {
            throw CodexAppServerError.unsupportedAccount
        }
        return CodexReadResult(
            identity: .init(accountID: "new-id", email: "new@example.com", plan: "plus"),
            usage: .init(
                shortWindow: nil,
                weekly: .init(utilization: 10, resetsAt: nil),
                availableResetCredits: 0
            )
        )
    }

    func consumeResetCredit(home: URL) async throws -> CodexResetCreditOutcome {
        throw CodexAppServerError.requestFailed
    }
}

private struct FailingEnrolmentCodexAPI: CodexAccountAPI {
    func read(home: URL) async throws -> CodexReadResult {
        throw CodexAppServerError.unsupportedAccount
    }

    func consumeResetCredit(home: URL) async throws -> CodexResetCreditOutcome {
        throw CodexAppServerError.unsupportedAccount
    }
}

private actor EnrolmentSecretStore: SecretStore {
    private var values: [SecretKey: Data] = [:]
    private(set) var interactiveWrites = 0
    private(set) var nonInteractiveWrites = 0

    var isEmpty: Bool { values.isEmpty }

    func read(_ key: SecretKey) -> Data? { values[key] }
    func write(_ value: Data, for key: SecretKey) {
        interactiveWrites += 1
        values[key] = value
    }
    func delete(_ key: SecretKey) { values[key] = nil }
    func writeWithoutInteraction(_ value: Data, for key: SecretKey) {
        nonInteractiveWrites += 1
        values[key] = value
    }
}

private actor AuthenticatorCredentialChanges: CodexCredentialChangeRecording {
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

private actor ClaudeLoginRunner: LoginCommandRunning {
    struct Call: Sendable {
        let arguments: [String]
        let environment: [String: String]
    }

    private let state: URL
    private let profile: ClaudeProfile
    private(set) var calls: [Call] = []

    init(state: URL, profile: ClaudeProfile) {
        self.state = state
        self.profile = profile
    }

    func run(executable: URL, arguments: [String], environment: [String: String]) throws {
        calls.append(Call(arguments: arguments, environment: environment))
        try Data("""
        {"oauthAccount":{"accountUuid":"\(profile.accountUUID)","emailAddress":"\(profile.email)"}}
        """.utf8).write(to: state)
    }
}
