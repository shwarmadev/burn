import Foundation

public enum LegacyWatcherCommand {
    public static func matches(_ command: String) -> Bool {
        let normalized = command.lowercased()
        let isWatcher = normalized.contains("claude_plan_watch.py")
            || normalized.contains("/claude-plan-watch")
        return isWatcher && normalized.contains(" watch")
    }
}
