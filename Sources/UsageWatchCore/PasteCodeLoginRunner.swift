// Runs `claude auth login` for a sign-in finished on another device, for
// `burn-control ... --paste-code` when nobody sits at the service's Mac. The sign-in URL Claude
// prints goes out through `showURL`; the code pasted on the other side comes back through
// `pollCode` and goes to the CLI's stdin. The code is never in argv, the environment or a log.
import Darwin
import Foundation

public struct PasteCodeLoginRunner: LoginCommandRunning {
    /// Hands the sign-in URL to whoever will open it. Called once.
    let showURL: @Sendable (URL) throws -> Void
    /// The pasted code once it has arrived, nil while still waiting. Must not block; throws
    /// when the person gave up.
    let pollCode: @Sendable () throws -> String?
    /// Throws when the person gave up. Checked every tick until the code is sent, so giving up
    /// before Claude prints a URL stops it too; after that, Claude is left to finish.
    let checkCancelled: @Sendable () throws -> Void
    /// The same five minutes as the browser sign-in, over the whole run.
    let timeout: Duration
    let tick: Duration

    public init(
        timeout: Duration = .seconds(300),
        tick: Duration = .milliseconds(50),
        showURL: @escaping @Sendable (URL) throws -> Void,
        pollCode: @escaping @Sendable () throws -> String?,
        checkCancelled: @escaping @Sendable () throws -> Void = {}
    ) {
        self.timeout = timeout
        self.tick = tick
        self.showURL = showURL
        self.pollCode = pollCode
        self.checkCancelled = checkCancelled
    }

    public func run(executable: URL, arguments: [String], environment: [String: String]) async throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        var merged = ProcessInfo.processInfo.environment
        merged.merge(environment) { _, updated in updated }
        // Nothing opens on this Mac; the URL goes to where the person is instead.
        merged["BROWSER"] = "/usr/bin/true"
        process.environment = merged
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting.fileDescriptor
        let reader = output.fileHandleForReading.fileDescriptor
        // A CLI that exits before reading must not kill the service with SIGPIPE, and reads
        // must never block the loop.
        _ = fcntl(writer, F_SETNOSIGPIPE, 1)
        _ = fcntl(reader, F_SETFL, fcntl(reader, F_GETFL) | O_NONBLOCK)
        try process.run()
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        defer {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
        }

        var scanner = LoginOutputScanner()
        var phase = Phase.waitingForURL
        let deadline = ContinuousClock.now + timeout
        do {
            while true {
                Self.drain(reader, into: &scanner)
                if !process.isRunning {
                    guard process.terminationStatus == 0 else { throw ProviderAuthenticatorError.loginFailed }
                    // No URL means no sign-in happened, whatever the exit status says. After the URL,
                    // a clean exit is success even with no code sent: a browser on this Mac can
                    // finish through Claude's local callback. The caller still checks the account.
                    guard scanner.url != nil else { throw ProviderAuthenticatorError.loginFailed }
                    return
                }
                switch phase {
                case .waitingForURL, .waitingForCode:
                    try checkCancelled()
                case .sent:
                    break
                }
                switch phase {
                case .waitingForURL:
                    if let url = scanner.url {
                        try showURL(url)
                        phase = .waitingForCode
                    }
                case .waitingForCode:
                    if let code = try pollCode() {
                        let line = Data((code + "\n").utf8)
                        let written = line.withUnsafeBytes { Darwin.write(writer, $0.baseAddress, $0.count) }
                        guard written == line.count else { throw ProviderAuthenticatorError.loginFailed }
                        try? input.fileHandleForWriting.close()
                        phase = .sent(prompts: scanner.prompts)
                    }
                case let .sent(prompts):
                    // Claude asks again when it refuses the code's format, and then waits on.
                    guard scanner.prompts <= prompts else { throw ProviderAuthenticatorError.loginFailed }
                }
                guard ContinuousClock.now < deadline else { throw ProviderAuthenticatorError.timedOut }
                try await Task.sleep(for: tick)
            }
        } catch {
            Self.stop(process)
            throw error as? ProviderAuthenticatorError ?? .loginFailed
        }
    }

    private enum Phase {
        case waitingForURL
        case waitingForCode
        case sent(prompts: Int)
    }

    private static func drain(_ descriptor: Int32, into scanner: inout LoginOutputScanner) {
        var buffer = [UInt8](repeating: 0, count: 16 * 1_024)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            guard count > 0 else {
                if count < 0, errno == EINTR { continue }
                return
            }
            scanner.append(buffer.prefix(count))
        }
    }

    /// SIGTERM, then SIGKILL after a second, then reap.
    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(1)
        while process.isRunning, Date() < deadline { usleep(10_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
    }
}

/// Finds the sign-in URL and counts the paste prompts in what `claude auth login` prints, as
/// it arrives. Keeps only a small unread tail (a URL or prompt split across two writes), never
/// the whole output, so a flood of output costs nothing and nothing is kept for a log.
struct LoginOutputScanner {
    private(set) var url: URL?
    /// How many times Claude has asked for the code.
    private(set) var prompts = 0
    private var tail: [UInt8] = []
    /// Longer than any sign-in URL; a "URL" that never ends within it is dropped.
    static let tailLimit = 8 * 1_024
    private static let scheme = Array("https://".utf8)
    private static let prompt = Array("Paste code here".utf8)

    mutating func append(_ chunk: some Sequence<UInt8>) {
        tail.append(contentsOf: chunk)
        if url == nil, let start = tail.firstRange(of: Self.scheme) {
            // Complete only once followed by the BEL or ESC that closes an OSC 8 link, or by
            // whitespace, so a URL split across two writes is never cut short.
            guard let end = tail[start.lowerBound...].firstIndex(where: Self.endsURL) else {
                tail.removeSubrange(..<start.lowerBound)
                if tail.count > Self.tailLimit { tail.removeAll() }
                return
            }
            url = URL(string: String(decoding: tail[start.lowerBound..<end], as: UTF8.self))
            tail.removeSubrange(..<end)
        }
        while let found = tail.firstRange(of: Self.prompt) {
            prompts += 1
            tail.removeSubrange(..<found.upperBound)
        }
        // Keep just enough to finish a scheme or prompt cut off at the end of this write.
        let keep = Self.prompt.count - 1
        if tail.count > keep { tail.removeFirst(tail.count - keep) }
    }

    private static func endsURL(_ byte: UInt8) -> Bool {
        [0x07, 0x1B, 0x20, 0x09, 0x0A, 0x0D].contains(byte)
    }
}
