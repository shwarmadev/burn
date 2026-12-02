import Foundation
import LocalAuthentication
import NonInteractiveKeychainBridge
import Security

public actor MacKeychainSecretStore: SecretStore {
    public static let protectedClaudeCredentialService = "Claude Code-credentials"

    public init() {}

    public func read(_ key: SecretKey) throws -> Data? {
        try read(key, allowsInteraction: true)
    }

    public func readWithoutInteraction(_ key: SecretKey) throws -> Data? {
        try Self.validateAccess(to: key)
        let service = Array(key.service.utf8)
        let account = Array(key.account.utf8)
        var bytes: UnsafeMutablePointer<UInt8>?
        var length = 0
        var found = false
        let status = service.withUnsafeBufferPointer { serviceBuffer in
            account.withUnsafeBufferPointer { accountBuffer in
                FLReadGenericPasswordWithoutInteraction(
                    serviceBuffer.baseAddress,
                    serviceBuffer.count,
                    accountBuffer.baseAddress,
                    accountBuffer.count,
                    &bytes,
                    &length,
                    &found
                )
            }
        }
        defer {
            if let bytes {
                FLFreeKeychainBytes(bytes)
            }
        }
        guard status == errSecSuccess else {
            throw KeychainError(status: status)
        }
        guard found else { return nil }
        guard let bytes else { return Data() }
        return Data(bytes: bytes, count: length)
    }

    private func read(_ key: SecretKey, allowsInteraction: Bool) throws -> Data? {
        try Self.validateAccess(to: key)
        var result: CFTypeRef?
        let status = SecItemCopyMatching(
            query(for: key, returningData: true, allowsInteraction: allowsInteraction) as CFDictionary,
            &result
        )
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data else {
            throw KeychainError(status: status)
        }
        return data
    }

    public func write(_ value: Data, for key: SecretKey) throws {
        try write(value, for: key, allowsInteraction: true)
    }

    public func writeWithoutInteraction(_ value: Data, for key: SecretKey) throws {
        try withInteractionDisabled {
            try write(value, for: key, allowsInteraction: false)
        }
    }

    private func write(_ value: Data, for key: SecretKey, allowsInteraction: Bool) throws {
        try Self.validateAccess(to: key)
        var attributes = query(for: key, returningData: false, allowsInteraction: allowsInteraction)
        attributes[kSecValueData] = value
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let updateStatus = SecItemUpdate(
                query(for: key, returningData: false, allowsInteraction: allowsInteraction) as CFDictionary,
                [kSecValueData: value] as CFDictionary
            )
            guard updateStatus == errSecSuccess else {
                throw KeychainError(status: updateStatus)
            }
            return
        }
        guard status == errSecSuccess else {
            throw KeychainError(status: status)
        }
    }

    public func delete(_ key: SecretKey) throws {
        try delete(key, allowsInteraction: true)
    }

    public func deleteWithoutInteraction(_ key: SecretKey) throws {
        try withInteractionDisabled {
            try delete(key, allowsInteraction: false)
        }
    }

    private func delete(_ key: SecretKey, allowsInteraction: Bool) throws {
        try Self.validateAccess(to: key)
        let status = SecItemDelete(
            query(for: key, returningData: false, allowsInteraction: allowsInteraction) as CFDictionary
        )
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status)
        }
    }

    private func query(
        for key: SecretKey,
        returningData: Bool,
        allowsInteraction: Bool
    ) -> [CFString: Any] {
        var value: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: key.service,
            kSecAttrAccount: key.account,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        if returningData {
            value[kSecReturnData] = true
        }
        if !allowsInteraction {
            let context = LAContext()
            context.interactionNotAllowed = true
            value[kSecUseAuthenticationContext] = context
            // Legacy items need this policy in addition to LAContext. The exported raw
            // values avoid deprecated Swift symbols while retaining fail-without-UI behavior.
            value["u_AuthUI" as CFString] = "u_AuthUIF"
        }
        return value
    }

    private func withInteractionDisabled<T>(_ operation: () throws -> T) throws -> T {
        var previousInteraction = true
        let readStatus = FLGetKeychainInteractionAllowed(&previousInteraction)
        guard readStatus == errSecSuccess else {
            throw KeychainError(status: readStatus)
        }
        let disableStatus = FLSetKeychainInteractionAllowed(false)
        guard disableStatus == errSecSuccess else {
            throw KeychainError(status: disableStatus)
        }
        do {
            let result = try operation()
            let restoreStatus = FLSetKeychainInteractionAllowed(previousInteraction)
            guard restoreStatus == errSecSuccess else {
                throw KeychainError(status: restoreStatus)
            }
            return result
        } catch {
            _ = FLSetKeychainInteractionAllowed(previousInteraction)
            throw error
        }
    }

    private static func validateAccess(to key: SecretKey) throws {
        guard key.service != protectedClaudeCredentialService else {
            throw ProtectedSecretAccessError.sharedClaudeCredential
        }
    }
}

public enum ProtectedSecretAccessError: Error, Equatable, Sendable {
    case sharedClaudeCredential
}

public struct KeychainError: Error, Equatable, Sendable {
    public let status: OSStatus

    public init(status: OSStatus) {
        self.status = status
    }
}
