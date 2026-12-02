// What a `burn-control` entry point chooses: the words, the ops and the hook markers. Each
// entry's main.swift passes one of these to `ControlCommand.run`, so tests can check what an
// entry selects without running the command. The public entry uses `.public`; a private
// package defines its own.
import UsageWatchCore

public struct ControlComposition {
    /// The status and answer labels (see ControlNames).
    public let names: ControlNames
    /// Helper names the Claude hook check accepts (see ClaudeHookInstallation.status).
    public let hookCommandMarkers: [String]
    /// Builds the ops from the service's paths; only called for `run`.
    public let controlExtension: @MainActor (AppPaths) -> any ControlExtension

    public init(
        names: ControlNames,
        hookCommandMarkers: [String],
        controlExtension: @escaping @MainActor (AppPaths) -> any ControlExtension
    ) {
        self.names = names
        self.hookCommandMarkers = hookCommandMarkers
        self.controlExtension = controlExtension
    }

    /// Usage tracking and account switching only: no ops, neutral words, the public helper.
    public static var `public`: ControlComposition {
        ControlComposition(
            names: .public,
            hookCommandMarkers: ClaudeHookInstallation.defaultCommandMarkers,
            controlExtension: { _ in NoControlExtension() }
        )
    }
}
