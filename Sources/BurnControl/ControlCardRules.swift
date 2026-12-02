// Which button Control's account card showed, copied from the original Control app's
// AccountsControlView (claudeAction, codexAction,
// codexResetAction). A command only runs when the card would have offered the same button,
// so the runner never sees a request the app could not have sent.
import UsageWatchCore
import UsageWatchModels

enum CardAction: Equatable {
    case switchAccount
    case reauthenticate
}

enum ControlCardRules {
    /// `liveLoginUsable` is read only for the active account (see
    /// ClaudeSwitchService.liveLoginUsable). The active account offers Reauth only when its
    /// login stopped working: the server refused it, or Burn cannot read a usable live login.
    /// That is a new sign-in, not a switch, so usage-only mode does not hide it.
    static func claude(
        _ account: ClaudeAccountUsage,
        status: ClaudeCredentialMigrationStatus?,
        usageOnly: Bool,
        liveLoginUsable: Bool = true
    ) -> CardAction? {
        if account.isActive {
            return account.freshness == .rejected || !liveLoginUsable ? .reauthenticate : nil
        }
        // A superseded refresh token still loads fine, so only the poll can say it is dead.
        if account.freshness == .rejected, status == nil || status == .ready || status == .migrated {
            return .reauthenticate
        }
        switch status {
        case .ready, .migrated:
            return usageOnly ? nil : .switchAccount
        case .reauthenticationRequired, .invalidCredential:
            return .reauthenticate
        case .busy, .migrationRequired, nil:
            return nil
        }
    }

    static func codex(_ account: CodexAccountUsage, usageOnly: Bool) -> CardAction? {
        if account.freshness != .fresh { return .reauthenticate }
        guard !account.isActive, !usageOnly else { return nil }
        return .switchAccount
    }

    /// Reset is only offered when the account has an earned credit and a live credential.
    static func codexResetOffered(_ account: CodexAccountUsage) -> Bool {
        account.freshness == .fresh && (account.availableResetCredits ?? 0) > 0
    }

    /// Why the card would not have shown the asked-for button, in words for the command line.
    static func refusal(asked: CardAction, offered: CardAction?, isActive: Bool, usageOnly: Bool) -> String {
        switch (asked, offered) {
        case (.switchAccount, .reauthenticate): "That account needs a new sign-in first. Use reauth."
        case (.reauthenticate, .switchAccount): "That account's sign-in is fine. Use switch."
        case (.switchAccount, nil) where isActive: "That account is already active."
        case (.reauthenticate, nil) where isActive: "That account is active and its sign-in still works. Reauth is only for a sign-in that stopped working."
        case (.switchAccount, nil) where usageOnly: "Usage-only mode is on, so switching is off."
        default: "Control would not offer that for this account right now. Check `burn-control status`."
        }
    }
}
