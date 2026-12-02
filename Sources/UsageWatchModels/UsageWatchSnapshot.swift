import Foundation

public struct CodexSwitchRecommendation: Codable, Equatable, Sendable {
    public let accountID: String
    public let email: String
    public let triggeredWindows: Set<CodexWindowKind>

    public init(accountID: String, email: String, triggeredWindows: Set<CodexWindowKind>) {
        self.accountID = accountID
        self.email = email
        self.triggeredWindows = triggeredWindows
    }
}

/// The active Codex account is over a threshold and no other account can take over.
public struct CodexAllLimited: Codable, Equatable, Sendable {
    /// Soonest time any account is back under every threshold. Nil when unknown, including
    /// when an account could not be read, since that account might free up sooner.
    public let nextHeadroomAt: Date?

    public init(nextHeadroomAt: Date?) {
        self.nextHeadroomAt = nextHeadroomAt
    }
}

public struct UsageWatchSnapshot: Codable, Equatable, Sendable {
    public let updatedAt: Date
    public let claudeAccounts: [ClaudeAccountUsage]
    public let codexAccounts: [CodexAccountUsage]
    public let history: UsageHistorySummary?
    public let claudeRecommendation: ClaudeSwitchRecommendation?
    public let claudeAutomaticSwitch: ClaudeAutomaticSwitchEvent?
    public let codexRecommendation: CodexSwitchRecommendation?
    public let codexAutomaticSwitch: CodexAutomaticSwitchEvent?
    /// Set when Codex needs a switch and no account has headroom. Nothing switches.
    public let codexAllLimited: CodexAllLimited?
    /// Why the Claude selector could not act, when it could not. Nil when all is well.
    public let claudeSelectionOutcome: ClaudeSelectionOutcomeCode?
    public let hasProviderWarning: Bool

    public init(
        updatedAt: Date,
        claudeAccounts: [ClaudeAccountUsage],
        codexAccounts: [CodexAccountUsage],
        history: UsageHistorySummary?,
        claudeRecommendation: ClaudeSwitchRecommendation?,
        claudeAutomaticSwitch: ClaudeAutomaticSwitchEvent?,
        codexRecommendation: CodexSwitchRecommendation?,
        codexAutomaticSwitch: CodexAutomaticSwitchEvent? = nil,
        codexAllLimited: CodexAllLimited?,
        claudeSelectionOutcome: ClaudeSelectionOutcomeCode? = nil,
        hasProviderWarning: Bool
    ) {
        self.updatedAt = updatedAt
        self.claudeAccounts = claudeAccounts
        self.codexAccounts = codexAccounts
        self.history = history
        self.claudeRecommendation = claudeRecommendation
        self.claudeAutomaticSwitch = claudeAutomaticSwitch
        self.codexRecommendation = codexRecommendation
        self.codexAutomaticSwitch = codexAutomaticSwitch
        self.codexAllLimited = codexAllLimited
        self.claudeSelectionOutcome = claudeSelectionOutcome
        self.hasProviderWarning = hasProviderWarning
    }
}

/// The published shorthand for a Claude selection that could not produce a swap.
public enum ClaudeSelectionOutcomeCode: String, Codable, Equatable, Sendable {
    case noEligibleTarget = "no_eligible_target"
    case activeNotFresh = "active_not_fresh"
    case activeUnknown = "active_unknown"
    case paidFallbackReauthenticationRequired = "paid_fallback_reauthentication_required"
    case paidFallbackUnavailable = "paid_fallback_unavailable"
}

public enum ClaudeAutomaticSwitchOutcome: String, Codable, Equatable, Sendable {
    case switched
    case reauthenticationRequired
    case recoveryRequired
    case failed
}

public struct ClaudeAutomaticSwitchEvent: Codable, Equatable, Sendable {
    public let accountUUID: String
    public let email: String
    public let outcome: ClaudeAutomaticSwitchOutcome
    /// True on a `failed` switch that stopped because `.claude.json` could not confirm whose
    /// login is live; the next poll retries it. Optional and omitted otherwise, so the outcome
    /// enum keeps main's cases and older viewers, which skip unknown keys, still decode.
    public let identityUnverified: Bool?

    public init(
        accountUUID: String,
        email: String,
        outcome: ClaudeAutomaticSwitchOutcome,
        identityUnverified: Bool? = nil
    ) {
        self.accountUUID = accountUUID
        self.email = email
        self.outcome = outcome
        self.identityUnverified = identityUnverified
    }
}

public enum CodexAutomaticSwitchOutcome: String, Codable, Equatable, Sendable {
    case switched
    case reauthenticationRequired
    case paused
    case failed
}

public struct CodexAutomaticSwitchEvent: Codable, Equatable, Sendable {
    public let accountID: String
    public let email: String
    public let outcome: CodexAutomaticSwitchOutcome

    public init(accountID: String, email: String, outcome: CodexAutomaticSwitchOutcome) {
        self.accountID = accountID
        self.email = email
        self.outcome = outcome
    }
}
