// The bridge for `--paste-code`, when the command runs over SSH and nobody sits at the
// service's Mac: the service publishes Claude's sign-in URL as a file and makes a FIFO for the
// code; the command prints the URL and writes the pasted code into the FIFO. The code passes
// through kernel memory only and never lands in a file, so nothing outlives the sign-in, even
// a crash. All of it lives in `control/signin/` (0700), cleared when the action ends and on
// every start.
import Darwin
import Foundation
import UsageWatchCore

/// Paths for one request's sign-in. Both sides build it from the request id.
public struct ControlSignInFiles: Equatable, Sendable {
    public let directory: URL
    public let id: String

    /// Nil unless `id` is a UUID, so it can never name a path outside the folder.
    public init?(directory: URL, id: String) {
        guard UUID(uuidString: id) != nil else { return nil }
        self.directory = directory
        self.id = id
    }

    var url: URL { directory.appending(path: "\(id).url") }
    var code: URL { directory.appending(path: "\(id).code") }
    var cancel: URL { directory.appending(path: "\(id).cancel") }

    /// What a pasted code may be: 1-512 characters, no whitespace or control characters.
    static func validCode(_ code: String) -> Bool {
        (1...512).contains(code.count)
            && code.unicodeScalars.allSatisfy {
                !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
            }
    }

    /// Removes the URL, the FIFO and any cancel note.
    func remove() {
        for file in [url, code, cancel] { unlink(file.path) }
    }
}

/// The service's side, for one sign-in. Not thread-safe; the login runner calls it from one task.
final class ControlSignInChannel: @unchecked Sendable {
    let files: ControlSignInFiles
    private var reader: Int32 = -1
    private var received: [UInt8] = []

    init(files: ControlSignInFiles) {
        self.files = files
    }

    deinit { close() }

    /// The login runner for this sign-in: Claude's URL goes out through `publish`, the code
    /// comes back through `pollCode`.
    var loginRunner: PasteCodeLoginRunner {
        PasteCodeLoginRunner(
            showURL: { try self.publish($0) },
            pollCode: { try self.pollCode() },
            checkCancelled: { try self.checkCancelled() }
        )
    }

    /// Throws once the command gave up (a cancel note), from the start of the sign-in on.
    func checkCancelled() throws {
        if FileManager.default.fileExists(atPath: files.cancel.path) { throw ControlSignInError.cancelled }
    }

    /// Makes the FIFO and opens it for reading, then publishes the URL, so the command never
    /// sees a URL without a reader waiting behind it.
    func publish(_ url: URL) throws {
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        unlink(files.code.path)
        guard mkfifo(files.code.path, 0o600) == 0 else { throw ControlSignInError.unavailable }
        reader = open(files.code.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard reader >= 0 else { throw ControlSignInError.unavailable }
        // 0600 like the FIFO, whatever the umask, and renamed in whole.
        let temporary = files.directory.appending(path: ".\(files.id).url.tmp")
        guard
            FileManager.default.createFile(atPath: temporary.path, contents: Data(url.absoluteString.utf8), attributes: [.posixPermissions: 0o600]),
            rename(temporary.path, files.url.path) == 0
        else {
            unlink(temporary.path)
            throw ControlSignInError.unavailable
        }
    }

    /// The code once a whole line has arrived; nil while waiting. Throws when the command gave
    /// up (a cancel note) or the code is not one Burn passes on. The FIFO is gone once a line
    /// is read, so nothing more can be written.
    func pollCode() throws -> String? {
        try checkCancelled()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while reader >= 0 {
            let count = Darwin.read(reader, &buffer, buffer.count)
            guard count > 0 else { break }
            received.append(contentsOf: buffer.prefix(count))
            guard received.count <= 1_024 else { throw ControlSignInError.invalidCode }
        }
        guard let newline = received.firstIndex(of: 0x0A) else { return nil }
        let code = String(decoding: received[..<newline], as: UTF8.self)
        received = []
        close()
        unlink(files.code.path)
        guard ControlSignInFiles.validCode(code) else { throw ControlSignInError.invalidCode }
        return code
    }

    /// When the action ends, however it ends.
    func finish() {
        close()
        files.remove()
    }

    private func close() {
        if reader >= 0 { Darwin.close(reader) }
        reader = -1
    }
}

/// The command's side of the files.
enum ControlSignInRelay {
    /// The URL the service published, once it is there.
    static func url(_ files: ControlSignInFiles) -> URL? {
        guard
            let data = try? Data(contentsOf: files.url),
            let url = URL(string: String(decoding: data, as: UTF8.self)),
            url.scheme == "https"
        else { return nil }
        return url
    }

    /// Writes the code into the service's FIFO. Only ever opens an existing FIFO with a reader
    /// behind it, never creates a file, so a late paste writes nothing anywhere.
    static func send(_ code: String, to files: ControlSignInFiles) throws {
        let writer = open(files.code.path, O_WRONLY | O_NONBLOCK | O_NOFOLLOW)
        guard writer >= 0 else { throw ControlSignInError.notWaiting }
        defer { Darwin.close(writer) }
        // The service may close its end between the open and the write: EPIPE, not a SIGPIPE
        // that kills the command.
        _ = fcntl(writer, F_SETNOSIGPIPE, 1)
        var status = stat()
        guard fstat(writer, &status) == 0, status.st_mode & S_IFMT == S_IFIFO else { throw ControlSignInError.notWaiting }
        let line = Array((code + "\n").utf8)
        guard Darwin.write(writer, line, line.count) == line.count else { throw ControlSignInError.notWaiting }
    }

    /// Tells the service to stop waiting for a code. Holds nothing.
    static func cancel(_ files: ControlSignInFiles) {
        FileManager.default.createFile(atPath: files.cancel.path, contents: nil, attributes: [.posixPermissions: 0o600])
    }
}

enum ControlSignInError: Error, Equatable {
    case unavailable
    case cancelled
    case invalidCode
    case notWaiting
}

/// Where the command reads the pasted code from. Never blocks: polled from the answer loop.
protocol CodePrompt: AnyObject {
    /// Hides what is typed.
    func start()
    /// A whole line once typed, `.eof` when input ended, nil while waiting.
    func poll() -> CodePromptInput?
    /// Shows what is typed again and drops anything typed but not yet read, so half a code
    /// never reaches the shell. Safe to call more than once.
    func restore()
}

enum CodePromptInput: Equatable {
    case line(String)
    case eof
}

/// The terminal: echo off, canonical mode kept so a line arrives whole.
final class TerminalCodePrompt: CodePrompt {
    private let descriptor: Int32
    private var saved: termios?
    private var pending: [UInt8] = []

    init(descriptor: Int32 = STDIN_FILENO) {
        self.descriptor = descriptor
    }

    func start() {
        var settings = termios()
        guard saved == nil, tcgetattr(descriptor, &settings) == 0 else { return }
        saved = settings
        settings.c_lflag &= ~tcflag_t(ECHO)
        tcsetattr(descriptor, TCSANOW, &settings)
    }

    func poll() -> CodePromptInput? {
        var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard Darwin.poll(&ready, 1, 0) > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: 1_024)
        let count = Darwin.read(descriptor, &buffer, buffer.count)
        if count < 0 { return errno == EAGAIN || errno == EINTR ? nil : .eof }
        if count == 0 { return .eof }
        pending.append(contentsOf: buffer.prefix(count))
        // A line far longer than any code is handed over as it is, for the caller to refuse.
        guard let newline = pending.firstIndex(of: 0x0A) ?? (pending.count > 4_096 ? pending.endIndex : nil) else { return nil }
        let line = String(decoding: pending[..<newline], as: UTF8.self)
        pending.removeSubrange(..<min(newline + 1, pending.endIndex))
        return .line(line)
    }

    func restore() {
        guard var settings = saved else { return }
        // Drop unread input: a partly typed code would otherwise echo and run as a shell
        // command once the command exits. Not TCSAFLUSH, which first waits for output to drain
        // and so can hang on a dead SSH session.
        tcflush(descriptor, TCIFLUSH)
        tcsetattr(descriptor, TCSANOW, &settings)
        saved = nil
        pending = []
    }
}

/// The command's half of `--paste-code`, ticked from the loop that waits for the answer:
/// prints the URL once the service publishes it, then reads the code and sends it.
@MainActor
final class ControlPasteRelay {
    enum State: Equatable {
        case waitingForURL
        case prompting
        /// The code went, or the person gave up: nothing more to do but wait for the answer.
        case done
    }

    let files: ControlSignInFiles
    private let prompt: any CodePrompt
    private let output: (String) -> Void
    private(set) var state = State.waitingForURL
    /// When input ended before a code: the service was told to stop, so its answer should
    /// come at once. The command stops waiting soon after even if it never does.
    private(set) var gaveUpAt: Date?

    init(files: ControlSignInFiles, prompt: any CodePrompt, output: @escaping (String) -> Void) {
        self.files = files
        self.prompt = prompt
        self.output = output
    }

    func tick() {
        switch state {
        case .waitingForURL:
            guard let url = ControlSignInRelay.url(files) else { return }
            output("Open this link on any device and sign in:\n\(url.absoluteString)\n\nPaste the code: ")
            prompt.start()
            state = .prompting
        case .prompting:
            switch prompt.poll() {
            case nil:
                return
            case .eof:
                prompt.restore()
                ControlSignInRelay.cancel(files)
                output("\nInput ended before a code was pasted.\n")
                state = .done
                gaveUpAt = Date()
            case .line(let line):
                let code = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !code.isEmpty else {
                    output("\nPaste the code: ")
                    return
                }
                guard ControlSignInFiles.validCode(code) else {
                    output("\nThat is not a sign-in code. Paste the code: ")
                    return
                }
                prompt.restore()
                do {
                    try ControlSignInRelay.send(code, to: files)
                    output("\nCode sent. Finishing sign-in...\n")
                } catch {
                    output("\nThe service is no longer waiting for a code.\n")
                }
                state = .done
            }
        case .done:
            return
        }
    }

    /// The answer came: shows typing again. The service has already stopped waiting.
    func finish() {
        prompt.restore()
        if state == .prompting { output("\n") }
        state = .done
    }

    /// Interrupted: shows typing again and tells the service to stop waiting for a code.
    func cancel() {
        prompt.restore()
        if state != .done { ControlSignInRelay.cancel(files) }
        state = .done
    }
}
