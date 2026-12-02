import Testing
@testable import UsageWatchCore

@Suite("Legacy watcher detection")
struct LegacyWatcherCommandTests {
    @Test("matches source and installed terminal watcher commands", arguments: [
        "python /tmp/claude_plan_watch.py watch",
        "/Users/user/.local/bin/claude-plan-watch watch",
    ])
    func matchesWatcher(_ command: String) {
        #expect(LegacyWatcherCommand.matches(command))
    }

    @Test("does not match the native app or read-only CLI commands", arguments: [
        "/Applications/Usage Watch.app/Contents/MacOS/UsageWatch",
        "/Users/user/.local/bin/claude-plan-watch status",
    ])
    func ignoresOtherCommands(_ command: String) {
        #expect(!LegacyWatcherCommand.matches(command))
    }
}
