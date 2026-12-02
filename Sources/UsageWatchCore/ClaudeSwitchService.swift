import BurnProfile
import Darwin
import Foundation
import os

public protocol ClaudeSharedCredentialStoring: Sendable {
    func read() async throws -> Data
    /// A read that only checks the live login (the poll's standby refresh guard). Its failure
    /// is the caller's alone and must not turn the store off for later reads and switches.
    func checkRead() async throws -> Data
    func write(_ data: Data) async throws
    /// Lets a store that turned itself off after a failure read again, once: before a reauth
    /// replaces the live login, and after the Claude CLI rewrote it.
    func retryReads() async
}

extension ClaudeSharedCredentialStoring {
    /// For stores whose `read()` never turns itself off.
    public func checkRead() async throws -> Data {
        try await read()
    }

    /// For stores that never turn themselves off.
    public func retryReads() async {}
}

public protocol ClaudeStateStoring: Sendable {
    func read() async throws -> Data
    func write(_ data: Data) async throws
}

public actor FileClaudeStateStore: ClaudeStateStoring {
    private let path: URL

    public init(path: URL) {
        self.path = path
    }

    public func read() throws -> Data {
        try Data(contentsOf: path)
    }

    public func write(_ data: Data) throws {
        try PrivateAtomicFile.write(data, to: path, protectParentDirectory: false)
    }
}

public enum ClaudeSwitchResult: Equatable, Sendable {
    case alreadyActive(accountUUID: String, email: String)
    case switched(accountUUID: String, email: String)
}

public enum ClaudeSwitchFailureStage: String, Equatable, Sendable {
    case sharedCredentialWrite
    case claudeStateWrite
    case sharedCredentialVerification
    case claudeStateVerification
    case journalCleanup
}

public enum ClaudeSwitchError: Error, Equatable, Sendable {
    case busy
    case targetNotEnrolled
    /// The target's sign-in is dead (refresh refused, or its token is rejected). Only a new
    /// sign-in recovers it.
    case targetUnavailable
    /// The target could not be checked right now (network, server error). Says nothing about
    /// its sign-in, so the next poll retries instead of asking for one.
    case targetCheckFailed
    case activeAccountNotEnrolled
    case invalidCredential
    case activationFailed(ClaudeSwitchFailureStage)
    case recoveryRequired
    /// `.claude.json` could not prove whose login the Keychain holds (unreadable, malformed,
    /// or changed between reads), so nothing was captured. The live files are mid-change, so
    /// the next check retries instead of latching the attempt.
    case liveIdentityUnverified
    /// A sign-in failed after another account's login landed, and the login from before it
    /// could not be put back (none was captured, or the new one could not be kept first).
    case previousLoginNotRestored

    /// Stable code for the command response and the swap log.
    public var code: String {
        switch self {
        case .busy: "switch_busy"
        case .targetNotEnrolled: "account_not_enrolled"
        case .targetUnavailable: "reauthentication_required"
        case .targetCheckFailed: "target_check_failed"
        case .activeAccountNotEnrolled: "active_account_not_enrolled"
        case .invalidCredential: "invalid_credential"
        case let .activationFailed(stage): "activation_failed_\(stage.rawValue)"
        case .recoveryRequired: "recovery_required"
        case .liveIdentityUnverified: "live_identity_unverified"
        case .previousLoginNotRestored: "previous_login_not_restored"
        }
    }
}

public actor ClaudeSwitchService {
    private let vault: any ClaudeCredentialVault
    private let sharedCredentials: any ClaudeSharedCredentialStoring
    private let state: any ClaudeStateStoring
    private let api: any ClaudeUsageAPI
    private let lockPath: URL
    private let journalPath: URL
    private let sessionSignal: any ClaudeSessionSignaling
    private let log: ClaudeSwitchLog
    private let host: String
    private var recoveryBlocked = false

    public init(
        vault: any ClaudeCredentialVault,
        sharedCredentials: any ClaudeSharedCredentialStoring,
        state: any ClaudeStateStoring,
        api: any ClaudeUsageAPI = ClaudeAPIClient(),
        lockPath: URL,
        journalPath: URL,
        sessionSignal: any ClaudeSessionSignaling,
        log: ClaudeSwitchLog,
        host: String = ClaudeSwitchService.localHostName()
    ) {
        self.vault = vault
        self.sharedCredentials = sharedCredentials
        self.state = state
        self.api = api
        self.lockPath = lockPath
        self.journalPath = journalPath
        self.sessionSignal = sessionSignal
        self.log = log
        self.host = host
    }

    private static let logger = Logger(subsystem: BuildProfile.loggerSubsystem, category: "claude-switch")

    /// `gethostname` is a local call. `ProcessInfo.hostName` resolves DNS and can stall
    /// the app's start when the network is away.
    public static func localHostName() -> String {
        var buffer = [UInt8](repeating: 0, count: Int(MAXHOSTNAMELEN))
        let status = buffer.withUnsafeMutableBufferPointer { raw in
            raw.withMemoryRebound(to: CChar.self) { gethostname($0.baseAddress, $0.count) }
        }
        guard status == 0 else { return "unknown" }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// Swaps the live Claude login, moves running sessions onto it, and logs the attempt.
    public func switchAccount(
        to requestedTarget: ClaudeProfile,
        enrolledProfiles: [ClaudeProfile],
        reason: ClaudeSwitchReason,
        now: Date = Date()
    ) async throws -> ClaudeSwitchResult {
        guard !recoveryBlocked else {
            throw ClaudeSwitchError.recoveryRequired
        }
        let lock: ApplicationLock
        do {
            lock = try ApplicationLock.acquire(at: lockPath)
        } catch ApplicationLockError.alreadyRunning {
            throw ClaudeSwitchError.busy
        } catch {
            throw ClaudeSwitchError.activationFailed(.claudeStateWrite)
        }
        // Held through the signal and the log line, so two swaps cannot interleave.
        defer { lock.release() }

        var fromAccountUUID: String?
        let result: ClaudeSwitchResult
        do {
            result = try await performSwitch(
                to: requestedTarget,
                enrolledProfiles: enrolledProfiles,
                now: now,
                fromAccountUUID: &fromAccountUUID
            )
        } catch {
            record(
                from: fromAccountUUID,
                to: requestedTarget,
                profiles: enrolledProfiles,
                reason: reason,
                outcome: (error as? ClaudeSwitchError)?.code ?? "unexpected_failure",
                sessionsNotified: nil,
                now: now
            )
            throw error
        }
        guard case .switched = result else { return result }
        record(
            from: fromAccountUUID,
            to: requestedTarget,
            profiles: enrolledProfiles,
            reason: reason,
            outcome: "switched",
            sessionsNotified: notifySessions(),
            now: now
        )
        return result
    }

    /// Records a sign-in that replaced the live login outside this service (the Claude CLI
    /// wrote the Keychain itself) and moves running sessions onto it.
    public func recordSignIn(
        to target: ClaudeProfile,
        from previousAccountUUID: String?,
        enrolledProfiles: [ClaudeProfile],
        now: Date = Date()
    ) {
        record(
            from: previousAccountUUID,
            to: target,
            profiles: enrolledProfiles,
            reason: .signIn,
            outcome: "signed_in",
            sessionsNotified: notifySessions(),
            now: now
        )
    }

    /// The login already changed. A failed signal is logged rather than undoing it.
    private func notifySessions() -> Bool {
        do {
            try sessionSignal.credentialsChanged()
            return true
        } catch {
            Self.logger.error("Running Claude sessions were not told about the new login: \(error)")
            return false
        }
    }

    private func record(
        from fromAccountUUID: String?,
        to target: ClaudeProfile,
        profiles: [ClaudeProfile],
        reason: ClaudeSwitchReason,
        outcome: String,
        sessionsNotified: Bool?,
        now: Date
    ) {
        let from = fromAccountUUID.flatMap { uuid in
            profiles.first { $0.accountUUID.caseInsensitiveCompare(uuid) == .orderedSame }
        }
        // Logging must never fail a swap; the log is a record, not part of the transaction.
        do {
            try log.append(ClaudeSwitchLogEntry(
                time: now,
                host: host,
                fromAccountUUID: fromAccountUUID,
                fromEmail: from?.email,
                toAccountUUID: target.accountUUID,
                toEmail: target.email,
                reason: reason,
                outcome: outcome,
                sessionsNotified: sessionsNotified
            ))
        } catch {
            Self.logger.error("Claude swap log write failed: \(error)")
        }
    }

    private func performSwitch(
        to requestedTarget: ClaudeProfile,
        enrolledProfiles: [ClaudeProfile],
        now: Date,
        fromAccountUUID: inout String?
    ) async throws -> ClaudeSwitchResult {
        try await recoverIfNeeded()
        guard let target = enrolledProfiles.first(where: {
            $0.accountUUID.caseInsensitiveCompare(requestedTarget.accountUUID) == .orderedSame
        }) else {
            throw ClaudeSwitchError.targetNotEnrolled
        }

        let originalState: Data
        let originalShared: Data
        do {
            originalState = try await state.read()
            let activeUUID = try ClaudeCredentialDocuments.activeAccountUUID(in: originalState)
            fromAccountUUID = activeUUID
            if activeUUID.caseInsensitiveCompare(target.accountUUID) == .orderedSame {
                return .alreadyActive(accountUUID: target.accountUUID, email: target.email)
            }
            guard enrolledProfiles.contains(where: {
                $0.accountUUID.caseInsensitiveCompare(activeUUID) == .orderedSame
            }) else {
                throw ClaudeSwitchError.activeAccountNotEnrolled
            }
            originalShared = try await sharedCredentials.read()
        } catch let error as ClaudeSwitchError {
            throw error
        } catch {
            throw ClaudeSwitchError.invalidCredential
        }

        guard let rawTarget = try await vault.load(accountUUID: target.accountUUID) else {
            throw ClaudeSwitchError.targetUnavailable
        }
        let targetData: Data
        let targetOAuth: ClaudeOAuthCredential
        do {
            var credential = try ClaudeCredentialDocuments.profileOAuth(in: rawTarget)
            var preparedTarget = rawTarget
            if credential.expiresSoon(at: now) {
                credential = try await api.refresh(credential, now: now)
                preparedTarget = try ClaudeCredentialDocuments.replacingProfileOAuth(
                    in: rawTarget,
                    with: credential
                )
                // By design: the refresh rotated the target's tokens, so this is its only valid
                // copy and must be kept even if the switch stops below.
                try await vault.save(preparedTarget, accountUUID: target.accountUUID)
            }
            do {
                _ = try await api.usage(accessToken: credential.accessToken)
            } catch ProviderAPIError.httpStatus(429) {
                // Rate limiting answers only once the token is accepted, so the sign-in is live.
                // Refusing here left the box stuck on a blocked account for hours.
            }
            targetData = preparedTarget
            targetOAuth = credential
        } catch let error as ClaudeCredentialVaultError {
            throw error == .invalidAccountUUID
                ? ClaudeSwitchError.targetNotEnrolled
                : ClaudeSwitchError.invalidCredential
        } catch ClaudeSwitchError.invalidCredential {
            // A vault copy with no usable token needs a new sign-in like a dead one.
            throw ClaudeSwitchError.targetUnavailable
        } catch ProviderAPIError.invalidGrant {
            throw ClaudeSwitchError.targetUnavailable
        } catch ProviderAPIError.httpStatus(401) {
            throw ClaudeSwitchError.targetUnavailable
        } catch {
            throw ClaudeSwitchError.targetCheckFailed
        }

        do {
            let outgoing = try ClaudeCredentialDocuments.profileFromActive(
                shared: originalShared,
                state: originalState,
                profiles: enrolledProfiles
            )
            // `originalState` was read before the Keychain; this read comes after it and after
            // every await, right before the outgoing save and the Keychain overwrite. A sign-in
            // that landed while the target was checked is refused, not saved or replaced.
            try await ClaudeCredentialDocuments.requireStillLive(outgoing.accountUUID, state: state)
            try await vault.save(outgoing.data, accountUUID: outgoing.accountUUID)
        } catch let error as ClaudeSwitchError {
            throw error
        } catch {
            throw ClaudeSwitchError.invalidCredential
        }

        let updatedShared: Data
        let updatedState: Data
        do {
            updatedShared = try ClaudeCredentialDocuments.replacingSharedOAuth(
                in: originalShared,
                with: targetData
            )
            updatedState = try ClaudeCredentialDocuments.replacingActiveAccount(
                in: originalState,
                with: targetData
            )
            guard try ClaudeCredentialDocuments.profileOAuth(in: targetData) == targetOAuth else {
                throw ClaudeSwitchError.invalidCredential
            }
            try writeJournal(shared: originalShared, state: originalState)
        } catch let error as ClaudeSwitchError {
            throw error
        } catch {
            throw ClaudeSwitchError.invalidCredential
        }

        try await activateOrRollBack(
            original: (originalShared, originalState),
            updated: (updatedShared, updatedState),
            targetOAuth: targetOAuth,
            targetAccountUUID: target.accountUUID
        )
        return .switched(accountUUID: target.accountUUID, email: target.email)
    }

    /// With the journal written: writes the updated login, reads it back, verifies it and
    /// clears the journal. On failure writes `original` back and rethrows; a rollback that fails
    /// too leaves the journal and blocks switching (`recoveryRequired`).
    private func activateOrRollBack(
        original: (shared: Data, state: Data),
        updated: (shared: Data, state: Data),
        targetOAuth: ClaudeOAuthCredential,
        targetAccountUUID: String
    ) async throws {
        do {
            try await activate(
                shared: updated.shared,
                state: updated.state,
                targetOAuth: targetOAuth,
                targetAccountUUID: targetAccountUUID
            )
            do {
                try removeJournal()
            } catch {
                throw ClaudeSwitchError.activationFailed(.journalCleanup)
            }
        } catch let activationError as ClaudeSwitchError {
            do {
                try await sharedCredentials.write(original.shared)
                try await state.write(original.state)
                try removeJournal()
            } catch {
                recoveryBlocked = true
                throw ClaudeSwitchError.recoveryRequired
            }
            throw activationError
        }
    }

    private func activate(
        shared updatedShared: Data,
        state updatedState: Data,
        targetOAuth: ClaudeOAuthCredential,
        targetAccountUUID: String
    ) async throws {
        do {
            try await sharedCredentials.write(updatedShared)
        } catch {
            throw ClaudeSwitchError.activationFailed(.sharedCredentialWrite)
        }
        do {
            try await state.write(updatedState)
        } catch {
            throw ClaudeSwitchError.activationFailed(.claudeStateWrite)
        }
        let verifiedShared: Data
        do {
            verifiedShared = try await sharedCredentials.read()
        } catch {
            throw ClaudeSwitchError.activationFailed(.sharedCredentialVerification)
        }
        guard
            (try? ClaudeCredentialDocuments.sharedAccessToken(in: verifiedShared)) == targetOAuth.accessToken
        else {
            throw ClaudeSwitchError.activationFailed(.sharedCredentialVerification)
        }
        let verifiedState: Data
        do {
            verifiedState = try await state.read()
        } catch {
            throw ClaudeSwitchError.activationFailed(.claudeStateVerification)
        }
        guard
            (try? ClaudeCredentialDocuments.activeAccountUUID(in: verifiedState))?
                .caseInsensitiveCompare(targetAccountUUID) == .orderedSame
        else {
            throw ClaudeSwitchError.activationFailed(.claudeStateVerification)
        }
    }

    private func recoverIfNeeded() async throws {
        guard FileManager.default.fileExists(atPath: journalPath.path) else {
            return
        }
        do {
            let journal = try JSONDecoder().decode(
                ClaudeSwitchJournal.self,
                from: Data(contentsOf: journalPath)
            )
            guard journal.schemaVersion == 1 else {
                throw ClaudeSwitchError.recoveryRequired
            }
            try await sharedCredentials.write(journal.sharedCredentials)
            try await state.write(journal.claudeState)
            try removeJournal()
        } catch {
            recoveryBlocked = true
            throw ClaudeSwitchError.recoveryRequired
        }
    }

    private func writeJournal(shared: Data, state: Data) throws {
        let journal = ClaudeSwitchJournal(
            schemaVersion: 1,
            sharedCredentials: shared,
            claudeState: state
        )
        try PrivateAtomicFile.write(try JSONEncoder().encode(journal), to: journalPath)
    }

    /// Saves the live login into the vault copy of the account `.claude.json` names. Returns
    /// false when neither read of `.claude.json` names an enrolled account. Throws
    /// `liveIdentityUnverified`, saving nothing, when the login's owner cannot be proven (see
    /// `ClaudeCredentialDocuments.liveCapture`), so the caller does not go on to replace a login
    /// it could not keep.
    public func captureActiveCredential(enrolledProfiles: [ClaudeProfile]) async throws -> Bool {
        let lock = try acquireLock()
        defer { lock.release() }
        return try await captureLive(enrolledProfiles: enrolledProfiles) != nil
    }

    /// A live login saved into its account's vault copy: the account and the vault document.
    typealias CapturedLogin = (accountUUID: String, data: Data)

    /// `captureActiveCredential` for a caller that holds the lock. Returns what it saved.
    private func captureLive(enrolledProfiles: [ClaudeProfile]) async throws -> CapturedLogin? {
        let outgoing: CapturedLogin
        do {
            outgoing = try await ClaudeCredentialDocuments.liveCapture(
                shared: sharedCredentials,
                state: state,
                profiles: enrolledProfiles
            )
        } catch ClaudeSwitchError.activeAccountNotEnrolled {
            return nil
        }
        try await vault.save(outgoing.data, accountUUID: outgoing.accountUUID)
        return outgoing
    }

    /// Whether Burn can read a usable live login for `accountUUID`: `.claude.json` names that
    /// account, and the Keychain reads, holds an access and a refresh token, and the access
    /// token has not expired. Burn never refreshes the live login, so an expired one is not
    /// usable to it. Whether the server still accepts the token is the poll's call (`.rejected`).
    /// When `.claude.json` names another account (a switch landed), or can't be read, this says
    /// usable, so a reauth is refused as on main rather than run over a login it never judged.
    /// A check read, so a failure here never turns the store off.
    public func liveLoginUsable(of accountUUID: String, now: Date) async -> Bool {
        guard (try? await ClaudeCredentialDocuments.requireStillLive(accountUUID, state: state)) != nil else {
            return true
        }
        guard
            let live = try? await sharedCredentials.checkRead(),
            let credential = try? ClaudeCredentialDocuments.sharedOAuth(in: live)
        else {
            return false
        }
        return !credential.expiresSoon(at: now, leeway: 0)
    }

    /// Reauth through a browser sign-in (`signIn`: the Claude CLI and its identity check), which
    /// replaces the live login with `target`'s. Saves what can be saved first, signs in, then
    /// saves the new live login into the vault under `target`, so the two agree, and logs it and
    /// tells running sessions.
    /// - When `target` is the live account (`previousAccountUUID`), its own login is the one
    ///   replaced, and one Burn cannot read, or with no tokens, holds nothing to keep.
    /// - Otherwise the outgoing account is captured as for any sign-in.
    ///
    /// Holds the switch lock from the capture to the log line, sign-in included, so a switch or
    /// follow-peer cannot put another login live in between, and runs an interrupted switch's
    /// recovery first, as a switch does, so an old journal cannot replay over the new login.
    /// A sign-in that fails after another account's login landed is undone (`undoFailedSignIn`).
    public func reauthenticate(
        _ target: ClaudeProfile,
        previousAccountUUID: String?,
        enrolledProfiles: [ClaudeProfile],
        now: Date = Date(),
        signIn: @Sendable () async throws -> Void
    ) async throws {
        guard !recoveryBlocked else {
            throw ClaudeSwitchError.recoveryRequired
        }
        let lock = try acquireLock()
        defer { lock.release() }
        try await recoverIfNeeded()
        let previous = if previousAccountUUID?.caseInsensitiveCompare(target.accountUUID) == .orderedSame {
            try await captureBeforeReauth(of: target.accountUUID, enrolledProfiles: enrolledProfiles)
        } else {
            try await captureLive(enrolledProfiles: enrolledProfiles)
        }
        do {
            try await signIn()
        } catch {
            throw await undoFailedSignIn(
                error,
                previous: previous,
                previousAccountUUID: previousAccountUUID,
                enrolledProfiles: enrolledProfiles,
                now: now
            )
        }
        do {
            try await saveSignIn(of: target.accountUUID, enrolledProfiles: enrolledProfiles)
        } catch {
            // The login stays live and valid. A later switch away reads it again first.
            Self.logger.error("The new Claude sign-in could not be saved: \(error)")
            throw ProviderAuthenticatorError.credentialUnavailable
        }
        recordSignIn(to: target, from: previousAccountUUID, enrolledProfiles: enrolledProfiles, now: now)
    }

    /// Before a sign-in replaces the live account's own login; the caller holds the lock.
    /// `.claude.json` must name `accountUUID` before and during the capture, or it throws
    /// `liveIdentityUnverified`: the account is no longer the live one. A store that turned itself off
    /// gets one more read, since an old timeout says nothing about the login now. Then the
    /// identity-checked capture, which keeps an expired access token (its refresh token may
    /// still work), except that a login Burn cannot read or with no tokens returns nil.
    func captureBeforeReauth(of accountUUID: String, enrolledProfiles: [ClaudeProfile]) async throws -> CapturedLogin? {
        try await ClaudeCredentialDocuments.requireStillLive(accountUUID, state: state)
        await sharedCredentials.retryReads()
        let live: (accountUUID: String, data: Data)
        do {
            live = try await ClaudeCredentialDocuments.liveCapture(
                shared: sharedCredentials,
                state: state,
                profiles: enrolledProfiles
            )
        } catch ClaudeSwitchError.liveIdentityUnverified {
            throw ClaudeSwitchError.liveIdentityUnverified
        } catch {
            // Carry on only if `.claude.json` still names the account, so the failure was its
            // own Keychain payload. If another account's login landed meanwhile (enrolled or
            // not, maybe its only one), this throws rather than sign in over it.
            try await ClaudeCredentialDocuments.requireStillLive(accountUUID, state: state)
            Self.logger.notice("The live Claude login could not be captured before reauth, so nothing was saved: \(error)")
            return nil
        }
        guard live.accountUUID.caseInsensitiveCompare(accountUUID) == .orderedSame else {
            throw ClaudeSwitchError.liveIdentityUnverified
        }
        try await vault.save(live.data, accountUUID: live.accountUUID)
        return live
    }

    /// After `signIn` threw; the caller holds the lock. Returns the error to throw.
    /// Claude replaces the stored login only after a good code, so a wrong code or a timeout
    /// usually leaves the live login as it was: then nothing is touched. If another account's
    /// login landed (a different account signed in, or the requested one on a standby reauth
    /// that then failed), `previous`, the login captured before the sign-in, is put back the
    /// way a switch puts a target live (`restore`). A login Burn cannot save first (an
    /// unenrolled account, or one whose owner it cannot prove) is never replaced: that, or no
    /// `previous` to put back, returns `previousLoginNotRestored`.
    private func undoFailedSignIn(
        _ error: Error,
        previous: CapturedLogin?,
        previousAccountUUID: String?,
        enrolledProfiles: [ClaudeProfile],
        now: Date
    ) async -> Error {
        let mismatch = error as? ProviderAuthenticatorError == .identityMismatch
        guard
            let liveState = try? await state.read(),
            let liveAccountUUID = try? ClaudeCredentialDocuments.activeAccountUUID(in: liveState)
        else {
            // Nothing proves what is live. A mismatch means the CLI saw another account.
            return mismatch ? ClaudeSwitchError.previousLoginNotRestored : error
        }
        let previousUUID = previous?.accountUUID ?? previousAccountUUID
        if let previousUUID, liveAccountUUID.caseInsensitiveCompare(previousUUID) == .orderedSame {
            // Still the previous account (maybe signed in afresh): nothing to put back. A switch
            // away captures a fresh login first, as for any login.
            return error
        }
        await sharedCredentials.retryReads()
        guard
            let previous,
            let restoredProfile = enrolledProfiles.first(where: {
                $0.accountUUID.caseInsensitiveCompare(previous.accountUUID) == .orderedSame
            })
        else {
            // Nothing to put back; the landed login is still saved if Burn can.
            _ = try? await captureLive(enrolledProfiles: enrolledProfiles)
            Self.logger.error("A failed Claude sign-in left another account live, and there was no previous login to put back")
            return ClaudeSwitchError.previousLoginNotRestored
        }
        let replaced: String?
        do {
            replaced = try await restore(previous, enrolledProfiles: enrolledProfiles)
        } catch {
            Self.logger.error("The previous Claude login could not be put back after a failed sign-in: \(error)")
            return error as? ClaudeSwitchError == .recoveryRequired ? error : ClaudeSwitchError.previousLoginNotRestored
        }
        if let replaced {
            record(
                from: replaced,
                to: restoredProfile,
                profiles: enrolledProfiles,
                reason: .signIn,
                outcome: "previous_restored",
                sessionsNotified: notifySessions(),
                now: now
            )
        }
        return error
    }

    /// Puts a captured login live again over whatever is live now, as a switch puts its target
    /// live: the login it overwrites, from the same reads, is saved into its account's vault
    /// copy first and must still be live and unchanged after that save, so no newer login is
    /// ever overwritten unsaved; then journaled, written and verified, with a rollback. Only
    /// `claudeAiOauth` and `oauthAccount` change. Returns the account it replaced, or nil when
    /// `login`'s account is live again already (nothing written).
    private func restore(_ login: CapturedLogin, enrolledProfiles: [ClaudeProfile]) async throws -> String? {
        let currentShared: Data
        let currentState: Data
        let outgoing: CapturedLogin
        let updatedShared: Data
        let updatedState: Data
        let oauth: ClaudeOAuthCredential
        do {
            currentState = try await state.read()
            currentShared = try await sharedCredentials.read()
            outgoing = try ClaudeCredentialDocuments.profileFromActive(
                shared: currentShared,
                state: currentState,
                profiles: enrolledProfiles
            )
            if outgoing.accountUUID.caseInsensitiveCompare(login.accountUUID) == .orderedSame { return nil }
            try await ClaudeCredentialDocuments.requireStillLive(outgoing.accountUUID, state: state)
            try await vault.save(outgoing.data, accountUUID: outgoing.accountUUID)
            // Claude Code may have written a newer login since the read: that one is not saved.
            guard try await sharedCredentials.read() == currentShared else {
                throw ClaudeSwitchError.liveIdentityUnverified
            }
            updatedShared = try ClaudeCredentialDocuments.replacingSharedOAuth(in: currentShared, with: login.data)
            updatedState = try ClaudeCredentialDocuments.replacingActiveAccount(in: currentState, with: login.data)
            oauth = try ClaudeCredentialDocuments.profileOAuth(in: login.data)
            try writeJournal(shared: currentShared, state: currentState)
        } catch let error as ClaudeSwitchError {
            throw error
        } catch {
            throw ClaudeSwitchError.invalidCredential
        }
        try await activateOrRollBack(
            original: (currentShared, currentState),
            updated: (updatedShared, updatedState),
            targetOAuth: oauth,
            targetAccountUUID: login.accountUUID
        )
        return outgoing.accountUUID
    }

    /// After a sign-in to `accountUUID`; the caller holds the lock. The CLI just rewrote the
    /// login, so a store that turned itself off reads again. Saves the new live login into the
    /// vault, so the vault copy and the live login agree, and saves nothing and throws unless
    /// the identity-checked capture names `accountUUID`.
    func saveSignIn(of accountUUID: String, enrolledProfiles: [ClaudeProfile]) async throws {
        await sharedCredentials.retryReads()
        let live = try await ClaudeCredentialDocuments.liveCapture(
            shared: sharedCredentials,
            state: state,
            profiles: enrolledProfiles
        )
        guard live.accountUUID.caseInsensitiveCompare(accountUUID) == .orderedSame else {
            throw ClaudeSwitchError.liveIdentityUnverified
        }
        try await vault.save(live.data, accountUUID: live.accountUUID)
    }

    private func acquireLock() throws -> ApplicationLock {
        do {
            return try ApplicationLock.acquire(at: lockPath)
        } catch ApplicationLockError.alreadyRunning {
            throw ClaudeSwitchError.busy
        }
    }

    private func removeJournal() throws {
        guard FileManager.default.fileExists(atPath: journalPath.path) else { return }
        try FileManager.default.removeItem(at: journalPath)
    }
}

private struct ClaudeSwitchJournal: Codable {
    let schemaVersion: Int
    let sharedCredentials: Data
    let claudeState: Data

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case sharedCredentials = "shared_credentials"
        case claudeState = "claude_state"
    }
}

enum ClaudeCredentialDocuments {
    static func profileOAuth(in data: Data) throws -> ClaudeOAuthCredential {
        let document = try object(data)
        return try oauth(in: document, key: "claude_ai_oauth")
    }

    static func replacingProfileOAuth(
        in data: Data,
        with credential: ClaudeOAuthCredential
    ) throws -> Data {
        var document = try object(data)
        guard var oauth = document["claude_ai_oauth"] as? [String: Any] else {
            throw ClaudeSwitchError.invalidCredential
        }
        update(&oauth, with: credential)
        document["claude_ai_oauth"] = oauth
        return try jsonData(document)
    }

    static func activeAccountUUID(in state: Data) throws -> String {
        let document = try object(state)
        guard
            let account = document["oauthAccount"] as? [String: Any],
            let accountUUID = account["accountUuid"] as? String,
            !accountUUID.isEmpty
        else {
            throw ClaudeSwitchError.invalidCredential
        }
        return accountUUID
    }

    static func sharedOAuth(in data: Data) throws -> ClaudeOAuthCredential {
        try oauth(in: object(data), key: "claudeAiOauth")
    }

    static func sharedAccessToken(in data: Data) throws -> String {
        try oauth(in: object(data), key: "claudeAiOauth").accessToken
    }

    static func profileFromActive(
        shared: Data,
        state: Data,
        profiles: [ClaudeProfile]
    ) throws -> (accountUUID: String, data: Data) {
        let sharedDocument = try object(shared)
        let stateDocument = try object(state)
        guard
            let oauth = sharedDocument["claudeAiOauth"] as? [String: Any],
            let account = stateDocument["oauthAccount"] as? [String: Any],
            let accountUUID = account["accountUuid"] as? String,
            let profile = profiles.first(where: {
                $0.accountUUID.caseInsensitiveCompare(accountUUID) == .orderedSame
            })
        else {
            throw ClaudeSwitchError.activeAccountNotEnrolled
        }
        _ = try self.oauth(in: sharedDocument, key: "claudeAiOauth")
        let document: [String: Any] = [
            "schema_version": 1,
            "account_uuid": profile.accountUUID,
            "email": profile.email,
            "claude_ai_oauth": oauth,
            "oauth_account": account,
        ]
        return (profile.accountUUID, try jsonData(document))
    }

    /// The live login for a capture into a vault copy, read under the switch lock the caller
    /// holds: `.claude.json`, then the Keychain, then `.claude.json` again. A sign-in that lands
    /// between the reads would otherwise put its tokens under the old account's name. Throws
    /// `activeAccountNotEnrolled` only when both reads parse and neither names an enrolled
    /// account. Otherwise both must name the same one, or it throws `liveIdentityUnverified`.
    static func liveCapture(
        shared: any ClaudeSharedCredentialStoring,
        state: any ClaudeStateStoring,
        profiles: [ClaudeProfile]
    ) async throws -> (accountUUID: String, data: Data) {
        let before = try await verifiedRead(state)
        let live = try await shared.read()
        let after = try await verifiedRead(state)
        // As on main, a Keychain payload that is not JSON refuses before `.claude.json` is parsed.
        _ = try object(live)
        let first = try enrolledAccountUUID(in: before, profiles: profiles)
        let second = try enrolledAccountUUID(in: after, profiles: profiles)
        guard first != nil || second != nil else {
            throw ClaudeSwitchError.activeAccountNotEnrolled
        }
        guard let first, let second, first.caseInsensitiveCompare(second) == .orderedSame else {
            throw ClaudeSwitchError.liveIdentityUnverified
        }
        return try profileFromActive(shared: live, state: after, profiles: profiles)
    }

    /// The switch's ownership check: `.claude.json`, read again after the Keychain, must still
    /// name `accountUUID`, or it throws `liveIdentityUnverified` and nothing is saved.
    static func requireStillLive(_ accountUUID: String, state: any ClaudeStateStoring) async throws {
        guard
            let named = try liveAccountUUID(in: try await verifiedRead(state)),
            named.caseInsensitiveCompare(accountUUID) == .orderedSame
        else {
            throw ClaudeSwitchError.liveIdentityUnverified
        }
    }

    /// An unreadable `.claude.json` (missing included, as on main) proves nothing either way.
    private static func verifiedRead(_ state: any ClaudeStateStoring) async throws -> Data {
        do {
            return try await state.read()
        } catch {
            throw ClaudeSwitchError.liveIdentityUnverified
        }
    }

    /// The account a `.claude.json` names, or nil when it names none. A file that does not
    /// parse throws `liveIdentityUnverified`: a broken read is not "nothing to capture". As on
    /// main, an `oauthAccount` that is absent or has no `accountUuid` names no one (a tracked gap).
    private static func liveAccountUUID(in state: Data) throws -> String? {
        guard let document = try? object(state) else {
            throw ClaudeSwitchError.liveIdentityUnverified
        }
        guard
            let account = document["oauthAccount"] as? [String: Any],
            let uuid = account["accountUuid"] as? String
        else {
            return nil
        }
        return uuid
    }

    private static func enrolledAccountUUID(in state: Data, profiles: [ClaudeProfile]) throws -> String? {
        guard let uuid = try liveAccountUUID(in: state) else { return nil }
        return profiles.first { $0.accountUUID.caseInsensitiveCompare(uuid) == .orderedSame }?.accountUUID
    }

    static func replacingSharedOAuth(in shared: Data, with profile: Data) throws -> Data {
        var sharedDocument = try object(shared)
        let profileDocument = try object(profile)
        guard let oauth = profileDocument["claude_ai_oauth"] as? [String: Any] else {
            throw ClaudeSwitchError.invalidCredential
        }
        sharedDocument["claudeAiOauth"] = oauth
        return try jsonData(sharedDocument)
    }

    static func replacingActiveAccount(in state: Data, with profile: Data) throws -> Data {
        var stateDocument = try object(state)
        let profileDocument = try object(profile)
        guard let account = profileDocument["oauth_account"] as? [String: Any] else {
            throw ClaudeSwitchError.invalidCredential
        }
        stateDocument["oauthAccount"] = account
        return try jsonData(stateDocument)
    }

    private static func oauth(
        in document: [String: Any],
        key: String
    ) throws -> ClaudeOAuthCredential {
        guard
            let value = document[key] as? [String: Any],
            let accessToken = value["accessToken"] as? String,
            !accessToken.isEmpty,
            let refreshToken = value["refreshToken"] as? String,
            !refreshToken.isEmpty
        else {
            throw ClaudeSwitchError.invalidCredential
        }
        return ClaudeOAuthCredential(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAtMilliseconds: (value["expiresAt"] as? NSNumber)?.int64Value
        )
    }

    private static func update(
        _ oauth: inout [String: Any],
        with credential: ClaudeOAuthCredential
    ) {
        oauth["accessToken"] = credential.accessToken
        oauth["refreshToken"] = credential.refreshToken
        if let expiration = credential.expiresAtMilliseconds {
            oauth["expiresAt"] = expiration
        }
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClaudeSwitchError.invalidCredential
        }
        return document
    }

    private static func jsonData(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}

enum PrivateAtomicFile {
    static func write(
        _ data: Data,
        to path: URL,
        protectParentDirectory: Bool = true
    ) throws {
        let directory = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: protectParentDirectory ? [.posixPermissions: 0o700] : nil
        )
        if protectParentDirectory {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directory.path
            )
        }
        let temporary = directory.appending(path: ".\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: temporary.path
        )
        guard rename(temporary.path, path.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
