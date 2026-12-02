// The seam between Burn's core (usage tracking and account switching) and extra ops an entry
// point adds. ControlRunner and ControlDaemon call these hooks exactly where the inline ops
// code used to run. Public so ops can live in another package; the entry point's
// ControlComposition picks the extension (the public burn-control uses NoControlExtension).
import UsageWatchCore
import UsageWatchModels

/// Work beyond usage tracking and account switching. Every hook runs on the main actor.
@MainActor
public protocol ControlExtension: AnyObject, Sendable {
    /// Read while the runner builds the Codex services, inside the application lock.
    var credentialChanges: (any CodexCredentialChangeRecording)? { get }
    /// Read once, when the runner builds the coordinator.
    var codexSwitchHeld: @Sendable () -> Bool { get }
    /// Runs once, inside the application lock, right after the coordinator is built; never
    /// when setup failed. `owner` is the runner: hold it weakly, and strongly only while
    /// work runs that must finish before the runner's application lock is released.
    /// `usageOnly` reads the runner's current setting.
    func start(owner: AnyObject, usageOnly: @escaping @MainActor () -> Bool)
    /// Runs after every successful poll, once status and message are set.
    func didRefresh(_ snapshot: UsageWatchSnapshot) async
    /// Runs at each step of a usage-only change, in the order of `UsageOnlyChange`.
    func usageOnlyChanged(_ change: UsageOnlyChange) async
    /// Runs from the runner's deinit, before the application lock is released.
    nonisolated func cancelTasks()
    /// An action the core does not run itself. Nil means "not mine": the daemon answers as
    /// it would with no ops. The runner runs `.recheckCodexSessions` in its own task and
    /// ignores the answer, so the daemon answers at once and the task holds the runner.
    func handle(_ action: ControlAction) async -> (ok: Bool, message: String)?
    /// False when `handle(.recheckCodexSessions)` does nothing, so the daemon says so instead
    /// of claiming a recheck started.
    var canRecheckCodexSessions: Bool { get }
    /// Read each time the daemon builds status.json.
    var status: ControlExtensionStatus { get }
}

/// What the extension adds to status.json.
public struct ControlExtensionStatus: Equatable {
    public var restartStatus: String?
    public var codexSessions: String?
    /// Work stopping the service would cut short, such as a host update.
    public var isBusy: Bool

    public init(restartStatus: String?, codexSessions: String?, isBusy: Bool) {
        self.restartStatus = restartStatus
        self.codexSessions = codexSessions
        self.isBusy = isBusy
    }
}

/// The steps of a usage-only change the runner reports.
public enum UsageOnlyChange: Equatable {
    /// Before `true` is saved.
    case willEnable
    /// Saving `true` failed, and setup had completed.
    case enableFailed
    /// The setting was saved. `false` is reported only when setup had completed.
    case saved(Bool)
    /// The configuration changed outside the runner, seen at the start of a poll.
    case synced(Bool)
}
