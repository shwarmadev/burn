import Foundation
import Testing
import UsageWatchModels
@testable import UsageWatchCore

@Suite("Background refresh coordinator")
struct UsageWatchCoordinatorTests {
    @Test("recommends Claude without switching when no switcher is configured")
    func refreshesClaudeReadOnly() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let expected = claudeAccounts(activeFiveHour: 99)
        let claude = CoordinatorClaudeService(accounts: expected)
        let coordinator = fixture.coordinator(claude: claude)

        let snapshot = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(snapshot.claudeAccounts == expected)
        #expect(snapshot.claudeRecommendation?.accountUUID == "target")
        #expect(await claude.readCount == 1)
    }

    @Test("automatically switches Claude once from fresh threshold data")
    func automaticallySwitchesClaude() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let before = claudeAccounts(activeFiveHour: 99)
        let after = before.map {
            ClaudeAccountUsage(
                accountUUID: $0.accountUUID,
                email: $0.email,
                isActive: !$0.isActive,
                freshness: .fresh,
                fiveHour: $0.fiveHour,
                weekly: $0.weekly,
                fable: $0.fable
            )
        }
        let claude = CoordinatorClaudeService(accountSnapshots: [before, after])
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(claude: claude, switcher: switcher)

        let snapshot = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(snapshot.claudeAccounts.first(where: \.isActive)?.accountUUID == "target")
        #expect(snapshot.claudeAutomaticSwitch?.outcome == .switched)
        #expect(await switcher.targets == ["target"])
        #expect(await switcher.reasons == [.automatic([
            ClaudeSwitchTrigger(window: .fiveHour, utilization: 99),
        ])])
        #expect(await claude.readCount == 2)
    }

    @Test("records a switch picked in the app as manual")
    func manualClaudeSwitchReason() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: []),
            switcher: switcher
        )

        _ = try await coordinator.switchClaude(accountUUID: "target")

        #expect(await switcher.targets == ["target"])
        #expect(await switcher.reasons == [.manual])
    }

    @Test("does not retry a failed automatic Claude switch while the recommendation is unchanged")
    func doesNotRetryFailedAutomaticSwitch() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let claude = CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 99))
        let switcher = CoordinatorClaudeSwitcher(error: .targetUnavailable)
        let coordinator = fixture.coordinator(claude: claude, switcher: switcher)

        let first = try await coordinator.refresh(now: Date(), timeZone: .gmt)
        let second = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(first.claudeAutomaticSwitch?.outcome == .reauthenticationRequired)
        #expect(second.claudeAutomaticSwitch == nil)
        #expect(await switcher.targets == ["target"])
    }

    @Test("does not switch to an account exhausted in a different usage window")
    func avoidsCrossWindowSwitchCycle() async throws {
        let profiles = #"[{"account_uuid":"pilot","email":"pilot@example.com","keychain_service":"pilot"},{"account_uuid":"alfa","email":"alfa@example.com","keychain_service":"alfa"},{"account_uuid":"alex","email":"alex@example.com","keychain_service":"alex"}]"#
        let fixture = try CoordinatorFixture(claudeProfilesJSON: profiles)
        defer { fixture.remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let before = [
            coordinatorAccount(uuid: "pilot", active: true, fiveHour: 53, weekly: 52, fable: 98),
            coordinatorAccount(
                uuid: "alfa",
                fiveHour: 100,
                weekly: 26,
                fable: 47,
                weeklyReset: now.addingTimeInterval(100)
            ),
            coordinatorAccount(
                uuid: "alex",
                fiveHour: 0,
                weekly: 3,
                fable: 6,
                weeklyReset: now.addingTimeInterval(500)
            ),
        ]
        let after = before.map {
            coordinatorAccount(
                uuid: $0.accountUUID,
                active: $0.accountUUID == "alex",
                fiveHour: $0.fiveHour?.utilization,
                weekly: $0.weekly?.utilization,
                fable: $0.fable?.utilization,
                weeklyReset: $0.weekly?.resetsAt
            )
        }
        let claude = CoordinatorClaudeService(accountSnapshots: [before, after])
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(claude: claude, switcher: switcher)

        let first = try await coordinator.refresh(now: now, timeZone: .gmt)
        let second = try await coordinator.refresh(now: now, timeZone: .gmt)

        #expect(first.claudeAutomaticSwitch?.accountUUID == "alex")
        #expect(first.claudeRecommendation == nil)
        #expect(second.claudeAutomaticSwitch == nil)
        #expect(await switcher.targets == ["alex"])
    }

    @Test("logs one decision line per poll")
    func logsOneDecisionLinePerPoll() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let claude = CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 20))
        let coordinator = fixture.coordinator(claude: claude)

        _ = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        let entries = try fixture.decisionEntries()
        #expect(entries.count == 1)
        #expect(entries.first?.trigger == .poll)
        #expect(entries.first?.outcome == .notTriggered)
        #expect(entries.first?.accounts.count == 2)
        #expect(entries.first?.thresholds.fiveHour == 97)
        #expect(entries.first?.activeAccountUUID == "active")
    }

    @Test("logs a switched decision with its target and attempt")
    func logsTheSwitchedDecision() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let before = claudeAccounts(activeFiveHour: 99)
        let after = before.map {
            ClaudeAccountUsage(
                accountUUID: $0.accountUUID,
                email: $0.email,
                isActive: !$0.isActive,
                freshness: .fresh,
                fiveHour: $0.fiveHour,
                weekly: $0.weekly,
                fable: $0.fable
            )
        }
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accountSnapshots: [before, after]),
            switcher: CoordinatorClaudeSwitcher()
        )

        _ = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        let entry = try #require(try fixture.decisionEntries().first)
        #expect(entry.outcome == .switched)
        #expect(entry.targetAccountUUID == "target")
        #expect(entry.triggeredWindows == [.fiveHour])
        #expect(entry.attemptID?.isEmpty == false)
    }

    @Test("logs a latched attempt without retrying it")
    func logsALatchedAttemptWithoutRetrying() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let claude = CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 99))
        let switcher = CoordinatorClaudeSwitcher(error: .targetUnavailable)
        let coordinator = fixture.coordinator(claude: claude, switcher: switcher)

        _ = try await coordinator.refresh(now: Date(), timeZone: .gmt)
        _ = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(try fixture.decisionEntries().map(\.outcome) == [.reauthenticationRequired, .attemptLatched])
        #expect(await switcher.targets == ["target"])
    }

    @Test("logs that usage-only mode refused the swap")
    func logsSwitchingDisabled() async throws {
        let fixture = try CoordinatorFixture(usageOnly: true)
        defer { fixture.remove() }
        let claude = CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 99))
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(claude: claude, switcher: switcher)

        _ = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(try fixture.decisionEntries().map(\.outcome) == [.switchingDisabled])
        #expect(await switcher.targets.isEmpty)
    }

    @Test("logs a busy switch lock as its own outcome")
    func logsLockBusy() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let claude = CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 99))
        let switcher = CoordinatorClaudeSwitcher(error: .busy)
        let coordinator = fixture.coordinator(claude: claude, switcher: switcher)

        _ = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(try fixture.decisionEntries().map(\.outcome) == [.lockBusy])
    }

    @Test("reports on the snapshot that no account is free to take over")
    func reportsNoEligibleTargetOnTheSnapshot() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let exhausted = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 99, targetFiveHour: 99))
        )
        let healthy = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 20))
        )

        let blocked = try await exhausted.refresh(now: Date(), timeZone: .gmt)
        let fine = try await healthy.refresh(now: Date(), timeZone: .gmt)

        #expect(blocked.claudeSelectionOutcome == .noEligibleTarget)
        #expect(fine.claudeSelectionOutcome == nil)
    }

    @Test("swaps from a block note with no threshold breached")
    func swapsFromABlockNoteWithoutAThresholdBreach() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try fixture.writeBlockNote(accountUUID: "active", resetsAt: now.addingTimeInterval(3_600), time: now)
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 20)),
            switcher: switcher
        )

        let snapshot = try await coordinator.refresh(now: now, timeZone: .gmt)

        #expect(await switcher.targets == ["target"])
        #expect(snapshot.claudeAutomaticSwitch?.outcome == .switched)
        #expect(try fixture.decisionEntries().first?.trigger == .blockNote)
    }

    @Test("uses a distinct attempt id for a block trigger")
    func usesADistinctAttemptIDForABlockTrigger() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let switcher = CoordinatorClaudeSwitcher(error: .targetUnavailable)
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 99)),
            switcher: switcher
        )

        _ = try await coordinator.refresh(now: now, timeZone: .gmt)
        try fixture.writeBlockNote(accountUUID: "active", resetsAt: now.addingTimeInterval(3_600), time: now)
        _ = try await coordinator.refresh(now: now, timeZone: .gmt)

        #expect(await switcher.targets.count == 2)
    }

    @Test("collapses a storm of identical notes into one swap")
    func collapsesManyNotesIntoOneSwap() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for _ in 0..<12 {
            try fixture.writeBlockNote(accountUUID: "active", resetsAt: now.addingTimeInterval(3_600), time: now)
        }
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 20)),
            switcher: switcher
        )

        _ = try await coordinator.refresh(now: now, timeZone: .gmt)

        #expect(await switcher.targets.count == 1)
    }

    @Test("logs a block decision when every target is blocked too")
    func logsTheBlockDecisionWhenNoTargetIsFree() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for uuid in ["active", "target"] {
            try fixture.writeBlockNote(accountUUID: uuid, resetsAt: now.addingTimeInterval(3_600), time: now)
        }
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 20)),
            switcher: switcher
        )

        let snapshot = try await coordinator.refresh(now: now, timeZone: .gmt)

        let entry = try #require(try fixture.decisionEntries().first)
        #expect(entry.outcome == .noEligibleTarget)
        // The block still decided this refresh, even though nothing could be done about it.
        #expect(entry.trigger == .blockNote)
        #expect(entry.blocks.count == 2)
        #expect(snapshot.claudeSelectionOutcome == .noEligibleTarget)
        #expect(await switcher.targets.isEmpty)
    }

    @Test("allows a manual switch onto a blocked account and keeps the block")
    func allowsAManualSwitchOntoABlockedAccount() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try fixture.writeBlockNote(accountUUID: "target", resetsAt: now.addingTimeInterval(3_600), time: now)
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: []),
            switcher: switcher
        )

        _ = try await coordinator.switchClaude(accountUUID: "target", now: now)

        #expect(await switcher.targets == ["target"])
        #expect(await switcher.reasons == [.manual])
        #expect(fixture.blockNotes.blocks(now: now).count == 1)
    }

    @Test("does not swap back off an account the owner chose while it was blocked")
    func doesNotSwapBackOffAManuallyChosenBlockedAccount() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try fixture.writeBlockNote(
            accountUUID: "target",
            resetsAt: now.addingTimeInterval(3_600),
            time: now.addingTimeInterval(-600)
        )
        try fixture.writeSwitchLine(to: "target", outcome: "switched", time: now.addingTimeInterval(-60))
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: claudeAccounts(activeUUID: "target")),
            switcher: switcher
        )

        _ = try await coordinator.refresh(now: now, timeZone: .gmt)

        #expect(await switcher.targets.isEmpty)
        #expect(try fixture.decisionEntries().first?.outcome == .notTriggered)
    }

    @Test("swaps away after a new error on an account the owner chose while blocked")
    func swapsAwayAfterANewErrorOnAManuallyChosenBlockedAccount() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try fixture.writeBlockNote(
            accountUUID: "target",
            resetsAt: now.addingTimeInterval(3_600),
            time: now.addingTimeInterval(-600)
        )
        try fixture.writeSwitchLine(to: "target", outcome: "switched", time: now.addingTimeInterval(-60))
        try fixture.writeBlockNote(
            accountUUID: "target",
            resetsAt: now.addingTimeInterval(3_600),
            time: now.addingTimeInterval(-5)
        )
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: claudeAccounts(activeUUID: "target")),
            switcher: switcher
        )

        _ = try await coordinator.refresh(now: now, timeZone: .gmt)

        #expect(await switcher.targets == ["active"])
        #expect(await switcher.reasons == [.limitBlock(.fiveHour)])
    }

    @Test("records the limit type that caused a block swap")
    func logsTheLimitTypeOfABlockSwap() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try fixture.writeBlockNote(
            accountUUID: "active",
            limitType: .sevenDayOpus,
            resetsAt: now.addingTimeInterval(3_600),
            time: now
        )
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 20)),
            switcher: switcher
        )

        _ = try await coordinator.refresh(now: now, timeZone: .gmt)

        #expect(await switcher.reasons == [.limitBlock(.sevenDayOpus)])
        #expect(try fixture.decisionEntries().first?.blocks.first?.limitType == "seven_day_opus")
    }

    @Test("reports no eligible target when the recommended account is not enrolled")
    func reportsNoEligibleTargetWhenTheTargetIsNotEnrolled() async throws {
        let fixture = try CoordinatorFixture(
            claudeProfilesJSON: #"[{"account_uuid":"active","email":"active@example.com","keychain_service":"active"}]"#
        )
        defer { fixture.remove() }
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 99)),
            switcher: switcher
        )

        let snapshot = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(await switcher.targets.isEmpty)
        let entry = try #require(try fixture.decisionEntries().first)
        #expect(entry.outcome == .noEligibleTarget)
        // Nothing was attempted, so the line must not read as though something was.
        #expect(entry.targetAccountUUID == nil)
        #expect(entry.attemptID == nil)
        // The log and the alert must agree, or a stuck machine emails nobody.
        #expect(snapshot.claudeSelectionOutcome == .noEligibleTarget)
    }

    @Test("logs a paid fallback decision after switching to the reserve account")
    func logsPaidFallbackDecision() async throws {
        let fixture = try CoordinatorFixture(paidFallbackAccountUUID: "target")
        defer { fixture.remove() }
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: claudeAccounts(
                activeFiveHour: 99,
                targetFiveHour: 99
            )),
            switcher: switcher
        )

        _ = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(await switcher.targets == ["target"])
        let entry = try #require(try fixture.decisionEntries().first)
        #expect(entry.outcome == .paidFallback)
        #expect(entry.targetAccountUUID == "target")
    }

    @Test("10-11 replay over three polls: headroom first, then the extra-usage account, then it stays")
    func replaysTheIncidentAcrossPolls() async throws {
        let uuids = ["pilot", "alfa", "alex", "dana", "sam"]
        let profiles = uuids
            .map { #"{"account_uuid":"\#($0)","email":"\#($0)@example.com","keychain_service":"\#($0)"}"# }
            .joined(separator: ",")
        let fixture = try CoordinatorFixture(paidFallbackAccountUUID: "alex", claudeProfilesJSON: "[\(profiles)]")
        defer { fixture.remove() }
        // The laptop's readings at 04:40Z. Only the active account changes between polls.
        let incident = { (active: String) in
            [
                coordinatorAccount(uuid: "pilot", active: active == "pilot", fiveHour: 46, weekly: 97),
                coordinatorAccount(uuid: "alfa", active: active == "alfa", fiveHour: 12, weekly: 97),
                coordinatorAccount(uuid: "alex", active: active == "alex", fiveHour: 25, weekly: 100),
                coordinatorAccount(uuid: "dana", active: active == "dana", fiveHour: 0, weekly: 97),
                coordinatorAccount(uuid: "sam", active: active == "sam", fiveHour: 97, weekly: 83),
            ]
        }
        let switcher = CoordinatorClaudeSwitcher()
        // Each swap re-reads once, so every switching poll consumes two snapshots.
        let claude = CoordinatorClaudeService(accountSnapshots: [
            incident("sam"), incident("dana"),
            incident("dana"), incident("alex"),
            incident("alex"), incident("alex"),
        ])
        let coordinator = fixture.coordinator(claude: claude, switcher: switcher)
        let start = Date(timeIntervalSince1970: 1_791_607_253)

        for poll in 0..<3 {
            _ = try await coordinator.refresh(now: start.addingTimeInterval(Double(poll) * 300), timeZone: .gmt)
        }

        #expect(await switcher.targets == ["dana", "alex"])
        #expect(try fixture.decisionEntries().map(\.outcome) == [.switched, .paidFallback, .notTriggered])
    }

    @Test("10-11 replay without a configured fallback: moves once, then stays on the working account")
    func replaysTheIncidentWithoutAFallback() async throws {
        let profiles = ["alfa", "dana", "sam"]
            .map { #"{"account_uuid":"\#($0)","email":"\#($0)@example.com","keychain_service":"\#($0)"}"# }
            .joined(separator: ",")
        let fixture = try CoordinatorFixture(claudeProfilesJSON: "[\(profiles)]")
        defer { fixture.remove() }
        let accounts = { (active: String) in
            [
                coordinatorAccount(uuid: "alfa", active: active == "alfa", fiveHour: 12, weekly: 97),
                coordinatorAccount(uuid: "dana", active: active == "dana", fiveHour: 0, weekly: 97),
                coordinatorAccount(uuid: "sam", active: active == "sam", fiveHour: 100, weekly: 83),
            ]
        }
        let switcher = CoordinatorClaudeSwitcher()
        let claude = CoordinatorClaudeService(accountSnapshots: [
            accounts("sam"), accounts("dana"), accounts("dana"),
        ])
        let coordinator = fixture.coordinator(claude: claude, switcher: switcher)
        let start = Date(timeIntervalSince1970: 1_791_607_253)

        _ = try await coordinator.refresh(now: start, timeZone: .gmt)
        let second = try await coordinator.refresh(now: start.addingTimeInterval(300), timeZone: .gmt)

        #expect(await switcher.targets == ["dana"])
        #expect(second.claudeSelectionOutcome == .noEligibleTarget)
    }

    @Test("logs reauthentication when the paid fallback credential is bad")
    func logsBadPaidFallbackCredential() async throws {
        let fixture = try CoordinatorFixture(paidFallbackAccountUUID: "target")
        defer { fixture.remove() }
        let switcher = CoordinatorClaudeSwitcher()
        let accounts = claudeAccounts(activeFiveHour: 99, targetFiveHour: 99).map { account in
            guard account.accountUUID == "target" else { return account }
            return ClaudeAccountUsage(
                accountUUID: account.accountUUID,
                email: account.email,
                isActive: false,
                freshness: .rejected,
                fiveHour: account.fiveHour,
                weekly: account.weekly,
                fable: account.fable
            )
        }
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: accounts),
            switcher: switcher
        )

        let snapshot = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(await switcher.targets.isEmpty)
        #expect(try fixture.decisionEntries().first?.outcome == .reauthenticationRequired)
        #expect(snapshot.claudeSelectionOutcome == .paidFallbackReauthenticationRequired)
    }

    @Test("skips a broken vault copy for the paid fallback and never loops back to it")
    func skipsBrokenCopyForPaidFallback() async throws {
        let fixture = try CoordinatorFixture(
            paidFallbackAccountUUID: "paid",
            claudeProfilesJSON: #"[{"account_uuid":"active","email":"active@example.com","keychain_service":"active"},{"account_uuid":"broken","email":"broken@example.com","keychain_service":"broken"},{"account_uuid":"paid","email":"paid@example.com","keychain_service":"paid"}]"#
        )
        defer { fixture.remove() }
        let switcher = CoordinatorClaudeSwitcher()
        let claude = CoordinatorClaudeService(accountSnapshots: [
            brokenCopySnapshot(active: "active", other: "paid"),
            brokenCopySnapshot(active: "paid", other: "paid"),
        ])
        let coordinator = fixture.coordinator(claude: claude, switcher: switcher)
        let now = Date()

        _ = try await coordinator.refresh(now: now, timeZone: .gmt)
        _ = try await coordinator.refresh(now: now.addingTimeInterval(300), timeZone: .gmt)

        #expect(await switcher.targets == ["paid"])
        let entries = try fixture.decisionEntries()
        #expect(entries.first?.outcome == .paidFallback)
        #expect(entries.allSatisfy { $0.targetAccountUUID != "broken" })
    }

    @Test("skips a broken vault copy for the next healthy subscription and never loops back to it")
    func skipsBrokenCopyForHealthySubscription() async throws {
        let fixture = try CoordinatorFixture(
            claudeProfilesJSON: #"[{"account_uuid":"active","email":"active@example.com","keychain_service":"active"},{"account_uuid":"broken","email":"broken@example.com","keychain_service":"broken"},{"account_uuid":"healthy","email":"healthy@example.com","keychain_service":"healthy"}]"#
        )
        defer { fixture.remove() }
        let switcher = CoordinatorClaudeSwitcher()
        let claude = CoordinatorClaudeService(accountSnapshots: [
            brokenCopySnapshot(active: "active", other: "healthy"),
            brokenCopySnapshot(active: "healthy", other: "healthy"),
        ])
        let coordinator = fixture.coordinator(claude: claude, switcher: switcher)
        let now = Date()

        _ = try await coordinator.refresh(now: now, timeZone: .gmt)
        _ = try await coordinator.refresh(now: now.addingTimeInterval(300), timeZone: .gmt)

        #expect(await switcher.targets == ["healthy"])
        #expect(try fixture.decisionEntries().allSatisfy { $0.targetAccountUUID != "broken" })
    }

    @Test("retries after a lock collision instead of latching the attempt")
    func retriesAfterALockCollision() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let switcher = CoordinatorClaudeSwitcher(error: .busy)
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 99)),
            switcher: switcher
        )

        _ = try await coordinator.refresh(now: Date(), timeZone: .gmt)
        _ = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(await switcher.targets == ["target", "target"])
        #expect(try fixture.decisionEntries().map(\.outcome) == [.lockBusy, .lockBusy])
    }

    @Test("retries after a failed target check instead of latching the attempt")
    func retriesAfterAFailedTargetCheck() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let switcher = CoordinatorClaudeSwitcher(error: .targetCheckFailed)
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 99)),
            switcher: switcher
        )

        let snapshot = try await coordinator.refresh(now: Date(), timeZone: .gmt)
        _ = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(await switcher.targets == ["target", "target"])
        #expect(try fixture.decisionEntries().map(\.outcome) == [.targetCheckFailed, .targetCheckFailed])
        // A failed check is not a dead sign-in, so the app must not ask for one.
        #expect(snapshot.claudeAutomaticSwitch?.outcome != .reauthenticationRequired)
    }

    @Test("retries when the live identity could not be confirmed, with an honest decision")
    func retriesAfterAnUnverifiedLiveIdentity() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let switcher = CoordinatorClaudeSwitcher(error: .liveIdentityUnverified)
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 99)),
            switcher: switcher
        )

        let snapshot = try await coordinator.refresh(now: Date(), timeZone: .gmt)
        _ = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(await switcher.targets == ["target", "target"])
        #expect(try fixture.decisionEntries().map(\.outcome.rawValue) == ["live_identity_unverified", "live_identity_unverified"])
        #expect(snapshot.claudeAutomaticSwitch?.outcome == .failed)
        #expect(snapshot.claudeAutomaticSwitch?.identityUnverified == true)
    }

    @Test("a snapshot carrying the identity refusal encodes to an outcome main's viewers decode")
    func identityRefusalSnapshotDecodesWithMainsShape() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 99)),
            switcher: CoordinatorClaudeSwitcher(error: .liveIdentityUnverified)
        )

        let encoded = try JSONEncoder().encode(try await coordinator.refresh(now: Date(), timeZone: .gmt))

        // Main's shape of the event, as an older viewer decodes it: unknown keys are skipped,
        // an unknown outcome fails the whole snapshot.
        struct MainEvent: Decodable {
            enum Outcome: String, Decodable { case switched, reauthenticationRequired, recoveryRequired, failed }
            let accountUUID: String
            let email: String
            let outcome: Outcome
        }
        struct MainSnapshot: Decodable { let claudeAutomaticSwitch: MainEvent? }
        let decoded = try JSONDecoder().decode(MainSnapshot.self, from: encoded)
        #expect(decoded.claudeAutomaticSwitch?.outcome == .failed)
    }

    @Test("moves off an active account whose sign-in was refused and logs why")
    func switchesOffARejectedActiveAccount() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let accounts = claudeAccounts(activeFiveHour: 17).map {
            $0.isActive ? ClaudeAccountUsage(
                accountUUID: $0.accountUUID,
                email: $0.email,
                isActive: true,
                freshness: .rejected,
                fiveHour: $0.fiveHour,
                weekly: $0.weekly,
                fable: $0.fable
            ) : $0
        }
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: accounts),
            switcher: switcher
        )

        let snapshot = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(await switcher.targets == ["target"])
        #expect(await switcher.reasons == [.loginRejected])
        #expect(snapshot.claudeAutomaticSwitch?.outcome == .switched)
    }

    @Test("usage-only mode recommends but never switches Codex automatically")
    func usageOnlyRecommendsCodexWithoutSwitching() async throws {
        let fixture = try CoordinatorFixture(usageOnly: true)
        defer { fixture.remove() }
        let codex = CoordinatorCodexService(accounts: [
            .init(
                accountID: "codex-active",
                email: "codex-active@example.com",
                isActive: true,
                freshness: .fresh,
                shortWindow: .init(utilization: 20, resetsAt: nil),
                weekly: .init(utilization: 99, resetsAt: nil)
            ),
            .init(
                accountID: "codex-target",
                email: "codex-target@example.com",
                isActive: false,
                freshness: .fresh,
                shortWindow: .init(utilization: 20, resetsAt: nil),
                weekly: .init(utilization: 10, resetsAt: nil)
            ),
        ])
        let coordinator = fixture.coordinator(codex: codex)

        let snapshot = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(snapshot.codexRecommendation?.accountID == "codex-target")
        #expect(snapshot.codexRecommendation?.triggeredWindows == [.weekly])
        #expect(snapshot.codexAutomaticSwitch == nil)
        #expect(await codex.switchCount == 0)
    }

    @Test("usage-only mode recommends but never switches Claude automatically")
    func usageOnlyRecommendsClaudeWithoutSwitching() async throws {
        let fixture = try CoordinatorFixture(usageOnly: true)
        defer { fixture.remove() }
        let claude = CoordinatorClaudeService(accounts: claudeAccounts(activeFiveHour: 99))
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(claude: claude, switcher: switcher)

        let snapshot = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(snapshot.claudeRecommendation?.accountUUID == "target")
        #expect(snapshot.claudeAutomaticSwitch == nil)
        #expect(await switcher.targets.isEmpty)
    }

    @Test("usage-only mode refuses manual switches")
    func usageOnlyRefusesManualSwitches() async throws {
        let fixture = try CoordinatorFixture(usageOnly: true)
        defer { fixture.remove() }
        let codex = CoordinatorCodexService(accounts: [])
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = UsageWatchCoordinator(
            configurationStore: ConfigurationStore(path: fixture.configPath),
            claude: CoordinatorClaudeService(accounts: []),
            claudeSwitcher: switcher,
            codex: codex,
            history: CoordinatorHistoryService()
        )

        await #expect(throws: UsageWatchCoordinatorError.switchingDisabled) {
            try await coordinator.switchCodex(accountID: "codex-target")
        }
        await #expect(throws: UsageWatchCoordinatorError.switchingDisabled) {
            _ = try await coordinator.switchClaude(accountUUID: "target")
        }
        #expect(await codex.switchCount == 0)
        #expect(await switcher.targets.isEmpty)
    }

    @Test("automatically switches Codex once when the weekly limit is reached")
    func automaticallySwitchesCodexOnWeeklyLimit() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let store = ConfigurationStore(path: fixture.configPath)
        let codex = CoordinatorCodexService(
            accountSnapshots: [
                codexAccounts(activeWeekly: 98, activeID: "codex-active"),
                codexAccounts(activeWeekly: 20, activeID: "codex-target"),
            ],
            configurationStore: store
        )
        let coordinator = fixture.coordinator(codex: codex)

        let first = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(first.codexAutomaticSwitch?.accountID == "codex-target")
        #expect(first.codexAutomaticSwitch?.outcome == .switched)
        #expect(first.codexRecommendation == nil)
        #expect(first.codexAccounts.first(where: \.isActive)?.accountID == "codex-target")
        #expect(try store.load().activeCodexAccountID == "codex-target")
        #expect(await codex.switchTargets == ["codex-target"])
        // The re-read after switching must see the updated configuration.
        #expect(await codex.readActiveAccountIDs == ["codex-active", "codex-target"])

        let second = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(second.codexAutomaticSwitch == nil)
        #expect(await codex.switchCount == 1)
    }

    @Test("waits for an agent run rather than switching Codex under it")
    func holdsCodexSwitchDuringAnAgentRun() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let store = ConfigurationStore(path: fixture.configPath)
        let codex = CoordinatorCodexService(
            accountSnapshots: [
                codexAccounts(activeWeekly: 98, activeID: "codex-active"),
                codexAccounts(activeWeekly: 98, activeID: "codex-active"),
                codexAccounts(activeWeekly: 20, activeID: "codex-target"),
            ],
            configurationStore: store
        )
        let held = Held()
        let coordinator = fixture.coordinator(codex: codex, codexSwitchHeld: { held.value })

        let duringRun = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(duringRun.codexAutomaticSwitch == nil)
        #expect(duringRun.codexRecommendation?.accountID == "codex-target")
        #expect(await codex.switchCount == 0)

        // The run finishes, and the same recommendation must still be acted on: holding
        // must not have counted as an attempt.
        held.value = false
        let afterRun = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(afterRun.codexAutomaticSwitch?.outcome == .switched)
        #expect(await codex.switchTargets == ["codex-target"])
    }

    @Test("refuses a manual Codex switch while an agent run holds it")
    func refusesManualCodexSwitchDuringAnAgentRun() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let codex = CoordinatorCodexService(accounts: [])
        let coordinator = fixture.coordinator(codex: codex, codexSwitchHeld: { true })

        await #expect(throws: UsageWatchCoordinatorError.agentRunActive) {
            try await coordinator.switchCodex(accountID: "codex-target")
        }
        #expect(await codex.switchCount == 0)
    }

    @Test("automatically switches Codex once when the 5-hour limit is reached")
    func automaticallySwitchesCodexOnShortWindowLimit() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let store = ConfigurationStore(path: fixture.configPath)
        let codex = CoordinatorCodexService(
            accountSnapshots: [
                codexAccounts(activeWeekly: 30, activeShortWindow: 98, activeID: "codex-active"),
                codexAccounts(activeWeekly: 20, activeID: "codex-target"),
            ],
            configurationStore: store
        )
        let coordinator = fixture.coordinator(codex: codex)

        let first = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(first.codexAutomaticSwitch?.accountID == "codex-target")
        #expect(first.codexAutomaticSwitch?.outcome == .switched)
        #expect(first.codexRecommendation == nil)
        #expect(first.codexAllLimited == nil)
        #expect(try store.load().activeCodexAccountID == "codex-target")

        let second = try await coordinator.refresh(now: Date(), timeZone: .gmt)
        #expect(second.codexAutomaticSwitch == nil)
        #expect(await codex.switchCount == 1)
    }

    @Test("waits for an agent run before a 5-hour Codex switch")
    func holdsShortWindowCodexSwitchDuringAnAgentRun() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let codex = CoordinatorCodexService(
            accountSnapshots: [codexAccounts(activeWeekly: 30, activeShortWindow: 98, activeID: "codex-active")],
            configurationStore: ConfigurationStore(path: fixture.configPath)
        )
        let coordinator = fixture.coordinator(codex: codex, codexSwitchHeld: { true })

        let snapshot = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(snapshot.codexRecommendation?.triggeredWindows == [.shortWindow])
        #expect(snapshot.codexAutomaticSwitch == nil)
        #expect(snapshot.codexAllLimited == nil)
        #expect(await codex.switchCount == 0)
    }

    @Test("rotates back to the first Codex account once its 5-hour window resets")
    func rotatesCodexAcrossShortWindows() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let store = ConfigurationStore(path: fixture.configPath)
        let codex = CoordinatorCodexService(
            accountSnapshots: [
                // Each switch re-reads accounts, so every poll consumes a before and after.
                codexAccounts(activeWeekly: 30, activeShortWindow: 98, activeID: "codex-active"),
                codexAccounts(activeWeekly: 30, activeID: "codex-target"),
                codexAccounts(activeWeekly: 30, activeShortWindow: 98, activeID: "codex-target"),
                codexAccounts(activeWeekly: 30, activeID: "codex-active"),
            ],
            configurationStore: store
        )
        let coordinator = fixture.coordinator(codex: codex)

        _ = try await coordinator.refresh(now: Date(), timeZone: .gmt)
        _ = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(await codex.switchTargets == ["codex-target", "codex-active"])
        #expect(try store.load().activeCodexAccountID == "codex-active")
    }

    @Test("does not switch to a standby that is over its 5-hour threshold on a weekly trigger")
    func skipsStandbyOverShortWindowOnWeeklyTrigger() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let accounts = codexAccounts(activeWeekly: 98, activeID: "codex-active").map { account in
            account.isActive ? account : CodexAccountUsage(
                accountID: account.accountID,
                email: account.email,
                isActive: false,
                freshness: .fresh,
                shortWindow: .init(utilization: 99, resetsAt: nil),
                weekly: .init(utilization: 20, resetsAt: nil)
            )
        }
        let codex = CoordinatorCodexService(
            accountSnapshots: [accounts],
            configurationStore: ConfigurationStore(path: fixture.configPath)
        )
        let coordinator = fixture.coordinator(codex: codex)

        let snapshot = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(snapshot.codexRecommendation == nil)
        #expect(snapshot.codexAllLimited == CodexAllLimited(nextHeadroomAt: nil))
        #expect(await codex.switchCount == 0)
    }

    @Test("reports no headroom time while a standby cannot be read")
    func omitsHeadroomWhenAStandbyIsUnread() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let reset = Date(timeIntervalSince1970: 1_800_000_000)
        let accounts = [
            CodexAccountUsage(
                accountID: "codex-active",
                email: "codex-active@example.com",
                isActive: true,
                freshness: .fresh,
                shortWindow: .init(utilization: 99, resetsAt: reset),
                weekly: .init(utilization: 40, resetsAt: nil)
            ),
            CodexAccountUsage(
                accountID: "codex-target",
                email: "codex-target@example.com",
                isActive: false,
                freshness: .stale,
                shortWindow: .init(utilization: 10, resetsAt: nil),
                weekly: .init(utilization: 10, resetsAt: nil)
            ),
        ]
        let codex = CoordinatorCodexService(
            accountSnapshots: [accounts],
            configurationStore: ConfigurationStore(path: fixture.configPath)
        )
        let coordinator = fixture.coordinator(codex: codex)

        let snapshot = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(snapshot.codexAllLimited == CodexAllLimited(nextHeadroomAt: nil))
        #expect(await codex.switchCount == 0)
    }

    @Test("stays put and reports it when no Codex account has headroom")
    func reportsAllCodexAccountsLimited() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let shortReset = now.addingTimeInterval(2 * 3600)
        let weeklyReset = now.addingTimeInterval(3 * 86400)
        // The target has 5-hour room but is over its weekly threshold, so switching to it
        // would only trigger another switch.
        let accounts = [
            CodexAccountUsage(
                accountID: "codex-active",
                email: "codex-active@example.com",
                isActive: true,
                freshness: .fresh,
                shortWindow: .init(utilization: 99, resetsAt: shortReset),
                weekly: .init(utilization: 40, resetsAt: weeklyReset)
            ),
            CodexAccountUsage(
                accountID: "codex-target",
                email: "codex-target@example.com",
                isActive: false,
                freshness: .fresh,
                shortWindow: .init(utilization: 10, resetsAt: nil),
                weekly: .init(utilization: 98, resetsAt: weeklyReset)
            ),
        ]
        let codex = CoordinatorCodexService(
            accountSnapshots: [accounts],
            configurationStore: ConfigurationStore(path: fixture.configPath)
        )
        let coordinator = fixture.coordinator(codex: codex)

        let first = try await coordinator.refresh(now: now, timeZone: .gmt)
        let second = try await coordinator.refresh(now: now, timeZone: .gmt)

        #expect(first.codexRecommendation == nil)
        #expect(first.codexAutomaticSwitch == nil)
        #expect(first.codexAllLimited == CodexAllLimited(nextHeadroomAt: shortReset))
        #expect(second.codexAllLimited == CodexAllLimited(nextHeadroomAt: shortReset))
        #expect(await codex.switchCount == 0)
    }

    @Test("does not report all-limited while the active Codex account has room")
    func doesNotReportAllLimitedUnderThreshold() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let codex = CoordinatorCodexService(
            accountSnapshots: [codexAccounts(activeWeekly: 50, activeID: "codex-active")],
            configurationStore: ConfigurationStore(path: fixture.configPath)
        )
        let coordinator = fixture.coordinator(codex: codex)

        let snapshot = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(snapshot.codexAllLimited == nil)
        #expect(snapshot.codexRecommendation == nil)
    }

    @Test(
        "does not retry a failed automatic Codex switch",
        arguments: [
            (CodexAccountServiceError.credentialUnavailable, CodexAutomaticSwitchOutcome.reauthenticationRequired),
            (CodexAccountServiceError.identityMismatch, CodexAutomaticSwitchOutcome.paused),
        ]
    )
    func doesNotRetryFailedAutomaticCodexSwitch(
        error: CodexAccountServiceError,
        expected: CodexAutomaticSwitchOutcome
    ) async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let codex = CoordinatorCodexService(
            accountSnapshots: [codexAccounts(activeWeekly: 98, activeID: "codex-active")],
            configurationStore: ConfigurationStore(path: fixture.configPath),
            switchError: error
        )
        let coordinator = fixture.coordinator(codex: codex)

        let first = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(first.codexAutomaticSwitch?.outcome == expected)
        #expect(first.codexRecommendation?.accountID == "codex-target")

        let second = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(second.codexAutomaticSwitch == nil)
        #expect(await codex.switchCount == 1)
    }

    @Test("retries an automatic Codex switch after the recommendation clears")
    func resetsCodexAttemptWhenRecommendationClears() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let codex = CoordinatorCodexService(
            accountSnapshots: [
                codexAccounts(activeWeekly: 98, activeID: "codex-active"),
                codexAccounts(activeWeekly: 20, activeID: "codex-target"),
                codexAccounts(activeWeekly: 98, activeID: "codex-target"),
                codexAccounts(activeWeekly: 20, activeID: "codex-active"),
            ],
            configurationStore: ConfigurationStore(path: fixture.configPath)
        )
        let coordinator = fixture.coordinator(codex: codex)

        let first = try await coordinator.refresh(now: Date(), timeZone: .gmt)
        #expect(first.codexAutomaticSwitch?.accountID == "codex-target")

        let second = try await coordinator.refresh(now: Date(), timeZone: .gmt)
        #expect(second.codexAutomaticSwitch?.accountID == "codex-active")
        #expect(await codex.switchTargets == ["codex-target", "codex-active"])
    }

    @Test("resets a Codex credit for an enrolled profile")
    func resetsCodexCredit() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let codex = CoordinatorCodexService(accounts: [])
        let coordinator = UsageWatchCoordinator(
            configurationStore: ConfigurationStore(path: fixture.configPath),
            claude: CoordinatorClaudeService(accounts: []),
            codex: codex,
            history: CoordinatorHistoryService()
        )

        let outcome = try await coordinator.resetCodexCredit(accountID: "codex-target")

        #expect(outcome == .reset)
        #expect(await codex.resetProfiles.map(\.accountID) == ["codex-target"])
    }

    @Test("refuses to reset a Codex credit for an unknown account")
    func rejectsUnknownCodexReset() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let codex = CoordinatorCodexService(accounts: [])
        let coordinator = UsageWatchCoordinator(
            configurationStore: ConfigurationStore(path: fixture.configPath),
            claude: CoordinatorClaudeService(accounts: []),
            codex: codex,
            history: CoordinatorHistoryService()
        )

        await #expect(throws: UsageWatchCoordinatorError.accountNotEnrolled) {
            try await coordinator.resetCodexCredit(accountID: "nope")
        }
        #expect(await codex.resetProfiles.isEmpty)
    }

    @Test("captures the active Claude credential using the enrolled profiles")
    func capturesActiveClaudeCredential() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: []),
            switcher: switcher
        )

        let captured = try await coordinator.captureActiveClaudeCredential()

        #expect(captured)
        #expect(await switcher.captureProfiles == [["active", "target"]])
    }

    @Test("records a browser sign-in against the enrolled target")
    func recordsClaudeSignIn() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(
            claude: CoordinatorClaudeService(accounts: []),
            switcher: switcher
        )

        try await coordinator.noteClaudeSignIn(accountUUID: "TARGET", previousAccountUUID: "active")

        let signIns = await switcher.signIns
        #expect(signIns.map(\.to) == ["target"])
        #expect(signIns.map(\.from) == ["active"])
        await #expect(throws: UsageWatchCoordinatorError.accountNotEnrolled) {
            try await coordinator.noteClaudeSignIn(accountUUID: "nope", previousAccountUUID: nil)
        }
    }

    @Test("reauth hands the switcher the enrolled target, the outgoing account and the profiles, and signs in as that target")
    func reauthenticatesThroughSwitcher() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let switcher = CoordinatorClaudeSwitcher()
        let coordinator = fixture.coordinator(claude: CoordinatorClaudeService(accounts: []), switcher: switcher)
        let signedIn = SignedInProfiles()

        try await coordinator.reauthenticateClaude(accountUUID: "ACTIVE", previousAccountUUID: "active") { profile in
            await signedIn.append(profile.email)
        }

        let reauths = await switcher.reauths
        #expect(reauths.map(\.target) == ["active"])
        #expect(reauths.map(\.from) == ["active"])
        #expect(reauths.map(\.profiles) == [["active", "target"]])
        #expect(await signedIn.emails == ["active@example.com"])
    }

    @Test("end to end through the real switch service: an active reauth leaves vault and live agreeing, the account active, sessions told and a signed_in line")
    func reauthenticatesActiveAccountEndToEnd() async throws {
        let switching = try SwitchFixture()
        defer { switching.remove() }
        try await switching.prepare()
        let active = switching.active
        let profiles = [switching.active, switching.target].map {
            #"{"account_uuid":"\#($0.accountUUID)","email":"\#($0.email)","keychain_service":"\#($0.keychainService)"}"#
        }
        let fixture = try CoordinatorFixture(claudeProfilesJSON: "[\(profiles.joined(separator: ","))]")
        defer { fixture.remove() }
        let coordinator = fixture.coordinator(claude: CoordinatorClaudeService(accounts: []), switcher: switching.service)
        let shared = switching.shared
        let signedIn = SignedInProfiles()

        try await coordinator.reauthenticateClaude(accountUUID: active.accountUUID, previousAccountUUID: active.accountUUID) { profile in
            await signedIn.append(profile.email)
            // The Claude CLI writes the new login itself.
            await shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"fresh-access","refreshToken":"fresh-refresh","expiresAt":4102444800000,"scopes":["user:inference"]},"mcpOAuth":{"marker":"keep-shared"}}"#.utf8))
        }

        #expect(await signedIn.emails == [active.email])
        let live = try await switching.shared.read()
        let stored = try #require(try await switching.vault.load(accountUUID: active.accountUUID))
        #expect(try ClaudeCredentialDocuments.profileOAuth(in: stored) == ClaudeCredentialDocuments.sharedOAuth(in: live), "vault and live agree")
        #expect(try ClaudeCredentialDocuments.profileOAuth(in: stored).accessToken == "fresh-access")
        #expect(try ClaudeCredentialDocuments.activeAccountUUID(in: await switching.state.read()) == active.accountUUID, "the account stays active")
        #expect(switching.signal.signalCount == 1, "running sessions are told")
        let entry = try #require(try switching.log.entries().last)
        #expect(entry.fromAccountUUID == active.accountUUID)
        #expect(entry.toAccountUUID == active.accountUUID)
        #expect(entry.reason == "sign_in")
        #expect(entry.outcome == "signed_in")
    }

    @Test("reauth of an unknown account, or without a switcher, never starts the sign-in")
    func reauthRefusesBeforeSigningIn() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let switcher = CoordinatorClaudeSwitcher()
        let signedIn = SignedInProfiles()
        let coordinator = fixture.coordinator(claude: CoordinatorClaudeService(accounts: []), switcher: switcher)
        await #expect(throws: UsageWatchCoordinatorError.accountNotEnrolled) {
            try await coordinator.reauthenticateClaude(accountUUID: "nope", previousAccountUUID: nil) { await signedIn.append($0.email) }
        }
        let bare = fixture.coordinator(claude: CoordinatorClaudeService(accounts: []))
        await #expect(throws: UsageWatchCoordinatorError.accountNotEnrolled) {
            try await bare.reauthenticateClaude(accountUUID: "active", previousAccountUUID: "active") { await signedIn.append($0.email) }
        }
        #expect(await switcher.reauths.isEmpty)
        #expect(await signedIn.emails.isEmpty)
    }

    @Test("the live login check comes from the switcher, and reads as usable without one")
    func liveLoginUsableForwards() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let dead = fixture.coordinator(claude: CoordinatorClaudeService(accounts: []), switcher: CoordinatorClaudeSwitcher(liveUsable: false))
        #expect(!(await dead.claudeLiveLoginUsable(accountUUID: "acct-a")))
        let switcher = CoordinatorClaudeSwitcher(liveUsable: true)
        let fine = fixture.coordinator(claude: CoordinatorClaudeService(accounts: []), switcher: switcher)
        #expect(await fine.claudeLiveLoginUsable(accountUUID: "acct-b"))
        #expect(await switcher.liveChecks == ["acct-b"], "the named account is what gets checked")
        // Without a switcher there is no reauth to offer; main refused it for the active account.
        #expect(await fixture.coordinator(claude: CoordinatorClaudeService(accounts: [])).claudeLiveLoginUsable(accountUUID: "acct-a"))
    }

    @Test("reports no capture when Claude switching is not configured")
    func skipsCaptureWithoutSwitcher() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let coordinator = fixture.coordinator(claude: CoordinatorClaudeService(accounts: []))

        #expect(try await coordinator.captureActiveClaudeCredential() == false)
    }

    @Test("account refresh does not wait for a history scan")
    func accountRefreshDoesNotWaitForHistory() async throws {
        let fixture = try CoordinatorFixture()
        defer { fixture.remove() }
        let history = CoordinatorHistoryProbe()
        let coordinator = UsageWatchCoordinator(
            configurationStore: ConfigurationStore(path: fixture.configPath),
            claude: CoordinatorClaudeService(accounts: []),
            codex: CoordinatorCodexService(accounts: []),
            history: history
        )

        _ = try await coordinator.refresh(now: Date(), timeZone: .gmt)

        #expect(await history.refreshCount == 0)
    }
}

/// A hold an agent run can put on and take off between refreshes.
private final class Held: @unchecked Sendable {
    var value = true
}

private final class CoordinatorFixture {
    let directory: URL
    let configPath: URL
    let decisionLogPath: URL
    let blockNotesPath: URL
    let switchLogPath: URL
    let blockNotes: ClaudeBlockNotesFile
    let switchLog: ClaudeSwitchLog

    init(
        usageOnly: Bool = false,
        paidFallbackAccountUUID: String? = nil,
        claudeProfilesJSON: String = #"[{"account_uuid":"active","email":"active@example.com","keychain_service":"active"},{"account_uuid":"target","email":"target@example.com","keychain_service":"target"}]"#
    ) throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        configPath = directory.appending(path: "config.json")
        decisionLogPath = directory.appending(path: "claude-decision-log.jsonl")
        blockNotesPath = directory.appending(path: "claude-block-notes.jsonl")
        switchLogPath = directory.appending(path: "claude-switch-log.jsonl")
        blockNotes = ClaudeBlockNotesFile(path: blockNotesPath)
        switchLog = ClaudeSwitchLog(path: switchLogPath)
        let paidFallbackJSON = paidFallbackAccountUUID.map {
            #", "claude_paid_fallback_account_uuid":"\#($0)""#
        } ?? ""
        let configurationJSON = #"{"usage_only":\#(usageOnly),"threshold":97\#(paidFallbackJSON),"claude_profiles":\#(claudeProfilesJSON),"codex":{"active_account_id":"codex-active","thresholds":{"short_window":97,"weekly":97},"profiles":[{"account_id":"codex-active","email":"codex-active@example.com","plan":"pro"},{"account_id":"codex-target","email":"codex-target@example.com","plan":"pro"}]}}"#
        try Data(configurationJSON.utf8).write(to: configPath)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    func decisionEntries() throws -> [ClaudeDecisionLogEntry] {
        try ClaudeDecisionLog(path: decisionLogPath).entries()
    }

    func writeBlockNote(
        accountUUID: String,
        limitType: ClaudeLimitType = .fiveHour,
        resetsAt: Date,
        time: Date
    ) throws {
        try blockNotes.append(ClaudeBlockNote(
            time: time,
            accountUUID: accountUUID,
            limitType: limitType,
            resetsAt: resetsAt,
            resetsAtSource: .transcript
        ))
    }

    func writeSwitchLine(to accountUUID: String, outcome: String, time: Date) throws {
        try switchLog.append(ClaudeSwitchLogEntry(
            time: time,
            host: "test-host",
            fromAccountUUID: "other",
            fromEmail: "other@example.com",
            toAccountUUID: accountUUID,
            toEmail: "\(accountUUID)@example.com",
            reason: .manual,
            outcome: outcome,
            sessionsNotified: true
        ))
    }

    func coordinator(
        codex: CoordinatorCodexService,
        codexSwitchHeld: @escaping @Sendable () -> Bool = { false }
    ) -> UsageWatchCoordinator {
        UsageWatchCoordinator(
            configurationStore: ConfigurationStore(path: configPath),
            claude: CoordinatorClaudeService(accounts: []),
            codex: codex,
            history: CoordinatorHistoryService(),
            codexSwitchHeld: codexSwitchHeld
        )
    }

    func coordinator(
        claude: CoordinatorClaudeService,
        switcher: (any ClaudeAccountSwitching)? = nil
    ) -> UsageWatchCoordinator {
        UsageWatchCoordinator(
            configurationStore: ConfigurationStore(path: configPath),
            claude: claude,
            claudeSwitcher: switcher,
            codex: CoordinatorCodexService(accounts: []),
            history: CoordinatorHistoryService(),
            decisionLog: ClaudeDecisionLog(path: decisionLogPath),
            blockNotes: blockNotes,
            switchLog: switchLog
        )
    }
}

private actor CoordinatorClaudeService: ClaudeAccountServicing {
    private var accountSnapshots: [[ClaudeAccountUsage]]
    private(set) var readCount = 0

    init(accounts: [ClaudeAccountUsage]) {
        accountSnapshots = [accounts]
    }

    init(accountSnapshots: [[ClaudeAccountUsage]]) {
        self.accountSnapshots = accountSnapshots
    }

    func accounts(configuration: UsageWatchConfiguration, now: Date) -> [ClaudeAccountUsage] {
        readCount += 1
        if accountSnapshots.count > 1 { return accountSnapshots.removeFirst() }
        return accountSnapshots.first ?? []
    }
}

private actor SignedInProfiles {
    private(set) var emails: [String] = []
    func append(_ email: String) { emails.append(email) }
}

private actor CoordinatorClaudeSwitcher: ClaudeAccountSwitching {
    private let error: ClaudeSwitchError?
    private(set) var targets: [String] = []
    private(set) var reasons: [ClaudeSwitchReason] = []
    private(set) var captureProfiles: [[String]] = []
    private(set) var signIns: [(to: String, from: String?)] = []
    private(set) var reauths: [(target: String, from: String?, profiles: [String])] = []
    private let liveUsable: Bool

    init(error: ClaudeSwitchError? = nil, liveUsable: Bool = true) {
        self.error = error
        self.liveUsable = liveUsable
    }

    private(set) var liveChecks: [String] = []

    func liveLoginUsable(of accountUUID: String, now: Date) -> Bool {
        liveChecks.append(accountUUID)
        return liveUsable
    }

    func reauthenticate(
        _ target: ClaudeProfile,
        previousAccountUUID: String?,
        enrolledProfiles: [ClaudeProfile],
        now: Date,
        signIn: @Sendable () async throws -> Void
    ) async throws {
        reauths.append((target.accountUUID, previousAccountUUID, enrolledProfiles.map(\.accountUUID)))
        if let error { throw error }
        try await signIn()
    }

    func captureActiveCredential(enrolledProfiles: [ClaudeProfile]) throws -> Bool {
        captureProfiles.append(enrolledProfiles.map(\.accountUUID))
        if let error { throw error }
        return true
    }

    func recordSignIn(
        to target: ClaudeProfile,
        from previousAccountUUID: String?,
        enrolledProfiles: [ClaudeProfile],
        now: Date
    ) {
        signIns.append((target.accountUUID, previousAccountUUID))
    }

    func switchAccount(
        to target: ClaudeProfile,
        enrolledProfiles: [ClaudeProfile],
        reason: ClaudeSwitchReason,
        now: Date
    ) throws -> ClaudeSwitchResult {
        targets.append(target.accountUUID)
        reasons.append(reason)
        if let error { throw error }
        return .switched(accountUUID: target.accountUUID, email: target.email)
    }
}

/// A full account, a broken vault copy with the emptiest cached numbers (listed before the other
/// account, so only its freshness can rule it out), and one other account with room.
private func brokenCopySnapshot(active: String, other: String) -> [ClaudeAccountUsage] {
    let rows: [(uuid: String, fiveHour: Double, freshness: UsageFreshness)] = [
        ("active", 99, .fresh),
        ("broken", 0, .malformed),
        (other, 50, .fresh),
    ]
    return rows.map { row in
        ClaudeAccountUsage(
            accountUUID: row.uuid,
            email: "\(row.uuid)@example.com",
            isActive: row.uuid == active,
            freshness: row.freshness,
            fiveHour: .init(utilization: row.fiveHour, resetsAt: nil),
            weekly: .init(utilization: 10, resetsAt: nil),
            fable: nil
        )
    }
}

private func claudeAccounts(
    activeFiveHour: Double,
    targetFiveHour: Double = 10
) -> [ClaudeAccountUsage] {
    [
        ClaudeAccountUsage(
            accountUUID: "active",
            email: "active@example.com",
            isActive: true,
            freshness: .fresh,
            fiveHour: .init(utilization: activeFiveHour, resetsAt: nil),
            weekly: .init(utilization: 50, resetsAt: nil),
            fable: nil
        ),
        ClaudeAccountUsage(
            accountUUID: "target",
            email: "target@example.com",
            isActive: false,
            freshness: .fresh,
            fiveHour: .init(utilization: targetFiveHour, resetsAt: nil),
            weekly: .init(utilization: 40, resetsAt: nil),
            fable: nil
        ),
    ]
}

/// The same two accounts, with whichever one the test names holding the live login.
private func claudeAccounts(activeUUID: String) -> [ClaudeAccountUsage] {
    claudeAccounts(activeFiveHour: 20).map {
        ClaudeAccountUsage(
            accountUUID: $0.accountUUID,
            email: $0.email,
            isActive: $0.accountUUID == activeUUID,
            freshness: $0.freshness,
            fiveHour: $0.fiveHour,
            weekly: $0.weekly,
            fable: $0.fable
        )
    }
}

private func coordinatorAccount(
    uuid: String,
    active: Bool = false,
    fiveHour: Double?,
    weekly: Double?,
    fable: Double? = nil,
    weeklyReset: Date? = nil
) -> ClaudeAccountUsage {
    ClaudeAccountUsage(
        accountUUID: uuid,
        email: "\(uuid)@example.com",
        isActive: active,
        freshness: .fresh,
        fiveHour: fiveHour.map { .init(utilization: $0, resetsAt: nil) },
        weekly: weekly.map { .init(utilization: $0, resetsAt: weeklyReset) },
        fable: fable.map { .init(utilization: $0, resetsAt: nil) }
    )
}

private actor CoordinatorCodexService: CodexAccountServicing {
    private var accountSnapshots: [[CodexAccountUsage]]
    private let switchError: (any Error)?
    private let configurationStore: ConfigurationStore?
    private(set) var switchCount = 0
    private(set) var switchTargets: [String] = []
    private(set) var readActiveAccountIDs: [String?] = []
    private(set) var resetProfiles: [CodexProfile] = []

    init(accounts: [CodexAccountUsage]) {
        accountSnapshots = [accounts]
        switchError = nil
        configurationStore = nil
    }

    /// Serves `accountSnapshots` in order (the last one repeats). A successful switch writes
    /// the target into `configurationStore`, exactly like the real service.
    init(
        accountSnapshots: [[CodexAccountUsage]],
        configurationStore: ConfigurationStore,
        switchError: (any Error)? = nil
    ) {
        self.accountSnapshots = accountSnapshots
        self.configurationStore = configurationStore
        self.switchError = switchError
    }

    func accounts(configuration: UsageWatchConfiguration, now: Date) -> [CodexAccountUsage] {
        readActiveAccountIDs.append(configuration.activeCodexAccountID)
        let current = accountSnapshots.first ?? []
        if accountSnapshots.count > 1 {
            accountSnapshots.removeFirst()
        }
        return current
    }

    func switchCodex(to target: CodexProfile, configuration: UsageWatchConfiguration) throws {
        switchCount += 1
        switchTargets.append(target.accountID)
        if let switchError {
            throw switchError
        }
        try configurationStore?.update(.init(activeCodexAccountID: .set(target.accountID)))
    }

    func resetCredit(
        profile: CodexProfile,
        configuration: UsageWatchConfiguration
    ) -> CodexResetCreditOutcome {
        resetProfiles.append(profile)
        return .reset
    }
}

private struct CoordinatorHistoryService: UsageHistoryRefreshing {
    func refresh(now: Date, timeZone: TimeZone) async throws -> UsageHistorySummary {
        UsageHistorySummary(
            totalCostUSD: 0,
            sessions: 0,
            unpricedRecords: 0,
            totals: .init(),
            cacheSavingsUSD: 0
        )
    }
}

private actor CoordinatorHistoryProbe: UsageHistoryRefreshing {
    private(set) var refreshCount = 0

    func refresh(now: Date, timeZone: TimeZone) async throws -> UsageHistorySummary {
        refreshCount += 1
        return UsageHistorySummary(
            totalCostUSD: 0,
            sessions: 0,
            unpricedRecords: 0,
            totals: .init(),
            cacheSavingsUSD: 0
        )
    }
}

private extension TimeZone {
    static let gmt = TimeZone(secondsFromGMT: 0)!
}

/// Two Codex accounts where `activeID` is active. The other account is a fresh standby at 20%.
private func codexAccounts(
    activeWeekly: Double,
    activeShortWindow: Double = 10,
    activeID: String
) -> [CodexAccountUsage] {
    ["codex-active", "codex-target"].map { id in
        let isActive = id == activeID
        return CodexAccountUsage(
            accountID: id,
            email: "\(id)@example.com",
            isActive: isActive,
            freshness: .fresh,
            shortWindow: .init(utilization: isActive ? activeShortWindow : 20, resetsAt: nil),
            weekly: .init(utilization: isActive ? activeWeekly : 20, resetsAt: nil)
        )
    }
}
