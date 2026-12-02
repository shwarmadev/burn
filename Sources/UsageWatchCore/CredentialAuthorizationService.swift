import Foundation

public struct CredentialAuthorizationService: Sendable {
    private let secrets: any SecretStore

    public init(secrets: any SecretStore) {
        self.secrets = secrets
    }

    public func authorizationRequired(for keys: [SecretKey]) async -> [SecretKey] {
        var seen: Set<SecretKey> = []
        var required: [SecretKey] = []
        for key in keys where seen.insert(key).inserted {
            do {
                _ = try await secrets.readWithoutInteraction(key)
            } catch {
                required.append(key)
            }
        }
        return required
    }

    public func authorize(_ key: SecretKey) async throws {
        _ = try await secrets.read(key)
    }

    public static func credentialKeys(
        configuration: UsageWatchConfiguration,
        keychainAccount: String
    ) -> [SecretKey] {
        let codexKeys = configuration.codexProfiles.map {
            CodexCredentialVault.key(accountID: $0.accountID, keychainAccount: keychainAccount)
        }
        var seen: Set<SecretKey> = []
        return codexKeys.filter { seen.insert($0).inserted }
    }
}
