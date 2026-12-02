// How `burn-control` commands reach the running service. The original Control app took these from
// buttons in its window; the service has no window, so a command drops a request file and
// waits for the answer file. One process (the service) owns the account lock, so manual
// changes and automatic ones can never overlap, exactly as in Control.
import Foundation

/// The manual actions Control's window offered, one for one. The raw value is the CLI verb
/// (for the argument-free ones) and the spelling in queue files.
public enum ControlAction: String, Codable, Sendable, CaseIterable {
    case switchClaude = "switch-claude"
    case switchCodex = "switch-codex"
    case reauthClaude = "reauth-claude"
    case reauthCodex = "reauth-codex"
    case addClaude = "add-claude"
    case addCodex = "add-codex"
    case resetCodex = "reset-codex"
    case prepareClaude = "prepare-claude"
    case usageOnly = "usage-only"
    case recheckCodexSessions = "recheck-codex-sessions"
    case updateHost = "update-host"
    case refresh

    /// Sign-in waits on a person in a browser; everything else answers in seconds.
    public var answerTimeout: TimeInterval {
        switch self {
        case .reauthClaude, .reauthCodex, .addClaude, .addCodex: 15 * 60
        default: 5 * 60
        }
    }

    /// Whether the action names an account (by email, or by account ID or UUID).
    public var needsAccount: Bool {
        switch self {
        case .switchClaude, .switchCodex, .reauthClaude, .reauthCodex, .resetCodex: true
        default: false
        }
    }
}

public struct ControlRequest: Codable, Equatable, Sendable {
    public let id: String
    public let action: ControlAction
    /// Email, account ID or account UUID, for actions that name an account.
    public let account: String?
    /// For `usage-only`.
    public let enabled: Bool?
    public let createdAt: Date
    /// `--paste-code` on a Claude reauth or add: the sign-in URL goes back to the command and
    /// the code comes from it (ControlSignIn). Only ever true; absent from the file otherwise,
    /// so every other request file reads as before.
    public let pasteCode: Bool?

    public init(id: String = UUID().uuidString, action: ControlAction, account: String? = nil, enabled: Bool? = nil, createdAt: Date = Date(), pasteCode: Bool? = nil) {
        self.id = id
        self.action = action
        self.account = account
        self.enabled = enabled
        self.createdAt = createdAt
        self.pasteCode = pasteCode
    }
}

public struct ControlResponse: Codable, Equatable, Sendable {
    public let id: String
    public let ok: Bool
    public let message: String

    public init(id: String, ok: Bool, message: String) {
        self.id = id
        self.ok = ok
        self.message = message
    }
}

/// Request and answer files under one folder. Writes go through a temporary file and a
/// rename, so neither side ever reads half a file.
public struct ControlQueue: Sendable {
    /// A request the service has not picked up in this long is stale: acting on it later
    /// (say after a restart) would surprise whoever asked, so it is answered, not run. The
    /// command takes its request back after 30 seconds, so nobody is still waiting by then.
    public static let requestLifetime: TimeInterval = 35

    public static func isExpired(_ request: ControlRequest, now: Date) -> Bool {
        now.timeIntervalSince(request.createdAt) > requestLifetime
    }

    public let directory: URL
    var requests: URL { directory.appending(path: "requests", directoryHint: .isDirectory) }
    var claimed: URL { directory.appending(path: "claimed", directoryHint: .isDirectory) }
    var responses: URL { directory.appending(path: "responses", directoryHint: .isDirectory) }
    /// The `--paste-code` bridge's files, one set per request (ControlSignIn).
    var signIn: URL { directory.appending(path: "signin", directoryHint: .isDirectory) }

    public init(directory: URL) {
        self.directory = directory
    }

    public func prepare() throws {
        for folder in [directory, requests, claimed, responses, signIn] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }

    public func submit(_ request: ControlRequest) throws {
        try prepare()
        try Self.write(JSONEncoder.control.encode(request), to: requests.appending(path: "\(request.id).json"))
    }

    /// Takes every waiting request, oldest first. A request is moved to `claimed` before it
    /// is returned, so a caller withdrawing it at the same moment can tell it was taken.
    public func claim() -> [ControlRequest] {
        let files = (try? FileManager.default.contentsOfDirectory(at: requests, includingPropertiesForKeys: nil)) ?? []
        var taken: [ControlRequest] = []
        for file in files where file.pathExtension == "json" {
            let target = claimed.appending(path: file.lastPathComponent)
            guard rename(file.path, target.path) == 0 else { continue }
            // Unreadable, or an action this build does not know (say a verb an older build
            // spelled differently): removed without running.
            guard let data = try? Data(contentsOf: target), let request = try? JSONDecoder.control.decode(ControlRequest.self, from: data) else {
                try? FileManager.default.removeItem(at: target)
                continue
            }
            taken.append(request)
        }
        return taken.sorted { $0.createdAt < $1.createdAt }
    }

    public func answer(_ response: ControlResponse) throws {
        try Self.write(JSONEncoder.control.encode(response), to: responses.appending(path: "\(response.id).json"))
        try? FileManager.default.removeItem(at: claimed.appending(path: "\(response.id).json"))
    }

    /// The answer, if there is one yet. Reading it removes it.
    public func takeResponse(id: String) -> ControlResponse? {
        let file = responses.appending(path: "\(id).json")
        guard let data = try? Data(contentsOf: file), let response = try? JSONDecoder.control.decode(ControlResponse.self, from: data) else { return nil }
        try? FileManager.default.removeItem(at: file)
        return response
    }

    /// Takes a request back if the service has not claimed it. False means it was claimed.
    public func withdraw(id: String) -> Bool {
        unlink(requests.appending(path: "\(id).json").path) == 0
    }

    /// Requests left in `claimed` by a service that stopped mid-action. They are answered as
    /// interrupted on the next start rather than run again.
    public func orphans() -> [ControlRequest] {
        let files = (try? FileManager.default.contentsOfDirectory(at: claimed, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { file in
            guard let data = try? Data(contentsOf: file) else { return nil }
            return try? JSONDecoder.control.decode(ControlRequest.self, from: data)
        }
    }

    /// On start, after orphans are answered: clears what is left in `claimed` (files that
    /// could not be read) and in `signin` (a sign-in the last run never finished), and answers
    /// nobody took within a day.
    public func removeLeftovers(now: Date) {
        let manager = FileManager.default
        for folder in [claimed, signIn] {
            for file in (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
                try? manager.removeItem(at: file)
            }
        }
        for file in (try? manager.contentsOfDirectory(at: responses, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            if now.timeIntervalSince(modified) > 24 * 60 * 60 { try? manager.removeItem(at: file) }
        }
    }

    static func write(_ data: Data, to file: URL) throws {
        let temporary = file.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).tmp")
        try data.write(to: temporary)
        guard rename(temporary.path, file.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

extension JSONEncoder {
    static var control: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    static var control: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
