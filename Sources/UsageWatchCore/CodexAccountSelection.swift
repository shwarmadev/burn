import Foundation
import UsageWatchModels

public enum CodexAccountSelector {
    public static func recommendedAccount(
        from accounts: [CodexAccountUsage],
        thresholds: UsageThresholds,
        requiredWindows: Set<CodexWindowKind> = Set(CodexWindowKind.allCases)
    ) -> CodexAccountUsage? {
        accounts.filter { account in
            isEligible(
                account,
                thresholds: thresholds,
                requiredWindows: requiredWindows
            )
        }.min { pressure($0) < pressure($1) }
    }

    private static func isEligible(
        _ account: CodexAccountUsage,
        thresholds: UsageThresholds,
        requiredWindows: Set<CodexWindowKind>
    ) -> Bool {
        guard !account.isActive, account.freshness == .fresh else {
            return false
        }
        // The triggered windows must be readable. Every window the account reports must
        // also be under its threshold, or a 5-hour swap could land on an account already
        // at its weekly limit and swap again on the next poll.
        return CodexWindowKind.allCases.allSatisfy { kind in
            guard let window = account.window(kind) else {
                return !requiredWindows.contains(kind)
            }
            return window.utilization < threshold(kind, thresholds)
        }
    }

    /// Windows on `account` at or over their threshold.
    public static func limitedWindows(
        _ account: CodexAccountUsage,
        thresholds: UsageThresholds
    ) -> Set<CodexWindowKind> {
        Set(CodexWindowKind.allCases.filter { kind in
            guard let window = account.window(kind) else { return false }
            return window.utilization >= threshold(kind, thresholds)
        })
    }

    /// The soonest time any fresh account is back under every threshold. Nil when no
    /// limited account reports a reset time for all of its limited windows.
    public static func nextHeadroom(
        from accounts: [CodexAccountUsage],
        thresholds: UsageThresholds
    ) -> Date? {
        accounts.filter { $0.freshness == .fresh }.compactMap { account -> Date? in
            let resets = limitedWindows(account, thresholds: thresholds).map { account.window($0)?.resetsAt }
            guard !resets.isEmpty, !resets.contains(nil) else { return nil }
            return resets.compactMap(\.self).max()
        }.min()
    }

    private static func threshold(_ kind: CodexWindowKind, _ thresholds: UsageThresholds) -> Double {
        switch kind {
        case .shortWindow: thresholds.shortWindow
        case .weekly: thresholds.weekly
        }
    }

    private static func pressure(_ account: CodexAccountUsage) -> Double {
        [account.shortWindow, account.weekly]
            .compactMap { $0?.utilization }
            .max() ?? .infinity
    }
}

private extension CodexAccountUsage {
    func window(_ kind: CodexWindowKind) -> UsageWindow? {
        switch kind {
        case .shortWindow: shortWindow
        case .weekly: weekly
        }
    }
}
