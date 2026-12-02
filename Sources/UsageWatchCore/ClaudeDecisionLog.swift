import Darwin
import Foundation
import UsageWatchModels

/// What drove the decision. Every refresh runs on the poll loop; `blockNote` means a live
/// block on the active account was in play, whether or not a note woke the app up, so the
/// log never disagrees with the selector about why an account was swapped.
public enum ClaudeDecisionTrigger: String, Codable, Equatable, Sendable {
    case poll
    case blockNote = "block_note"
}

/// What the app did about the active Claude account on one refresh.
public enum ClaudeDecisionOutcome: String, Codable, Equatable, Sendable {
    case switched
    case paidFallback = "paid_fallback"
    case alreadyActive = "already_active"
    case notTriggered = "not_triggered"
    case noEligibleTarget = "no_eligible_target"
    case activeNotFresh = "active_not_fresh"
    case activeUnknown = "active_unknown"
    case lockBusy = "lock_busy"
    case attemptLatched = "attempt_latched"
    case switchingDisabled = "switching_disabled"
    case switchFailed = "switch_failed"
    case reauthenticationRequired = "reauthentication_required"
    case targetCheckFailed = "target_check_failed"
    case paidFallbackUnavailable = "paid_fallback_unavailable"
    case recoveryRequired = "recovery_required"
    /// `.claude.json` could not prove whose login is live. Retried next poll, like `lockBusy`.
    case liveIdentityUnverified = "live_identity_unverified"
}

/// One account as the selector saw it. Identity and percentages only, never a credential.
public struct ClaudeDecisionAccount: Codable, Equatable, Sendable {
    public let accountUUID: String
    public let email: String
    public let isActive: Bool
    public let freshness: UsageFreshness
    public let fiveHour: Double?
    public let weekly: Double?
    public let fable: Double?
    /// When an unexpired limit block on this account lifts. Nil when it is not blocked.
    public let blockedUntil: Date?

    public init(
        accountUUID: String,
        email: String,
        isActive: Bool,
        freshness: UsageFreshness,
        fiveHour: Double?,
        weekly: Double?,
        fable: Double?,
        blockedUntil: Date?
    ) {
        self.accountUUID = accountUUID
        self.email = email
        self.isActive = isActive
        self.freshness = freshness
        self.fiveHour = fiveHour
        self.weekly = weekly
        self.fable = fable
        self.blockedUntil = blockedUntil
    }

    enum CodingKeys: String, CodingKey {
        case accountUUID = "account_uuid"
        case email
        case isActive = "is_active"
        case freshness
        case fiveHour = "five_hour"
        case weekly
        case fable
        case blockedUntil = "blocked_until"
    }
}

/// A live limit block the decision took into account. `limitType` is the raw block-note
/// value, so a type added later still reads back as itself.
public struct ClaudeDecisionBlock: Codable, Equatable, Sendable {
    public let accountUUID: String
    public let limitType: String
    public let resetsAt: Date

    public init(accountUUID: String, limitType: String, resetsAt: Date) {
        self.accountUUID = accountUUID
        self.limitType = limitType
        self.resetsAt = resetsAt
    }

    enum CodingKeys: String, CodingKey {
        case accountUUID = "account_uuid"
        case limitType = "limit_type"
        case resetsAt = "resets_at"
    }
}

/// One line of the decision log: everything the selector knew, and what it decided.
public struct ClaudeDecisionLogEntry: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let time: Date
    public let host: String
    public let trigger: ClaudeDecisionTrigger
    public let activeAccountUUID: String?
    public let accounts: [ClaudeDecisionAccount]
    public let thresholds: ClaudeThresholds
    public let blocks: [ClaudeDecisionBlock]
    public let outcome: ClaudeDecisionOutcome
    public let targetAccountUUID: String?
    public let triggeredWindows: [ClaudeUsageWindowKind]
    public let attemptID: String?

    public init(
        schemaVersion: Int = 1,
        time: Date,
        host: String,
        trigger: ClaudeDecisionTrigger,
        activeAccountUUID: String?,
        accounts: [ClaudeDecisionAccount],
        thresholds: ClaudeThresholds,
        blocks: [ClaudeDecisionBlock],
        outcome: ClaudeDecisionOutcome,
        targetAccountUUID: String?,
        triggeredWindows: [ClaudeUsageWindowKind],
        attemptID: String?
    ) {
        self.schemaVersion = schemaVersion
        self.time = time
        self.host = host
        self.trigger = trigger
        self.activeAccountUUID = activeAccountUUID
        self.accounts = accounts
        self.thresholds = thresholds
        self.blocks = blocks
        self.outcome = outcome
        self.targetAccountUUID = targetAccountUUID
        self.triggeredWindows = triggeredWindows
        self.attemptID = attemptID
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case time
        case host
        case trigger
        case activeAccountUUID = "active_account_uuid"
        case accounts
        case thresholds
        case blocks
        case outcome
        case targetAccountUUID = "target_account_uuid"
        case triggeredWindows = "triggered_windows"
        case attemptID = "attempt_id"
    }
}

/// Append-only JSON Lines record of why the app did or did not swap Claude accounts.
/// Separate from the swap log on purpose: this one writes on every refresh, so it
/// rotates, and it must survive a line it cannot read.
public struct ClaudeDecisionLog: Sendable {
    public let path: URL
    private let rotateAtBytes: Int

    public init(path: URL, rotateAtBytes: Int = 2 << 20) {
        self.path = path
        self.rotateAtBytes = rotateAtBytes
    }

    public func append(_ entry: ClaudeDecisionLogEntry) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        var line = try encoder.encode(entry)
        line.append(0x0A)
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        rotateIfNeeded()
        let descriptor = open(path.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        // One write per line, so O_APPEND keeps concurrent writers from interleaving.
        let written = line.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        guard written == line.count else {
            throw POSIXError(written < 0 ? POSIXErrorCode(rawValue: errno) ?? .EIO : .EIO)
        }
    }

    /// Tolerant on purpose: a torn final line must not hide every decision before it.
    public func entries() throws -> [ClaudeDecisionLogEntry] {
        guard FileManager.default.fileExists(atPath: path.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try Data(contentsOf: path)
            .split(separator: 0x0A)
            .compactMap { try? decoder.decode(ClaudeDecisionLogEntry.self, from: Data($0)) }
    }

    /// Keeps exactly one previous generation. `rename` replaces it, so nothing is left
    /// to clean up and the log can never grow without a bound.
    private func rotateIfNeeded() {
        guard
            let size = try? FileManager.default.attributesOfItem(atPath: path.path)[.size] as? Int,
            size >= rotateAtBytes
        else {
            return
        }
        _ = rename(path.path, Self.previousGeneration(of: path).path)
    }

    static func previousGeneration(of path: URL) -> URL {
        let name = path.deletingPathExtension().lastPathComponent
        let fileExtension = path.pathExtension
        return path.deletingLastPathComponent().appending(
            path: fileExtension.isEmpty ? "\(name).1" : "\(name).1.\(fileExtension)"
        )
    }
}
