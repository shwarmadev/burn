import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Codex app-server client")
struct CodexAppServerClientTests {
    @Test("reads identity and rate limits through the supported protocol")
    func readsAccountAndUsage() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appending(path: "fake-codex")
        let source = """
        #!/bin/zsh
        read first
        print -r -- '{"id":0,"result":{}}'
        read second
        read third
        print -r -- '{"id":1,"result":{"account":{"type":"chatgpt","email":"codex@example.com","planType":"pro"}}}'
        read fourth
        print -r -- '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":11,"windowDurationMins":300},"secondary":{"usedPercent":22,"windowDurationMins":10080}}}}'
        """
        try Data(source.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let claims = Data(#"{"chatgpt_account_id":"account-123"}"#.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        try Data(#"{"tokens":{"id_token":"header.\#(claims).signature"}}"#.utf8)
            .write(to: directory.appending(path: "auth.json"))
        let client = CodexAppServerClient(binary: script, timeout: 10)

        let result = try await client.read(home: directory)

        #expect(result.identity == .init(accountID: "account-123", email: "codex@example.com", plan: "pro"))
        #expect(result.usage.shortWindow?.utilization == 11)
        #expect(result.usage.weekly?.utilization == 22)
    }

    @Test(
        "only asks the app-server to rotate the token when it is close to expiry",
        arguments: [(9, false), (2, true)]
    )
    func choosesRefreshFromExpiry(daysLeft: Int, expectsRefresh: Bool) async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let requestLog = directory.appending(path: "requests.log")
        let script = try writeFakeCodex(into: directory, source: """
        #!/bin/zsh
        read first
        print -r -- '{"id":0,"result":{}}'
        read second
        read third
        print -r -- "$third" >> '\(requestLog.path)'
        print -r -- '{"id":1,"result":{"account":{"type":"chatgpt","email":"codex@example.com","planType":"pro"}}}'
        read fourth
        print -r -- '{"id":2,"result":{"rateLimits":{"primary":null,"secondary":null}}}'
        """)
        let expiry = Date().addingTimeInterval(TimeInterval(daysLeft) * 86_400)
        let claims = Data(
            #"{"chatgpt_account_id":"account-123","exp":\#(Int(expiry.timeIntervalSince1970))}"#.utf8
        ).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        try Data(#"{"tokens":{"access_token":"header.\#(claims).signature"}}"#.utf8)
            .write(to: directory.appending(path: "auth.json"))
        let client = CodexAppServerClient(binary: script, timeout: 10)

        _ = try await client.read(home: directory)

        let request = try JSONSerialization.jsonObject(
            with: Data(contentsOf: requestLog)
        ) as? [String: Any]
        #expect(request?["method"] as? String == "account/read")
        let params = request?["params"] as? [String: Any]
        #expect(params?["refreshToken"] as? Bool == expectsRefresh)
    }

    @Test("the spawned app-server only gets allowlisted env vars")
    func allowlistsSpawnedEnvironment() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let allowed = [
            "PATH": "/usr/bin:/bin", "HOME": "/Users/user", "TMPDIR": "/tmp/tester/",
            "USER": "tester", "LOGNAME": "tester", "LANG": "en_AU.UTF-8",
            "LC_ALL": "en_AU.UTF-8", "LC_CTYPE": "UTF-8",
            "HTTP_PROXY": "http://proxy:3128", "HTTPS_PROXY": "http://proxy:3128",
            "ALL_PROXY": "socks5://proxy:1080", "NO_PROXY": "localhost",
            "http_proxy": "http://proxy:3128", "https_proxy": "http://proxy:3128",
            "all_proxy": "socks5://proxy:1080", "no_proxy": "localhost",
            "SSL_CERT_FILE": "/etc/ca.pem", "SSL_CERT_DIR": "/etc/certs",
            "CODEX_CA_CERTIFICATE": "/etc/codex-ca.pem",
            "ASDF_DATA_DIR": "/Users/user/.asdf-data", "MISE_DATA_DIR": "/Users/user/.mise",
        ]
        // Each of these could make Codex act as someone other than the login in CODEX_HOME,
        // point it at another backend, or inject code into it. A foreign CODEX_HOME is replaced.
        // DYLD_* is checked in `filtersDyldBeforeSpawn`, since SIP strips it from /bin/sh.
        let denied = [
            "CODEX_HOME": "/somewhere/else",
            "OPENAI_API_KEY": "x", "OPENAI_BASE_URL": "https://evil.example",
            "AWS_ROLE_ARN": "x", "AWS_WEB_IDENTITY_TOKEN_FILE": "x", "AZURE_FEDERATED_TOKEN_FILE": "x",
            "GOOGLE_APPLICATION_CREDENTIALS": "x", "NODE_OPTIONS": "--require /tmp/x.js", "RUST_LOG": "trace",
        ]
        let environment = try await spawnedEnvironment(
            in: directory,
            inherited: allowed.merging(denied) { first, _ in first }
        )

        for (key, value) in allowed {
            #expect(environment[key] == value, "\(key) should reach the app-server")
        }
        #expect(environment["CODEX_HOME"] == directory.resolvingSymlinksInPath().path)
        for key in denied.keys where key != "CODEX_HOME" {
            #expect(environment[key] == nil, "\(key) leaked into the app-server")
        }
        // Nothing else either, apart from what /bin/sh adds itself.
        let shellAdded: Set<String> = ["PWD", "OLDPWD", "SHLVL", "_"]
        let unexpected = Set(environment.keys).subtracting(allowed.keys).subtracting(shellAdded)
            .subtracting(["CODEX_HOME"])
        #expect(unexpected.isEmpty, "unexpected env vars: \(unexpected.sorted())")
    }

    @Test("Codex's own settings reach the app-server")
    func passesCodexSettings() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let inherited = [
            "PATH": "/usr/bin:/bin", "HOME": "/Users/user",
            "CODEX_SQLITE_HOME": "/Users/user/codex-sqlite", "CODEX_SOME_FUTURE_SETTING": "on",
        ]

        let environment = try await spawnedEnvironment(in: directory, inherited: inherited)

        #expect(environment["CODEX_SQLITE_HOME"] == "/Users/user/codex-sqlite")
        #expect(environment["CODEX_SOME_FUTURE_SETTING"] == "on")
    }

    @Test("by default the allowlist filters this process's own env")
    func defaultsToProcessEnvironment() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // A denied var in this process's env. Left set: unsetting could race other tests'
        // spawns, and nothing reads it.
        setenv("BURN_TEST_SECRET", "must-not-reach-codex", 1)
        try #require(ProcessInfo.processInfo.environment["BURN_TEST_SECRET"] != nil)

        // Only these keys are dumped: the real env can hold secrets, such as proxy credentials,
        // that must never be written to disk.
        let environment = try await spawnedEnvironment(
            in: directory, inherited: nil, only: ["BURN_TEST_SECRET", "PATH", "CODEX_HOME"]
        )

        #expect(environment["BURN_TEST_SECRET"] == nil, "the default client leaked the parent env")
        #expect(environment["PATH"] == ProcessInfo.processInfo.environment["PATH"])
        #expect(environment["CODEX_HOME"] == directory.resolvingSymlinksInPath().path)
    }

    @Test("DYLD_* is filtered from the env Burn builds before spawning")
    func filtersDyldBeforeSpawn() {
        // Checked on the built env, not in the child: SIP strips DYLD_* from /bin/sh, which
        // would hide a leak there.
        let inherited = [
            "PATH": "/usr/bin:/bin",
            "DYLD_INSERT_LIBRARIES": "/tmp/x.dylib", "DYLD_LIBRARY_PATH": "/tmp",
            "DYLD_FRAMEWORK_PATH": "/tmp", "DYLD_FALLBACK_LIBRARY_PATH": "/tmp",
        ]

        let environment = CodexAppServerClient.appServerEnvironment(
            inherited: inherited,
            home: URL(filePath: "/tmp/codex-home", directoryHint: .isDirectory)
        )

        #expect(environment.keys.filter { $0.hasPrefix("DYLD_") }.isEmpty)
        #expect(environment["PATH"] == "/usr/bin:/bin")
    }

    @Test("reports a signed-out home separately from an unsupported account")
    func reportsSignedOut() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try writeFakeCodex(into: directory, source: """
        #!/bin/zsh
        read first
        print -r -- '{"id":0,"result":{}}'
        read second
        read third
        print -r -- '{"id":1,"result":{"account":null}}'
        read fourth
        print -r -- '{"id":2,"error":{"code":-32000,"message":"unauthorized"}}'
        """)
        try Data(#"{"tokens":{}}"#.utf8).write(to: directory.appending(path: "auth.json"))
        let client = CodexAppServerClient(binary: script, timeout: 10)

        await #expect(throws: CodexAppServerError.signedOut) {
            try await client.read(home: directory)
        }
    }

    @Test(
        "consumes a reset credit and decodes every backend outcome",
        arguments: [
            ("reset", CodexResetCreditOutcome.reset),
            ("nothingToReset", .nothingToReset),
            ("noCredit", .noCredit),
            ("alreadyRedeemed", .alreadyRedeemed),
        ]
    )
    func consumesResetCredit(payload: String, expected: CodexResetCreditOutcome) async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let requestLog = directory.appending(path: "requests.log")
        let script = try writeFakeCodex(into: directory, source: """
        #!/bin/zsh
        read first
        print -r -- '{"id":0,"result":{}}'
        read second
        read third
        print -r -- '{"id":1,"result":{"rateLimits":{"primary":null,"secondary":null},"rateLimitResetCredits":{"availableCount":2,"credits":[{"id":"later","status":"available","expiresAt":1800200000},{"id":"sooner","status":"available","expiresAt":1800100000}]}}}'
        read fourth
        print -r -- "$fourth" >> '\(requestLog.path)'
        print -r -- '{"id":2,"result":{"outcome":"\(payload)"}}'
        """)
        let client = CodexAppServerClient(binary: script, timeout: 10)

        let outcome = try await client.consumeResetCredit(home: directory)

        #expect(outcome == expected)
        let request = try JSONSerialization.jsonObject(
            with: Data(contentsOf: requestLog)
        ) as? [String: Any]
        #expect(request?["method"] as? String == "account/rateLimitResetCredit/consume")
        let params = request?["params"] as? [String: Any]
        #expect((params?["idempotencyKey"] as? String)?.isEmpty == false)
        #expect(params?["creditId"] as? String == "sooner")
    }

    @Test("lets the backend pick the credit when details are unavailable")
    func consumesWithoutCreditDetails() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let requestLog = directory.appending(path: "requests.log")
        let script = try writeFakeCodex(into: directory, source: """
        #!/bin/zsh
        read first
        print -r -- '{"id":0,"result":{}}'
        read second
        read third
        print -r -- '{"id":1,"error":{"code":-32000,"message":"unavailable"}}'
        read fourth
        print -r -- "$fourth" >> '\(requestLog.path)'
        print -r -- '{"id":2,"result":{"outcome":"reset"}}'
        """)
        let client = CodexAppServerClient(binary: script, timeout: 10)

        let outcome = try await client.consumeResetCredit(home: directory)

        #expect(outcome == .reset)
        let request = try JSONSerialization.jsonObject(
            with: Data(contentsOf: requestLog)
        ) as? [String: Any]
        let params = request?["params"] as? [String: Any]
        #expect(params?["creditId"] == nil)
    }

    @Test("reports an unknown reset outcome as a failed request")
    func rejectsUnknownResetOutcome() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try writeFakeCodex(into: directory, source: """
        #!/bin/zsh
        read first
        print -r -- '{"id":0,"result":{}}'
        read second
        read third
        print -r -- '{"id":1,"result":{"rateLimits":{"primary":null,"secondary":null}}}'
        read fourth
        print -r -- '{"id":2,"result":{"outcome":"somethingNew"}}'
        """)
        let client = CodexAppServerClient(binary: script, timeout: 10)

        await #expect(throws: CodexAppServerError.requestFailed) {
            try await client.consumeResetCredit(home: directory)
        }
    }

    @Test("surfaces a backend error when consuming a reset credit")
    func rejectsResetError() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try writeFakeCodex(into: directory, source: """
        #!/bin/zsh
        read first
        print -r -- '{"id":0,"result":{}}'
        read second
        read third
        print -r -- '{"id":1,"result":{"rateLimits":{"primary":null,"secondary":null}}}'
        read fourth
        print -r -- '{"id":2,"error":{"code":-32000,"message":"nope"}}'
        """)
        let client = CodexAppServerClient(binary: script, timeout: 10)

        await #expect(throws: CodexAppServerError.requestFailed) {
            try await client.consumeResetCredit(home: directory)
        }
    }

    @Test("automatic reset rechecks fullness and expiry and preserves the request ID",
          arguments: [(100, 1_800_100_000.0, CodexResetCreditOutcome.reset),
                      (99, 1_800_100_000.0, .nothingToReset),
                      (100, 1_800_200_000.0, .noCredit)])
    func guardedAutomaticReset(percent: Int, expiry: Double, expected: CodexResetCreditOutcome) async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appending(path: "reset.log")
        let script = try writeFakeCodex(into: directory, source: """
        #!/bin/zsh
        read first
        print -r -- '{"id":0,"result":{}}'
        read second
        read third
        print -r -- '{"id":1,"result":{"rateLimits":{"primary":null,"secondary":{"usedPercent":\(percent),"windowDurationMins":10080,"resetsAt":1800604800}},"rateLimitResetCredits":{"availableCount":1,"credits":[{"id":"credit-a","status":"available","expiresAt":1800100000}]}}}'
        if read fourth; then
          print -r -- "$fourth" > '\(log.path)'
          print -r -- '{"id":2,"result":{"outcome":"reset"}}'
        fi
        """)
        let client = CodexAppServerClient(binary: script, timeout: 10)
        let result = try await client.consumeResetCredit(home: directory, requestID: "stable-key",
            expectedExpiry: Date(timeIntervalSince1970: expiry))
        #expect(result == expected)
        if expected == .reset {
            let value = try JSONSerialization.jsonObject(with: Data(contentsOf: log)) as? [String: Any]
            let params = value?["params"] as? [String: Any]
            #expect(params?["idempotencyKey"] as? String == "stable-key")
            #expect(params?["creditId"] as? String == "credit-a")
        } else { #expect(!FileManager.default.fileExists(atPath: log.path)) }
    }

    @Test("automatic reset never substitutes a later credit when the planned credit has no ID")
    func rejectsMissingPlannedCreditID() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try writeFakeCodex(into: directory, source: """
        #!/bin/zsh
        read first
        print -r -- '{"id":0,"result":{}}'
        read second
        read third
        print -r -- '{"id":1,"result":{"rateLimits":{"primary":null,"secondary":{"usedPercent":100,"windowDurationMins":10080,"resetsAt":1800604800}},"rateLimitResetCredits":{"availableCount":2,"credits":[{"status":"available","expiresAt":1800100000},{"id":"later","status":"available","expiresAt":1800200000}]}}}'
        """)
        let client = CodexAppServerClient(binary: script, timeout: 10)
        let result = try await client.consumeResetCredit(home: directory, requestID: "stable",
            expectedExpiry: Date(timeIntervalSince1970: 1_800_100_000))
        #expect(result == .noCredit)
    }

    // macOS scans freshly written scripts on first exec (serialised, ~0.3s each), so the
    // parallel cases above use a generous timeout; it only matters on failure.
    /// Runs the client against a fake app-server that dumps the env it was spawned with,
    /// then exits without answering, and returns that env. With `only`, just those keys are
    /// dumped (set ones only), so a run against the real env never writes its secrets.
    private func spawnedEnvironment(
        in directory: URL,
        inherited: [String: String]?,
        only keys: [String]? = nil
    ) async throws -> [String: String] {
        let probe = keys.map { keys in
            keys.map { #"[ -n "${\#($0)+x}" ] && printf '%s=%s\n' \#($0) "$\#($0)""# }
                .joined(separator: "\n")
        } ?? "/usr/bin/env"
        let script = try writeFakeCodex(into: directory, source: """
        #!/bin/sh
        umask 077
        { \(probe); } > "$CODEX_HOME/env.txt"
        read first
        """)
        let client = inherited.map { CodexAppServerClient(binary: script, timeout: 10, inheritedEnvironment: $0) }
            ?? CodexAppServerClient(binary: script, timeout: 10)
        _ = try? await client.read(home: directory)
        let dump = try String(decoding: Data(contentsOf: directory.appending(path: "env.txt")), as: UTF8.self)
        return Dictionary(dump.split(separator: "\n").compactMap { line -> (String, String)? in
            guard let equals = line.firstIndex(of: "=") else { return nil }
            return (String(line[..<equals]), String(line[line.index(after: equals)...]))
        }, uniquingKeysWith: { first, _ in first })
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func writeFakeCodex(into directory: URL, source: String) throws -> URL {
        let script = directory.appending(path: "fake-codex")
        try Data(source.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }
}
