import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Claude shared credential boundary")
struct SecurityCLIClaudeCredentialStoreTests {
    @Test("writes the complete credential as hex instead of truncated prompted input")
    func writesCompleteHexCredential() async throws {
        let runner = RecordingCommandRunner(results: [
            CommandResult(standardOutput: Data(), exitCode: 0),
        ])
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)
        let secret = Data(repeating: 0x78, count: 1_600)

        try await store.write(secret)

        let request = try #require(await runner.requests.first)
        #expect(request.executable.path == "/usr/bin/security")
        let hexIndex = try #require(request.arguments.firstIndex(of: "-X"))
        let encoded = request.arguments[hexIndex + 1]
        #expect(encoded.count == 3_200)
        #expect(Data(hex: encoded) == secret)
        #expect(request.standardInput == nil)
        #expect(request.timeout == 10)
    }

    @Test("reads once and returns the exact shared document")
    func readsOnce() async throws {
        let credential = Data(#"{"claudeAiOauth":{"accessToken":"access","refreshToken":"refresh"}}"#.utf8)
        let runner = RecordingCommandRunner(results: [
            CommandResult(standardOutput: credential + Data([0x0A]), exitCode: 0),
        ])
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)

        #expect(try await store.read() == credential)
        #expect(await runner.requests.count == 1)
    }

    @Test("one failure opens the circuit and prevents repeated prompts")
    func opensCircuitAfterFailure() async throws {
        let runner = RecordingCommandRunner(errors: [.timedOut])
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)

        await #expect(throws: ClaudeSharedCredentialError.self) { _ = try await store.read() }
        await #expect(throws: ClaudeSharedCredentialError.disabled) { _ = try await store.read() }
        #expect(await runner.requests.count == 1)
    }

    @Test("a retry closes the circuit, so the login can be read once more")
    func retryClosesCircuit() async throws {
        let credential = Data(#"{"claudeAiOauth":{"accessToken":"access","refreshToken":"refresh"}}"#.utf8)
        let runner = RecordingCommandRunner(
            results: [CommandResult(standardOutput: credential, exitCode: 0)],
            errors: [.timedOut]
        )
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)

        await #expect(throws: ClaudeSharedCredentialError.timedOut) { _ = try await store.read() }
        await #expect(throws: ClaudeSharedCredentialError.disabled) { _ = try await store.read() }
        await store.retryReads()
        #expect(try await store.read() == credential)
        #expect(await runner.requests.count == 2)
    }

    @Test("a retried read that fails opens the circuit again")
    func failedRetryReopensCircuit() async throws {
        let runner = RecordingCommandRunner(errors: [.timedOut, .timedOut])
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)

        await #expect(throws: ClaudeSharedCredentialError.timedOut) { _ = try await store.read() }
        await store.retryReads()
        await #expect(throws: ClaudeSharedCredentialError.timedOut) { _ = try await store.read() }
        await #expect(throws: ClaudeSharedCredentialError.disabled) { _ = try await store.read() }
        #expect(await runner.requests.count == 2)
    }

    @Test("a failed check read does not open the circuit")
    func checkReadFailureKeepsStoreOn() async throws {
        let credential = Data(#"{"claudeAiOauth":{"accessToken":"access","refreshToken":"refresh"}}"#.utf8)
        let runner = RecordingCommandRunner(
            results: [CommandResult(standardOutput: credential, exitCode: 0)],
            errors: [.timedOut]
        )
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)

        await #expect(throws: ClaudeSharedCredentialError.timedOut) { _ = try await store.checkRead() }
        #expect(try await store.read() == credential)
        #expect(await runner.requests.count == 2)
    }

    @Test("a check read honours an open circuit, so it never prompts again")
    func checkReadRespectsOpenCircuit() async throws {
        let runner = RecordingCommandRunner(errors: [.timedOut])
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)

        await #expect(throws: ClaudeSharedCredentialError.self) { _ = try await store.read() }
        await #expect(throws: ClaudeSharedCredentialError.disabled) { _ = try await store.checkRead() }
        #expect(await runner.requests.count == 1)
    }

    @Test("accepts full multiline data without using the truncated prompt")
    func acceptsMultilineData() async throws {
        let runner = RecordingCommandRunner()
        await runner.append(CommandResult(standardOutput: Data(), exitCode: 0))
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)

        try await store.write(Data("line-one\nline-two".utf8))

        let request = try #require(await runner.requests.first)
        #expect(request.arguments.contains("-X"))
        #expect(request.standardInput == nil)
    }
}

private actor RecordingCommandRunner: SecureCommandRunning {
    private var results: [CommandResult]
    private var errors: [CommandRunnerError]
    private(set) var requests: [CommandRequest] = []

    init(results: [CommandResult] = [], errors: [CommandRunnerError] = []) {
        self.results = results
        self.errors = errors
    }

    func append(_ result: CommandResult) {
        results.append(result)
    }

    func run(_ request: CommandRequest) throws -> CommandResult {
        requests.append(request)
        if !errors.isEmpty { throw errors.removeFirst() }
        return results.removeFirst()
    }
}

private extension Data {
    init?(hex: String) {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var data = Data()
        data.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        self = data
    }
}
