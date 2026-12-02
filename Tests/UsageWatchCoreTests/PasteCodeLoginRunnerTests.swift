import Darwin
import Foundation
import Testing
@testable import UsageWatchCore

/// `PasteCodeLoginRunner` against a fake `claude` shell script that prints the shape 2.1.332
/// prints (an OSC 8 link, then the paste prompt) and reads the code from stdin. Never the real
/// `claude auth login`.
@Suite("Paste-code sign-in runner")
struct PasteCodeLoginRunnerTests {
    static let code = "invented-code#invented-state"
    static let url = "https://claude.example/oauth/authorize?code=true&state=invented"

    @Test("hands over the URL, writes the code to stdin, and keeps it out of argv and the environment")
    func signsIn() async throws {
        let fake = try FakeClaude(mode: "good")
        defer { fake.remove() }
        let relay = Relay(code: Self.code)

        try await fake.runner(relay).run(executable: fake.script, arguments: ["auth", "login", "--claudeai"], environment: fake.environment)

        #expect(relay.shown == [URL(string: Self.url)])
        let record = try fake.record()
        #expect(record.contains("argv: auth login --claudeai"))
        #expect(record.contains("BROWSER=/usr/bin/true"), "nothing opens on the service's Mac")
        #expect(record.contains("stdin: ok"), "the code reached stdin")
        #expect(!record.contains(Self.code), "never in argv")
        #expect(!record.contains("env: has the code"), "never in the environment")
    }

    @Test("a wrong code: Claude exits nonzero and the runner says the sign-in failed")
    func wrongCode() async throws {
        let fake = try FakeClaude(mode: "good")
        defer { fake.remove() }

        await #expect(throws: ProviderAuthenticatorError.loginFailed) {
            try await fake.runner(Relay(code: "wrong#code")).run(executable: fake.script, arguments: [], environment: fake.environment)
        }
    }

    @Test("a code Claude asks for again fails at once instead of waiting out the timeout")
    func malformedCodeFailsFast() async throws {
        let fake = try FakeClaude(mode: "reprompt")
        defer { fake.remove() }
        let start = ContinuousClock.now

        await #expect(throws: ProviderAuthenticatorError.loginFailed) {
            try await fake.runner(Relay(code: "123456"), timeout: .seconds(30)).run(executable: fake.script, arguments: [], environment: fake.environment)
        }
        #expect(ContinuousClock.now - start < .seconds(10))
        try fake.expectGone()
    }

    @Test("Claude exiting before it prints a URL fails the sign-in, even with exit status 0", arguments: ["early-exit", "early-exit-ok"])
    func exitBeforeURL(mode: String) async throws {
        let fake = try FakeClaude(mode: mode)
        defer { fake.remove() }
        let relay = Relay(code: Self.code)

        await #expect(throws: ProviderAuthenticatorError.loginFailed) {
            try await fake.runner(relay).run(executable: fake.script, arguments: [], environment: fake.environment)
        }
        #expect(relay.shown.isEmpty)
    }

    @Test("Claude exiting 0 right after its URL, with no code sent, is a sign-in: a browser on this Mac finished it")
    func exitAfterURL() async throws {
        let fake = try FakeClaude(mode: "url-then-exit")
        defer { fake.remove() }
        // A tick far longer than the fake's run: the runner sees the URL and the exit together.
        let runner = PasteCodeLoginRunner(
            timeout: .seconds(10), tick: .seconds(1), showURL: { _ in }, pollCode: { nil }, checkCancelled: {}
        )
        try await runner.run(executable: fake.script, arguments: [], environment: fake.environment)
    }

    @Test("a URL split across two writes is handed over whole")
    func splitURL() async throws {
        let fake = try FakeClaude(mode: "split")
        defer { fake.remove() }
        let relay = Relay(code: Self.code)

        try await fake.runner(relay).run(executable: fake.script, arguments: [], environment: fake.environment)

        #expect(relay.shown == [URL(string: Self.url)])
    }

    @Test("output before and after the URL is drained, so Claude never blocks on a full pipe")
    func drainsFlood() async throws {
        let fake = try FakeClaude(mode: "flood")
        defer { fake.remove() }
        let relay = Relay(code: Self.code)

        try await fake.runner(relay, timeout: .seconds(30)).run(executable: fake.script, arguments: [], environment: fake.environment)

        #expect(relay.shown == [URL(string: Self.url)])
    }

    @Test("no code within the deadline: timed out, and Claude is stopped")
    func timesOut() async throws {
        let fake = try FakeClaude(mode: "good")
        defer { fake.remove() }
        let relay = Relay(code: nil)

        await #expect(throws: ProviderAuthenticatorError.timedOut) {
            try await fake.runner(relay, timeout: .seconds(3)).run(executable: fake.script, arguments: [], environment: fake.environment)
        }
        #expect(relay.shown.count == 1)
        try fake.expectGone()
    }

    @Test("Claude ignoring SIGTERM is killed")
    func killsStubbornProcess() async throws {
        let fake = try FakeClaude(mode: "stubborn")
        defer { fake.remove() }

        await #expect(throws: ProviderAuthenticatorError.timedOut) {
            try await fake.runner(Relay(code: nil), timeout: .seconds(3)).run(executable: fake.script, arguments: [], environment: fake.environment)
        }
        try fake.expectGone()
    }

    @Test("the person giving up stops the sign-in")
    func cancelled() async throws {
        let fake = try FakeClaude(mode: "good")
        defer { fake.remove() }
        let relay = Relay(code: nil, cancel: true, started: fake.recordFile)

        await #expect(throws: ProviderAuthenticatorError.loginFailed) {
            try await fake.runner(relay, timeout: .seconds(30)).run(executable: fake.script, arguments: [], environment: fake.environment)
        }
        try fake.expectGone()
    }

    @Test("giving up before Claude prints a URL stops it at once, not after the timeout")
    func cancelledBeforeURL() async throws {
        let fake = try FakeClaude(mode: "silent")
        defer { fake.remove() }
        let relay = Relay(code: nil, cancel: true, started: fake.recordFile)
        let start = ContinuousClock.now

        await #expect(throws: ProviderAuthenticatorError.loginFailed) {
            try await fake.runner(relay, timeout: .seconds(30)).run(executable: fake.script, arguments: [], environment: fake.environment)
        }
        #expect(ContinuousClock.now - start < .seconds(10))
        #expect(relay.shown.isEmpty)
        try fake.expectGone()
    }

    @Test("giving up after the code went leaves Claude to finish")
    func cancelAfterCodeIgnored() async throws {
        let fake = try FakeClaude(mode: "good")
        defer { fake.remove() }
        let relay = Relay(code: Self.code, cancelAfterCode: true)

        try await fake.runner(relay).run(executable: fake.script, arguments: [], environment: fake.environment)
        #expect(try fake.record().contains("stdin: ok"))
    }

    @Test("the URL scanner waits for the end of a link, survives a flood, and counts split prompts")
    func scanner() {
        var scanner = LoginOutputScanner()
        scanner.append([UInt8](repeating: 0x78, count: 200 * 1_024))
        scanner.append(Array("visit: \u{1B}]8;;https://claude.example/a".utf8))
        #expect(scanner.url == nil, "not ended yet")
        scanner.append(Array("bc\u{7}text\u{1B}]8;;\u{7}\nPaste code ".utf8))
        #expect(scanner.url == URL(string: "https://claude.example/abc"))
        #expect(scanner.prompts == 0)
        scanner.append(Array("here if prompted > ".utf8))
        #expect(scanner.prompts == 1, "a prompt split across two writes")
        scanner.append(Array("https://claude.example/later Paste code here".utf8))
        #expect(scanner.url == URL(string: "https://claude.example/abc"), "the first URL is kept")
        #expect(scanner.prompts == 2)
    }
}

/// Stands in for the CLI on the other device: records the URL and hands back the code.
private final class Relay: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    private let code: String?
    private let cancel: Bool
    private let cancelAfterCode: Bool
    private var handedOver = false
    /// With `cancel`: gives up only once the fake has recorded its pid, so the test can check
    /// it was stopped.
    private let started: URL?

    init(code: String?, cancel: Bool = false, cancelAfterCode: Bool = false, started: URL? = nil) {
        self.code = code
        self.cancel = cancel
        self.cancelAfterCode = cancelAfterCode
        self.started = started
    }

    private var gaveUp: Bool {
        guard cancel else { return false }
        guard let started else { return true }
        return (try? String(contentsOf: started, encoding: .utf8))?.contains("pid: ") == true
    }

    var shown: [URL] { lock.withLock { urls } }

    func show(_ url: URL) {
        lock.withLock { urls.append(url) }
    }

    func poll() throws -> String? {
        if gaveUp { throw CancellationError() }
        lock.withLock { handedOver = handedOver || code != nil }
        return code
    }

    func checkCancelled() throws {
        if gaveUp || lock.withLock({ cancelAfterCode && handedOver }) { throw CancellationError() }
    }
}

private struct FakeClaude {
    let directory: URL
    let script: URL
    let mode: String

    init(mode: String) throws {
        self.mode = mode
        directory = FileManager.default.temporaryDirectory.appending(path: "paste-code-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        script = directory.appending(path: "claude")
        try Self.source.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    var recordFile: URL { directory.appending(path: "record") }

    var environment: [String: String] {
        ["FAKE_MODE": mode, "FAKE_RECORD": recordFile.path, "FAKE_URL": PasteCodeLoginRunnerTests.url, "FAKE_CODE": PasteCodeLoginRunnerTests.code, "BROWSER": "/test/private-browser"]
    }

    func runner(_ relay: Relay, timeout: Duration = .seconds(10)) -> PasteCodeLoginRunner {
        PasteCodeLoginRunner(timeout: timeout, tick: .milliseconds(20), showURL: { relay.show($0) }, pollCode: { try relay.poll() }, checkCancelled: { try relay.checkCancelled() })
    }

    func record() throws -> String {
        try String(contentsOf: recordFile, encoding: .utf8)
    }

    /// The fake wrote its pid first thing; it must be gone (reaped) once the runner returns.
    func expectGone() throws {
        let line = try #require(record().split(separator: "\n").first { $0.hasPrefix("pid: ") })
        let pid = try #require(pid_t(line.dropFirst(5)))
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    // The expected code is read from FAKE_CODE so the comparison happens inside the fake; the
    // record only says whether it matched, so the test can check the code is nowhere in it.
    static let source = #"""
    #!/bin/bash
    # Only what the tests need: never the inherited environment, which may hold real secrets.
    { echo "pid: $$"; echo "argv: $*"; echo "BROWSER=$BROWSER"; } > "$FAKE_RECORD"
    expected="$FAKE_CODE"
    unset FAKE_CODE
    if env | grep -qF -- "$expected"; then echo "env: has the code" >> "$FAKE_RECORD"; fi
    link() { printf 'If the browser didn'"'"'t open, visit:\n\033]8;;%s\007%s\033]8;;\007\n' "$FAKE_URL" "$FAKE_URL"; }
    prompt() { printf 'Paste code here if prompted > '; }
    case "$FAKE_MODE" in
      early-exit) echo "Login failed"; exit 1 ;;
      early-exit-ok) echo "Nothing to do"; exit 0 ;;
      url-then-exit) link; echo "Login successful"; exit 0 ;;
      split) printf 'visit:\n\033]8;;%s' "${FAKE_URL:0:20}"; sleep 0.3; printf '%s\007x\033]8;;\007\n' "${FAKE_URL:20}"; prompt ;;
      flood) head -c 204800 /dev/zero | tr '\0' 'x'; echo; link; prompt; head -c 204800 /dev/zero | tr '\0' 'y' ;;
      silent) exec sleep 60 ;;
      stubborn) trap '' TERM; link; prompt; while true; do sleep 1; done ;;
      *) printf 'Opening browser to sign in\n'; link; prompt ;;
    esac
    IFS= read -r line
    if [ "$FAKE_MODE" = reprompt ]; then printf '\nInvalid code\n'; prompt; sleep 60; exit 1; fi
    if [ "$line" = "$expected" ]; then echo "stdin: ok" >> "$FAKE_RECORD"; exit 0; fi
    echo "stdin: wrong" >> "$FAKE_RECORD"
    exit 1
    """#
}
