import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Transcript parsing")
struct TranscriptParserTests {
    @Test("extracts Claude usage metadata without retaining message content")
    func parsesClaudeAssistantUsage() throws {
        let line = #"{"type":"assistant","timestamp":"2026-09-02T04:00:00Z","sessionId":"session-1","requestId":"request-1","costUSD":0.25,"message":{"id":"message-1","model":"claude-opus-4-1","content":"do-not-retain","usage":{"input_tokens":100,"cache_read_input_tokens":400,"cache_creation_input_tokens":20,"output_tokens":30}}}"#

        let record = try #require(TranscriptParser.parseClaudeLine(line))

        #expect(record.provider == .claude)
        #expect(record.model == "claude-opus-4-1")
        #expect(record.sessionID == "session-1")
        #expect(record.tokens == .init(uncachedInput: 100, cachedInput: 400, cacheCreation: 20, output: 30))
        #expect(record.reportedCostUSD == 0.25)
        #expect(record.dedupeKey == "message-1:request-1")
        #expect(!String(describing: record).contains("do-not-retain"))
    }

    @Test("accepts provider timestamps with fractional seconds")
    func parsesFractionalTimestamp() {
        let line = #"{"type":"assistant","timestamp":"2026-09-02T04:00:00.500Z","message":{"model":"claude-opus","usage":{"input_tokens":1}}}"#

        #expect(TranscriptParser.parseClaudeLine(line) != nil)
    }

    @Test("does not interpret JSON booleans as provider cost")
    func rejectsBooleanCost() throws {
        let line = #"{"type":"assistant","timestamp":"2026-09-02T04:00:00Z","costUSD":true,"message":{"model":"claude-opus","usage":{"input_tokens":1}}}"#

        #expect(try #require(TranscriptParser.parseClaudeLine(line)).reportedCostUSD == nil)
    }

    @Test("extracts each Codex token delta once")
    func parsesCodexTokenDelta() throws {
        var parser = CodexTranscriptParser()
        #expect(parser.parse(#"{"type":"session_meta","timestamp":"2026-09-02T03:59:00Z","payload":{"id":"codex-session"}}"#) == nil)
        #expect(parser.parse(#"{"type":"turn_context","timestamp":"2026-09-02T03:59:30Z","payload":{"model":"gpt-5.6-sol"}}"#) == nil)
        let usage = #"{"type":"event_msg","timestamp":"2026-09-02T04:00:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":100,"cached_input_tokens":60,"output_tokens":25,"reasoning_output_tokens":10,"total_tokens":125}}}}"#

        let parsed = parser.parse(usage)
        let record = try #require(parsed)

        #expect(record.provider == .codex)
        #expect(record.sessionID == "codex-session")
        #expect(record.model == "gpt-5.6-sol")
        #expect(record.tokens == .init(uncachedInput: 40, cachedInput: 60, output: 25, reasoning: 10))
        #expect(parser.parse(usage) == nil)
    }

    @Test("suppresses usage copied into a newly forked Codex transcript")
    func suppressesCodexForkCopies() throws {
        var parser = CodexTranscriptParser()
        _ = parser.parse(#"{"type":"session_meta","timestamp":"2026-09-02T04:00:00Z","payload":{"id":"fork","forked_from_id":"parent"}}"#)
        _ = parser.parse(#"{"type":"turn_context","timestamp":"2026-09-02T04:00:00Z","payload":{"model":"gpt-test"}}"#)
        let copied = #"{"type":"event_msg","timestamp":"2026-09-02T04:00:00.500Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":100,"cached_input_tokens":50,"output_tokens":10}}}}"#
        let newUsage = #"{"type":"event_msg","timestamp":"2026-09-02T04:00:02Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":120,"cached_input_tokens":50,"output_tokens":12}}}}"#

        #expect(parser.parse(copied) == nil)
        #expect(parser.parse(newUsage)?.tokens.processed == 132)
    }
}
