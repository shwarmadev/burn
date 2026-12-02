// The parts burn-control adds around Control's unchanged code: the request queue, the
// command line, account matching and the status text. The runner itself is never built
// here, because it reaches the real Keychain.
import Foundation
import Testing
import UsageWatchCore
import UsageWatchModels
@testable import BurnControl

private func scratch() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "burn-control-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct QueueTests {
    @Test func submitClaimAnswerTake() throws {
        let queue = ControlQueue(directory: try scratch())
        // Whole seconds: the files store ISO 8601 dates, which drop fractions.
        let request = ControlRequest(action: .switchCodex, account: "a@b.c", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        try queue.submit(request)
        let claimed = queue.claim()
        #expect(claimed == [request])
        #expect(queue.claim().isEmpty, "a request is handed out once")
        #expect(queue.orphans() == [request], "claimed and unanswered")
        #expect(queue.takeResponse(id: request.id) == nil)
        try queue.answer(ControlResponse(id: request.id, ok: true, message: "done"))
        #expect(queue.orphans().isEmpty)
        #expect(queue.takeResponse(id: request.id) == ControlResponse(id: request.id, ok: true, message: "done"))
        #expect(queue.takeResponse(id: request.id) == nil, "reading the answer removes it")
    }

    @Test func withdrawBeforeClaimStopsItRunning() throws {
        let queue = ControlQueue(directory: try scratch())
        let request = ControlRequest(action: .refresh)
        try queue.submit(request)
        #expect(queue.withdraw(id: request.id))
        #expect(queue.claim().isEmpty)
    }

    @Test func withdrawAfterClaimSaysItWasTaken() throws {
        let queue = ControlQueue(directory: try scratch())
        let request = ControlRequest(action: .refresh)
        try queue.submit(request)
        _ = queue.claim()
        #expect(!queue.withdraw(id: request.id))
    }

    @Test func claimsOldestFirst() throws {
        let queue = ControlQueue(directory: try scratch())
        let now = Date()
        let later = ControlRequest(action: .refresh, createdAt: now)
        let earlier = ControlRequest(action: .prepareClaude, createdAt: now.addingTimeInterval(-10))
        try queue.submit(later)
        try queue.submit(earlier)
        #expect(queue.claim().map(\.id) == [earlier.id, later.id])
    }

    @Test func unreadableRequestIsDropped() throws {
        let directory = try scratch()
        let queue = ControlQueue(directory: directory)
        try queue.prepare()
        try Data("not json".utf8).write(to: directory.appending(path: "requests/bad.json"))
        #expect(queue.claim().isEmpty)
        #expect(queue.orphans().isEmpty)
    }

    @Test func foldersArePrivate() throws {
        let directory = try scratch().appending(path: "control")
        try ControlQueue(directory: directory).prepare()
        for folder in ["", "requests", "claimed", "responses", "signin"] {
            let attributes = try FileManager.default.attributesOfItem(atPath: directory.appending(path: folder).path)
            #expect((attributes[.posixPermissions] as? Int) == 0o700, "\(folder)")
        }
    }

    @Test func expiry() {
        let now = Date()
        #expect(!ControlQueue.isExpired(ControlRequest(action: .refresh, createdAt: now.addingTimeInterval(-34)), now: now))
        #expect(ControlQueue.isExpired(ControlRequest(action: .refresh, createdAt: now.addingTimeInterval(-36)), now: now))
    }

    @Test func requestRoundTrips() throws {
        let request = ControlRequest(action: .usageOnly, enabled: true, createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        let data = try JSONEncoder.control.encode(request)
        #expect(try JSONDecoder.control.decode(ControlRequest.self, from: data) == request)
    }

    @Test func pasteCodeIsOnTheWireOnlyWhenAsked() throws {
        let createdAt = Date(timeIntervalSince1970: 1_800_000_000)
        let plain = String(decoding: try JSONEncoder.control.encode(ControlRequest(action: .reauthClaude, account: "a@example.com", createdAt: createdAt)), as: UTF8.self)
        #expect(!plain.contains("pasteCode"), "an older service reads today's requests unchanged")
        let asked = ControlRequest(action: .reauthClaude, account: "a@example.com", createdAt: createdAt, pasteCode: true)
        let data = try JSONEncoder.control.encode(asked)
        #expect(String(decoding: data, as: UTF8.self).contains(#""pasteCode" : true"#))
        #expect(try JSONDecoder.control.decode(ControlRequest.self, from: data) == asked)
    }
}

@Suite struct CommandLineTests {
    func parse(_ line: String) throws -> ControlRequest? {
        try ControlCommandLine.request(from: line.split(separator: " ").map(String.init))
    }

    @Test func requests() throws {
        #expect(try parse("switch claude a@b.c")?.action == .switchClaude)
        #expect(try parse("switch codex acct-1")?.account == "acct-1")
        #expect(try parse("reauth codex a@b.c")?.action == .reauthCodex)
        #expect(try parse("reauth claude a@b.c")?.action == .reauthClaude)
        #expect(try parse("add claude")?.action == .addClaude)
        #expect(try parse("add codex")?.action == .addCodex)
        #expect(try parse("reset codex a@b.c")?.action == .resetCodex)
        #expect(try parse("usage-only on")?.enabled == true)
        #expect(try parse("usage-only off")?.enabled == false)
        for command in ["prepare-claude", "recheck-codex-sessions", "update-host", "refresh"] {
            #expect(try parse(command)?.action.rawValue == command)
        }
    }

    @Test func notRequests() throws {
        #expect(try parse("run") == nil)
        #expect(try parse("status") == nil)
        #expect(try parse("authorize") == nil)
        #expect(try ControlCommandLine.request(from: []) == nil)
    }

    @Test(arguments: [
        "switch claude", "switch gemini a@b.c", "switch claude a b", "reauth codex",
        "add", "add claude extra", "reset claude a@b.c", "reset codex",
        "usage-only", "usage-only maybe", "refresh now", "prepare-claude x",
    ])
    func badArguments(_ line: String) {
        #expect(throws: ControlCommandLine.UsageError.self) { try parse(line) }
    }

    @Test func timeouts() {
        #expect(ControlAction.addCodex.answerTimeout == 15 * 60)
        #expect(ControlAction.switchCodex.answerTimeout == 5 * 60)
        #expect(ControlAction.allCases.filter(\.needsAccount).count == 5)
    }
}

@Suite @MainActor struct AccountMatchTests {
    let claude = [
        ClaudeProfile(accountUUID: "UUID-1", email: "one@example.com", keychainService: "s1"),
        ClaudeProfile(accountUUID: "uuid-2", email: "two@example.com", keychainService: "s2"),
    ]
    let codex = [
        CodexProfile(accountID: "acct-a", email: "shared@example.com", plan: "pro"),
        CodexProfile(accountID: "acct-b", email: "shared@example.com", plan: "team"),
        CodexProfile(accountID: "acct-c", email: "solo@example.com", plan: "pro"),
    ]

    @Test func claudeByEmailOrUUIDIgnoringCase() throws {
        #expect(try ControlDaemon.claudeProfile("ONE@example.com", in: claude).accountUUID == "UUID-1")
        #expect(try ControlDaemon.claudeProfile("uuid-1", in: claude).email == "one@example.com")
        #expect(throws: ControlDaemon.Selection.self) { try ControlDaemon.claudeProfile("three@example.com", in: claude) }
        #expect(throws: ControlDaemon.Selection.self) { try ControlDaemon.claudeProfile(nil, in: claude) }
        #expect(throws: ControlDaemon.Selection.self) { try ControlDaemon.claudeProfile("", in: claude) }
    }

    @Test func codexSharedEmailNeedsTheID() throws {
        #expect(throws: ControlDaemon.Selection.self) { try ControlDaemon.codexProfile("shared@example.com", in: codex) }
        #expect(try ControlDaemon.codexProfile("acct-b", in: codex).plan == "team")
        #expect(try ControlDaemon.codexProfile("SOLO@example.com", in: codex).accountID == "acct-c")
        #expect(throws: ControlDaemon.Selection.self) { try ControlDaemon.codexProfile("ACCT-A", in: codex) }
    }
}

@Suite struct StatusTextTests {
    @Test func render() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let status = ControlStatus(
            state: "watching", message: nil, usageOnly: false, authorization: "ready",
            isSwitching: false, busy: false, restartStatus: nil, codexSessions: nil, claudeHook: "installed",
            claudeBlockedUntil: ["u2": now.addingTimeInterval(90 * 60)],
            polledAt: now.addingTimeInterval(-180),
            claudeAccounts: [
                ClaudeAccountUsage(accountUUID: "u1", email: "one@example.com", isActive: true, freshness: .fresh,
                                   fiveHour: UsageWindow(utilization: 42.4, resetsAt: nil), weekly: UsageWindow(utilization: 80, resetsAt: nil), fable: nil),
                ClaudeAccountUsage(accountUUID: "u2", email: "two@example.com", isActive: false, freshness: .stale,
                                   fiveHour: nil, weekly: UsageWindow(utilization: 100, resetsAt: nil), fable: nil),
            ],
            codexAccounts: [
                CodexAccountUsage(accountID: "acct-a", email: "c@example.com", isActive: true, freshness: .fresh,
                                  shortWindow: UsageWindow(utilization: 5, resetsAt: nil), weekly: UsageWindow(utilization: 10, resetsAt: nil),
                                  availableResetCredits: 2, issue: nil),
            ]
        )
        let text = StatusText.render(status, now: now)
        #expect(text.contains("State: watching"))
        #expect(text.contains("Polled: 3m ago"))
        #expect(!text.contains("Keychain"))
        #expect(text.contains("* one@example.com  5h 42%  week 80%"))
        #expect(text.contains("  two@example.com  5h ?  week 100%  stale  blocked 1h 30m more"))
        #expect(text.contains("* c@example.com [acct-a]  5h 5%  week 10%  2 resets"))
    }

    @Test func age() {
        let now = Date()
        #expect(StatusText.age(now.addingTimeInterval(-59), now: now) == "0m")
        #expect(StatusText.age(now.addingTimeInterval(-3_660), now: now) == "1h 1m")
        #expect(StatusText.age(now.addingTimeInterval(-90_000), now: now) == "1d 1h")
        #expect(StatusText.age(now.addingTimeInterval(60), now: now) == "0m")
    }
}

@Suite @MainActor struct LiveIdentityMessageTests {
    @Test func addAndReauth() {
        #expect(ControlRunner.safeMessage(for: ClaudeSwitchError.liveIdentityUnverified)
            == "Couldn't confirm which Claude account is signed in. Try again in a moment.")
    }

    @Test func failedSignInSaysWhetherThePreviousLoginIsBack() {
        #expect(ControlRunner.safeMessage(for: ProviderAuthenticatorError.identityMismatch)
            == "Sign-in used a different account than requested. Your previous sign-in was kept. Retry with the requested email.")
        #expect(ControlRunner.safeMessage(for: ClaudeSwitchError.previousLoginNotRestored)
            == "Sign-in did not finish as asked, and Claude is now signed in to another account. Your previous sign-in could not be put back. Check `burn-control status`.")
    }

    @Test func statusAndEmail() {
        let event = ClaudeAutomaticSwitchEvent(accountUUID: "u1", email: "one@example.com", outcome: .failed, identityUnverified: true)
        #expect(ControlRunner.claudeSwitchMessage(event)
            == "Couldn't confirm which Claude account is signed in. Burn will try again on the next check.")
        let other = ClaudeAutomaticSwitchEvent(accountUUID: "u1", email: "one@example.com", outcome: .failed)
        #expect(ControlRunner.claudeSwitchMessage(other) == "Claude could not switch safely. No retry was attempted.")
    }
}

@Suite struct CardRuleTests {
    func claude(active: Bool = false, freshness: UsageFreshness = .fresh) -> ClaudeAccountUsage {
        ClaudeAccountUsage(accountUUID: "u", email: "e", isActive: active, freshness: freshness, fiveHour: nil, weekly: nil, fable: nil)
    }

    func codex(active: Bool = false, freshness: UsageFreshness = .fresh, credits: Int? = nil) -> CodexAccountUsage {
        CodexAccountUsage(accountID: "a", email: "e", isActive: active, freshness: freshness, shortWindow: nil, weekly: nil, availableResetCredits: credits)
    }

    @Test func claudeCard() {
        #expect(ControlCardRules.claude(claude(), status: .ready, usageOnly: false) == .switchAccount)
        // A standby card ignores the live login's health entirely.
        #expect(ControlCardRules.claude(claude(), status: .ready, usageOnly: false, liveLoginUsable: false) == .switchAccount)
        #expect(ControlCardRules.claude(claude(), status: .migrated, usageOnly: false) == .switchAccount)
        #expect(ControlCardRules.claude(claude(), status: .ready, usageOnly: true) == nil)
        #expect(ControlCardRules.claude(claude(active: true), status: .ready, usageOnly: false) == nil)
        #expect(ControlCardRules.claude(claude(active: true), status: .reauthenticationRequired, usageOnly: false) == nil)
        #expect(ControlCardRules.claude(claude(), status: .reauthenticationRequired, usageOnly: false) == .reauthenticate)
        #expect(ControlCardRules.claude(claude(), status: .invalidCredential, usageOnly: true) == .reauthenticate)
        #expect(ControlCardRules.claude(claude(freshness: .rejected), status: .ready, usageOnly: false) == .reauthenticate)
        #expect(ControlCardRules.claude(claude(freshness: .rejected), status: nil, usageOnly: false) == .reauthenticate)
        #expect(ControlCardRules.claude(claude(freshness: .rejected), status: .busy, usageOnly: false) == nil)
        for status: ClaudeCredentialMigrationStatus? in [.busy, .migrationRequired, nil] {
            #expect(ControlCardRules.claude(claude(), status: status, usageOnly: false) == nil)
        }
    }

    /// The active account offers Reauth only when its live login is already unusable: the
    /// server refused it, or Burn cannot read a usable token from it. Its vault status and
    /// usage-only mode don't matter, since reauth keeps it active.
    @Test func claudeCardActive() {
        #expect(ControlCardRules.claude(claude(active: true), status: .ready, usageOnly: false, liveLoginUsable: true) == nil)
        #expect(ControlCardRules.claude(claude(active: true, freshness: .stale), status: .ready, usageOnly: false, liveLoginUsable: true) == nil)
        #expect(ControlCardRules.claude(claude(active: true), status: .reauthenticationRequired, usageOnly: false, liveLoginUsable: true) == nil)
        #expect(ControlCardRules.claude(claude(active: true, freshness: .rejected), status: .ready, usageOnly: false, liveLoginUsable: true) == .reauthenticate)
        #expect(ControlCardRules.claude(claude(active: true, freshness: .rejected), status: nil, usageOnly: true, liveLoginUsable: true) == .reauthenticate)
        #expect(ControlCardRules.claude(claude(active: true, freshness: .stale), status: .ready, usageOnly: false, liveLoginUsable: false) == .reauthenticate)
        #expect(ControlCardRules.claude(claude(active: true), status: .busy, usageOnly: true, liveLoginUsable: false) == .reauthenticate)
    }

    @Test func codexCard() {
        #expect(ControlCardRules.codex(codex(), usageOnly: false) == .switchAccount)
        #expect(ControlCardRules.codex(codex(active: true), usageOnly: false) == nil)
        #expect(ControlCardRules.codex(codex(), usageOnly: true) == nil)
        #expect(ControlCardRules.codex(codex(freshness: .stale), usageOnly: true) == .reauthenticate)
        #expect(ControlCardRules.codex(codex(active: true, freshness: .rejected), usageOnly: false) == .reauthenticate)
    }

    /// A too-soon reset is fixed by waiting for the next poll, so the message never points at
    /// a sign-in or reauth the card would refuse anyway.
    @MainActor @Test func codexTooSoonResetSaysWait() {
        let message = ControlRunner.safeMessage(for: CodexResetError.accessTokenExpiresSoon)
        #expect(message.contains("expires within 10 minutes"))
        #expect(message.contains("no reset was sent"))
        #expect(message.contains("next poll renews it"))
        #expect(message.contains("Try again"))
        for hint in ["reauth", "sign", "log in", "login", "authenticat"] {
            #expect(!message.lowercased().contains(hint), "\(hint)")
        }
    }

    @Test func codexReset() {
        #expect(ControlCardRules.codexResetOffered(codex(credits: 1)))
        #expect(!ControlCardRules.codexResetOffered(codex(credits: 0)))
        #expect(!ControlCardRules.codexResetOffered(codex(credits: nil)))
        #expect(!ControlCardRules.codexResetOffered(codex(freshness: .stale, credits: 2)))
    }

    @Test func refusals() {
        #expect(ControlCardRules.refusal(asked: .switchAccount, offered: .reauthenticate, isActive: false, usageOnly: false).contains("reauth"))
        #expect(ControlCardRules.refusal(asked: .reauthenticate, offered: .switchAccount, isActive: false, usageOnly: false).contains("switch"))
        #expect(ControlCardRules.refusal(asked: .switchAccount, offered: nil, isActive: true, usageOnly: false).contains("already active"))
        #expect(ControlCardRules.refusal(asked: .switchAccount, offered: nil, isActive: false, usageOnly: true).contains("Usage-only"))
        #expect(ControlCardRules.refusal(asked: .reauthenticate, offered: nil, isActive: true, usageOnly: false)
            == "That account is active and its sign-in still works. Reauth is only for a sign-in that stopped working.")
        #expect(ControlCardRules.refusal(asked: .reauthenticate, offered: nil, isActive: false, usageOnly: false).hasPrefix("Control would not offer"))
    }
}

@Suite struct LeftoverTests {
    @Test func orphanAnsweredThenCleared() throws {
        let directory = try scratch()
        let queue = ControlQueue(directory: directory)
        let request = ControlRequest(action: .addCodex, createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        try queue.submit(request)
        _ = queue.claim()
        try Data("junk".utf8).write(to: directory.appending(path: "claimed/junk.json"))
        #expect(queue.orphans() == [request], "the unreadable file is not an orphan")
        try queue.answer(ControlResponse(id: request.id, ok: false, message: "stopped"))
        queue.removeLeftovers(now: Date())
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "claimed").path).isEmpty)
        #expect(queue.takeResponse(id: request.id)?.message == "stopped", "a fresh answer is kept")
    }

    @Test func oldAnswersRemoved() throws {
        let queue = ControlQueue(directory: try scratch())
        try queue.prepare()
        try queue.answer(ControlResponse(id: "old", ok: true, message: "x"))
        queue.removeLeftovers(now: Date().addingTimeInterval(2 * 24 * 60 * 60))
        #expect(queue.takeResponse(id: "old") == nil)
    }

    @Test func signInLeftoversRemoved() throws {
        let directory = try scratch()
        let queue = ControlQueue(directory: directory)
        try queue.prepare()
        let leftover = directory.appending(path: "signin/\(UUID().uuidString).url")
        try Data("https://claude.example/x".utf8).write(to: leftover)
        #expect(mkfifo(directory.appending(path: "signin/\(UUID().uuidString).code").path, 0o600) == 0)
        queue.removeLeftovers(now: Date())
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "signin").path).isEmpty)
    }
}
