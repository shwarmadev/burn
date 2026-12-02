// The `--paste-code` bridge: the service's channel (URL file and code FIFO), the command's
// relay and prompt, and the two joined to the login runner with a fake `claude`. Every
// directory is a scratch one; nothing here runs the real `claude auth login`.
import Darwin
import Foundation
import Testing
import UsageWatchCore
@testable import BurnControl

@Suite("Paste-code bridge")
struct ControlSignInTests {
    static let url = URL(string: "https://claude.example/oauth/authorize?state=invented")!
    static let code = "invented-code#invented-state"

    static func files() throws -> ControlSignInFiles {
        let directory = FileManager.default.temporaryDirectory.appending(path: "signin-\(UUID().uuidString)/signin")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return try #require(ControlSignInFiles(directory: directory, id: UUID().uuidString))
    }

    /// Removes the scratch folder `files()` made.
    static func remove(_ files: ControlSignInFiles) {
        try? FileManager.default.removeItem(at: files.directory.deletingLastPathComponent())
    }

    static func contents(_ files: ControlSignInFiles) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: files.directory.path).sorted()
    }

    @Test("only a UUID names sign-in files")
    func idsAreUUIDs() {
        let directory = URL(filePath: "/x")
        for id in ["", "../requests/a", "a/b", "not-a-uuid", "\(UUID().uuidString)/.."] {
            #expect(ControlSignInFiles(directory: directory, id: id) == nil, "\(id)")
        }
        #expect(ControlSignInFiles(directory: directory, id: UUID().uuidString) != nil)
    }

    @Test("what counts as a code")
    func validCodes() {
        #expect(ControlSignInFiles.validCode(Self.code))
        #expect(ControlSignInFiles.validCode(String(repeating: "a", count: 512)))
        for bad in ["", "two words", "tab\there", "new\nline", "bell\u{7}", String(repeating: "a", count: 513)] {
            #expect(!ControlSignInFiles.validCode(bad), "\(bad.debugDescription)")
        }
    }

    @Test("the URL goes out, the code comes back through the FIFO, and nothing is left")
    func roundTrip() throws {
        let files = try Self.files()
        defer { Self.remove(files) }
        let channel = ControlSignInChannel(files: files)
        #expect(ControlSignInRelay.url(files) == nil, "nothing before the service publishes")

        try channel.publish(Self.url)
        #expect(ControlSignInRelay.url(files) == Self.url)
        let urlFile = try FileManager.default.attributesOfItem(atPath: files.url.path)
        #expect((urlFile[.posixPermissions] as? Int) == 0o600)
        let fifo = try FileManager.default.attributesOfItem(atPath: files.code.path)
        #expect(isFIFO(files.code))
        #expect((fifo[.posixPermissions] as? Int) == 0o600)
        #expect(try channel.pollCode() == nil, "waiting")

        try ControlSignInRelay.send(Self.code, to: files)
        #expect(try channel.pollCode() == Self.code)
        #expect(!FileManager.default.fileExists(atPath: files.code.path), "the FIFO is gone once the code is read")
        #expect(throws: ControlSignInError.notWaiting) { try ControlSignInRelay.send("second", to: files) }

        channel.finish()
        #expect(try Self.contents(files).isEmpty)
    }

    @Test("a code written in pieces is read once whole")
    func pieces() throws {
        let files = try Self.files()
        defer { Self.remove(files) }
        let channel = ControlSignInChannel(files: files)
        defer { channel.finish() }
        try channel.publish(Self.url)
        let writer = open(files.code.path, O_WRONLY | O_NONBLOCK)
        try #require(writer >= 0)
        defer { close(writer) }
        _ = write(writer, "invented-", 9)
        #expect(try channel.pollCode() == nil)
        _ = write(writer, "code\n", 5)
        #expect(try channel.pollCode() == "invented-code")
    }

    @Test("a code Burn would not pass on is refused, and so is a flood")
    func refusesBadInput() throws {
        for input in ["two words\n", String(repeating: "a", count: 2_000) + "\n"] {
            let files = try Self.files()
            defer { Self.remove(files) }
        defer { Self.remove(files) }
            let channel = ControlSignInChannel(files: files)
            defer { channel.finish() }
            try channel.publish(Self.url)
            let writer = open(files.code.path, O_WRONLY | O_NONBLOCK)
            try #require(writer >= 0)
            let bytes = Array(input.utf8)
            _ = write(writer, bytes, bytes.count)
            close(writer)
            #expect(throws: ControlSignInError.invalidCode) { try channel.pollCode() }
        }
    }

    @Test("the command giving up stops the wait, before the URL too")
    func cancelStops() throws {
        let files = try Self.files()
        defer { Self.remove(files) }
        let channel = ControlSignInChannel(files: files)
        try channel.checkCancelled()
        ControlSignInRelay.cancel(files)
        let note = try FileManager.default.attributesOfItem(atPath: files.cancel.path)
        #expect((note[.posixPermissions] as? Int) == 0o600)
        #expect(throws: ControlSignInError.cancelled) { try channel.checkCancelled() }
        try channel.publish(Self.url)
        #expect(throws: ControlSignInError.cancelled) { try channel.pollCode() }
        channel.finish()
        #expect(try Self.contents(files).isEmpty)
    }

    @Test("a paste nobody waits for writes nothing anywhere")
    func lateSend() throws {
        let files = try Self.files()
        defer { Self.remove(files) }
        // Never published.
        #expect(throws: ControlSignInError.notWaiting) { try ControlSignInRelay.send(Self.code, to: files) }
        #expect(try Self.contents(files).isEmpty)

        // Published, then the action ended.
        let channel = ControlSignInChannel(files: files)
        try channel.publish(Self.url)
        channel.finish()
        #expect(throws: ControlSignInError.notWaiting) { try ControlSignInRelay.send(Self.code, to: files) }
        #expect(try Self.contents(files).isEmpty)

        // A FIFO with no reader behind it.
        #expect(mkfifo(files.code.path, 0o600) == 0)
        #expect(throws: ControlSignInError.notWaiting) { try ControlSignInRelay.send(Self.code, to: files) }
        unlink(files.code.path)
    }

    @Test("the code is only ever written into a FIFO: never a file or through a link")
    func onlyIntoAFIFO() throws {
        let files = try Self.files()
        defer { Self.remove(files) }
        try Data().write(to: files.code)
        #expect(throws: ControlSignInError.notWaiting) { try ControlSignInRelay.send(Self.code, to: files) }
        #expect(try Data(contentsOf: files.code).isEmpty)
        unlink(files.code.path)

        // A link to another FIFO someone is reading: the code must not go down it.
        let target = files.directory.appending(path: "elsewhere")
        #expect(mkfifo(target.path, 0o600) == 0)
        let reader = open(target.path, O_RDONLY | O_NONBLOCK)
        try #require(reader >= 0)
        defer { close(reader) }
        try FileManager.default.createSymbolicLink(at: files.code, withDestinationURL: target)
        #expect(throws: ControlSignInError.notWaiting) { try ControlSignInRelay.send(Self.code, to: files) }
        var buffer = [UInt8](repeating: 0, count: 64)
        #expect(read(reader, &buffer, buffer.count) <= 0, "nothing reached the other reader")
    }

    @Test("only an https URL is shown")
    func httpsOnly() throws {
        let files = try Self.files()
        defer { Self.remove(files) }
        for text in ["http://claude.example/x", "file:///etc/passwd", "not a url"] {
            try Data(text.utf8).write(to: files.url)
            #expect(ControlSignInRelay.url(files) == nil, "\(text)")
        }
    }

    @Test("the channel's runner signs in with a fake claude and the code the command sent")
    func runnerSignsIn() async throws {
        let files = try Self.files()
        defer { Self.remove(files) }
        let fake = try FakeClaude(directory: files.directory.deletingLastPathComponent())
        let channel = ControlSignInChannel(files: files)
        defer { channel.finish() }
        let command = Task.detached {
            // The command's side: wait for the URL, then send the code.
            for _ in 0..<200 {
                if let url = ControlSignInRelay.url(files) {
                    try ControlSignInRelay.send(Self.code, to: files)
                    return url
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw ControlSignInError.unavailable
        }

        try await channel.loginRunner.run(executable: fake.script, arguments: ["auth", "login", "--claudeai"], environment: fake.environment)

        #expect(try await command.value == Self.url)
        let record = try fake.record()
        #expect(record.contains("stdin: ok"))
        #expect(!record.contains(Self.code))
        #expect(!record.contains("env: has the code"), "never in the environment")
        channel.finish()
        #expect(try Self.contents(files).isEmpty)
    }

    @Test("the command cancelling ends the fake claude's sign-in as failed")
    func runnerCancelled() async throws {
        let files = try Self.files()
        defer { Self.remove(files) }
        let fake = try FakeClaude(directory: files.directory.deletingLastPathComponent())
        let channel = ControlSignInChannel(files: files)
        defer { channel.finish() }
        let command = Task.detached {
            for _ in 0..<200 {
                if ControlSignInRelay.url(files) != nil { return ControlSignInRelay.cancel(files) }
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        await #expect(throws: ProviderAuthenticatorError.loginFailed) {
            try await channel.loginRunner.run(executable: fake.script, arguments: [], environment: fake.environment)
        }
        try await command.value
        #expect(!(try fake.record().contains("stdin:")), "no code reached claude")
    }
}

private func isFIFO(_ url: URL) -> Bool {
    var status = stat()
    return lstat(url.path, &status) == 0 && status.st_mode & S_IFMT == S_IFIFO
}

/// A `claude` that prints the shape 2.1.332 prints and reads the code from stdin.
private struct FakeClaude {
    let script: URL
    let recordFile: URL

    init(directory: URL) throws {
        script = directory.appending(path: "claude")
        recordFile = directory.appending(path: "record")
        try #"""
        #!/bin/bash
        : > "$FAKE_RECORD"
        expected="$FAKE_CODE"
        unset FAKE_CODE
        if env | grep -qF -- "$expected"; then echo "env: has the code" >> "$FAKE_RECORD"; fi
        printf 'visit:\n\033]8;;%s\007%s\033]8;;\007\nPaste code here if prompted > ' "$FAKE_URL" "$FAKE_URL"
        IFS= read -r line
        if [ "$line" = "$expected" ]; then echo "stdin: ok" >> "$FAKE_RECORD"; exit 0; fi
        echo "stdin: wrong" >> "$FAKE_RECORD"
        exit 1
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    var environment: [String: String] {
        ["FAKE_RECORD": recordFile.path, "FAKE_URL": ControlSignInTests.url.absoluteString, "FAKE_CODE": ControlSignInTests.code]
    }

    func record() throws -> String {
        try String(contentsOf: recordFile, encoding: .utf8)
    }
}

/// Typed lines handed over one poll at a time.
fileprivate final class FakePrompt: CodePrompt {
    var inputs: [CodePromptInput?]
    private(set) var hidden = false
    private(set) var starts = 0

    init(_ inputs: [CodePromptInput?]) {
        self.inputs = inputs
    }

    func start() {
        hidden = true
        starts += 1
    }

    func poll() -> CodePromptInput? {
        inputs.isEmpty ? nil : inputs.removeFirst()
    }

    func restore() {
        hidden = false
    }
}

@MainActor
@Suite("Paste-code relay")
struct ControlPasteRelayTests {
    final class Output {
        var text = ""
    }

    fileprivate static func relay(_ inputs: [CodePromptInput?]) throws -> (ControlPasteRelay, FakePrompt, Output, ControlSignInChannel) {
        let files = try ControlSignInTests.files()
        let prompt = FakePrompt(inputs)
        let output = Output()
        let relay = ControlPasteRelay(files: files, prompt: prompt) { output.text += $0 }
        return (relay, prompt, output, ControlSignInChannel(files: files))
    }

    @Test("prints the URL once, asks again for an empty or bad line, then sends the code")
    func sendsTheCode() throws {
        let (relay, prompt, output, channel) = try Self.relay([nil, .line(""), .line("two words"), .line("  \(ControlSignInTests.code)  ")])
        defer { ControlSignInTests.remove(channel.files) }
        defer { channel.finish() }
        relay.tick()
        #expect(output.text.isEmpty, "nothing until the service publishes")
        #expect(relay.state == .waitingForURL)

        try channel.publish(ControlSignInTests.url)
        relay.tick()
        #expect(output.text == "Open this link on any device and sign in:\n\(ControlSignInTests.url.absoluteString)\n\nPaste the code: ")
        #expect(prompt.hidden, "typing is hidden")
        for _ in 0..<4 { relay.tick() }
        #expect(output.text.hasSuffix("\nPaste the code: \nThat is not a sign-in code. Paste the code: \nCode sent. Finishing sign-in...\n"))
        #expect(!prompt.hidden, "typing shows again once the code went")
        #expect(prompt.starts == 1)
        #expect(relay.state == .done)
        #expect(relay.gaveUpAt == nil)
        #expect(try channel.pollCode() == ControlSignInTests.code)
        #expect(!output.text.contains(ControlSignInTests.code), "the code is never printed")

        relay.tick()
        relay.finish()
        #expect(!output.text.hasSuffix("\n\n"), "nothing more once done")
    }

    @Test("input ending before a code tells the service to stop")
    func eofCancels() throws {
        let (relay, prompt, output, channel) = try Self.relay([.eof])
        defer { ControlSignInTests.remove(channel.files) }
        defer { channel.finish() }
        try channel.publish(ControlSignInTests.url)
        relay.tick()
        relay.tick()
        #expect(output.text.hasSuffix("\nInput ended before a code was pasted.\n"))
        #expect(relay.gaveUpAt != nil, "the command stops waiting soon")
        #expect(!prompt.hidden)
        #expect(throws: ControlSignInError.cancelled) { try channel.pollCode() }
    }

    @Test("a service that stopped waiting is reported, not retried")
    func serviceGone() throws {
        let (relay, _, output, channel) = try Self.relay([.line(ControlSignInTests.code)])
        defer { ControlSignInTests.remove(channel.files) }
        try channel.publish(ControlSignInTests.url)
        relay.tick()
        channel.finish()
        // The URL file is gone too, but the relay already showed it.
        relay.tick()
        #expect(output.text.hasSuffix("\nThe service is no longer waiting for a code.\n"))
        #expect(relay.state == .done)
    }

    @Test("an answer while prompting shows typing again and ends the prompt line")
    func finishWhilePrompting() throws {
        let (relay, prompt, output, channel) = try Self.relay([])
        defer { ControlSignInTests.remove(channel.files) }
        defer { channel.finish() }
        try channel.publish(ControlSignInTests.url)
        relay.tick()
        relay.finish()
        #expect(!prompt.hidden)
        #expect(output.text.hasSuffix("Paste the code: \n"))
        #expect(try channel.pollCode() == nil, "finish leaves the service alone")
    }

    @Test("an interrupt shows typing again and tells the service to stop, unless the code went")
    func cancel() throws {
        let (relay, prompt, _, channel) = try Self.relay([])
        defer { ControlSignInTests.remove(channel.files) }
        defer { channel.finish() }
        try channel.publish(ControlSignInTests.url)
        relay.tick()
        relay.cancel()
        #expect(!prompt.hidden)
        #expect(throws: ControlSignInError.cancelled) { try channel.pollCode() }

        let (sent, _, _, other) = try Self.relay([.line(ControlSignInTests.code)])

        defer { ControlSignInTests.remove(other.files) }
        defer { other.finish() }
        try other.publish(ControlSignInTests.url)
        sent.tick()
        sent.tick()
        sent.cancel()
        #expect(!FileManager.default.fileExists(atPath: sent.files.cancel.path))
    }
}

@MainActor
@Suite("Interrupting a paste-code command")
struct ControlInterruptTests {
    @Test("a lost SSH session counts as an interrupt only with --paste-code")
    func signals() {
        #expect(ControlCommand.interruptSignals(pasteCode: false) == [SIGINT, SIGTERM])
        #expect(ControlCommand.interruptSignals(pasteCode: true) == [SIGINT, SIGTERM, SIGHUP])
    }

    fileprivate static func setUp(claimed: Bool) throws -> (ControlQueue, ControlRequest, ControlPasteRelay, FakePrompt, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "interrupt-\(UUID().uuidString)")
        let queue = ControlQueue(directory: root)
        try queue.prepare()
        let request = ControlRequest(action: .addClaude, pasteCode: true)
        try queue.submit(request)
        if claimed { _ = queue.claim() }
        let files = try #require(ControlSignInFiles(directory: queue.signIn, id: request.id))
        let prompt = FakePrompt([])
        let relay = ControlPasteRelay(files: files, prompt: prompt) { _ in }
        try Data(ControlSignInTests.url.absoluteString.utf8).write(to: files.url)
        relay.tick()
        #expect(prompt.hidden)
        return (queue, request, relay, prompt, root)
    }

    @Test("before the service took it: taken back, typing shown again, nothing told to the service")
    func beforeClaim() throws {
        let (queue, request, relay, prompt, root) = try Self.setUp(claimed: false)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(ControlCommand.interrupted(request, queue: queue, relay: relay) == "Cancelled; the request was not run.")
        #expect(!prompt.hidden)
        #expect(!FileManager.default.fileExists(atPath: relay.files.cancel.path))
        #expect(queue.claim().isEmpty, "it can never run later")
    }

    @Test("after the service took it: typing shown again and the sign-in told to stop")
    func afterClaim() throws {
        let (queue, request, relay, prompt, root) = try Self.setUp(claimed: true)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(ControlCommand.interrupted(request, queue: queue, relay: relay).hasPrefix("Interrupted, but the service already took the request."))
        #expect(!prompt.hidden)
        #expect(FileManager.default.fileExists(atPath: relay.files.cancel.path))
    }
}

@Suite("Terminal code prompt")
struct TerminalCodePromptTests {
    @Test("on a real terminal: typing is hidden, a line is read, settings come back, Ctrl-D ends input")
    func pty() throws {
        var main: Int32 = -1
        var terminal: Int32 = -1
        try #require(openpty(&main, &terminal, nil, nil, nil) == 0)
        defer {
            close(main)
            close(terminal)
        }
        _ = fcntl(main, F_SETFL, fcntl(main, F_GETFL) | O_NONBLOCK)
        func echoes() -> Bool {
            var settings = termios()
            tcgetattr(terminal, &settings)
            return settings.c_lflag & tcflag_t(ECHO) != 0
        }
        func type(_ text: String) {
            let bytes = Array(text.utf8)
            _ = write(main, bytes, bytes.count)
        }
        func poll(_ prompt: TerminalCodePrompt) -> CodePromptInput? {
            for _ in 0..<100 {
                if let input = prompt.poll() { return input }
                usleep(10_000)
            }
            return nil
        }
        #expect(echoes())

        let prompt = TerminalCodePrompt(descriptor: terminal)
        prompt.start()
        #expect(!echoes())
        #expect(prompt.poll() == nil, "nothing typed yet")
        type("invented-code\n")
        #expect(poll(prompt) == .line("invented-code"))
        var buffer = [UInt8](repeating: 0, count: 256)
        #expect(read(main, &buffer, buffer.count) <= 0, "the code was not echoed back")

        prompt.restore()
        #expect(echoes())
        prompt.restore()
        #expect(echoes(), "safe to call twice")

        // Half a code typed when the answer comes: dropped, never left for the shell.
        let partial = TerminalCodePrompt(descriptor: terminal)
        partial.start()
        type("half-a-co")
        usleep(50_000)
        #expect(partial.poll() == nil, "no whole line yet")
        partial.restore()
        _ = read(main, &buffer, buffer.count)
        _ = fcntl(terminal, F_SETFL, fcntl(terminal, F_GETFL) | O_NONBLOCK)
        type("\n")
        usleep(50_000)
        let count = read(terminal, &buffer, buffer.count)
        #expect(count == 1 && buffer[0] == 0x0A, "only the new line is read, not the half code")
        _ = fcntl(terminal, F_SETFL, fcntl(terminal, F_GETFL) & ~O_NONBLOCK)

        let second = TerminalCodePrompt(descriptor: terminal)
        second.start()
        type("\u{4}")
        #expect(poll(second) == .eof)
        second.restore()
        #expect(echoes())
    }
}
