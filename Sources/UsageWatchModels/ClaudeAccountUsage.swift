import Foundation

public struct UsageWindow: Codable, Equatable, Sendable {
    public let utilization: Double
    public let resetsAt: Date?

    public init(utilization: Double, resetsAt: Date?) {
        self.utilization = utilization
        self.resetsAt = resetsAt
    }
}

public enum UsageFreshness: String, Codable, Equatable, Sendable {
    case fresh
    case stale
    case unavailable
    case malformed
    /// The server refused the stored refresh token, so only a new sign-in can recover it.
    case rejected

    /// Reads a state added in a later build as stale, instead of rejecting the whole snapshot.
    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: value) ?? .stale
    }
}

public struct ClaudeAccountUsage: Codable, Equatable, Sendable {
    public let accountUUID: String
    public let email: String
    public let isActive: Bool
    public let freshness: UsageFreshness
    public let fiveHour: UsageWindow?
    public let weekly: UsageWindow?
    public let fable: UsageWindow?

    public init(
        accountUUID: String,
        email: String,
        isActive: Bool,
        freshness: UsageFreshness,
        fiveHour: UsageWindow?,
        weekly: UsageWindow?,
        fable: UsageWindow?
    ) {
        self.accountUUID = accountUUID
        self.email = email
        self.isActive = isActive
        self.freshness = freshness
        self.fiveHour = fiveHour
        self.weekly = weekly
        self.fable = fable
    }
}

public enum ClaudeUsageWindowKind: String, Codable, Equatable, Sendable {
    case fiveHour
    case weekly
    case fable
}

public struct ClaudeSwitchRecommendation: Codable, Equatable, Sendable {
    public let accountUUID: String
    public let email: String
    public let triggeredWindows: [ClaudeUsageWindowKind]

    public init(accountUUID: String, email: String, triggeredWindows: [ClaudeUsageWindowKind]) {
        self.accountUUID = accountUUID
        self.email = email
        self.triggeredWindows = triggeredWindows
    }
}
