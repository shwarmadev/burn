// The other machine over ssh. The box's sampler reaches the laptop for its token minutes (`burn tokens --since`,
// Tokens.swift) and its Control readings (`burn readings`, engine/burn/peer.ts), each written by the laptop's
// `burn reader` every minute; the laptop's app reaches the box for its report (`burn report`, Sampler.swift).
// Only times, US$, usage numbers and reports cross; no log text and never a token.
import BurnProfile
import Foundation

/// Readers write every minute; minutes, readings or a report older than this mean the writer has stopped. Their files
/// keep their last contents, so the commands still answer and only the age shows it.
public let staleAfter: Ms = 10 * 60_000

/// How long ago a writer last wrote, when that is past staleAfter; nil while it keeps writing.
public func stale(upTo: Ms?, now: Ms) -> String? {
    guard let upTo, now - upTo > staleAfter else { return nil }
    return "last read \(Int((now - upTo) / 60_000)) min ago"
}

/// The `at` of readings.json (engine/burn/peer.ts PeerReadings) or report.json, nil when it is null or unreadable.
public func atOf(_ json: String) -> Ms? {
    (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["at"] as? Double
}

/// A machine as the other reaches it: `ssh <host> <burn> <command>`, key auth only (BatchMode).
public struct Remote: Sendable {
    public var host: String
    /// Its burn, relative to its home.
    public var burn: String
    /// Each token fetch asks from this long before the held minutes' upTo, so a minute still filling is sent again whole.
    public var overlap: Ms
    public var timeout: TimeInterval

    public init(host: String, burn: String = "Library/Application Support/Burn/burn", overlap: Ms = 10 * 60_000, timeout: TimeInterval = 30) {
        self.host = host
        self.burn = burn
        self.overlap = overlap
        self.timeout = timeout
    }

    /// The box, as the laptop's app reaches it (the build profile's remoteHost).
    public static let box = Remote(host: BuildProfile.remoteHost)

    /// The token minutes since `since`, as the JSON `burn tokens` printed. Throws on any ssh or reader failure.
    public func fetch(since: Ms) throws -> String { try run("tokens --since \(Int64(since))") }

    /// Its Control readings, as `burn readings` printed (readings.json). Throws on any ssh or reader failure.
    public func readings() throws -> String { try run("readings") }

    /// The box's latest report, as `burn report` printed (report.json). Throws on any ssh or sampler failure.
    public func report() throws -> String { try run("report") }

    /// `burn <command>` on the machine: what it printed.
    func run(_ command: String) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", host, "\"\(burn)\" \(command)"]
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let deadline = Date().addingTimeInterval(timeout)
        // Read while it runs, so a large answer never fills the pipe and stalls it.
        var data = Data()
        let reading = Thread { data = out.fileHandleForReading.readDataToEndOfFile() }
        reading.start()
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        if p.isRunning {
            p.terminate()
            throw EngineError(description: "ssh \(host): no answer in \(Int(timeout)) s")
        }
        while !reading.isFinished { Thread.sleep(forTimeInterval: 0.01) }
        guard p.terminationStatus == 0 else {
            let why = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw EngineError(description: "ssh \(host): exit \(p.terminationStatus) \(why.prefix(200))")
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Runs blocking work (a log read, ssh) off the cooperative pool.
public func offPool<T: Sendable>(_ f: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { cont in DispatchQueue.global().async { cont.resume(with: Result { try f() }) } }
}
