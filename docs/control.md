# Account control (`burn-control`)

`burn-control` is Burn's opt-in account service. The tracker only reads; this is the part that changes which Claude or
Codex account is active. It runs as a user LaunchAgent, `dev.burn.control`, from inside `Burn.app`. Nothing starts it
until you install it.

## What it does

- **Follows usage.** It polls each account's usage and, when the active account runs low, switches to one with room.
- **Answers commands.** Commands go through a queue to the running service, so only one account change runs at a time.
- **Reports status.** It checks every second and rewrites `~/Library/Application Support/Burn/control/status.json`
  when anything changed, including whether it is mid-action (`busy`) and whether the Claude limit hook is installed.
- **Tells you when a Claude login is refused.** When a Claude account's login stops working, active or standby, it posts
  one macOS notice (`Claude sign-in needed`) with the `burn-control reauth claude <email>` command to run. It stays
  quiet until a poll shows that account working again, even across restarts, and posts in usage-only mode too.

## What it touches

- **Reads** the account files in `~/Library/Application Support/claude-plan-watch` and the saved logins for each
  account, in full (it needs the refresh token to keep standby logins alive). Its own Keychain items are read without a
  prompt; the Claude Code login is read with macOS's `security` tool, which can prompt the first time.
- **Refreshes** logins before they expire and saves the new tokens in place: standby Claude logins, a Claude login it
  is about to switch to, and any expiring Codex login, active or not (the Codex CLI's `app-server` does this during a
  normal read). Before refreshing a standby Claude login it checks that it is not the live Claude Code login, since
  refreshing that would sign Claude Code out. If its Keychain store is off after an earlier failure, that check falls
  back to the account identity in `~/.claude.json` only. The refresh of a login it is about to switch to checks the
  account UUID only.
- **Writes** the account state it switches (the active account's files and login), refreshed standby logins, its queue,
  status and `sign-in-alerts.json` (which refused logins it already told you about) under
  `~/Library/Application Support/Burn/control`, and its log at `~/Library/Logs/burn-control.log`.
- **Never** copies a token off the Mac or logs one.
- **Never** writes `~/.claude/settings.json`. It only checks that the Claude limit hook is there (below).

## Install

1. Build and copy the app:

   ```sh
   ./scripts/build-app.sh
   mkdir -p ~/Applications
   cp -R build/Burn.app ~/Applications/
   ```

2. Install the service:

   ```sh
   ./scripts/install-control.sh                       # switching only
   ./scripts/install-control.sh --automatic-resets    # also let it spend Codex reset credits on its own
   ```

   The script checks the app's signature, writes only `~/Library/LaunchAgents/dev.burn.control.plist`, and starts the
   agent. It refuses to restart when status shows the service mid-action. That check is best effort: a poll's automatic
   switch or reset, or a command queued just after the check, can still be cut off. Install and uninstall when the
   Mac is idle.

3. If Codex Keychain reads fail, run this once at the Mac (not over ssh), so macOS can ask you:

   ```sh
   ~/Applications/Burn.app/Contents/MacOS/burn-control authorize
   ```

   This covers Burn's saved Codex logins only. The Claude Code login is read with macOS's `security` tool; if that
   prompts, choose Always Allow.

4. Check it:

   ```sh
   ~/Applications/Burn.app/Contents/MacOS/burn-control status
   ```

## Commands

```
burn-control run [--automatic-resets]     the service itself (the LaunchAgent runs this)
burn-control status [--json]
burn-control authorize
burn-control switch|reauth claude|codex <email or ID>
burn-control reauth claude <email or ID> --paste-code
burn-control add claude|codex
burn-control add claude --paste-code
burn-control reset codex <email or ID>
burn-control usage-only on|off            on: no automatic or manual switches (from the next poll)
burn-control prepare-claude|recheck-codex-sessions|update-host|refresh
```

`usage-only on` takes effect from the next poll; a poll already running can still finish a switch. It turns off
automatic switches and `switch`, but `reauth` and `add` sign in and can still change the active Claude account. The public build
answers `recheck-codex-sessions` and `update-host` with "not available"; they need a host integration it does not ship.

`reauth claude` works on the active account only when its sign-in stopped working: the server refused it, or Burn
cannot read a usable live login (unreadable, missing a token, or expired). Otherwise it refuses and says the sign-in
still works. Before signing in, Burn saves whatever of the old login it can read; afterwards it saves the new login, so
Burn's copy and Claude Code's agree, and tells running sessions. A reauth holds the switch lock until it ends, so
switches wait for it. If the sign-in fails after another account's login landed, Burn saves that login and puts the
previous one back. A login it cannot save first (an account Burn does not know, or one that changed meanwhile) is never
overwritten: the answer says the previous sign-in could not be put back, and `burn-control status` shows what is live.

### Signing in from another device: `--paste-code`

With `--paste-code`, a Claude `reauth` or `add` signs in without the service's Mac, for example over SSH. The command
prints Claude's sign-in link; open it on any device, sign in, and paste the code Claude shows back into the same
terminal (typing is hidden). Burn hands the code to `claude auth login` on stdin and finishes as usual. It needs a
terminal, and waits up to five minutes for the code, as a browser sign-in does. A wrong code fails and changes nothing;
signing in to a different account than asked for fails and puts the previous login back, as above. Ctrl-C or a dropped SSH session stops the wait.

The link and the code cross in `control/signin/` (0700): the service writes the link to a file and reads the code from
a FIFO it creates, so the code passes through memory only and is never in arguments, logs, status or a file. Both are
removed when the action ends and when the service starts.

## The Claude limit hook

Claude Code can tell Burn the moment a session hits a rate limit. Add this to `~/.claude/settings.json` yourself
(Burn never edits it), with the path to your installed app:

```json
{
  "hooks": {
    "StopFailure": [
      {
        "matcher": "rate_limit",
        "hooks": [{ "type": "command", "command": "'/Users/user/Applications/Burn.app/Contents/MacOS/burn-claude' note-limit" }]
      }
    ]
  }
}
```

The command must be exactly `'<absolute path>' note-limit`, with the path in single quotes. `burn-control status`
reports the hook as installed only when it is in that form and the binary can run.

## Uninstall

```sh
./scripts/install-control.sh --uninstall
```

This stops the agent and removes its plist. Account files and logins stay as they are.
