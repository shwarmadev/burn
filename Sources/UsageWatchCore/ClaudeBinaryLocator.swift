import Foundation

public enum ClaudeBinaryLocator {
    public static func locate(home: URL, environment: [String: String]) -> URL? {
        var candidates: [URL] = []
        if let configured = environment["CLAUDE_BIN"], !configured.isEmpty {
            candidates.append(URL(fileURLWithPath: configured))
        }
        if let path = environment["PATH"] {
            candidates += path.split(separator: ":").map {
                URL(fileURLWithPath: String($0)).appending(path: "claude")
            }
        }
        candidates += [
            home.appending(path: ".local/bin/claude"),
            URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
            URL(fileURLWithPath: "/usr/local/bin/claude"),
        ]
        var seen: Set<String> = []
        return candidates.first { candidate in
            let path = candidate.standardizedFileURL.path
            return seen.insert(path).inserted
                && FileManager.default.isExecutableFile(atPath: path)
        }
    }
}
