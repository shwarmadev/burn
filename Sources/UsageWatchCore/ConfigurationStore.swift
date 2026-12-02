import Darwin
import Foundation

public struct ConfigurationUpdate: Equatable, Sendable {
    public let pollInterval: TimeInterval?
    public let claudeThresholds: ClaudeThresholds?
    public let codexThresholds: UsageThresholds?
    public let activeCodexAccountID: ConfigurationValue<String>
    /// Adds the profile, or updates the existing entry with the same account (case-insensitive UUID).
    public let enrollClaudeProfile: ClaudeProfile?
    /// Adds the profile as standby, or updates the existing entry with the same account ID.
    /// Never changes `active_account_id`; the user switches explicitly afterwards.
    public let enrollCodexProfile: CodexProfile?
    public let usageOnly: Bool?

    public init(
        pollInterval: TimeInterval? = nil,
        claudeThresholds: ClaudeThresholds? = nil,
        codexThresholds: UsageThresholds? = nil,
        activeCodexAccountID: ConfigurationValue<String> = .unchanged,
        enrollClaudeProfile: ClaudeProfile? = nil,
        enrollCodexProfile: CodexProfile? = nil,
        usageOnly: Bool? = nil
    ) {
        self.pollInterval = pollInterval
        self.claudeThresholds = claudeThresholds
        self.codexThresholds = codexThresholds
        self.activeCodexAccountID = activeCodexAccountID
        self.enrollClaudeProfile = enrollClaudeProfile
        self.enrollCodexProfile = enrollCodexProfile
        self.usageOnly = usageOnly
    }
}

public enum ConfigurationValue<Value: Equatable & Sendable>: Equatable, Sendable {
    case unchanged
    case set(Value?)
}

public struct ConfigurationStore: Sendable {
    private let path: URL
    private let lockPath: URL

    public init(path: URL) {
        self.path = path
        lockPath = path.deletingLastPathComponent().appending(path: "config.lock")
    }

    /// A fresh machine has no config file yet; that is an empty configuration, not an error.
    public func load() throws -> UsageWatchConfiguration {
        guard FileManager.default.fileExists(atPath: path.path) else {
            return try UsageWatchConfiguration.decode(Data("{}".utf8))
        }
        return try UsageWatchConfiguration.decode(Data(contentsOf: path))
    }

    /// The ops settings from the same file. Fails exactly when `load()` fails.
    public func loadOps() throws -> OpsConfiguration {
        guard FileManager.default.fileExists(atPath: path.path) else {
            return try OpsConfiguration.decode(Data("{}".utf8))
        }
        return try OpsConfiguration.decode(Data(contentsOf: path))
    }

    /// Both views from one read of the file, for callers that need them to agree.
    public func loadWithOps() throws -> (core: UsageWatchConfiguration, ops: OpsConfiguration) {
        let data = FileManager.default.fileExists(atPath: path.path)
            ? try Data(contentsOf: path)
            : Data("{}".utf8)
        return (try UsageWatchConfiguration.decode(data), try OpsConfiguration.decode(data))
    }

    public func update(_ update: ConfigurationUpdate, now: Date = Date()) throws {
        if let pollInterval = update.pollInterval, pollInterval < 60 {
            throw ConfigurationStoreError.pollIntervalBelowMinimum
        }
        if let thresholds = update.claudeThresholds {
            try validate(thresholds.fiveHour)
            try validate(thresholds.weekly)
        }
        if let thresholds = update.codexThresholds {
            try validate(thresholds.shortWindow)
            try validate(thresholds.weekly)
        }
        try withExclusiveLock {
            var document = try loadDocument()
            if let pollInterval = update.pollInterval {
                document["interval"] = pollInterval
            }
            if let usageOnly = update.usageOnly {
                document["usage_only"] = usageOnly
            }
            if let thresholds = update.claudeThresholds {
                document["five_hour_threshold"] = thresholds.fiveHour
                document["weekly_threshold"] = thresholds.weekly
            }
            var codex = document["codex"] as? [String: Any] ?? [:]
            if let thresholds = update.codexThresholds {
                codex["thresholds"] = [
                    "short_window": thresholds.shortWindow,
                    "weekly": thresholds.weekly,
                ]
            }
            if case let .set(accountID) = update.activeCodexAccountID {
                codex["active_account_id"] = accountID ?? NSNull()
            }
            if let profile = update.enrollCodexProfile {
                var profiles = codex["profiles"] as? [[String: Any]] ?? []
                Self.upsert(
                    &profiles,
                    matching: { $0["account_id"] as? String == profile.accountID },
                    fields: [
                        "account_id": profile.accountID,
                        "email": profile.email,
                        "plan": profile.plan,
                    ],
                    insertOnly: ["enrolled_at": Self.timestamp(now)]
                )
                codex["profiles"] = profiles
            }
            if update.codexThresholds != nil
                || update.activeCodexAccountID != .unchanged
                || update.enrollCodexProfile != nil {
                document["codex"] = codex
            }
            if let profile = update.enrollClaudeProfile {
                var profiles = document["claude_profiles"] as? [[String: Any]] ?? []
                Self.upsert(
                    &profiles,
                    matching: {
                        ($0["account_uuid"] as? String)?
                            .caseInsensitiveCompare(profile.accountUUID) == .orderedSame
                    },
                    fields: [
                        "account_uuid": profile.accountUUID,
                        "email": profile.email,
                        "keychain_service": profile.keychainService,
                    ]
                )
                document["claude_profiles"] = profiles
            }
            try save(document)
        }
    }

    /// Updates the first matching entry in place (keeping any fields the app does not own,
    /// such as legacy `enrolled_at`), otherwise appends `fields` plus `insertOnly`.
    private static func upsert(
        _ profiles: inout [[String: Any]],
        matching: ([String: Any]) -> Bool,
        fields: [String: Any],
        insertOnly: [String: Any] = [:]
    ) {
        if let index = profiles.firstIndex(where: matching) {
            profiles[index].merge(fields) { _, updated in updated }
        } else {
            profiles.append(fields.merging(insertOnly) { current, _ in current })
        }
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private func validate(_ threshold: Double) throws {
        guard threshold.isFinite, (0...100).contains(threshold) else {
            throw ConfigurationStoreError.thresholdOutsideRange
        }
    }

    private func loadDocument() throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: path.path) else {
            return [:]
        }
        let value = try JSONSerialization.jsonObject(with: Data(contentsOf: path))
        guard let document = value as? [String: Any] else {
            throw ConfigurationStoreError.invalidDocument
        }
        return document
    }

    private func save(_ document: [String: Any]) throws {
        let directory = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directory.path
        )
        let temporaryPath = directory.appending(
            path: ".\(path.lastPathComponent).\(UUID().uuidString).tmp"
        )
        defer { try? FileManager.default.removeItem(at: temporaryPath) }
        let data = try JSONSerialization.data(
            withJSONObject: document,
            options: [.prettyPrinted, .sortedKeys]
        )
        try data.write(to: temporaryPath)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: temporaryPath.path
        )
        if rename(temporaryPath.path, path.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func withExclusiveLock<Result>(_ operation: () throws -> Result) throws -> Result {
        let directory = lockPath.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let descriptor = open(lockPath.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { flock(descriptor, LOCK_UN) }
        return try operation()
    }
}

public enum ConfigurationStoreError: Error {
    case invalidDocument
    case pollIntervalBelowMinimum
    case thresholdOutsideRange
}
