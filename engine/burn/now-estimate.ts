// Burn's Now addition to Factory's maths: "Now" estimated from the 5-hour meter. Weekly % moves in
// whole points, so the last hour's weekly burn reads 0 or 1 through a busy hour (Factory shows "<1" for Codex). The
// 5-hour meter moves about 6.6x as fast. The estimate is the last hour of 5-hour meter use, converted per account at
// its own weekly-per-5-hour ratio over the last week, then read by Factory's own 1 hour rate (burn-rate.ts boardRates),
// so it is in the same unit as rates.now. Only "Now" shows it, marked ≈; every other number stays on the weekly meter.
// It is left out (null) unless every pool account has a ratio and 5-hour readings across the whole hour, by the same
// coverage rule as the fixed windows (fixed-windows.ts covers): a missing account would undercount, and a gap would
// spread its use across the hour (11 Nov: a 40 minute gap read 1.8 %/h over a null rates.now).
// Claude's extra-usage spend counts in it as in Factory's rates (burn.ts burnNow: spendPoints at the US$ per 1%), so an
// hour on extra usage with every account full reads its spend, not 0.
import { boardRates } from "../factory/runner/src/pace/burn-rate";
import { sizeOf, type Sample } from "../factory/runner/src/pace/burn";
import { covers } from "./fixed-windows";
import type { WeeklyPoint } from "../factory/runner/src/pace/usage";

const MIN = 60_000;
const HOUR = 60 * MIN;
const DAY = 24 * HOUR;
/** The ratio is read over this much history. */
export const RATIO_LOOKBACK = 7 * DAY;
/** 5-hour points an account needs in that history for its own ratio; under it the provider's pooled ratio stands in. */
export const RATIO_MIN_FIVE = 150;
/** Reading pairs further apart than this are left out of the ratio, as are pairs where either meter dropped (a reset). */
export const RATIO_MAX_GAP = 15 * MIN;
/** The 5-hour readings the hour's rate is read from (an hour, plus the reading before it). */
const READ_BACK = 2 * HOUR;

/** Weekly % per 5-hour %, per account, from fresh sample pairs where both meters rose together. The pooled ratio is "*". */
export function fiveHourRatios(samples: Sample[]): Map<string, number> {
  const sums = new Map<string, { week: number; five: number }>();
  const last = new Map<string, Sample>();
  for (const s of [...samples].sort((a, b) => a.at - b.at)) {
    if (s.stale || s.weekPct === null || s.fiveHourPct === null) continue;
    const p = last.get(s.accountId);
    if (p && p.weekPct !== null && p.fiveHourPct !== null && s.at - p.at <= RATIO_MAX_GAP && s.weekPct >= p.weekPct && s.fiveHourPct >= p.fiveHourPct) {
      const sum = sums.get(s.accountId) ?? { week: 0, five: 0 };
      sums.set(s.accountId, { week: sum.week + s.weekPct - p.weekPct, five: sum.five + s.fiveHourPct - p.fiveHourPct });
    }
    last.set(s.accountId, s);
  }
  const out = new Map<string, number>();
  for (const [id, s] of sums) if (s.five >= RATIO_MIN_FIVE) out.set(id, s.week / s.five);
  const pooled = [...sums.values()].reduce((a, s) => ({ week: a.week + s.week, five: a.five + s.five }), { week: 0, five: 0 });
  if (pooled.five >= RATIO_MIN_FIVE) out.set("*", pooled.week / pooled.five);
  return out;
}

/**
 * The last hour's burn from the 5-hour meter, in full-account % per hour, for one provider's pool (`pool`: its in-pool
 * account ids; `samples`: that provider's samples over RATIO_LOOKBACK). Each account's 5-hour readings become a running
 * total (a rise counts, a drop is a reset and counts what was used since), scaled by its ratio, with its plan's size.
 * `extra`: Claude's extra-usage spend points (spend.ts spendPoints), added as Factory adds them to its rates.
 */
export function nowEstimate(samples: Sample[], pool: string[], now: number, extra: WeeklyPoint[] = []): number | null {
  if (!pool.length || !covers(samples, pool, now - HOUR, now, "fiveHourPct")) return null;
  const ratios = fiveHourRatios(samples.filter((s) => s.at >= now - RATIO_LOOKBACK && s.at <= now));
  const recent = samples.filter((s) => !s.stale && s.fiveHourPct !== null && s.at >= now - READ_BACK && s.at <= now).sort((a, b) => a.at - b.at);
  const points: WeeklyPoint[] = [...extra];
  for (const id of pool) {
    const ratio = ratios.get(id) ?? ratios.get("*");
    const mine = recent.filter((s) => s.accountId === id);
    if (ratio === undefined || !mine.length) return null;
    let prev: number | null = null;
    let run = 0;
    for (const s of mine) {
      const pct = s.fiveHourPct ?? 0;
      if (prev !== null) run += pct >= prev ? pct - prev : pct;
      prev = pct;
      points.push({ at: s.at, kind: s.kind, accountId: id, pct: run * ratio, size: sizeOf(s) });
    }
  }
  return boardRates(points, now).rates.now?.rate ?? null;
}
