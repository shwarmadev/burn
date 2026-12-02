import Foundation

public enum ClaudeHookStatus: Equatable, Sendable {
    case installed
    case missing
    case unknown
}

/// Read-only check that Claude Code is set up to report rate limits to the Claude helper.
/// The app never writes `~/.claude/settings.json`; the user pastes the snippet once.
public enum ClaudeHookInstallation {
    /// Helper names a hook command may point at, matched against the binary's file name.
    /// `burn-claude` is the public helper. An entry point may pass its own list (see
    /// BurnControl's ControlComposition); every name gets the same strict check.
    public static let defaultCommandMarkers = ["burn-claude"]
    public static let argumentMarker = "note-limit"

    /// The hook has to name a binary that can actually run. A command left pointing at a
    /// bundle that has moved or been replaced fails on every limit, which is worse than no
    /// hook at all — the session stalls and nothing tells the user why.
    ///
    /// `isExecutable` is injected so tests stay inside a temp directory.
    public static func status(
        settings data: Data?,
        commandMarkers: [String] = defaultCommandMarkers,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> ClaudeHookStatus {
        guard let data else { return .missing }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .unknown
        }
        let hooksDisabled = object["disableAllHooks"] as? Bool == true
        let matchers = (object["hooks"] as? [String: Any])?["StopFailure"] as? [[String: Any]] ?? []
        let installed = matchers.contains { matcher in
            guard matcher["matcher"] as? String == "rate_limit" else { return false }
            let hooks = matcher["hooks"] as? [[String: Any]] ?? []
            return hooks.contains { hook in
                guard let command = hook["command"] as? String,
                      let binary = binaryPath(in: command),
                      isPlain(hook, hooksDisabled: hooksDisabled),
                      commandMarkers.contains(where: { runsHook(command, binary: binary, marker: $0) })
                else { return false }
                return isExecutable(binary)
            }
        }
        return installed ? .installed : .missing
    }

    /// Whether `command` runs the helper called `marker` in hook mode. It must be byte for
    /// byte the documented form,
    /// `'<binary>' note-limit`: single quotes make the path literal to the shell, nothing is
    /// trimmed, and the binary is a clean absolute path (no PATH search, no `.`, `..`, empty
    /// or NUL parts) to a regular file with that name. Compared as UTF-8 bytes, and no
    /// apostrophe scalar allowed in the path, so Unicode equivalence or combining marks cannot
    /// hide a quote. Anything looser can read as installed while the shell runs something else.
    static func runsHook(_ command: String, binary: String, marker: String) -> Bool {
        // Path parts as raw bytes, so a combining mark cannot fold a `.` part into a Character.
        let parts = binary.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        return binary.hasPrefix("/")
            && !binary.unicodeScalars.contains("'")
            && !binary.utf8.contains(0)
            && !parts.dropFirst().contains { $0.isEmpty || $0.elementsEqual(".".utf8) || $0.elementsEqual("..".utf8) }
            && parts.last?.elementsEqual(marker.utf8) == true
            && command.utf8.elementsEqual("'\(binary)' \(argumentMarker)".utf8)
            && isRegularFile(binary)
    }

    /// The documented hook entry and nothing Claude Code would treat differently: hooks not
    /// disabled, a `command` hook with only `type`, `command` and `timeout` (no `args`, which
    /// changes how the command runs, and no `if` filter, which skips it).
    static func isPlain(_ hook: [String: Any], hooksDisabled: Bool) -> Bool {
        !hooksDisabled
            && hook["type"] as? String == "command"
            && Set(hook.keys).isSubset(of: ["type", "command", "timeout"])
    }

    /// A regular file once symlinks are followed, as exec sees it: not a directory or a FIFO.
    static func isRegularFile(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    /// The first token of the command, quoted or not. Only the README's single-quoted form
    /// then passes `runsHook`; the other forms are parsed only to be rejected there.
    static func binaryPath(in command: String) -> String? {
        let trimmed = command.trimmingCharacters(in: .whitespaces)
        for quote in ["'", "\""] where trimmed.hasPrefix(quote) {
            let body = trimmed.dropFirst()
            guard let end = body.firstIndex(of: Character(quote)) else { return nil }
            return String(body[body.startIndex..<end])
        }
        let path = trimmed.prefix { !$0.isWhitespace }
        return path.isEmpty ? nil : String(path)
    }
}
