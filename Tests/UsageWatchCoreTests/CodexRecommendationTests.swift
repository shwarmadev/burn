import Foundation
import Testing
import UsageWatchModels
@testable import UsageWatchCore

@Suite("Codex account recommendations")
struct CodexRecommendationTests {
    @Test("recommends the fresh inactive account with the lowest worst-window usage")
    func recommendsLowestPressure() {
        let accounts = [
            CodexAccountUsage.fixture(id: "active", active: true, short: 98, weekly: 90),
            CodexAccountUsage.fixture(id: "busy", short: 80, weekly: 70),
            CodexAccountUsage.fixture(id: "quiet", short: 25, weekly: 30),
        ]

        let selected = CodexAccountSelector.recommendedAccount(
            from: accounts,
            thresholds: .init(shortWindow: 97, weekly: 97)
        )

        #expect(selected?.accountID == "quiet")
    }

    @Test("requires only the window that triggered the recommendation")
    func requiresOnlyTriggeredWindow() {
        let candidate = CodexAccountUsage(
            accountID: "candidate",
            email: "candidate@example.com",
            isActive: false,
            freshness: .fresh,
            shortWindow: .init(utilization: 20, resetsAt: nil),
            weekly: nil
        )

        let selected = CodexAccountSelector.recommendedAccount(
            from: [candidate],
            thresholds: .init(shortWindow: 97, weekly: 97),
            requiredWindows: [.shortWindow]
        )

        #expect(selected?.accountID == "candidate")
    }

    @Test("skips a candidate over any threshold, even one that did not trigger")
    func skipsCandidateOverUntriggeredWindow() {
        let accounts = [
            CodexAccountUsage.fixture(id: "active", active: true, short: 98, weekly: 40),
            CodexAccountUsage.fixture(id: "weekly-spent", short: 5, weekly: 97),
            CodexAccountUsage.fixture(id: "room", short: 60, weekly: 60),
        ]

        let selected = CodexAccountSelector.recommendedAccount(
            from: accounts,
            thresholds: .init(shortWindow: 97, weekly: 97),
            requiredWindows: [.shortWindow]
        )

        #expect(selected?.accountID == "room")
    }

    @Test("next headroom is the soonest time an account clears every limited window")
    func nextHeadroomUsesLatestResetPerAccount() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let accounts = [
            // Both windows limited: free only when the later one resets.
            CodexAccountUsage(
                accountID: "both",
                email: "both@example.com",
                isActive: true,
                freshness: .fresh,
                shortWindow: .init(utilization: 99, resetsAt: now.addingTimeInterval(600)),
                weekly: .init(utilization: 99, resetsAt: now.addingTimeInterval(86400))
            ),
            CodexAccountUsage(
                accountID: "short",
                email: "short@example.com",
                isActive: false,
                freshness: .fresh,
                shortWindow: .init(utilization: 99, resetsAt: now.addingTimeInterval(3600)),
                weekly: .init(utilization: 10, resetsAt: nil)
            ),
            // Stale readings cannot be trusted for a reset time.
            CodexAccountUsage(
                accountID: "stale",
                email: "stale@example.com",
                isActive: false,
                freshness: .stale,
                shortWindow: .init(utilization: 99, resetsAt: now.addingTimeInterval(60)),
                weekly: nil
            ),
        ]

        let next = CodexAccountSelector.nextHeadroom(
            from: accounts,
            thresholds: .init(shortWindow: 97, weekly: 97)
        )

        #expect(next == now.addingTimeInterval(3600))
    }
}

private extension CodexAccountUsage {
    static func fixture(
        id: String,
        active: Bool = false,
        freshness: UsageFreshness = .fresh,
        short: Double,
        weekly: Double
    ) -> Self {
        Self(
            accountID: id,
            email: "\(id)@example.com",
            isActive: active,
            freshness: freshness,
            shortWindow: .init(utilization: short, resetsAt: nil),
            weekly: .init(utilization: weekly, resetsAt: nil)
        )
    }
}
