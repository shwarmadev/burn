import Foundation

public enum CodexBinaryLocator {
    public static func locate(home: URL, environment: [String: String]) -> URL? {
        var candidates: [URL] = []
        if let configured = environment["CODEX_BIN"], !configured.isEmpty {
            candidates.append(URL(fileURLWithPath: configured))
        }
        candidates.append(
            home.appending(path: "Library/Application Support/com.conductor.app/bin/codex")
        )
        if let path = environment["PATH"] {
            candidates += path.split(separator: ":").map {
                URL(fileURLWithPath: String($0)).appending(path: "codex")
            }
        }
        candidates += [
            URL(fileURLWithPath: "/opt/homebrew/bin/codex"),
            URL(fileURLWithPath: "/usr/local/bin/codex"),
        ]
        var seen: Set<String> = []
        return candidates.first { candidate in
            let path = candidate.standardizedFileURL.path
            guard seen.insert(path).inserted else {
                return false
            }
            return FileManager.default.isExecutableFile(atPath: path)
        }
    }
}
