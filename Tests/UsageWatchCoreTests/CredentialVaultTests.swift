import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Keychain credential vault")
struct CredentialVaultTests {
    @Test("stores each Codex credential under its account without exposing tokens in its key")
    func scopesCredentialsByAccount() async throws {
        let secrets = RecordingSecretStore()
        let vault = CodexCredentialVault(secrets: secrets, keychainAccount: "local-user")
        let credential = Data(#"{"tokens":{"access_token":"very-secret"}}"#.utf8)

        try await vault.save(accountID: "account-123", credential: credential)

        #expect(try await vault.load(accountID: "account-123") == credential)
        let keys = await secrets.writtenKeys
        #expect(keys == [.init(service: "usage-watch:codex:account-123", account: "local-user")])
        #expect(keys.allSatisfy { !$0.service.contains("very-secret") })
    }
}

private actor RecordingSecretStore: SecretStore {
    private var values: [SecretKey: Data] = [:]
    private(set) var writtenKeys: [SecretKey] = []

    func read(_ key: SecretKey) -> Data? {
        values[key]
    }

    func write(_ value: Data, for key: SecretKey) {
        values[key] = value
        writtenKeys.append(key)
    }

    func delete(_ key: SecretKey) {
        values[key] = nil
    }
}
