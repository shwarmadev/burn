import Darwin
import Dispatch
import Foundation

public struct CommandRequest: Equatable, Sendable {
    public let executable: URL
    public let arguments: [String]
    public let standardInput: Data?
    public let timeout: TimeInterval
    /// Replaces the inherited environment when set. A GUI app's PATH is bare, and a
    /// tool such as npm needs node beside it to run at all.
    public let environment: [String: String]?

    public init(
        executable: URL,
        arguments: [String],
        standardInput: Data?,
        timeout: TimeInterval,
        environment: [String: String]? = nil
    ) {
        self.executable = executable
        self.arguments = arguments
        self.standardInput = standardInput
        self.timeout = timeout
        self.environment = environment
    }
}

public struct CommandResult: Equatable, Sendable {
    public let standardOutput: Data
    public let standardError: Data
    public let exitCode: Int32

    public init(standardOutput: Data, standardError: Data = Data(), exitCode: Int32) {
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.exitCode = exitCode
    }
}

public protocol SecureCommandRunning: Sendable {
    func run(_ request: CommandRequest) async throws -> CommandResult
}

public enum CommandRunnerError: Error, Equatable, Sendable {
    case launchFailed
    case timedOut
}

public struct FoundationSecureCommandRunner: SecureCommandRunning {
    public init() {}

    public func run(_ request: CommandRequest) async throws -> CommandResult {
        try await Task.detached(priority: .userInitiated) {
            try Self.runSynchronously(request)
        }.value
    }

    private static func runSynchronously(_ request: CommandRequest) throws -> CommandResult {
        let process = Process()
        let output = Pipe()
        let errors = Pipe()
        let input = request.standardInput == nil ? nil : Pipe()
        let completion = DispatchSemaphore(value: 0)

        process.executableURL = request.executable
        process.arguments = request.arguments
        if let environment = request.environment {
            process.environment = environment
        }
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = input
        process.terminationHandler = { _ in completion.signal() }
        do {
            try process.run()
        } catch {
            throw CommandRunnerError.launchFailed
        }

        if let standardInput = request.standardInput {
            input?.fileHandleForWriting.write(standardInput)
            try? input?.fileHandleForWriting.close()
        }
        // Drain both pipes while the process runs. A pipe holds 64 KiB, and a tool
        // that prints more than that would otherwise block and never exit.
        let drained = DispatchGroup()
        nonisolated(unsafe) var standardOutput = Data()
        nonisolated(unsafe) var standardError = Data()
        DispatchQueue.global(qos: .utility).async(group: drained) {
            standardOutput = output.fileHandleForReading.readDataToEndOfFile()
        }
        DispatchQueue.global(qos: .utility).async(group: drained) {
            standardError = errors.fileHandleForReading.readDataToEndOfFile()
        }
        guard completion.wait(timeout: .now() + request.timeout) == .success else {
            process.terminate()
            if completion.wait(timeout: .now() + 1) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = completion.wait(timeout: .now() + 1)
            }
            // Closing the read ends makes the parked reads return, so the two
            // background blocks finish rather than holding a queue thread for ever.
            try? output.fileHandleForReading.close()
            try? errors.fileHandleForReading.close()
            drained.wait()
            throw CommandRunnerError.timedOut
        }
        // A child that exits while a grandchild holds the pipe leaves these reads
        // parked. Give them a moment, then close underneath them. Waiting
        // unconditionally afterwards is what makes reading the results safe.
        if drained.wait(timeout: .now() + 5) == .timedOut {
            try? output.fileHandleForReading.close()
            try? errors.fileHandleForReading.close()
            drained.wait()
        }
        return CommandResult(
            standardOutput: standardOutput,
            standardError: standardError,
            exitCode: process.terminationStatus
        )
    }
}

public actor SecurityCLIClaudeCredentialStore: ClaudeSharedCredentialStoring {
    public static let service = "Claude Code-credentials"

    private let account: String
    private let service: String
    private let runner: any SecureCommandRunning
    private var disabled = false

    /// `service` is Claude Code's default item. Tests pass the hashed name Claude Code
    /// uses for a custom `CLAUDE_CONFIG_DIR`, so the real login is never touched.
    public init(
        account: String,
        service: String = SecurityCLIClaudeCredentialStore.service,
        runner: any SecureCommandRunning = FoundationSecureCommandRunner()
    ) {
        self.account = account
        self.service = service
        self.runner = runner
    }

    /// Any failure turns the store off until restart, so a Keychain that prompts or hangs is
    /// not asked again and again.
    public func read() async throws -> Data {
        try ensureEnabled()
        do {
            return try await find()
        } catch {
            disabled = true
            throw error
        }
    }

    /// Refuses once the store is off, like `read()`, but a failure does not turn it off: a
    /// timeout on the poll's guard check must not break later active reads and switches.
    public func checkRead() async throws -> Data {
        try ensureEnabled()
        return try await find()
    }

    /// The next read runs once more, for a reauth that is about to replace the item or just
    /// did. If it fails, the store turns off again.
    public func retryReads() async {
        disabled = false
    }

    private func find() async throws -> Data {
        do {
            let result = try await runner.run(CommandRequest(
                executable: URL(filePath: "/usr/bin/security"),
                arguments: [
                    "find-generic-password",
                    "-s", service,
                    "-a", account,
                    "-w",
                ],
                standardInput: nil,
                timeout: 10
            ))
            guard result.exitCode == 0 else {
                throw ClaudeSharedCredentialError.unavailable
            }
            let credential = Self.trimmingLineEnding(result.standardOutput)
            guard !credential.isEmpty else {
                throw ClaudeSharedCredentialError.invalidCredential
            }
            return credential
        } catch let error as ClaudeSharedCredentialError {
            throw error
        } catch CommandRunnerError.timedOut {
            throw ClaudeSharedCredentialError.timedOut
        } catch {
            throw ClaudeSharedCredentialError.unavailable
        }
    }

    public func write(_ data: Data) async throws {
        try ensureEnabled()
        guard !data.isEmpty, data.count <= 64 * 1_024 else {
            disabled = true
            throw ClaudeSharedCredentialError.invalidCredential
        }
        do {
            let result = try await runner.run(CommandRequest(
                executable: URL(filePath: "/usr/bin/security"),
                arguments: [
                    "add-generic-password", "-U",
                    "-s", service,
                    "-a", account,
                    // Prompted -w input is silently truncated to 128 bytes by
                    // macOS. Non-prompted -X preserves the full document.
                    "-X", Self.hexEncoded(data),
                ],
                standardInput: nil,
                timeout: 10
            ))
            guard result.exitCode == 0 else {
                throw ClaudeSharedCredentialError.unavailable
            }
        } catch let error as ClaudeSharedCredentialError {
            disabled = true
            throw error
        } catch CommandRunnerError.timedOut {
            disabled = true
            throw ClaudeSharedCredentialError.timedOut
        } catch {
            disabled = true
            throw ClaudeSharedCredentialError.unavailable
        }
    }

    private func ensureEnabled() throws {
        guard !disabled else {
            throw ClaudeSharedCredentialError.disabled
        }
    }

    private static func trimmingLineEnding(_ data: Data) -> Data {
        var result = data
        while result.last == 0x0A || result.last == 0x0D {
            result.removeLast()
        }
        return result
    }

    private static func hexEncoded(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

public enum ClaudeSharedCredentialError: Error, Equatable, Sendable {
    case unavailable
    case invalidCredential
    case timedOut
    case disabled
}
