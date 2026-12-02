// What the public burn-control entry runs with (main.swift passes ControlComposition.public):
// no ops, the neutral words and only the public helper's hook marker. Nothing is run.
import Foundation
import Testing
import UsageWatchCore
@testable import BurnControl

@MainActor
@Suite struct ControlCompositionTests {
    @Test func publicEntrySelectsNoOpsAndNeutralNames() {
        let composition = ControlComposition.public
        #expect(composition.names == .public)
        #expect(composition.hookCommandMarkers == ["burn-claude"])
        let home = FileManager.default.temporaryDirectory.appending(path: "burn-composition-\(UUID().uuidString)")
        #expect(composition.controlExtension(AppPaths(home: home)) is NoControlExtension)
        #expect(!FileManager.default.fileExists(atPath: home.path))
    }

    @Test func publicDefaultMarkersOnlyNameThePublicHelper() {
        #expect(ClaudeHookInstallation.defaultCommandMarkers == ["burn-claude"])
    }
}
