import BurnProfile
import Foundation
import OSLog
import UsageWatchCore
import UsageWatchModels

/// The original Control app's UsageWatchViewModel run without its window. Everything below is that
/// view model as Control's box build runs it (fix/claude-peer-recovery-1109 at 6dd1b65),
/// changed only where a window was assumed; each change is marked `Burn:`. Keep it that
/// way, so a diff against Control's file shows exactly what differs.
@MainActor
public final class ControlRunner {
    enum Status: Equatable {
        case starting
        case watching
        case pausedForLegacyWatcher
        case authorizationRequired
        case failed
    }

    enum AuthorizationState: Equatable {
        case unchecked
        case checking
        case required(total: Int)
        case authorizing(completed: Int, total: Int)
        case ready
    }

    enum ClaudePreparationState: Equatable {
        case checking
        case required
        case preparing
        case ready
        case attention
    }

    enum SwitchTarget: Equatable, Identifiable {
        case claude(accountUUID: String, email: String, hasUsageWarning: Bool)
        /// `pasteCode`: sign in from another device through these files (`--paste-code`).
        case reauthClaude(accountUUID: String, email: String, pasteCode: ControlSignInFiles?)
        case codex(accountID: String, email: String)
        case reauthCodex(accountID: String, email: String, isActive: Bool)
        case addClaude(pasteCode: ControlSignInFiles?)
        case addCodex
        case resetCodex(accountID: String, email: String)

        var id: String {
            switch self {
            case let .claude(accountUUID, _, _): "claude:\(accountUUID)"
            case let .reauthClaude(accountUUID, _, _): "reauth-claude:\(accountUUID)"
            case let .codex(accountID, _): "codex:\(accountID)"
            case let .reauthCodex(accountID, _, _): "reauth-codex:\(accountID)"
            case .addClaude: "add-claude"
            case .addCodex: "add-codex"
            case let .resetCodex(accountID, _): "reset-codex:\(accountID)"
            }
        }

        var title: String {
            switch self {
            case let .claude(_, email, _),
                 let .reauthClaude(_, email, _),
                 let .codex(_, email),
                 let .reauthCodex(_, email, _),
                 let .resetCodex(_, email): "\(actionName) \(email)?"
            case .addClaude: "Add Claude account?"
            case .addCodex: "Add Codex account?"
            }
        }

        var actionName: String {
            switch self {
            case .claude, .codex: "Switch"
            case .reauthClaude, .reauthCodex: "Reauthenticate"
            case .addClaude, .addCodex: "Add"
            case .resetCodex: "Reset"
            }
        }
    }

    private(set) var snapshot: UsageWatchSnapshot?

    private var activeClaudeAccountUUID: String? {
        snapshot?.claudeAccounts.first(where: \.isActive)?.accountUUID
    }
    private(set) var status: Status = .starting
    private(set) var isRefreshing = false
    private(set) var isSwitching = false
    private(set) var message: String?
    private(set) var authorizationState: AuthorizationState = .unchecked
    private(set) var claudePreparationState: ClaudePreparationState = .checking
    private(set) var claudeCredentialStatuses: [String: ClaudeCredentialMigrationStatus] = [:]
    private(set) var usageOnly = true
    /// When each account's hard limit lifts, keyed by account UUID. Drives the card badge.
    private(set) var claudeBlockedUntil: [String: Date] = [:]
    /// Whether Claude Code is set up to report its limits to this app.
    private(set) var claudeHookStatus: ClaudeHookStatus = .unknown
    var pendingSwitch: SwitchTarget?

    private let coordinator: UsageWatchCoordinator?
    private let configurationStore: ConfigurationStore
    private let credentialAuthorizer: CredentialAuthorizationService
    private let keychainAccount: String
    private var authenticator: ProviderAuthenticator?
    private var claudeMigration: ClaudeCredentialMigrationService?
    private var pollingTask: Task<Void, Never>?
    private var historyTask: Task<Void, Never>?
    private let blockNotes: ClaudeBlockNotesFile
    private var lastBlockNoteReaction: Date?
    private let claudeSettingsPath: URL
    private var blockNoteWatcher: ClaudeBlockNoteWatcher?
    private var authorizationTask: Task<Void, Never>?
    private var keysRequiringAuthorization: [SecretKey] = []
    private var automaticResetTask: Task<Void, Never>?
    private var applicationLock: ApplicationLock?
    private var lastNotifiedRecommendationID: String?
    // Burn: ControlDaemon reaches the ops through this, for actions and status.
    let controlExtension: any ControlExtension
    private let probesHost: Bool
    /// Owner wording for the Codex switch notification; see ControlNames.
    private let names: ControlNames
    /// Helper names the Claude hook check accepts; the entry point's ControlComposition picks them.
    private let hookCommandMarkers: [String]

    // Burn: paths are passed in (tests use a scratch home) and automatic resets are opt in,
    // because only the box's Control runs them today; the laptop's build predates them.
    // Burn: the ops wiring lives in `controlExtension` (the entry point's ControlComposition
    // picks it, as it picks `hookCommandMarkers`). An autoclosure so it is still built here, after the configuration is
    // read and before the application lock, exactly where the inline default used to run.
    // `probesHost` is false only in tests, so they never find or run the real Codex or Claude
    // CLI, or scan this Mac's processes for the legacy watcher.
    init(
        paths: AppPaths,
        automaticResets: Bool,
        controlExtension: @autoclosure () -> any ControlExtension,
        names: ControlNames = .public,
        hookCommandMarkers: [String] = ClaudeHookInstallation.defaultCommandMarkers,
        probesHost: Bool = true
    ) {
        self.names = names
        self.hookCommandMarkers = hookCommandMarkers
        self.probesHost = probesHost
        blockNotes = ClaudeBlockNotesFile(path: paths.claudeBlockNotes)
        claudeSettingsPath = paths.claudeSettings
        configurationStore = ConfigurationStore(path: paths.configuration)
        let configuredUsageOnly = (try? configurationStore.load().usageOnly) ?? true
        usageOnly = configuredUsageOnly
        self.controlExtension = controlExtension()
        keychainAccount = NSUserName()
        let secrets = MacKeychainSecretStore()
        credentialAuthorizer = CredentialAuthorizationService(secrets: secrets)
        do {
            applicationLock = try ApplicationLock.acquire(at: paths.applicationLock)
            let claudeVault = FileClaudeCredentialVault(directory: paths.claudeCredentials)
            let sharedClaudeCredentials = SecurityCLIClaudeCredentialStore(account: keychainAccount)
            let claude = ClaudeAccountService(
                vault: claudeVault,
                sharedCredentials: sharedClaudeCredentials,
                statePath: paths.claudeState,
                cachePath: paths.nativeClaudeCache,
                lockPath: paths.claudeSwitchLock
            )
            let claudeSwitcher = ClaudeSwitchService(
                vault: claudeVault,
                sharedCredentials: sharedClaudeCredentials,
                state: FileClaudeStateStore(path: paths.claudeState),
                lockPath: paths.claudeSwitchLock,
                journalPath: paths.claudeSwitchJournal,
                sessionSignal: ClaudeCredentialsFileSignal(configDirectory: paths.claudeConfig),
                log: ClaudeSwitchLog(path: paths.claudeSwitchLog)
            )
            claudeMigration = ClaudeCredentialMigrationService(
                legacySecrets: secrets,
                vault: claudeVault,
                keychainAccount: keychainAccount,
                lockPath: paths.claudeSwitchLock,
                sharedCredentials: sharedClaudeCredentials,
                state: FileClaudeStateStore(path: paths.claudeState)
            )
            let codex: any CodexAccountServicing
            let codexBinary = probesHost ? CodexBinaryLocator.locate(
                home: paths.home,
                environment: ProcessInfo.processInfo.environment
            ) : nil
            let codexAPI: (any CodexAccountAPI)?
            let codexVault: CodexCredentialVault?
            if let binary = codexBinary {
                let api = CodexAppServerClient(binary: binary)
                let vault = CodexCredentialVault(
                    secrets: secrets,
                    keychainAccount: keychainAccount
                )
                codexAPI = api
                codexVault = vault
                codex = CodexAccountService(
                    vault: vault,
                    api: api,
                    configurationStore: configurationStore,
                    baseHome: paths.codexHome,
                    cachePath: paths.nativeCodexCache,
                    credentialChanges: self.controlExtension.credentialChanges
                )
            } else {
                codexAPI = nil
                codexVault = nil
                codex = UnavailableCodexService()
            }
            authenticator = ProviderAuthenticator(
                codexBinary: codexBinary,
                codexAPI: codexAPI,
                codexVault: codexVault,
                codexHome: paths.codexHome,
                credentialChanges: self.controlExtension.credentialChanges,
                claudeBinary: probesHost ? ClaudeBinaryLocator.locate(
                    home: paths.home,
                    environment: ProcessInfo.processInfo.environment
                ) : nil,
                claudeState: paths.claudeState,
                browserLauncher: Bundle.main.url(
                    forResource: "open_chrome_incognito",
                    withExtension: nil
                )
            )
            let historyStore = try UsageHistoryStore(path: paths.historyDatabase)
            let history = DefaultUsageHistoryService(
                store: historyStore,
                claudeRoots: [paths.claudeProjects],
                codexRoots: [paths.codexSessions, paths.codexArchivedSessions],
                rateLoader: UsageRateLoader(cachePath: paths.rateCache)
            )
            if automaticResets {
                let automaticResets = AutomaticResetService(
                    directory: paths.support,
                    reportPath: paths.home.appending(path: "Library/Application Support/Burn/report.json"),
                    executor: ProviderResetExecutor(directory: paths.support, codex: codex)
                )
                // Account-specific failures stay inside the reset service. An unrelated
                // Keychain authorization gate must not disable every account's resets.
                automaticResetTask = Task { [configurationStore] in
                    while !Task.isCancelled {
                        if let configuration = try? configurationStore.load() {
                            _ = await automaticResets.run(configuration: configuration, now: Date())
                        }
                        do { try await Task.sleep(for: .seconds(60)) }
                        catch { return }
                    }
                }
            }
            coordinator = UsageWatchCoordinator(
                configurationStore: configurationStore,
                claude: claude,
                claudeSwitcher: claudeSwitcher,
                codex: codex,
                history: history,
                codexSwitchHeld: self.controlExtension.codexSwitchHeld,
                decisionLog: ClaudeDecisionLog(path: paths.claudeDecisionLog),
                blockNotes: blockNotes,
                switchLog: ClaudeSwitchLog(path: paths.claudeSwitchLog)
            )
            self.controlExtension.start(owner: self, usageOnly: { [weak self] in self?.usageOnly ?? true })
        } catch {
            coordinator = nil
            authenticator = nil
            status = .failed
            message = Self.safeMessage(for: error)
        }
        start()
    }

    deinit {
        automaticResetTask?.cancel()
        pollingTask?.cancel()
        historyTask?.cancel()
        authorizationTask?.cancel()
        controlExtension.cancelTasks()
        if let blockNoteWatcher {
            Task { await blockNoteWatcher.stop() }
        }
        applicationLock?.release()
    }

    /// Usage-only mode keeps usage and credits visible but never rewrites credentials,
    /// restarts the host, or emails. Persisted so both machines can hold their own choice.
    func setUsageOnly(_ enabled: Bool) async {
        guard enabled != usageOnly else { return }
        if enabled {
            await controlExtension.usageOnlyChanged(.willEnable)
        }
        do {
            try configurationStore.update(.init(usageOnly: enabled))
            usageOnly = enabled
            message = nil
            if enabled {
                await controlExtension.usageOnlyChanged(.saved(true))
            } else {
                guard coordinator != nil else { return }
                await controlExtension.usageOnlyChanged(.saved(false))
            }
        } catch {
            if enabled, coordinator != nil {
                await controlExtension.usageOnlyChanged(.enableFailed)
            }
            message = Self.safeMessage(for: error)
        }
    }

    func start() {
        guard pollingTask == nil, authorizationTask == nil, coordinator != nil else { return }
        guard !(probesHost && LegacyWatcherDetector.isRunning()) else {
            status = .pausedForLegacyWatcher
            message = "The terminal watcher is still running. Stop it, then resume here."
            return
        }
        status = .starting
        authorizationState = .checking
        message = nil
        authorizationTask = Task { [weak self] in
            await self?.checkAuthorizationAndStartPolling()
        }
    }

    func recheckCodexSessions() {
        guard !usageOnly else { return }
        // The task holds the runner until the recheck ends, as the inline task did.
        Task { _ = await controlExtension.handle(.recheckCodexSessions) }
    }

    func authorizeCredentials() {
        guard authorizationTask == nil, !keysRequiringAuthorization.isEmpty else { return }
        let keys = keysRequiringAuthorization
        status = .starting
        authorizationState = .authorizing(completed: 0, total: keys.count)
        message = "Choose Always Allow for each account so Usage Watch can refresh in the background."
        authorizationTask = Task { [weak self] in
            guard let self else { return }
            for (index, key) in keys.enumerated() {
                do {
                    try await credentialAuthorizer.authorize(key)
                    authorizationState = .authorizing(completed: index + 1, total: keys.count)
                } catch {
                    authorizationTask = nil
                    await checkAuthorizationAndStartPolling()
                    return
                }
            }
            authorizationTask = nil
            await checkAuthorizationAndStartPolling()
        }
    }

    private func checkAuthorizationAndStartPolling() async {
        authorizationState = .checking
        let configuration: UsageWatchConfiguration
        do {
            configuration = try configurationStore.load()
        } catch {
            authorizationTask = nil
            status = .failed
            message = Self.safeMessage(for: error)
            return
        }
        let keys = CredentialAuthorizationService.credentialKeys(
            configuration: configuration,
            keychainAccount: keychainAccount
        )
        await refreshClaudeReadiness(configuration: configuration)
        // Read once here too, so the warning is right before the first poll lands.
        refreshHookStatus()
        keysRequiringAuthorization = await credentialAuthorizer.authorizationRequired(for: keys)
        authorizationTask = nil
        guard keysRequiringAuthorization.isEmpty else {
            status = .authorizationRequired
            authorizationState = .required(total: keysRequiringAuthorization.count)
            message = "Authorize account access once. Background refreshes will never show Keychain prompts."
            return
        }
        authorizationState = .ready
        beginPolling()
    }

    private func beginPolling() {
        guard pollingTask == nil, coordinator != nil else { return }
        status = .watching
        message = nil
        startBlockNoteWatching()
        pollingTask = Task { [weak self] in
            var consecutiveFailures = 0
            while !Task.isCancelled {
                guard let succeeded = await self?.refreshOnce() else { return }
                consecutiveFailures = succeeded ? 0 : consecutiveFailures + 1
                let configured = (try? self?.configurationStore.load().pollInterval) ?? 300
                let delay = succeeded
                    ? configured
                    : min(configured * pow(2, Double(consecutiveFailures - 1)), 3_600)
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    return
                }
            }
        }
        historyTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let configured = await self?.refreshHistoryAndPollInterval() else { return }
                do {
                    try await Task.sleep(for: .seconds(configured))
                } catch {
                    return
                }
            }
        }
    }

    /// Started only once polling begins, so it never spins against a view model that can
    /// only refuse the reaction.
    private func startBlockNoteWatching() {
        guard blockNoteWatcher == nil else { return }
        let watcher = ClaudeBlockNoteWatcher(path: blockNotes.path) { [weak self] in
            await self?.reactToBlockNote() ?? true
        }
        blockNoteWatcher = watcher
        Task { await watcher.start() }
    }

    /// Returns false only while the app cannot refresh yet, so the watcher retries instead
    /// of starting an overlapping refresh that would stale every reading. A refresh that
    /// ran and failed counts as handled: the poll's own backoff owns an outage, and asking
    /// the watcher to retry every few seconds through one would hammer the provider.
    private func reactToBlockNote() async -> Bool {
        // A compaction or a burst of notes must not turn the watcher into a second poll
        // loop: one reaction a minute is plenty, and the poll still covers the rest.
        if let last = lastBlockNoteReaction, Date().timeIntervalSince(last) < 60 { return true }
        guard canRefresh else { return false }
        lastBlockNoteReaction = Date()
        refreshBlockedUntil()
        _ = await refreshOnce()
        return true
    }

    /// Mirrors `refreshOnce`'s guard, which cannot tell "too busy" from "refresh failed".
    private var canRefresh: Bool {
        authorizationState == .ready && !isRefreshing && !isSwitching && coordinator != nil
    }

    private func refreshBlockedUntil() {
        // Assigning an equal value would redraw every account card on every poll.
        let blocked = blockNotes.blockedUntil(now: Date())
        if blocked != claudeBlockedUntil { claudeBlockedUntil = blocked }
    }

    private func refreshHookStatus() {
        let status = ClaudeHookInstallation.status(
            settings: try? Data(contentsOf: claudeSettingsPath),
            commandMarkers: hookCommandMarkers
        )
        if status != claudeHookStatus { claudeHookStatus = status }
    }

    func resumeAfterLegacyWatcher() {
        message = nil
        status = .starting
        start()
    }

    @discardableResult
    func refreshOnce() async -> Bool {
        guard
            authorizationState == .ready,
            !isRefreshing,
            !isSwitching,
            let coordinator
        else {
            return false
        }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            await syncUsageOnly((try? configurationStore.load().usageOnly) ?? true)
            let refreshed = try await coordinator.refresh(now: Date(), timeZone: .current)
            snapshot = refreshed
            if let automatic = refreshed.claudeAutomaticSwitch,
               automatic.outcome == .reauthenticationRequired {
                claudeCredentialStatuses[automatic.accountUUID] = .reauthenticationRequired
                claudePreparationState = .attention
            }
            if let automatic = refreshed.codexAutomaticSwitch, automatic.outcome == .switched {
                notifyForCodexAutomaticSwitch(automatic)
            } else {
                notifyForNewCodexRecommendation(refreshed.codexRecommendation)
            }
            status = .watching
            message = statusMessage(for: refreshed)
            refreshBlockedUntil()
            // Re-read every poll, so the warning clears within one poll of the owner
            // pasting the snippet — no restart, and no block note needed.
            refreshHookStatus()
            await controlExtension.didRefresh(refreshed)
            return true
        } catch {
            status = .failed
            message = Self.safeMessage(for: error)
            return false
        }
    }

    func requestCodexSwitch(accountID: String, email: String) {
        pendingSwitch = .codex(accountID: accountID, email: email)
    }

    func requestCodexReset(accountID: String, email: String) {
        pendingSwitch = .resetCodex(accountID: accountID, email: email)
    }

    func requestClaudeSwitch(accountUUID: String, email: String) {
        let account = snapshot?.claudeAccounts.first(where: { $0.accountUUID == accountUUID })
        let thresholds = try? configurationStore.load().claudeThresholds
        let hasUsageWarning: Bool
        if let account, let thresholds {
            hasUsageWarning = account.fiveHour?.utilization ?? 0 >= thresholds.fiveHour
                || account.weekly?.utilization ?? 0 >= thresholds.weekly
                || account.fable?.utilization ?? 0 >= thresholds.weekly
        } else {
            hasUsageWarning = false
        }
        pendingSwitch = .claude(
            accountUUID: accountUUID,
            email: email,
            hasUsageWarning: hasUsageWarning
        )
    }

    func requestClaudeReauthentication(accountUUID: String, email: String, pasteCode: ControlSignInFiles? = nil) {
        pendingSwitch = .reauthClaude(accountUUID: accountUUID, email: email, pasteCode: pasteCode)
    }

    func prepareClaudeAccounts() {
        guard
            claudePreparationState != .preparing,
            let claudeMigration,
            let configuration = try? configurationStore.load()
        else { return }
        claudePreparationState = .preparing
        Task {
            let results = await claudeMigration.migrate(profiles: configuration.claudeProfiles)
            applyMigrationResults(results)
            _ = await refreshOnce()
        }
    }

    func claudeCredentialStatus(accountUUID: String) -> ClaudeCredentialMigrationStatus? {
        claudeCredentialStatuses[accountUUID]
    }

    /// Whether Burn can read a usable live Claude login for `accountUUID`; the active card
    /// offers Reauth when not.
    func claudeLiveLoginUsable(accountUUID: String) async -> Bool {
        guard let coordinator else { return true }
        return await coordinator.claudeLiveLoginUsable(accountUUID: accountUUID)
    }

    func requestCodexReauthentication(accountID: String, email: String, isActive: Bool) {
        pendingSwitch = .reauthCodex(accountID: accountID, email: email, isActive: isActive)
    }

    func requestClaudeEnrolment(pasteCode: ControlSignInFiles? = nil) {
        pendingSwitch = .addClaude(pasteCode: pasteCode)
    }

    /// The browser sign-in on this Mac, or with `--paste-code` one finished on another device;
    /// `channel` is then removed when the action ends, however it ends.
    private static func loginRunner(_ channel: ControlSignInChannel?) -> any LoginCommandRunning {
        channel?.loginRunner ?? ProcessLoginCommandRunner()
    }

    func requestCodexEnrolment() {
        pendingSwitch = .addCodex
    }

    // Burn: returns the task, whose value is the outcome as it stood when the action ended,
    // so a queued request can answer with it (a later poll may change `message`).
    @discardableResult
    func confirmSwitch() -> Task<ControlOutcome, Never>? {
        guard
            let target = pendingSwitch,
            let coordinator,
            !isRefreshing,
            !isSwitching
        else {
            return nil
        }
        pendingSwitch = nil
        isSwitching = true
        message = switch target {
        case .claude, .reauthClaude, .addClaude: "Preparing Claude account change. Running sessions will stay open."
        case .codex, .reauthCodex, .addCodex: "Preparing Codex account change."
        case .resetCodex: "Spending a Codex reset credit."
        }
        return Task {
            do {
                var completionMessage: String?
                switch target {
                case let .claude(accountUUID, email, _):
                    _ = try await coordinator.switchClaude(accountUUID: accountUUID)
                    completionMessage = "Claude switched to \(email). Running sessions use it from their next message."
                case let .reauthClaude(accountUUID, email, pasteCode):
                    guard let authenticator, let claudeMigration else {
                        throw UsageWatchCoordinatorError.accountNotEnrolled
                    }
                    let channel = pasteCode.map(ControlSignInChannel.init)
                    defer { channel?.finish() }
                    // The switch service saves what can be saved first, holds the switch lock
                    // through the sign-in, saves the new login into the vault, logs it and tells
                    // running sessions (ClaudeSwitchService.reauthenticate).
                    let previousAccountUUID = activeClaudeAccountUUID
                    try await coordinator.reauthenticateClaude(
                        accountUUID: accountUUID,
                        previousAccountUUID: previousAccountUUID
                    ) { profile in
                        try await authenticator.reauthenticateClaude(profile, runner: Self.loginRunner(channel))
                    }
                    let configuration = try configurationStore.load()
                    applyMigrationResults(await claudeMigration.migrate(profiles: configuration.claudeProfiles))
                    let wasActive = previousAccountUUID?.caseInsensitiveCompare(accountUUID) == .orderedSame
                    completionMessage = wasActive
                        ? "Claude reauthenticated \(email). Running sessions use the new sign-in from their next message."
                        : "Claude reauthenticated and switched to \(email). Running sessions use it from their next message."
                case let .addClaude(pasteCode):
                    guard let authenticator, let claudeMigration else {
                        throw ProviderAuthenticatorError.cliUnavailable
                    }
                    let channel = pasteCode.map(ControlSignInChannel.init)
                    defer { channel?.finish() }
                    let previousAccountUUID = activeClaudeAccountUUID
                    _ = try await coordinator.captureActiveClaudeCredential()
                    let profile = try await authenticator.enrollClaude(runner: Self.loginRunner(channel))
                    let wasEnrolled = try configurationStore.load().claudeProfiles.contains {
                        $0.accountUUID.caseInsensitiveCompare(profile.accountUUID) == .orderedSame
                    }
                    try configurationStore.update(.init(enrollClaudeProfile: profile))
                    let results = await claudeMigration.migrate(
                        profiles: try configurationStore.load().claudeProfiles
                    )
                    applyMigrationResults(results)
                    try await coordinator.noteClaudeSignIn(
                        accountUUID: profile.accountUUID,
                        previousAccountUUID: previousAccountUUID
                    )
                    completionMessage = wasEnrolled
                        ? "\(profile.email) was already enrolled. Claude reauthenticated and switched to it."
                        : "Added \(profile.email). Claude switched to it. Running sessions use it from their next message."
                case let .codex(accountID, email):
                    try await coordinator.switchCodex(accountID: accountID)
                    completionMessage = "Codex switched to \(email)."
                case let .reauthCodex(accountID, _, isActive):
                    guard
                        let authenticator,
                        let profile = try configurationStore.load().codexProfiles.first(where: {
                            $0.accountID == accountID
                        })
                    else {
                        throw UsageWatchCoordinatorError.accountNotEnrolled
                    }
                    let changedLiveCredential = try await authenticator.reauthenticateCodex(
                        profile,
                        isActive: isActive
                    )
                    if changedLiveCredential {
                        completionMessage = "Codex reauthenticated."
                    }
                case .addCodex:
                    guard let authenticator else {
                        throw ProviderAuthenticatorError.cliUnavailable
                    }
                    let profile = try await authenticator.enrollCodex()
                    let configuration = try configurationStore.load()
                    let wasEnrolled = configuration.codexProfiles.contains { $0.accountID == profile.accountID }
                    try configurationStore.update(.init(enrollCodexProfile: profile))
                    completionMessage = if !wasEnrolled {
                        "Added \(profile.email) as standby. Use Switch to make it active."
                    } else if profile.accountID == configuration.activeCodexAccountID {
                        "\(profile.email) is already the active Codex account. Use Reauth on its card to refresh the live session."
                    } else {
                        "\(profile.email) was already enrolled. Its credential was refreshed."
                    }
                case let .resetCodex(accountID, email):
                    let outcome = try await coordinator.resetCodexCredit(accountID: accountID)
                    completionMessage = Self.resetMessage(for: outcome, email: email)
                }
                isSwitching = false
                _ = await refreshOnce()
                if let completionMessage {
                    message = completionMessage
                }
                return ControlOutcome(ok: true, message: completionMessage ?? message)
            } catch {
                isSwitching = false
                if case let .claude(accountUUID, _, _) = target,
                   error as? ClaudeSwitchError == .targetUnavailable {
                    claudeCredentialStatuses[accountUUID] = .reauthenticationRequired
                    claudePreparationState = .attention
                }
                message = Self.safeMessage(for: error)
                return ControlOutcome(ok: false, message: message)
            }
        }
    }

    static func resetMessage(for outcome: CodexResetCreditOutcome, email: String) -> String {
        switch outcome {
        case .reset: "Reset applied for \(email). Limits refreshed."
        case .nothingToReset: "Nothing to reset for \(email). No limit is exhausted, so the credit was kept."
        case .noCredit: "\(email) has no reset credits available."
        case .alreadyRedeemed: "That reset was already applied for \(email)."
        }
    }

    private func refreshHistoryOnce() async {
        guard let coordinator,
              let history = await coordinator.refreshHistory(now: Date(), timeZone: .current),
              let current = snapshot else {
            return
        }
        snapshot = UsageWatchSnapshot(
            updatedAt: current.updatedAt,
            claudeAccounts: current.claudeAccounts,
            codexAccounts: current.codexAccounts,
            history: history,
            claudeRecommendation: current.claudeRecommendation,
            claudeAutomaticSwitch: current.claudeAutomaticSwitch,
            codexRecommendation: current.codexRecommendation,
            codexAutomaticSwitch: current.codexAutomaticSwitch,
            codexAllLimited: current.codexAllLimited,
            claudeSelectionOutcome: current.claudeSelectionOutcome,
            hasProviderWarning: current.hasProviderWarning
        )
    }

    private func refreshHistoryAndPollInterval() async -> TimeInterval {
        await refreshHistoryOnce()
        return (try? configurationStore.load().pollInterval) ?? 300
    }

    private static let logger = Logger(subsystem: BuildProfile.loggerSubsystem, category: "usage-watch")

    /// The UI shows a safe sentence; the real error goes to the unified log for diagnosis.
    static func safeMessage(for error: Error) -> String {
        logger.error("usage watch failure: \(String(describing: error), privacy: .public)")
        return switch error {
        case ApplicationLockError.alreadyRunning:
            "Usage Watch is already running."
        case is ClaudeAccountServiceError, is KeychainError:
            "Account credentials are unavailable."
        case ClaudeSwitchError.busy:
            "Another Claude account change is in progress. Try again in a moment."
        case ClaudeSwitchError.recoveryRequired:
            "Claude switching is paused because rollback could not be verified."
        case ClaudeSwitchError.targetUnavailable:
            "That Claude account needs to be reauthenticated before switching."
        case ClaudeSwitchError.targetCheckFailed:
            "That Claude account could not be checked right now. Try again in a moment."
        case ClaudeSwitchError.liveIdentityUnverified:
            "Couldn't confirm which Claude account is signed in. Try again in a moment."
        case ClaudeSwitchError.activationFailed(.sharedCredentialWrite):
            "Claude credentials could not be updated. Your previous account was restored."
        case ClaudeSwitchError.activationFailed(.claudeStateWrite):
            "Claude account state could not be updated. Your previous account was restored."
        case ClaudeSwitchError.activationFailed(.sharedCredentialVerification):
            "Claude rejected the credential update. Your previous account was restored."
        case ClaudeSwitchError.activationFailed(.claudeStateVerification):
            "Claude rejected the account state update. Your previous account was restored."
        case ClaudeSwitchError.activationFailed(.journalCleanup):
            "Claude switched, but its safety journal could not be cleared. Your previous account was restored."
        case ClaudeSwitchError.previousLoginNotRestored:
            "Sign-in did not finish as asked, and Claude is now signed in to another account. Your previous sign-in could not be put back. Check `burn-control status`."
        case is ClaudeSwitchError:
            "Claude could not switch safely. No retry was attempted."
        case ProviderAuthenticatorError.identityMismatch:
            // A Claude reauth throws this only once the previous login is live again.
            "Sign-in used a different account than requested. Your previous sign-in was kept. Retry with the requested email."
        case ProviderAuthenticatorError.timedOut:
            "Sign-in timed out. Your previous account was left unchanged."
        case ProviderAuthenticatorError.cliUnavailable:
            "The provider's command-line tool is not available."
        case is ProviderAuthenticatorError:
            "Sign-in could not be completed."
        case UsageWatchCoordinatorError.switchingDisabled:
            "Usage-only mode is on. Turn it off in Settings to switch accounts."
        case UsageWatchCoordinatorError.agentRunActive:
            "An agent run is using Codex. Try again when it finishes."
        case CodexResetError.accessTokenExpiresSoon:
            "That Codex account's access token expires within \(Int(CodexAccountService.resetTokenMargin / 60)) minutes, so no reset was sent. Burn's next poll renews it. Try again in a few minutes."
        case is DecodingError:
            "Usage Watch configuration is invalid."
        default:
            "Usage Watch could not refresh. Check account authentication."
        }
    }

    private func statusMessage(for snapshot: UsageWatchSnapshot?) -> String? {
        guard let snapshot else { return nil }
        let sentences = [
            snapshot.claudeAutomaticSwitch.map(Self.claudeSwitchMessage),
            snapshot.codexAutomaticSwitch.map(Self.codexSwitchMessage),
        ].compactMap { $0 }
        if !sentences.isEmpty {
            return sentences.joined(separator: " ")
        }
        return snapshot.hasProviderWarning
            ? "Some usage readings are stale. Refresh or reauthenticate the affected account."
            : nil
    }

    public static func claudeSwitchMessage(_ event: ClaudeAutomaticSwitchEvent) -> String {
        switch event.outcome {
        case .switched:
            "Claude automatically switched to \(event.email). Existing sessions can continue."
        case .reauthenticationRequired:
            "Automatic switching paused: \(event.email) needs reauthentication."
        case .recoveryRequired:
            "Claude switching is paused because rollback could not be verified."
        case .failed where event.identityUnverified == true:
            "Couldn't confirm which Claude account is signed in. Burn will try again on the next check."
        case .failed:
            "Claude could not switch safely. No retry was attempted."
        }
    }

    public static func codexSwitchMessage(_ event: CodexAutomaticSwitchEvent) -> String {
        switch event.outcome {
        case .switched:
            "Codex automatically switched to \(event.email)."
        case .reauthenticationRequired:
            "Codex automatic switching paused: \(event.email) needs reauthentication."
        case .paused:
            "Codex switching is paused because the stored credential did not match \(event.email)."
        case .failed:
            "Codex could not switch safely. No retry was attempted."
        }
    }

    /// Shared by the notice bar and the alert email.
    public static func codexAllLimitedMessage(_ state: CodexAllLimited?, now: Date = Date()) -> String {
        let base = "Codex is at its limit and no other account can take over."
        guard let next = state?.nextHeadroomAt, next > now else { return base }
        let when = Calendar.current.isDate(next, inSameDayAs: now)
            ? next.formatted(date: .omitted, time: .shortened)
            : next.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
        return "\(base) Next headroom \(when)."
    }

    private func notifyForCodexAutomaticSwitch(_ event: CodexAutomaticSwitchEvent) {
        let identifier = "switched:\(event.accountID)"
        guard identifier != lastNotifiedRecommendationID else { return }
        lastNotifiedRecommendationID = identifier
        deliverNotification(
            identifier: "usage-watch-codex-switch",
            title: "Codex switched to \(event.email)",
            body: "Idle \(names.codexSessions) are refreshing now. Busy threads will refresh when safe."
        )
    }

    func syncUsageOnly(_ configured: Bool) async {
        guard configured != usageOnly else { return }
        usageOnly = configured
        await controlExtension.usageOnlyChanged(.synced(configured))
    }

    private func refreshClaudeReadiness(configuration: UsageWatchConfiguration) async {
        guard let claudeMigration else {
            claudePreparationState = .attention
            return
        }
        let results = await claudeMigration.readiness(profiles: configuration.claudeProfiles)
        applyMigrationResults(results)
    }

    private func applyMigrationResults(_ results: [ClaudeCredentialMigrationResult]) {
        claudeCredentialStatuses = Dictionary(
            uniqueKeysWithValues: results.map { ($0.accountUUID, $0.status) }
        )
        if results.allSatisfy({ [.ready, .migrated].contains($0.status) }) {
            claudePreparationState = .ready
        } else if results.contains(where: { $0.status == .migrationRequired }) {
            claudePreparationState = .required
        } else {
            claudePreparationState = .attention
        }
    }

    private func notifyForNewCodexRecommendation(_ recommendation: CodexSwitchRecommendation?) {
        guard let recommendation else {
            lastNotifiedRecommendationID = nil
            return
        }
        let windows = recommendation.triggeredWindows.map { String(describing: $0) }.sorted()
        let identifier = "\(recommendation.accountID):\(windows)"
        guard identifier != lastNotifiedRecommendationID else { return }
        lastNotifiedRecommendationID = identifier
        deliverNotification(
            identifier: "usage-watch-codex-recommendation",
            title: "Codex account nearing its limit",
            body: "Switch to \(recommendation.email) when convenient."
        )
    }

    private func deliverNotification(identifier: String, title: String, body: String) {
        // Burn: posted through osascript; see ControlNotification.
        _ = identifier
        ControlNotification.post(title: title, body: body)
    }

}

// Burn: the home is passed in so tests can point every path at a scratch folder.
public struct AppPaths {
    public let home: URL

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    public var support: URL {
        home.appending(path: "Library/Application Support/claude-plan-watch", directoryHint: .isDirectory)
    }

    public var configuration: URL { support.appending(path: "config.json") }
    var applicationLock: URL { support.appending(path: "native-app.lock") }
    var nativeClaudeCache: URL { support.appending(path: "native-claude-cache.json") }
    var claudeCredentials: URL {
        support.appending(path: "credentials/claude", directoryHint: .isDirectory)
    }
    var claudeSwitchLock: URL { support.appending(path: "claude-switch.lock") }
    var claudeSwitchJournal: URL { support.appending(path: "claude-switch-journal.json") }
    /// Every Claude swap on this machine: time, from, to, why, and the outcome.
    var claudeSwitchLog: URL { support.appending(path: "claude-switch-log.jsonl") }
    /// One line per refresh explaining why the app did or did not swap Claude accounts.
    var claudeDecisionLog: URL { support.appending(path: "claude-decision-log.jsonl") }
    /// Every hard limit error the `StopFailure` hook reported, appended by the CLI.
    var claudeBlockNotes: URL { support.appending(path: "claude-block-notes.jsonl") }
    /// Claude Code's settings. Read only, to check the limit hook is installed.
    var claudeSettings: URL { home.appending(path: ".claude/settings.json") }
    /// Claude Code's config folder. Its `.credentials.json` is what running sessions watch.
    var claudeConfig: URL { home.appending(path: ".claude", directoryHint: .isDirectory) }
    var nativeCodexCache: URL { support.appending(path: "native-codex-cache.json") }
    var historyDatabase: URL { support.appending(path: "native-usage-history.sqlite3") }
    var rateCache: URL { support.appending(path: "usage-model-rates.json") }
    var claudeState: URL { home.appending(path: ".claude.json") }
    var claudeProjects: URL { home.appending(path: ".claude/projects", directoryHint: .isDirectory) }
    public var codexHome: URL {
        ProcessInfo.processInfo.environment["CODEX_HOME"].map(URL.init(fileURLWithPath:))
            ?? home.appending(path: ".codex", directoryHint: .isDirectory)
    }
    var codexSessions: URL { codexHome.appending(path: "sessions", directoryHint: .isDirectory) }
    var codexArchivedSessions: URL { codexHome.appending(path: "archived_sessions", directoryHint: .isDirectory) }
}

private actor UnavailableCodexService: CodexAccountServicing {
    func accounts(
        configuration: UsageWatchConfiguration,
        now: Date
    ) -> [CodexAccountUsage] {
        configuration.codexProfiles.map { profile in
            CodexAccountUsage(
                accountID: profile.accountID,
                email: profile.email,
                isActive: profile.accountID == configuration.activeCodexAccountID,
                freshness: .unavailable,
                shortWindow: nil,
                weekly: nil,
                plan: profile.plan,
                issue: .cliUnavailable
            )
        }
    }

    func switchCodex(to target: CodexProfile, configuration: UsageWatchConfiguration) throws {
        throw CodexAppServerError.timedOut
    }

    func resetCredit(
        profile: CodexProfile,
        configuration: UsageWatchConfiguration
    ) throws -> CodexResetCreditOutcome {
        throw CodexAppServerError.timedOut
    }
}

private enum LegacyWatcherDetector {
    static func isRunning() -> Bool {
        guard let data = try? ProcessOutputCapture.run(
            executable: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axo", "pid=,command="]
        ) else {
            return false
        }
        let text = String(decoding: data, as: UTF8.self)
        return text.split(separator: "\n").contains { line in
            LegacyWatcherCommand.matches(String(line))
        }
    }
}

// Burn: what a confirmed action ended with.
struct ControlOutcome: Sendable {
    let ok: Bool
    let message: String?
}
