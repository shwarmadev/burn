import CoreFoundation
import Foundation
import UsageWatchModels

public struct UsageRecord: Equatable, Sendable {
    public let provider: UsageProvider
    public let timestamp: Date
    public let model: String
    public let sessionID: String
    public let tokens: TokenTotals
    public let reportedCostUSD: Double?
    public let dedupeKey: String?

    public init(
        provider: UsageProvider,
        timestamp: Date,
        model: String,
        sessionID: String,
        tokens: TokenTotals,
        reportedCostUSD: Double?,
        dedupeKey: String?
    ) {
        self.provider = provider
        self.timestamp = timestamp
        self.model = model
        self.sessionID = sessionID
        self.tokens = tokens
        self.reportedCostUSD = reportedCostUSD
        self.dedupeKey = dedupeKey
    }
}

public enum TranscriptParser {
    public static func parseClaudeLine(_ line: String) -> UsageRecord? {
        guard
            let data = line.data(using: .utf8),
            let value = try? JSONSerialization.jsonObject(with: data),
            let object = value as? [String: Any],
            object["type"] as? String == "assistant",
            let message = object["message"] as? [String: Any],
            let usage = message["usage"] as? [String: Any],
            let model = message["model"] as? String,
            !model.isEmpty,
            let timestamp = timestamp(object["timestamp"])
        else {
            return nil
        }
        let messageID = message["id"] as? String
        let requestID = object["requestId"] as? String
        let dedupeKey = messageID == nil && requestID == nil
            ? nil
            : "\(messageID ?? ""):\(requestID ?? "")"
        return UsageRecord(
            provider: .claude,
            timestamp: timestamp,
            model: model,
            sessionID: object["sessionId"] as? String ?? "",
            tokens: TokenTotals(
                uncachedInput: nonnegativeInteger(usage["input_tokens"]),
                cachedInput: nonnegativeInteger(usage["cache_read_input_tokens"]),
                cacheCreation: nonnegativeInteger(usage["cache_creation_input_tokens"]),
                output: nonnegativeInteger(usage["output_tokens"])
            ),
            reportedCostUSD: finiteNonnegative(object["costUSD"]),
            dedupeKey: dedupeKey
        )
    }

    fileprivate static func timestamp(_ value: Any?) -> Date? {
        guard let value = value as? String else {
            return nil
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }

    fileprivate static func nonnegativeInteger(_ value: Any?) -> Int64 {
        guard
            let number = value as? NSNumber,
            CFGetTypeID(number) != CFBooleanGetTypeID(),
            number.doubleValue >= 0
        else {
            return 0
        }
        return number.int64Value
    }

    private static func finiteNonnegative(_ value: Any?) -> Double? {
        guard
            let number = value as? NSNumber,
            CFGetTypeID(number) != CFBooleanGetTypeID()
        else {
            return nil
        }
        let result = number.doubleValue
        return result.isFinite && result >= 0 ? result : nil
    }
}

public struct CodexTranscriptParser: Sendable {
    public struct State: Codable, Equatable, Sendable {
        public var model: String
        public var sessionID: String
        public var lastUsageSignature: Data?
        public var sawSessionMetadata: Bool
        public var suppressingForkCopies: Bool
        public var forkCopyAnchor: TimeInterval

        public init(
            model: String = "",
            sessionID: String = "",
            lastUsageSignature: Data? = nil,
            sawSessionMetadata: Bool = false,
            suppressingForkCopies: Bool = false,
            forkCopyAnchor: TimeInterval = 0
        ) {
            self.model = model
            self.sessionID = sessionID
            self.lastUsageSignature = lastUsageSignature
            self.sawSessionMetadata = sawSessionMetadata
            self.suppressingForkCopies = suppressingForkCopies
            self.forkCopyAnchor = forkCopyAnchor
        }
    }

    public private(set) var state: State

    public init(state: State = State()) {
        self.state = state
    }

    public mutating func parse(_ line: String) -> UsageRecord? {
        guard
            let data = line.data(using: .utf8),
            let value = try? JSONSerialization.jsonObject(with: data),
            let object = value as? [String: Any],
            let payload = object["payload"] as? [String: Any]
        else {
            return nil
        }
        if object["type"] as? String == "session_meta" {
            guard !state.sawSessionMetadata else {
                return nil
            }
            state.sawSessionMetadata = true
            state.sessionID = payload["id"] as? String
                ?? payload["session_id"] as? String
                ?? state.sessionID
            let source = payload["source"] as? [String: Any]
            let subagent = source?["subagent"] as? [String: Any]
            let spawn = subagent?["thread_spawn"] as? [String: Any]
            let isFork = payload["forked_from_id"] is String
                || spawn?["parent_thread_id"] is String
            if isFork, let timestamp = TranscriptParser.timestamp(object["timestamp"]) {
                state.suppressingForkCopies = true
                state.forkCopyAnchor = timestamp.timeIntervalSince1970
            }
            return nil
        }
        if object["type"] as? String == "turn_context" {
            state.model = payload["model"] as? String ?? state.model
            return nil
        }
        guard
            payload["type"] as? String == "token_count",
            !state.model.isEmpty,
            let info = payload["info"] as? [String: Any],
            let usage = info["last_token_usage"] as? [String: Any],
            let timestamp = TranscriptParser.timestamp(object["timestamp"]),
            let signature = try? JSONSerialization.data(withJSONObject: usage, options: .sortedKeys),
            signature != state.lastUsageSignature
        else {
            return nil
        }
        state.lastUsageSignature = signature
        if state.suppressingForkCopies {
            let timestampSeconds = timestamp.timeIntervalSince1970
            if timestampSeconds - state.forkCopyAnchor < 1 {
                state.forkCopyAnchor = timestampSeconds
                return nil
            }
            state.suppressingForkCopies = false
        }
        let input = TranscriptParser.nonnegativeInteger(usage["input_tokens"])
        let cached = TranscriptParser.nonnegativeInteger(usage["cached_input_tokens"])
        let cacheCreation = TranscriptParser.nonnegativeInteger(usage["cache_write_input_tokens"])
        let output = TranscriptParser.nonnegativeInteger(usage["output_tokens"])
        let tokens = TokenTotals(
            uncachedInput: max(0, input - cached - cacheCreation),
            cachedInput: cached,
            cacheCreation: cacheCreation,
            output: output,
            reasoning: min(
                output,
                TranscriptParser.nonnegativeInteger(usage["reasoning_output_tokens"])
            )
        )
        guard tokens.processed > 0 else {
            return nil
        }
        return UsageRecord(
            provider: .codex,
            timestamp: timestamp,
            model: state.model,
            sessionID: state.sessionID,
            tokens: tokens,
            reportedCostUSD: nil,
            dedupeKey: nil
        )
    }
}
