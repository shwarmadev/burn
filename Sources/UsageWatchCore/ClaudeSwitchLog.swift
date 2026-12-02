import Darwin
import Foundation
import UsageWatchModels

/// Why a Claude swap was asked for.
public enum ClaudeSwitchReason: Equatable, Sendable {
    /// Picked in the app.
    case manual
    /// Sent through the Claude helper command (`burn-claude`, or an older helper sharing these files).
    case command
    /// A browser sign-in (reauthenticate or add) replaced the live login.
    case signIn
    /// The active account crossed a usage threshold.
    case automatic([ClaudeSwitchTrigger])
    /// Claude Code hard-blocked the active account on the named window.
    case limitBlock(ClaudeLimitType)
    /// The active account's sign-in was refused.
    case loginRejected
}

/// A usage window that pushed the active account over its threshold.
public struct ClaudeSwitchTrigger: Codable, Equatable, Sendable {
    public let window: ClaudeUsageWindowKind
    public let utilization: Double

    public init(window: ClaudeUsageWindowKind, utilization: Double) {
        self.window = window
        self.utilization = utilization
    }
}

/// One line of the swap log. Account identity only, never a credential.
public struct ClaudeSwitchLogEntry: Codable, Equatable, Sendable {
    public let time: Date
    public let host: String
    public let fromAccountUUID: String?
    public let fromEmail: String?
    public let toAccountUUID: String
    public let toEmail: String
    /// `manual`, `command`, `automatic`, `sign_in`, `limit_block`, or `login_rejected`.
    public let reason: String
    /// Set for automatic swaps.
    public let triggers: [ClaudeSwitchTrigger]?
    /// Set for limit-block swaps. Omitted from every other line, so older lines are unchanged.
    public let limitType: String?
    /// `switched`, or the failure that stopped the swap.
    public let outcome: String
    /// Whether running sessions were told to re-read the login. Nil when nothing switched.
    public let sessionsNotified: Bool?

    public init(
        time: Date,
        host: String,
        fromAccountUUID: String?,
        fromEmail: String?,
        toAccountUUID: String,
        toEmail: String,
        reason: ClaudeSwitchReason,
        outcome: String,
        sessionsNotified: Bool?
    ) {
        self.time = time
        self.host = host
        self.fromAccountUUID = fromAccountUUID
        self.fromEmail = fromEmail
        self.toAccountUUID = toAccountUUID
        self.toEmail = toEmail
        switch reason {
        case .manual:
            self.reason = "manual"
            triggers = nil
            limitType = nil
        case .command:
            self.reason = "command"
            triggers = nil
            limitType = nil
        case .signIn:
            self.reason = "sign_in"
            triggers = nil
            limitType = nil
        case let .automatic(value):
            self.reason = "automatic"
            triggers = value
            limitType = nil
        case let .limitBlock(type):
            self.reason = "limit_block"
            triggers = nil
            limitType = type.rawValue
        case .loginRejected:
            self.reason = "login_rejected"
            triggers = nil
            limitType = nil
        }
        self.outcome = outcome
        self.sessionsNotified = sessionsNotified
    }

    enum CodingKeys: String, CodingKey {
        case time
        case host
        case fromAccountUUID = "from_account_uuid"
        case fromEmail = "from_email"
        case toAccountUUID = "to_account_uuid"
        case toEmail = "to_email"
        case reason
        case triggers
        case limitType = "limit_type"
        case outcome
        case sessionsNotified = "sessions_notified"
    }
}

/// Append-only JSON Lines record of every Claude swap attempt on this machine.
public struct ClaudeSwitchLog: Sendable {
    public let path: URL

    public init(path: URL) {
        self.path = path
    }

    public func append(_ entry: ClaudeSwitchLogEntry) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        var line = try encoder.encode(entry)
        line.append(0x0A)
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let descriptor = open(path.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        // One write per line, so O_APPEND keeps concurrent writers from interleaving.
        let written = line.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        guard written == line.count else {
            throw POSIXError(written < 0 ? POSIXErrorCode(rawValue: errno) ?? .EIO : .EIO)
        }
    }

    public func entries() throws -> [ClaudeSwitchLogEntry] {
        guard FileManager.default.fileExists(atPath: path.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try Data(contentsOf: path)
            .split(separator: 0x0A)
            .map { try decoder.decode(ClaudeSwitchLogEntry.self, from: Data($0)) }
    }

    /// The newest readable line only. `entries()` decodes the whole file strictly, which a
    /// hook that has to finish in milliseconds cannot afford.
    public func lastEntry(maxBytes: Int = 64 << 10) -> ClaudeSwitchLogEntry? {
        tail(maxBytes: maxBytes).last
    }

    /// When this account last took over on this machine. Nil when the tail has no record of
    /// it, which the selector reads as "it has been active all along".
    public func lastSwitch(toAccountUUID accountUUID: String, maxBytes: Int = 64 << 10) -> Date? {
        tail(maxBytes: maxBytes).last {
            $0.outcome == "switched" && $0.toAccountUUID.caseInsensitiveCompare(accountUUID) == .orderedSame
        }?.time
    }

    /// Readable entries from the last `maxBytes`, oldest first. A leading fragment from the
    /// cut and any undecodable line are skipped rather than thrown.
    private func tail(maxBytes: Int) -> [ClaudeSwitchLogEntry] {
        guard let handle = try? FileHandle(forReadingFrom: path) else { return [] }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return [] }
        let offset = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        // Read one byte before the cut so a cut that lands exactly on a newline is visible:
        // without it the first line looks like a fragment and a whole entry is thrown away.
        try? handle.seek(toOffset: offset > 0 ? offset - 1 : 0)
        guard let data = try? handle.readToEnd() else { return [] }
        let startedMidLine = offset > 0 && data.first != 0x0A
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return data.split(separator: 0x0A)
            .dropFirst(startedMidLine ? 1 : 0)
            .compactMap { try? decoder.decode(ClaudeSwitchLogEntry.self, from: Data($0)) }
    }
}
