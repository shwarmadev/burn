import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Shared configuration persistence")
struct ConfigurationStoreTests {
    @Test("updates settings atomically without discarding unknown Python fields")
    func preservesUnknownFields() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "config.json")
        try Data(
            #"{"interval":300,"threshold":97,"future_python_field":{"keep":true}}"#.utf8
        ).write(to: path)
        let store = ConfigurationStore(path: path)

        try store.update(.init(pollInterval: 600))

        let raw = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any]
        )
        #expect(raw["interval"] as? Int == 600)
        #expect((raw["future_python_field"] as? [String: Bool])?["keep"] == true)
        let permissions = try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
    }

    @Test("loads defaults on a fresh machine with no config file")
    func loadsDefaultsWhenFileMissing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(path: directory.appending(path: "config.json"))

        let configuration = try store.load()

        #expect(configuration.pollInterval == 300)
        #expect(configuration.claudeProfiles.isEmpty)
        #expect(configuration.codexProfiles.isEmpty)
    }

    @Test("rejects polling faster than the existing one-minute minimum")
    func rejectsAggressivePolling() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "config.json")
        let store = ConfigurationStore(path: path)

        #expect(throws: ConfigurationStoreError.self) {
            try store.update(.init(pollInterval: 30))
        }
    }

    @Test("updates provider settings while preserving enrolled profiles")
    func updatesProviderSettings() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "config.json")
        try Data(
            #"{"claude_profiles":[{"account_uuid":"c1","email":"claude@example.com","keychain_service":"claude-plan-watch:claude:c1"}],"codex":{"profiles":[{"account_id":"x1","email":"codex@example.com","plan":"pro"}],"future_codex_field":true}}"#.utf8
        ).write(to: path)
        let store = ConfigurationStore(path: path)

        try store.update(.init(
            claudeThresholds: .init(fiveHour: 95, weekly: 93),
            codexThresholds: .init(shortWindow: 94, weekly: 92),
            activeCodexAccountID: .set("x1")
        ))

        let configuration = try store.load()
        #expect(configuration.claudeThresholds == .init(fiveHour: 95, weekly: 93))
        #expect(configuration.codexThresholds == .init(shortWindow: 94, weekly: 92))
        #expect(configuration.activeCodexAccountID == "x1")
        #expect(configuration.claudeProfiles.map(\.accountUUID) == ["c1"])
        #expect(configuration.codexProfiles.map(\.accountID) == ["x1"])
        let raw = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any]
        )
        let codex = try #require(raw["codex"] as? [String: Any])
        #expect(codex["future_codex_field"] as? Bool == true)
    }

    @Test("defaults T3 restart to enabled without interrupting active turns")
    func defaultsT3RestartSettings() throws {
        let configuration = try OpsConfiguration.decode(Data(#"{"codex":{}}"#.utf8))

        #expect(configuration.t3Restart == T3RestartSettings(enabled: true, interruptRunning: false))
    }

    @Test("reads explicit T3 restart settings from the codex section")
    func readsT3RestartSettings() throws {
        let configuration = try OpsConfiguration.decode(
            Data(#"{"codex":{"t3_restart":{"enabled":false,"interrupt_running":true}}}"#.utf8)
        )

        #expect(configuration.t3Restart == T3RestartSettings(enabled: false, interruptRunning: true))
    }

    @Test("ignores the retired Paseo restart key")
    func ignoresPaseoRestartKey() throws {
        let configuration = try OpsConfiguration.decode(
            Data(#"{"codex":{"paseo_restart":{"enabled":false,"interrupt_running":true}}}"#.utf8)
        )

        #expect(configuration.t3Restart == .default)
    }

    @Test("defaults to usage-only mode so a fresh copy never switches accounts")
    func defaultsToUsageOnly() throws {
        let configuration = try UsageWatchConfiguration.decode(Data("{}".utf8))

        #expect(configuration.usageOnly)
    }

    @Test("reads usage-only mode from the top level")
    func readsUsageOnly() throws {
        let configuration = try UsageWatchConfiguration.decode(Data(#"{"usage_only":false}"#.utf8))

        #expect(!configuration.usageOnly)
    }

    @Test("has no box host unless the top-level key names one")
    func readsBoxHost() throws {
        #expect(try OpsConfiguration.decode(Data("{}".utf8)).boxHost == nil)
        #expect(try OpsConfiguration.decode(Data(#"{"box_host":""}"#.utf8)).boxHost == nil)
        #expect(try OpsConfiguration.decode(Data(#"{"box_host":"192.0.2.10"}"#.utf8)).boxHost == "192.0.2.10")
    }

    @Test("writes usage-only mode without touching other settings")
    func writesUsageOnly() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "config.json")
        try Data(#"{"interval":300,"codex":{"active_account_id":"abc"}}"#.utf8).write(to: path)
        let store = ConfigurationStore(path: path)

        try store.update(.init(usageOnly: false))

        let raw = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any]
        )
        #expect(raw["usage_only"] as? Bool == false)
        #expect(raw["interval"] as? Int == 300)
        #expect((raw["codex"] as? [String: Any])?["active_account_id"] as? String == "abc")
        #expect(try !store.load().usageOnly)
    }

    @Test("enrols a Codex profile as standby with an enrolment timestamp")
    func enrolsCodexProfile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "config.json")
        try Data(
            #"{"codex":{"active_account_id":"x1","profiles":[{"account_id":"x1","email":"codex@example.com","plan":"pro"}],"future_codex_field":true}}"#.utf8
        ).write(to: path)
        let store = ConfigurationStore(path: path)

        try store.update(
            .init(enrollCodexProfile: CodexProfile(accountID: "y1", email: "new@example.com", plan: "plus")),
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )

        let configuration = try store.load()
        #expect(configuration.codexProfiles.map(\.accountID) == ["x1", "y1"])
        #expect(configuration.codexProfiles.last?.plan == "plus")
        #expect(configuration.activeCodexAccountID == "x1")
        let raw = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any]
        )
        let codex = try #require(raw["codex"] as? [String: Any])
        #expect(codex["future_codex_field"] as? Bool == true)
        let profiles = try #require(codex["profiles"] as? [[String: Any]])
        #expect(profiles[1]["enrolled_at"] as? String == "2027-01-15T08:00:00.000Z")
    }

    @Test("re-enrolling a Codex profile updates it in place and keeps its original fields")
    func replacesExistingCodexProfile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "config.json")
        try Data(
            #"{"codex":{"profiles":[{"account_id":"x1","email":"old@example.com","plan":"plus","enrolled_at":"2026-01-01T00:00:00Z"}]}}"#.utf8
        ).write(to: path)
        let store = ConfigurationStore(path: path)

        try store.update(
            .init(enrollCodexProfile: CodexProfile(accountID: "x1", email: "new@example.com", plan: "pro"))
        )

        let configuration = try store.load()
        #expect(configuration.codexProfiles == [CodexProfile(accountID: "x1", email: "new@example.com", plan: "pro")])
        let raw = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any]
        )
        let profiles = try #require((raw["codex"] as? [String: Any])?["profiles"] as? [[String: Any]])
        #expect(profiles.count == 1)
        #expect(profiles[0]["enrolled_at"] as? String == "2026-01-01T00:00:00Z")
    }

    @Test("enrols a Claude profile into an empty configuration")
    func enrolsClaudeProfile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "config.json")
        let store = ConfigurationStore(path: path)
        let profile = ClaudeProfile(
            accountUUID: "aaaaaaaa-0000-4000-8000-000000000001",
            email: "claude@example.com",
            keychainService: "claude-plan-watch:claude:aaaaaaaa-0000-4000-8000-000000000001"
        )

        try store.update(.init(enrollClaudeProfile: profile))

        #expect(try store.load().claudeProfiles == [profile])
    }

    @Test("re-enrolling a Claude profile matches its UUID case-insensitively")
    func replacesExistingClaudeProfile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "config.json")
        try Data(
            #"{"claude_profiles":[{"account_uuid":"AAAAAAAA-0000-4000-8000-000000000001","email":"old@example.com","keychain_service":"legacy"}]}"#.utf8
        ).write(to: path)
        let store = ConfigurationStore(path: path)
        let profile = ClaudeProfile(
            accountUUID: "aaaaaaaa-0000-4000-8000-000000000001",
            email: "new@example.com",
            keychainService: "claude-plan-watch:claude:aaaaaaaa-0000-4000-8000-000000000001"
        )

        try store.update(.init(enrollClaudeProfile: profile))

        #expect(try store.load().claudeProfiles == [profile])
    }
}
