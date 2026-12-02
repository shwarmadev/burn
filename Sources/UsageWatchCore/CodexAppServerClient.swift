import Darwin
import Foundation

public struct CodexAppServerClient: CodexAccountAPI, Sendable {
    private let binary: URL
    private let timeout: TimeInterval
    /// The environment the app-server's env is filtered from (see `appServerEnvironment`).
    private let inheritedEnvironment: [String: String]

    public init(
        binary: URL,
        timeout: TimeInterval = 10,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.binary = binary
        self.timeout = timeout
        self.inheritedEnvironment = inheritedEnvironment
    }

    public func read(home: URL) async throws -> CodexReadResult {
        try await Task.detached {
            try readSynchronously(home: home)
        }.value
    }

    /// Spends the soonest-expiring reset credit on the account in `home`, read fresh in the
    /// same session so a stale cache can't target the wrong credit. Falls back to letting
    /// the backend pick when credit details are unavailable. A fresh idempotency key is
    /// minted per call so every attempt is distinct.
    public func consumeResetCredit(home: URL) async throws -> CodexResetCreditOutcome {
        try await Task.detached {
            try withSession(home: home) { session in
                var params: [String: Any] = ["idempotencyKey": UUID().uuidString]
                if let creditID = try? Self.soonestExpiringCreditID(session: session) {
                    params["creditId"] = creditID
                }
                let result = try session.request("account/rateLimitResetCredit/consume", params: params)
                guard
                    let raw = result["outcome"] as? String,
                    let outcome = CodexResetCreditOutcome(rawValue: raw)
                else {
                    throw CodexAppServerError.requestFailed
                }
                return outcome
            }
        }.value
    }

    /// Automatic resets use a stable key and recheck both exhaustion and the planned credit.
    public func consumeResetCredit(home: URL, requestID: String, expectedExpiry: Date) async throws -> CodexResetCreditOutcome {
        try await Task.detached {
            try withSession(home: home) { session in
                let raw = try session.request("account/rateLimits/read")
                let data = try JSONSerialization.data(withJSONObject: raw)
                let usage = try CodexUsageSnapshot.decode(data)
                guard (usage.weekly?.utilization ?? 0) >= 100 else { return .nothingToReset }
                guard let expiry = usage.resetCreditExpiries?.first,
                      abs(expiry.timeIntervalSince(expectedExpiry)) < 1,
                      let creditID = try CodexUsageSnapshot.availableCreditID(data, expiringAt: expectedExpiry)
                else { return .noCredit }
                let result = try session.request("account/rateLimitResetCredit/consume",
                    params: ["idempotencyKey": requestID, "creditId": creditID])
                guard let raw = result["outcome"] as? String,
                      let outcome = CodexResetCreditOutcome(rawValue: raw)
                else { throw CodexAppServerError.requestFailed }
                return outcome
            }
        }.value
    }

    /// The only inherited env vars the app-server gets, besides `allowedPrefixes`. Everything
    /// else is dropped: API keys, access tokens, cloud identity or federation settings, URL
    /// overrides and `DYLD_*` injection could make Codex act as someone other than the login
    /// in `CODEX_HOME`. Proxy and CA settings stay, so a machine behind a proxy still works.
    static let allowedEnvironment: Set<String> = [
        "PATH", "HOME", "TMPDIR", "USER", "LOGNAME", "LANG",
        "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
        "http_proxy", "https_proxy", "all_proxy", "no_proxy",
        "SSL_CERT_FILE", "SSL_CERT_DIR",
        // Version-manager shims (asdf, mise) on PATH find the real Codex through these.
        "ASDF_DATA_DIR", "MISE_DATA_DIR",
    ]

    /// Every `CODEX_*` var passes, since Codex reads its own settings from them (for example
    /// `CODEX_SQLITE_HOME` and `CODEX_CA_CERTIFICATE`) and can exit before initialize without
    /// them. `CODEX_HOME` is always replaced. `LC_*` is locale.
    static let allowedPrefixes = ["CODEX_", "LC_"]

    /// The env the app-server is spawned with: the allowed inherited vars, with `CODEX_HOME`
    /// pointed at `home`.
    static func appServerEnvironment(inherited: [String: String], home: URL) -> [String: String] {
        var environment = inherited.filter { key, _ in
            allowedEnvironment.contains(key) || allowedPrefixes.contains { key.hasPrefix($0) }
        }
        environment["CODEX_HOME"] = home.resolvingSymlinksInPath().path
        return environment
    }

    private static func soonestExpiringCreditID(session: Session) throws -> String? {
        let usage = try session.request("account/rateLimits/read")
        return try CodexUsageSnapshot.soonestExpiringCreditID(JSONSerialization.data(withJSONObject: usage))
    }

    private func readSynchronously(home: URL) throws -> CodexReadResult {
        try withSession(home: home) { session in
            let credentialFile = home.appending(path: "auth.json")
            let refresh = (try? Data(contentsOf: credentialFile))
                .map { CodexRefreshPolicy.shouldRefresh(credential: $0, now: Date()) } ?? true
            let accountResult = try session.request("account/read", params: ["refreshToken": refresh])
            guard let account = accountResult["account"] as? [String: Any] else {
                throw CodexAppServerError.signedOut
            }
            guard
                account["type"] as? String == "chatgpt",
                let email = account["email"] as? String,
                !email.isEmpty
            else {
                throw CodexAppServerError.unsupportedAccount
            }
            let usageResult = try session.request("account/rateLimits/read")
            // Read after the request, since a refresh rewrites the file.
            let credential = try Data(contentsOf: credentialFile)
            let accountID = try CodexIdentity.accountID(fromCredential: credential)
            let usageData = try JSONSerialization.data(withJSONObject: usageResult)
            return CodexReadResult(
                identity: CodexIdentity(
                    accountID: accountID,
                    email: email,
                    plan: account["planType"] as? String ?? "unknown"
                ),
                usage: try CodexUsageSnapshot.decode(usageData)
            )
        }
    }

    /// Spawns `codex app-server` against `home`, completes the initialize handshake, and
    /// hands the caller a session for follow-up requests. The process is torn down on return.
    private func withSession<T>(home: URL, _ body: (Session) throws -> T) throws -> T {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = binary
        process.arguments = ["app-server"]
        process.environment = Self.appServerEnvironment(inherited: inheritedEnvironment, home: home)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let writer = input.fileHandleForWriting
        let reader = LineReader(handle: output.fileHandleForReading)
        defer {
            try? writer.close()
            try? output.fileHandleForReading.close()
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }

        let session = Session(writer: writer, reader: reader, timeout: timeout)
        _ = try session.request("initialize", params: [
            "clientInfo": [
                "name": "usage_watch",
                "title": "Usage Watch",
                "version": "1.0.0",
            ],
        ])
        try session.notify("initialized")
        return try body(session)
    }

    private final class Session {
        private let writer: FileHandle
        private let reader: LineReader
        private let timeout: TimeInterval
        private var nextID = 0

        init(writer: FileHandle, reader: LineReader, timeout: TimeInterval) {
            self.writer = writer
            self.reader = reader
            self.timeout = timeout
        }

        func request(_ method: String, params: [String: Any]? = nil) throws -> [String: Any] {
            let id = nextID
            nextID += 1
            var message: [String: Any] = ["method": method, "id": id]
            if let params {
                message["params"] = params
            }
            try send(message)
            return try response(id: id)
        }

        func notify(_ method: String) throws {
            try send(["method": method, "params": [:]])
        }

        private func send(_ message: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: message)
            data.append(0x0A)
            try writer.write(contentsOf: data)
        }

        private func response(id: Int) throws -> [String: Any] {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                guard let line = try reader.readLine(deadline: deadline) else {
                    break
                }
                guard
                    let value = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                    (value["id"] as? NSNumber)?.intValue == id
                else {
                    continue
                }
                if value["error"] != nil {
                    throw CodexAppServerError.requestFailed
                }
                return value["result"] as? [String: Any] ?? [:]
            }
            throw CodexAppServerError.timedOut
        }
    }
}

public enum CodexAppServerError: Error, Equatable, Sendable {
    case requestFailed
    case timedOut
    case signedOut
    case unsupportedAccount
}

private final class LineReader {
    private let handle: FileHandle

    init(handle: FileHandle) {
        self.handle = handle
    }

    func readLine(deadline: Date) throws -> Data? {
        var line = Data()
        while Date() < deadline {
            var descriptor = pollfd(
                fd: handle.fileDescriptor,
                events: Int16(POLLIN | POLLHUP),
                revents: 0
            )
            let remaining = max(0, deadline.timeIntervalSinceNow)
            let milliseconds = Int32(min(Double(Int32.max), ceil(remaining * 1_000)))
            let status = poll(&descriptor, 1, milliseconds)
            if status < 0 {
                if errno == EINTR {
                    continue
                }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if status == 0 {
                return nil
            }
            let byte = handle.readData(ofLength: 1)
            if byte.isEmpty {
                return line.isEmpty ? nil : line
            }
            if byte.first == 0x0A {
                return line
            }
            line.append(byte)
        }
        return nil
    }
}
