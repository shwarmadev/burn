// Subscription use, read live from the files Control writes. Nothing here is stored.
// FC writes times as seconds since 2001-01-01 (Apple epoch); add APPLE_EPOCH for Unix seconds.
// config.json also holds secrets (tokens, keychain names): only account ids, the paid fallback id,
// the active Codex id, Codex plans and email local parts are read. Nothing here writes to Control.
// Ported from the old factory unchanged but for recordIncidents and openIncidents (SQLite incident cards), left out.
import { closeSync, existsSync, openSync, readdirSync, readFileSync, readSync, statSync } from "node:fs";
import { join } from "node:path";

export const APPLE_EPOCH = 978_307_200;
/** Numbers older than this are marked stale and left out of the headroom count. */
export const STALE_AFTER = 30 * 60_000;

export type Meter = { pct: number; resetsAt: number | null; resetPassed: boolean };
export type Account = {
  id: string;
  kind: "claude" | "codex";
  label: string;
  /** Email local part, shown small. */
  who: string | null;
  /** Control's current account for this provider. */
  active: boolean;
  /**
   * The account Control calls its Claude paid fallback (see COUNT_PAID_FALLBACK_ALLOWANCE). A marker only,
   * not a spend signal: whether extra usage is being spent is burn.ts onExtra.
   */
  paid: boolean;
  /** Listed in config.json. Accounts only in the cache are old enrolments. */
  enrolled: boolean;
  /** Codex plan from config.json ("pro", "prolite"); null for Claude. */
  plan: string | null;
  /**
   * Weekly reset credits left: one expiry time (ms) per credit. Codex's come from its cache file; Claude's are
   * filled in by credits.ts. Null when unknown.
   */
  resetCredits: number[] | null;
  fiveHour: Meter | null;
  week: Meter | null;
  updatedAt: number | null;
  stale: boolean;
  /** Set by withAssumed: Control cannot read this account, so `week` is a stated assumption, not a reading. */
  assumed?: { from: number; why: string };
  /** The provider's own weekly % at `at`, read apart from Control (credits.ts withCredits); the check on `week`. */
  check?: ProviderCheck;
};
/** `source`: "Anthropic" (its usage API, with the account's own token) or "Codex CLI log" (the CLI's rate_limits). */
export type ProviderCheck = { pct: number; at: number; source: string };
export type Usage = { available: true; accounts: Account[] } | { available: false; why: string };

const isRecord = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null && !Array.isArray(v);
const num = (v: unknown) => (typeof v === "number" && Number.isFinite(v) ? v : null);
const appleMs = (v: unknown) => {
  const s = num(v);
  return s === null ? null : (s + APPLE_EPOCH) * 1000;
};

function readJson(path: string): unknown {
  if (!existsSync(path)) return null;
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch {
    return null;
  }
}

function meter(v: unknown, now: number): Meter | null {
  if (!isRecord(v)) return null;
  const pct = num(v.utilization);
  if (pct === null) return null;
  const resetsAt = appleMs(v.resetsAt);
  const resetPassed = resetsAt !== null && resetsAt <= now;
  return { pct: resetPassed ? 0 : Math.max(0, Math.min(100, pct)), resetsAt, resetPassed };
}

type Profiles = { claude: Map<string, string>; codex: Map<string, string>; plans: Map<string, string>; paidClaude: string | null; activeCodex: string | null };

/** id -> email local part, in config order, plus the paid fallback and active Codex ids. */
function profiles(config: unknown): Profiles {
  const claude = new Map<string, string>();
  const codex = new Map<string, string>();
  const plans = new Map<string, string>();
  const local = (e: unknown) => (typeof e === "string" ? (e.split("@")[0] ?? "") : "");
  if (!isRecord(config)) return { claude, codex, plans, paidClaude: null, activeCodex: null };
  for (const p of Array.isArray(config.claude_profiles) ? config.claude_profiles : []) {
    if (isRecord(p) && typeof p.account_uuid === "string") claude.set(p.account_uuid, local(p.email));
  }
  const cx = isRecord(config.codex) ? config.codex : {};
  for (const p of Array.isArray(cx.profiles) ? cx.profiles : []) {
    if (isRecord(p) && typeof p.account_id === "string") {
      codex.set(p.account_id, local(p.email));
      if (typeof p.plan === "string") plans.set(p.account_id, p.plan);
    }
  }
  const str = (v: unknown) => (typeof v === "string" && v ? v : null);
  return { claude, codex, plans, paidClaude: str(config.claude_paid_fallback_account_uuid), activeCodex: str(cx.active_account_id) };
}

/** Codex's reset credits: availableResetCredits, with one Apple-epoch expiry each in resetCreditExpiries (soonest first). */
function credits(usage: Record<string, unknown>): number[] | null {
  const left = num(usage.availableResetCredits);
  if (left === null) return null;
  const expiries = (Array.isArray(usage.resetCreditExpiries) ? usage.resetCreditExpiries : []).map(appleMs).filter((t): t is number => t !== null).sort((a, b) => a - b);
  // A credit with no expiry listed is left out rather than given a made-up one.
  return expiries.slice(0, left);
}

function accountsIn(file: unknown, kind: Account["kind"], known: Map<string, string>, now: number, flags: { active: string | null; paid: string | null; plans?: Map<string, string> }): Account[] {
  if (!isRecord(file) || !isRecord(file.accounts)) return [];
  const order = [...known.keys()];
  // Only accounts in Control's config: cancelled ones linger in its cache files and must not show anywhere.
  // A config that lists none for this provider (unreadable or older) keeps every cached account.
  const ids = Object.keys(file.accounts).filter((id) => !known.size || known.has(id)).sort((a, b) => {
    const ia = order.indexOf(a);
    const ib = order.indexOf(b);
    return (ia < 0 ? 1e9 : ia) - (ib < 0 ? 1e9 : ib) || a.localeCompare(b);
  });
  return ids.map((id, i) => {
    const entry = (file.accounts as Record<string, unknown>)[id];
    const usage = isRecord(entry) && isRecord(entry.usage) ? entry.usage : {};
    const updatedAt = isRecord(entry) ? appleMs(entry.updatedAt) : null;
    return {
      id,
      kind,
      label: `${kind === "claude" ? "Claude" : "Codex"} ${i + 1}`,
      who: known.get(id) || null,
      active: id === flags.active,
      paid: id === flags.paid,
      enrolled: known.has(id),
      plan: flags.plans?.get(id) ?? null,
      resetCredits: kind === "codex" ? credits(usage) : null,
      fiveHour: meter(usage.fiveHour, now),
      week: meter(usage.weekly, now),
      updatedAt,
      stale: updatedAt === null || now - updatedAt > STALE_AFTER,
    };
  });
}

/** `activeClaude` comes from the decision log (see readDecisions); Codex's active id is in config.json. */
export function readUsage(dir: string, now: number, activeClaude: string | null = null): Usage {
  const claudeFile = readJson(join(dir, "native-claude-cache.json"));
  const codexFile = readJson(join(dir, "native-codex-cache.json"));
  if (claudeFile === null && codexFile === null) return { available: false, why: `No account usage files in ${dir}` };
  const known = profiles(readJson(join(dir, "config.json")));
  const accounts = [
    ...accountsIn(claudeFile, "claude", known.claude, now, { active: activeClaude, paid: known.paidClaude }),
    ...accountsIn(codexFile, "codex", known.codex, now, { active: known.activeCodex, paid: null, plans: known.plans }),
  ];
  if (accounts.length === 0) return { available: false, why: "The account files list no accounts" };
  return { available: true, accounts };
}

/**
 * Count the Claude account Control calls its paid fallback as a normal subscription. It is a Max 20x plan
 * like the rest, so its weekly allowance is room (never its pay-as-you-go extra: every count stops at its limit).
 * Off: it is left out of room, headroom, lane slots and the burn pool, and using it marks Claude tight.
 */
export const COUNT_PAID_FALLBACK_ALLOWANCE = true;
export const countsAsRoom = (a: Pick<Account, "paid">) => !a.paid || COUNT_PAID_FALLBACK_ALLOWANCE;

/** Lanes one Claude subscription carries when it has room. */
export const LANES_PER_ACCOUNT = 3;

/** Room for a new lane: a counted Claude subscription (see countsAsRoom) with 5-hour use under 80% and weekly use under 90%. */
export const hasRoom = (a: Account) => a.kind === "claude" && countsAsRoom(a) && (a.fiveHour?.pct ?? 0) < 80 && (a.week?.pct ?? 0) < 90;

/**
 * Free lane slots per Claude account. Busy work on a lane tied to an account counts against it;
 * busy work with no account (or no lane yet) is spread over the accounts with the most room.
 */
export function freeSlots(accounts: Account[], busyByAccount: Map<string, number>, busyUnassigned: number) {
  const slots = accounts
    .filter((a) => a.kind === "claude")
    .map((a) => {
      const busy = (busyByAccount.get(a.label) ?? 0) + (busyByAccount.get(a.id) ?? 0) + (a.who ? (busyByAccount.get(a.who) ?? 0) : 0);
      return { account: a, busy, free: hasRoom(a) ? Math.max(0, LANES_PER_ACCOUNT - busy) : 0 };
    });
  let left = busyUnassigned;
  while (left > 0) {
    const most = slots.reduce<(typeof slots)[number] | null>((m, s) => (s.free > (m?.free ?? 0) ? s : m), null);
    if (!most) break;
    most.free--;
    most.busy++;
    left--;
  }
  return slots;
}

// ---------------------------------------------------------------------------------------------
// The always-on usage watch: Control's Claude decision log, a plain state per provider,
// and one Needs you card per incident (stored in usage_incidents, opened and closed by the server).

/** How many recent decision log lines to read. FC writes one per poll (about a minute). */
export const DECISION_LINES = 300;
const TAIL_BYTES = 4 << 20;

export type Decisions = {
  /** The Claude account FC has active now (last log line). */
  active: string | null;
  lines: number;
  paidLines: number;
  noTargetLines: number;
  lastPaidAt: number | null;
  lastNoTargetAt: number | null;
  /** Start of the current run on the paid account, if FC is on it now. */
  paidSince: number | null;
};

let decisionCache: { key: string; value: Decisions } | null = null;

/** Last DECISION_LINES lines of a JSON-lines file, reading only the tail. */
const tailLines = (path: string) => tailText(path, TAIL_BYTES).filter(Boolean).slice(-DECISION_LINES);

/** Last bytes of a file as lines; the first, likely cut, line is dropped when the file is longer. */
function tailText(path: string, bytes: number): string[] {
  const size = statSync(path).size;
  const start = Math.max(0, size - bytes);
  const buf = Buffer.alloc(size - start);
  const fd = openSync(path, "r");
  try {
    readSync(fd, buf, 0, buf.length, start);
  } finally {
    closeSync(fd);
  }
  const lines = buf.toString("utf8").split("\n");
  if (start > 0) lines.shift();
  return lines;
}

/** The Codex CLI's latest weekly reading: its plan, % used and when the week resets (ms). */
/** `accountId`: the ChatGPT account the session ran under (session_meta creator_account_id, the same id as
 * Control's); null in a log that names none. */
export type CodexLogReading = { at: number; plan: string | null; pct: number; resetsAt: number; accountId: string | null };
let codexLogCache: { key: string; value: CodexLogReading | null } | null = null;

/**
 * The newest weekly rate limit the Codex CLI logged (token_count events in sessions/YYYY/MM/DD/rollout-*.jsonl carry
 * OpenAI's own rate_limits on every turn) from session files written in the last STALE_AFTER. Only the time, plan,
 * used % and reset time are read. The log names no account; withCredits matches it by reset time. Null when none.
 */
export function readCodexLog(codexHome: string, now: number): CodexLogReading | null {
  const days = [0, 1].map((d) => {
    const t = new Date(now - d * 86_400_000);
    return join(codexHome, "sessions", String(t.getFullYear()), String(t.getMonth() + 1).padStart(2, "0"), String(t.getDate()).padStart(2, "0"));
  });
  const files: Array<{ path: string; mtime: number; size: number }> = [];
  for (const dir of days) {
    if (!existsSync(dir)) continue;
    for (const name of readdirSync(dir)) {
      if (!name.endsWith(".jsonl")) continue;
      const path = join(dir, name);
      const st = statSync(path);
      if (st.mtimeMs >= now - STALE_AFTER && st.mtimeMs <= now + 60_000) files.push({ path, mtime: st.mtimeMs, size: st.size });
    }
  }
  const newest = files.sort((a, b) => b.mtime - a.mtime).slice(0, 3);
  const key = newest.map((f) => `${f.path}:${f.mtime}:${f.size}`).join("|");
  if (codexLogCache?.key === key) return codexLogCache.value;
  let best: CodexLogReading | null = null;
  for (const f of newest)
    for (const line of tailText(f.path, 512 << 10).reverse()) {
      if (!line.includes('"token_count"') || !line.includes('"rate_limits"')) continue;
      try {
        const j: unknown = JSON.parse(line);
        const p = isRecord(j) && isRecord(j.payload) ? j.payload : null;
        const rl = p && isRecord(p.rate_limits) ? p.rate_limits : null;
        const at = isRecord(j) && typeof j.timestamp === "string" ? Date.parse(j.timestamp) : NaN;
        if (!rl || rl.limit_id !== "codex" || !Number.isFinite(at)) continue;
        // The weekly window is whichever of primary and secondary runs 7 days.
        const week = [rl.primary, rl.secondary].find((w) => isRecord(w) && w.window_minutes === 10_080);
        const pct = isRecord(week) ? num(week.used_percent) : null;
        const resets = isRecord(week) ? num(week.resets_at) : null;
        if (pct === null || resets === null) continue;
        if (!best || at > best.at) best = { at, plan: typeof rl.plan_type === "string" ? rl.plan_type : null, pct, resetsAt: resets * 1000, accountId: sessionAccount(f.path) };
        break; // newest in this file
      } catch {
        // a half-written line; skip it
      }
    }
  codexLogCache = { key, value: best };
  return best;
}

/** The account a rollout log's session ran under: its first line is session_meta, with creator_account_id. */
function sessionAccount(path: string): string | null {
  try {
    const first = headText(path, META_BYTES).split("\n")[0] ?? "";
    const j: unknown = JSON.parse(first);
    const p = isRecord(j) && j.type === "session_meta" && isRecord(j.payload) ? j.payload : null;
    return p && typeof p.creator_account_id === "string" && p.creator_account_id.length > 0 ? p.creator_account_id : null;
  } catch {
    return null;
  }
}
/** The session_meta line carries the base instructions too; it fits in this much. */
const META_BYTES = 256 << 10;
function headText(path: string, bytes: number): string {
  const size = Math.min(statSync(path).size, bytes);
  const buf = Buffer.alloc(size);
  const fd = openSync(path, "r");
  try {
    readSync(fd, buf, 0, size, 0);
  } finally {
    closeSync(fd);
  }
  return buf.toString("utf8");
}

/** Reads claude-decision-log.jsonl (only outcome, time and active id per line). Null when absent. */
export function readDecisions(dir: string): Decisions | null {
  const path = join(dir, "claude-decision-log.jsonl");
  if (!existsSync(path)) return null;
  const st = statSync(path);
  const paidId = profiles(readJson(join(dir, "config.json"))).paidClaude;
  const key = `${st.mtimeMs}:${st.size}:${paidId}`;
  if (decisionCache?.key === key) return decisionCache.value;
  const rows: Array<{ at: number | null; outcome: string; active: string | null }> = [];
  for (const line of tailLines(path)) {
    try {
      const j: unknown = JSON.parse(line);
      if (!isRecord(j)) continue;
      const at = typeof j.time === "string" ? Date.parse(j.time) : NaN;
      rows.push({
        at: Number.isFinite(at) ? at : null,
        outcome: typeof j.outcome === "string" ? j.outcome : "",
        active: typeof j.active_account_uuid === "string" ? j.active_account_uuid : null,
      });
    } catch {
      // a half-written line; skip it
    }
  }
  const isPaid = (r: (typeof rows)[number]) => r.outcome.includes("paid_fallback") || (paidId !== null && r.active === paidId);
  const isNoTarget = (r: (typeof rows)[number]) => r.outcome === "no_eligible_target";
  const latest = (pred: (r: (typeof rows)[number]) => boolean) => rows.filter(pred).reduce<number | null>((m, r) => (r.at !== null && (m === null || r.at > m) ? r.at : m), null);
  let paidSince: number | null = null;
  for (let i = rows.length - 1; i >= 0; i--) {
    const r = rows[i];
    if (!r || !isPaid(r)) break;
    paidSince = r.at ?? paidSince;
  }
  const value: Decisions = {
    active: rows.at(-1)?.active ?? null,
    lines: rows.length,
    paidLines: rows.filter(isPaid).length,
    noTargetLines: rows.filter(isNoTarget).length,
    lastPaidAt: latest(isPaid),
    lastNoTargetAt: latest(isNoTarget),
    paidSince,
  };
  decisionCache = { key, value };
  return value;
}

/**
 * One account's weekly % at a moment, for the burn rate and the charts (burn.ts). `size`: the account's size then in
 * full-account units (burn.ts sizeOf); left out means 1.
 */
export type WeeklyPoint = { at: number; kind: Account["kind"]; accountId: string; pct: number; size?: number };

let weeklyCache: { key: string; points: WeeklyPoint[] } | null = null;

/**
 * Each Claude account's weekly % from Control's decision log (the rotated .1 file, then the current one),
 * at or after `since`. Only lines' time and each account's id, weekly % and freshness are read; stale numbers are skipped.
 * burn.ts uses it for the time before Factory's own samples begin.
 */
export function readClaudeWeekly(dir: string, since: number): WeeklyPoint[] {
  const files = ["claude-decision-log.1.jsonl", "claude-decision-log.jsonl"].map((f) => join(dir, f)).filter((p) => existsSync(p));
  const key = files.map((p) => `${p}:${statSync(p).mtimeMs}:${statSync(p).size}`).join("|");
  if (weeklyCache?.key !== key) {
    const points: WeeklyPoint[] = [];
    for (const path of files)
      for (const line of readFileSync(path, "utf8").split("\n")) {
        if (!line) continue;
        try {
          const j: unknown = JSON.parse(line);
          if (!isRecord(j) || typeof j.time !== "string" || !Array.isArray(j.accounts)) continue;
          const at = Date.parse(j.time);
          if (!Number.isFinite(at)) continue;
          for (const a of j.accounts) {
            const pct = isRecord(a) ? num(a.weekly) : null;
            if (isRecord(a) && typeof a.account_uuid === "string" && pct !== null && a.freshness === "fresh") points.push({ at, kind: "claude", accountId: a.account_uuid, pct });
          }
        } catch {
          // a half-written line; skip it
        }
      }
    weeklyCache = { key, points };
  }
  return weeklyCache.points.filter((p) => p.at >= since);
}

export type UsageState = "ok" | "tight" | "out" | "unknown";
export const STATE_WORD: Record<UsageState, string> = { ok: "Usage OK", tight: "Usage tight", out: "Out of usage", unknown: "Usage unknown" };
export const STATE_ICON: Record<UsageState, string> = { ok: "✓", tight: "◐", out: "✕", unknown: "?" };
const RANK: Record<UsageState, number> = { unknown: 0, ok: 1, tight: 2, out: 3 };

export type Provider = {
  kind: Account["kind"];
  name: string;
  state: UsageState;
  /** Plain reasons for the state, e.g. "on the paid account since 14:10". */
  reasons: string[];
  /** Fresh accounts counted as room (not stale; the paid fallback only while COUNT_PAID_FALLBACK_ALLOWANCE is on). */
  counted: number;
  under90: number;
  stale: number;
  /** Next weekly reset that frees an account at or over 90% (else the next weekly reset). */
  nextReset: number | null;
  /** When the current trouble started, if the log says (paid fallback runs). */
  since: number | null;
  /** Labels of counted accounts at or over 90% weekly ("nearly full"), soonest weekly reset first. */
  over: string[];
  /** Labels of counted accounts under 90% weekly. */
  room: string[];
};

export type UsageSummary = { state: UsageState; providers: Provider[]; decisions: Decisions | null };

/**
 * Per provider: "out" when no counted account is under 95% weekly or FC found no eligible Claude
 * account in the last 30 minutes; "tight" when all but one are over 90% weekly (or, with
 * COUNT_PAID_FALLBACK_ALLOWANCE off, Claude was on the paid fallback in the last hour); else "ok". The header shows the worst.
 */
export function summarise(usage: Usage, decisions: Decisions | null, now: number): UsageSummary {
  const providers = (["claude", "codex"] as const).map((kind): Provider => {
    const name = kind === "claude" ? "Claude" : "Codex";
    const all = usage.available ? usage.accounts.filter((a) => a.kind === kind) : [];
    const counted = all.filter((a) => !a.stale && countsAsRoom(a));
    const stale = all.filter((a) => a.stale && countsAsRoom(a)).length;
    const weekPct = (a: Account) => a.week?.pct ?? 0;
    const under90 = counted.filter((a) => weekPct(a) < 90).length;
    const under95 = counted.filter((a) => weekPct(a) < 95).length;
    const over90 = counted.length - under90;
    const resets = (xs: Account[]) =>
      xs.map((a) => a.week?.resetsAt ?? null).filter((t): t is number => t !== null && t > now).sort((a, b) => a - b)[0] ?? null;
    const nextReset = resets(counted.filter((a) => weekPct(a) >= 90)) ?? resets(counted);
    const over = counted
      .filter((a) => weekPct(a) >= 90)
      .sort((a, b) => (a.week?.resetsAt ?? Infinity) - (b.week?.resetsAt ?? Infinity))
      .map((a) => a.label);
    const room = counted.filter((a) => weekPct(a) < 90).map((a) => a.label);
    const reasons: string[] = [];
    let state: UsageState = counted.length ? "ok" : "unknown";
    let since: number | null = null;
    const raise = (s: UsageState, why: string) => {
      reasons.push(why);
      if (RANK[s] > RANK[state]) state = s;
    };
    const d = kind === "claude" ? decisions : null;
    if (counted.length && under95 === 0) raise("out", `no ${name} account is under 95% weekly`);
    if (d?.lastNoTargetAt && now - d.lastNoTargetAt <= 30 * 60_000) raise("out", "Control found no account with room in the last 30 minutes");
    if (counted.length && over90 >= Math.max(1, counted.length - 1) && under95 > 0)
      raise("tight", `${over90} of ${counted.length} ${name} accounts are over 90% weekly`);
    if (!COUNT_PAID_FALLBACK_ALLOWANCE && d?.lastPaidAt && now - d.lastPaidAt <= 60 * 60_000) {
      since = d.paidSince;
      raise("tight", d.paidSince ? "on the paid fallback account" : "used the paid fallback account in the last hour");
    }
    return { kind, name, state, reasons, counted: counted.length, under90, stale, nextReset, since, over, room };
  });
  const state = providers.reduce<UsageState>((w, p) => (RANK[p.state] > RANK[w] ? p.state : w), "unknown");
  return { state, providers, decisions };
}

/** "Codex 1, 2 and 3" from labels that share a name; otherwise the labels in a plain list. */
export function labelList(labels: string[]) {
  const parts = labels.map((l) => /^(.+) (\d+)$/.exec(l));
  const prefix = parts[0]?.[1];
  const words = parts.every((m) => m && m[1] === prefix) && prefix ? [`${prefix} ${parts[0]?.[2]}`, ...parts.slice(1).map((m) => m?.[2] ?? "")] : labels;
  return words.length > 1 ? `${words.slice(0, -1).join(", ")} and ${words[words.length - 1]}` : (words[0] ?? "");
}

/** "Codex 3 nearly full; next resets Sun 01:10. Codex 1 and 2 have room." Nearly full is 90% or more of the week. */
export function accountLine(p: Provider, fmt: (ms: number) => string) {
  const reset = p.nextReset ? `next resets ${fmt(p.nextReset)}` : "no reset time known";
  const full = p.over.length ? `${labelList(p.over)} nearly full; ${reset}.` : "";
  const room = p.room.length ? `${labelList(p.room)} ${p.room.length === 1 ? "has" : "have"} room.` : `No ${p.name} account has room.`;
  return [full, room].filter(Boolean).join(" ");
}

/**
 * data/usage-assumed.json: a stated reading for an account Control cannot read (e.g. its box login broke
 * after a plan change), so the pool is not judged on fewer accounts than it has. Only applied while the account's
 * own reading is stale and older than `from`, and until `resetsAt`; a fresh reading always wins.
 * {"accounts": {"<id>": {"weekPct": 0, "resetsAt": "2026-10-09T16:19:00Z", "from": "2026-10-02T16:19:00Z", "why": "..."}}}
 * Burn samples keep the real readings: only the pool verdict uses this.
 */
export function withAssumed(usage: Usage, dataDir: string | undefined, now: number): Usage {
  if (!usage.available || !dataDir) return usage;
  const file = readJson(join(dataDir, "usage-assumed.json"));
  const all = isRecord(file) && isRecord(file.accounts) ? file.accounts : {};
  return {
    ...usage,
    accounts: usage.accounts.map((a) => {
      const e = all[a.id];
      if (!isRecord(e)) return a;
      const pct = num(e.weekPct);
      const resetsAt = typeof e.resetsAt === "string" ? Date.parse(e.resetsAt) : NaN;
      const from = typeof e.from === "string" ? Date.parse(e.from) : NaN;
      if (pct === null || !Number.isFinite(resetsAt) || !Number.isFinite(from) || resetsAt <= now || !a.stale || (a.updatedAt ?? 0) >= from) return a;
      return { ...a, week: { pct, resetsAt, resetPassed: false }, assumed: { from, why: typeof e.why === "string" ? e.why.slice(0, 200) : "" } };
    }),
  };
}
