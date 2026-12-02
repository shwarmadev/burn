import Foundation
import Testing
@testable import UsageWatchCore

/// Ops settings moved out of `UsageWatchConfiguration`; these pin that they read the
/// same values and defaults from the same file, and fail in the same cases.
@Suite("Ops settings in the shared config file")
struct OpsConfigurationTests {
    private func store(_ contents: String?) throws -> (ConfigurationStore, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appending(path: "config.json")
        if let contents { try Data(contents.utf8).write(to: path) }
        return (ConfigurationStore(path: path), directory)
    }

    @Test("absent ops keys read back with main's defaults, with or without a file")
    func defaults() throws {
        for contents in [nil, "{}", ConfigurationGoldenTests.noOps] {
            let (store, directory) = try store(contents)
            defer { try? FileManager.default.removeItem(at: directory) }
            let ops = try store.loadOps()
            #expect(ops.t3Restart == .default)
            #expect(ops.t3Restart == T3RestartSettings(enabled: true, interruptRunning: false))
            #expect(ops.boxHost == nil)
            #expect(ops.boxWritesOverSSH == false)
            #expect(ops.mobilePort == nil)
            #expect(ops.mobileActionToken == nil)
        }
    }

    @Test("reads every ops key set in the file")
    func readsAll() throws {
        let ops = try OpsConfiguration.decode(Data(ConfigurationGoldenTests.allOps.utf8))
        #expect(ops.t3Restart == T3RestartSettings(enabled: true, interruptRunning: false))
        #expect(ops.boxHost == "agents-box")
        #expect(ops.boxWritesOverSSH == true)
        #expect(ops.mobilePort == 8473)
        #expect(ops.mobileActionToken == "abcdefghijklmnopqrstuvwxyzABCDEFGH1234567890_-")
    }

    @Test(
        "a file one loader rejects, the other rejects too",
        arguments: [
            #"{"mobile_port":"8473"}"#,
            #"{"box_writes_over_ssh":"yes"}"#,
            #"{"box_host":7}"#,
            #"{"codex":{"t3_restart":{"enabled":"on"}}}"#,
            #"{"claude_profiles":5}"#,
            #"{"threshold":"high"}"#,
            "[]",
            "not json",
        ]
    )
    func sameFailures(_ contents: String) throws {
        let (store, directory) = try store(contents)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(throws: (any Error).self) { try store.load() }
        #expect(throws: (any Error).self) { try store.loadOps() }
        #expect(throws: (any Error).self) { try store.loadWithOps() }
    }

    @Test("the single-read loader returns what both loaders return")
    func loadWithOpsMatches() throws {
        for contents in [nil, "{}", ConfigurationGoldenTests.noOps, ConfigurationGoldenTests.allOps] {
            let (store, directory) = try store(contents)
            defer { try? FileManager.default.removeItem(at: directory) }
            let loaded = try store.loadWithOps()
            #expect(loaded.core == (try store.load()))
            #expect(loaded.ops == (try store.loadOps()))
        }
    }

    @Test("ops settings read the same after every core writer", arguments: 0..<ConfigurationGoldenTests.updates.count)
    func survivesEveryWriter(index: Int) throws {
        let (store, directory) = try store(ConfigurationGoldenTests.allOps)
        defer { try? FileManager.default.removeItem(at: directory) }
        let before = try store.loadOps()
        try store.update(ConfigurationGoldenTests.updates[index].update, now: ConfigurationGoldenTests.now)
        #expect(try store.loadOps() == before)
    }
}
