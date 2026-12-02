// The box's sampler (`burn sampler`): Factory's pace engine on the machine that never sleeps, as Factory's runner runs.
// Every minute it fetches the laptop's Control readings, ticks the engine (it samples every 5 minutes) and
// writes report.json, which the laptop's app fetches and shows (`burn report`). Every 5 minutes it reads the box's
// agent token logs and fetches the laptop's (`burn tokens --since`). A laptop ssh cannot reach is asleep or away: its
// last readings stay (each account reads from whichever machine read it last) and its token minutes count as read up
// to now until it answers again (engine/burn/tokens.ts).
import Foundation

/// The laptop as the sampler reads it: Remote over ssh; tests pass a fake.
public protocol Peer: Sendable {
    /// Each token fetch asks from this long before the held minutes' upTo.
    var overlap: Ms { get }
    func fetch(since: Ms) throws -> String
    func readings() throws -> String
}

extension Remote: Peer {}

public actor Sampler {
    let engine: Engine
    let tokens: TokenReader
    let peer: any Peer
    let log: @Sendable (String, String) -> Void
    private var peerUpTo: Ms?
    private var readingsNote: String?
    private var tokensNote: String?

    public init(engine: Engine, tokens: TokenReader, peer: any Peer, log: @escaping @Sendable (String, String) -> Void) {
        self.engine = engine
        self.tokens = tokens
        self.peer = peer
        self.log = log
    }

    /// One minute: the laptop's readings into the engine, then its tick. Answers report.json: the tick's
    /// `{did, reports, title}` with `at` and `notes` (what the laptop's app should say: the laptop unreadable).
    public func tick(_ now: Ms) async throws -> String {
        do {
            let readings = try await offPool { [peer] in try peer.readings() }
            try engine.setPeer(readings)
            readingsNote = stale(upTo: atOf(readings), now: now).map { "Laptop readings: \($0)" }
        } catch {
            log("readings.peerFailed", "\(error)")
            readingsNote = "Laptop readings: \(error)"
        }
        let json = try await engine.tick(now)
        return report(json, at: now, notes: [readingsNote, tokensNote].compactMap { $0 })
    }

    /// Both machines' token minutes into the engine. The box's first read takes minutes (a week of logs); ticks go on
    /// meanwhile, as the actor is free while it reads.
    public func refreshTokens(_ now: Ms) async {
        do {
            let own = try await offPool { [tokens] in try tokens.read(now) }
            try engine.setOwn(own)
        } catch {
            log("tokens.ownFailed", "\(error)")
        }
        let since = (peerUpTo ?? now - 7 * 86_400_000) - peer.overlap
        do {
            let tail = try await offPool { [peer] in try peer.fetch(since: since) }
            peerUpTo = try engine.addPeer(tail, since: since)
            tokensNote = stale(upTo: peerUpTo, now: now).map { "Laptop token logs: \($0)" }
        } catch {
            log("tokens.peerAway", "\(error)")
            try? engine.peerAway()
            tokensNote = nil
        }
    }
}

/// report.json: the engine's tick JSON (an object) with `at` and `notes` put first. Spliced as text, so the reports'
/// numbers pass through as the engine wrote them.
func report(_ tick: String, at: Ms, notes: [String]) -> String {
    let notesJSON = String(decoding: (try? JSONSerialization.data(withJSONObject: notes)) ?? Data("[]".utf8), as: UTF8.self)
    let body = tick.drop { $0 != "{" }.dropFirst()
    return "{\"at\":\(Int64(at)),\"notes\":\(notesJSON)" + (body.first == "}" ? "" : ",") + body
}
