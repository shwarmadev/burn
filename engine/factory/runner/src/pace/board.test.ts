// What the runner adds to the stored pace report for the board's usage pill: the 1 hour, 24 hour, 3 day and 7 day
// rates, the last 24 hours of burn (burn-rate.ts boardRates) and the room forecast to the ideal's horizon (burn.ts forecastOf).
import { describe, expect, it } from "vitest";
import { atIdealRun, drain, FORECAST_MAX, forecastOf, idealPace, idealUntil, type PoolAccount } from "./burn";
import { boardRates, firstReadings, SERIES_STEP } from "./burn-rate";
import { config } from "./settings";
import { budgetOf } from "./spend";
import type { WeeklyPoint } from "./usage";

const HOUR = 3_600_000;
const DAY = 24 * HOUR;
const now = Date.parse("2026-10-15T00:00:00Z");

/** One account's weekly % read every 5 min from `from` to now, rising `perHour`. */
function rising(accountId: string, from: number, perHour: number, start = 0): WeeklyPoint[] {
  const out: WeeklyPoint[] = [];
  for (let at = from; at <= now; at += 5 * 60_000) out.push({ at, kind: "claude", accountId, pct: start + ((at - from) / HOUR) * perHour, size: 1 });
  return out;
}

describe("boardRates", () => {
  it("reads the last hour, 24 hours, 3 days and 7 days, and the last 24 hours in 15 minute steps", () => {
    const r = boardRates(rising("c1", now - 8 * DAY, 0.5), now);
    expect(r.rates).toEqual({ now: { rate: 0.5, hours: 1 }, d1: { rate: 0.5, hours: 24 }, d3: { rate: 0.5, hours: 72 }, d7: { rate: 0.5, hours: 168 } });
    expect(r.series).toHaveLength(97);
    expect(r.series[0]?.at).toBe(now - DAY);
    expect(r.series.at(-1)?.at).toBe(now);
    expect(r.series.every((p, i) => i === 0 || p.at - (r.series[i - 1]?.at ?? 0) === SERIES_STEP)).toBe(true);
    expect(r.series.at(-1)?.rate).toBeCloseTo(0.5, 2);
  });

  it("a short history shortens the span instead of blanking it: 5 days of readings give the 7 day rate over 120 hours", () => {
    const r = boardRates(rising("c1", now - 5 * DAY, 1), now);
    expect(r.rates.d7).toEqual({ rate: 1, hours: 120 });
    expect(r.rates.d3).toEqual({ rate: 1, hours: 72 });
  });

  it("is null only under an hour covered", () => {
    expect(boardRates(rising("c1", now - 30 * 60_000, 1), now).rates).toEqual({ now: null, d1: null, d3: null, d7: null });
    expect(boardRates(rising("c1", now - HOUR, 1), now).rates.d7).toEqual({ rate: 1, hours: 1 });
    expect(boardRates([], now)).toEqual({ rates: { now: null, d1: null, d3: null, d7: null }, series: expect.any(Array), series7d: expect.any(Array) });
  });

  it("a first reading within one sample of the span's start counts as the whole span", () => {
    const r = boardRates(rising("c1", now - 7 * DAY + 4 * 60_000, 1), now);
    expect(r.rates.d7?.hours).toBe(168);
  });

  it("starts at the latest first reading, so a new account's missing history is not read as no use", () => {
    const r = boardRates([...rising("c1", now - 8 * DAY, 0), ...rising("c2", now - 2 * HOUR, 1)].sort((a, b) => a.at - b.at), now);
    expect(r.rates).toEqual({ now: { rate: 1, hours: 1 }, d1: { rate: 1, hours: 2 }, d3: { rate: 1, hours: 2 }, d7: { rate: 1, hours: 2 } });
  });

  it("sums the accounts it is given", () => {
    const r = boardRates([...rising("c1", now - 8 * DAY, 0.25), ...rising("c2", now - 8 * DAY, 0.5)].sort((a, b) => a.at - b.at), now);
    expect(r.rates.now?.rate).toBeCloseTo(0.75, 2);
    expect(r.rates.d3?.rate).toBeCloseTo(0.75, 2);
    expect(r.rates.d7?.rate).toBeCloseTo(0.75, 2);
  });

  it("marks a flat whole-percent Codex hour below resolution, keeping longer rates numeric", () => {
    const points = rising("x1", now - DAY, 0, 24).map((p) => ({ ...p, kind: "codex" as const }));
    expect(boardRates(points, now).rates).toEqual({
      now: { rate: 0, hours: 1, belowResolution: true },
      d1: { rate: 0, hours: 24 }, d3: { rate: 0, hours: 24 }, d7: { rate: 0, hours: 24 },
    });
    expect(boardRates(points.slice(-6), now).rates.now).toBeNull();
    expect(boardRates(rising("c1", now - HOUR, 0, 24), now).rates.now).toEqual({ rate: 0, hours: 1 });
    expect(boardRates(points.map((p) => ({ ...p, pct: 24.5 })), now).rates.now).toEqual({ rate: 0, hours: 1 });
    expect(boardRates(points.map((p) => ({ ...p, pct: 24 + (p.at - now + DAY) / HOUR })), now).rates.now).toEqual({ rate: 1, hours: 1 });
  });

  it("firstReadings: each account's first reading, extra spend aside", () => {
    const points = [...rising("c1", now - 3 * HOUR, 1), ...rising("c2", now - 2 * HOUR, 1), { at: now - 5 * HOUR, kind: "claude" as const, accountId: "extra:c1", pct: 1, size: 1 }];
    expect(firstReadings(points)).toEqual(new Map([["c1", now - 3 * HOUR], ["c2", now - 2 * HOUR]]));
  });
});

describe("forecastOf", () => {
  const claude = (pct: number): PoolAccount => ({ id: "c1", kind: "claude", pct, resetsAt: now + 3 * DAY, size: 1, credits: [] });
  // Judged to 14 days, so the forecast runs the minimum 14 (the 19 Oct case below runs further).
  const ideal = (pool: PoolAccount[], rate: number, budget: Parameters<typeof atIdealRun>[4] = null) => atIdealRun(pool, rate, now, now + 14 * DAY, budget);

  it("draws room every 2 hours for 14 days at the burn and at the ideal, with weekly resets and dry stretches", () => {
    const pool = [claude(50)];
    const f = forecastOf(pool, 1, ideal(pool, 0.5), now, null);
    // 95% cap less 50% used.
    expect(f.atBurn[0]).toEqual({ at: now, room: 45 });
    expect(f.atBurn[1]).toEqual({ at: now + 2 * HOUR, room: 43 });
    expect(f.atIdeal[1]).toEqual({ at: now + 2 * HOUR, room: 44 });
    expect(f.atBurn).toHaveLength(14 * 12 + 1);
    expect(f.atIdeal).toHaveLength(14 * 12 + 1);
    expect(f.atBurn.at(-1)?.at).toBe(now + 14 * DAY);
    expect(f.resets).toEqual([now + 3 * DAY, now + 10 * DAY]);
    // Dry from 45 hours in to the reset, then the fresh week's 95% lasts 95 hours.
    expect(f.dry[0]).toEqual({ from: now + 45 * HOUR, to: now + 3 * DAY });
    expect(f.dry[1]?.from).toBe(now + 3 * DAY + 95 * HOUR);
    expect(f.extra).toEqual([]);
    expect(f.credits).toEqual([]);
  });

  it("marks the stretch Claude's extra-usage budget carries before the pool runs dry", () => {
    const pool = [claude(50)];
    const budget = { pct: 10, refillAt: now + 30 * DAY, refillPct: 100 };
    const f = forecastOf(pool, 1, ideal(pool, 0.5, budget), now, budget);
    expect(f.extra).toEqual([{ from: now + 45 * HOUR, to: now + 55 * HOUR }]);
    expect(f.dry[0]).toEqual({ from: now + 55 * HOUR, to: now + 3 * DAY });
  });

  it("marks the ideal's credit claims and the restarted week's reset", () => {
    const codex: PoolAccount = { id: "x1", kind: "codex", pct: 90, resetsAt: now + 5 * DAY, size: 1, credits: [now + 20 * DAY] };
    // At the ideal 0.5 the 5% left fills in 10 hours, and the credit is claimed then.
    const f = forecastOf([codex], 1, ideal([codex], 0.5), now, null);
    expect(f.credits).toEqual([now + 10 * HOUR]);
    // The burn run (at 1) claims it at 5 hours, so its week restarts then.
    expect(f.resets).toEqual([now + 5 * HOUR + 7 * DAY]);
  });
});

describe("the monthly extra-usage budget", () => {
  it("is A$30,000, all of it to spend", () => {
    const s = config().settings;
    expect(s["spend.budgetAud"]).toBe(30_000);
    expect(budgetOf([], now, s)).toMatchObject({ budgetAud: 30_000, spentAud: 0, leftAud: 30_000 });
  });
});

// An invented Codex panel on 19 Oct 10:15 Sydney: 3 Pro Max accounts counted as size 1 (still estimating) at 5%, 0%
// and 20%, two credits each (Fri 30 Oct, Sat 7 Nov). A max-burn ideal (5.4 %/h) claims all six credits early, then
// runs dry for ~200 hours before 7 Nov. idealPace (2.42, the fastest constant pace that never runs dry) is the board's
// Codex ideal (plan.test.ts).
describe("Codex on 19 Oct: idealPace, the plan's floor, is the fastest constant pace that never runs dry", () => {
  const syd = (s: string) => Date.parse(`${s}+11:00`);
  const at = syd("2026-10-19T10:15:00");
  const pool: PoolAccount[] = [
    { id: "codex-1", kind: "codex", pct: 5, resetsAt: syd("2026-10-25T05:20:00"), size: 1, credits: [syd("2026-10-30T09:40:00"), syd("2026-11-07T14:05:00")] },
    { id: "codex-2", kind: "codex", pct: 0, resetsAt: syd("2026-10-26T13:10:00"), size: 1, credits: [syd("2026-10-30T08:25:00"), syd("2026-11-07T14:30:00")] },
    { id: "codex-3", kind: "codex", pct: 20, resetsAt: syd("2026-10-25T05:05:00"), size: 1, credits: [syd("2026-10-30T10:15:00"), syd("2026-11-07T14:20:00")] },
  ];
  const until = idealUntil(pool, null, at);
  const ideal = idealPace(pool, at, until, null);
  const run = atIdealRun(pool, ideal.rate, at, ideal.until, null);
  const f = forecastOf(pool, 1, run, at, null);
  const dryHours = (p: number) => (drain(pool, p, at, false, until, null, true).chart?.dry ?? []).reduce((n, s) => n + (s.to - s.from) / HOUR, 0);

  it("idealPace (the plan's floor) is 2.42, judged to the last credit's expiry (7 Nov 14:30 Sydney)", () => {
    expect(ideal.rate).toBe(2.42);
    expect(until).toBe(syd("2026-11-07T14:30:00"));
    expect(until - at).toBeGreaterThan(14 * DAY);
  });

  it("at idealPace the pool never runs dry to 7 Nov; 0.01 faster runs dry", () => {
    expect(drain(pool, ideal.rate, at, false, until).dryAt).toBeNull();
    expect(dryHours(ideal.rate)).toBe(0);
    expect(drain(pool, ideal.rate + 0.01, at, false, until).dryAt).not.toBeNull();
    // A max-burn pace (5.4) runs dry for about 8 days of the 19.
    expect(dryHours(5.4)).toBeGreaterThan(150);
  });

  it("at idealPace all six credits are claimed once maxed, spread 20 to 28 Oct, none lapse", () => {
    expect(run.claims).toHaveLength(6);
    for (const c of run.claims) {
      expect(c.why).toBe("maxed");
      expect(c.at).toBeLessThan(c.expires);
      expect(c.at).toBeLessThan(syd("2026-10-29T00:00:00"));
    }
    expect(run.claims.filter((c) => c.at < syd("2026-10-24T00:00:00"))).toHaveLength(3);
    expect(run.lapsed).toEqual([]);
  });

  it("both lines reach 7 Nov 14:30 and the room at idealPace ends near 0 there (it binds at the horizon)", () => {
    const last = f.atIdeal.at(-1);
    expect(last?.at).toBeGreaterThan(until - 2 * HOUR);
    expect(last?.at).toBeLessThanOrEqual(until);
    expect(last?.room).toBeLessThan(10);
    expect(f.atBurn.at(-1)?.at).toBe(last?.at);
    expect(f.credits).toHaveLength(6);
  });

  it("never runs past 31 days, however late the ideal is judged", () => {
    const far = forecastOf(pool, 1, atIdealRun(pool, 1, at, at + 60 * DAY, null), at, null);
    expect(far.atIdeal.at(-1)?.at).toBeLessThanOrEqual(at + FORECAST_MAX);
    expect(far.atBurn.at(-1)?.at).toBeLessThanOrEqual(at + FORECAST_MAX);
  });
});
