// The burn rate over time, per provider: the rate chart in Home's Usage pace panel, the tile's sparkline and
// GET /usage/burn-rate.json. A point is the use across the provider's accounts (each reading's rise times the
// account's size on the plan it was on then; a refill counts from 0, see burn.ts used) over a rolling window that grows with the range shown,
// per hour. Use between two readings is spread evenly between them. Where readings cover under half the window the
// point is a gap (null), never a guess. The band is two flat lines from the report (burn.ts bandLow, bandHigh), not
// stored per point.
// Readings: usage_samples, plus before the first sample Claude's decision log and Codex's backfill (usage_backfill).
// Claude's also carry each account's extra-usage spend (spend.ts spendPoints), so spend shows as burn.
// Ported from the old factory unchanged but for its SQLite parts: readings and rateViews take what the store read
// (samples, spend rows), recordBands is gone, and there is no Codex backfill table, so before the first sample Codex
// has no readings.
import { mark, REFILL_DROP, sampleEvery, samplePoint, used, type AccountBurn, type ProviderBurn, type Sample } from "./burn";
import type { Account, Usage, WeeklyPoint } from "./usage";
import { tonightStart } from "../../../shared/day";
import { config, ZONE } from "./settings";
import { extraId, isExtraId, spendPoints, usdPerOf, type SpendReading } from "./spend";

const MIN = 60_000;
const HOUR = 60 * MIN;
const DAY = 24 * HOUR;
/** Readings are counted per 15-minute slot for coverage. */
const SLOT = 15 * MIN;

/** Each range's span, its rolling window and the spacing of its points. */
export const RANGES = {
  "1d": { span: DAY, window: 3 * HOUR, step: 5 * MIN, label: "1 day" },
  "3d": { span: 3 * DAY, window: 6 * HOUR, step: 30 * MIN, label: "3 days" },
  "7d": { span: 7 * DAY, window: 12 * HOUR, step: HOUR, label: "7 days" },
  "30d": { span: 30 * DAY, window: DAY, step: 4 * HOUR, label: "30 days" },
} as const;
export type Range = keyof typeof RANGES;
export const RANGE_KEYS = Object.keys(RANGES) as Range[];
export const isRange = (s: string | null | undefined): s is Range => typeof s === "string" && s in RANGES;

/** What the store read for one provider: samples and spend rows from `since`, oldest first. */
export type Stored = { samples: Sample[]; spend: SpendReading[] };
export type RatePoint = { t: number; rate: number | null };
/** `from`: where the average starts, the later of the range start and the first time every account has a reading; `accounts`: how many it counts. */
export type Average = { range: Range; rate: number | null; covered: number; from: number | null; accounts: number };
/** A refill seen in the readings: an account's weekly % fell by more than REFILL_DROP. `credit` when its reset credit count fell then too. */
export type Refill = { at: number; accountId: string; credit: boolean };
export type RateView = {
  kind: Account["kind"];
  range: Range;
  window: number;
  points: RatePoint[];
  averages: Average[];
  /** Weekly resets and credit uses inside the range, for the chart's ticks. */
  refills: Refill[];
};

/** Cumulative use over time across accounts: use(x) is the full-account % used from the first reading to x. */
export function useCurve(points: WeeklyPoint[]) {
  const byAccount = new Map<string, Array<{ at: number; total: number }>>();
  const last = new Map<string, WeeklyPoint>();
  for (const p of [...points].sort((a, b) => a.at - b.at)) {
    const list = byAccount.get(p.accountId) ?? [];
    const prev = last.get(p.accountId);
    const total = (list.at(-1)?.total ?? 0) + (prev === undefined ? 0 : used(prev, p));
    list.push({ at: p.at, total });
    byAccount.set(p.accountId, list);
    last.set(p.accountId, mark(prev, p));
  }
  const curves = [...byAccount.values()];
  return (x: number) => {
    let sum = 0;
    for (const c of curves) {
      const first = c[0];
      if (!first || x <= first.at) continue;
      // The last reading at or before x, then a straight line to the next one.
      let lo = 0;
      let hi = c.length - 1;
      while (lo < hi) {
        const mid = (lo + hi + 1) >> 1;
        if ((c[mid]?.at ?? 0) <= x) lo = mid;
        else hi = mid - 1;
      }
      const a = c[lo] ?? first;
      const b = c[lo + 1];
      sum += b ? a.total + ((b.total - a.total) * (x - a.at)) / (b.at - a.at) : a.total;
    }
    return sum;
  };
}

/** The rate series for one range: a point every `step` back to the range's start, the last one at `now`. */
export function rateSeries(points: WeeklyPoint[], now: number, range: Range): RatePoint[] {
  const { span, window, step } = RANGES[range];
  const use = useCurve(points);
  const slots = new Set(points.map((p) => Math.floor(p.at / SLOT)));
  const firstAt = points.reduce((m, p) => Math.min(m, p.at), Infinity);
  const need = Math.ceil(window / SLOT / 2);
  const out: RatePoint[] = [];
  const first = Math.ceil((now - span) / step) * step;
  const times: number[] = [];
  for (let t = first; t < now; t += step) times.push(t);
  times.push(now);
  for (const t of times) {
    let seen = 0;
    for (let k = Math.floor((t - window) / SLOT) + 1; k <= Math.floor(t / SLOT); k++) if (slots.has(k)) seen++;
    // Over the part of the window the readings reach, so the first window of the history is not read low.
    const from = Math.max(t - window, firstAt);
    const rate = seen >= need && t > from ? Math.round(((use(t) - use(from)) / ((t - from) / HOUR)) * 100) / 100 : null;
    out.push({ t, rate });
  }
  return out;
}

/**
 * Average use per hour over the last 1, 3, 7 and 30 days. Each starts no earlier than the first time every account
 * has a reading, so an account whose history starts later never reads as idle before it. Extra-usage spend counts
 * but never holds the start back (it is saved only while an account spends).
 */
export function averages(points: WeeklyPoint[], now: number): Average[] {
  const use = useCurve(points);
  const firsts = new Map<string, number>();
  for (const p of points) if (!isExtraId(p.accountId)) firsts.set(p.accountId, Math.min(firsts.get(p.accountId) ?? Infinity, p.at));
  const allFrom = firsts.size ? Math.max(...firsts.values()) : Infinity;
  return RANGE_KEYS.map((range) => {
    const start = Math.max(now - RANGES[range].span, allFrom);
    const covered = Number.isFinite(start) ? Math.max(0, now - start) : 0;
    const rate = covered >= HOUR ? Math.round(((use(now) - use(start)) / (covered / HOUR)) * 100) / 100 : null;
    return { range, rate, covered, from: Number.isFinite(start) ? start : null, accounts: firsts.size };
  });
}

/**
 * Readings for one provider from `since`: fresh samples (sized by the plan each was taken on), and before the first
 * sample Claude's decision log or Codex's backfill rows (sized by their plan), and for Claude each account's extra
 * spend (its running total only climbs, so it never draws a refill tick). Accounts removed from Control are
 * left out.
 */
export function readings(stored: Stored, usage: Usage, kind: Account["kind"], since: number, claudeLog: (since: number) => WeeklyPoint[]) {
  const enrolled = new Set(usage.available ? usage.accounts.filter((a) => a.enrolled).map((a) => a.id) : []);
  const samples = stored.samples.filter((s) => s.at >= since && s.kind === kind && enrolled.has(s.accountId));
  const firstSample = samples[0]?.at ?? Infinity;
  const before: WeeklyPoint[] = [];
  if (firstSample > since + SLOT && kind === "claude") before.push(...claudeLog(since).filter((p) => p.at < firstSample && enrolled.has(p.accountId)));
  const s = config().settings;
  const extra = kind === "claude" ? spendPoints(stored.spend.filter((r) => enrolled.has(r.account)), usdPerOf(s), s["claude.usdPerPct"]).filter((p) => p.at >= since) : [];
  const points = [...before, ...samples.filter((s) => !s.stale && s.weekPct !== null).map(samplePoint), ...extra].sort((a, b) => a.at - b.at);
  // Credit counts per account from the samples, to tell a credit use from a weekly reset.
  const counts = new Map<string, Array<{ at: number; left: number }>>();
  for (const x of samples) if (x.resetsLeft !== null) counts.set(x.accountId, [...(counts.get(x.accountId) ?? []), { at: x.at, left: x.resetsLeft }]);
  return { points, refills: refillsIn(points, counts) };
}

/** Refills in the readings; a fall in the account's credit count across the same two readings marks a credit use. */
export function refillsIn(points: WeeklyPoint[], counts: Map<string, Array<{ at: number; left: number }>>): Refill[] {
  const usedCredit = (id: string, from: number, to: number) => {
    const c = counts.get(id) ?? [];
    const a = [...c].reverse().find((x) => x.at <= from);
    const b = c.find((x) => x.at >= to);
    return a !== undefined && b !== undefined && b.left < a.left;
  };
  const out: Refill[] = [];
  const last = new Map<string, WeeklyPoint>();
  for (const p of [...points].sort((a, b) => a.at - b.at)) {
    const prev = last.get(p.accountId);
    if (prev && (prev.size ?? 1) === (p.size ?? 1) && prev.pct - p.pct > REFILL_DROP) out.push({ at: p.at, accountId: p.accountId, credit: usedCredit(p.accountId, prev.at, p.at) });
    last.set(p.accountId, p);
  }
  // A credit spent with no visible fall (an account already near 0) still gets its tick.
  for (const [id, c] of counts)
    for (let i = 1; i < c.length; i++) {
      const a = c[i - 1];
      const b = c[i];
      if (a && b && b.left < a.left && !out.some((r) => r.accountId === id && r.credit && Math.abs(r.at - b.at) <= SLOT)) out.push({ at: b.at, accountId: id, credit: true });
    }
  return out.sort((a, b) => a.at - b.at);
}

/** Everything the rate chart needs for one provider and range. */
export function rateView(stored: Stored, usage: Usage, kind: Account["kind"], range: Range, now: number, claudeLog: (since: number) => WeeklyPoint[]): RateView {
  return rateViews(stored, usage, kind, now, claudeLog, [range])[0] as RateView;
}

/** The views for several ranges of one provider, reading the history once. `stored`: from now - 31 days. */
export function rateViews(stored: Stored, usage: Usage, kind: Account["kind"], now: number, claudeLog: (since: number) => WeeklyPoint[], ranges: Range[] = RANGE_KEYS): RateView[] {
  const since = now - RANGES["30d"].span - DAY;
  const { points, refills } = readings(stored, usage, kind, since, claudeLog);
  const avg = averages(points, now);
  return ranges.map((range) => ({ kind, range, window: RANGES[range].window, points: rateSeries(points, now, range),
    averages: avg,
    refills: refills.filter((r) => r.at >= now - RANGES[range].span),
  }));
}

/** The board's burn chart step: the last 24 hours of rateSeries("1d") on the quarter hour, plus now (about 97 points). */
export const SERIES_STEP = 15 * MIN;

/** A burn rate over a span and the hours it covers (under the span when the readings start later). */
export type SpanRate = { rate: number; hours: number; belowResolution?: boolean };

/**
 * The usage pill's rates (web/src/pace/types.ts PaceReport): the use over the last hour, 24 hours, 3 days and 7 days,
 * the last 24 hours of the "1d" rate series (`series`) and the last 7 days of the "7d" one, hourly (`series7d`). Each rate starts at the latest first reading across the pool's
 * accounts when that is inside the span (a new account's missing history must not read as no use), so one short
 * history shortens the span instead of blanking it; null only under an hour covered. A first reading within one
 * sample of the span's start counts as the whole span. `points`: one provider's counted readings (boardFields picks them).
 */
export function boardRates(points: WeeklyPoint[], now: number) {
  const use = useCurve(points);
  const first = firstReadings(points);
  const latest = first.size ? Math.max(...first.values()) : Infinity;
  const over = (span: number): SpanRate | null => {
    const start = latest <= now - span + sampleEvery() ? now - span : latest;
    const covered = now - start;
    if (!Number.isFinite(start) || covered < HOUR) return null;
    return { rate: Math.round(((use(now) - use(start)) / (covered / HOUR)) * 100) / 100, hours: Math.round((covered / HOUR) * 10) / 10 };
  };
  const series = rateSeries(points, now, "1d")
    .filter((p) => p.t % SERIES_STEP === 0 || p.t === now)
    .map((p) => ({ at: p.t, rate: p.rate }));
  const series7d = rateSeries(points, now, "7d").map((p) => ({ at: p.t, rate: p.rate }));
  const nowRate = over(HOUR);
  // Codex rounds usage to whole %. A flat hour cannot distinguish idle from less than one step of use.
  // Include each account's reading before the boundary, which useCurve interpolates into this window.
  const boundary = new Map<string, WeeklyPoint>();
  const windowPoints: WeeklyPoint[] = [];
  for (const p of points) {
    if (p.at > now) continue;
    if (p.at <= now - HOUR) {
      const prev = boundary.get(p.accountId);
      if (!prev || p.at > prev.at) boundary.set(p.accountId, p);
    } else windowPoints.push(p);
  }
  const counted = [...boundary.values(), ...windowPoints];
  if (nowRate?.rate === 0 && counted.length > 0 && counted.every((p) => p.kind === "codex" && Number.isInteger(p.pct))) {
    nowRate.belowResolution = true;
  }
  return { rates: { now: nowRate, d1: over(DAY), d3: over(3 * DAY), d7: over(7 * DAY) }, series, series7d };
}

/** Each account's first reading (extra spend aside: it is saved only while an account spends). The sampler logs it once. */
export function firstReadings(points: WeeklyPoint[]) {
  const firsts = new Map<string, number>();
  for (const p of points) if (!isExtraId(p.accountId)) firsts.set(p.accountId, Math.min(firsts.get(p.accountId) ?? Infinity, p.at));
  return firsts;
}

/**
 * The pool's measured use over the last 24 hours and since tonight (shared/day.ts tonightStart), as % of one pool week (the full-account %
 * used, over the pool's size in full accounts). The Floor header's truth (docs/specs/run-cost.md): it counts every use
 * of the accounts, the owner's too. Null until every pool account's readings reach back that far, or with no pool.
 * Extra spend is not pool use, so `points` are the pool accounts' readings only.
 */
export function poolUsed(points: WeeklyPoint[], poolSize: number, now: number) {
  const use = useCurve(points);
  const firsts = new Map<string, number>();
  for (const p of points) firsts.set(p.accountId, Math.min(firsts.get(p.accountId) ?? Infinity, p.at));
  const first = firsts.size ? Math.max(...firsts.values()) : Infinity;
  const since = (from: number) => (poolSize > 0 && first <= from + sampleEvery() ? Math.round(((use(now) - use(from)) / poolSize) * 100) / 100 : null);
  const tonight = tonightStart(now, ZONE);
  return { d1: since(now - DAY), tonight: since(tonight), tonightFrom: tonight };
}

/**
 * What the sampler adds to a provider's stored report for the board: boardRates over the readings the burn counts
 * (the pool's accounts, plus every enrolled Claude account's extra spend while there is a budget) and the pool's % used
 * (poolUsed).
 */
export function boardFields(provider: ProviderBurn, accounts: Array<Pick<AccountBurn, "id" | "kind" | "inPool" | "size">>, points: WeeklyPoint[], now: number) {
  const mine = accounts.filter((a) => a.kind === provider.kind);
  const pool = mine.filter((a) => a.inPool);
  const poolIds = new Set(pool.map((a) => a.id));
  const ids = new Set([...poolIds, ...(provider.ledger?.budget ? mine.map((a) => extraId(a.id)) : [])]);
  const own = points.filter((p) => p.kind === provider.kind);
  return {
    ...boardRates(
      own.filter((p) => ids.has(p.accountId)),
      now,
    ),
    used: poolUsed(
      own.filter((p) => poolIds.has(p.accountId)),
      pool.reduce((n, a) => n + a.size, 0),
      now,
    ),
  };
}
