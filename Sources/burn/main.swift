// burn: the command line. What it writes and prints holds no token and no log text.
//   burn sampler --peer HOST  the box's sampler (a LaunchAgent, Sampler.swift): Factory's pace engine into burn.db,
//                             every minute report.json; reads the laptop (HOST) over ssh.
//   burn reader               the laptop's reader (a LaunchAgent). Every minute, into ~/Library/Application Support/Burn/:
//                             - tokens.json: this machine's Claude Code and Codex logs (Factory's token-logs.ts reader)
//                               as per-minute US$;
//                             - readings.json: its Control caches, and every 30 minutes a credits check with
//                               its own logins (engine/burn/peer.ts; read in place, never refreshed, no keychain).
//   burn tokens --since MS    tokens.json's minutes at or after MS, as JSON  } what the box's sampler
//   burn readings             readings.json                                 } fetches over ssh
//   burn report               report.json: what the laptop's app fetches over ssh and shows
//   burn profile              the build profiles' sha256 markers this binary carries (Engine.swift builtProfiles)
import BurnCore
import Foundation

func fail(_ s: String) -> Never {
    FileHandle.standardError.write(Data((s + "\n").utf8))
    exit(1)
}

func log(_ kind: String, _ data: String) {
    FileHandle.standardError.write(Data("\(ISO8601DateFormatter().string(from: Date())) \(kind) \(data)\n".utf8))
}

func write(_ json: String, _ path: String) throws {
    try Data(json.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
}

/// Prints a file a reader writes, or fails naming the reader.
func printFile(_ path: String, _ writer: String) {
    guard let data = FileManager.default.contents(atPath: path) else { fail("burn: no \(path) yet (is \(writer) running?)") }
    FileHandle.standardOutput.write(data)
    print()
}

/// Runs `f` at `now` every `every` ms, on the minute grid from when it started, for ever.
func every(_ every: Ms, _ f: @escaping @Sendable (Ms) async -> Void) async {
    while true {
        let started = nowMs()
        await f(started)
        let next = started + every - nowMs()
        if next > 0 { try? await Task.sleep(for: .milliseconds(Int(next))) }
    }
}

let args = Array(CommandLine.arguments.dropFirst())
let paths = Paths.standard
do {
    switch args.first {
    case "sampler":
        guard args.count == 3, args[1] == "--peer" else { fail("usage: burn sampler --peer <host>") }
        try FileManager.default.createDirectory(atPath: paths.dataDir, withIntermediateDirectories: true)
        let engineLog = fileLog(paths.log)
        let engine = try Engine(db: try Store(path: paths.store), fcDir: paths.fcDir, codexHome: paths.codexHome, live: keychainClaude, log: engineLog)
        let tokens = try TokenReader(claudeDir: paths.claudeDir, codexHome: paths.codexHome, log: engineLog)
        let sampler = Sampler(engine: engine, tokens: tokens, peer: Remote(host: args[2]), log: log)
        // Token reads apart from ticks: the first read of a week of logs takes minutes, and samples go on meanwhile.
        Task { await every(5 * 60_000) { now in await sampler.refreshTokens(now) } }
        await every(60_000) { now in
            do {
                try write(try await sampler.tick(now), paths.report)
            } catch {
                log("tick.failed", "\(error)")
            }
        }
    case "reader":
        try FileManager.default.createDirectory(atPath: paths.dataDir, withIntermediateDirectories: true)
        let tokens = try TokenReader(claudeDir: paths.claudeDir, codexHome: paths.codexHome, log: log)
        let readings = try ReadingsReader(fcDir: paths.fcDir, log: log)
        await every(60_000) { now in
            // Readings first: the first token read after a start takes minutes (a week of logs).
            do {
                try write(try await readings.read(now), paths.readings)
            } catch {
                log("readings.failed", "\(error)")
            }
            do {
                try write(try tokens.read(now), paths.tokens)
            } catch {
                log("tokens.failed", "\(error)")
            }
        }
    case "tokens":
        guard args.count == 3, args[1] == "--since", let since = Double(args[2]) else { fail("usage: burn tokens --since <ms>") }
        guard let data = FileManager.default.contents(atPath: paths.tokens) else { fail("burn: no \(paths.tokens) yet (is burn reader running?)") }
        FileHandle.standardOutput.write(Data(try minutesSince(data, since).utf8))
        print()
    case "readings":
        printFile(paths.readings, "burn reader")
    case "profile":
        print(builtProfiles.joined(separator: "\n"))
    case "report":
        printFile(paths.report, "burn sampler")
    default:
        fail("usage: burn sampler --peer <host> | reader | tokens --since <ms> | readings | report | profile")
    }
} catch {
    fail("burn: \(error)")
}
