import Foundation

public struct CodexAccountUsage: Codable, Equatable, Sendable {
    public let accountID: String
    public let email: String
    public let isActive: Bool
    public let freshness: UsageFreshness
    public let shortWindow: UsageWindow?
    public let weekly: UsageWindow?
    public let plan: String
    public let availableResetCredits: Int?
    /// Soonest-first expiries of the available credits; `nil` when only the count is known.
    public let resetCreditExpiries: [Date]?
    public let issue: CodexUsageIssue?

    public init(
        accountID: String,
        email: String,
        isActive: Bool,
        freshness: UsageFreshness,
        shortWindow: UsageWindow?,
        weekly: UsageWindow?,
        plan: String = "unknown",
        availableResetCredits: Int? = nil,
        resetCreditExpiries: [Date]? = nil,
        issue: CodexUsageIssue? = nil
    ) {
        self.accountID = accountID
        self.email = email
        self.isActive = isActive
        self.freshness = freshness
        self.shortWindow = shortWindow
        self.weekly = weekly
        self.plan = plan
        self.availableResetCredits = availableResetCredits
        self.resetCreditExpiries = resetCreditExpiries
        self.issue = issue
    }
}

public enum CodexUsageIssue: String, Codable, Equatable, Sendable {
    case cliUnavailable
    case credentialUnavailable
    case identityMismatch
    case keychainUnavailable
    case requestFailed
    case timedOut
    case signedOut
    case unsupportedAccount
    case invalidResponse
    case unknown
}

public enum CodexWindowKind: String, CaseIterable, Codable, Hashable, Sendable {
    case shortWindow
    case weekly
}
