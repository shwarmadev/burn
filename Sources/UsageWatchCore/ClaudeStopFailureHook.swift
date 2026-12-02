import Foundation

/// The parts of Claude Code's `StopFailure` payload the hook is allowed to keep.
/// Everything else in it — the session id, the working directory, the last message — is
/// conversation context and is deliberately dropped.
public struct ClaudeStopFailurePayload: Equatable, Sendable {
    public let error: String?
    public let transcriptPath: String?

    public init(error: String?, transcriptPath: String?) {
        self.error = error
        self.transcriptPath = transcriptPath
    }
}

/// What the hook did with one limit report.
public enum ClaudeBlockNoteOutcome: String, Equatable, Sendable {
    case noted
    case swapRaced = "swap_raced"
    case noActiveAccount = "no_active_account"
    case notRateLimited = "not_rate_limited"
    case writeFailed = "write_failed"
}

/// Pure parsing for the `note-limit` hook mode. Nothing here opens the Keychain, takes a
/// lock, or reaches the network: the hook runs inside a Claude session and must return in
/// milliseconds.
public enum ClaudeStopFailureHook {
    /// Only the newest part of a transcript can hold the error that just happened, and
    /// transcripts grow without bound.
    public static let transcriptTailBytes = 256 << 10

    public static func payload(_ data: Data) -> ClaudeStopFailurePayload? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return ClaudeStopFailurePayload(
            error: errorName(in: object),
            transcriptPath: object["transcript_path"] as? String
        )
    }

    /// The last `transcriptTailBytes` of a transcript, or nil when it cannot be read.
    public static func tail(of path: URL, maxBytes: Int = transcriptTailBytes) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: path) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let offset = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: offset)
        return try? handle.readToEnd()
    }

    /// The newest rate-limit record in the transcript, if there is one.
    public static func limit(inTranscript data: Data) -> (type: ClaudeLimitType, resetsAt: Date)? {
        for line in data.split(separator: 0x0A).reversed() {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  isRateLimit(object),
                  let quota = quotaLimits(in: object),
                  let resetsAt = date(quota["resetsAt"])
            else { continue }
            let type = (quota["rateLimitType"] as? String).map { ClaudeLimitType(rawValue: $0) ?? .unknown }
            return (type ?? .unknown, resetsAt)
        }
        return nil
    }

    /// The five-hour reset the app last cached for this account, when it is still plausible.
    /// `native-claude-cache.json` is written with a plain `JSONEncoder`, so its dates are
    /// seconds since the 2001 reference date rather than ISO strings.
    public static func cachedFiveHourReset(cache data: Data, accountUUID: String, now: Date) -> Date? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accounts = object["accounts"] as? [String: Any],
              let entry = accounts[accountUUID] as? [String: Any],
              let usage = entry["usage"] as? [String: Any],
              let fiveHour = usage["fiveHour"] as? [String: Any],
              let seconds = fiveHour["resetsAt"] as? Double
        else { return nil }
        let resetsAt = Date(timeIntervalSinceReferenceDate: seconds)
        guard resetsAt > now, resetsAt <= now.addingTimeInterval(5 * 3_600) else { return nil }
        return resetsAt
    }

    /// The account Claude Code has signed in right now, read from `~/.claude.json`.
    public static func activeAccountUUID(state data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = object["oauthAccount"] as? [String: Any],
              let uuid = account["accountUuid"] as? String,
              !uuid.isEmpty
        else { return nil }
        return uuid
    }

    /// A reset is only worth storing when it is plausible for its window. A wrong date
    /// sidelines a healthy account for as long as it claims, so an implausible one is
    /// dropped in favour of the short default.
    static func clamped(_ resetsAt: Date, limitType: ClaudeLimitType, now: Date) -> Date? {
        let horizon: TimeInterval = limitType.isFiveHour ? 5 * 3_600 : 7 * 86_400
        guard resetsAt > now, resetsAt <= now.addingTimeInterval(horizon) else { return nil }
        return resetsAt
    }

    private static func isRateLimit(_ object: [String: Any]) -> Bool {
        object["isApiErrorMessage"] as? Bool == true && errorName(in: object) == "rate_limit"
    }

    /// `error` sits at the top level on some records and under `message` on others, and is
    /// sometimes an object rather than a string.
    private static func errorName(in object: [String: Any]) -> String? {
        for container in [object, object["message"] as? [String: Any] ?? [:]] {
            if let name = container["error"] as? String { return name }
            if let nested = container["error"] as? [String: Any] {
                if let name = nested["type"] as? String ?? nested["error"] as? String { return name }
            }
        }
        return nil
    }

    private static func quotaLimits(in object: [String: Any]) -> [String: Any]? {
        object["quotaLimits"] as? [String: Any]
            ?? (object["message"] as? [String: Any])?["quotaLimits"] as? [String: Any]
    }

    /// `resetsAt` is epoch seconds on the records seen so far, but an ISO string is accepted
    /// so a format change does not silently disable the hook.
    private static func date(_ value: Any?) -> Date? {
        if let seconds = value as? Double { return Date(timeIntervalSince1970: seconds) }
        if let text = value as? String { return ISO8601DateFormatter().date(from: text) }
        return nil
    }
}

/// Turns one `StopFailure` payload into at most one block note.
public struct ClaudeBlockNoteRecorder: Sendable {
    private let notes: ClaudeBlockNotesFile
    private let switchLog: ClaudeSwitchLog
    private let statePath: URL
    private let cachePath: URL
    private let raceWindow: TimeInterval
    private let defaultBlock: TimeInterval

    public init(
        notes: ClaudeBlockNotesFile,
        switchLog: ClaudeSwitchLog,
        statePath: URL,
        cachePath: URL,
        raceWindow: TimeInterval = 15,
        defaultBlock: TimeInterval = 3_600
    ) {
        self.notes = notes
        self.switchLog = switchLog
        self.statePath = statePath
        self.cachePath = cachePath
        self.raceWindow = raceWindow
        self.defaultBlock = defaultBlock
    }

    /// `transcriptReader` is injected so tests never read a real transcript.
    public func record(
        payload data: Data,
        transcriptReader: (URL) -> Data?,
        now: Date
    ) -> ClaudeBlockNoteOutcome {
        let payload = ClaudeStopFailureHook.payload(data)
        if let error = payload?.error, error != "rate_limit" { return .notRateLimited }

        guard let state = try? Data(contentsOf: statePath),
              let accountUUID = ClaudeStopFailureHook.activeAccountUUID(state: state)
        else { return .noActiveAccount }

        // A note written moments after a swap would blame the account that just took over.
        if let last = switchLog.lastEntry(), last.outcome == "switched",
           now.timeIntervalSince(last.time) <= raceWindow, now >= last.time {
            return .swapRaced
        }

        let transcript = payload?.transcriptPath
            .map { URL(fileURLWithPath: $0) }
            .flatMap(transcriptReader)
        let limit = transcript.flatMap(ClaudeStopFailureHook.limit(inTranscript:))
        // Sideline an account only on positive evidence. A matcher scoped too widely, or a
        // payload we could not read, would otherwise block a healthy account on any failure.
        guard payload?.error == "rate_limit" || limit != nil else { return .notRateLimited }

        let limitType = limit?.type ?? .fiveHour
        var resetsAt = now.addingTimeInterval(defaultBlock)
        var source = ClaudeBlockSource.default
        if let transcriptReset = limit.flatMap({
            ClaudeStopFailureHook.clamped($0.resetsAt, limitType: $0.type, now: now)
        }) {
            resetsAt = transcriptReset
            source = .transcript
        } else if limit == nil,
                  let cache = try? Data(contentsOf: cachePath),
                  let cached = ClaudeStopFailureHook.cachedFiveHourReset(
                      cache: cache,
                      accountUUID: accountUUID,
                      now: now
                  ) {
            resetsAt = cached
            source = .cache
        }

        do {
            try notes.append(ClaudeBlockNote(
                time: now,
                accountUUID: accountUUID,
                limitType: limitType,
                resetsAt: resetsAt,
                resetsAtSource: source
            ))
        } catch {
            // Reporting `noted` here would hide a block the app never learns about.
            return .writeFailed
        }
        return .noted
    }
}
