import Darwin
import Dispatch
import Foundation

public protocol LoginCommandRunning: Sendable {
    func run(
        executable: URL,
        arguments: [String],
        environment: [String: String]
    ) async throws
}

public struct ProcessLoginCommandRunner: LoginCommandRunning {
    public init() {}

    public func run(
        executable: URL,
        arguments: [String],
        environment: [String: String]
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            try Self.runSynchronously(
                executable: executable,
                arguments: arguments,
                environment: environment
            )
        }.value
    }

    private static func runSynchronously(
        executable: URL,
        arguments: [String],
        environment: [String: String]
    ) throws {
        let process = Process()
        let completion = DispatchSemaphore(value: 0)
        process.executableURL = executable
        process.arguments = arguments
        var merged = ProcessInfo.processInfo.environment
        merged.merge(environment) { _, updated in updated }
        process.environment = merged
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in completion.signal() }
        try process.run()
        guard completion.wait(timeout: .now() + 300) == .success else {
            process.terminate()
            if completion.wait(timeout: .now() + 1) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = completion.wait(timeout: .now() + 1)
            }
            throw ProviderAuthenticatorError.timedOut
        }
        guard process.terminationStatus == 0 else {
            throw ProviderAuthenticatorError.loginFailed
        }
    }
}

public actor ProviderAuthenticator {
    private let codexBinary: URL?
    private let codexAPI: (any CodexAccountAPI)?
    private let codexVault: CodexCredentialVault?
    private let codexHome: URL
    private let credentialChanges: (any CodexCredentialChangeRecording)?
    private let claudeBinary: URL?
    private let claudeState: URL?
    private let browserLauncher: URL?

    public init(
        codexBinary: URL?,
        codexAPI: (any CodexAccountAPI)?,
        codexVault: CodexCredentialVault?,
        codexHome: URL,
        credentialChanges: (any CodexCredentialChangeRecording)? = nil,
        claudeBinary: URL? = nil,
        claudeState: URL? = nil,
        browserLauncher: URL? = nil
    ) {
        self.codexBinary = codexBinary
        self.codexAPI = codexAPI
        self.codexVault = codexVault
        self.codexHome = codexHome
        self.credentialChanges = credentialChanges
        self.claudeBinary = claudeBinary
        self.claudeState = claudeState
        self.browserLauncher = browserLauncher
    }

    public func reauthenticateClaude(
        _ profile: ClaudeProfile,
        runner: any LoginCommandRunning = ProcessLoginCommandRunner()
    ) async throws {
        guard let claudeBinary, let claudeState, let browserLauncher else {
            throw ProviderAuthenticatorError.cliUnavailable
        }
        try await runner.run(
            executable: claudeBinary,
            arguments: ["auth", "login", "--claudeai", "--email", profile.email],
            environment: ["BROWSER": browserLauncher.path]
        )
        guard
            let data = try? Data(contentsOf: claudeState),
            let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let account = document["oauthAccount"] as? [String: Any],
            let accountUUID = account["accountUuid"] as? String,
            accountUUID.caseInsensitiveCompare(profile.accountUUID) == .orderedSame
        else {
            throw ProviderAuthenticatorError.identityMismatch
        }
    }

    public func reauthenticateCodex(
        _ profile: CodexProfile,
        runner: any LoginCommandRunning = ProcessLoginCommandRunner(),
        isActive: Bool
    ) async throws -> Bool {
        guard
            let codexBinary,
            let codexAPI,
            let codexVault
        else {
            throw ProviderAuthenticatorError.cliUnavailable
        }
        let scratch = try Self.temporaryDirectory(prefix: "usage-watch-codex-reauth")
        defer { try? FileManager.default.removeItem(at: scratch) }
        try seedCodexConfiguration(into: scratch)
        try await runner.run(
            executable: codexBinary,
            arguments: ["login"],
            environment: ["CODEX_HOME": scratch.path]
        )
        let result = try await codexAPI.read(home: scratch)
        guard result.identity.accountID == profile.accountID else {
            throw ProviderAuthenticatorError.identityMismatch
        }
        let credential = try Data(contentsOf: scratch.appending(path: "auth.json"))
        try await codexVault.saveWithoutInteraction(accountID: profile.accountID, credential: credential)
        if isActive {
            let credentialChange = try await credentialChanges?.prepareCredentialChange()
            do {
                try Self.writePrivate(credential, to: codexHome.appending(path: "auth.json"))
                if let credentialChange {
                    await credentialChanges?.commitCredentialChange(credentialChange)
                }
            } catch {
                if let credentialChange {
                    try? await credentialChanges?.cancelCredentialChange(credentialChange)
                }
                throw error
            }
        }
        return isActive
    }

    /// Signs in to a new Codex account in a scratch home and stores the credential in the vault.
    /// The live `auth.json` is never touched: the account is enrolled as standby.
    public func enrollCodex(
        runner: any LoginCommandRunning = ProcessLoginCommandRunner()
    ) async throws -> CodexProfile {
        guard let codexBinary, let codexAPI, let codexVault else {
            throw ProviderAuthenticatorError.cliUnavailable
        }
        let scratch = try Self.temporaryDirectory(prefix: "usage-watch-codex-enroll")
        defer { try? FileManager.default.removeItem(at: scratch) }
        try seedCodexConfiguration(into: scratch)
        try await runner.run(
            executable: codexBinary,
            arguments: ["login"],
            environment: ["CODEX_HOME": scratch.path]
        )
        let identity = try await codexAPI.read(home: scratch).identity
        let credential = try Data(contentsOf: scratch.appending(path: "auth.json"))
        try await codexVault.saveWithoutInteraction(accountID: identity.accountID, credential: credential)
        return CodexProfile(accountID: identity.accountID, email: identity.email, plan: identity.plan)
    }

    /// Signs in to a new Claude account through the private browser and returns its identity.
    /// Claude's own login makes the new account active; capture the outgoing credential first.
    public func enrollClaude(
        runner: any LoginCommandRunning = ProcessLoginCommandRunner()
    ) async throws -> ClaudeProfile {
        guard let claudeBinary, let claudeState, let browserLauncher else {
            throw ProviderAuthenticatorError.cliUnavailable
        }
        try await runner.run(
            executable: claudeBinary,
            arguments: ["auth", "login", "--claudeai"],
            environment: ["BROWSER": browserLauncher.path]
        )
        guard
            let data = try? Data(contentsOf: claudeState),
            let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let account = document["oauthAccount"] as? [String: Any],
            let accountUUID = account["accountUuid"] as? String,
            !accountUUID.isEmpty,
            let email = account["emailAddress"] as? String,
            !email.isEmpty
        else {
            throw ProviderAuthenticatorError.credentialUnavailable
        }
        return ClaudeProfile(
            accountUUID: accountUUID,
            email: email,
            keychainService: ClaudeProfile.keychainService(accountUUID: accountUUID)
        )
    }

    private func seedCodexConfiguration(into directory: URL) throws {
        for name in ["config.toml", "hooks.json"] {
            let source = codexHome.appending(path: name)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            let destination = directory.appending(path: name)
            try FileManager.default.copyItem(at: source, to: destination)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: destination.path
            )
        }
    }

    private static func temporaryDirectory(prefix: String) throws -> URL {
        let path = FileManager.default.temporaryDirectory
            .appending(path: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: path,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        return path
    }

    private static func writePrivate(_ data: Data, to path: URL) throws {
        let directory = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let temporary = directory.appending(path: ".auth.\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        if rename(temporary.path, path.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

public enum ProviderAuthenticatorError: Error, Equatable, Sendable {
    case cliUnavailable
    case loginFailed
    case identityMismatch
    case credentialUnavailable
    case timedOut
}
