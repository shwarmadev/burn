import Darwin
import Foundation

/// Tells Claude Code sessions that are already running that the login changed.
public protocol ClaudeSessionSignaling: Sendable {
    func credentialsChanged() throws
}

/// Claude Code keeps its login in memory. Before each request it checks the modification
/// time of `.credentials.json` in its config folder, and re-reads the Keychain only when
/// that time moves. A swap rewrites the Keychain alone, so without this signal a running
/// session stays on the old account until it restarts.
///
/// A missing file is created as `{}`. On macOS the Keychain stays the source of truth;
/// the file only marks the change. Existing content is never rewritten, only its time.
/// Verified against Claude Code 2.1.273 by `ClaudeLiveSessionSwitchTests`.
public struct ClaudeCredentialsFileSignal: ClaudeSessionSignaling {
    private let path: URL

    /// `configDirectory` is where Claude Code keeps its config, `~/.claude` by default.
    public init(configDirectory: URL) {
        path = configDirectory.appending(path: ".credentials.json")
    }

    public func credentialsChanged() throws {
        let descriptor = open(path.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        if descriptor >= 0 {
            defer { close(descriptor) }
            let written = "{}".withCString { write(descriptor, $0, 2) }
            guard written == 2 else { throw POSIXError(written < 0 ? Self.lastError : .EIO) }
            return
        }
        guard errno == EEXIST else {
            throw POSIXError(Self.lastError)
        }
        // A null times pointer sets both access and modification time to now. `lutimes`
        // keeps a symlinked file's target untouched, matching `O_NOFOLLOW` above.
        guard lutimes(path.path, nil) == 0 else {
            throw POSIXError(Self.lastError)
        }
    }

    private static var lastError: POSIXErrorCode { POSIXErrorCode(rawValue: errno) ?? .EIO }
}
