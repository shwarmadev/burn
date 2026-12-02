// The `burn-control run` service: the original Control app's account work (ControlRunner) plus the
// two things its window used to provide, a status anyone can read and a way to ask for the
// manual actions. Runs as a LaunchAgent in the user's login session.
import Foundation
import UsageWatchCore
import UsageWatchModels

/// What the service is doing, written beside the queue for `burn-control status` (and,
/// later, Burn's window) to read. Only what Control's window showed; no credentials.
public struct ControlStatus: Codable, Equatable, Sendable {
    public let state: String
    public let message: String?
    public let usageOnly: Bool
    public let authorization: String
    public let isSwitching: Bool
    /// Something stopping the service would cut short: a request, switch, sign-in, Claude
    /// preparation or host update. install-control.sh refuses to stop it while true.
    public let busy: Bool
    public let restartStatus: String?
    public let codexSessions: String?
    public let claudeHook: String
    public let claudeBlockedUntil: [String: Date]
    public let polledAt: Date?
    public let claudeAccounts: [ClaudeAccountUsage]
    public let codexAccounts: [CodexAccountUsage]
}

/// Where the service and its commands meet. Burn's own folder, never Control's.
public struct ControlFolder: Sendable {
    public let directory: URL
    /// The labels this build uses; see ControlNames.
    public let names: ControlNames
    public var queue: ControlQueue { ControlQueue(directory: directory) }
    public var status: URL { directory.appending(path: "status.json") }
    /// Which Claude accounts were already told about a refused login (SignInAlerts).
    var signInAlerts: URL { directory.appending(path: "sign-in-alerts.json") }

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, names: ControlNames = .public) {
        directory = home.appending(path: "Library/Application Support/Burn/control", directoryHint: .isDirectory)
        self.names = names
    }

    public init(directory: URL, names: ControlNames = .public) {
        self.directory = directory
        self.names = names
    }
}

@MainActor
public final class ControlDaemon {
    private let runner: ControlRunner
    private let folder: ControlFolder
    private let configurationStore: ConfigurationStore
    private var lastStatus: ControlStatus?
    private let signInAlerts: SignInAlerts

    /// False when Control's own setup failed, most often because the original Control app (or a
    /// second copy of this service) already holds the account lock.
    public var started: Bool { runner.status != .failed }
    public var failureMessage: String? { runner.message }

    /// `controlExtension` builds the ops from the service's paths (the entry point's
    /// ControlComposition picks it). The runner calls it inside its init, where the ops were
    /// always built, so construction order is unchanged.
    public convenience init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        folder: ControlFolder,
        automaticResets: Bool,
        hookCommandMarkers: [String] = ClaudeHookInstallation.defaultCommandMarkers,
        controlExtension: (AppPaths) -> any ControlExtension
    ) {
        let paths = AppPaths(home: home)
        self.init(
            paths: paths,
            folder: folder,
            runner: ControlRunner(
                paths: paths,
                automaticResets: automaticResets,
                controlExtension: controlExtension(paths),
                names: folder.names,
                hookCommandMarkers: hookCommandMarkers
            )
        )
    }

    /// Tests pass a runner built on a scratch home with a stub extension, and record notices
    /// through `notify` instead of posting them.
    init(
        paths: AppPaths,
        folder: ControlFolder,
        runner: ControlRunner,
        notify: @escaping @MainActor (SignInNotice) -> Void = { ControlNotification.post(title: $0.title, body: $0.body) }
    ) {
        configurationStore = ConfigurationStore(path: paths.configuration)
        self.folder = folder
        self.runner = runner
        signInAlerts = SignInAlerts(file: folder.signInAlerts, post: notify)
    }

    /// The request being handled, if any. One at a time, as Control's buttons were.
    private var current: ControlAction?

    /// Runs until the process is stopped.
    public func run() async {
        do {
            try folder.queue.prepare()
        } catch {
            log("control folder could not be created: \(error)")
        }
        for orphan in folder.queue.orphans() {
            try? folder.queue.answer(ControlResponse(id: orphan.id, ok: false, message: "The service stopped while this was running. Check `burn-control status` before retrying."))
        }
        folder.queue.removeLeftovers(now: Date())
        var lastRetry = Date()
        while !Task.isCancelled {
            // Requests are taken every second even while one runs (a sign-in can take 15
            // minutes), so a second command gets "busy" at once instead of timing out.
            for request in folder.queue.claim() {
                log("request \(request.action.rawValue)")
                if ControlQueue.isExpired(request, now: Date()) {
                    respond(ControlResponse(id: request.id, ok: false, message: "That request waited too long and was not run. Send it again."))
                } else if current != nil {
                    respond(busy(request))
                } else {
                    current = request.action
                    Task {
                        let response = await handle(request)
                        current = nil
                        respond(response)
                    }
                }
            }
            checkSignIns()
            writeStatus()
            // Control waited for a click here. Without a window, look again every minute, so
            // a `burn-control authorize` or a stopped terminal watcher is picked up on its own.
            if [.authorizationRequired, .pausedForLegacyWatcher].contains(runner.status), Date().timeIntervalSince(lastRetry) >= 60 {
                lastRetry = Date()
                runner.start()
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func respond(_ response: ControlResponse) {
        log("answer \(response.ok ? "done" : "failed"): \(response.message)")
        do {
            try folder.queue.answer(response)
        } catch {
            log("answer could not be written: \(error)")
        }
        writeStatus()
    }

    func handle(_ request: ControlRequest) async -> ControlResponse {
        func answer(_ ok: Bool, _ message: String) -> ControlResponse {
            ControlResponse(id: request.id, ok: ok, message: message)
        }
        switch request.action {
        case .usageOnly:
            guard let enabled = request.enabled else { return answer(false, "Say on or off.") }
            guard enabled != runner.usageOnly else { return answer(true, "Usage-only mode is already \(enabled ? "on" : "off").") }
            await runner.setUsageOnly(enabled)
            if runner.usageOnly == enabled { return answer(true, "Usage-only mode is \(enabled ? "on" : "off").") }
            return answer(false, runner.message ?? "Usage-only mode could not be changed.")
        case .refresh:
            guard await waitUntilIdle() else { return busy(request) }
            let ok = await runner.refreshOnce()
            return answer(ok, runner.message ?? (ok ? "Refreshed." : "Refresh failed."))
        case .recheckCodexSessions:
            guard runner.controlExtension.canRecheckCodexSessions else {
                return answer(false, "Codex session checks are not available here.")
            }
            guard !runner.usageOnly else { return answer(false, "Usage-only mode is on.") }
            runner.recheckCodexSessions()
            return answer(true, "Rechecking \(folder.names.codexSessions).")
        case .updateHost:
            // Without an extension that handles it, there is no host to update.
            guard let result = await runner.controlExtension.handle(.updateHost) else {
                return answer(false, folder.names.updateHostUnavailable)
            }
            return answer(result.ok, result.message)
        case .prepareClaude:
            // Control showed this button only while preparation was required.
            guard runner.claudePreparationState == .required else {
                return answer(false, "Claude accounts do not need preparing (\(runner.claudePreparationState)).")
            }
            runner.prepareClaudeAccounts()
            guard runner.claudePreparationState == .preparing else {
                return answer(false, "Claude preparation could not start. Check `burn-control status`.")
            }
            return answer(true, "Preparing Claude accounts. Check `burn-control status` in a minute.")
        case .switchClaude, .switchCodex, .reauthClaude, .reauthCodex, .addClaude, .addCodex, .resetCodex:
            // A Claude reauth reads the Keychain first, before the wait, so nothing suspends
            // between the idle check and confirmSwitch, where a poll could start. The check is
            // for the named account only: if a poll switches accounts during the wait, the
            // newly active one was never judged and reads as usable, so it is refused.
            let liveLoginUsable = request.action == .reauthClaude ? await claudeLiveLoginUsable(request) : true
            // Wait first, then check against the latest poll, as the card did when clicked.
            guard await waitUntilIdle() else { return busy(request) }
            do {
                try select(request, liveLoginUsable: liveLoginUsable)
            } catch let error as Selection {
                return answer(false, error.message)
            } catch {
                return answer(false, "The configuration could not be read.")
            }
            guard let task = runner.confirmSwitch() else {
                runner.pendingSwitch = nil
                // Nil after waitUntilIdle means the account service never set up (no coordinator).
                return answer(false, "Account changes are not available: the account service did not start. Check `burn-control status` and the log.")
            }
            let outcome = await task.value
            return answer(outcome.ok, outcome.message ?? (outcome.ok ? "Done." : "It did not finish. Check `burn-control status`."))
        }
    }

    /// The live login check for the account a Claude reauth names. An account that doesn't
    /// resolve reads as usable; `select` then answers why.
    private func claudeLiveLoginUsable(_ request: ControlRequest) async -> Bool {
        guard
            let configuration = try? configurationStore.load(),
            let profile = try? Self.claudeProfile(request.account, in: configuration.claudeProfiles)
        else { return true }
        return await runner.claudeLiveLoginUsable(accountUUID: profile.accountUUID)
    }

    private func busy(_ request: ControlRequest) -> ControlResponse {
        ControlResponse(id: request.id, ok: false, message: "Another refresh, account change or request is still running. Try again in a moment.")
    }

    /// Control's buttons were disabled while a refresh, switch or Claude preparation ran
    /// (`actionsDisabled`); a queued request waits for it instead, up to two minutes.
    private func waitUntilIdle() async -> Bool {
        let deadline = Date().addingTimeInterval(120)
        while runner.isRefreshing || runner.isSwitching || runner.claudePreparationState == .preparing {
            guard Date() < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return true
    }

    struct Selection: Error {
        let message: String
    }

    /// Turns a request into the same pending action Control's card buttons set, only when the
    /// card for that account (from the latest poll) showed that button.
    /// `liveLoginUsable` matters only for a reauth of the active Claude account.
    private func select(_ request: ControlRequest, liveLoginUsable: Bool) throws {
        let configuration = try configurationStore.load()
        let snapshot = runner.snapshot
        switch request.action {
        case .addClaude:
            runner.requestClaudeEnrolment(pasteCode: try pasteCodeFiles(request))
        case .addCodex:
            runner.requestCodexEnrolment()
        case .switchClaude, .reauthClaude:
            let profile = try Self.claudeProfile(request.account, in: configuration.claudeProfiles)
            guard let account = snapshot?.claudeAccounts.first(where: { $0.accountUUID.caseInsensitiveCompare(profile.accountUUID) == .orderedSame }) else {
                throw Selection(message: "\(profile.email) has not been polled yet. Try again in a minute.")
            }
            let asked: CardAction = request.action == .switchClaude ? .switchAccount : .reauthenticate
            let offered = ControlCardRules.claude(
                account,
                status: runner.claudeCredentialStatus(accountUUID: account.accountUUID),
                usageOnly: runner.usageOnly,
                liveLoginUsable: liveLoginUsable
            )
            guard offered == asked else {
                throw Selection(message: ControlCardRules.refusal(asked: asked, offered: offered, isActive: account.isActive, usageOnly: runner.usageOnly))
            }
            if asked == .switchAccount {
                runner.requestClaudeSwitch(accountUUID: account.accountUUID, email: account.email)
            } else {
                runner.requestClaudeReauthentication(accountUUID: account.accountUUID, email: account.email, pasteCode: try pasteCodeFiles(request))
            }
        case .switchCodex, .reauthCodex, .resetCodex:
            let profile = try Self.codexProfile(request.account, in: configuration.codexProfiles)
            guard let account = snapshot?.codexAccounts.first(where: { $0.accountID == profile.accountID }) else {
                throw Selection(message: "\(profile.email) has not been polled yet. Try again in a minute.")
            }
            if request.action == .resetCodex {
                guard ControlCardRules.codexResetOffered(account) else {
                    throw Selection(message: "Control offers a reset only for a signed-in account with a reset credit.")
                }
                runner.requestCodexReset(accountID: account.accountID, email: account.email)
                return
            }
            let asked: CardAction = request.action == .switchCodex ? .switchAccount : .reauthenticate
            let offered = ControlCardRules.codex(account, usageOnly: runner.usageOnly)
            guard offered == asked else {
                throw Selection(message: ControlCardRules.refusal(asked: asked, offered: offered, isActive: account.isActive, usageOnly: runner.usageOnly))
            }
            if asked == .switchAccount {
                runner.requestCodexSwitch(accountID: account.accountID, email: account.email)
            } else {
                runner.requestCodexReauthentication(accountID: account.accountID, email: account.email, isActive: account.isActive)
            }
        default:
            break
        }
    }

    /// The bridge files for a `--paste-code` request, nil without the flag. The command only
    /// ever sends UUID ids; any other id is refused rather than turned into a path.
    private func pasteCodeFiles(_ request: ControlRequest) throws -> ControlSignInFiles? {
        guard request.pasteCode == true else { return nil }
        guard let files = ControlSignInFiles(directory: folder.queue.signIn, id: request.id) else {
            throw Selection(message: "That request cannot use --paste-code.")
        }
        return files
    }

    static func claudeProfile(_ account: String?, in profiles: [ClaudeProfile]) throws -> ClaudeProfile {
        guard let account, !account.isEmpty else { throw Selection(message: "Name the Claude account by email or account UUID.") }
        let matches = profiles.filter {
            $0.email.caseInsensitiveCompare(account) == .orderedSame || $0.accountUUID.caseInsensitiveCompare(account) == .orderedSame
        }
        guard let first = matches.first else { throw Selection(message: "No enrolled Claude account matches \(account).") }
        guard matches.count == 1 else { throw Selection(message: "More than one Claude account matches \(account). Use its account UUID.") }
        return first
    }

    static func codexProfile(_ account: String?, in profiles: [CodexProfile]) throws -> CodexProfile {
        guard let account, !account.isEmpty else { throw Selection(message: "Name the Codex account by email or account ID.") }
        let byID = profiles.filter { $0.accountID == account }
        let matches = byID.isEmpty ? profiles.filter { $0.email.caseInsensitiveCompare(account) == .orderedSame } : byID
        guard let first = matches.first else { throw Selection(message: "No enrolled Codex account matches \(account).") }
        // Two workspaces can share one email; the account ID tells them apart.
        guard matches.count == 1 else { throw Selection(message: "More than one Codex account uses \(account). Use its account ID.") }
        return first
    }

    /// Tells the user about a newly refused Claude login, whatever usage-only is. Nothing to
    /// judge until the first poll lands, nor mid-refresh or mid-switch, when the credential
    /// statuses can be newer than the poll they would be read against.
    func checkSignIns() {
        guard !runner.isRefreshing, !runner.isSwitching, let snapshot = runner.snapshot else { return }
        signInAlerts.check(polledAt: snapshot.updatedAt, accounts: snapshot.claudeAccounts, status: runner.claudeCredentialStatus)
    }

    func currentStatus() -> ControlStatus {
        let ops = runner.controlExtension.status
        return ControlStatus(
            state: String(describing: runner.status),
            message: runner.message,
            usageOnly: runner.usageOnly,
            authorization: String(describing: runner.authorizationState),
            isSwitching: runner.isSwitching,
            busy: current != nil || runner.isSwitching || runner.claudePreparationState == .preparing || ops.isBusy,
            restartStatus: ops.restartStatus,
            codexSessions: ops.codexSessions,
            claudeHook: String(describing: runner.claudeHookStatus),
            claudeBlockedUntil: runner.claudeBlockedUntil,
            polledAt: runner.snapshot?.updatedAt,
            claudeAccounts: runner.snapshot?.claudeAccounts ?? [],
            codexAccounts: runner.snapshot?.codexAccounts ?? []
        )
    }

    private func writeStatus() {
        let status = currentStatus()
        guard status != lastStatus else { return }
        do {
            try ControlQueue.write(JSONEncoder.control.encode(status), to: folder.status)
            if status.state != lastStatus?.state || status.message != lastStatus?.message {
                log("status \(status.state)\(status.message.map { ": \($0)" } ?? "")")
            }
            lastStatus = status
        } catch {
            log("status could not be written: \(error)")
        }
    }
}

/// One line per event on stdout, which the LaunchAgent sends to a log file.
func log(_ line: String) {
    print("\(Date().ISO8601Format()) \(line)")
    fflush(stdout)
}

/// `burn-control authorize`: the Keychain "Always Allow" step Control ran from its window.
/// Run it in a terminal on the Mac itself (or over Screen Sharing); macOS shows one prompt
/// per Codex account. It must run as the same signed binary as the service.
public enum ControlAuthorization {
    public static func run(home: URL = FileManager.default.homeDirectoryForCurrentUser) async -> Int32 {
        let paths = AppPaths(home: home)
        let configuration: UsageWatchConfiguration
        do {
            configuration = try ConfigurationStore(path: paths.configuration).load()
        } catch {
            print("The configuration could not be read.")
            return 1
        }
        let authorizer = CredentialAuthorizationService(secrets: MacKeychainSecretStore())
        let keys = CredentialAuthorizationService.credentialKeys(configuration: configuration, keychainAccount: NSUserName())
        let required = await authorizer.authorizationRequired(for: keys)
        guard !required.isEmpty else {
            print("All \(keys.count) Codex credentials are readable without prompts.")
            return 0
        }
        print("Choose Always Allow for each of the \(required.count) prompts.")
        for key in required {
            do {
                try await authorizer.authorize(key)
            } catch {
                print("A prompt was refused or failed. Run this again to retry.")
                return 1
            }
        }
        let left = await authorizer.authorizationRequired(for: keys)
        print(left.isEmpty ? "Done. The service picks this up within a minute." : "\(left.count) still need Always Allow. Run this again.")
        return left.isEmpty ? 0 : 1
    }
}
