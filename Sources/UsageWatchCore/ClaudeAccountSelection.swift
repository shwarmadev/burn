import Foundation
import UsageWatchModels

/// What made a swap necessary. The coordinator logs it and labels the swap with it, so a
/// hard block is never recorded as a percentage that did not cause anything.
public enum ClaudeSelectionCause: Equatable, Sendable {
    case thresholds
    case block(ClaudeLimitType, resetsAt: Date)
    /// The active account's sign-in was refused, so the machine cannot work until it moves.
    case loginRejected
}

/// Why the selector did or did not name a replacement account. Carrying the reason
/// instead of an Optional is what makes the decision log and the no-target alert honest.
public enum ClaudeSelectionOutcome: Equatable, Sendable {
    case switchTo(ClaudeSwitchRecommendation, cause: ClaudeSelectionCause)
    case paidFallback(ClaudeSwitchRecommendation, cause: ClaudeSelectionCause)
    /// The active account is under every threshold.
    case notTriggered
    /// The active account is over a threshold but its reading cannot be trusted.
    case activeNotFresh
    /// No enrolled account is marked active, so there is nothing to judge.
    case activeUnknown
    /// A swap is needed and every other account is exhausted.
    case noEligibleTarget
    /// The configured fallback credential cannot be used until it is repaired.
    case paidFallbackReauthenticationRequired
    /// The configured fallback has no reading at all, so its credential could not be verified.
    case paidFallbackUnavailable

    public var recommendation: ClaudeSwitchRecommendation? {
        switch self {
        case let .switchTo(value, _), let .paidFallback(value, _): value
        default: nil
        }
    }

    public var cause: ClaudeSelectionCause? {
        switch self {
        case let .switchTo(_, cause), let .paidFallback(_, cause): cause
        default: nil
        }
    }

    public var isPaidFallback: Bool {
        if case .paidFallback = self { true } else { false }
    }

    /// The codes worth telling the UI and the phone about. Nil when nothing is wrong.
    public var code: ClaudeSelectionOutcomeCode? {
        switch self {
        case .switchTo, .paidFallback, .notTriggered: nil
        case .activeNotFresh: .activeNotFresh
        case .activeUnknown: .activeUnknown
        case .noEligibleTarget: .noEligibleTarget
        case .paidFallbackReauthenticationRequired: .paidFallbackReauthenticationRequired
        case .paidFallbackUnavailable: .paidFallbackUnavailable
        }
    }
}

public enum ClaudeAccountSelector {
    public static func select(
        accounts: [ClaudeAccountUsage],
        thresholds: ClaudeThresholds,
        paidFallbackAccountUUID: String? = nil,
        blocks: [ClaudeAccountBlock] = [],
        activeSince: Date? = nil,
        now: Date = Date()
    ) -> ClaudeSelectionOutcome {
        guard let active = accounts.first(where: \.isActive) else {
            return .activeUnknown
        }
        let live = blocks.filter { $0.resetsAt > now }
        let isPaidFallback: (ClaudeAccountUsage) -> Bool = { account in
            paidFallbackAccountUUID.map {
                account.accountUUID.caseInsensitiveCompare($0) == .orderedSame
            } ?? false
        }

        let activeBlock = triggeringBlock(
            active: active,
            blocks: live,
            activeSince: activeSince,
            now: now
        )
        let subscriptions = accounts.filter { !isPaidFallback($0) }

        // Paid is reserve capacity. As soon as a normal subscription has room, leave the
        // fallback even if the fallback itself is currently below every threshold.
        if isPaidFallback(active) {
            let triggered = triggeredWindows(for: active, thresholds: thresholds)
            if let selected = selectEligibleTarget(
                from: subscriptions,
                triggered: triggered,
                cause: .thresholds,
                thresholds: thresholds,
                blocks: live,
                now: now
            ) {
                return .switchTo(
                    recommendation(selected, triggered: triggered),
                    cause: .thresholds
                )
            }
            // Its percentages are subscription limits that paid usage bypasses, so only a
            // real limit error on the paid account itself means it has stopped working.
            guard let activeBlock, let selected = selectHeadroomTarget(
                from: subscriptions,
                thresholds: thresholds,
                blocks: live,
                now: now
            ) else {
                return .notTriggered
            }
            return .switchTo(
                recommendation(selected, triggered: activeBlock.limitType.isFiveHour ? [.fiveHour] : [.weekly]),
                cause: .block(activeBlock.limitType, resetsAt: activeBlock.resetsAt)
            )
        }

        let triggered: [ClaudeUsageWindowKind]
        let cause: ClaudeSelectionCause
        if let activeBlock {
            // Ranking key only: the swap log carries the real window through `.limitBlock`.
            triggered = activeBlock.limitType.isFiveHour ? [.fiveHour] : [.weekly]
            cause = .block(activeBlock.limitType, resetsAt: activeBlock.resetsAt)
        } else if active.freshness == .rejected {
            // A dead sign-in stops every session like a block does, and waiting for a person
            // to sign in again can cost a whole night.
            triggered = []
            cause = .loginRejected
        } else {
            guard active.freshness == .fresh else {
                return .activeNotFresh
            }
            triggered = triggeredWindows(for: active, thresholds: thresholds)
            guard !triggered.isEmpty else {
                return .notTriggered
            }
            cause = .thresholds
        }

        if let selected = selectEligibleTarget(
            from: subscriptions,
            triggered: triggered,
            cause: cause,
            thresholds: thresholds,
            blocks: live,
            now: now
        ) {
            return .switchTo(recommendation(selected, triggered: triggered), cause: cause)
        }

        // A blocked account stalls every session, so a subscription near its weekly limit
        // still beats staying. The 10-11 laptop stall: every other account read 97% weekly
        // or more, one had 88% of its five-hour window left, and nothing moved.
        if isBlocked(active, cause: cause, triggered: triggered),
           let selected = selectHeadroomTarget(
               from: subscriptions,
               thresholds: thresholds,
               blocks: live,
               now: now
           ) {
            return .switchTo(recommendation(selected, triggered: triggered), cause: cause)
        }

        // Final fallback: never stay over a limit while the paid account can take over.
        guard let paidFallbackAccountUUID else { return .noEligibleTarget }
        guard let fallback = accounts.first(where: {
            $0.accountUUID.caseInsensitiveCompare(paidFallbackAccountUUID) == .orderedSame
        }) else {
            return .paidFallbackUnavailable
        }
        // Only reached when no subscription is eligible, so a stale paid reading never
        // outranks a subscription with room.
        switch fallback.freshness {
        case .fresh, .stale:
            // Live block notes and exhausted percentages describe subscription limits,
            // which paid usage is specifically configured to bypass. A stale reading still
            // has a live credential: rate limiting turns every account stale at once, and
            // refusing it then left the box with no account at all.
            return .paidFallback(recommendation(fallback, triggered: triggered), cause: cause)
        case .malformed, .rejected:
            return .paidFallbackReauthenticationRequired
        case .unavailable:
            return .paidFallbackUnavailable
        }
    }

    private static func recommendation(
        _ account: ClaudeAccountUsage,
        triggered: [ClaudeUsageWindowKind]
    ) -> ClaudeSwitchRecommendation {
        ClaudeSwitchRecommendation(
            accountUUID: account.accountUUID,
            email: account.email,
            triggeredWindows: triggered
        )
    }

    private static func selectEligibleTarget(
        from accounts: [ClaudeAccountUsage],
        triggered: [ClaudeUsageWindowKind],
        cause: ClaudeSelectionCause,
        thresholds: ClaudeThresholds,
        blocks: [ClaudeAccountBlock],
        now: Date
    ) -> ClaudeAccountUsage? {
        // A five-hour block is what usually stops a session right now, so the emptiest
        // five-hour window wins first. Every other trigger keeps the weekly ordering.
        rank(
            accounts.filter {
                isEligibleTarget($0, fiveHourLimit: thresholds.fiveHour, weeklyLimit: thresholds.weekly, blocks: blocks)
            },
            prefersLowFiveHour: triggered.contains(.fiveHour) || cause == .loginRejected,
            now: now
        )
    }

    /// The relaxed pass for a blocked account: weekly use only has to be under 100%, and
    /// the most five-hour headroom wins. The five-hour threshold still applies, so this
    /// never lands on an account that is about to block too.
    private static func selectHeadroomTarget(
        from accounts: [ClaudeAccountUsage],
        thresholds: ClaudeThresholds,
        blocks: [ClaudeAccountBlock],
        now: Date
    ) -> ClaudeAccountUsage? {
        rank(
            accounts.filter {
                isEligibleTarget($0, fiveHourLimit: thresholds.fiveHour, weeklyLimit: 100, blocks: blocks)
            },
            prefersLowFiveHour: true,
            now: now
        )
    }

    /// The active account cannot serve requests, or is about to stop: a limit error, a
    /// refused sign-in, a five-hour window at its threshold, or any window used up. A
    /// weekly reading of 97–99% is not blocked, so near-full accounts never swap with each other.
    private static func isBlocked(
        _ active: ClaudeAccountUsage,
        cause: ClaudeSelectionCause,
        triggered: [ClaudeUsageWindowKind]
    ) -> Bool {
        cause != .thresholds
            || triggered.contains(.fiveHour)
            || [active.fiveHour, active.weekly, active.fable].contains { ($0?.utilization ?? 0) >= 100 }
    }

    private static func rank(
        _ accounts: [ClaudeAccountUsage],
        prefersLowFiveHour: Bool,
        now: Date
    ) -> ClaudeAccountUsage? {
        accounts.enumerated().min { lhs, rhs in
            if prefersLowFiveHour {
                let lhsFiveHour = lhs.element.fiveHour?.utilization ?? .infinity
                let rhsFiveHour = rhs.element.fiveHour?.utilization ?? .infinity
                if lhsFiveHour != rhsFiveHour { return lhsFiveHour < rhsFiveHour }
            }
            let lhsReset = futureWeeklyReset(lhs.element, now: now)
            let rhsReset = futureWeeklyReset(rhs.element, now: now)
            if lhsReset != rhsReset { return lhsReset < rhsReset }
            let lhsWeekly = lhs.element.weekly?.utilization ?? -.infinity
            let rhsWeekly = rhs.element.weekly?.utilization ?? -.infinity
            if lhsWeekly != rhsWeekly { return lhsWeekly > rhsWeekly }
            return lhs.offset < rhs.offset
        }?.element
    }

    /// The live block that drove this decision, if any. A block only triggers when it was
    /// seen after the account took over, so a manual swap onto a blocked account is not
    /// undone seconds later. With no record of a takeover — a fresh install, or a note
    /// written while the app was down — it fires.
    ///
    /// The coordinator calls this too, so the decision log says `block_note` even when the
    /// block could not be acted on.
    public static func triggeringBlock(
        active: ClaudeAccountUsage,
        blocks: [ClaudeAccountBlock],
        activeSince: Date?,
        now: Date
    ) -> ClaudeAccountBlock? {
        blocks
            .filter { block in
                block.resetsAt > now
                    && block.accountUUID.caseInsensitiveCompare(active.accountUUID) == .orderedSame
                    && (activeSince.map { block.observedAt > $0 } ?? true)
            }
            .max { $0.observedAt < $1.observedAt }
    }

    private static func triggeredWindows(
        for account: ClaudeAccountUsage,
        thresholds: ClaudeThresholds
    ) -> [ClaudeUsageWindowKind] {
        var result: [ClaudeUsageWindowKind] = []
        if account.fiveHour?.utilization ?? -.infinity >= thresholds.fiveHour { result.append(.fiveHour) }
        if account.weekly?.utilization ?? -.infinity >= thresholds.weekly { result.append(.weekly) }
        if account.fable?.utilization ?? -.infinity >= thresholds.weekly { result.append(.fable) }
        return result
    }

    private static func isEligibleTarget(
        _ account: ClaudeAccountUsage,
        fiveHourLimit: Double,
        weeklyLimit: Double,
        blocks: [ClaudeAccountBlock]
    ) -> Bool {
        // Unlike the trigger rule, an unexpired block always rules an account out as an
        // automatic target — including one the owner just manually swapped onto.
        guard !blocks.contains(where: {
            $0.accountUUID.caseInsensitiveCompare(account.accountUUID) == .orderedSame
        }) else {
            return false
        }
        // A stale account keeps its last reading. Rate limiting turns every account stale at
        // once, and requiring fresh ones then left no target at all.
        guard !account.isActive, account.freshness == .fresh || account.freshness == .stale else {
            return false
        }

        var hasObservedWindow = false
        if let fiveHour = account.fiveHour {
            hasObservedWindow = true
            guard fiveHour.utilization < fiveHourLimit else { return false }
        }
        if let weekly = account.weekly {
            hasObservedWindow = true
            guard weekly.utilization < weeklyLimit else { return false }
        }
        if let fable = account.fable {
            hasObservedWindow = true
            guard fable.utilization < weeklyLimit else { return false }
        }
        return hasObservedWindow
    }

    private static func futureWeeklyReset(_ account: ClaudeAccountUsage, now: Date) -> Date {
        guard let reset = account.weekly?.resetsAt, reset > now else {
            return .distantFuture
        }
        return reset
    }
}

public struct ClaudeThresholds: Codable, Equatable, Sendable {
    public let fiveHour: Double
    public let weekly: Double

    public init(fiveHour: Double, weekly: Double) {
        self.fiveHour = fiveHour
        self.weekly = weekly
    }

    enum CodingKeys: String, CodingKey {
        case fiveHour = "five_hour"
        case weekly
    }
}
