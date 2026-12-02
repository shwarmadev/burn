// `burn-control status` as plain text: the same facts Control's window showed per account.
import Foundation
import UsageWatchModels

public enum StatusText {
    public static func render(_ status: ControlStatus, now: Date, names: ControlNames = .public) -> String {
        var lines = ["State: \(status.state)\(status.usageOnly ? " (usage-only)" : "")"]
        if let message = status.message { lines.append("Message: \(message)") }
        if status.authorization != "ready" { lines.append("Keychain: \(status.authorization)") }
        if let polledAt = status.polledAt { lines.append("Polled: \(age(polledAt, now: now)) ago") }
        if let restart = status.restartStatus { lines.append("\(names.restartStatusLabel): \(restart)") }
        if let sessions = status.codexSessions { lines.append("Codex sessions: \(sessions)") }
        lines.append("")
        lines.append("Claude")
        for account in status.claudeAccounts {
            var parts = [percent(account.fiveHour, "5h"), percent(account.weekly, "week")]
            if let fable = account.fable { parts.append(percent(fable, "fable")) }
            if account.freshness != .fresh { parts.append(account.freshness.rawValue) }
            if let blocked = status.claudeBlockedUntil[account.accountUUID.lowercased()], blocked > now {
                parts.append("blocked \(age(now, now: blocked)) more")
            }
            lines.append("\(account.isActive ? "*" : " ") \(account.email)  \(parts.joined(separator: "  "))")
        }
        lines.append("")
        lines.append("Codex")
        for account in status.codexAccounts {
            var parts = [percent(account.shortWindow, "5h"), percent(account.weekly, "week")]
            if let credits = account.availableResetCredits, credits > 0 { parts.append("\(credits) reset\(credits == 1 ? "" : "s")") }
            if account.freshness != .fresh { parts.append(account.freshness.rawValue) }
            if let issue = account.issue { parts.append(issue.rawValue) }
            lines.append("\(account.isActive ? "*" : " ") \(account.email) [\(account.accountID)]  \(parts.joined(separator: "  "))")
        }
        return lines.joined(separator: "\n")
    }

    static func percent(_ window: UsageWindow?, _ label: String) -> String {
        guard let window else { return "\(label) ?" }
        return "\(label) \(Int(window.utilization.rounded()))%"
    }

    /// "3m", "2h 5m", "1d 4h".
    static func age(_ date: Date, now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(date) / 60))
        if minutes < 60 { return "\(minutes)m" }
        if minutes < 24 * 60 { return "\(minutes / 60)h \(minutes % 60)m" }
        return "\(minutes / (24 * 60))d \(minutes / 60 % 24)h"
    }
}
