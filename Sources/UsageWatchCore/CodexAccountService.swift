import Darwin
import Foundation
import UsageWatchModels

public struct CodexReadResult: Equatable, Sendable {
    public let identity: CodexIdentity
    public let usage: CodexUsageSnapshot

    public init(identity: CodexIdentity, usage: CodexUsageSnapshot) {
        self.identity = identity
        self.usage = usage
    }
}

public protocol CodexAccountAPI: Sendable {
    func read(home: URL) async throws -> CodexReadResult
    func consumeResetCredit(home: URL) async throws -> CodexResetCreditOutcome
    func consumeResetCredit(home: URL, requestID: String, expectedExpiry: Date) async throws -> CodexResetCreditOutcome
}

extension CodexAccountAPI {
    public func consumeResetCredit(home: URL, requestID: String, expectedExpiry: Date) async throws -> CodexResetCreditOutcome {
        throw CodexAppServerError.requestFailed
    }
}

public actor CodexAccountService: CodexAccountServicing {
    private let vault: CodexCredentialVault
    private let api: any CodexAccountAPI
    private let configurationStore: ConfigurationStore
    private let baseHome: URL
    private let cachePath: URL
    private let credentialChanges: (any CodexCredentialChangeRecording)?
    /// Checks reset logins for expiry. Injected so tests are deterministic.
    private let now: @Sendable () -> Date

    public init(
        vault: CodexCredentialVault,
        api: any CodexAccountAPI,
        configurationStore: ConfigurationStore,
        baseHome: URL,
        cachePath: URL,
        credentialChanges: (any CodexCredentialChangeRecording)? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.vault = vault
        self.api = api
        self.configurationStore = configurationStore
        self.baseHome = baseHome
        self.cachePath = cachePath
        self.credentialChanges = credentialChanges
        self.now = now
    }

    public func accounts(
        configuration: UsageWatchConfiguration,
        now: Date
    ) async -> [CodexAccountUsage] {
        var cache = loadCache()
        var changed = false
        var accounts: [CodexAccountUsage] = []
        accounts.reserveCapacity(configuration.codexProfiles.count)
        for profile in configuration.codexProfiles {
            let isActive = profile.accountID == configuration.activeCodexAccountID
            do {
                let result = try await read(profile: profile, isActive: isActive)
                guard result.identity.accountID == profile.accountID else {
                    throw CodexAccountServiceError.identityMismatch
                }
                cache[profile.accountID] = CachedCodexUsage(usage: result.usage, updatedAt: now)
                changed = true
                accounts.append(account(
                    profile: profile,
                    active: isActive,
                    freshness: .fresh,
                    usage: result.usage
                ))
            } catch {
                let cached = cache[profile.accountID]
                accounts.append(account(
                    profile: profile,
                    active: isActive,
                    freshness: cached == nil ? .unavailable : .stale,
                    usage: cached?.usage,
                    issue: Self.issue(for: error)
                ))
            }
        }
        if changed {
            try? saveCache(cache)
        }
        return accounts
    }

    public func switchCodex(
        to target: CodexProfile,
        configuration: UsageWatchConfiguration
    ) async throws {
        guard target.accountID != configuration.activeCodexAccountID else {
            return
        }
        guard let targetCredential = try await vault.loadWithoutInteraction(accountID: target.accountID) else {
            throw CodexAccountServiceError.credentialUnavailable
        }
        let authPath = baseHome.appending(path: "auth.json")
        let previous: Data?
        if FileManager.default.fileExists(atPath: authPath.path) {
            previous = try Data(contentsOf: authPath)
        } else {
            previous = nil
        }
        if let activeID = configuration.activeCodexAccountID, let previous {
            try await vault.saveWithoutInteraction(accountID: activeID, credential: previous)
        }
        let credentialChange = try await credentialChanges?.prepareCredentialChange()
        do {
            try Self.writeCredential(targetCredential, to: authPath)
            let result = try await api.read(home: baseHome)
            guard result.identity.accountID == target.accountID else {
                throw CodexAccountServiceError.identityMismatch
            }
            let rotated = try Data(contentsOf: authPath)
            try await vault.saveWithoutInteraction(accountID: target.accountID, credential: rotated)
            try configurationStore.update(.init(activeCodexAccountID: .set(target.accountID)))
            if let credentialChange {
                await credentialChanges?.commitCredentialChange(credentialChange)
            }
        } catch {
            let rolledBack = Self.restoreCredential(previous, to: authPath)
            if let credentialChange {
                if rolledBack {
                    try? await credentialChanges?.cancelCredentialChange(credentialChange)
                } else {
                    await credentialChanges?.commitCredentialChange(credentialChange)
                }
            }
            throw error
        }
    }

    /// Spends one reset credit for `profile` without allowing an implicit Keychain prompt.
    /// The active account spends from a copy of the live login, a standby account from its
    /// vaulted login. Either way the reset runs on an access-token-only copy (`withResetHome`).
    public func resetCredit(
        profile: CodexProfile,
        configuration: UsageWatchConfiguration
    ) async throws -> CodexResetCreditOutcome {
        let isActive = profile.accountID == configuration.activeCodexAccountID
        return try await withResetHome(login: {
            if isActive {
                do {
                    return try Data(contentsOf: baseHome.appending(path: "auth.json"))
                } catch {
                    throw CodexAccountServiceError.credentialUnavailable
                }
            }
            guard let stored = try await vault.loadWithoutInteraction(accountID: profile.accountID) else {
                throw CodexAccountServiceError.credentialUnavailable
            }
            return stored
        }) { home in
            try await api.consumeResetCredit(home: home)
        }
    }

    public func resetCredit(profile: CodexProfile, configuration: UsageWatchConfiguration,
                            requestID: String, expectedExpiry: Date) async throws -> CodexResetCreditOutcome {
        var sent = false
        do {
            return try await withResetHome(login: { try await automaticResetLogin(profile) }) { home in
                sent = true
                return try await api.consumeResetCredit(home: home, requestID: requestID, expectedExpiry: expectedExpiry)
            }
        } catch {
            // Everything before the request is preparation, so a failure there sent nothing
            // and the journal can close the attempt instead of reconciling it.
            if sent { throw error }
            throw ResetNotSent(reason: error)
        }
    }

    /// Prepares an automatic reset before its journal entry opens: the vaulted login must match
    /// the account and clear `automaticCheckMargin`. Sends nothing.
    public func checkAutomaticReset(profile: CodexProfile) async throws {
        try Self.requireTokenLife(try await automaticResetLogin(profile), now: now(), margin: Self.automaticCheckMargin)
    }

    /// The vaulted login an automatic reset spends with. Isolate automatic spending even for
    /// the active account so a concurrent switch cannot replace the account under the request.
    private func automaticResetLogin(_ profile: CodexProfile) async throws -> Data {
        guard let data = try await vault.loadWithoutInteraction(accountID: profile.accountID) else {
            throw CodexAccountServiceError.credentialUnavailable
        }
        guard try CodexIdentity.accountID(fromCredential: data) == profile.accountID else {
            throw CodexAppServerError.unsupportedAccount
        }
        return data
    }

    /// Runs a reset in a private scratch home seeded with an access-token-only copy of the
    /// login `login` returns (`resetOnlyCredential`). Codex cannot rotate a login without a refresh
    /// token, so a reset never voids or replaces the real login, and the copy is never
    /// saved back. An access token that expires too soon stops here, before anything is sent.
    /// The scratch home is a 0700 temp directory, deleted when the reset returns.
    private func withResetHome<T>(
        login: () async throws -> Data,
        _ body: (URL) async throws -> T
    ) async throws -> T {
        let resetOnly = try Self.resetOnlyCredential(try await login(), now: now())
        let scratch = FileManager.default.temporaryDirectory
            .appending(path: "usage-watch-reset-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        try seedStaticConfiguration(into: scratch)
        try Self.writeCredential(resetOnly, to: scratch.appending(path: "auth.json"))
        return try await body(scratch)
    }

    /// A reset needs more than this long left on the access token when it is sent. Codex
    /// refreshes a login on its own once it is within 5 minutes of expiry, and the reset copy
    /// has no refresh token, so a shorter margin would let Codex try an OAuth exchange instead
    /// of the reset. 10 minutes keeps the whole request clear of that window.
    public static let resetTokenMargin: TimeInterval = 10 * 60

    /// An automatic reset only opens a journal entry with more than this long left. It is
    /// larger than `resetTokenMargin` because the entry then retries for up to
    /// `AutomaticResetService.retryWindow`, and each attempt must still clear
    /// `resetTokenMargin`. The extra minute covers the work between a tick's clock and the
    /// send, so a retry at the end of the window is not refused by a few seconds of drift.
    static let automaticCheckMargin = resetTokenMargin + AutomaticResetService.retryWindow + 60

    /// Throws `accessTokenExpiresSoon` unless the access token is readable and valid for more
    /// than `margin`.
    static func requireTokenLife(_ credential: Data, now: Date, margin: TimeInterval) throws {
        guard
            let expiry = CodexRefreshPolicy.accessTokenExpiry(credential: credential),
            expiry.timeIntervalSince(now) > margin
        else {
            throw CodexResetError.accessTokenExpiresSoon
        }
    }

    /// `credential` with its refresh token blanked, so it can spend but never rotate. The key
    /// is kept as `""` because Codex requires it in auth.json. Throws `accessTokenExpiresSoon`
    /// unless the access token is readable and valid for `resetTokenMargin` more.
    static func resetOnlyCredential(_ credential: Data, now: Date) throws -> Data {
        try requireTokenLife(credential, now: now, margin: resetTokenMargin)
        guard
            var document = try? JSONSerialization.jsonObject(with: credential) as? [String: Any],
            var tokens = document["tokens"] as? [String: Any]
        else {
            throw CodexAccountServiceError.credentialUnavailable
        }
        tokens["refresh_token"] = ""
        document["tokens"] = tokens
        return try JSONSerialization.data(withJSONObject: document)
    }

    private func read(profile: CodexProfile, isActive: Bool) async throws -> CodexReadResult {
        try await withProfileHome(profile: profile, isActive: isActive) { home in
            try await api.read(home: home)
        }
    }

    /// Runs `body` against the right `CODEX_HOME` for `profile`: the live home when active,
    /// otherwise a scratch home seeded from the vault. The (possibly rotated) auth.json is
    /// saved back to the vault afterwards. Keychain access is always non-interactive.
    private func withProfileHome<T>(
        profile: CodexProfile,
        isActive: Bool,
        _ body: (URL) async throws -> T
    ) async throws -> T {
        if isActive {
            let result = try await body(baseHome)
            let credential = try Data(contentsOf: baseHome.appending(path: "auth.json"))
            try await vault.saveWithoutInteraction(accountID: profile.accountID, credential: credential)
            return result
        }
        let stored = try await vault.loadWithoutInteraction(accountID: profile.accountID)
        guard let credential = stored else {
            throw CodexAccountServiceError.credentialUnavailable
        }
        let scratch = FileManager.default.temporaryDirectory
            .appending(path: "usage-watch-poll-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: scratch,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: scratch) }
        try seedStaticConfiguration(into: scratch)
        let authPath = scratch.appending(path: "auth.json")
        try Self.writeCredential(credential, to: authPath)
        let result = try await body(scratch)
        let rotated = try Data(contentsOf: authPath)
        try await vault.saveWithoutInteraction(accountID: profile.accountID, credential: rotated)
        return result
    }

    private func seedStaticConfiguration(into directory: URL) throws {
        for name in ["config.toml", "hooks.json"] {
            let source = baseHome.appending(path: name)
            guard FileManager.default.fileExists(atPath: source.path) else {
                continue
            }
            let destination = directory.appending(path: name)
            try FileManager.default.copyItem(at: source, to: destination)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: destination.path
            )
        }
    }

    private func account(
        profile: CodexProfile,
        active: Bool,
        freshness: UsageFreshness,
        usage: CodexUsageSnapshot?,
        issue: CodexUsageIssue? = nil
    ) -> CodexAccountUsage {
        CodexAccountUsage(
            accountID: profile.accountID,
            email: profile.email,
            isActive: active,
            freshness: freshness,
            shortWindow: usage?.shortWindow,
            weekly: usage?.weekly,
            plan: profile.plan,
            availableResetCredits: usage?.availableResetCredits,
            resetCreditExpiries: usage?.resetCreditExpiries,
            issue: issue
        )
    }

    private static func issue(for error: Error) -> CodexUsageIssue {
        switch error {
        case CodexAccountServiceError.credentialUnavailable:
            .credentialUnavailable
        case CodexAccountServiceError.identityMismatch:
            .identityMismatch
        case is KeychainError:
            .keychainUnavailable
        case CodexAppServerError.requestFailed:
            .requestFailed
        case CodexAppServerError.timedOut:
            .timedOut
        case CodexAppServerError.signedOut:
            .signedOut
        case CodexAppServerError.unsupportedAccount:
            .unsupportedAccount
        case is DecodingError, is CodexIdentityError:
            .invalidResponse
        default:
            .unknown
        }
    }

    private static func writeCredential(_ data: Data, to path: URL) throws {
        let directory = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let temporary = directory.appending(path: ".auth.\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: temporary.path
        )
        if rename(temporary.path, path.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func restoreCredential(_ previous: Data?, to path: URL) -> Bool {
        do {
            if let previous {
                try writeCredential(previous, to: path)
            } else if FileManager.default.fileExists(atPath: path.path) {
                try FileManager.default.removeItem(at: path)
            }
            return true
        } catch {
            return false
        }
    }

    private func loadCache() -> [String: CachedCodexUsage] {
        guard
            let data = try? Data(contentsOf: cachePath),
            let cache = try? JSONDecoder().decode(CodexUsageCache.self, from: data),
            cache.schemaVersion == 1
        else {
            return [:]
        }
        return cache.accounts
    }

    private func saveCache(_ accounts: [String: CachedCodexUsage]) throws {
        let data = try JSONEncoder().encode(CodexUsageCache(schemaVersion: 1, accounts: accounts))
        try Self.writeCredential(data, to: cachePath)
    }
}

public enum CodexAccountServiceError: Error, Equatable, Sendable {
    case credentialUnavailable
    case identityMismatch
}

public enum CodexResetError: Error, Equatable, Sendable {
    /// The login's access token has expired, expires within the reset margin, or has no
    /// readable expiry. Resets never refresh it, but Burn's next poll does (polls renew Codex
    /// logins days ahead), so the reset can simply be tried again. Nothing was sent.
    case accessTokenExpiresSoon
    /// This service cannot run Codex at all, e.g. the Codex binary is missing. Nothing was sent.
    case codexUnavailable
}

private struct CodexUsageCache: Codable {
    let schemaVersion: Int
    let accounts: [String: CachedCodexUsage]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case accounts
    }
}

private struct CachedCodexUsage: Codable {
    let usage: CodexUsageSnapshot
    let updatedAt: Date
}
