// Turns `burn-control <command> ...` into a request for the service. Kept out of main.swift
// so the parsing is tested.
public enum ControlCommandLine {
    /// Usage text.
    public static func usage() -> String {
        """
    usage: burn-control run [--automatic-resets]
           burn-control status [--json]
           burn-control authorize
           burn-control switch|reauth claude|codex <email or ID>
           burn-control reauth claude <email or ID> --paste-code
           burn-control add claude|codex
           burn-control add claude --paste-code
           burn-control reset codex <email or ID>
           burn-control usage-only on|off
           burn-control prepare-claude|recheck-codex-sessions|update-host|refresh
    """
    }

    public struct UsageError: Error, Equatable {}

    /// What ends a Claude reauth or add that signs in from another device.
    static let pasteCodeFlag = "--paste-code"

    /// The request a command line asks for. Nil for a command that is not a request (run,
    /// status, authorize); throws for a request command with the wrong arguments.
    /// `--paste-code` is allowed last, on `reauth claude` and `add claude` only.
    public static func request(from arguments: [String]) throws(UsageError) -> ControlRequest? {
        var rest = arguments
        let pasteCode = rest.last == pasteCodeFlag
        if pasteCode { rest.removeLast() }
        guard !rest.contains(pasteCodeFlag) else { throw UsageError() }
        guard let request = try plainRequest(from: rest) else { return nil }
        guard pasteCode else { return request }
        guard [.reauthClaude, .addClaude].contains(request.action) else { throw UsageError() }
        return ControlRequest(id: request.id, action: request.action, account: request.account, createdAt: request.createdAt, pasteCode: true)
    }

    private static func plainRequest(from arguments: [String]) throws(UsageError) -> ControlRequest? {
        guard let command = arguments.first else { return nil }
        let rest = Array(arguments.dropFirst())
        func provider(_ claude: ControlAction, _ codex: ControlAction) throws(UsageError) -> ControlAction {
            switch rest.first {
            case "claude": claude
            case "codex": codex
            default: throw UsageError()
            }
        }
        switch command {
        case "switch":
            guard rest.count == 2, !rest[1].isEmpty else { throw UsageError() }
            return ControlRequest(action: try provider(.switchClaude, .switchCodex), account: rest[1])
        case "reauth":
            guard rest.count == 2, !rest[1].isEmpty else { throw UsageError() }
            return ControlRequest(action: try provider(.reauthClaude, .reauthCodex), account: rest[1])
        case "add":
            guard rest.count == 1 else { throw UsageError() }
            return ControlRequest(action: try provider(.addClaude, .addCodex))
        case "reset":
            guard rest.count == 2, rest[0] == "codex", !rest[1].isEmpty else { throw UsageError() }
            return ControlRequest(action: .resetCodex, account: rest[1])
        case "usage-only":
            guard rest.count == 1, ["on", "off"].contains(rest[0]) else { throw UsageError() }
            return ControlRequest(action: .usageOnly, enabled: rest[0] == "on")
        default:
            // The argument-free verbs, spelled as their raw values.
            guard let action = ControlAction(rawValue: command),
                  [.prepareClaude, .recheckCodexSessions, .updateHost, .refresh].contains(action) else { return nil }
            guard rest.isEmpty else { throw UsageError() }
            return ControlRequest(action: action)
        }
    }
}
