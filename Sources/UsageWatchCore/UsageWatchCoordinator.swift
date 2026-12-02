import Foundation
import UsageWatchModels

public protocol ClaudeAccountServicing: Sendable {
    func accounts(
        configuration: UsageWatchConfiguration,
        now: Date
    ) async -> [ClaudeAccountUsage]
}

public protocol ClaudeAccountSwitching: Sendable {
    func switchAccount(
        to target: ClaudeProfile,
        enrolledProfiles: [ClaudeProfile],
        reason: ClaudeSwitchReason,
        now: Date
    ) async throws -> ClaudeSwitchResult
    /// Saves the live Claude credential into the vault. Returns false when the active
    /// account is not enrolled, so there is nothing safe to keep.
    func captureActiveCredential(enrolledProfiles: [ClaudeProfile]) async throws -> Bool
    /// Logs a sign-in that replaced the live login and tells running sessions.
    func recordSignIn(
        to target: ClaudeProfile,
        from previousAccountUUID: String?,
        enrolledProfiles: [ClaudeProfile],
        now: Date
    ) async
    /// Whether Burn can read a usable live login for that account (see ClaudeSwitchService).
    func liveLoginUsable(of accountUUID: String, now: Date) async -> Bool
    /// Capture, sign in, save the new login, log it and tell sessions (see ClaudeSwitchService).
    func reauthenticate(
        _ target: ClaudeProfile,
        previousAccountUUID: String?,
        enrolledProfiles: [ClaudeProfile],
        now: Date,
        signIn: @Sendable () async throws -> Void
    ) async throws
}

extension ClaudeSwitchService: ClaudeAccountSwitching {}

public protocol CodexAccountServicing: Sendable {
    func accounts(
        configuration: UsageWatchConfiguration,
        now: Date
    ) async -> [CodexAccountUsage]
    func switchCodex(
        to target: CodexProfile,
        configuration: UsageWatchConfiguration
    ) async throws
    func resetCredit(
        profile: CodexProfile,
        configuration: UsageWatchConfiguration
    ) async throws -> CodexResetCreditOutcome
    func resetCredit(profile: CodexProfile, configuration: UsageWatchConfiguration,
                     requestID: String, expectedExpiry: Date) async throws -> CodexResetCreditOutcome
    /// Throws when the automatic `resetCredit` would refuse before sending anything (no
    /// vaulted login, wrong account, access token expires too soon, no Codex). Reads only.
    func checkAutomaticReset(profile: CodexProfile) async throws
}
extension CodexAccountServicing {
    public func resetCredit(profile: CodexProfile, configuration: UsageWatchConfiguration,
                            requestID: String, expectedExpiry: Date) async throws -> CodexResetCreditOutcome {
        throw CodexAppServerError.requestFailed
    }
    /// Control's stand-in service when the Codex binary is missing relies on this default.
    public func checkAutomaticReset(profile: CodexProfile) async throws {
        throw CodexResetError.codexUnavailable
    }
}

public protocol UsageHistoryRefreshing: Sendable {
    func refresh(now: Date, timeZone: TimeZone) async throws -> UsageHistorySummary
}


public actor UsageWatchCoordinator {
    private let configurationStore: ConfigurationStore
    private let claude: any ClaudeAccountServicing
    private let claudeSwitcher: (any ClaudeAccountSwitching)?
    private let codex: any CodexAccountServicing
    private let history: any UsageHistoryRefreshing
    /// True while a scheduled agent run is using Codex. Switching accounts under a run
    /// would rewrite the credential it is holding open, so the app waits instead.
    private let codexSwitchHeld: @Sendable () -> Bool
    /// One line per refresh explaining what the Claude arm decided. Nil in tests that
    /// do not care.
    private let decisionLog: ClaudeDecisionLog?
    /// Limit errors Claude Code reported. Nil in tests that do not care.
    private let blockNotes: ClaudeBlockNotesFile?
    /// Read only, to learn when the active account took over. `ClaudeSwitchService` writes it.
    private let switchLog: ClaudeSwitchLog?
    private var latestHistory: UsageHistorySummary?
    private var lastClaudeAutomaticAttemptID: String?
    private var lastCodexAutomaticAttemptID: String?

    public init(
        configurationStore: ConfigurationStore,
        claude: any ClaudeAccountServicing,
        claudeSwitcher: (any ClaudeAccountSwitching)? = nil,
        codex: any CodexAccountServicing,
        history: any UsageHistoryRefreshing,
        codexSwitchHeld: @escaping @Sendable () -> Bool = { false },
        decisionLog: ClaudeDecisionLog? = nil,
        blockNotes: ClaudeBlockNotesFile? = nil,
        switchLog: ClaudeSwitchLog? = nil
    ) {
        self.configurationStore = configurationStore
        self.claude = claude
        self.claudeSwitcher = claudeSwitcher
        self.codex = codex
        self.history = history
        self.codexSwitchHeld = codexSwitchHeld
        self.decisionLog = decisionLog
        self.blockNotes = blockNotes
        self.switchLog = switchLog
    }

    public func refresh(now: Date, timeZone: TimeZone) async throws -> UsageWatchSnapshot {
        let configuration = try configurationStore.load()
        async let initialClaude = claude.accounts(configuration: configuration, now: now)
        async let initialCodexAccounts = codex.accounts(configuration: configuration, now: now)
        var claudeAccounts = await initialClaude
        let codexAccounts = await initialCodexAccounts
        let blocks = blockNotes?.blocks(now: now) ?? []
        let activeSince = claudeAccounts.first(where: \.isActive)
            .flatMap { switchLog?.lastSwitch(toAccountUUID: $0.accountUUID) }
        // Captured before the arm re-selects, so the log records what drove this refresh.
        let triggeringBlock = claudeAccounts.first(where: \.isActive).flatMap {
            ClaudeAccountSelector.triggeringBlock(
                active: $0,
                blocks: blocks,
                activeSince: activeSince,
                now: now
            )
        }
        var claudeSelection = ClaudeAccountSelector.select(
            accounts: claudeAccounts,
            thresholds: configuration.claudeThresholds,
            paidFallbackAccountUUID: configuration.claudePaidFallbackAccountUUID,
            blocks: blocks,
            activeSince: activeSince,
            now: now
        )
        // Captured before the arm, which re-selects after a successful swap.
        let triggeredWindows = claudeSelection.recommendation?.triggeredWindows ?? []
        let cause = claudeSelection.cause
        let selectedPaidFallback = claudeSelection.isPaidFallback
        var decision = Self.decision(for: claudeSelection)
        var decisionTargetUUID: String?
        var decisionAttemptID: String?
        var automaticSwitch: ClaudeAutomaticSwitchEvent?
        if let recommendation = claudeSelection.recommendation, let claudeSwitcher, !configuration.usageOnly {
            let activeUUID = claudeAccounts.first(where: \.isActive)?.accountUUID ?? "unknown"
            // A block attempt id can never equal a percentage one, so a latched percentage
            // failure cannot swallow the swap a real limit error asks for.
            let attemptID: String = if case let .block(limitType, resetsAt) = cause {
                "block:\(activeUUID):\(recommendation.accountUUID):\(limitType.rawValue):\(Int(resetsAt.timeIntervalSince1970))"
            } else if cause == .loginRejected {
                "rejected:\(activeUUID):\(recommendation.accountUUID)"
            } else {
                "\(activeUUID):\(recommendation.accountUUID):\(recommendation.triggeredWindows.map(\.rawValue).joined(separator: ","))"
            }
            decisionTargetUUID = recommendation.accountUUID
            decisionAttemptID = attemptID
            if attemptID == lastClaudeAutomaticAttemptID {
                decision = .attemptLatched
            } else if let target = configuration.claudeProfiles.first(where: {
                $0.accountUUID.caseInsensitiveCompare(recommendation.accountUUID) == .orderedSame
            }) {
                lastClaudeAutomaticAttemptID = attemptID
                do {
                    let result = try await claudeSwitcher.switchAccount(
                        to: target,
                        enrolledProfiles: configuration.claudeProfiles,
                        reason: Self.reason(for: cause, recommendation: recommendation, accounts: claudeAccounts),
                        now: now
                    )
                    automaticSwitch = ClaudeAutomaticSwitchEvent(
                        accountUUID: target.accountUUID,
                        email: target.email,
                        outcome: .switched
                    )
                    decision = if case .alreadyActive = result {
                        .alreadyActive
                    } else if selectedPaidFallback {
                        .paidFallback
                    } else {
                        .switched
                    }
                    claudeAccounts = await claude.accounts(configuration: configuration, now: now)
                    // The swap is logged with this same `now`, so passing it as `activeSince`
                    // makes the re-selection ignore every note that predates the takeover.
                    claudeSelection = ClaudeAccountSelector.select(
                        accounts: claudeAccounts,
                        thresholds: configuration.claudeThresholds,
                        paidFallbackAccountUUID: configuration.claudePaidFallbackAccountUUID,
                        blocks: blocks,
                        activeSince: now,
                        now: now
                    )
                } catch let error as ClaudeSwitchError {
                    automaticSwitch = ClaudeAutomaticSwitchEvent(
                        accountUUID: target.accountUUID,
                        email: target.email,
                        outcome: Self.outcome(for: error),
                        identityUnverified: error == .liveIdentityUnverified ? true : nil
                    )
                    decision = Self.decision(for: error)
                    // A lock collision, a failed check or live files caught mid-change are
                    // transient and say nothing about the accounts. Latching one would silence a
                    // block swap until the window reset.
                    if [.busy, .targetCheckFailed, .liveIdentityUnverified].contains(error) {
                        lastClaudeAutomaticAttemptID = nil
                    }
                } catch {
                    automaticSwitch = ClaudeAutomaticSwitchEvent(
                        accountUUID: target.accountUUID,
                        email: target.email,
                        outcome: .failed
                    )
                    decision = .switchFailed
                }
            } else {
                // The selector named an account the configuration no longer enrols, which
                // leaves the machine as stuck as having no target at all. Say so on the
                // snapshot too, or the alert never fires.
                decision = .noEligibleTarget
                claudeSelection = .noEligibleTarget
                // No swap was attempted, so naming a target would misreport the log.
                decisionTargetUUID = nil
                decisionAttemptID = nil
            }
        } else if claudeSelection.recommendation == nil {
            lastClaudeAutomaticAttemptID = nil
        }
        let claudeRecommendation = claudeSelection.recommendation
        let blockedUntil = ClaudeBlockNotesFile.blockedUntil(from: blocks)
        Self.log(
            decisionLog,
            entry: ClaudeDecisionLogEntry(
                time: now,
                host: Self.host,
                // Derived from what decided this refresh, not from who called it — and from
                // the block itself, so a block nothing could be done about still says so.
                trigger: triggeringBlock == nil ? .poll : .blockNote,
                activeAccountUUID: claudeAccounts.first(where: \.isActive)?.accountUUID,
                accounts: claudeAccounts.map {
                    Self.decisionAccount($0, blockedUntil: blockedUntil[$0.accountUUID.lowercased()])
                },
                thresholds: configuration.claudeThresholds,
                blocks: blocks.map {
                    ClaudeDecisionBlock(
                        accountUUID: $0.accountUUID,
                        limitType: $0.limitType.rawValue,
                        resetsAt: $0.resetsAt
                    )
                },
                outcome: decision,
                targetAccountUUID: decisionTargetUUID,
                triggeredWindows: triggeredWindows,
                attemptID: decisionAttemptID
            )
        )
        blockNotes?.compactIfNeeded(now: now)
        var resolvedCodex = codexAccounts
        var codexThresholds = configuration.codexThresholds
        var codexRecommendation = Self.codexRecommendation(
            accounts: resolvedCodex,
            thresholds: codexThresholds
        )
        var codexAutomaticSwitch: CodexAutomaticSwitchEvent?
        // Either window at its threshold switches. A held switch is not an attempt: the
        // recommendation stays live so the next refresh after the run acts on it.
        if let recommendation = codexRecommendation,
           !configuration.usageOnly,
           !codexSwitchHeld() {
            let activeID = configuration.activeCodexAccountID ?? "unknown"
            let windows = recommendation.triggeredWindows.map { String(describing: $0) }.sorted().joined(separator: ",")
            let attemptID = "\(activeID):\(recommendation.accountID):\(windows)"
            if attemptID != lastCodexAutomaticAttemptID,
               let target = configuration.codexProfiles.first(where: { $0.accountID == recommendation.accountID }) {
                lastCodexAutomaticAttemptID = attemptID
                do {
                    try await codex.switchCodex(to: target, configuration: configuration)
                    codexAutomaticSwitch = CodexAutomaticSwitchEvent(
                        accountID: target.accountID,
                        email: target.email,
                        outcome: .switched
                    )
                    // The switch rewrote the active account in the configuration store.
                    let switched = try configurationStore.load()
                    resolvedCodex = await codex.accounts(configuration: switched, now: now)
                    codexThresholds = switched.codexThresholds
                    codexRecommendation = Self.codexRecommendation(
                        accounts: resolvedCodex,
                        thresholds: codexThresholds
                    )
                } catch let error as CodexAccountServiceError {
                    codexAutomaticSwitch = CodexAutomaticSwitchEvent(
                        accountID: target.accountID,
                        email: target.email,
                        outcome: Self.outcome(for: error)
                    )
                } catch {
                    codexAutomaticSwitch = CodexAutomaticSwitchEvent(
                        accountID: target.accountID,
                        email: target.email,
                        outcome: .failed
                    )
                }
            }
        } else if codexRecommendation == nil {
            lastCodexAutomaticAttemptID = nil
        }
        let codexAllLimited = Self.codexAllLimited(
            accounts: resolvedCodex,
            recommendation: codexRecommendation,
            thresholds: codexThresholds
        )
        let warning = claudeAccounts.contains { $0.freshness != .fresh }
            || resolvedCodex.contains { $0.freshness != .fresh }
        return UsageWatchSnapshot(
            updatedAt: now,
            claudeAccounts: claudeAccounts,
            codexAccounts: resolvedCodex,
            history: latestHistory,
            claudeRecommendation: claudeRecommendation,
            claudeAutomaticSwitch: automaticSwitch,
            codexRecommendation: codexRecommendation,
            codexAutomaticSwitch: codexAutomaticSwitch,
            codexAllLimited: codexAllLimited,
            claudeSelectionOutcome: claudeSelection.code,
            hasProviderWarning: warning
        )
    }

    public func switchClaude(accountUUID: String, now: Date = Date()) async throws -> ClaudeSwitchResult {
        let configuration = try configurationStore.load()
        guard !configuration.usageOnly else { throw UsageWatchCoordinatorError.switchingDisabled }
        guard
            let claudeSwitcher,
            let target = configuration.claudeProfiles.first(where: {
                $0.accountUUID.caseInsensitiveCompare(accountUUID) == .orderedSame
            })
        else {
            throw UsageWatchCoordinatorError.accountNotEnrolled
        }
        return try await claudeSwitcher.switchAccount(
            to: target,
            enrolledProfiles: configuration.claudeProfiles,
            reason: .manual,
            now: now
        )
    }

    /// Call before any sign-in that replaces the live Claude credential, so the outgoing
    /// account keeps its newest refresh token and can be switched back to later.
    public func captureActiveClaudeCredential() async throws -> Bool {
        guard let claudeSwitcher else { return false }
        let configuration = try configurationStore.load()
        return try await claudeSwitcher.captureActiveCredential(
            enrolledProfiles: configuration.claudeProfiles
        )
    }

    /// Whether Burn can read a usable live Claude login for `accountUUID`. Without a switcher it
    /// reads as usable, so the active account is never offered a reauth there is nothing to run
    /// it with.
    public func claudeLiveLoginUsable(accountUUID: String, now: Date = Date()) async -> Bool {
        await claudeSwitcher?.liveLoginUsable(of: accountUUID, now: now) ?? true
    }

    /// Reauth of an enrolled Claude account: `signIn` runs the browser sign-in for its profile.
    /// The switcher saves what can be saved first and the new login after (see
    /// ClaudeSwitchService.reauthenticate). Refuses before signing in when the account is not
    /// enrolled or there is no switcher to keep the vault and the live login in step.
    public func reauthenticateClaude(
        accountUUID: String,
        previousAccountUUID: String?,
        now: Date = Date(),
        signIn: @escaping @Sendable (ClaudeProfile) async throws -> Void
    ) async throws {
        let configuration = try configurationStore.load()
        guard
            let claudeSwitcher,
            let target = configuration.claudeProfiles.first(where: {
                $0.accountUUID.caseInsensitiveCompare(accountUUID) == .orderedSame
            })
        else {
            throw UsageWatchCoordinatorError.accountNotEnrolled
        }
        try await claudeSwitcher.reauthenticate(
            target,
            previousAccountUUID: previousAccountUUID,
            enrolledProfiles: configuration.claudeProfiles,
            now: now
        ) {
            try await signIn(target)
        }
    }

    /// Call after a browser sign-in (reauthenticate or add) so the swap is logged and
    /// running sessions move to the new login like any other switch.
    public func noteClaudeSignIn(
        accountUUID: String,
        previousAccountUUID: String?,
        now: Date = Date()
    ) async throws {
        let configuration = try configurationStore.load()
        guard
            let claudeSwitcher,
            let target = configuration.claudeProfiles.first(where: {
                $0.accountUUID.caseInsensitiveCompare(accountUUID) == .orderedSame
            })
        else {
            throw UsageWatchCoordinatorError.accountNotEnrolled
        }
        await claudeSwitcher.recordSignIn(
            to: target,
            from: previousAccountUUID,
            enrolledProfiles: configuration.claudeProfiles,
            now: now
        )
    }

    public func switchCodex(accountID: String) async throws {
        let configuration = try configurationStore.load()
        guard !configuration.usageOnly else { throw UsageWatchCoordinatorError.switchingDisabled }
        guard !codexSwitchHeld() else { throw UsageWatchCoordinatorError.agentRunActive }
        guard let target = configuration.codexProfiles.first(where: {
            $0.accountID == accountID
        }) else {
            throw UsageWatchCoordinatorError.accountNotEnrolled
        }
        try await codex.switchCodex(to: target, configuration: configuration)
    }

    public func resetCodexCredit(accountID: String) async throws -> CodexResetCreditOutcome {
        let configuration = try configurationStore.load()
        guard let profile = configuration.codexProfiles.first(where: {
            $0.accountID == accountID
        }) else {
            throw UsageWatchCoordinatorError.accountNotEnrolled
        }
        return try await codex.resetCredit(profile: profile, configuration: configuration)
    }

    public func refreshHistory(now: Date, timeZone: TimeZone) async -> UsageHistorySummary? {
        guard let refreshed = try? await history.refresh(now: now, timeZone: timeZone) else {
            return latestHistory
        }
        latestHistory = refreshed
        return refreshed
    }

    private static func codexRecommendation(
        accounts: [CodexAccountUsage],
        thresholds: UsageThresholds
    ) -> CodexSwitchRecommendation? {
        guard let active = accounts.first(where: \.isActive), active.freshness == .fresh else {
            return nil
        }
        let triggered = CodexAccountSelector.limitedWindows(active, thresholds: thresholds)
        guard
            !triggered.isEmpty,
            let target = CodexAccountSelector.recommendedAccount(
                from: accounts,
                thresholds: thresholds,
                requiredWindows: triggered
            )
        else {
            return nil
        }
        return CodexSwitchRecommendation(
            accountID: target.accountID,
            email: target.email,
            triggeredWindows: triggered
        )
    }

    /// The active account is fresh and over a threshold, yet no account can take over:
    /// every other one is over a threshold or could not be read.
    /// Only reported, so a pool with no headroom stays put instead of thrashing.
    private static func codexAllLimited(
        accounts: [CodexAccountUsage],
        recommendation: CodexSwitchRecommendation?,
        thresholds: UsageThresholds
    ) -> CodexAllLimited? {
        guard
            recommendation == nil,
            let active = accounts.first(where: \.isActive),
            active.freshness == .fresh,
            !CodexAccountSelector.limitedWindows(active, thresholds: thresholds).isEmpty
        else {
            return nil
        }
        let allRead = accounts.allSatisfy { $0.freshness == .fresh }
        return CodexAllLimited(
            nextHeadroomAt: allRead
                ? CodexAccountSelector.nextHeadroom(from: accounts, thresholds: thresholds)
                : nil
        )
    }

    private static func outcome(for error: CodexAccountServiceError) -> CodexAutomaticSwitchOutcome {
        switch error {
        case .credentialUnavailable: .reauthenticationRequired
        case .identityMismatch: .paused
        }
    }

    /// Pairs each window that fired with the active account's reading, for the swap log.
    private static func triggers(
        _ windows: [ClaudeUsageWindowKind],
        active: ClaudeAccountUsage?
    ) -> [ClaudeSwitchTrigger] {
        windows.compactMap { window in
            let reading = switch window {
            case .fiveHour: active?.fiveHour
            case .weekly: active?.weekly
            case .fable: active?.fable
            }
            return reading.map { ClaudeSwitchTrigger(window: window, utilization: $0.utilization) }
        }
    }

    /// `gethostname` once per process; the decision log stamps every line with it.
    private static let host = ClaudeSwitchService.localHostName()

    /// Logging must never fail a refresh: the log is a record, not part of the work.
    private static func log(_ log: ClaudeDecisionLog?, entry: ClaudeDecisionLogEntry) {
        try? log?.append(entry)
    }

    /// A recommendation the app will not act on still counts as switching being off:
    /// either usage-only mode or a build with no switcher wired in.
    private static func decision(for selection: ClaudeSelectionOutcome) -> ClaudeDecisionOutcome {
        switch selection {
        case .switchTo, .paidFallback: .switchingDisabled
        case .notTriggered: .notTriggered
        case .activeNotFresh: .activeNotFresh
        case .activeUnknown: .activeUnknown
        case .noEligibleTarget: .noEligibleTarget
        case .paidFallbackReauthenticationRequired: .reauthenticationRequired
        case .paidFallbackUnavailable: .paidFallbackUnavailable
        }
    }

    private static func decision(for error: ClaudeSwitchError) -> ClaudeDecisionOutcome {
        switch error {
        case .busy: .lockBusy
        case .targetUnavailable: .reauthenticationRequired
        case .targetCheckFailed: .targetCheckFailed
        case .recoveryRequired: .recoveryRequired
        case .liveIdentityUnverified: .liveIdentityUnverified
        // Exhaustive on purpose: a new switch error has to be classified here, not silently
        // folded into the generic failure.
        // A reauth's error only; a switch never throws `previousLoginNotRestored`.
        case .targetNotEnrolled, .activeAccountNotEnrolled, .invalidCredential,
             .activationFailed, .previousLoginNotRestored: .switchFailed
        }
    }

    private static func decisionAccount(
        _ account: ClaudeAccountUsage,
        blockedUntil: Date?
    ) -> ClaudeDecisionAccount {
        ClaudeDecisionAccount(
            accountUUID: account.accountUUID,
            email: account.email,
            isActive: account.isActive,
            freshness: account.freshness,
            fiveHour: account.fiveHour?.utilization,
            weekly: account.weekly?.utilization,
            fable: account.fable?.utilization,
            blockedUntil: blockedUntil
        )
    }

    /// A hard block is logged as the window it really was. Mapping it onto a percentage
    /// trigger would record a number that did not cause anything.
    private static func reason(
        for cause: ClaudeSelectionCause?,
        recommendation: ClaudeSwitchRecommendation,
        accounts: [ClaudeAccountUsage]
    ) -> ClaudeSwitchReason {
        if case let .block(limitType, _) = cause { return .limitBlock(limitType) }
        if cause == .loginRejected { return .loginRejected }
        return .automatic(triggers(
            recommendation.triggeredWindows,
            active: accounts.first(where: \.isActive)
        ))
    }

    private static func outcome(for error: ClaudeSwitchError) -> ClaudeAutomaticSwitchOutcome {
        switch error {
        case .targetUnavailable: .reauthenticationRequired
        case .recoveryRequired: .recoveryRequired
        default: .failed
        }
    }

}

public actor DefaultUsageHistoryService: UsageHistoryRefreshing {
    private let store: UsageHistoryStore
    private let claudeRoots: [URL]
    private let codexRoots: [URL]
    private let rateLoader: UsageRateLoader
    private var appliedRates: [String: ModelRate]?

    public init(
        store: UsageHistoryStore,
        claudeRoots: [URL],
        codexRoots: [URL],
        rateLoader: UsageRateLoader
    ) {
        self.store = store
        self.claudeRoots = claudeRoots
        self.codexRoots = codexRoots
        self.rateLoader = rateLoader
    }

    public func refresh(now: Date, timeZone: TimeZone) async throws -> UsageHistorySummary {
        let rates = await rateLoader.load(now: now)
        if appliedRates != rates {
            try await store.reprice(using: rates)
            appliedRates = rates
        }
        let indexer = UsageHistoryIndexer(
            store: store,
            claudeRoots: claudeRoots,
            codexRoots: codexRoots,
            rates: rates
        )
        // Detached at utility QoS on purpose. The history poll is kicked off from the
        // MainActor, so without this the index walk inherits user-initiated priority and
        // competes with the UI and every other app for cores during a full re-index.
        return try await Task.detached(priority: .utility) {
            try await indexer.refresh(now: now, timeZone: timeZone).summary
        }.value
    }
}

public enum UsageWatchCoordinatorError: Error, Equatable, Sendable {
    case accountNotEnrolled
    /// The configuration is in usage-only mode, so credentials are never rewritten.
    case switchingDisabled
    /// A scheduled agent run is using Codex right now.
    case agentRunActive
}
