// The capacity ledger, now only for the band's low end (bandLow) and the horizon. Every unit of included capacity a
// provider has is a row { account, amount, opens, due } in pool-% (own-% x plan size, the same unit as the burn):
// - room now: what each account has left before the cap, open now, due at its next reset;
// - each fresh week to the horizon: the cap, open at reset k, due a week on; the last one cut at the horizon counts in
//   proportion.
// bandLow = the lowest steady rate at which none of that expires (idealOf). The ideal itself (the band's high end) is
// burn.ts idealPace, a simulation, since credits and Claude's budget only count right when drained in order. Pure
// functions only: burn.ts builds the pool and adds the result to ProviderBurn.
import type { ResetRule } from "./settings";

const HOUR = 3_600_000;
const DAY = 24 * HOUR;
const WEEK = 7 * DAY;
/** The ledger reaches at least this far; further when a credit or the budget is due later (horizonOf). */
export const HORIZON = 30 * DAY;

export type Row = { account: string; kind: "room" | "week"; opens: number; due: number; amount: number };
/** What the ledger needs of a pool account (burn.ts PoolAccount has it). `credits`: one expiry per reset credit. */
export type LedgerAccount = { id: string; pct: number; resetsAt: number | null; size: number; credits: number[] };

/**
 * The latest moment a credit claimed at its expiry can still be burned: a week on for restart-week (Codex), the
 * account's first reset after the expiry for keep-week-end (Claude; a week on when its reset is unknown). Sets how
 * far the horizon reaches (horizonOf).
 */
export function creditDue(a: LedgerAccount, expires: number, rule: ResetRule) {
  if (rule === "restart-week" || a.resetsAt === null) return expires + WEEK;
  let t = a.resetsAt;
  while (t <= expires) t += WEEK;
  return t;
}

/** Where the ledger ends: now + HORIZON, or later for a credit's due or the budget's (`until`). */
export const horizonOf = (pool: LedgerAccount[], rule: ResetRule, now: number, until: number | null = null) =>
  Math.max(now + HORIZON, until ?? 0, ...pool.flatMap((a) => a.credits.filter((t) => t > now).map((t) => creditDue(a, t, rule))));

/** Room now and each fresh week up to `horizon`, in pool-%. An account with no known reset counts its room to a week out. */
export function capacityRows(pool: LedgerAccount[], now: number, cap: number, horizon: number): Row[] {
  const rows: Row[] = [];
  for (const a of pool) {
    const reset = a.resetsAt ?? now + WEEK;
    const room = Math.max(0, cap - a.pct) * a.size;
    if (room > 0) rows.push({ account: a.id, kind: "room", opens: now, due: reset, amount: room });
    if (a.resetsAt === null) continue;
    for (let k = reset; k < horizon; k += WEEK) {
      const due = Math.min(k + WEEK, horizon);
      rows.push({ account: a.id, kind: "week", opens: k, due, amount: (cap * a.size * (due - k)) / WEEK });
    }
  }
  return rows;
}

/**
 * The lowest steady rate from now that spends every row by its deadline, rows taken only once open (expiring is 0).
 * Burn while nothing is open is wasted, so a row that opens late needs its amount inside its own window: one account
 * at 94% resetting in 100 hours needs a whole week's 95 / 168, not its 30 days of capacity over 30 days. Binary search,
 * as expiring only falls as the rate rises. `from` is now when any row is open now, else the first opening (a maxed
 * pool reads "0 now, x from then"). `binding`: the earliest deadline that loses just under that rate. Rate 0 and no
 * binding with nothing left.
 */
export function idealOf(rows: Row[], now: number) {
  const live = rows.filter((r) => r.amount > 1e-9 && r.due > now);
  const from = live.some((r) => r.opens <= now) ? now : live.reduce((m, r) => Math.min(m, r.opens), Infinity);
  if (!live.length) return { rate: 0, from: now, binding: null };
  // Spends everything: the whole ledger inside the shortest open window.
  const total = live.reduce((n, r) => n + r.amount, 0);
  const shortest = live.reduce((m, r) => Math.min(m, (r.due - Math.max(now, r.opens)) / HOUR), Infinity);
  let lo = 0;
  let hi = total / Math.max(shortest, 1e-6);
  while (hi - lo > SEARCH_STEP) {
    const mid = (lo + hi) / 2;
    if (expiring(live, mid, now).pct > LOST_EPS) lo = mid;
    else hi = mid;
  }
  const under = expiring(live, Math.max(0, hi - 2 * SEARCH_STEP), now).lost;
  const binding = live.reduce<number | null>((b, r, i) => ((under[i] ?? 0) > LOST_EPS && (b === null || r.due < b) ? r.due : b), null);
  return { rate: hi, from: Number.isFinite(from) ? from : now, binding };
}
/** The search stops this close to the rate (pool-%/h); the ideal shows 2 decimals. */
const SEARCH_STEP = 1e-4;
/** Pool-% lost under this is rounding, not a loss. */
const LOST_EPS = 1e-6;
export type Ideal = ReturnType<typeof idealOf>;

/**
 * What expires burning `rate` (pool-%/h) from now: each row gets the burn while it is open, soonest due first, and
 * whatever is left at its due is lost. `lost`: per row, in the input order. 0 overall means on pace.
 */
export function expiring(rows: Row[], rate: number, now: number) {
  const left = rows.map((r) => (r.due > now ? r.amount : 0));
  const lost = rows.map(() => 0);
  const times = [...new Set(rows.flatMap((r) => [Math.max(now, r.opens), r.due]).filter((t) => t > now))].sort((a, b) => a - b);
  const order = rows.map((_, i) => i).sort((a, b) => (rows[a]?.due ?? 0) - (rows[b]?.due ?? 0));
  let t = now;
  for (const next of times) {
    let burn = (rate * (next - t)) / HOUR;
    for (const i of order) {
      const r = rows[i];
      if (burn <= 1e-12) break;
      if (!r || r.opens > t || r.due <= t) continue;
      const take = Math.min(burn, left[i] ?? 0);
      left[i] = (left[i] ?? 0) - take;
      burn -= take;
    }
    for (const i of order) {
      const r = rows[i];
      if (r && r.due === next && (left[i] ?? 0) > 1e-9) {
        lost[i] = left[i] ?? 0;
        left[i] = 0;
      }
    }
    t = next;
  }
  return { pct: lost.reduce((n, x) => n + x, 0), lost };
}
