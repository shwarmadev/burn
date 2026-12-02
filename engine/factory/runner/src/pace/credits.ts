// Claude weekly reset credits ("cedar_ember" grants), per account, from Anthropic's GET /api/oauth/usage. The call
// uses the access token Control keeps in its vault (credentials/claude/<account id>.json); only accessToken
// and expiresAt are read from that file. Tokens are never refreshed (a refresh rotates the refresh token and logs the
// account out of Control), never stored and never logged. An expired token or a failed call keeps the last
// known value and notes why. The server polls with every 5-minute sample (burn.ts sampleEvery(), settings burn.sampleEveryMin); burn.ts counts the
// credits under Claude's rule (a top-up inside the current week). The same answer carries Anthropic's own weekly %
// (seven_day.utilization), kept as the provider check on Control's figure; Codex's check comes from the Codex
// CLI's session logs (usage.ts readCodexLog). Both land on Account.check via withCredits. It also carries the
// account's usage-credit spend this month (extra_usage), saved once an hour to spend_history for the pace page (spend.ts).
// The active account's vault copy goes stale while the Claude CLI uses it (the CLI refreshes its own token into the
// keychain), so once that copy expires the account is read with the CLI's live token (readLiveClaude): read-only, the same
// keychain item the CLI reads, matched to an account by Anthropic's profile call. reset_credits.spend_at is the last
// time the spend was read, so a failing account shows "spend unread since" rather than a silent 0.
// Ported from the old factory unchanged but for its SQLite parts: withCredits takes the known credit states, and
// pollClaudeCredits returns each account's new state (merged as the old upsert did, see mergeCredit) and the spend
// readings, for the caller to store.
import { execFile } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { readCodexLog, type Account, type Usage } from "./usage";
import type { SpendReading } from "./spend";

// No skip_spend: the same answer carries extra_usage, the account's usage-credit spend this month (parseSpend).
const USAGE_URL = "https://api.anthropic.com/api/oauth/usage?cedar_ember=1";
// Without the CLI user agent and x-app the API answers ineligible ("surface") with no grants.
const HEADERS = { "anthropic-beta": "oauth-2025-04-20", "User-Agent": "claude-cli/2.1.287 (external, cli)", "x-app": "cli" };
// Names the account a token belongs to (account.uuid).
const PROFILE_URL = "https://api.anthropic.com/api/oauth/profile";

const isRecord = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null && !Array.isArray(v);

/** One expiry (ms) per reset left, from grants that clear the weekly window and have not ended. Null when the body has no cedar_ember. */
export function parseGrants(body: unknown, now: number): number[] | null {
  if (!isRecord(body) || !isRecord(body.cedar_ember)) return null;
  const grants = Array.isArray(body.cedar_ember.grants) ? body.cedar_ember.grants : [];
  const out: number[] = [];
  for (const g of grants) {
    if (!isRecord(g)) continue;
    const left = typeof g.resets_left === "number" ? g.resets_left : 0;
    const ends = typeof g.ends_at === "string" ? Date.parse(g.ends_at) : typeof g.ends_at === "number" ? g.ends_at * (g.ends_at < 1e12 ? 1000 : 1) : NaN;
    const clears = Array.isArray(g.clears) ? g.clears : [];
    if (left > 0 && Number.isFinite(ends) && ends > now && clears.includes("seven_day")) for (let i = 0; i < left; i++) out.push(ends);
  }
  return out.sort((a, b) => a - b);
}

/** Anthropic's weekly % from the same answer (seven_day.utilization), or null when it is not there. */
export function parseWeekly(body: unknown): number | null {
  const week = isRecord(body) && isRecord(body.seven_day) ? body.seven_day.utilization : null;
  return typeof week === "number" && Number.isFinite(week) ? week : null;
}

/** The account's usage-credit spend this month (extra_usage), in the currency's minor units. Null when the answer has none. */
export type Spend = { enabled: boolean; usedMinor: number; limitMinor: number | null; currency: string; decimals: number };
export function parseSpend(body: unknown): Spend | null {
  const x = isRecord(body) && isRecord(body.extra_usage) ? body.extra_usage : null;
  if (!x) return null;
  const num = (v: unknown) => (typeof v === "number" && Number.isFinite(v) ? v : null);
  return {
    enabled: x.is_enabled === true,
    usedMinor: num(x.used_credits) ?? 0,
    limitMinor: num(x.monthly_limit),
    currency: typeof x.currency === "string" && x.currency ? x.currency : "USD",
    decimals: num(x.decimal_places) ?? 2,
  };
}

/** An OAuth access token and when it expires (ms). Held in memory for one poll; never stored or logged. */
export type Token = { accessToken: string; expiresAt: number };

/** The token in a Claude credentials blob: the vault's claude_ai_oauth or the CLI keychain's claudeAiOauth. */
export function tokenOf(blob: unknown): Token | null {
  const o = isRecord(blob) ? (isRecord(blob.claude_ai_oauth) ? blob.claude_ai_oauth : isRecord(blob.claudeAiOauth) ? blob.claudeAiOauth : null) : null;
  const accessToken = typeof o?.accessToken === "string" && o.accessToken ? o.accessToken : null;
  return accessToken ? { accessToken, expiresAt: typeof o?.expiresAt === "number" ? o.expiresAt : 0 } : null;
}

/**
 * The Claude CLI's live token from the login keychain ("Claude Code-credentials", the item the CLI itself reads with
 * `security`), or null when it cannot be read. Only works from the GUI session (the sync's LaunchAgent); over ssh the
 * keychain is locked and this is null. Read-only: the item is never written.
 */
export function readLiveClaude(): Promise<Token | null> {
  return new Promise((resolve) => {
    execFile("security", ["find-generic-password", "-s", "Claude Code-credentials", "-w"], { timeout: 10_000 }, (err, stdout) => {
      if (err) return resolve(null);
      try {
        resolve(tokenOf(JSON.parse(stdout)));
      } catch {
        resolve(null);
      }
    });
  });
}

/**
 * `week`: Anthropic's own weekly % at `at` (the last successful read), null until one succeeds. `spendAt`: the last
 * time the account's usage answer (and so its spend) was read; with `error` set, spend is unread since then.
 */
export type CreditState = { expiries: number[] | null; knownAt: number | null; error: string | null; week: { pct: number; at: number } | null; spendAt: number | null };

/** The old reset_credits upsert: a failed check keeps the last known credits, weekly % and spend time. */
export function mergeCredit(prev: CreditState | undefined, next: CreditState): CreditState {
  return {
    expiries: next.knownAt === null ? (prev?.expiries ?? null) : next.expiries,
    knownAt: next.knownAt ?? prev?.knownAt ?? null,
    error: next.error,
    week: next.week ?? prev?.week ?? null,
    spendAt: next.spendAt ?? prev?.spendAt ?? null,
  };
}

/**
 * Claude accounts get their last known credits and Anthropic's weekly %; Codex's credits come from its cache file
 * already, and the Codex account the CLI's latest logged reading belongs to gets that as its check: the one its session
 * names (creator_account_id, the same id Control uses), else the one whose week resets when the log's does.
 * Two accounts can share a reset to the second (credits claimed together on 23 Oct), which pinned Codex 2's 47% on
 * Codex 1 at 4%; the id settles it. A log that names an account not listed here (a removed profile, someone else's)
 * pins nothing: the reset time only stands in for a missing id, never for a wrong one. `codexHome`: the Codex CLI's
 * home (~/.codex); left out, no Codex check (tests).
 */
export function withCredits(usage: Usage, known: Map<string, CreditState>, codexHome?: string, now = Date.now()): Usage {
  if (!usage.available) return usage;
  const log = codexHome ? readCodexLog(codexHome, now) : null;
  const codex = usage.accounts.filter((a) => a.kind === "codex");
  const logged = !log
    ? undefined
    : log.accountId
      ? codex.find((a) => a.id === log.accountId)
      : codex.find((a) => a.week?.resetsAt != null && Math.abs(a.week.resetsAt - log.resetsAt) <= 5 * 60_000);
  return {
    ...usage,
    accounts: usage.accounts.map((a): Account => {
      if (a.kind === "claude") {
        const k = known.get(a.id);
        return { ...a, resetCredits: k?.expiries ?? null, ...(k?.week ? { check: { ...k.week, source: "Anthropic" } } : {}) };
      }
      return log && a === logged ? { ...a, check: { pct: log.pct, at: log.at, source: "Codex CLI log" } } : a;
    }),
  };
}

/**
 * Checks every Claude account once. `get` is fetch in production; tests pass a fake. `live` reads the Claude CLI's
 * current token (readLiveClaude in production): an account whose vault copy has expired (the CLI's own refreshes leave
 * the active account's copy stale) is checked with it when it is that account's. Left out (tests), vault only.
 */
export async function pollClaudeCredits(
  known: Map<string, CreditState>,
  vault: string,
  accountIds: string[],
  now: number,
  get: typeof fetch = fetch,
  live?: () => Promise<Token | null>,
) {
  const credits = new Map<string, CreditState>();
  // One reading per account with spend (enabled or already spent); the store keeps one row per account per hour.
  const spendRows: SpendReading[] = [];
  const call = (url: string, token: Token) => get(url, { headers: { ...HEADERS, Authorization: `Bearer ${token.accessToken}` }, signal: AbortSignal.timeout(20_000) });
  // The live token and its account, read once and only when a vault copy has expired: the live token shares the CLI's
  // rate limit (it answered 429 where the vault copy did not), so a good vault copy always goes first. Any failure
  // leaves it null and the account keeps its vault error.
  let current: Promise<{ id: string; token: Token } | null> | null = null;
  const liveFor = async (id: string) => {
    current ??= (async () => {
      try {
        const token = live ? await live() : null;
        if (!token || token.expiresAt <= now) return null;
        const res = await call(PROFILE_URL, token);
        const body: unknown = res.ok ? await res.json() : null;
        const owner = isRecord(body) && isRecord(body.account) && typeof body.account.uuid === "string" ? body.account.uuid : null;
        return owner ? { id: owner, token } : null;
      } catch {
        return null;
      }
    })();
    const got = await current;
    return got?.id === id ? got.token : null;
  };
  for (const id of accountIds) {
    const path = join(vault, `${id}.json`);
    let error: string | null = null;
    let expiries: number[] | null = null;
    let week: number | null = null;
    let spendAt: number | null = null;
    try {
      const vaulted = existsSync(path) ? tokenOf(JSON.parse(readFileSync(path, "utf8"))) : null;
      const token = vaulted && vaulted.expiresAt > now ? vaulted : await liveFor(id);
      if (!token) throw new Error(!existsSync(path) ? "no vault file" : !vaulted ? "no access token" : "token expired; not refreshed");
      const res = await call(USAGE_URL, token);
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const body: unknown = await res.json();
      spendAt = now;
      week = parseWeekly(body);
      const spend = parseSpend(body);
      if (spend && (spend.enabled || spend.usedMinor > 0)) {
        spendRows.push({
          account: id,
          hour: Math.floor(now / 3_600_000) * 3_600_000,
          at: now,
          usedMinor: spend.usedMinor,
          peakMinor: null,
          limitMinor: spend.limitMinor,
          currency: spend.currency,
          decimals: spend.decimals,
          enabled: spend.enabled,
        });
      }
      expiries = parseGrants(body, now);
      if (expiries === null) throw new Error("no cedar_ember in the answer");
    } catch (err) {
      // Never the token: only our own short reasons or the fetch error's name.
      error = err instanceof Error && !/Bearer|sk-ant/i.test(err.message) ? err.message.slice(0, 80) : "request failed";
    }
    credits.set(id, mergeCredit(known.get(id), { expiries: error ? null : expiries, knownAt: error ? null : now, error, week: week === null ? null : { pct: week, at: now }, spendAt }));
  }
  return { credits, spend: spendRows };
}
