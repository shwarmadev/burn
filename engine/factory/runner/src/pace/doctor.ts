// The account doctor: which Control accounts are being read, from the same Usage read the sampler makes.
// Stored on each paceReports row as `doctor`. A stale account raises one decide card owned by the runner; the runner
// marks it done ("Fresh again") once the account reads fresh. Only enrolled accounts count: cache-only accounts are old
// enrolments and would stay stale for ever.
import { STALE_AFTER, type Account, type Usage } from "./usage";

export type DoctorRow = {
  id: string;
  label: string;
  kind: Account["kind"];
  fresh: boolean;
  lastSeen: number | null;
  weekPct: number | null;
  active: boolean;
  plan: string | null;
  /** Why a Claude account with fresh usage still counts as stale: its token for Anthropic's usage call is missing or expired. */
  tokenProblem?: string;
  /** The open doctor card for this account, kept here between samples (sampler.ts), so one stale spell gets one card. */
  cardId?: string;
  /** Set on the calibration row (calibrationRow), not an account: `fresh` is false when the runs' % of week looks off. */
  calibration?: Calibration;
};

/**
 * The Factory's runs' summed weekPct over 7 days against the pool's measured rise, in full-account %, and the estimated
 * run rate (API-eq US$ per 1%, estimate.ts workPerPct) the check was read at.
 */
export type Calibration = { factoryPct: number; measuredPct: number; usdPerPct: number };

/** A gap over this share of the measured rise raises the calibration card. */
export const CALIBRATION_GAP = 0.25;
/** Below this measured rise (full-account %, 7 days) the check is noise and is skipped. */
export const CALIBRATION_MIN_PCT = 10;

/**
 * The calibration doctor row (docs/specs/run-cost.md): the Factory's runs' weekPct (API-eq US$ over the estimated
 * `usdPerPct`) summed over the last 7 days, against the pool's measured rise over the same days. A gap over
 * CALIBRATION_GAP is a stale row, so doctorCards raises one card per provider, and closes it once the gap is back
 * within. The rate re-estimates every check, so a lasting gap means work the server's token logs miss: the owner's own use
 * of the accounts elsewhere, or a log the reader skips. Null with no 7 day reading, or too little use.
 */
export function calibrationRow(kind: Account["kind"], factoryPct: number, measuredPct: number | null, usdPerPct: number, now: number): DoctorRow | null {
  if (measuredPct === null || measuredPct < CALIBRATION_MIN_PCT) return null;
  const round = (n: number) => Math.round(n * 100) / 100;
  return {
    id: `calibration:${kind}`,
    label: `${kind === "claude" ? "Claude" : "Codex"} run cost`,
    kind,
    fresh: Math.abs(factoryPct - measuredPct) / measuredPct <= CALIBRATION_GAP,
    lastSeen: now,
    weekPct: round(measuredPct),
    active: false,
    plan: null,
    calibration: { factoryPct: round(factoryPct), measuredPct: round(measuredPct), usdPerPct },
  };
}

/**
 * `tokenProblems`: Claude account id to why its usage call has no working token (sampler.ts, from the last credit
 * poll). Such an account counts as stale, so its spend going unread raises a card instead of reading as zero.
 */
export function doctor(usage: Usage, now: number, tokenProblems: ReadonlyMap<string, string> = new Map()): DoctorRow[] {
  if (!usage.available) return [];
  return usage.accounts
    .filter((a) => a.enrolled)
    .map((a) => ({
      id: a.id,
      label: a.label,
      kind: a.kind,
      fresh: a.updatedAt !== null && now - a.updatedAt <= STALE_AFTER && !tokenProblems.has(a.id),
      ...(tokenProblems.has(a.id) ? { tokenProblem: tokenProblems.get(a.id) } : {}),
      lastSeen: a.updatedAt,
      weekPct: a.week?.pct ?? null,
      active: a.active,
      plan: a.plan,
    }));
}

/** The card key for one account, so the runner finds its own open card again. */
export const doctorKey = (accountId: string) => `pace-doctor:${accountId}`;

/** The doctor card's question and pick (card rules: q and pick are separate lines). */
export const doctorCard = (row: DoctorRow, now: number) => {
  const c = row.calibration;
  if (c)
    return {
      q: `${row.label} looks off: at the estimated US$${c.usdPerPct} API-eq per 1%, the Factory's runs add up to ${c.factoryPct}% of an account week over 7 days, but the ${row.kind} meters rose ${c.measuredPct}% (your own use counts there too).`,
      pick: "Check the report host's token logs cover every run (the rate is estimated from them), unless your own use explains the gap.",
    };
  return accountCard(row, now);
};

const accountCard = (row: DoctorRow, now: number) => ({
  q: row.tokenProblem
    ? `Control has no working Claude token for ${row.label} (${row.tokenProblem}), so its extra spend is unread.`
    : `Control has not read ${row.label} for ${row.lastSeen === null ? "a while" : `${Math.round((now - row.lastSeen) / 60_000)} min`}.`,
  pick: "Open Control and check the login.",
});

/** What to change: raise a card for each stale account with none open, close each open card whose account is fresh or gone. */
export function doctorCards(rows: DoctorRow[], open: Array<{ cardId: string; key: string }>, now: number) {
  const openKeys = new Set(open.map((c) => c.key));
  const staleKeys = new Set(rows.filter((r) => !r.fresh).map((r) => doctorKey(r.id)));
  return {
    raise: rows.filter((r) => !r.fresh && !openKeys.has(doctorKey(r.id))).map((r) => ({ key: doctorKey(r.id), ...doctorCard(r, now) })),
    done: open.filter((c) => c.key.startsWith("pace-doctor:") && !staleKeys.has(c.key)).map((c) => ({ cardId: c.cardId, note: "Fresh again" })),
  };
}
