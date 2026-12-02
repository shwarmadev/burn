// What burn-control asks the notifier to show when a Claude login is refused, and when it
// stays quiet. Invented accounts and a scratch folder only; nothing is posted for real.
import Foundation
import Testing
import UsageWatchCore
import UsageWatchModels
@testable import BurnControl

@MainActor
struct SignInAlertsTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "burn-sign-in-\(UUID().uuidString)", directoryHint: .isDirectory)
    var file: URL { directory.appending(path: "sign-in-alerts.json") }

    static let a = "00000000-0000-4000-8000-00000000000a"
    static let b = "00000000-0000-4000-8000-00000000000b"

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    final class Recorder {
        var notices: [SignInNotice] = []
    }

    func makeAlerts(_ recorder: Recorder, file: URL? = nil) -> SignInAlerts {
        SignInAlerts(file: file ?? self.file) { recorder.notices.append($0) }
    }

    static func account(_ uuid: String, _ email: String, _ freshness: UsageFreshness, active: Bool = false) -> ClaudeAccountUsage {
        ClaudeAccountUsage(accountUUID: uuid, email: email, isActive: active, freshness: freshness, fiveHour: nil, weekly: nil, fable: nil)
    }

    static func notice(_ email: String) -> SignInNotice {
        SignInNotice(title: "Claude sign-in needed", body: "\(email) was signed out. Run: burn-control reauth claude \(email)")
    }

    static func noStatus(_: String) -> ClaudeCredentialMigrationStatus? { nil }

    /// Each check is a newer poll unless a test says otherwise.
    static var tick = 0.0
    static func nextPoll() -> Date {
        tick += 1
        return Date(timeIntervalSince1970: tick)
    }

    func saved() throws -> [String] {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        return try #require(object?["notifiedClaudeAccounts"] as? [String])
    }

    @Test func firstRunNotifiesOnceForRefusedAccount() throws {
        let recorder = Recorder()
        let alerts = makeAlerts(recorder)
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .rejected), Self.account(Self.b, "b@example.com", .fresh)], status: Self.noStatus)
        #expect(recorder.notices == [Self.notice("a@example.com")])
        #expect(try saved() == [Self.a])
        try FileManager.default.removeItem(at: directory)
    }

    @Test func sameStateDoesNotRepeat() throws {
        let recorder = Recorder()
        let alerts = makeAlerts(recorder)
        let accounts = [Self.account(Self.a, "a@example.com", .rejected)]
        alerts.check(polledAt: Self.nextPoll(), accounts: accounts, status: Self.noStatus)
        alerts.check(polledAt: Self.nextPoll(), accounts: accounts, status: Self.noStatus)
        #expect(recorder.notices.count == 1)
        try FileManager.default.removeItem(at: directory)
    }

    @Test func restartDoesNotRepeat() throws {
        let accounts = [Self.account(Self.a, "a@example.com", .rejected)]
        let first = Recorder()
        makeAlerts(first).check(polledAt: Self.nextPoll(), accounts: accounts, status: Self.noStatus)
        let second = Recorder()
        makeAlerts(second).check(polledAt: Self.nextPoll(), accounts: accounts, status: Self.noStatus)
        #expect(first.notices.count == 1)
        #expect(second.notices.isEmpty)
        try FileManager.default.removeItem(at: directory)
    }

    @Test func credentialStatusesCountAsRefused() throws {
        let recorder = Recorder()
        let statuses: [String: ClaudeCredentialMigrationStatus] = [Self.a: .reauthenticationRequired, Self.b: .invalidCredential]
        makeAlerts(recorder).check(
            polledAt: Self.nextPoll(),
            accounts: [Self.account(Self.a, "a@example.com", .fresh), Self.account(Self.b, "b@example.com", .stale)],
            status: { statuses[$0] }
        )
        #expect(recorder.notices == [Self.notice("a@example.com"), Self.notice("b@example.com")])
        try FileManager.default.removeItem(at: directory)
    }

    @Test func flappingToStaleDoesNotRepeat() throws {
        let recorder = Recorder()
        let alerts = makeAlerts(recorder)
        for freshness: UsageFreshness in [.rejected, .stale, .unavailable, .rejected] {
            alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", freshness)], status: Self.noStatus)
        }
        #expect(recorder.notices.count == 1)
        try FileManager.default.removeItem(at: directory)
    }

    @Test func usableAgainThenRefusedNotifiesAgain() throws {
        let recorder = Recorder()
        let alerts = makeAlerts(recorder)
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .rejected)], status: Self.noStatus)
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .fresh)], status: { _ in .ready })
        #expect(try saved() == [])
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .rejected)], status: { _ in .ready })
        #expect(recorder.notices == [Self.notice("a@example.com"), Self.notice("a@example.com")])
        try FileManager.default.removeItem(at: directory)
    }

    /// Fresh usage alone is not usable while the credential status still says refused.
    @Test func freshWithRefusedStatusStaysNotified() throws {
        let recorder = Recorder()
        let alerts = makeAlerts(recorder)
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .rejected)], status: Self.noStatus)
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .fresh)], status: { _ in .reauthenticationRequired })
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .rejected)], status: Self.noStatus)
        #expect(recorder.notices.count == 1)
        try FileManager.default.removeItem(at: directory)
    }

    @Test func otherStatesAreNotRefused() throws {
        let recorder = Recorder()
        let alerts = makeAlerts(recorder)
        for freshness: UsageFreshness in [.fresh, .stale, .unavailable, .malformed] {
            for status: ClaudeCredentialMigrationStatus? in [nil, .ready, .migrated, .busy, .migrationRequired] {
                alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", freshness)], status: { _ in status })
            }
        }
        #expect(recorder.notices.isEmpty)
        try FileManager.default.removeItem(at: directory)
    }

    @Test func corruptFileReadsAsEmpty() throws {
        try Data("not json".utf8).write(to: file)
        let recorder = Recorder()
        makeAlerts(recorder).check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .rejected)], status: Self.noStatus)
        #expect(recorder.notices.count == 1)
        #expect(try saved() == [Self.a])
        try FileManager.default.removeItem(at: directory)
    }

    @Test func writeFailureStillNotifiesOnce() throws {
        // A plain file where the folder should be, so the state file can never be written.
        let blocker = directory.appending(path: "blocker")
        try Data().write(to: blocker)
        let recorder = Recorder()
        let alerts = makeAlerts(recorder, file: blocker.appending(path: "sign-in-alerts.json"))
        let accounts = [Self.account(Self.a, "a@example.com", .rejected)]
        alerts.check(polledAt: Self.nextPoll(), accounts: accounts, status: Self.noStatus)
        alerts.check(polledAt: Self.nextPoll(), accounts: accounts, status: Self.noStatus)
        #expect(recorder.notices.count == 1)
        try FileManager.default.removeItem(at: directory)
    }

    /// The notice names `burn-control reauth claude`, so it only fires when that command would be
    /// accepted: not while the saved login is busy or not yet prepared.
    @Test func onlyAccountsReauthCanFixAreNotified() throws {
        let recorder = Recorder()
        let alerts = makeAlerts(recorder)
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .rejected)], status: { _ in .busy })
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .rejected)], status: { _ in .migrationRequired })
        #expect(recorder.notices.isEmpty)
        // Once it is standby with a prepared login, the command works and the notice fires.
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .rejected)], status: { _ in .ready })
        #expect(recorder.notices == [Self.notice("a@example.com")])
        try FileManager.default.removeItem(at: directory)
    }

    /// Reauth accepts an active account whose sign-in stopped working, so a refused active
    /// account is notified too, once.
    @Test func refusedActiveAccountIsNotified() throws {
        let recorder = Recorder()
        let alerts = makeAlerts(recorder)
        let accounts = [Self.account(Self.a, "a@example.com", .rejected, active: true)]
        alerts.check(polledAt: Self.nextPoll(), accounts: accounts, status: { _ in .reauthenticationRequired })
        alerts.check(polledAt: Self.nextPoll(), accounts: accounts, status: { _ in .reauthenticationRequired })
        #expect(recorder.notices == [Self.notice("a@example.com")])
        try FileManager.default.removeItem(at: directory)
    }

    /// A refused account that becomes active is not "usable" yet: no re-arm, no repeat.
    @Test func becomingActiveDoesNotRearm() throws {
        let recorder = Recorder()
        let alerts = makeAlerts(recorder)
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .rejected)], status: Self.noStatus)
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .rejected, active: true)], status: Self.noStatus)
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .rejected)], status: Self.noStatus)
        #expect(recorder.notices.count == 1)
        try FileManager.default.removeItem(at: directory)
    }

    /// A write that failed is retried on the next check, so a restart after the folder recovers
    /// does not repeat the notice.
    @Test func failedWriteIsRetriedOnceStorageRecovers() throws {
        let folder = directory.appending(path: "control", directoryHint: .isDirectory)
        try Data().write(to: folder) // a file where the folder should be
        let state = folder.appending(path: "sign-in-alerts.json")
        let accounts = [Self.account(Self.a, "a@example.com", .rejected)]
        let first = Recorder()
        let alerts = makeAlerts(first, file: state)
        alerts.check(polledAt: Self.nextPoll(), accounts: accounts, status: Self.noStatus)
        #expect(!FileManager.default.fileExists(atPath: state.path))
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        alerts.check(polledAt: Self.nextPoll(), accounts: accounts, status: Self.noStatus)
        #expect(FileManager.default.fileExists(atPath: state.path))
        let second = Recorder()
        makeAlerts(second, file: state).check(polledAt: Self.nextPoll(), accounts: accounts, status: Self.noStatus)
        #expect(first.notices.count == 1)
        #expect(second.notices.isEmpty)
        try FileManager.default.removeItem(at: directory)
    }

    /// Statuses reset mid-action (another account's reauth re-runs migration) while the snapshot
    /// is still the poll the notice came from: no re-arm until a newer fresh poll.
    @Test func statusResetWithoutNewPollDoesNotRearm() throws {
        let recorder = Recorder()
        let alerts = makeAlerts(recorder)
        let fresh = [Self.account(Self.a, "a@example.com", .fresh)]
        let poll = Self.nextPoll()
        alerts.check(polledAt: poll, accounts: fresh, status: { _ in .reauthenticationRequired })
        alerts.check(polledAt: poll, accounts: fresh, status: { _ in .ready })
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .rejected)], status: Self.noStatus)
        #expect(recorder.notices.count == 1)
        // A newer fresh poll with a good status does prove recovery.
        alerts.check(polledAt: Self.nextPoll(), accounts: fresh, status: { _ in .ready })
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .rejected)], status: Self.noStatus)
        #expect(recorder.notices.count == 2)
        try FileManager.default.removeItem(at: directory)
    }

    /// The mark follows the latest refused poll, not the one that sent the notice.
    @Test func laterRefusalMovesTheRearmMark() throws {
        let recorder = Recorder()
        let alerts = makeAlerts(recorder)
        let fresh = [Self.account(Self.a, "a@example.com", .fresh)]
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .rejected)], status: Self.noStatus)
        let later = Self.nextPoll()
        alerts.check(polledAt: later, accounts: fresh, status: { _ in .reauthenticationRequired })
        alerts.check(polledAt: later, accounts: fresh, status: { _ in .ready })
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .rejected)], status: Self.noStatus)
        #expect(recorder.notices.count == 1)
        try FileManager.default.removeItem(at: directory)
    }

    @Test func removedAccountIsForgotten() throws {
        let recorder = Recorder()
        let alerts = makeAlerts(recorder)
        let refused = [Self.account(Self.a, "a@example.com", .rejected)]
        alerts.check(polledAt: Self.nextPoll(), accounts: refused, status: Self.noStatus)
        alerts.check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.b, "b@example.com", .fresh)], status: Self.noStatus)
        #expect(try saved() == [])
        alerts.check(polledAt: Self.nextPoll(), accounts: refused, status: Self.noStatus)
        #expect(recorder.notices.count == 2)
        try FileManager.default.removeItem(at: directory)
    }

    @Test func uuidCaseIsIgnored() throws {
        let first = Recorder()
        makeAlerts(first).check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a.uppercased(), "a@example.com", .rejected)], status: Self.noStatus)
        let second = Recorder()
        makeAlerts(second).check(polledAt: Self.nextPoll(), accounts: [Self.account(Self.a, "a@example.com", .rejected)], status: Self.noStatus)
        #expect(first.notices.count == 1)
        #expect(second.notices.isEmpty)
        try FileManager.default.removeItem(at: directory)
    }
}
