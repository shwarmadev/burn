import Darwin
import Foundation
import UsageWatchCore

@main
enum BurnClaude {
    static func main() async {
        // Argv mode, so the existing stdin contract for `switch` and `migrate` is untouched.
        if CommandLine.arguments.dropFirst().first == "note-limit" {
            noteLimit()
        }
        let response: ClaudeControlResponse
        do {
            let request = try JSONDecoder().decode(
                ClaudeControlRequest.self,
                from: FileHandle.standardInput.readDataToEndOfFile()
            )
            guard request.schemaVersion == 1 else {
                throw CommandError.unsupportedSchema
            }
            response = try await execute(request)
        } catch let error as CommandError {
            response = ClaudeControlResponse(success: false, code: error.rawValue)
        } catch let error as ClaudeSwitchError {
            response = ClaudeControlResponse(success: false, code: error.code)
        } catch {
            response = ClaudeControlResponse(success: false, code: "unexpected_failure")
        }
        let output = (try? JSONEncoder().encode(response)) ?? Data(
            #"{"schema_version":1,"success":false,"code":"encoding_failure"}"#.utf8
        )
        FileHandle.standardOutput.write(output)
        FileHandle.standardOutput.write(Data([0x0A]))
        if !response.success { exit(1) }
    }

    /// The `StopFailure` hook: append one block note and get out of the way. No
    /// configuration, no vault, no Keychain, no lock, no network — it runs inside a Claude
    /// session, and it always exits 0 so a hook failure never surfaces in Claude's UI.
    private static func noteLimit() -> Never {
        let paths = CommandPaths()
        let recorder = ClaudeBlockNoteRecorder(
            notes: ClaudeBlockNotesFile(path: paths.blockNotes),
            switchLog: ClaudeSwitchLog(path: paths.switchLog),
            statePath: paths.state,
            cachePath: paths.claudeCache
        )
        let outcome = recorder.record(
            payload: readStandardInput(),
            transcriptReader: readTranscript,
            now: Date()
        )
        let response = ClaudeControlResponse(success: outcome == .noted, code: outcome.rawValue)
        let output = (try? JSONEncoder().encode(response)) ?? Data(
            #"{"schema_version":1,"success":false,"code":"encoding_failure"}"#.utf8
        )
        FileHandle.standardOutput.write(output)
        FileHandle.standardOutput.write(Data([0x0A]))
        exit(0)
    }

    /// The transcript record is sometimes not flushed when the hook fires, so the read is
    /// retried briefly. Only the tail is read, and nothing from it is ever stored.
    private static func readTranscript(_ path: URL) -> Data? {
        for attempt in 0..<3 {
            if attempt > 0 { usleep(150_000) }
            guard let data = ClaudeStopFailureHook.tail(of: path) else { continue }
            if ClaudeStopFailureHook.limit(inTranscript: data) != nil { return data }
        }
        return ClaudeStopFailureHook.tail(of: path)
    }

    /// A hook must never hang a Claude session: read what is ready and stop at the deadline.
    private static func readStandardInput(deadline: TimeInterval = 2, cap: Int = 1 << 20) -> Data {
        let fd = FileHandle.standardInput.fileDescriptor
        // stdin can be shared with whatever spawned the hook, so the flags go back as found.
        let originalFlags = fcntl(fd, F_GETFL)
        if originalFlags >= 0 {
            _ = fcntl(fd, F_SETFL, originalFlags | O_NONBLOCK)
        }
        defer {
            if originalFlags >= 0 {
                _ = fcntl(fd, F_SETFL, originalFlags)
            }
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 << 10)
        let end = Date().addingTimeInterval(deadline)
        while data.count < cap {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                data.append(contentsOf: buffer[0..<count])
                continue
            }
            if count == 0 { break } // EOF: the caller closed stdin.
            guard errno == EAGAIN || errno == EINTR else { break }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let remaining = Int32(max(0, end.timeIntervalSinceNow * 1_000))
            if remaining == 0 || poll(&descriptor, 1, remaining) <= 0 { break }
        }
        return data
    }

    private static func execute(_ request: ClaudeControlRequest) async throws -> ClaudeControlResponse {
        let paths = CommandPaths()
        let configuration = try ConfigurationStore(path: paths.configuration).load()
        if let rejection = ClaudeControlGuard.rejection(
            operation: request.operation,
            usageOnly: configuration.usageOnly
        ) {
            return rejection
        }
        let vault = FileClaudeCredentialVault(directory: paths.credentials)
        switch request.operation {
        case .migrate:
            let migration = ClaudeCredentialMigrationService(
                legacySecrets: MacKeychainSecretStore(),
                vault: vault,
                keychainAccount: NSUserName(),
                lockPath: paths.switchLock,
                sharedCredentials: SecurityCLIClaudeCredentialStore(account: NSUserName()),
                state: FileClaudeStateStore(path: paths.state)
            )
            let results = await migration.migrate(profiles: configuration.claudeProfiles)
            return ClaudeControlResponse(
                success: true,
                code: "migration_complete",
                migrations: results
            )
        case .switchAccount:
            guard
                let accountUUID = request.accountUUID,
                let target = configuration.claudeProfiles.first(where: {
                    $0.accountUUID.caseInsensitiveCompare(accountUUID) == .orderedSame
                })
            else {
                throw ClaudeSwitchError.targetNotEnrolled
            }
            let service = ClaudeSwitchService(
                vault: vault,
                sharedCredentials: SecurityCLIClaudeCredentialStore(account: NSUserName()),
                state: FileClaudeStateStore(path: paths.state),
                lockPath: paths.switchLock,
                journalPath: paths.switchJournal,
                sessionSignal: ClaudeCredentialsFileSignal(configDirectory: paths.claudeConfig),
                log: ClaudeSwitchLog(path: paths.switchLog)
            )
            let result = try await service.switchAccount(
                to: target,
                enrolledProfiles: configuration.claudeProfiles,
                reason: .command
            )
            let code = switch result {
            case .alreadyActive: "already_active"
            case .switched: "switched"
            }
            return ClaudeControlResponse(
                success: true,
                code: code,
                accountUUID: target.accountUUID,
                email: target.email
            )
        }
    }

}

private struct CommandPaths {
    let home = FileManager.default.homeDirectoryForCurrentUser

    var support: URL {
        home.appending(path: "Library/Application Support/claude-plan-watch", directoryHint: .isDirectory)
    }

    var configuration: URL { support.appending(path: "config.json") }
    var credentials: URL { support.appending(path: "credentials/claude", directoryHint: .isDirectory) }
    var switchLock: URL { support.appending(path: "claude-switch.lock") }
    var switchJournal: URL { support.appending(path: "claude-switch-journal.json") }
    var switchLog: URL { support.appending(path: "claude-switch-log.jsonl") }
    var blockNotes: URL { support.appending(path: "claude-block-notes.jsonl") }
    var claudeCache: URL { support.appending(path: "native-claude-cache.json") }
    var claudeConfig: URL { home.appending(path: ".claude", directoryHint: .isDirectory) }
    var state: URL { home.appending(path: ".claude.json") }
}

private enum CommandError: String, Error {
    case unsupportedSchema = "unsupported_schema"
}
