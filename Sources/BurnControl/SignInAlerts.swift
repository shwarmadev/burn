// Burn: tells the user when an enrolled Claude account's saved login is refused, once per
// refusal. Before this, a dead login showed only in `burn-control status` and the UI.
import Foundation
import UsageWatchCore
import UsageWatchModels

struct SignInNotice: Equatable, Sendable {
    let title: String
    let body: String
}

/// Posts one notice when a Claude account goes from usable to refused, and stays quiet until
/// a poll proves it usable again. "Refused" is exactly when the card (and so
/// `burn-control reauth claude`) offers Reauth, so the command in the notice is always accepted.
/// That includes the active account once its sign-in stopped working. What was notified is
/// saved in Burn's control folder, so a restart or deploy does not repeat it. Claude only: Codex
/// has no shared "refused" signal.
@MainActor
final class SignInAlerts {
    private let file: URL
    private let post: @MainActor (SignInNotice) -> Void
    /// Lowercased account UUIDs already notified. Nil until the first check loads the file.
    private var notified: Set<String>?
    /// What the file holds, as far as we know. A failed write leaves it behind `notified`, so
    /// the next check retries.
    private var saved: Set<String>?
    /// The set whose write last failed, so a broken folder logs once, not every second.
    private var failedToSave: Set<String>?
    /// The poll each notice in this process was judged on. Re-arming needs a fresh poll newer
    /// than it, so credential statuses reset mid-action never pair with an old fresh reading.
    private var notifiedAtPoll: [String: Date] = [:]

    init(file: URL, post: @escaping @MainActor (SignInNotice) -> Void) {
        self.file = file
        self.post = post
    }

    /// `accounts` is every enrolled Claude account from the poll taken at `polledAt`; `status`
    /// is the runner's credential status for an account UUID.
    func check(polledAt: Date, accounts: [ClaudeAccountUsage], status: (String) -> ClaudeCredentialMigrationStatus?) {
        if notified == nil {
            let loaded = load()
            notified = loaded
            saved = loaded
        }
        var next = (notified ?? []).intersection(accounts.map { $0.accountUUID.lowercased() })
        for account in accounts {
            let key = account.accountUUID.lowercased()
            let credential = status(account.accountUUID)
            // Reauth does not depend on usage-only, so neither does the notice.
            let refused = ControlCardRules.claude(account, status: credential, usageOnly: false) == .reauthenticate
            if refused {
                // Every refused poll moves the mark, so only a fresh poll after the latest refusal re-arms.
                notifiedAtPoll[key] = max(polledAt, notifiedAtPoll[key, default: .distantPast])
                guard !next.contains(key) else { continue }
                next.insert(key)
                post(SignInNotice(
                    title: "Claude sign-in needed",
                    body: "\(account.email) was signed out. Run: burn-control reauth claude \(account.email)"
                ))
            } else if account.freshness == .fresh, credential == nil || credential == .ready || credential == .migrated,
                      polledAt > notifiedAtPoll[key, default: .distantPast] {
                // Only a fresh poll proves the login works; stale or unavailable may be a network blip.
                next.remove(key)
                notifiedAtPoll[key] = nil
            }
        }
        notified = next
        if next != saved { save(next) }
    }

    private struct State: Codable {
        let notifiedClaudeAccounts: [String]
    }

    /// A missing or unreadable file reads as nothing notified: at worst one repeat notice.
    private func load() -> Set<String> {
        guard let data = try? Data(contentsOf: file), let state = try? JSONDecoder().decode(State.self, from: data) else { return [] }
        return Set(state.notifiedClaudeAccounts.map { $0.lowercased() })
    }

    /// A failed write is logged once per set and retried on the next check; the in-memory set
    /// still stops repeats in this process.
    private func save(_ notified: Set<String>) {
        do {
            try ControlQueue.write(JSONEncoder.control.encode(State(notifiedClaudeAccounts: notified.sorted())), to: file)
            saved = notified
            failedToSave = nil
        } catch {
            if failedToSave != notified { log("sign-in alert state could not be written: \(error)") }
            failedToSave = notified
        }
    }
}

/// Burn: a LaunchAgent has no app to own UserNotifications, so post through osascript instead.
/// The text goes in as arguments, never as script source. osascript has no "default sound"
/// name, so it uses Glass. Fire and forget: a failure is logged and never reaches the caller.
enum ControlNotification {
    static func post(title: String, body: String) {
        Task.detached {
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/osascript")
            process.arguments = [
                "-e", "on run argv",
                "-e", "display notification (item 2 of argv) with title (item 1 of argv) sound name \"Glass\"",
                "-e", "end run",
                title, body,
            ]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
                if process.terminationStatus != 0 {
                    log("notification failed: osascript exited \(process.terminationStatus)")
                }
            } catch {
                log("notification failed: \(error)")
            }
        }
    }
}
