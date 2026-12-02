# Burn

Burn is a macOS menu-bar app for people who run several Claude and Codex subscriptions. It has two parts:

1. **The usage tracker** (always on). It shows how fast your subscriptions are burning: each provider's weekly use per
   hour, 24 hours, 3 days and 7 days, when the pool will run out, and how much paid extra usage you are spending. It
   only reads. It never writes to another app's files and never touches a login.
2. **Account control** (opt in, `burn-control`). A background service that switches the active Claude or Codex account
   when one runs low, and answers commands such as `burn-control switch claude <email>`. This is the only part of Burn
   that writes account state. Nothing runs it unless you install it (see [docs/control.md](docs/control.md)).

SPEC.md has the full design.

## Safety model

- **Control is opt in.** The tracker never switches, signs in or resets anything. Account writes happen only in
  `burn-control`, which you install yourself with `scripts/install-control.sh` and remove with `--uninstall`.
- **The tracker never refreshes a token.** It reads saved logins in place, cut to `accessToken` and `expiresAt`, and
  never copies, stores or logs one. Control does refresh logins before they expire, and avoids refreshing the live
  Claude Code login (that would sign Claude Code out). See [docs/control.md](docs/control.md).
- **Keychain prompts are rare.** Burn's own Keychain reads never prompt; a read that would prompt fails. Run
  `burn-control authorize` once at the Mac to allow Codex ones. The Claude Code login is read with macOS's `security`
  tool, which can ask once; choose Always Allow.
- **Writes are contained.** The tracker writes only `~/Library/Application Support/Burn/`. Control also writes the
  account state it switches (the active account's files and login) and its queue and status in `Burn/control`.
- **No tokens cross machines.** With two Macs, the sampling Mac fetches the other's per-minute US$ totals and usage
  readings (with account IDs) over ssh, and the laptop fetches the report (with account labels) back. Never a token.

## How the tracker works

Burn's pace engine is TypeScript (`engine/`), bundled with esbuild and run inside the app in JavaScriptCore on a local
SQLite store. The page and drop-down are a small React app (`web/`) bundled into one HTML file inside the app.

- **What it reads:** the account files in `~/Library/Application Support/claude-plan-watch` (account ids, usage caches,
  decision logs, saved Claude logins), the Codex CLI's `~/.codex`, and the Claude Code and Codex token logs
  (`~/.claude/projects`, `~/.codex`), priced per minute.
- **Two machines (optional):** a Mac that never sleeps samples every 5 minutes (`burn sampler`, installed by
  `scripts/install-sampler.sh <laptop>`). A laptop runs `burn reader` (`scripts/install-reader.sh <laptop>`), so each
  account is read from whichever machine has a working login. The app fetches the sampler's report over ssh every minute.
  There is no web server.
- **Cmd+8** shows or hides the window.

"Now" (the last hour) is estimated from the 5-hour meter and shown with "≈", because weekly % moves in whole points.
Every rate is over its full window. A window with gaps shows a lower bound, "≥ rate", with its coverage.

## Build profiles

Every build takes its zone, monthly budget, report host and bundle identifiers from a build profile: `BURN_PROFILE`
(an absolute path) or `profile/public.json`. The public profile uses UTC, no budget and `dev.burn.*` identifiers.
Budget changes need a rebuild. The sampler and reader installs refuse to replace an installed `burn` built from another
profile: rerun with that profile's `BURN_PROFILE`, or pass `--replace-profile` to switch.

## Build and test

From a clean checkout, in order:

```sh
(cd engine && npm ci && node build.mjs && npm test)   # generate the engine Swift needs, then its tests
(cd web && npm ci && npm test && npm run build)       # page tests, then the bundle `shots` and the app use
(cd web && npm run shots)                             # screenshot check of the page and drop-down
swift build && swift test
./scripts/build-app.sh                                # build/Burn.app, signed with your Apple Development identity
```

`engine/factory/` and `web/factory/` began as a copy of an earlier pace tracker ("Factory"). Burn owns them and edits
them in place.

## Parity

`Tests/BurnCoreTests/ParityTests.swift` ticks Burn's engine on frozen inputs when `BURN_PARITY_DIR` is set, and is
skipped otherwise. The run that freezes the inputs needs a checkout of the earlier tracker and lives outside this tree.

## License

MIT. See [LICENSE](LICENSE).
