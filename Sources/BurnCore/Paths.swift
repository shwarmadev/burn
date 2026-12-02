// Where Burn reads and writes. Control's and the agent CLIs' files are only read; the only files written are
// Burn's own, in its data dir.
import Foundation

/// Epoch milliseconds as a Double, as JavaScript numbers are.
public typealias Ms = Double

public func join(_ dir: String, _ parts: String...) -> String { parts.reduce(dir) { ($0 as NSString).appendingPathComponent($1) } }

public func nowMs() -> Ms { (Date().timeIntervalSince1970 * 1000).rounded(.down) }

public struct Paths: Sendable {
    /// Control's support dir: config.json, native-*-cache.json, the decision logs, credentials/claude.
    public var fcDir: String
    /// The Codex CLI's home: its sessions are the Codex token logs and its latest weekly reading.
    public var codexHome: String
    /// Claude Code's session logs (~/.claude/projects).
    public var claudeDir: String
    /// Burn's own dir: on the box (`burn sampler`) burn.db, engine.log and report.json; on the laptop (`burn reader`)
    /// tokens.json and readings.json.
    public var dataDir: String
    public var store: String { join(dataDir, "burn.db") }
    public var log: String { join(dataDir, "engine.log") }
    public var tokens: String { join(dataDir, "tokens.json") }
    public var readings: String { join(dataDir, "readings.json") }
    public var report: String { join(dataDir, "report.json") }

    public init(fcDir: String, codexHome: String, claudeDir: String, dataDir: String) {
        self.fcDir = fcDir
        self.codexHome = codexHome
        self.claudeDir = claudeDir
        self.dataDir = dataDir
    }

    public static var standard: Paths {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let support = join(home, "Library", "Application Support")
        return Paths(fcDir: join(support, "claude-plan-watch"), codexHome: join(home, ".codex"), claudeDir: join(home, ".claude", "projects"), dataDir: join(support, "Burn"))
    }
}

/// The engine's log (Factory's runner log lines: credit failures, first readings): one line per entry in `path`,
/// moved to `<path>.1` past 2 MB. Never a token: credits.ts writes only its own short reasons.
public func fileLog(_ path: String) -> @Sendable (String, String) -> Void {
    let queue = DispatchQueue(label: "burn.log")
    return { kind, data in
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(kind) \(data)\n"
        queue.async {
            let fm = FileManager.default
            if let size = (try? fm.attributesOfItem(atPath: path))?[.size] as? Int, size > 2 << 20 {
                try? fm.removeItem(atPath: path + ".1")
                try? fm.moveItem(atPath: path, toPath: path + ".1")
            }
            if !fm.fileExists(atPath: path) { fm.createFile(atPath: path, contents: nil) }
            guard let h = FileHandle(forWritingAtPath: path) else { return }
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: Data(line.utf8))
        }
    }
}
