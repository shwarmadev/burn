import Foundation

public struct ClaudeProfile: Codable, Equatable, Sendable {
    public let accountUUID: String
    public let email: String
    public let keychainService: String

    public init(accountUUID: String, email: String, keychainService: String) {
        self.accountUUID = accountUUID
        self.email = email
        self.keychainService = keychainService
    }

    enum CodingKeys: String, CodingKey {
        case accountUUID = "account_uuid"
        case email
        case keychainService = "keychain_service"
    }

    /// Legacy Keychain service name; only read when migrating pre-vault credentials.
    public static func keychainService(accountUUID: String) -> String {
        "claude-plan-watch:claude:\(accountUUID)"
    }
}

public struct CodexProfile: Codable, Equatable, Sendable {
    public let accountID: String
    public let email: String
    public let plan: String

    public init(accountID: String, email: String, plan: String) {
        self.accountID = accountID
        self.email = email
        self.plan = plan
    }

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case email
        case plan
    }
}

public struct UsageThresholds: Codable, Equatable, Sendable {
    public let shortWindow: Double
    public let weekly: Double

    enum CodingKeys: String, CodingKey {
        case shortWindow = "short_window"
        case weekly
    }
}

/// Controls the full-host restart used after a host software update. Credential changes use
/// guarded, per-Codex-session stops instead. Stored under the legacy `codex.t3_restart` key.
public struct T3RestartSettings: Codable, Equatable, Sendable {
    public let enabled: Bool
    public let interruptRunning: Bool

    public init(enabled: Bool, interruptRunning: Bool) {
        self.enabled = enabled
        self.interruptRunning = interruptRunning
    }

    public static let `default` = Self(enabled: true, interruptRunning: false)

    enum CodingKeys: String, CodingKey {
        case enabled
        case interruptRunning = "interrupt_running"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? Self.default.enabled
        interruptRunning = try container.decodeIfPresent(Bool.self, forKey: .interruptRunning)
            ?? Self.default.interruptRunning
    }
}

public struct UsageWatchConfiguration: Equatable, Sendable {
    /// Seconds between polls. Loading clamps it to at least `minimumPollInterval`, so a hand-edited
    /// config cannot make the app hammer the usage APIs.
    public let pollInterval: TimeInterval
    /// Matches the minimum `ConfigurationStore.update` enforces on writes.
    public static let minimumPollInterval: TimeInterval = 60
    public let claudeThresholds: ClaudeThresholds
    public let claudeProfiles: [ClaudeProfile]
    /// Reserve account with paid usage enabled. It is used only when no subscription
    /// account is eligible.
    public let claudePaidFallbackAccountUUID: String?
    public let codexProfiles: [CodexProfile]
    public let activeCodexAccountID: String?
    public let codexThresholds: UsageThresholds
    /// Usage and credit display only: no automatic or manual account switching, no T3
    /// session control, no alert emails. Defaults on so a fresh copy never rewrites credentials.
    public let usageOnly: Bool

    public static func decode(_ data: Data) throws -> Self {
        let stored = try JSONDecoder().decode(StoredConfiguration.self, from: data)
        let baseThreshold = stored.threshold ?? 97
        return Self(
            pollInterval: max(stored.interval?.value.flatMap { $0.isFinite ? $0 : nil } ?? 300, minimumPollInterval),
            claudeThresholds: ClaudeThresholds(
                fiveHour: stored.fiveHourThreshold ?? baseThreshold,
                weekly: stored.weeklyThreshold ?? baseThreshold
            ),
            claudeProfiles: stored.claudeProfiles ?? [],
            claudePaidFallbackAccountUUID: stored.claudePaidFallbackAccountUUID.flatMap {
                $0.isEmpty ? nil : $0
            },
            codexProfiles: stored.codex?.profiles ?? [],
            activeCodexAccountID: stored.codex?.activeAccountID,
            codexThresholds: stored.codex?.thresholds ?? UsageThresholds(
                shortWindow: 97,
                weekly: 97
            ),
            usageOnly: stored.usageOnly ?? true
        )
    }
}

/// The owner's private ops settings. They live in the same config.json as the core
/// settings, so this decodes the same stored shape: a file one rejects, the other
/// rejects too, exactly as when these were fields of `UsageWatchConfiguration`.
/// Stays in UsageWatchCore; the owner's ops read it.
public struct OpsConfiguration: Equatable, Sendable {
    public let t3Restart: T3RestartSettings
    /// Tailscale host of the box whose status folder the Box view reads over ssh.
    /// Nil on the box itself, which reads the folder locally.
    public let boxHost: String?
    /// Send issue decisions to `boxHost` over ssh (the Linux box). Off by default, and
    /// ignored without a box host. See `AgentBoardWriter`.
    public let boxWritesOverSSH: Bool
    /// Port a read-only viewer fetches this machine's snapshot from, on the tailnet
    /// address only. Nil, the default, publishes nothing at all.
    public let mobilePort: Int?
    /// Shared bearer credential for the sole mobile mutation: changing an issue status.
    /// Invalid or missing values leave snapshots readable and disable remote writes.
    public let mobileActionToken: String?

    public static func decode(_ data: Data) throws -> Self {
        let stored = try JSONDecoder().decode(StoredConfiguration.self, from: data)
        return Self(
            t3Restart: stored.codex?.t3Restart ?? .default,
            boxHost: stored.boxHost.flatMap { $0.isEmpty ? nil : $0 },
            boxWritesOverSSH: stored.boxWritesOverSSH ?? false,
            mobilePort: stored.mobilePort,
            mobileActionToken: validMobileActionToken(stored.mobileActionToken)
        )
    }

    private static func validMobileActionToken(_ value: String?) -> String? {
        guard let value, (43...128).contains(value.utf8.count) else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard value.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return value
    }
}

/// A number that reads as nil instead of failing the whole config: a quoted "NaN" or
/// "Infinity", an overflow like 1e309, or any other non-number.
private struct LenientNumber: Decodable {
    let value: Double?

    init(from decoder: any Decoder) throws {
        value = try? decoder.singleValueContainer().decode(Double.self)
    }
}

/// The whole file as both `UsageWatchConfiguration` and `OpsConfiguration` read it.
/// Ops keys stay here so a bad ops value still fails the core load, as before.
/// Read only: writers edit the raw JSON in `ConfigurationStore`, so keys survive.
private struct StoredConfiguration: Decodable {
    let interval: LenientNumber?
    let threshold: Double?
    let fiveHourThreshold: Double?
    let weeklyThreshold: Double?
    let claudeProfiles: [ClaudeProfile]?
    let claudePaidFallbackAccountUUID: String?
    let codex: StoredCodexConfiguration?
    let usageOnly: Bool?
    let boxHost: String?
    let boxWritesOverSSH: Bool?
    let mobilePort: Int?
    let mobileActionToken: String?

    enum CodingKeys: String, CodingKey {
        case interval
        case threshold
        case fiveHourThreshold = "five_hour_threshold"
        case weeklyThreshold = "weekly_threshold"
        case claudeProfiles = "claude_profiles"
        case claudePaidFallbackAccountUUID = "claude_paid_fallback_account_uuid"
        case codex
        case usageOnly = "usage_only"
        case boxHost = "box_host"
        case boxWritesOverSSH = "box_writes_over_ssh"
        case mobilePort = "mobile_port"
        case mobileActionToken = "mobile_action_token"
    }
}

private struct StoredCodexConfiguration: Decodable {
    let activeAccountID: String?
    let thresholds: UsageThresholds?
    let profiles: [CodexProfile]?
    let t3Restart: T3RestartSettings?

    enum CodingKeys: String, CodingKey {
        case activeAccountID = "active_account_id"
        case thresholds
        case profiles
        case t3Restart = "t3_restart"
    }
}
