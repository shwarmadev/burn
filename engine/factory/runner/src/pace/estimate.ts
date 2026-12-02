// Pace estimators: numbers the board shows that are measured from what the server saw, never assumed. Re-run on every
// check over the last LOG_SPAN (token-logs.ts) and labelled with the days of data behind them; null means "estimating".
// - Plan size (planSizes): how many Pro accounts one account of a plan is worth. A bigger plan's weekly % moves less for
//   the same work, so size = (work per own-% on the plan) / (work per own-% on Pro), each the median over hours where
//   exactly one account of the provider used its week (so the hour's logged work is that account's). Each side is the
//   sum of work over the sum of rise (a ratio of sums: steadier than a median of small hours). Its range is the plan's
//   middle half of hours (25th to 75th percentile) over Pro's rate, so a noisy measure shows as a wide range.
// - US$ per 1% of one account's week (workPerPct): the median API-eq work per own-% over a provider's solo hours with
//   no extra spend. runCost.ts prices each run's % of week with it, and it is Claude's US$ per 1% on extra usage too:
//   extra usage is billed at API prices, so a US$ of extra spend buys a US$ of API-eq work.
// Work is API-eq US$ from the token logs. Pure: the sampler feeds it.
import type { TokenUse } from "./token-logs";

const HOUR = 3_600_000;
const DAY = 24 * HOUR;
/** Hours are the estimators' windows. */
export const WINDOW = HOUR;
/** An hour counts toward a plan only when its account's week rose at least this (own-%): readings are whole %. */
export const MIN_RISE = 1;
/** Fewer hours than this behind a ratio and it is not an estimate yet. */
export const MIN_WINDOWS = 3;
/** A plan size needs this many solo hours on the plan and on Pro: one size moves every Codex figure, so it waits for more. */
export const MIN_SIZE_WINDOWS = 6;
/** ...and this much total rise (own-%) on each side, so whole-% rounding is a small part of what is measured. */
export const MIN_SIZE_RISE = 10;

/** One weekly reading: an account's own % of its week. */
export type Reading = { at: number; accountId: string; pct: number };
/** One account's running extra-usage spend this month, US$. */
export type SpendTotal = { at: number; accountId: string; usd: number };
/**
 * A ratio with what backs it: `days`, the calendar days (UTC) its hours span, and `windows`, how many hours. `low` and
 * `high` (plan sizes only): the 25th to 75th percentile of the plan's hours, the noise around `value`.
 */
export type Estimate = { value: number; days: number; windows: number; low?: number; high?: number };

const median = (xs: number[]) => {
  const s = [...xs].sort((a, b) => a - b);
  const m = s.length >> 1;
  return s.length % 2 ? (s[m] ?? 0) : ((s[m - 1] ?? 0) + (s[m] ?? 0)) / 2;
};
/** The q-th quantile (0 to 1) of xs, linear between the two nearest ranks. */
const quantile = (xs: number[], q: number) => {
  const s = [...xs].sort((a, b) => a - b);
  const i = (s.length - 1) * q;
  const lo = s[Math.floor(i)] ?? 0;
  const hi = s[Math.ceil(i)] ?? lo;
  return lo + (hi - lo) * (i - Math.floor(i));
};
const sum = (xs: number[]) => xs.reduce((a, b) => a + b, 0);
const round2 = (x: number) => Math.round(x * 100) / 100;
const daysOf = (ats: number[]) => new Set(ats.map((t) => Math.floor(t / DAY))).size;

/** Each account's rise in [t, t + WINDOW): readings in the hour against the last one before it. Null on a drop (a reset). */
function risesIn(byAccount: Map<string, Reading[]>, t: number) {
  const out = new Map<string, number | null>();
  for (const [id, rs] of byAccount) {
    let prev: number | null = null;
    let rise = 0;
    for (const r of rs) {
      if (r.at >= t + WINDOW) break;
      if (r.at < t) {
        prev = r.pct;
        continue;
      }
      if (prev !== null) {
        if (r.pct < prev) {
          rise = NaN;
          break;
        }
        rise += r.pct - prev;
      }
      prev = r.pct;
    }
    out.set(id, Number.isNaN(rise) ? null : rise);
  }
  return out;
}

/** Work (API-eq US$) logged in [t, t + WINDOW). */
const workIn = (uses: TokenUse[], t: number) => uses.reduce((sum, u) => (u.at >= t && u.at < t + WINDOW ? sum + u.usd : sum), 0);

/**
 * The hours in [from, to) where exactly one account's week rose (by at least MIN_RISE) and work was logged: that
 * account's work per own-%. An hour with any account's % dropping (a reset or a reset credit mid-hour) is skipped.
 */
export function soloHours(readings: Reading[], uses: TokenUse[], from: number, to: number) {
  const byAccount = new Map<string, Reading[]>();
  for (const r of [...readings].sort((a, b) => a.at - b.at)) byAccount.set(r.accountId, [...(byAccount.get(r.accountId) ?? []), r]);
  const out: Array<{ at: number; accountId: string; perPct: number; work: number; rise: number }> = [];
  for (let t = from; t + WINDOW <= to; t += WINDOW) {
    const rises = risesIn(byAccount, t);
    if ([...rises.values()].some((r) => r === null)) continue;
    const risen = [...rises].filter(([, r]) => (r ?? 0) > 0);
    const [only] = risen;
    if (risen.length !== 1 || !only || (only[1] ?? 0) < MIN_RISE) continue;
    const work = workIn(uses, t);
    if (work > 0) out.push({ at: t, accountId: only[0], perPct: work / (only[1] ?? 1), work, rise: only[1] ?? 1 });
  }
  return out;
}

/**
 * Each plan's size in Pro accounts, from the last `span` of readings and logged work. Pro is 1 by definition. A plan
 * (or Pro, its yardstick) with under MIN_SIZE_WINDOWS solo hours or MIN_SIZE_RISE total rise maps to null: "not yet
 * measured", never a guess.
 */
export function planSizes(accounts: Array<{ id: string; plan: string | null }>, readings: Reading[], uses: TokenUse[], now: number, span: number) {
  const planOf = new Map(accounts.map((a) => [a.id, a.plan ?? "pro"]));
  const hours = soloHours(readings, uses, now - span, now);
  const byPlan = new Map<string, typeof hours>();
  for (const h of hours) {
    const plan = planOf.get(h.accountId);
    if (plan !== undefined) byPlan.set(plan, [...(byPlan.get(plan) ?? []), h]);
  }
  const pro = byPlan.get("pro") ?? [];
  const out = new Map<string, Estimate | null>();
  for (const plan of new Set(planOf.values())) {
    if (plan === "pro") continue;
    const own = byPlan.get(plan) ?? [];
    const enough = (hs: typeof hours) => hs.length >= MIN_SIZE_WINDOWS && sum(hs.map((h) => h.rise)) >= MIN_SIZE_RISE;
    if (!enough(own) || !enough(pro)) {
      out.set(plan, null);
      continue;
    }
    const all = [...own, ...pro].map((h) => h.at);
    const rate = (hs: typeof hours) => sum(hs.map((h) => h.work)) / sum(hs.map((h) => h.rise));
    const per = own.map((h) => h.perPct);
    const yardstick = rate(pro);
    out.set(plan, {
      value: round2(rate(own) / yardstick),
      days: daysOf(all),
      windows: own.length,
      low: round2(quantile(per, 0.25) / yardstick),
      high: round2(quantile(per, 0.75) / yardstick),
    });
  }
  return out;
}

/** Extra-usage US$ added in [t, t + WINDOW) across accounts: each one's rise against its last total before. `spend` sorted by time. */
function spendIn(spend: SpendTotal[], t: number) {
  let added = 0;
  const last = new Map<string, number>();
  for (const s of spend) {
    if (s.at >= t + WINDOW) break;
    const prev = last.get(s.accountId);
    if (s.at >= t && prev !== undefined) added += Math.max(0, s.usd - prev);
    last.set(s.accountId, s.usd);
  }
  return added;
}

/**
 * US$ (API-eq) of work per own-% of one account's week, from the last `span`: the median of the provider's solo hours
 * with no extra spend (an account at its limit on extra usage would add work that moves no meter; `spend` is empty for
 * Codex). Null under MIN_WINDOWS hours: "estimating", never a guess. Every plan's hours count, so with mixed plans it is
 * the typical account's %, not one plan's.
 */
export function workPerPct(readings: Reading[], uses: TokenUse[], spend: SpendTotal[], now: number, span: number): Estimate | null {
  const sorted = [...spend].sort((a, b) => a.at - b.at);
  const base = soloHours(readings, uses, now - span, now).filter((h) => spendIn(sorted, h.at) === 0);
  if (base.length < MIN_WINDOWS) return null;
  return { value: Math.round(median(base.map((h) => h.perPct)) * 100) / 100, days: daysOf(base.map((h) => h.at)), windows: base.length };
}

/** "estimated from 3 days" or "estimating" for the board. */
export const basisText = (e: Estimate | null) => (e ? `estimated from ${e.days} day${e.days === 1 ? "" : "s"}` : "estimating");

/** A plan size's basis for the board: "measured from 9 hours over 3 days, range 1.2 to 1.6", or "not yet measured". */
export const sizeBasisText = (e: Estimate | null) =>
  e
    ? `measured from ${e.windows} hour${e.windows === 1 ? "" : "s"} over ${e.days} day${e.days === 1 ? "" : "s"}` +
      (e.low !== undefined && e.high !== undefined && e.low !== e.high ? `, range ${e.low} to ${e.high}` : "")
    : "not yet measured";
