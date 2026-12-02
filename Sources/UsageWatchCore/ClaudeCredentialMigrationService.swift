import Foundation

public enum ClaudeCredentialMigrationStatus: String, Codable, Equatable, Sendable {
    case ready
    case migrated
    case reauthenticationRequired
    case invalidCredential
    case busy
    case migrationRequired
}

public struct ClaudeCredentialMigrationResult: Codable, Equatable, Sendable {
    public let accountUUID: String
    public let status: ClaudeCredentialMigrationStatus

    public init(accountUUID: String, status: ClaudeCredentialMigrationStatus) {
        self.accountUUID = accountUUID
        self.status = status
    }

    enum CodingKeys: String, CodingKey {
        case accountUUID = "account_uuid"
        case status
    }
}

public actor ClaudeCredentialMigrationService {
    private let legacySecrets: any SecretStore
    private let vault: any ClaudeCredentialVault
    private let keychainAccount: String
    private let lockPath: URL
    private let sharedCredentials: (any ClaudeSharedCredentialStoring)?
    private let state: (any ClaudeStateStoring)?

    public init(
        legacySecrets: any SecretStore,
        vault: any ClaudeCredentialVault,
        keychainAccount: String,
        lockPath: URL,
        sharedCredentials: (any ClaudeSharedCredentialStoring)? = nil,
        state: (any ClaudeStateStoring)? = nil
    ) {
        self.legacySecrets = legacySecrets
        self.vault = vault
        self.keychainAccount = keychainAccount
        self.lockPath = lockPath
        self.sharedCredentials = sharedCredentials
        self.state = state
    }

    public func migrate(profiles: [ClaudeProfile]) async -> [ClaudeCredentialMigrationResult] {
        let lock: ApplicationLock
        do {
            lock = try ApplicationLock.acquire(at: lockPath)
        } catch {
            return profiles.map {
                ClaudeCredentialMigrationResult(accountUUID: $0.accountUUID, status: .busy)
            }
        }
        defer { lock.release() }
        let activeCapture = await activeProfileCapture(profiles: profiles)
        var results: [ClaudeCredentialMigrationResult] = []
        results.reserveCapacity(profiles.count)
        for profile in profiles {
            let status = await migrate(profile: profile, activeCapture: activeCapture)
            results.append(ClaudeCredentialMigrationResult(
                accountUUID: profile.accountUUID,
                status: status
            ))
        }
        return results
    }

    public func readiness(profiles: [ClaudeProfile]) async -> [ClaudeCredentialMigrationResult] {
        let lock: ApplicationLock
        do {
            lock = try ApplicationLock.acquire(at: lockPath)
        } catch {
            return profiles.map {
                ClaudeCredentialMigrationResult(accountUUID: $0.accountUUID, status: .busy)
            }
        }
        defer { lock.release() }
        var results: [ClaudeCredentialMigrationResult] = []
        results.reserveCapacity(profiles.count)
        for profile in profiles {
            let status: ClaudeCredentialMigrationStatus
            do {
                status = try await vault.load(accountUUID: profile.accountUUID) == nil
                    ? .migrationRequired
                    : .ready
            } catch {
                status = .invalidCredential
            }
            results.append(.init(accountUUID: profile.accountUUID, status: status))
        }
        return results
    }

    private func migrate(
        profile: ClaudeProfile,
        activeCapture: (accountUUID: String, data: Data)?
    ) async -> ClaudeCredentialMigrationStatus {
        do {
            if try await vault.load(accountUUID: profile.accountUUID) != nil {
                return .ready
            }
        } catch {
            return .invalidCredential
        }

        if let activeCapture,
           activeCapture.accountUUID.caseInsensitiveCompare(profile.accountUUID) == .orderedSame {
            do {
                try await vault.save(activeCapture.data, accountUUID: profile.accountUUID)
                return .migrated
            } catch {
                return .invalidCredential
            }
        }

        let legacy: Data?
        do {
            legacy = try await legacySecrets.readWithoutInteraction(SecretKey(
                service: profile.keychainService,
                account: keychainAccount
            ))
        } catch {
            return .reauthenticationRequired
        }
        guard let legacy else {
            return .reauthenticationRequired
        }
        do {
            try await vault.save(legacy, accountUUID: profile.accountUUID)
            guard try await vault.load(accountUUID: profile.accountUUID) == legacy else {
                return .invalidCredential
            }
            return .migrated
        } catch {
            return .invalidCredential
        }
    }

    private func activeProfileCapture(
        profiles: [ClaudeProfile]
    ) async -> (accountUUID: String, data: Data)? {
        guard let sharedCredentials, let state else { return nil }
        // Nil when the owner cannot be proven; the profile then falls back to its legacy copy.
        return try? await ClaudeCredentialDocuments.liveCapture(
            shared: sharedCredentials,
            state: state,
            profiles: profiles
        )
    }
}
