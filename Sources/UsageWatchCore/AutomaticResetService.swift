import Foundation

public protocol AutomaticResetRunning: Sendable {
    func run(configuration: UsageWatchConfiguration, now: Date) async -> Bool
}

public struct ResetCandidate: Equatable, Sendable {
    public let provider: String
    public let account: String
    public let expires: Date
    public let due: Date
    public let availableAtExpiry: Int
}

public enum AutomaticResetResult: String, Sendable {
    case reset, alreadyUsed, notReady
}

/// Thrown by `execute` when it stopped before anything was sent, so the attempt is
/// definitively not sent and its journal entry can close without risking a second spend.
public struct ResetNotSent: Error {
    public let reason: any Error
    public init(reason: any Error) { self.reason = reason }
}

public protocol AutomaticResetExecuting: Sendable {
    /// Throws when `execute` would refuse `candidate` before sending anything, such as a login
    /// whose access token expires too soon. Runs before a journal entry is opened. Sends nothing.
    func check(_ candidate: ResetCandidate, configuration: UsageWatchConfiguration) async throws
    func execute(_ candidate: ResetCandidate, configuration: UsageWatchConfiguration,
                 requestID: String) async throws -> AutomaticResetResult
}

/// Executes Burn's current-burn recommendations on exactly one configured machine.
public actor AutomaticResetService: AutomaticResetRunning {
    private let directory: URL
    private let reportPath: URL
    private let executor: any AutomaticResetExecuting
    private let host: String

    public init(directory: URL, reportPath: URL, executor: any AutomaticResetExecuting,
                host: String = ProcessInfo.processInfo.hostName) {
        self.directory = directory
        self.reportPath = reportPath
        self.executor = executor
        self.host = host
    }

    /// How long a journal entry keeps retrying its request ID before it needs reconciliation.
    static let retryWindow: TimeInterval = 600

    struct Settings: Codable {
        let enabled: Bool
        let ownerHost: String
    }
    struct Entry: Codable {
        let requestID: String
        let started: Date
        var lastAttempt: Date
        var state: String
    }
    struct Envelope: Decodable {
        struct Value: Decodable { let computedAt: Double; let report: String }
        let reports: [String: Value]
    }
    struct Report: Decodable {
        struct Ledger: Decodable {
            struct Credit: Decodable {
                let account: String
                let expires: Double
                let atBurn: Double?
            }
            let credits: [Credit]
        }
        let kind: String
        let ledger: Ledger?
    }

    static func candidates(data: Data, configuration: UsageWatchConfiguration, now: Date) throws -> [ResetCandidate] {
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        return try envelope.reports.sorted(by: { $0.key < $1.key }).flatMap { provider, value -> [ResetCandidate] in
            let age = now.timeIntervalSince1970 - value.computedAt / 1000
            guard ["claude", "codex"].contains(provider), age >= -60, age <= 600,
                  let data = value.report.data(using: .utf8) else { return [] }
            let report = try JSONDecoder().decode(Report.self, from: data)
            guard report.kind == provider else { return [] }
            let enrolled = Set(provider == "claude" ? configuration.claudeProfiles.map(\.accountUUID) : configuration.codexProfiles.map(\.accountID))
            return (report.ledger?.credits ?? []).compactMap { credit in
                guard enrolled.contains(credit.account), let due = credit.atBurn,
                      due.isFinite, credit.expires.isFinite,
                      due <= now.timeIntervalSince1970 * 1000,
                      credit.expires > now.timeIntervalSince1970 * 1000 else { return nil }
                return ResetCandidate(provider: provider, account: credit.account,
                    expires: Date(timeIntervalSince1970: credit.expires / 1000),
                    due: Date(timeIntervalSince1970: due / 1000),
                    availableAtExpiry: (report.ledger?.credits ?? []).filter { $0.account == credit.account && $0.expires == credit.expires }.count)
            }.sorted { $0.expires < $1.expires }
        }
    }

    public func run(configuration: UsageWatchConfiguration, now: Date) async -> Bool {
        let fm = FileManager.default
        guard !configuration.usageOnly,
              let data = try? Data(contentsOf: directory.appending(path: "automatic-reset-config.json")),
              let settings = try? JSONDecoder().decode(Settings.self, from: data),
              settings.enabled, settings.ownerHost == host else { return false }
        do {
            let lock = try ApplicationLock.acquire(at: directory.appending(path: "automatic-reset.lock"))
            defer { lock.release() }
            let candidates = try Self.candidates(data: Data(contentsOf: reportPath), configuration: configuration, now: now)
            let journalPath = directory.appending(path: "automatic-reset-journal.json")
            var journal: [String: Entry]
            if fm.fileExists(atPath: journalPath.path) {
                journal = try JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: journalPath))
            } else { journal = [:] }
            if candidates.isEmpty { try writeStatus("waiting_for_recommendation", provider: nil, now: now) }
            var changed = false
            var handledProviders = Set<String>()
            for candidate in candidates {
                guard !handledProviders.contains(candidate.provider) else { continue }
                let key = "\(candidate.provider):\(candidate.account):\(Int(candidate.expires.timeIntervalSince1970)):\(candidate.availableAtExpiry)"
                // An entry's retry window starts when it opens, so only open one for a reset that
                // can be sent. Otherwise a login refused before sending (its token expires too
                // soon) leaves the credit stuck in needs_reconciliation once it is renewed. An
                // open entry is never checked here, so its request ID always retries.
                let fresh = journal[key] == nil
                if fresh {
                    do {
                        try await executor.check(candidate, configuration: configuration)
                    } catch {
                        try writeStatus(Self.refusalStatus(error), provider: candidate.provider, now: now)
                        continue
                    }
                }
                var entry = journal[key] ?? Entry(
                    requestID: UUID().uuidString.replacingOccurrences(of: "-", with: ""),
                    started: now, lastAttempt: .distantPast, state: "pending")
                guard entry.state != "complete", now.timeIntervalSince(entry.lastAttempt) >= 60 else { continue }
                guard now.timeIntervalSince(entry.started) <= Self.retryWindow else {
                    try writeStatus("needs_reconciliation", provider: candidate.provider, now: now)
                    continue
                }
                handledProviders.insert(candidate.provider)
                entry.lastAttempt = now
                journal[key] = entry
                try JSONEncoder().encode(journal).write(to: journalPath, options: .atomic)
                do {
                    let outcome = try await executor.execute(candidate, configuration: configuration, requestID: entry.requestID)
                    if outcome == .reset || outcome == .alreadyUsed {
                        entry.state = "complete"
                        changed = true
                    }
                    if outcome == .notReady { journal.removeValue(forKey: key) }
                    else { journal[key] = entry }
                    try JSONEncoder().encode(journal).write(to: journalPath, options: .atomic)
                    try writeStatus(outcome.rawValue, provider: candidate.provider, now: now)
                } catch let notSent as ResetNotSent {
                    // Nothing went out. A fresh entry closes, so a later tick opens a new one
                    // once the reset can be sent. An older entry keeps its request ID and its
                    // window: an earlier attempt may have landed.
                    if fresh {
                        journal.removeValue(forKey: key)
                        try JSONEncoder().encode(journal).write(to: journalPath, options: .atomic)
                    }
                    try writeStatus(Self.refusalStatus(notSent.reason), provider: candidate.provider, now: now)
                } catch {
                    try writeStatus("retry_pending", provider: candidate.provider, now: now)
                }
            }
            return changed
        } catch {
            try? writeStatus("unavailable", provider: nil, now: now)
            return false
        }
    }

    /// Why a reset was refused before sending, for the status file. Only a missing or
    /// mismatched login needs reauthentication. A token that expires soon is renewed by the
    /// next poll, and anything unknown (a locked Keychain) is treated as transient.
    static func refusalStatus(_ error: any Error) -> String {
        switch error {
        case CodexResetError.accessTokenExpiresSoon: "waiting_for_token_renewal"
        case CodexResetError.codexUnavailable: "codex_unavailable"
        case CodexAccountServiceError.credentialUnavailable, CodexAppServerError.unsupportedAccount,
             CodexIdentityError.accountIDUnavailable: "reauthentication_required"
        default: "temporarily_unavailable"
        }
    }

    private func writeStatus(_ outcome: String, provider: String?, now: Date) throws {
        struct Status: Encodable { let outcome: String; let provider: String?; let checkedAt: Date }
        try JSONEncoder().encode(Status(outcome: outcome, provider: provider, checkedAt: now))
            .write(to: directory.appending(path: "automatic-reset-status.json"), options: .atomic)
    }
}

public struct ProviderResetExecutor: AutomaticResetExecuting {
    private let directory: URL
    private let codex: any CodexAccountServicing
    private let claude: ClaudeResetClient

    public init(directory: URL, codex: any CodexAccountServicing, claude: ClaudeResetClient = .init()) {
        self.directory = directory
        self.codex = codex
        self.claude = claude
    }

    /// Codex only: Claude resets have no check before sending yet.
    public func check(_ candidate: ResetCandidate, configuration: UsageWatchConfiguration) async throws {
        guard candidate.provider == "codex",
              let profile = configuration.codexProfiles.first(where: { $0.accountID == candidate.account })
        else { return }
        try await codex.checkAutomaticReset(profile: profile)
    }

    public func execute(_ candidate: ResetCandidate, configuration: UsageWatchConfiguration,
                        requestID: String) async throws -> AutomaticResetResult {
        if candidate.provider == "codex" {
            guard let profile = configuration.codexProfiles.first(where: { $0.accountID == candidate.account }) else { return .notReady }
            let result = try await codex.resetCredit(profile: profile, configuration: configuration,
                requestID: requestID, expectedExpiry: candidate.expires)
            switch result {
            case .reset: return .reset
            case .alreadyRedeemed: return .alreadyUsed
            case .nothingToReset, .noCredit: return .notReady
            }
        }
        guard configuration.claudeProfiles.contains(where: { $0.accountUUID == candidate.account }),
              UUID(uuidString: candidate.account) != nil else { return .notReady }
        let data = try Data(contentsOf: directory.appending(path: "credentials/claude/\(candidate.account).json"))
        let snapshot = try await claude.inspect(profileData: data)
        guard snapshot.accountUUID.caseInsensitiveCompare(candidate.account) == .orderedSame,
              let grant = snapshot.grants.filter({ grant in
                  grant.usableNow && grant.resetsLeft > 0 &&
                  grant.expiresAt.map { abs($0.timeIntervalSince(candidate.expires)) < 1 } == true &&
                  (!grant.useRequiresLimit || (snapshot.weeklyUsed ?? 0) >= 100)
              }).sorted(by: { $0.id < $1.id }).first else { return .notReady }
        switch try await claude.reset(profileData: data, grantID: grant.id, requestID: requestID) {
        case .reset: return .reset
        case .alreadyUsed: return .alreadyUsed
        case .notLimited, .cooldown, .ineligible: return .notReady
        case .unavailable: throw ClaudeResetClientError.invalidResponse
        }
    }
}
