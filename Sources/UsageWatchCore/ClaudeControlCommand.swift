import Foundation

public enum ClaudeControlOperation: String, Codable, Equatable, Sendable {
    case migrate
    case switchAccount = "switch"
}

public struct ClaudeControlRequest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let operation: ClaudeControlOperation
    public let accountUUID: String?

    public init(
        schemaVersion: Int = 1,
        operation: ClaudeControlOperation,
        accountUUID: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.operation = operation
        self.accountUUID = accountUUID
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case operation
        case accountUUID = "account_uuid"
    }
}

public struct ClaudeControlResponse: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let success: Bool
    public let code: String
    public let accountUUID: String?
    public let email: String?
    public let migrations: [ClaudeCredentialMigrationResult]?

    public init(
        schemaVersion: Int = 1,
        success: Bool,
        code: String,
        accountUUID: String? = nil,
        email: String? = nil,
        migrations: [ClaudeCredentialMigrationResult]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.success = success
        self.code = code
        self.accountUUID = accountUUID
        self.email = email
        self.migrations = migrations
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case success
        case code
        case accountUUID = "account_uuid"
        case email
        case migrations
    }
}

/// Usage-only mode never rewrites credentials, so the command refuses a switch the
/// same way the app does. Migration only moves stored copies and stays allowed.
public enum ClaudeControlGuard {
    public static func rejection(
        operation: ClaudeControlOperation,
        usageOnly: Bool
    ) -> ClaudeControlResponse? {
        guard usageOnly, operation == .switchAccount else { return nil }
        return ClaudeControlResponse(success: false, code: "switching_disabled")
    }
}
