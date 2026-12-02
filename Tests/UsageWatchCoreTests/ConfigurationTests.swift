import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Existing configuration compatibility")
struct ConfigurationTests {
    @Test("loads enrolled Claude and Codex accounts from the existing format")
    func loadsExistingAccounts() throws {
        let data = Data(
            #"""
            {
              "interval": 300,
              "threshold": 97,
              "five_hour_threshold": 96,
              "weekly_threshold": 94,
              "claude_paid_fallback_account_uuid": "claude-1",
              "claude_profiles": [
                {
                  "account_uuid": "claude-1",
                  "email": "claude@example.com",
                  "keychain_service": "claude-plan-watch:claude:claude-1"
                }
              ],
              "codex": {
                "active_account_id": "codex-1",
                "thresholds": {"short_window": 96, "weekly": 95},
                "profiles": [
                  {
                    "account_id": "codex-1",
                    "email": "codex@example.com",
                    "plan": "pro"
                  }
                ]
              }
            }
            """#.utf8
        )

        let configuration = try UsageWatchConfiguration.decode(data)

        #expect(configuration.pollInterval == 300)
        #expect(configuration.claudeThresholds == .init(fiveHour: 96, weekly: 94))
        #expect(configuration.claudeProfiles.map(\.email) == ["claude@example.com"])
        #expect(configuration.claudePaidFallbackAccountUUID == "claude-1")
        #expect(configuration.codexProfiles.map(\.email) == ["codex@example.com"])
        #expect(configuration.activeCodexAccountID == "codex-1")
        #expect(configuration.codexThresholds.shortWindow == 96)
        #expect(configuration.codexThresholds.weekly == 95)
    }

    @Test("publishes to a phone only when a port is configured")
    func readsMobilePort() throws {
        let off = try OpsConfiguration.decode(Data("{}".utf8))
        let on = try OpsConfiguration.decode(Data(
            #"{"mobile_port":8473,"mobile_action_token":"abcdefghijklmnopqrstuvwxyzABCDEFGH1234567890_-"}"#.utf8
        ))

        #expect(off.mobilePort == nil)
        #expect(off.mobileActionToken == nil)
        #expect(on.mobilePort == 8473)
        #expect(on.mobileActionToken == "abcdefghijklmnopqrstuvwxyzABCDEFGH1234567890_-")
    }

    @Test("rejects weak or header-unsafe mobile action tokens")
    func rejectsUnsafeMobileActionTokens() throws {
        let short = try OpsConfiguration.decode(Data(
            #"{"mobile_action_token":"too-short"}"#.utf8
        ))
        let unsafe = try OpsConfiguration.decode(Data(
            #"{"mobile_action_token":"abcdefghijklmnopqrstuvwxyz ABCDEFGHIJKLMNOP"}"#.utf8
        ))

        #expect(short.mobileActionToken == nil)
        #expect(unsafe.mobileActionToken == nil)
    }

    @Test("applies watcher defaults to a legacy configuration")
    func loadsLegacyDefaults() throws {
        let configuration = try UsageWatchConfiguration.decode(
            Data(#"{"accounts":["one@example.com","two@example.com"]}"#.utf8)
        )

        #expect(configuration.pollInterval == 300)
        #expect(configuration.claudeProfiles.isEmpty)
        #expect(configuration.claudePaidFallbackAccountUUID == nil)
        #expect(configuration.codexProfiles.isEmpty)
        #expect(configuration.codexThresholds == .init(shortWindow: 97, weekly: 97))
    }

    @Test("clamps a poll interval below the minimum when loading", arguments: [0.0, 5, 59, -10])
    func clampsPollInterval(_ interval: Double) throws {
        let configuration = try UsageWatchConfiguration.decode(Data(#"{"interval": \#(interval)}"#.utf8))
        #expect(configuration.pollInterval == UsageWatchConfiguration.minimumPollInterval)
    }

    @Test("keeps a poll interval at or above the minimum")
    func keepsPollInterval() throws {
        #expect(try UsageWatchConfiguration.decode(Data(#"{"interval": 60}"#.utf8)).pollInterval == 60)
        #expect(try UsageWatchConfiguration.decode(Data(#"{"interval": 900}"#.utf8)).pollInterval == 900)
        #expect(try UsageWatchConfiguration.decode(Data("{}".utf8)).pollInterval == 300)
    }

    @Test(
        "an unreadable poll interval falls back to 300s and keeps the rest of the config",
        arguments: [#""NaN""#, #""Infinity""#, "1e309", "-1e309", #""fast""#, "null"]
    )
    func lenientPollInterval(_ interval: String) throws {
        let data = Data(
            #"{"interval": \#(interval), "threshold": 90, "box_host": "box", "codex": {"active_account_id": "codex-1", "profiles": [{"account_id": "codex-1", "email": "codex@example.com", "plan": "pro"}]}}"#.utf8
        )
        let configuration = try UsageWatchConfiguration.decode(data)
        #expect(configuration.pollInterval == 300)
        #expect(configuration.claudeThresholds == .init(fiveHour: 90, weekly: 90))
        #expect(try OpsConfiguration.decode(data).boxHost == "box")
        #expect(configuration.activeCodexAccountID == "codex-1")
        #expect(configuration.codexProfiles.map(\.email) == ["codex@example.com"])
    }
}
