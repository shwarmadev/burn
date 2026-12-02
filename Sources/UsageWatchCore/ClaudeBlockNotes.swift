import Darwin
import Foundation

/// The usage window Claude Code said was exhausted. Anthropic adds window names over
/// time, so an unrecognised one decodes to `unknown` rather than throwing the line away.
public enum ClaudeLimitType: String, Codable, Equatable, Sendable {
    case fiveHour = "five_hour"
    case sevenDay = "seven_day"
    case sevenDayOpus = "seven_day_opus"
    case sevenDaySonnet = "seven_day_sonnet"
    case sevenDayOverageIncluded = "seven_day_overage_included"
    case overage
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ClaudeLimitType(rawValue: raw) ?? .unknown
    }

    public var isFiveHour: Bool { self == .fiveHour }
}

/// Where the block's reset time came from. It exists so the log proves whether the
/// transcript was readable or the fallback fired.
public enum ClaudeBlockSource: String, Codable, Equatable, Sendable {
    case transcript
    case cache
    case `default`
}

/// One hard limit error, as the `StopFailure` hook saw it. Account identity and times
/// only: no session id, no working directory, no message text.
public struct ClaudeBlockNote: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let time: Date
    public let accountUUID: String
    public let limitType: ClaudeLimitType
    public let resetsAt: Date
    public let resetsAtSource: ClaudeBlockSource

    public init(
        schemaVersion: Int = 1,
        time: Date,
        accountUUID: String,
        limitType: ClaudeLimitType,
        resetsAt: Date,
        resetsAtSource: ClaudeBlockSource
    ) {
        self.schemaVersion = schemaVersion
        self.time = time
        self.accountUUID = accountUUID
        self.limitType = limitType
        self.resetsAt = resetsAt
        self.resetsAtSource = resetsAtSource
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case time
        case accountUUID = "account_uuid"
        case limitType = "limit_type"
        case resetsAt = "resets_at"
        case resetsAtSource = "resets_at_source"
    }
}

/// Several identical notes collapsed into the one block they describe.
///
/// `observedAt` is the newest note time in the group. The selector compares it with when
/// the account became active, so a manual swap onto a blocked account stays put.
public struct ClaudeAccountBlock: Equatable, Sendable {
    public let accountUUID: String
    public let limitType: ClaudeLimitType
    public let resetsAt: Date
    public let observedAt: Date

    public init(accountUUID: String, limitType: ClaudeLimitType, resetsAt: Date, observedAt: Date) {
        self.accountUUID = accountUUID
        self.limitType = limitType
        self.resetsAt = resetsAt
        self.observedAt = observedAt
    }
}

/// Append-only JSON Lines record of every limit error Claude Code reported on this machine.
///
/// Reads are deliberately tolerant: a torn final line written by a hook that was killed
/// must not hide every earlier block.
public struct ClaudeBlockNotesFile: Sendable {
    public let path: URL

    public init(path: URL) {
        self.path = path
    }

    public func append(_ note: ClaudeBlockNote) throws {
        var line = try Self.encoder.encode(note)
        line.append(0x0A)
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let descriptor = open(path.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        // One write per line, so O_APPEND keeps concurrent hooks from interleaving.
        let written = line.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        guard written == line.count else {
            throw POSIXError(written < 0 ? POSIXErrorCode(rawValue: errno) ?? .EIO : .EIO)
        }
    }

    public func notes() -> [ClaudeBlockNote] {
        guard let data = try? Data(contentsOf: path) else { return [] }
        return data.split(separator: 0x0A).compactMap {
            try? Self.decoder.decode(ClaudeBlockNote.self, from: Data($0))
        }
    }

    /// Unexpired blocks, one per `(account, window, reset)`, newest observation kept.
    public func blocks(now: Date) -> [ClaudeAccountBlock] {
        Self.blocks(from: notes(), now: now)
    }

    /// When each account's block lifts, keyed by lowercased UUID so a caller can look up
    /// with whatever casing its own records use. The latest reset wins when an account is
    /// blocked on more than one window.
    public func blockedUntil(now: Date) -> [String: Date] {
        Self.blockedUntil(from: blocks(now: now))
    }

    /// The same map for a caller that already has the blocks in hand.
    public static func blockedUntil(from blocks: [ClaudeAccountBlock]) -> [String: Date] {
        Dictionary(
            blocks.map { ($0.accountUUID.lowercased(), $0.resetsAt) },
            uniquingKeysWith: max
        )
    }

    static func blocks(from notes: [ClaudeBlockNote], now: Date) -> [ClaudeAccountBlock] {
        var collapsed: [String: ClaudeAccountBlock] = [:]
        var order: [String] = []
        for note in notes where note.resetsAt > now {
            let key = "\(note.accountUUID.lowercased())|\(note.limitType.rawValue)|\(note.resetsAt.timeIntervalSince1970)"
            if let existing = collapsed[key] {
                guard note.time > existing.observedAt else { continue }
                collapsed[key] = ClaudeAccountBlock(
                    accountUUID: existing.accountUUID,
                    limitType: existing.limitType,
                    resetsAt: existing.resetsAt,
                    observedAt: note.time
                )
            } else {
                order.append(key)
                collapsed[key] = ClaudeAccountBlock(
                    accountUUID: note.accountUUID,
                    limitType: note.limitType,
                    resetsAt: note.resetsAt,
                    observedAt: note.time
                )
            }
        }
        return order.compactMap { collapsed[$0] }
    }

    /// Rewrites the file with only the live notes once any note has expired and nothing has
    /// been written lately. The quiet gate makes the rename-vs-append race practically
    /// impossible, and losing a note in that window only delays a swap to the next poll.
    public func compactIfNeeded(now: Date, quietFor: TimeInterval = 60) {
        let existing = notes()
        let live = existing.filter { $0.resetsAt > now }
        guard live.count < existing.count,
              !existing.contains(where: { now.timeIntervalSince($0.time) < quietFor })
        else { return }
        var data = Data()
        for note in live {
            guard var line = try? Self.encoder.encode(note) else { return }
            line.append(0x0A)
            data.append(line)
        }
        try? PrivateAtomicFile.write(data, to: path)
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
