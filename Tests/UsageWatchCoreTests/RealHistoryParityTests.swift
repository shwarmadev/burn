import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Manual real-data parity")
struct RealHistoryParityTests {
    @Test("indexes the local 30-day archive without touching live caches")
    func indexesLocalArchive() async throws {
        guard ProcessInfo.processInfo.environment["USAGE_WATCH_REAL_HISTORY"] == "1" else {
            return
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let temporary = FileManager.default.temporaryDirectory
            .appending(path: "usage-watch-parity-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let liveRates = home.appending(
            path: "Library/Application Support/claude-plan-watch/usage-model-rates.json"
        )
        let copiedRates = temporary.appending(path: "rates.json")
        if FileManager.default.fileExists(atPath: liveRates.path) {
            try FileManager.default.copyItem(at: liveRates, to: copiedRates)
        }
        let store = try UsageHistoryStore(path: temporary.appending(path: "history.sqlite3"))
        let history = DefaultUsageHistoryService(
            store: store,
            claudeRoots: [home.appending(path: ".claude/projects")],
            codexRoots: [
                home.appending(path: ".codex/sessions"),
                home.appending(path: ".codex/archived_sessions"),
            ],
            rateLoader: UsageRateLoader(cachePath: copiedRates)
        )

        let summary = try await history.refresh(now: Date(), timeZone: .current)

        print(
            "NATIVE_PARITY cost=\(summary.totalCostUSD) sessions=\(summary.sessions) "
                + "tokens=\(summary.totals.processed) unpriced=\(summary.unpricedRecords)"
        )
        #expect(summary.sessions > 0)
        #expect(summary.totals.processed > 0)
    }
}
