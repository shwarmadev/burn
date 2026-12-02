// burn-control: the original Control app's account switching, run by Burn without a window.
//
//   burn-control run [--automatic-resets]   the service (the LaunchAgent runs this)
//   burn-control status [--json]            what the service last saw
//   burn-control authorize                  one-time Keychain "Always Allow" for Codex accounts
//   burn-control switch claude|codex <email or ID>
//   burn-control reauth claude|codex <email or ID>
//   burn-control add claude|codex
//   burn-control reset codex <email or ID>  spend a Codex reset credit
//   burn-control usage-only on|off
//   burn-control prepare-claude | recheck-codex-sessions | update-host | refresh
import BurnControl
import Foundation

// The command lives in BurnControl (ControlCommand). This public binary runs it with no ops,
// the neutral words and the public helper's hook marker (ControlComposition.public).
exit(await ControlCommand.run(
    arguments: Array(CommandLine.arguments.dropFirst()),
    composition: .public
))
