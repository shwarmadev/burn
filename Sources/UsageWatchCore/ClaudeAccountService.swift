import Darwin
import Foundation
import UsageWatchModels

public actor ClaudeAccountService: ClaudeAccountServicing {
    private let vault: any ClaudeCredentialVault
    private let sharedCredentials: any ClaudeSharedCredentialStoring
    private let api: any ClaudeUsageAPI
    private let statePath: URL
    private let cachePath: URL
    private let lockPath: URL
    /// Test seam: runs just before the poll takes the switch lock, where a peer process
    /// (Burn's own switch, or the follow-peer helper) can swap the live login.
    private let beforeLock: (@Sendable () async -> Void)?

    public init(
        vault: any ClaudeCredentialVault,
        sharedCredentials: any ClaudeSharedCredentialStoring,
        api: any ClaudeUsageAPI = ClaudeAPIClient(),
        statePath: URL,
        cachePath: URL,
        lockPath: URL
    ) {
        self.init(
            vault: vault,
            sharedCredentials: sharedCredentials,
            api: api,
            statePath: statePath,
            cachePath: cachePath,
            lockPath: lockPath,
            beforeLock: nil
        )
    }

    init(
        vault: any ClaudeCredentialVault,
        sharedCredentials: any ClaudeSharedCredentialStoring,
        api: any ClaudeUsageAPI,
        statePath: URL,
        cachePath: URL,
        lockPath: URL,
        beforeLock: (@Sendable () async -> Void)?
    ) {
        self.vault = vault
        self.sharedCredentials = sharedCredentials
        self.api = api
        self.statePath = statePath
        self.cachePath = cachePath
        self.lockPath = lockPath
        self.beforeLock = beforeLock
    }

    public func accounts(
        configuration: UsageWatchConfiguration,
        now: Date
    ) async -> [ClaudeAccountUsage] {
        var cache = loadCache()
        await beforeLock?()
        let lock: ApplicationLock
        do {
            lock = try ApplicationLock.acquire(at: lockPath)
        } catch {
            // A switch owns the live login: cached numbers only, no credential reads. The
            // identity here only picks which row reads as active.
            let active = activeIdentity()
            return configuration.claudeProfiles.map { profile in
                let isActive = Self.isLiveLogin(profile, active: active)
                return Self.fallbackAccount(
                    profile: profile,
                    isActive: isActive,
                    cached: cache[profile.accountUUID],
                    emptyFreshness: .unavailable
                )
            }
        }
        defer { lock.release() }
        // Read under the lock, the same `claude-switch.lock` a switch and follow-peer hold
        // while they swap the live login, so the identity cannot change until this poll is
        // done, and the standby guard compares against the identity the lock protects. Read
        // before the lock, a swap in between credited the new live login's usage to the old
        // account and marked the wrong row active.
        let active = activeIdentity()
        let knowsActiveAccount = !(active.uuid ?? "").isEmpty || !(active.email ?? "").isEmpty
        // The live login as the first standby refresh of this poll saw it. Taken lazily, so a
        // poll with no expiring standby copy never reads the Keychain for the guard. A failed
        // check ends standby refreshes for this poll only; the shared store stays enabled for
        // the active read and switches. A store already off (`.disabled`) falls back to main's
        // refresh instead; see the degraded mode below.
        var standbySnapshot: Data?
        var standbyCheckFailed = false
        var sharedStoreOff = false
        var cacheChanged = false
        var accounts: [ClaudeAccountUsage] = []
        accounts.reserveCapacity(configuration.claudeProfiles.count)
        for profile in configuration.claudeProfiles {
            let isActive = Self.isLiveLogin(profile, active: active)
            do {
                let data: Data
                let oauthKey: String
                if isActive {
                    data = try await sharedCredentials.read()
                    oauthKey = "claudeAiOauth"
                } else {
                    let stored: Data?
                    do {
                        stored = try await vault.load(accountUUID: profile.accountUUID)
                    } catch {
                        // A copy that cannot be loaded, whether it fails validation, sits behind a
                        // symlink or cannot be read at all, fails the switch the same way, so it
                        // is malformed.
                        throw ClaudeAccountServiceError.credentialMalformed
                    }
                    guard let stored else {
                        throw ClaudeAccountServiceError.credentialMissing
                    }
                    data = stored
                    oauthKey = "claude_ai_oauth"
                }
                var document = try Self.jsonDocument(data)
                var oauth = try Self.oauth(from: document, key: oauthKey)
                if oauth.expiresSoon(at: now) {
                    // Refresh tokens rotate, and presenting a superseded one can revoke the whole
                    // sign-in. Claude Code owns the live login's refresh, so it is never refreshed
                    // here; it reads as stale until Claude Code renews it. While the active account
                    // is unknown, any vault copy could be the live login's stale twin, so nothing
                    // is refreshed at all.
                    guard !isActive, knowsActiveAccount else {
                        throw ClaudeAccountServiceError.credentialUnavailable
                    }
                    var liveNow: Data?
                    if !standbyCheckFailed && !sharedStoreOff {
                        do {
                            liveNow = try await sharedCredentials.checkRead()
                        } catch ClaudeSharedCredentialError.disabled {
                            sharedStoreOff = true
                        } catch {
                            standbyCheckFailed = true
                        }
                        if standbySnapshot == nil { standbySnapshot = liveNow }
                    }
                    if sharedStoreOff {
                        // Degraded mode, equal to main by design. An earlier read failed and turned
                        // the shared store off until restart, so the Keychain cannot be compared
                        // without a retry or a prompt. Refresh as main does, keeping only the
                        // `.claude.json` identity check, rather than strand every standby copy.
                        guard activeIdentity() == active else {
                            throw ClaudeAccountServiceError.liveLoginUnverified
                        }
                    } else {
                        try requireNotLiveLogin(oauth, live: liveNow, atStart: standbySnapshot, active: active)
                    }
                    do {
                        oauth = try await api.refresh(oauth, now: now)
                    } catch ProviderAPIError.invalidGrant {
                        throw ClaudeAccountServiceError.credentialRejected
                    }
                    var rawOAuth = document[oauthKey] as? [String: Any] ?? [:]
                    rawOAuth["accessToken"] = oauth.accessToken
                    rawOAuth["refreshToken"] = oauth.refreshToken
                    if let expiresAt = oauth.expiresAtMilliseconds {
                        rawOAuth["expiresAt"] = expiresAt
                    }
                    document[oauthKey] = rawOAuth
                    try await vault.save(Self.jsonData(document), accountUUID: profile.accountUUID)
                }
                let usage: ClaudeUsageSnapshot
                do {
                    usage = try await api.usage(accessToken: oauth.accessToken)
                } catch ProviderAPIError.httpStatus(401) {
                    // An unexpired token refused outright: the sign-in was revoked. On the active
                    // account this is what moves the machine to another one.
                    throw ClaudeAccountServiceError.credentialRejected
                }
                cache[profile.accountUUID] = CachedClaudeUsage(usage: usage, updatedAt: now)
                cacheChanged = true
                accounts.append(ClaudeAccountUsage(
                    accountUUID: profile.accountUUID,
                    email: profile.email,
                    isActive: isActive,
                    freshness: .fresh,
                    fiveHour: usage.fiveHour,
                    weekly: usage.weekly,
                    fable: usage.fable
                ))
            } catch let error as ClaudeAccountServiceError {
                // A vault copy that is missing or unreadable can never be switched to. Reading it
                // as stale on its cached numbers made it a target, the switch then failed, and the
                // box stayed stuck. The live login is never a target, so it keeps the stale read.
                let vaultCopyBroken = !isActive
                    && (error == .credentialMissing || error == .credentialMalformed)
                accounts.append(Self.fallbackAccount(
                    profile: profile,
                    isActive: isActive,
                    cached: cache[profile.accountUUID],
                    emptyFreshness: error == .credentialMalformed || error == .credentialMissing
                        ? .malformed
                        : .unavailable,
                    isRejected: error == .credentialRejected,
                    isBroken: vaultCopyBroken,
                    isUnverified: error == .liveLoginUnverified
                ))
            } catch {
                accounts.append(Self.fallbackAccount(
                    profile: profile,
                    isActive: isActive,
                    cached: cache[profile.accountUUID],
                    emptyFreshness: .unavailable
                ))
            }
        }
        if cacheChanged {
            try? saveCache(cache)
        }
        return accounts
    }

    /// Whether a profile is the login Claude Code is using now. UUIDs match in any case, as the
    /// vault and the switcher do, so the live login is never mistaken for a vault copy and refreshed.
    private static func isLiveLogin(
        _ profile: ClaudeProfile,
        active: (uuid: String?, email: String?)
    ) -> Bool {
        if let uuid = active.uuid, profile.accountUUID.caseInsensitiveCompare(uuid) == .orderedSame {
            return true
        }
        return !profile.email.isEmpty
            && profile.email.caseInsensitiveCompare(active.email ?? "") == .orderedSame
    }

    /// Guards a standby refresh, whatever the copy's label. A copy can hold the live login's
    /// tokens under another account's name (a split or interrupted switch, or a mislabeled
    /// capture), and refreshing it would rotate the refresh token Claude Code holds and sign it
    /// out. Read right before the refresh, since the poll's usage calls are network waits.
    /// Refused (`liveLoginUnverified`) unless `.claude.json` still names the poll's identity,
    /// the Keychain read (`live`, taken right before) worked, matches this poll's first guard read, and holds
    /// none of this copy's tokens. Each token is compared on its own, so a partial Keychain
    /// document still protects its copy.
    private func requireNotLiveLogin(
        _ copy: ClaudeOAuthCredential,
        live: Data?,
        atStart: Data?,
        active: (uuid: String?, email: String?)
    ) throws {
        guard
            let live,
            live == atStart,
            activeIdentity() == active,
            let oauth = (try? Self.jsonDocument(live))?["claudeAiOauth"] as? [String: Any]
        else {
            throw ClaudeAccountServiceError.liveLoginUnverified
        }
        let liveTokens = Set(
            ["accessToken", "refreshToken"].compactMap { oauth[$0] as? String }.filter { !$0.isEmpty }
        )
        // A Keychain document with no token at all says nothing about whose login is live.
        guard
            !liveTokens.isEmpty,
            !liveTokens.contains(copy.accessToken),
            !liveTokens.contains(copy.refreshToken)
        else {
            throw ClaudeAccountServiceError.liveLoginUnverified
        }
    }

    private func activeIdentity() -> (uuid: String?, email: String?) {
        guard
            let data = try? Data(contentsOf: statePath),
            let document = try? Self.jsonDocument(data),
            let account = document["oauthAccount"] as? [String: Any]
        else {
            return (nil, nil)
        }
        return (account["accountUuid"] as? String, account["emailAddress"] as? String)
    }

    private static func fallbackAccount(
        profile: ClaudeProfile,
        isActive: Bool,
        cached: CachedClaudeUsage?,
        emptyFreshness: UsageFreshness,
        isRejected: Bool = false,
        isBroken: Bool = false,
        isUnverified: Bool = false
    ) -> ClaudeAccountUsage {
        ClaudeAccountUsage(
            accountUUID: profile.accountUUID,
            email: profile.email,
            isActive: isActive,
            // Cached numbers stay on screen either way; only a usable credential reads as stale.
            // A copy the refresh guard refused may be the live login's twin, so it is no switch
            // target. It is unavailable (could not be verified), never malformed or rejected,
            // since nothing says its sign-in is dead and it must not raise a reauth.
            freshness: isRejected ? .rejected
                : isBroken ? .malformed
                : isUnverified ? .unavailable
                : cached == nil ? emptyFreshness : .stale,
            fiveHour: cached?.usage.fiveHour,
            weekly: cached?.usage.weekly,
            fable: cached?.usage.fable
        )
    }

    private static func oauth(
        from document: [String: Any],
        key: String
    ) throws -> ClaudeOAuthCredential {
        guard
            let raw = document[key] as? [String: Any],
            let accessToken = raw["accessToken"] as? String,
            !accessToken.isEmpty,
            let refreshToken = raw["refreshToken"] as? String,
            !refreshToken.isEmpty
        else {
            throw ClaudeAccountServiceError.credentialMalformed
        }
        let expiresAt = (raw["expiresAt"] as? NSNumber)?.int64Value
        return ClaudeOAuthCredential(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAtMilliseconds: expiresAt
        )
    }

    private static func jsonDocument(_ data: Data) throws -> [String: Any] {
        // Unparseable bytes are as unusable as a missing token, so both are malformed.
        guard
            let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            throw ClaudeAccountServiceError.credentialMalformed
        }
        return value
    }

    private static func jsonData(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    private func loadCache() -> [String: CachedClaudeUsage] {
        guard
            let data = try? Data(contentsOf: cachePath),
            let value = try? JSONDecoder().decode(ClaudeUsageCache.self, from: data),
            value.schemaVersion == 1
        else {
            return [:]
        }
        return value.accounts
    }

    private func saveCache(_ accounts: [String: CachedClaudeUsage]) throws {
        let directory = cachePath.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let temporary = directory.appending(path: ".native-claude-cache.\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try JSONEncoder().encode(
            ClaudeUsageCache(schemaVersion: 1, accounts: accounts)
        ).write(to: temporary)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: temporary.path
        )
        if rename(temporary.path, cachePath.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

public enum ClaudeAccountServiceError: Error, Equatable, Sendable {
    case credentialUnavailable
    /// The vault holds no copy for an enrolled account, so it cannot be switched to.
    case credentialMissing
    case credentialMalformed
    case credentialRejected
    /// The refresh guard could not prove a standby copy is not the live login, so it was not
    /// refreshed and is not offered as a switch target. It reads as unavailable, never as a
    /// dead sign-in.
    case liveLoginUnverified
}

private struct ClaudeUsageCache: Codable {
    let schemaVersion: Int
    let accounts: [String: CachedClaudeUsage]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case accounts
    }
}

private struct CachedClaudeUsage: Codable {
    let usage: ClaudeUsageSnapshot
    let updatedAt: Date
}
