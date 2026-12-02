import Foundation
import Testing
import UsageWatchModels
@testable import UsageWatchCore

@Suite("Claude account selector")
struct ClaudeAccountSelectorTests {
    private let thresholds = ClaudeThresholds(fiveHour: 97, weekly: 97)

    @Test("uses a fresh paid fallback when every subscription is full")
    func usesPaidFallbackWhenSubscriptionsAreFull() {
        let active = account(uuid: "active", active: true, fiveHour: 99, weekly: 20)
        let subscription = account(uuid: "subscription", fiveHour: 10, weekly: 100)
        let fallback = account(uuid: "fallback", fiveHour: 100, weekly: 100)

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, subscription, fallback],
            thresholds: thresholds,
            paidFallbackAccountUUID: "fallback"
        )

        #expect(outcome.recommendation?.accountUUID == "fallback")
        #expect(outcome.isPaidFallback)
    }

    @Test("leaves the paid fallback as soon as a subscription has room")
    func leavesPaidFallbackForEligibleSubscription() {
        let fallback = account(uuid: "fallback", active: true, fiveHour: 20, weekly: 20)
        let subscription = account(uuid: "subscription", fiveHour: 10, weekly: 10)

        let outcome = ClaudeAccountSelector.select(
            accounts: [fallback, subscription],
            thresholds: thresholds,
            paidFallbackAccountUUID: "fallback"
        )

        #expect(outcome.recommendation?.accountUUID == "subscription")
        #expect(!outcome.isPaidFallback)
    }

    @Test("keeps no-eligible behavior when no paid fallback is configured")
    func keepsNoEligibleBehaviorWithoutFallback() {
        let active = account(uuid: "active", active: true, fiveHour: 99, weekly: 20)
        let exhausted = account(uuid: "exhausted", fiveHour: 10, weekly: 100)

        #expect(ClaudeAccountSelector.select(
            accounts: [active, exhausted],
            thresholds: thresholds
        ) == .noEligibleTarget)
    }

    @Test("uses a stale paid fallback when every subscription is blocked")
    func usesStalePaidFallbackWhenSubscriptionsAreBlocked() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, freshness: .stale, fiveHour: 100, weekly: 20)
        let blocked = account(uuid: "blocked", freshness: .stale, fiveHour: 100, weekly: 20)
        let fallback = account(uuid: "fallback", freshness: .stale, fiveHour: 99, weekly: 40)

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, blocked, fallback],
            thresholds: thresholds,
            paidFallbackAccountUUID: "fallback",
            blocks: [block(uuid: "active", now: now), block(uuid: "blocked", now: now)],
            now: now
        )

        #expect(outcome.recommendation?.accountUUID == "fallback")
        #expect(outcome.isPaidFallback)
    }

    @Test("prefers an eligible subscription over a stale paid fallback")
    func prefersEligibleSubscriptionOverStalePaidFallback() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, freshness: .stale, fiveHour: 100, weekly: 20)
        // Listed first and emptier, so only the subscription-first rule can explain the pick.
        let fallback = account(uuid: "fallback", freshness: .stale, fiveHour: 0, weekly: 0)
        let subscription = account(uuid: "subscription", freshness: .stale, fiveHour: 50, weekly: 50)

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, fallback, subscription],
            thresholds: thresholds,
            paidFallbackAccountUUID: "fallback",
            blocks: [block(uuid: "active", now: now)],
            now: now
        )

        #expect(outcome.recommendation?.accountUUID == "subscription")
        #expect(!outcome.isPaidFallback)
    }

    @Test("uses a fresh paid fallback that is over its own limits, as before")
    func usesFreshPaidFallbackOverItsLimits() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 99, weekly: 20)
        let full = account(uuid: "full", fiveHour: 98, weekly: 20)
        let fallback = account(uuid: "fallback", fiveHour: 100, weekly: 100)

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, full, fallback],
            thresholds: thresholds,
            paidFallbackAccountUUID: "fallback",
            blocks: [block(uuid: "fallback", now: now)],
            now: now
        )

        #expect(outcome.recommendation?.accountUUID == "fallback")
        #expect(outcome.isPaidFallback)
    }

    @Test("does not use a paid fallback that has no reading at all")
    func refusesUnreadablePaidFallback() {
        let active = account(uuid: "active", active: true, fiveHour: 99, weekly: 20)
        let fallback = account(uuid: "fallback", freshness: .unavailable, fiveHour: nil, weekly: nil)

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, fallback],
            thresholds: thresholds,
            paidFallbackAccountUUID: "fallback"
        )

        #expect(outcome == .paidFallbackUnavailable)
        #expect(outcome.recommendation == nil)
    }

    @Test("does not use a paid fallback whose credential needs reauthentication")
    func rejectsUnavailablePaidFallback() {
        let active = account(uuid: "active", active: true, fiveHour: 99, weekly: 20)
        let fallback = account(
            uuid: "fallback",
            freshness: .rejected,
            fiveHour: 100,
            weekly: 100
        )

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, fallback],
            thresholds: thresholds,
            paidFallbackAccountUUID: "fallback"
        )

        #expect(outcome == .paidFallbackReauthenticationRequired)
        #expect(outcome.recommendation == nil)
    }

    @Test("does not recommend from stale or below-threshold active usage")
    func requiresFreshThresholdTrigger() {
        let healthy = account(uuid: "active", active: true, fiveHour: 20, weekly: 30)
        let stale = account(uuid: "active", active: true, freshness: .stale, fiveHour: 99, weekly: 30)
        let target = account(uuid: "target", fiveHour: 10, weekly: 20)

        #expect(ClaudeAccountSelector.select(accounts: [healthy, target], thresholds: thresholds).recommendation == nil)
        #expect(ClaudeAccountSelector.select(accounts: [stale, target], thresholds: thresholds).recommendation == nil)
    }

    @Test("rejects a target when any available window is exhausted")
    func requiresEveryAvailableTargetWindow() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let pilot = account(uuid: "pilot", active: true, fiveHour: 53, weekly: 52, fable: 98)
        let alfa = account(
            uuid: "alfa",
            fiveHour: 100,
            weekly: 26,
            fable: 47,
            weeklyReset: now.addingTimeInterval(100)
        )
        let alex = account(
            uuid: "alex",
            fiveHour: 0,
            weekly: 3,
            fable: 6,
            weeklyReset: now.addingTimeInterval(500)
        )

        let result = ClaudeAccountSelector.select(
            accounts: [pilot, alfa, alex],
            thresholds: thresholds,
            now: now
        ).recommendation

        #expect(result?.accountUUID == "alex")
        #expect(result?.triggeredWindows == [.fable])
    }

    @Test("allows missing optional windows but requires at least one observed window")
    func handlesMissingWindows() {
        let active = account(uuid: "active", active: true, fiveHour: 99, weekly: 20)
        let unavailable = account(uuid: "unavailable", fiveHour: nil, weekly: nil)
        let observed = account(uuid: "observed", fiveHour: 10, weekly: nil)

        let result = ClaudeAccountSelector.select(
            accounts: [active, unavailable, observed],
            thresholds: thresholds
        ).recommendation

        #expect(result?.accountUUID == "observed")
    }

    @Test("treats the threshold boundary as exhausted")
    func rejectsThresholdBoundary() {
        // A weekly trigger: the active account still works, so the weekly rule is not relaxed.
        let active = account(uuid: "active", active: true, fiveHour: 20, weekly: 99)
        let atFiveHourLimit = account(uuid: "five-hour", fiveHour: 97, weekly: 10)
        let atWeeklyLimit = account(uuid: "weekly", fiveHour: 10, weekly: 97)
        let atFableLimit = account(uuid: "fable", fiveHour: 10, weekly: 10, fable: 97)

        let result = ClaudeAccountSelector.select(
            accounts: [active, atFiveHourLimit, atWeeklyLimit, atFableLimit],
            thresholds: thresholds
        ).recommendation

        #expect(result == nil)
    }

    @Test("ranks earliest future weekly reset then higher weekly use then enrollment order")
    func ranksEligibleTargets() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 99, weekly: 20)
        let later = account(uuid: "later", fiveHour: 10, weekly: 90, weeklyReset: now.addingTimeInterval(500))
        let lowerUse = account(uuid: "lower", fiveHour: 10, weekly: 20, weeklyReset: now.addingTimeInterval(100))
        let higherUseFirst = account(uuid: "higher-first", fiveHour: 10, weekly: 80, weeklyReset: now.addingTimeInterval(100))
        let higherUseSecond = account(uuid: "higher-second", fiveHour: 10, weekly: 80, weeklyReset: now.addingTimeInterval(100))

        let result = ClaudeAccountSelector.select(
            accounts: [active, later, lowerUse, higherUseFirst, higherUseSecond],
            thresholds: thresholds,
            now: now
        ).recommendation

        #expect(result?.accountUUID == "higher-first")
    }

    @Test("ranks the lowest five-hour target first when the five-hour window fired")
    func ranksLowestFiveHourFirstOnAFiveHourTrigger() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 99, weekly: 30)
        let busy = account(uuid: "busy", fiveHour: 80, weekly: 90, weeklyReset: now.addingTimeInterval(100))
        let idle = account(uuid: "idle", fiveHour: 0, weekly: 20, weeklyReset: now.addingTimeInterval(500))

        let result = ClaudeAccountSelector.select(
            accounts: [active, busy, idle],
            thresholds: thresholds,
            now: now
        ).recommendation

        #expect(result?.accountUUID == "idle")
    }

    @Test("keeps the existing order on a weekly trigger")
    func keepsTodaysOrderOnAWeeklyTrigger() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 20, weekly: 99)
        let busy = account(uuid: "busy", fiveHour: 80, weekly: 90, weeklyReset: now.addingTimeInterval(100))
        let idle = account(uuid: "idle", fiveHour: 0, weekly: 20, weeklyReset: now.addingTimeInterval(500))

        let result = ClaudeAccountSelector.select(
            accounts: [active, busy, idle],
            thresholds: thresholds,
            now: now
        ).recommendation

        #expect(result?.accountUUID == "busy")
    }

    @Test("keeps the existing order on a Fable trigger")
    func keepsTodaysOrderOnAFableTrigger() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 20, weekly: 30, fable: 99)
        let busy = account(uuid: "busy", fiveHour: 80, weekly: 90, weeklyReset: now.addingTimeInterval(100))
        let idle = account(uuid: "idle", fiveHour: 0, weekly: 20, weeklyReset: now.addingTimeInterval(500))

        let result = ClaudeAccountSelector.select(
            accounts: [active, busy, idle],
            thresholds: thresholds,
            now: now
        ).recommendation

        #expect(result?.accountUUID == "busy")
    }

    @Test("falls back to the existing order when five-hour use ties")
    func fallsBackToTodaysOrderWhenFiveHourIsTied() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 99, weekly: 30)
        let later = account(uuid: "later", fiveHour: 10, weekly: 20, weeklyReset: now.addingTimeInterval(500))
        let sooner = account(uuid: "sooner", fiveHour: 10, weekly: 20, weeklyReset: now.addingTimeInterval(100))

        let result = ClaudeAccountSelector.select(
            accounts: [active, later, sooner],
            thresholds: thresholds,
            now: now
        ).recommendation

        #expect(result?.accountUUID == "sooner")
    }

    @Test("treats a missing five-hour reading as the worst on a five-hour trigger")
    func treatsAMissingFiveHourReadingAsWorst() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 99, weekly: 30)
        let known = account(uuid: "known", fiveHour: 90, weekly: 20, weeklyReset: now.addingTimeInterval(500))
        let unknown = account(uuid: "unknown", fiveHour: nil, weekly: 20, weeklyReset: now.addingTimeInterval(100))

        let result = ClaudeAccountSelector.select(
            accounts: [active, known, unknown],
            thresholds: thresholds,
            now: now
        ).recommendation

        #expect(result?.accountUUID == "known")
    }

    @Test("treats a live block on the active account as a trigger")
    func treatsABlockedActiveAccountAsATrigger() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 20, weekly: 30)
        let target = account(uuid: "target", fiveHour: 10, weekly: 20)

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, target],
            thresholds: thresholds,
            blocks: [block(uuid: "active", now: now)],
            now: now
        )

        #expect(outcome.recommendation?.accountUUID == "target")
        #expect(outcome.recommendation?.triggeredWindows == [.fiveHour])
        #expect(outcome.cause == .block(.fiveHour, resetsAt: now.addingTimeInterval(3_600)))
    }

    @Test("triggers on a block observed after the account became active")
    func triggersOnABlockObservedAfterTheAccountBecameActive() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 20, weekly: 30)
        let target = account(uuid: "target", fiveHour: 10, weekly: 20)

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, target],
            thresholds: thresholds,
            blocks: [block(uuid: "active", observedAt: now.addingTimeInterval(-60), now: now)],
            activeSince: now.addingTimeInterval(-600),
            now: now
        )

        #expect(outcome.recommendation?.accountUUID == "target")
    }

    @Test("ignores a block observed before the account became active")
    func ignoresABlockObservedBeforeTheAccountBecameActive() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 20, weekly: 30)
        let target = account(uuid: "target", fiveHour: 10, weekly: 20)
        let stale = block(uuid: "active", observedAt: now.addingTimeInterval(-600), now: now)

        // A manual swap onto a blocked account stays put...
        #expect(ClaudeAccountSelector.select(
            accounts: [active, target],
            thresholds: thresholds,
            blocks: [stale],
            activeSince: now.addingTimeInterval(-60),
            now: now
        ) == .notTriggered)
        // ...but the block still keeps that account out of the automatic target pool.
        let overThreshold = account(uuid: "other", active: true, fiveHour: 99, weekly: 30)
        #expect(ClaudeAccountSelector.select(
            accounts: [overThreshold, active],
            thresholds: thresholds,
            blocks: [stale],
            activeSince: now.addingTimeInterval(-60),
            now: now
        ) == .noEligibleTarget)
    }

    @Test("triggers on a block when nothing has switched on this machine")
    func triggersOnABlockWhenNothingSwitchedOnThisMachine() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 20, weekly: 30)
        let target = account(uuid: "target", fiveHour: 10, weekly: 20)

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, target],
            thresholds: thresholds,
            blocks: [block(uuid: "active", observedAt: now.addingTimeInterval(-9_000), now: now)],
            activeSince: nil,
            now: now
        )

        #expect(outcome.recommendation?.accountUUID == "target")
    }

    @Test("triggers on a blocked active account whose reading is not fresh")
    func triggersOnABlockedActiveAccountThatIsNotFresh() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, freshness: .stale, fiveHour: 20, weekly: 30)
        let target = account(uuid: "target", fiveHour: 10, weekly: 20)

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, target],
            thresholds: thresholds,
            blocks: [block(uuid: "active", now: now)],
            now: now
        )

        #expect(outcome.recommendation?.accountUUID == "target")
    }

    @Test("ignores an expired block")
    func ignoresAnExpiredBlock() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 20, weekly: 30)
        let target = account(uuid: "target", fiveHour: 10, weekly: 20)

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, target],
            thresholds: thresholds,
            blocks: [block(uuid: "active", resetsAt: now, now: now)],
            now: now
        )

        #expect(outcome == .notTriggered)
    }

    @Test("refuses a blocked target")
    func refusesABlockedTarget() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 99, weekly: 30)
        let target = account(uuid: "target", fiveHour: 10, weekly: 20)

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, target],
            thresholds: thresholds,
            blocks: [block(uuid: "target", now: now)],
            now: now
        )

        #expect(outcome == .noEligibleTarget)
    }

    @Test("takes a stale target on its last reading, so rate limiting cannot strand a block")
    func takesStaleTargetsOnTheirLastReading() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, freshness: .stale, fiveHour: 100, weekly: 30)
        let stale = account(uuid: "stale", freshness: .stale, fiveHour: 10, weekly: 20)

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, stale],
            thresholds: thresholds,
            blocks: [block(uuid: "active", now: now)],
            now: now
        )

        #expect(outcome.recommendation?.accountUUID == "stale")
    }

    @Test("still rules out unreadable, rejected and over-threshold targets", arguments: [
        UsageFreshness.unavailable, .malformed, .rejected,
    ])
    func stillRulesOutUnusableTargets(freshness: UsageFreshness) {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 20, weekly: 30)
        let unusable = account(uuid: "unusable", freshness: freshness, fiveHour: 10, weekly: 20)
        let staleFull = account(uuid: "full", freshness: .stale, fiveHour: 99, weekly: 20)

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, unusable, staleFull],
            thresholds: thresholds,
            blocks: [block(uuid: "active", now: now)],
            now: now
        )

        #expect(outcome == .noEligibleTarget)
    }

    @Test("moves off an active account whose sign-in was refused, to the emptiest five-hour window")
    func movesOffARejectedActiveAccount() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, freshness: .rejected, fiveHour: 17, weekly: 35)
        let busy = account(uuid: "busy", fiveHour: 60, weekly: 10, weeklyReset: now.addingTimeInterval(100))
        let idle = account(uuid: "idle", fiveHour: 0, weekly: 85, weeklyReset: now.addingTimeInterval(500))

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, busy, idle],
            thresholds: thresholds,
            now: now
        )

        #expect(outcome.recommendation?.accountUUID == "idle")
        #expect(outcome.cause == .loginRejected)
    }

    @Test("ranks the lowest five-hour target first on a five-hour block")
    func ranksLowestFiveHourFirstOnAFiveHourBlock() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 20, weekly: 30)
        let busy = account(uuid: "busy", fiveHour: 80, weekly: 90, weeklyReset: now.addingTimeInterval(100))
        let idle = account(uuid: "idle", fiveHour: 0, weekly: 20, weeklyReset: now.addingTimeInterval(500))

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, busy, idle],
            thresholds: thresholds,
            blocks: [block(uuid: "active", limitType: .fiveHour, now: now)],
            now: now
        )

        #expect(outcome.recommendation?.accountUUID == "idle")
    }

    @Test("keeps the existing order on a seven-day block")
    func keepsTodaysOrderOnASevenDayBlock() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 20, weekly: 30)
        let busy = account(uuid: "busy", fiveHour: 80, weekly: 90, weeklyReset: now.addingTimeInterval(100))
        let idle = account(uuid: "idle", fiveHour: 0, weekly: 20, weeklyReset: now.addingTimeInterval(500))

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, busy, idle],
            thresholds: thresholds,
            blocks: [block(uuid: "active", limitType: .sevenDay, now: now)],
            now: now
        )

        #expect(outcome.recommendation?.accountUUID == "busy")
        #expect(outcome.recommendation?.triggeredWindows == [.weekly])
    }

    @Test("triggers on an overage or unknown block, ranked as weekly")
    func triggersOnAnOverageOrUnknownBlock() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 20, weekly: 30)
        let busy = account(uuid: "busy", fiveHour: 80, weekly: 90, weeklyReset: now.addingTimeInterval(100))
        let idle = account(uuid: "idle", fiveHour: 0, weekly: 20, weeklyReset: now.addingTimeInterval(500))

        for limitType in [ClaudeLimitType.overage, .unknown] {
            let outcome = ClaudeAccountSelector.select(
                accounts: [active, busy, idle],
                thresholds: thresholds,
                blocks: [block(uuid: "active", limitType: limitType, now: now)],
                now: now
            )

            #expect(outcome.recommendation?.accountUUID == "busy")
            #expect(outcome.recommendation?.triggeredWindows == [.weekly])
        }
    }

    // MARK: Never stall on a used-up limit (10-11 incident)

    /// The laptop at 04:40Z on 10-11: the active account's five-hour window was full and
    /// every other account sat at 97% weekly or more, so the strict rule found nobody.
    private func incidentAccounts(activeFiveHour: Double = 97) -> [ClaudeAccountUsage] {
        [
            account(uuid: "pilot", fiveHour: 46, weekly: 97, fable: 9),
            account(uuid: "alfa", fiveHour: 12, weekly: 97, fable: 7),
            account(uuid: "alex", fiveHour: 25, weekly: 100, fable: 0),
            account(uuid: "dana", fiveHour: 0, weekly: 97, fable: 0),
            account(uuid: "sam", active: true, fiveHour: activeFiveHour, weekly: 83, fable: 20),
        ]
    }

    @Test("10-11 replay: a full five-hour window moves to the most five-hour headroom despite weekly 97%")
    func replaysTheIncidentWithoutAFallback() {
        let outcome = ClaudeAccountSelector.select(
            accounts: incidentAccounts(),
            thresholds: thresholds
        )

        #expect(outcome.recommendation?.accountUUID == "dana")
        #expect(!outcome.isPaidFallback)
        #expect(outcome.cause == .thresholds)
    }

    @Test("10-11 replay: a five-hour block note does the same")
    func replaysTheIncidentOnABlockNote() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let outcome = ClaudeAccountSelector.select(
            accounts: incidentAccounts(activeFiveHour: 100),
            thresholds: thresholds,
            paidFallbackAccountUUID: "alex",
            blocks: [block(uuid: "sam", now: now)],
            now: now
        )

        #expect(outcome.recommendation?.accountUUID == "dana")
        #expect(!outcome.isPaidFallback)
    }

    @Test("a blocked account ranks relaxed targets by five-hour headroom only")
    func ranksRelaxedTargetsByFiveHourHeadroom() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 100, weekly: 50)
        // Sooner weekly reset and listed first, so only five-hour headroom explains the pick.
        let busy = account(uuid: "busy", fiveHour: 60, weekly: 98, weeklyReset: now.addingTimeInterval(100))
        let idle = account(uuid: "idle", fiveHour: 5, weekly: 99, weeklyReset: now.addingTimeInterval(500))

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, busy, idle],
            thresholds: thresholds,
            now: now
        )

        #expect(outcome.recommendation?.accountUUID == "idle")
    }

    @Test("a relaxed target still needs five-hour room, a weekly reading under 100%, and no block")
    func relaxedTargetsStillNeedRoom() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 100, weekly: 50)
        let weeklyFull = account(uuid: "weekly-full", fiveHour: 0, weekly: 100)
        let fableFull = account(uuid: "fable-full", fiveHour: 0, weekly: 98, fable: 100)
        let fiveHourFull = account(uuid: "five-hour-full", fiveHour: 97, weekly: 98)
        let blocked = account(uuid: "blocked", fiveHour: 0, weekly: 98)
        let unreadable = account(uuid: "unreadable", freshness: .rejected, fiveHour: 0, weekly: 98)

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, weeklyFull, fableFull, fiveHourFull, blocked, unreadable],
            thresholds: thresholds,
            blocks: [block(uuid: "blocked", now: now)],
            now: now
        )

        #expect(outcome == .noEligibleTarget)
    }

    @Test("a strictly eligible target still beats a relaxed one with more five-hour room")
    func prefersStrictTargetsOverRelaxedOnes() {
        let active = account(uuid: "active", active: true, fiveHour: 100, weekly: 50)
        let relaxed = account(uuid: "relaxed", fiveHour: 0, weekly: 98)
        let strict = account(uuid: "strict", fiveHour: 40, weekly: 60)

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, relaxed, strict],
            thresholds: thresholds
        )

        #expect(outcome.recommendation?.accountUUID == "strict")
    }

    @Test("a weekly-only trigger does not relax the weekly rule, so it never hops between near-full accounts")
    func weeklyTriggerDoesNotRelax() {
        let active = account(uuid: "active", active: true, fiveHour: 10, weekly: 98)
        let other = account(uuid: "other", fiveHour: 0, weekly: 97)

        #expect(ClaudeAccountSelector.select(
            accounts: [active, other],
            thresholds: thresholds
        ) == .noEligibleTarget)
    }

    @Test("an account at 100% weekly counts as blocked, so the weekly rule relaxes")
    func fullWeeklyCountsAsBlocked() {
        let active = account(uuid: "active", active: true, fiveHour: 10, weekly: 100)
        let other = account(uuid: "other", fiveHour: 0, weekly: 98)

        #expect(ClaudeAccountSelector.select(
            accounts: [active, other],
            thresholds: thresholds
        ).recommendation?.accountUUID == "other")
    }

    @Test("final fallback: with nobody eligible, a blocked account always moves to the extra-usage account")
    func finalFallbackAlwaysTakesTheExtraUsageAccount() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = account(uuid: "active", active: true, fiveHour: 100, weekly: 83)
        let full = account(uuid: "full", fiveHour: 99, weekly: 100)
        // Extra usage is on, so its own exhausted readings and block note do not matter.
        let alex = account(uuid: "alex", fiveHour: 100, weekly: 100)

        let outcome = ClaudeAccountSelector.select(
            accounts: [active, full, alex],
            thresholds: thresholds,
            paidFallbackAccountUUID: "alex",
            blocks: [block(uuid: "active", now: now), block(uuid: "alex", now: now)],
            now: now
        )

        #expect(outcome.recommendation?.accountUUID == "alex")
        #expect(outcome.isPaidFallback)
    }

    @Test("the extra-usage account leaves a live block on itself for a subscription with five-hour room")
    func paidFallbackLeavesItsOwnBlock() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let alex = account(uuid: "alex", active: true, fiveHour: 100, weekly: 100)
        let relaxed = account(uuid: "relaxed", fiveHour: 10, weekly: 98)

        let outcome = ClaudeAccountSelector.select(
            accounts: [alex, relaxed],
            thresholds: thresholds,
            paidFallbackAccountUUID: "alex",
            blocks: [block(uuid: "alex", limitType: .overage, now: now)],
            activeSince: now.addingTimeInterval(-600),
            now: now
        )

        #expect(outcome.recommendation?.accountUUID == "relaxed")
        #expect(outcome.cause == .block(.overage, resetsAt: now.addingTimeInterval(3_600)))
    }

    @Test("the extra-usage account stays put on its own percentages when only near-full subscriptions remain")
    func paidFallbackStaysWithoutABlock() {
        let alex = account(uuid: "alex", active: true, fiveHour: 100, weekly: 100)
        let relaxed = account(uuid: "relaxed", fiveHour: 10, weekly: 98)

        #expect(ClaudeAccountSelector.select(
            accounts: [alex, relaxed],
            thresholds: thresholds,
            paidFallbackAccountUUID: "alex"
        ) == .notTriggered)
    }

    private func block(
        uuid: String,
        limitType: ClaudeLimitType = .fiveHour,
        resetsAt: Date? = nil,
        observedAt: Date? = nil,
        now: Date
    ) -> ClaudeAccountBlock {
        ClaudeAccountBlock(
            accountUUID: uuid,
            limitType: limitType,
            resetsAt: resetsAt ?? now.addingTimeInterval(3_600),
            observedAt: observedAt ?? now.addingTimeInterval(-60)
        )
    }

    @Test("reports why nothing was recommended")
    func reportsWhyNothingWasRecommended() {
        let healthy = account(uuid: "active", active: true, fiveHour: 20, weekly: 30)
        let stale = account(uuid: "active", active: true, freshness: .stale, fiveHour: 99, weekly: 30)
        let triggered = account(uuid: "active", active: true, fiveHour: 99, weekly: 30)
        let target = account(uuid: "target", fiveHour: 10, weekly: 20)
        let exhausted = account(uuid: "target", fiveHour: 99, weekly: 20)

        #expect(ClaudeAccountSelector.select(
            accounts: [healthy, target],
            thresholds: thresholds
        ) == .notTriggered)
        #expect(ClaudeAccountSelector.select(
            accounts: [stale, target],
            thresholds: thresholds
        ) == .activeNotFresh)
        #expect(ClaudeAccountSelector.select(
            accounts: [triggered, exhausted],
            thresholds: thresholds
        ) == .noEligibleTarget)
        #expect(ClaudeAccountSelector.select(
            accounts: [target],
            thresholds: thresholds
        ) == .activeUnknown)
    }
}

private func account(
    uuid: String,
    active: Bool = false,
    freshness: UsageFreshness = .fresh,
    fiveHour: Double?,
    weekly: Double?,
    fable: Double? = nil,
    weeklyReset: Date? = nil
) -> ClaudeAccountUsage {
    ClaudeAccountUsage(
        accountUUID: uuid,
        email: "\(uuid)@example.com",
        isActive: active,
        freshness: freshness,
        fiveHour: fiveHour.map { UsageWindow(utilization: $0, resetsAt: nil) },
        weekly: weekly.map { UsageWindow(utilization: $0, resetsAt: weeklyReset) },
        fable: fable.map { UsageWindow(utilization: $0, resetsAt: nil) }
    )
}
