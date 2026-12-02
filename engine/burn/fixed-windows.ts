// Burn's fixed rate windows (11 Nov). Factory's boardRates (burn-rate.ts) shortens 24h, 3d and 7d to the latest pool
// account's first reading, and spreads use evenly across any gap. A returning account then made every average its
// last 1.3 hours (3 to 14 %/h on 11 Nov). Burn keeps each window's fixed span (1, 24, 72, 168 hours):
// - Complete: every pool account has valid samples across the window (covers). The rate is Factory's own, unchanged.
// - Partial: the use Burn actually observed inside the window, over the full span, so a lower bound.
//   It carries `coverage`, the % of the pool's account-time (weighted by full-account size) the samples observed,
//   floored and at most 99. The page shows it as "≥ rate" with "N% coverage" (web/factory/web/src/pace/Page.tsx).
// - Unavailable (null): nothing observed. Now follows the same rules over its hour (15 Nov): a stale idle account no
//   longer blanks it. The engine's 5-hour estimate (now-estimate.ts) still takes priority over a partial Now.
// Missing history is never read as no use, never shortens the window, and is never bridged. No raw burn stands in.
// Partial windows leave out Claude's extra-usage spend (Factory adds it to its rates), which only keeps them a lower
// bound. Factory's copy (engine/factory) is unchanged.
import { mark, sampleEvery, samplePoint, used, type Sample } from "../factory/runner/src/pace/burn";
import type { SpanRate } from "../factory/runner/src/pace/burn-rate";
import type { WeeklyPoint } from "../factory/runner/src/pace/usage";

const HOUR = 3_600_000;
const DAY = 24 * HOUR;

/** Factory's SpanRate; `coverage` (1 to 99) marks a partial window's observed lower bound. Absent: complete. */
export type WindowRate = SpanRate & { coverage?: number };
export type Rates = { now: WindowRate | null; d1: WindowRate | null; d3: WindowRate | null; d7: WindowRate | null };
/** Each rate's fixed window. */
export const SPANS = { now: HOUR, d1: DAY, d3: 3 * DAY, d7: 7 * DAY } as const;
/** The history fixedRates reads: the longest window, plus a margin for the sample before its start. */
export const LOOKBACK = SPANS.d7 + 2 * 60 * 60_000;
/** Valid samples further apart than this (one missed sample is fine) leave the windows they cross uncovered. */
export const maxGap = () => 2 * sampleEvery();

/** One account's valid samples (fresh, a finite reading on `meter`, at or before `to`), oldest first. */
const valid = (samples: Sample[], id: string, to: number, meter: "weekPct" | "fiveHourPct") =>
  samples
    .filter((s) => s.accountId === id && !s.stale && Number.isFinite(s[meter]) && Number.isFinite(s.at) && s.at <= to)
    .sort((a, b) => a.at - b.at);

/**
 * Whether every pool account has valid samples (fresh, with a reading on `meter`, the weekly % by default) across
 * [from, to]: one at or within a sample of `from` (Factory's tolerance), none further apart than maxGap after it, and
 * one within maxGap of `to`. nowEstimate (now-estimate.ts) reads its hour with meter "fiveHourPct".
 */
export function covers(samples: Sample[], pool: string[], from: number, to: number, meter: "weekPct" | "fiveHourPct" = "weekPct"): boolean {
  if (!pool.length) return false;
  for (const id of pool) {
    const at = valid(samples, id, to, meter).map((s) => s.at);
    let i = at.findLastIndex((t) => t <= from + sampleEvery());
    if (i < 0) return false;
    for (; i + 1 < at.length; i++) if ((at[i + 1] ?? 0) - (at[i] ?? 0) > maxGap()) return false;
    if (to - (at.at(-1) ?? -Infinity) > maxGap()) return false;
  }
  return true;
}

/**
 * The use observed in [from, to] over the full span: each pool account's adjacent valid samples no more than maxGap
 * apart count Factory's way (burn.ts used and mark: a refill counts from 0, sized by the sample's plan), clipped to the
 * window as useCurve interpolates. Wider gaps count nothing. `size`: each account's full-account size, for coverage.
 * Null when nothing in the window was observed.
 */
export function observed(samples: Sample[], pool: string[], from: number, to: number, size: (id: string) => number): WindowRate | null {
  const weight = (id: string) => {
    const n = size(id);
    return Number.isFinite(n) && n > 0 ? n : 1;
  };
  let use = 0;
  let seen = 0;
  for (const id of pool) {
    let prev: WeeklyPoint | undefined;
    for (const s of valid(samples, id, to, "weekPct")) {
      const p = samplePoint(s);
      if (prev && p.at > prev.at && p.at - prev.at <= maxGap()) {
        const overlap = Math.min(p.at, to) - Math.max(prev.at, from);
        if (overlap > 0) {
          use += (used(prev, p) * overlap) / (p.at - prev.at);
          seen += overlap * weight(id);
        }
      }
      // A missing interval ends the observed run, including its old high-water mark.
      prev = prev && p.at - prev.at <= maxGap() ? mark(prev, p) : p;
    }
  }
  const total = pool.reduce((n, id) => n + weight(id), 0) * (to - from);
  if (!(seen > 0) || !(total > 0)) return null;
  const hours = (to - from) / HOUR;
  return { rate: Math.floor((use / hours) * 100) / 100, hours, coverage: Math.max(1, Math.min(99, Math.floor((seen / total) * 100))) };
}

/**
 * Each window complete (Factory's rate), partial (observed) or null. `samples`: the provider's
 * samples from at least `now - LOOKBACK`; `pool`: its in-pool account ids; `now`: when the rates were read; `size`: each
 * pool account's full-account size (report accounts' `size`), 1 when unknown.
 */
export function fixedRates(rates: Rates, samples: Sample[], pool: string[], now: number, size: (id: string) => number = () => 1): Rates {
  const keep = (k: keyof Rates) => {
    const r = rates[k];
    if (r !== null && r.hours >= SPANS[k] / HOUR && covers(samples, pool, now - SPANS[k], now)) return r;
    return pool.length ? observed(samples, pool, now - SPANS[k], now, size) : null;
  };
  return { now: keep("now"), d1: keep("d1"), d3: keep("d3"), d7: keep("d7") };
}
