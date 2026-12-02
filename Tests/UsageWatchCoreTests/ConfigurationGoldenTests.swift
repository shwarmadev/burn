import Foundation
import Testing
@testable import UsageWatchCore

/// Pins config.json bytes on disk. Other programs (the laptop app, older builds,
/// claude-follow-peer) share this file, so every writer must keep keys it does not model,
/// including the ops keys, and write the exact bytes main wrote.
@Suite("config.json on-disk goldens")
struct ConfigurationGoldenTests {
    static let allOps = #"""
    {"interval":300,"threshold":97,"usage_only":false,"box_host":"agents-box","box_writes_over_ssh":true,"mobile_port":8473,"mobile_action_token":"abcdefghijklmnopqrstuvwxyzABCDEFGH1234567890_-","codex":{"active_account_id":"acct-1","t3_restart":{"enabled":true,"interrupt_running":false}}}
    """#
    static let noOps = #"{"interval":300,"threshold":97}"#
    static let unknownKey = #"{"interval":300,"future_python_field":{"keep":[1,"two",null]},"codex":{"future_codex_field":7}}"#

    static let updates: [(name: String, update: ConfigurationUpdate)] = [
        ("pollInterval", .init(pollInterval: 600)),
        ("usageOnly", .init(usageOnly: true)),
        ("claudeThresholds", .init(claudeThresholds: ClaudeThresholds(fiveHour: 90, weekly: 95.5))),
        ("codexThresholds", .init(codexThresholds: UsageThresholds(shortWindow: 80, weekly: 85))),
        ("activeCodexAccountID", .init(activeCodexAccountID: .set("acct-2"))),
        ("clearCodexAccountID", .init(activeCodexAccountID: .set(nil))),
        ("enrollClaudeProfile", .init(enrollClaudeProfile: ClaudeProfile(
            accountUUID: "uuid-1", email: "a@example.com", keychainService: "svc"
        ))),
        ("enrollCodexProfile", .init(enrollCodexProfile: CodexProfile(
            accountID: "acct-3", email: "b@example.com", plan: "pro"
        ))),
    ]

    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func write(_ input: String, _ update: ConfigurationUpdate) throws -> String {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "config.json")
        try Data(input.utf8).write(to: path)
        try ConfigurationStore(path: path).update(update, now: Self.now)
        return try String(decoding: Data(contentsOf: path), as: UTF8.self)
    }

    @Test("every writer keeps all ops keys byte for byte", arguments: 0..<updates.count)
    func allOpsRoundTrip(index: Int) throws {
        let (name, update) = Self.updates[index]
        #expect(try write(Self.allOps, update) == Self.goldenAllOps[name])
    }

    @Test("every writer leaves a config with no ops keys free of them", arguments: 0..<updates.count)
    func noOpsRoundTrip(index: Int) throws {
        let (name, update) = Self.updates[index]
        #expect(try write(Self.noOps, update) == Self.goldenNoOps[name])
    }

    @Test("every writer keeps unknown keys byte for byte", arguments: 0..<updates.count)
    func unknownKeyRoundTrip(index: Int) throws {
        let (name, update) = Self.updates[index]
        #expect(try write(Self.unknownKey, update) == Self.goldenUnknownKey[name])
    }

    static let goldenAllOps: [String: String] = [
        "pollInterval": #"""
        {
          "box_host" : "agents-box",
          "box_writes_over_ssh" : true,
          "codex" : {
            "active_account_id" : "acct-1",
            "t3_restart" : {
              "enabled" : true,
              "interrupt_running" : false
            }
          },
          "interval" : 600,
          "mobile_action_token" : "abcdefghijklmnopqrstuvwxyzABCDEFGH1234567890_-",
          "mobile_port" : 8473,
          "threshold" : 97,
          "usage_only" : false
        }
        """#,
        "usageOnly": #"""
        {
          "box_host" : "agents-box",
          "box_writes_over_ssh" : true,
          "codex" : {
            "active_account_id" : "acct-1",
            "t3_restart" : {
              "enabled" : true,
              "interrupt_running" : false
            }
          },
          "interval" : 300,
          "mobile_action_token" : "abcdefghijklmnopqrstuvwxyzABCDEFGH1234567890_-",
          "mobile_port" : 8473,
          "threshold" : 97,
          "usage_only" : true
        }
        """#,
        "claudeThresholds": #"""
        {
          "box_host" : "agents-box",
          "box_writes_over_ssh" : true,
          "codex" : {
            "active_account_id" : "acct-1",
            "t3_restart" : {
              "enabled" : true,
              "interrupt_running" : false
            }
          },
          "five_hour_threshold" : 90,
          "interval" : 300,
          "mobile_action_token" : "abcdefghijklmnopqrstuvwxyzABCDEFGH1234567890_-",
          "mobile_port" : 8473,
          "threshold" : 97,
          "usage_only" : false,
          "weekly_threshold" : 95.5
        }
        """#,
        "codexThresholds": #"""
        {
          "box_host" : "agents-box",
          "box_writes_over_ssh" : true,
          "codex" : {
            "active_account_id" : "acct-1",
            "t3_restart" : {
              "enabled" : true,
              "interrupt_running" : false
            },
            "thresholds" : {
              "short_window" : 80,
              "weekly" : 85
            }
          },
          "interval" : 300,
          "mobile_action_token" : "abcdefghijklmnopqrstuvwxyzABCDEFGH1234567890_-",
          "mobile_port" : 8473,
          "threshold" : 97,
          "usage_only" : false
        }
        """#,
        "activeCodexAccountID": #"""
        {
          "box_host" : "agents-box",
          "box_writes_over_ssh" : true,
          "codex" : {
            "active_account_id" : "acct-2",
            "t3_restart" : {
              "enabled" : true,
              "interrupt_running" : false
            }
          },
          "interval" : 300,
          "mobile_action_token" : "abcdefghijklmnopqrstuvwxyzABCDEFGH1234567890_-",
          "mobile_port" : 8473,
          "threshold" : 97,
          "usage_only" : false
        }
        """#,
        "clearCodexAccountID": #"""
        {
          "box_host" : "agents-box",
          "box_writes_over_ssh" : true,
          "codex" : {
            "active_account_id" : null,
            "t3_restart" : {
              "enabled" : true,
              "interrupt_running" : false
            }
          },
          "interval" : 300,
          "mobile_action_token" : "abcdefghijklmnopqrstuvwxyzABCDEFGH1234567890_-",
          "mobile_port" : 8473,
          "threshold" : 97,
          "usage_only" : false
        }
        """#,
        "enrollClaudeProfile": #"""
        {
          "box_host" : "agents-box",
          "box_writes_over_ssh" : true,
          "claude_profiles" : [
            {
              "account_uuid" : "uuid-1",
              "email" : "a@example.com",
              "keychain_service" : "svc"
            }
          ],
          "codex" : {
            "active_account_id" : "acct-1",
            "t3_restart" : {
              "enabled" : true,
              "interrupt_running" : false
            }
          },
          "interval" : 300,
          "mobile_action_token" : "abcdefghijklmnopqrstuvwxyzABCDEFGH1234567890_-",
          "mobile_port" : 8473,
          "threshold" : 97,
          "usage_only" : false
        }
        """#,
        "enrollCodexProfile": #"""
        {
          "box_host" : "agents-box",
          "box_writes_over_ssh" : true,
          "codex" : {
            "active_account_id" : "acct-1",
            "profiles" : [
              {
                "account_id" : "acct-3",
                "email" : "b@example.com",
                "enrolled_at" : "2027-01-15T08:00:00.000Z",
                "plan" : "pro"
              }
            ],
            "t3_restart" : {
              "enabled" : true,
              "interrupt_running" : false
            }
          },
          "interval" : 300,
          "mobile_action_token" : "abcdefghijklmnopqrstuvwxyzABCDEFGH1234567890_-",
          "mobile_port" : 8473,
          "threshold" : 97,
          "usage_only" : false
        }
        """#,
    ]
    static let goldenNoOps: [String: String] = [
        "pollInterval": #"""
        {
          "interval" : 600,
          "threshold" : 97
        }
        """#,
        "usageOnly": #"""
        {
          "interval" : 300,
          "threshold" : 97,
          "usage_only" : true
        }
        """#,
        "claudeThresholds": #"""
        {
          "five_hour_threshold" : 90,
          "interval" : 300,
          "threshold" : 97,
          "weekly_threshold" : 95.5
        }
        """#,
        "codexThresholds": #"""
        {
          "codex" : {
            "thresholds" : {
              "short_window" : 80,
              "weekly" : 85
            }
          },
          "interval" : 300,
          "threshold" : 97
        }
        """#,
        "activeCodexAccountID": #"""
        {
          "codex" : {
            "active_account_id" : "acct-2"
          },
          "interval" : 300,
          "threshold" : 97
        }
        """#,
        "clearCodexAccountID": #"""
        {
          "codex" : {
            "active_account_id" : null
          },
          "interval" : 300,
          "threshold" : 97
        }
        """#,
        "enrollClaudeProfile": #"""
        {
          "claude_profiles" : [
            {
              "account_uuid" : "uuid-1",
              "email" : "a@example.com",
              "keychain_service" : "svc"
            }
          ],
          "interval" : 300,
          "threshold" : 97
        }
        """#,
        "enrollCodexProfile": #"""
        {
          "codex" : {
            "profiles" : [
              {
                "account_id" : "acct-3",
                "email" : "b@example.com",
                "enrolled_at" : "2027-01-15T08:00:00.000Z",
                "plan" : "pro"
              }
            ]
          },
          "interval" : 300,
          "threshold" : 97
        }
        """#,
    ]
    static let goldenUnknownKey: [String: String] = [
        "pollInterval": #"""
        {
          "codex" : {
            "future_codex_field" : 7
          },
          "future_python_field" : {
            "keep" : [
              1,
              "two",
              null
            ]
          },
          "interval" : 600
        }
        """#,
        "usageOnly": #"""
        {
          "codex" : {
            "future_codex_field" : 7
          },
          "future_python_field" : {
            "keep" : [
              1,
              "two",
              null
            ]
          },
          "interval" : 300,
          "usage_only" : true
        }
        """#,
        "claudeThresholds": #"""
        {
          "codex" : {
            "future_codex_field" : 7
          },
          "five_hour_threshold" : 90,
          "future_python_field" : {
            "keep" : [
              1,
              "two",
              null
            ]
          },
          "interval" : 300,
          "weekly_threshold" : 95.5
        }
        """#,
        "codexThresholds": #"""
        {
          "codex" : {
            "future_codex_field" : 7,
            "thresholds" : {
              "short_window" : 80,
              "weekly" : 85
            }
          },
          "future_python_field" : {
            "keep" : [
              1,
              "two",
              null
            ]
          },
          "interval" : 300
        }
        """#,
        "activeCodexAccountID": #"""
        {
          "codex" : {
            "active_account_id" : "acct-2",
            "future_codex_field" : 7
          },
          "future_python_field" : {
            "keep" : [
              1,
              "two",
              null
            ]
          },
          "interval" : 300
        }
        """#,
        "clearCodexAccountID": #"""
        {
          "codex" : {
            "active_account_id" : null,
            "future_codex_field" : 7
          },
          "future_python_field" : {
            "keep" : [
              1,
              "two",
              null
            ]
          },
          "interval" : 300
        }
        """#,
        "enrollClaudeProfile": #"""
        {
          "claude_profiles" : [
            {
              "account_uuid" : "uuid-1",
              "email" : "a@example.com",
              "keychain_service" : "svc"
            }
          ],
          "codex" : {
            "future_codex_field" : 7
          },
          "future_python_field" : {
            "keep" : [
              1,
              "two",
              null
            ]
          },
          "interval" : 300
        }
        """#,
        "enrollCodexProfile": #"""
        {
          "codex" : {
            "future_codex_field" : 7,
            "profiles" : [
              {
                "account_id" : "acct-3",
                "email" : "b@example.com",
                "enrolled_at" : "2027-01-15T08:00:00.000Z",
                "plan" : "pro"
              }
            ]
          },
          "future_python_field" : {
            "keep" : [
              1,
              "two",
              null
            ]
          },
          "interval" : 300
        }
        """#,
    ]
}
