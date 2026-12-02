// Token minutes between the two machines (engine/burn/tokens.ts Minutes). The laptop's `burn reader` keeps its
// minutes in tokens.json; the box's sampler fetches the tail over ssh (`burn tokens --since`) every 5 minutes and the
// engine folds it in (Engine.addPeer). Only times and US$ cross; no log text.
import Foundation

/// tokens.ts Minutes: [minute start (ms), US$] per provider, read up to `upTo`.
struct Minutes: Codable, Equatable {
    var upTo: Double
    var claude: [[Double]]
    var codex: [[Double]]
}

/// tokens.json's minutes at or after `since`, as JSON (tokens.ts minutesSince). Swift prints each Double in its
/// shortest round-trip form, so every value reads back as the same double.
public func minutesSince(_ data: Data, _ since: Ms) throws -> String {
    var m = try JSONDecoder().decode(Minutes.self, from: data)
    m.claude = m.claude.filter { ($0.first ?? -.infinity) >= since }
    m.codex = m.codex.filter { ($0.first ?? -.infinity) >= since }
    return String(decoding: try JSONEncoder().encode(m), as: UTF8.self)
}
