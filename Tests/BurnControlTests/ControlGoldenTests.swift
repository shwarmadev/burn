// Byte-for-byte pins on what other tools read from burn-control: status.json, the status
// text, the command line and the action names. They must pass unchanged while the ops
// wiring moves behind ControlExtension.
import Foundation
import Testing
import UsageWatchModels
@testable import BurnControl

@Suite struct ControlGoldenTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func status(restartStatus: String?, codexSessions: String?, busy: Bool) -> ControlStatus {
        ControlStatus(
            state: "watching", message: "Refreshed.", usageOnly: true, authorization: "authorizationRequired",
            isSwitching: false, busy: busy, restartStatus: restartStatus, codexSessions: codexSessions,
            claudeHook: "installed",
            claudeBlockedUntil: ["u2": now.addingTimeInterval(90 * 60)],
            polledAt: now.addingTimeInterval(-180),
            claudeAccounts: [
                ClaudeAccountUsage(accountUUID: "u1", email: "one@example.com", isActive: true, freshness: .fresh,
                                   fiveHour: UsageWindow(utilization: 42.4, resetsAt: nil), weekly: UsageWindow(utilization: 80, resetsAt: nil), fable: nil),
                ClaudeAccountUsage(accountUUID: "u2", email: "two@example.com", isActive: false, freshness: .stale,
                                   fiveHour: nil, weekly: UsageWindow(utilization: 100, resetsAt: nil), fable: nil),
            ],
            codexAccounts: [
                CodexAccountUsage(accountID: "acct-a", email: "c@example.com", isActive: true, freshness: .fresh,
                                  shortWindow: UsageWindow(utilization: 5, resetsAt: nil), weekly: UsageWindow(utilization: 10, resetsAt: nil),
                                  availableResetCredits: 2, issue: nil),
            ]
        )
    }

    static func json(_ status: ControlStatus) throws -> String {
        try #require(String(data: JSONEncoder.control.encode(status), encoding: .utf8))
    }

    /// Everything after the account arrays, which are core and pinned by their own tests.
    static func tail(_ json: String) throws -> String {
        let marker = try #require(json.range(of: "  \"codexSessions\"") ?? json.range(of: "  \"isSwitching\""))
        return String(json[marker.lowerBound...])
    }

    @Test func statusJSONWithOps() throws {
        let json = try Self.json(Self.status(restartStatus: "Updating the host and restarting it.", codexSessions: "2 sessions need attention.", busy: true))
        #expect(json.hasPrefix("{\n  \"authorization\" : \"authorizationRequired\",\n  \"busy\" : true,\n  \"claudeAccounts\" : ["))
        #expect(json.contains("\n  \"claudeBlockedUntil\" : {\n    \"u2\" : \"2027-01-15T09:30:00Z\"\n  },\n  \"claudeHook\" : \"installed\",\n  \"codexAccounts\" : ["))
        #expect(try Self.tail(json) == """
              "codexSessions" : "2 sessions need attention.",
              "isSwitching" : false,
              "message" : "Refreshed.",
              "polledAt" : "2027-01-15T07:57:00Z",
              "restartStatus" : "Updating the host and restarting it.",
              "state" : "watching",
              "usageOnly" : true
            }
            """)
    }

    @Test func statusJSONWithoutOps() throws {
        let json = try Self.json(Self.status(restartStatus: nil, codexSessions: nil, busy: false))
        #expect(json.hasPrefix("{\n  \"authorization\" : \"authorizationRequired\",\n  \"busy\" : false,\n  \"claudeAccounts\" : ["))
        #expect(!json.contains("codexSessions"))
        #expect(!json.contains("restartStatus"))
        #expect(try Self.tail(json) == """
              "isSwitching" : false,
              "message" : "Refreshed.",
              "polledAt" : "2027-01-15T07:57:00Z",
              "state" : "watching",
              "usageOnly" : true
            }
            """)
    }

    @Test func statusTextWithOps() {
        let text = StatusText.render(
            Self.status(restartStatus: "Updating the host and restarting it.", codexSessions: "2 sessions need attention.", busy: true),
            now: Self.now
        )
        #expect(text == """
            State: watching (usage-only)
            Message: Refreshed.
            Keychain: authorizationRequired
            Polled: 3m ago
            Host: Updating the host and restarting it.
            Codex sessions: 2 sessions need attention.

            Claude
            * one@example.com  5h 42%  week 80%
              two@example.com  5h ?  week 100%  stale  blocked 1h 30m more

            Codex
            * c@example.com [acct-a]  5h 5%  week 10%  2 resets
            """)
    }

    @Test func statusTextWithoutOps() {
        let text = StatusText.render(Self.status(restartStatus: nil, codexSessions: nil, busy: false), now: Self.now)
        #expect(text.hasPrefix("State: watching (usage-only)\nMessage: Refreshed.\nKeychain: authorizationRequired\nPolled: 3m ago\n\nClaude\n"))
    }

    @Test func usageString() {
        #expect(ControlCommandLine.usage() == """
            usage: burn-control run [--automatic-resets]
                   burn-control status [--json]
                   burn-control authorize
                   burn-control switch|reauth claude|codex <email or ID>
                   burn-control reauth claude <email or ID> --paste-code
                   burn-control add claude|codex
                   burn-control add claude --paste-code
                   burn-control reset codex <email or ID>
                   burn-control usage-only on|off
                   burn-control prepare-claude|recheck-codex-sessions|update-host|refresh
            """)
    }

    /// Every action, its wire name, the command line that sends it, and its queue rules.
    @Test func actionTable() throws {
        let table: [(ControlAction, String, String, TimeInterval, Bool)] = [
            (.switchClaude, "switch-claude", "switch claude a@b.c", 300, true),
            (.switchCodex, "switch-codex", "switch codex a@b.c", 300, true),
            (.reauthClaude, "reauth-claude", "reauth claude a@b.c", 900, true),
            (.reauthCodex, "reauth-codex", "reauth codex a@b.c", 900, true),
            (.addClaude, "add-claude", "add claude", 900, false),
            (.addCodex, "add-codex", "add codex", 900, false),
            (.resetCodex, "reset-codex", "reset codex a@b.c", 300, true),
            (.prepareClaude, "prepare-claude", "prepare-claude", 300, false),
            (.usageOnly, "usage-only", "usage-only on", 300, false),
            (.recheckCodexSessions, "recheck-codex-sessions", "recheck-codex-sessions", 300, false),
            (.updateHost, "update-host", "update-host", 300, false),
            (.refresh, "refresh", "refresh", 300, false),
        ]
        #expect(ControlAction.allCases == table.map(\.0))
        for (action, name, line, timeout, needsAccount) in table {
            #expect(action.rawValue == name)
            let wire = try JSONEncoder.control.encode(ControlRequest(id: "r", action: action, createdAt: Date(timeIntervalSince1970: 0)))
            #expect(try JSONDecoder.control.decode(ControlRequest.self, from: wire).action == action)
            #expect(String(decoding: wire, as: UTF8.self).contains(#""action" : "\#(name)""#))
            let request = try ControlCommandLine.request(from: line.split(separator: " ").map(String.init))
            #expect(request?.action == action)
            #expect(request?.account == (needsAccount ? "a@b.c" : nil))
            #expect(action.answerTimeout == timeout)
            #expect(action.needsAccount == needsAccount)
        }
    }
}
