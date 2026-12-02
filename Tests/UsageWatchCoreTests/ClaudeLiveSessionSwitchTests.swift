import CryptoKit
import Foundation
import Testing
@testable import UsageWatchCore

/// Proves against the real Claude Code CLI that a session which is already running moves
/// to the new account after a swap. Opt-in, because it needs `claude` and the login
/// Keychain: `BURN_LIVE_CLAUDE_TEST=1 swift test --filter ClaudeLiveSessionSwitchTests`.
///
/// Nothing real is touched. Claude Code runs with a temporary `CLAUDE_CONFIG_DIR`, so its
/// Keychain item is a throwaway hashed name, and `ANTHROPIC_BASE_URL` points at a local
/// fake API that records which token each request carried. The tokens are fake.
@Suite("Claude live session switch", .serialized)
struct ClaudeLiveSessionSwitchTests {
    @Test(
        "a running session follows a swap only when it is signalled",
        .enabled(if: ProcessInfo.processInfo.environment["BURN_LIVE_CLAUDE_TEST"] == "1"),
        .timeLimit(.minutes(3))
    )
    func runningSessionFollowsSwap() async throws {
        let harness = try await LiveHarness()
        defer { harness.tearDown() }
        let session = try harness.startSession()
        defer { session.stop() }

        try await session.send("first")
        // A real token here would mean the CLI ignored the throwaway config; stop before
        // the fake API logs anything more.
        try #require(try harness.lastToken() == LiveHarness.token("A"))

        // Control: the old behaviour. The Keychain changes, nothing tells the session.
        _ = try await harness.service(signal: SilentSignal()).switchAccount(
            to: harness.profileB,
            enrolledProfiles: harness.profiles,
            reason: .manual
        )
        try await session.send("second")
        #expect(try harness.lastToken() == LiveHarness.token("A"))

        // The fix: the same swap, with the credentials file signal.
        _ = try await harness.service(
            signal: ClaudeCredentialsFileSignal(configDirectory: harness.configDirectory)
        ).switchAccount(
            to: harness.profileC,
            enrolledProfiles: harness.profiles,
            reason: .automatic([ClaudeSwitchTrigger(window: .fiveHour, utilization: 100)])
        )
        try await session.send("third")
        #expect(try harness.lastToken() == LiveHarness.token("C"))

        // The file now exists, so this swap takes the touch path rather than creating it.
        _ = try await harness.service(
            signal: ClaudeCredentialsFileSignal(configDirectory: harness.configDirectory)
        ).switchAccount(
            to: harness.profileB,
            enrolledProfiles: harness.profiles,
            reason: .manual
        )
        try await session.send("fourth")
        #expect(try harness.lastToken() == LiveHarness.token("B"))

        let entries = try harness.log.entries()
        #expect(entries.map(\.toEmail) == ["b@example.com", "c@example.com", "b@example.com"])
        #expect(entries.map(\.fromEmail) == ["a@example.com", "b@example.com", "c@example.com"])
        #expect(entries.map(\.reason) == ["manual", "automatic", "manual"])
        #expect(entries.map(\.sessionsNotified) == [true, true, true])
    }
}

private struct SilentSignal: ClaudeSessionSignaling {
    func credentialsChanged() {}
}

private actor AcceptingClaudeAPI: ClaudeUsageAPI {
    func usage(accessToken: String) -> ClaudeUsageSnapshot {
        ClaudeUsageSnapshot(fiveHour: nil, weekly: nil, fable: nil)
    }

    func refresh(_ credential: ClaudeOAuthCredential, now: Date) throws -> ClaudeOAuthCredential {
        throw LiveHarnessError.unexpectedRefresh
    }
}

private enum LiveHarnessError: Error {
    case claudeNotFound
    case unsafeKeychainItem
    case serverDidNotStart
    case sessionEnded
    case unexpectedRefresh
}

private final class LiveHarness: @unchecked Sendable {
    let root: URL
    let configDirectory: URL
    let log: ClaudeSwitchLog
    let profileA = LiveHarness.profile("A", uuid: "00000000-0000-4000-8000-00000000000a")
    let profileB = LiveHarness.profile("B", uuid: "00000000-0000-4000-8000-00000000000b")
    let profileC = LiveHarness.profile("C", uuid: "00000000-0000-4000-8000-00000000000c")
    var profiles: [ClaudeProfile] { [profileA, profileB, profileC] }

    private let keychainService: String
    private let shared: SecurityCLIClaudeCredentialStore
    private let vault: FileClaudeCredentialVault
    private let requestLog: URL
    private let server: Process
    private let port: Int
    private let claude: URL

    static func token(_ tag: String) -> String {
        "sk-ant-oat01-FAKE-" + String(repeating: tag, count: 24)
    }

    private static func profile(_ tag: String, uuid: String) -> ClaudeProfile {
        ClaudeProfile(accountUUID: uuid, email: "\(tag.lowercased())@example.com", keychainService: "unused")
    }

    init() async throws {
        let environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let claude = ClaudeBinaryLocator.locate(home: home, environment: environment) else {
            throw LiveHarnessError.claudeNotFound
        }
        self.claude = claude
        // Resolved, because Claude Code hashes the exact CLAUDE_CONFIG_DIR string.
        root = URL(fileURLWithPath: "/private/tmp/fl-live-switch-\(UUID().uuidString)", isDirectory: true)
        configDirectory = root.appending(path: "claude", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        log = ClaudeSwitchLog(path: root.appending(path: "claude-switch-log.jsonl"))
        requestLog = root.appending(path: "requests.jsonl")

        let digest = SHA256.hash(data: Data(configDirectory.path.precomposedStringWithCanonicalMapping.utf8))
        keychainService = SecurityCLIClaudeCredentialStore.service + "-"
            + digest.map { String(format: "%02x", $0) }.joined().prefix(8)
        guard keychainService != SecurityCLIClaudeCredentialStore.service else {
            throw LiveHarnessError.unsafeKeychainItem
        }
        shared = SecurityCLIClaudeCredentialStore(account: NSUserName(), service: keychainService)
        vault = FileClaudeCredentialVault(directory: root.appending(path: "vault", directoryHint: .isDirectory))

        (server, port) = try Self.startServer(logging: requestLog)
        do {
            try await seed()
        } catch {
            tearDown()
            throw error
        }
    }

    private func seed() async throws {
        let expiresAt = Int64(Date().timeIntervalSince1970 * 1_000) + 8 * 3_600_000
        try await shared.write(Self.json([
            "claudeAiOauth": Self.oauth("A", expiresAt: expiresAt),
        ]))
        try Self.json([
            "hasCompletedOnboarding": true,
            "oauthAccount": Self.account(profileA),
        ]).write(to: configDirectory.appending(path: ".claude.json"))
        for (tag, profile) in [("B", profileB), ("C", profileC)] {
            try await vault.save(Self.json([
                "schema_version": 1,
                "account_uuid": profile.accountUUID,
                "email": profile.email,
                "claude_ai_oauth": Self.oauth(tag, expiresAt: expiresAt),
                "oauth_account": Self.account(profile),
            ]), accountUUID: profile.accountUUID)
        }
    }

    func service(signal: any ClaudeSessionSignaling) -> ClaudeSwitchService {
        ClaudeSwitchService(
            vault: vault,
            sharedCredentials: shared,
            state: FileClaudeStateStore(path: configDirectory.appending(path: ".claude.json")),
            api: AcceptingClaudeAPI(),
            lockPath: root.appending(path: "switch.lock"),
            journalPath: root.appending(path: "switch-journal.json"),
            sessionSignal: signal,
            log: log,
            host: "live-test"
        )
    }

    func startSession() throws -> LiveSession {
        var environment = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("CLAUDE") && !$0.key.hasPrefix("ANTHROPIC")
        }
        environment["CLAUDE_CONFIG_DIR"] = configDirectory.path
        environment["ANTHROPIC_BASE_URL"] = "http://127.0.0.1:\(port)"
        environment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
        environment["DISABLE_AUTOUPDATER"] = "1"
        return try LiveSession(
            executable: claude,
            arguments: [
                "-p", "--input-format", "stream-json", "--output-format", "stream-json",
                "--verbose", "--model", "claude-opus-5", "--tools", "",
            ],
            environment: environment,
            directory: root
        )
    }

    /// The bearer token of the newest model request the fake API received.
    func lastToken() throws -> String? {
        let lines = try String(contentsOf: requestLog, encoding: .utf8).split(separator: "\n")
        return lines.compactMap { line -> String? in
            guard
                let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String],
                object["path"]?.hasPrefix("/v1/messages?") == true
            else { return nil }
            return object["auth"]?.replacingOccurrences(of: "Bearer ", with: "")
        }.last
    }

    func tearDown() {
        server.terminate()
        let cleanup = Process()
        cleanup.executableURL = URL(filePath: "/usr/bin/security")
        cleanup.arguments = ["delete-generic-password", "-a", NSUserName(), "-s", keychainService]
        cleanup.standardOutput = FileHandle.nullDevice
        cleanup.standardError = FileHandle.nullDevice
        try? cleanup.run()
        cleanup.waitUntilExit()
        try? FileManager.default.removeItem(at: root)
    }

    private static func oauth(_ tag: String, expiresAt: Int64) -> [String: Any] {
        [
            "accessToken": token(tag),
            "refreshToken": "sk-ant-ort01-FAKE-\(tag)",
            "expiresAt": expiresAt,
            "scopes": ["user:inference", "user:profile", "user:sessions:claude_code"],
            "subscriptionType": "max",
        ]
    }

    private static func account(_ profile: ClaudeProfile) -> [String: Any] {
        ["accountUuid": profile.accountUUID, "emailAddress": profile.email]
    }

    private static func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// A minimal Messages API: records each request's token, streams back "ok".
    private static func startServer(logging path: URL) throws -> (Process, Int) {
        FileManager.default.createFile(atPath: path.path, contents: nil)
        let source = #"""
        import http.server, json, sys
        LOG = sys.argv[1]
        EVENTS = [
            ("message_start", {"type": "message_start", "message": {"id": "msg_1", "type": "message", "role": "assistant", "model": "claude-opus-5", "content": [], "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 1}}}),
            ("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}),
            ("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "ok"}}),
            ("content_block_stop", {"type": "content_block_stop", "index": 0}),
            ("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None}, "usage": {"output_tokens": 1}}),
            ("message_stop", {"type": "message_stop"}),
        ]
        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args): pass
            def record(self):
                with open(LOG, "a") as f:
                    f.write(json.dumps({"path": self.path, "auth": self.headers.get("Authorization", "")}) + "\n")
            def do_GET(self):
                self.record(); self.send_response(404); self.end_headers()
            def do_POST(self):
                self.record()
                self.rfile.read(int(self.headers.get("Content-Length", 0)))
                if not self.path.startswith("/v1/messages?"):
                    self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
                    self.wfile.write(b'{"input_tokens":1}'); return
                self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
                for name, data in EVENTS:
                    self.wfile.write(f"event: {name}\ndata: {json.dumps(data)}\n\n".encode()); self.wfile.flush()
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        print(server.server_address[1], flush=True)
        server.serve_forever()
        """#
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = ["-c", source, path.path]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        var buffer = Data()
        while !buffer.contains(0x0A) {
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty else { throw LiveHarnessError.serverDidNotStart }
            buffer.append(chunk)
        }
        guard let port = Int(String(decoding: buffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw LiveHarnessError.serverDidNotStart
        }
        return (process, port)
    }
}

/// One long-lived `claude -p` stream-json session, driven a turn at a time.
private final class LiveSession: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private var lines: AsyncLineSequence<FileHandle.AsyncBytes>.AsyncIterator

    init(executable: URL, arguments: [String], environment: [String: String], directory: URL) throws {
        let output = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = directory
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        lines = output.fileHandleForReading.bytes.lines.makeAsyncIterator()
        try process.run()
    }

    /// Sends one user message and waits for the turn's result.
    func send(_ text: String) async throws {
        let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": text]]
        var line = try JSONSerialization.data(withJSONObject: message)
        line.append(0x0A)
        try input.fileHandleForWriting.write(contentsOf: line)
        while let next = try await lines.next() {
            let event = try? JSONSerialization.jsonObject(with: Data(next.utf8)) as? [String: Any]
            if event?["type"] as? String == "result" { return }
        }
        throw LiveHarnessError.sessionEnded
    }

    func stop() {
        if process.isRunning { process.terminate() }
    }
}
