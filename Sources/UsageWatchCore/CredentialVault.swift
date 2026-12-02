import Foundation

public struct SecretKey: Hashable, Sendable {
    public let service: String
    public let account: String

    public init(service: String, account: String) {
        self.service = service
        self.account = account
    }
}

public protocol SecretStore: Sendable {
    func read(_ key: SecretKey) async throws -> Data?
    func write(_ value: Data, for key: SecretKey) async throws
    func delete(_ key: SecretKey) async throws
    func readWithoutInteraction(_ key: SecretKey) async throws -> Data?
    func writeWithoutInteraction(_ value: Data, for key: SecretKey) async throws
    func deleteWithoutInteraction(_ key: SecretKey) async throws
}

public extension SecretStore {
    func readWithoutInteraction(_ key: SecretKey) async throws -> Data? {
        try await read(key)
    }

    func writeWithoutInteraction(_ value: Data, for key: SecretKey) async throws {
        try await write(value, for: key)
    }

    func deleteWithoutInteraction(_ key: SecretKey) async throws {
        try await delete(key)
    }
}

public struct CodexCredentialVault: Sendable {
    private let secrets: any SecretStore
    private let keychainAccount: String

    public init(secrets: any SecretStore, keychainAccount: String) {
        self.secrets = secrets
        self.keychainAccount = keychainAccount
    }

    public func save(accountID: String, credential: Data) async throws {
        try validate(credential)
        try await secrets.write(credential, for: key(for: accountID))
    }

    public func load(accountID: String) async throws -> Data? {
        try await secrets.read(key(for: accountID))
    }

    public func forget(accountID: String) async throws {
        try await secrets.delete(key(for: accountID))
    }

    public func saveWithoutInteraction(accountID: String, credential: Data) async throws {
        try validate(credential)
        try await secrets.writeWithoutInteraction(credential, for: key(for: accountID))
    }

    public func loadWithoutInteraction(accountID: String) async throws -> Data? {
        try await secrets.readWithoutInteraction(key(for: accountID))
    }

    private func validate(_ credential: Data) throws {
        let value = try JSONSerialization.jsonObject(with: credential)
        guard
            let object = value as? [String: Any],
            object["tokens"] is [String: Any]
        else {
            throw CredentialVaultError.invalidCredential
        }
    }

    public static func key(accountID: String, keychainAccount: String) -> SecretKey {
        SecretKey(
            service: "usage-watch:codex:\(accountID)",
            account: keychainAccount
        )
    }

    private func key(for accountID: String) -> SecretKey {
        Self.key(accountID: accountID, keychainAccount: keychainAccount)
    }
}

public enum CredentialVaultError: Error {
    case invalidCredential
}
