// The words `burn-control` uses for the host it restarts and the Codex sessions it rechecks.
// Public builds use the neutral defaults; a private entry point passes its own value so its
// status text, answers and notifications use its own words. The CLI verbs and queue spellings
// are fixed (`ControlAction`'s raw values) and never injected.
public struct ControlNames: Sendable, Equatable {
    /// Label for the extension's restart status line in `burn-control status`.
    public let restartStatusLabel: String
    /// How answers and notifications name the Codex sessions a recheck refreshes.
    public let codexSessions: String
    /// The answer to `update-host` when no extension handles it.
    public let updateHostUnavailable: String

    public init(restartStatusLabel: String, codexSessions: String, updateHostUnavailable: String) {
        self.restartStatusLabel = restartStatusLabel
        self.codexSessions = codexSessions
        self.updateHostUnavailable = updateHostUnavailable
    }

    public static let `public` = ControlNames(
        restartStatusLabel: "Host",
        codexSessions: "Codex sessions",
        updateHostUnavailable: "Host updates are not available here."
    )
}
