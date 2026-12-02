# Burn: spec

Burn is a macOS menu-bar app that shows the burn rate of the Claude and Codex subscriptions. It replaces an earlier
pace tracker, Factory, and its usage chip. **Port, do not redesign:** the maths and the visuals are Factory's own.

## Two parts

- **The usage tracker** (this spec, almost all of it). Read only: it never writes another app's files and never
  touches a login.
- **Account control** (`burn-control`, opt in). The only part that writes account state: it switches the active Claude
  or Codex account and answers commands through a queue. It is a port of the account code of the original Control app
  (the app that owns `~/Library/Application Support/claude-plan-watch`), run as a LaunchAgent without a window. Nothing
  runs it unless the user installs it with `scripts/install-control.sh`. See [docs/control.md](docs/control.md).

The tracker reads saved logins in place (only `accessToken` and `expiresAt`) and never refreshes, copies, stores or
logs a token. Control reads logins in full and refreshes standby ones before they expire, saving the new tokens in
place. Before refreshing a standby Claude login it checks that it is not the live Claude Code login, which refreshing
would sign out (by comparing with the Keychain, or by account identity only when its Keychain store is off after an
earlier failure). A login it is about to switch to is refreshed after checking its account ID only.
Neither copies a token off the Mac or logs one. Burn's own Keychain reads never prompt; the Claude Code login is read
with `security`, which can.

## Goals

1. **Same maths.** Factory's pace code runs as is: `runner/src/pace/`, originally copied from Factory
   into `engine/factory/` (Burn owns it now) and bundled with esbuild into JavaScriptCore. Burn adds only the wiring
   (`engine/burn/engine.ts`, as runner/src/main.ts wires it) and a host in Swift (files, fetch, store, log).
2. **Same visuals.** Factory's `web/src/pace` (Page, charts, Chip, format, parse, types, fixture, pace.css) and its
   tokens and styles, originally copied into `web/factory/` (Burn owns it now). The drop-down is the Chip's toast; the window is the
   Chip's open state (`.usage > .upage-wrap > PacePage`).
3. **Proven.** Factory's own tests run on the copies
   (engine: plain and through Burn's shims). Parity runs Factory's live code and Burn's engine on one frozen snapshot
   and the stored reports must be equal. A screenshot diff compares Factory's chip and page with Burn's.

## The one addition: "Now" from the 5-hour meter

Weekly % moves in whole points, so "Now" (the 1h weekly burn) reads 0 or 1 through a busy hour. Burn estimates it
from the 5-hour meter, which moves about 6.6x as fast (`engine/burn/now-estimate.ts`):

- Per account, the ratio of weekly % to 5-hour % over the last 7 days, from reading pairs at most 15 min apart where
  both rose. An account with under 150 points of 5-hour movement uses the pooled ratio.
- The last hour of 5-hour use times that ratio, read with Factory's own 1h rate (burn-rate.ts boardRates).
- Plus Claude's extra-usage spend, as Factory's rates add it (burn.ts burnNow: each enrolled account's spend at the
  report's estimated US$ per 1%). With every account full, extra usage is the whole burn; without it "Now" read 0.
- Left out (null) unless every pool account has a ratio and 5-hour readings across the whole hour, by the fixed
  windows' coverage rule below (`covers`): a missing account would undercount, and a gap would spread its use over the
  hour. On 11 Nov a 40 minute gap read 1.8 %/h while the 1h rate was null; it now reads "not yet".
- Shown as "≈1.4", titled "Estimated from the 5-hour meter", in the toast and on the page
  (Chip.tsx and Page.tsx in `web/factory/web/src/pace`).

## The one fix: fixed rate windows

Factory's board rates (burn-rate.ts boardRates) shorten 24h, 3 day and 7 day to the latest pool account's first
reading, and spread use evenly across a gap. On 11 Nov a returning account (no valid samples for 9 days) made all
three read its last 1.3 hours, 3 to 14 %/h. Burn keeps each window's fixed span, 1, 24, 72 or 168 hours
(`engine/burn/fixed-windows.ts`):

- Complete: every pool account has valid samples (fresh, with a weekly %) across the window: one within a sample of
  the start (Factory's tolerance), none more than two sample intervals apart, the last within two of the report. The
  rate is Factory's own, unchanged.
- Partial: the use observed inside the window, divided by the full span, so a lower bound.
  Only adjacent valid samples at most two sample intervals apart count, each by Factory's own maths (burn.ts used and
  mark: a refill counts from 0, sized by the sample's plan), clipped to the window. Wider gaps count nothing, and an
  account is never extrapolated before its first reading. The rate is floored to 0.01 and carries `coverage`: the %
  of the pool's account-time in the window (weighted by each account's full-account size) that was observed, floored,
  1 to 99. Zero observed use with some coverage is "≥ 0". Claude's extra-usage spend is left out of a partial rate,
  which only keeps it a lower bound.
- Unavailable (null): nothing in the window observed, or no pool. Now follows the same rules over its hour (15 Nov), so
  one stale idle account no longer blanks it; the 5-hour estimate (nowEst) still takes priority over a partial Now.
- Checked against Burn's own samples, as of each report's computedAt. Factory's copy is unchanged.
- The page shows a partial rate as "≥ rate" with "N% coverage" under it, the burn chart's average line as "24h avg
  ≥ rate · N% coverage", and a null rate as "not yet" with no average line, never the raw burn
  (Page.tsx and charts.tsx, with `coverage` carried through Factory's parser and PaceRate type). The toast's
  24h number does the same (Chip.tsx and format.ts), and Factory's Chip test, which expected
  the raw burn with no rates, now expects them. A partial Now reads "≥ rate" with its coverage on the page (Num), the toast
  (Chip.tsx) and the menu bar title ("C ≥2.4 50%", engine.ts menuTitle).
- 11 Nov replay of the server's history (read-only snapshot): Claude, whose pool has a returning account, read 24h ≥ 3.94
  (78%), 3 day ≥ 2.58 (73%), 7 day ≥ 2.55 (71%), where Factory read 10.43 over 3.2 hours for all three. Codex's
  windows are complete and unchanged: 0.71, 0.42, 0.32.

## Inputs (read in place, never written)

| Source | What Burn reads |
| --- | --- |
| `~/Library/Application Support/claude-plan-watch/` (Control's files) | `config.json`, `native-*-cache.json`, the decision logs; from `credentials/claude/<id>.json` only `accessToken` and `expiresAt` |
| The server's login keychain, `Claude Code-credentials` (the Claude CLI's own login) | only `accessToken` and `expiresAt`, as Factory's runner reads it (readLiveClaude) |
| `~/.codex` | the Codex CLI's rate limits |
| `~/.claude/projects`, `~/.codex` on the laptop and the server | token logs, priced per minute by Factory's token-logs.ts |

**Tokens are never copied, stored, logged or refreshed.** A refresh logs the account out of Control. The tracker
never writes to Control's files; only the opt-in `burn-control` changes account state.

## The server samples, the laptop shows

The laptop sleeps (30 Oct: 1 or 2 samples an hour overnight, not 12), so the engine runs on the server, which never
sleeps, as Factory's runner does:

- The server runs `burn sampler --peer <laptop>` (a LaunchAgent, `Sources/BurnCore/Sampler.swift`): every minute the
  laptop's readings, then the engine's tick, written to `report.json`; every 5 minutes both machines' token minutes.
- The laptop runs `burn reader` (a LaunchAgent): every minute its `tokens.json` and `readings.json`, which the server
  fetches over ssh (`burn tokens --since <ms>`, `burn readings`).
- The laptop's app only shows: every minute it fetches `burn report` over ssh (`ssh -o BatchMode=yes <server>`) and
  pushes it into the page. It says when the server cannot be reached, its sampler has stopped, or the server cannot read the
  laptop.

## Token logs from both machines

Factory reads only the server's agent logs. Burn counts work wherever it ran (`engine/burn/tokens.ts`):

- Each machine runs Factory's reader and sums priced uses per minute. Only times and US$ leave a machine.
- Both machines are merged and cut where the older reading ends. Until the laptop has answered once, no token use is
  handed over and estimates read "estimating", never a box-only guess.
- A laptop ssh cannot reach is asleep or away and does no agent work: its minutes count as read up to now. When it
  answers again, its tail since its last read replaces those minutes, so late work is counted from the next sample on.

## Control readings from both machines

Each machine's Control keeps its own logins, and one can lapse on a machine and not the other (for example, an account
rejected on the laptop while in use on the server). Factory reads only the server's. Burn reads each account wherever it can
(`engine/burn/peer.ts`):

- The server's sampler checks credits with its own logins (read in place, never refreshed). An account whose saved login
  has expired is checked with the Claude CLI's keychain token when that token is the account's (Factory's
  readLiveClaude). The laptop never reads its keychain.
- The laptop's reader writes `readings.json`: its usage caches (`native-*-cache.json`) as they are (they hold no
  tokens), and every 30 minutes a credits check with its own logins. No token crosses.
- **Usage:** per account, whichever machine's Control read it last (its own `updatedAt`). While the laptop
  sleeps, its last readings stay and the server's newer ones win.
- **Credits and spend:** the server's own check first; an account it could not check takes the laptop's (if under an
  hour old).
- An account neither machine can read stays stale. Nothing is guessed.

## Store and settings

- Burn writes only `~/Library/Application Support/Burn/`: on the server `burn.db` (SQLite), `engine.log` and
  `report.json`; on the laptop `tokens.json` and `readings.json`. `settings.json` is read on the server.
- `burn.db` holds the samples and spend that Factory's store holds (`engine/burn/store.ts`). Reports are in memory.
- **The 15 to 27 Oct 2026 gap stays a gap.** Nothing is ever filled in by guessing.
- Monthly budget: the build profile's `budgetAud` (A$).

## Runtime

- **Every minute (box):** the laptop's readings, then `Engine.tick(now)`; Factory's sampler keeps its own 5 minute
  cadence.
- **Every 5 minutes (box):** both machines' token minutes.
- **Every minute (laptop app):** the server's report.
- **No web server.** The page is one HTML file inside the app bundle. Swift pushes each report into it
  (`window.burn.push`) once the page says it is ready.
- **Times** are in the build profile's zone (`zone`, `zoneLabel`).

## UI

- **Menu-bar label:** `C ≈2.4 X <1`, each provider's Now, read as the page reads it.
- **Drop-down:** Factory's Chip toast. Clicking it opens the window.
- **Window:** Factory's PacePage. Close or Esc hides it.
- **Cmd+8** shows or hides the window, from launch. Opening Burn again also shows it.
- **Style rules** (Factory's own): no blue, no continuously repainting animations, no em dashes.

## Layout

```
engine/factory/      Factory's runner/src/pace, now owned by Burn
engine/burn/         Burn's wiring: engine, host, store, tokens, peer, now-estimate, fixed-windows, shims
Sources/BurnCore     the Swift host: Engine (JavaScriptCore), Store, Tokens, Sampler, Remote (ssh), Paths
Sources/burn         CLI: sampler (box), reader (laptop), tokens, readings, report
Sources/BurnAppSupport  Cmd+8 hotkey and window presenter
Sources/BurnApp      the app: menu bar, window, web views
Sources/BurnControl  burn-control: the account service, its queue, status and composition seam
Sources/UsageWatchCore, UsageWatchModels  the account code burn-control runs (switching, Keychain reads, hook check)
Sources/BurnClaude   burn-claude: the Claude limit hook helper
web/factory/         Factory's web/src/pace, now owned by Burn, with the "≈" and fixed-window changes
web/burn/            Burn's entry
web/shots/           the screenshot diff
```

## Verification

1. `swift test`: the Swift host, store and engine in JavaScriptCore.
2. `cd engine && npm test`: Factory's pace tests, plain and through Burn's shims, and Burn's own.
3. `cd web && npm test`: Factory's chip tests on the copied files, and the "≈" patch.
4. Parity (outside this tree; `ParityTests` is Burn's side): 13 ticks on one snapshot, Factory's live code against Burn's engine, equal reports.
5. Screenshot diff (`npm run shots`): Factory's chip and page against Burn's on `?fixture=1`.
6. A live run: the server's samples land every 5 minutes with the laptop asleep or awake, every account Factory reads
   reads alike, the laptop's menu shows both rates, and Cmd+8 toggles the window.

## Out of scope

For the tracker: switching accounts (that is `burn-control`, opt in) and any change to Factory.
