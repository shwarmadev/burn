import { describe, expect, it } from "vitest";
import { sampleEvery, samplePoint, type Sample } from "../factory/runner/src/pace/burn";
import { boardRates } from "../factory/runner/src/pace/burn-rate";
import { fixedRates, maxGap, type Rates } from "./fixed-windows";

const MIN = 60_000;
const HOUR = 60 * MIN;
const DAY = 24 * HOUR;
// 11 Nov 13:48 Sydney, when the live report read 13.66 for 1h, 24h, 3d and 7d.
const now = Date.parse("2026-11-11T02:48:00Z");

const sample = (accountId: string, at: number, weekPct: number | null, stale = false): Sample => ({
  at, kind: "claude", accountId, label: accountId, weekPct, weekResetsAt: null, fiveHourPct: null, stale, resetsLeft: null, plan: null,
});
/** A sample every 5 minutes over [from, to], the weekly % up `perHour` an hour (wrapping below a refill). `bad`: stale, no %. */
function run(id: string, from: number, to: number, perHour: number, bad = false) {
  const out: Sample[] = [];
  for (let t = from; t <= to; t += 5 * MIN) out.push(sample(id, t, bad ? null : (((t - from) / HOUR) * perHour) % 5, bad));
  return out;
}
/** Factory's rates over the samples (burn-rate.ts boardRates, valid samples only, as readings() counts them), then Burn's. */
function both(samples: Sample[], pool: string[]) {
  const points = samples.filter((s) => !s.stale && s.weekPct !== null).map(samplePoint);
  const factory = boardRates(points, now).rates as Rates;
  return { factory, burn: fixedRates(factory, samples, pool, now) };
}
const NONE = { now: null, d1: null, d3: null, d7: null };

describe("fixedRates", () => {
  it("full history: every window is Factory's rate, unchanged", () => {
    const s = [...run("a", now - 8 * DAY, now, 0.5), ...run("b", now - 8 * DAY, now, 0.25)];
    const { factory, burn } = both(s, ["a", "b"]);
    expect(factory.d7?.hours).toBe(168);
    expect(burn).toEqual(factory);
  });

  it("an account with no history before its return 1.3 hours ago makes 24h, 3d and 7d partial, never its 1.3 hour rate", () => {
    const s = [...run("a", now - 8 * DAY, now, 0.5), ...run("c3", now - 1.3 * HOUR, now, 10)];
    const { factory, burn } = both(s, ["a", "c3"]);
    // The bug: Factory shortens every long window to the account's return, so all read the same rate over 1.3 hours.
    expect(factory.d1?.hours).toBe(1.3);
    expect(factory.d7?.rate).toBe(factory.d1?.rate);
    // Burn: never Factory's shortened rate. The account's 1.3 hours count as observed use over the full window.
    expect(burn.d1).toMatchObject({ hours: 24, coverage: 52 });
    expect(burn.d7?.hours).toBe(168);
    expect(burn.d1?.rate).not.toBe(factory.d1?.rate);
    // Now is a true hour, and the account covers it.
    expect(burn.now).toEqual(factory.now);
    expect(burn.now?.hours).toBe(1);
  });

  it("a returning account (stale for 9 days) makes the windows over its gap partial, never interpolated", () => {
    const back = now - 1.3 * HOUR;
    const s = [
      ...run("a", now - 12 * DAY, now, 0.5),
      ...run("c3", now - 12 * DAY, now - 9 * DAY, 0.5),
      ...run("c3", now - 9 * DAY + 5 * MIN, back - 5 * MIN, 0, true),
      ...run("c3", back, now, 10),
    ];
    const { factory, burn } = both(s, ["a", "c3"]);
    // The bug: Factory spreads the use across the 9 day gap and reads full windows.
    expect(factory.d1?.hours).toBe(24);
    // Pre-gap marks cannot affect observed use after the account returns.
    const contiguous = both(s.filter((x) => x.accountId !== "c3" || x.at >= back), ["a", "c3"]).burn;
    // Burn: the gap counts as unobserved, so each window uses only its contiguous observations.
    for (const k of ["d1", "d3", "d7"] as const) {
      expect(burn[k]?.coverage).toBeLessThan(100);
      expect(burn[k]?.hours).toBe(factory[k]?.hours);
      expect(burn[k]).toEqual(contiguous[k]);
    }
    expect(burn.now).toEqual(factory.now);
  });

  it("a stale stretch inside a window makes that window partial and leaves the shorter ones complete", () => {
    const s = [
      ...run("a", now - 8 * DAY, now - 2 * DAY, 0.5),
      ...run("a", now - 2 * DAY + 5 * MIN, now - 2 * DAY + 3 * HOUR, 0, true),
      ...run("a", now - 2 * DAY + 3 * HOUR + 5 * MIN, now, 0.5),
    ];
    const { factory, burn } = both(s, ["a"]);
    expect(factory.d3?.hours).toBe(72);
    // The 3 stale hours: 69 of 72 and 165 of 168 hours observed.
    expect(burn.d3).toMatchObject({ hours: 72, coverage: 95 });
    expect(burn.d7).toMatchObject({ hours: 168, coverage: 98 });
    expect(burn.d1).toEqual(factory.d1);
    expect(burn.now).toEqual(factory.now);
  });

  it("keeps the sampling tolerance: a first reading one sample late and one missed sample still cover the window", () => {
    const late = now - DAY + sampleEvery();
    const s = run("a", late, now, 0.5).filter((x) => x.at !== late + 6 * HOUR);
    const { factory, burn } = both(s, ["a"]);
    expect(factory.d1?.hours).toBe(24);
    expect(burn.d1).toEqual(factory.d1);
  });

  it("a gap over two sample intervals, or an account that stopped reporting, makes the window partial; Now is partial too", () => {
    const gap = run("a", now - 2 * DAY, now, 0.5).filter((x) => x.at <= now - 6 * HOUR || x.at >= now - 6 * HOUR + 15 * MIN);
    expect(both(gap, ["a"]).factory.d1?.hours).toBe(24);
    // 15 minutes unobserved of 24 hours: 98.9%, floored.
    expect(both(gap, ["a"]).burn.d1).toMatchObject({ hours: 24, coverage: 98 });
    const stopped = [...run("a", now - 2 * DAY, now, 0.5), ...run("b", now - 2 * DAY, now - 30 * MIN, 0.5)];
    const b = both(stopped, ["a", "b"]).burn;
    // Now is partial too: a observed all hour, b its first 30 minutes, over the full hour.
    expect(b.now).toMatchObject({ hours: 1, coverage: 75 });
    expect(b.d1).toMatchObject({ hours: 24, coverage: 98 });
  });

  it("no pool or no readings: every window unavailable", () => {
    expect(fixedRates(NONE, [], [], now)).toEqual(NONE);
    expect(both(run("a", now - 2 * DAY, now, 0.5), []).burn).toEqual(NONE);
  });
});

/** A sample every 5 minutes over [from, to], the weekly % rising `perHour` from `start` (no wrap). */
function line(id: string, from: number, to: number, perHour: number, start = 0, kind: Sample["kind"] = "claude", plan: string | null = null) {
  const out: Sample[] = [];
  for (let t = from; t <= to; t += 5 * MIN) out.push({ ...sample(id, t, start + ((t - from) / HOUR) * perHour), kind, plan });
  return out;
}

describe("fixedRates partial windows (observed lower bounds)", () => {
  it("a returning account: each long window is the observed use over its full span, with its coverage", () => {
    const back = now - 75 * MIN;
    const s = [...line("a", now - 8 * DAY, now, 0.5), ...line("c3", back, now, 2)];
    const { factory, burn } = both(s, ["a", "c3"]);
    // a: 0.5 an hour throughout; c3: 2 an hour over its 75 minutes. Divided by the window, never shortened.
    expect(burn.d1).toEqual({ rate: 0.6, hours: 24, coverage: 52 }); // (12 + 2.5) / 24; (24 + 1.25) / 48
    expect(burn.d3).toEqual({ rate: 0.53, hours: 72, coverage: 50 }); // (36 + 2.5) / 72
    expect(burn.d7).toEqual({ rate: 0.51, hours: 168, coverage: 50 }); // (84 + 2.5) / 168
    expect(burn.now).toEqual(factory.now);
    expect(burn.now?.coverage).toBeUndefined();
  });

  it("full coverage keeps Factory's exact rate, with no coverage mark (both providers)", () => {
    for (const kind of ["claude", "codex"] as const) {
      const s = [...line("a", now - 8 * DAY, now, 0.5, 0, kind), ...line("b", now - 8 * DAY, now, 0.25, 0, kind)];
      const { factory, burn } = both(s, ["a", "b"]);
      expect(burn).toEqual(factory);
      for (const k of ["now", "d1", "d3", "d7"] as const) expect(burn[k]?.coverage).toBeUndefined();
    }
  });

  it("never bridges a gap: use across a gap over maxGap is not counted", () => {
    // 6 hours with no readings, and the meter 10 points higher after them.
    const s = [...line("a", now - 2 * DAY, now - 12 * HOUR, 0.5), ...line("a", now - 6 * HOUR, now, 0.5, 40)];
    expect(6 * HOUR).toBeGreaterThan(maxGap());
    const { factory, burn } = both(s, ["a"]);
    expect(factory.d1?.rate).toBeGreaterThan(0.75); // Factory spreads the jump across the gap
    expect(burn.d1).toEqual({ rate: 0.37, hours: 24, coverage: 75 }); // (6 + 3) / 24; 18 of 24 hours
  });

  it("resets the high-water mark after an unobserved gap (both providers)", () => {
    for (const kind of ["claude", "codex"] as const) {
      const s = [
        sample("a", now - 7 * HOUR, 90),
        sample("a", now - 5 * MIN, 86),
        sample("a", now, 84),
      ].map((x) => ({ ...x, kind }));
      const withGap = both(s, ["a"]).burn;
      const afterGap = both(s.slice(1), ["a"]).burn;
      // A small post-gap meter correction must not become a refill from the old mark.
      expect(withGap.d1?.rate).toBe(0);
      expect(withGap.d1).toEqual(afterGap.d1);
      expect(withGap.d3).toEqual(afterGap.d3);
      expect(withGap.d7).toEqual(afterGap.d7);
    }
  });

  it("clips intervals at the window's start and counts a weekly reset as Factory does", () => {
    // Readings 2.5 minutes off the window's edge, a refill 10 hours ago, and a second account with no readings.
    const off = now - 2 * DAY - 2.5 * MIN;
    const s = line("a", off, now, 0.5).map((x) => (x.at >= now - 10 * HOUR ? { ...x, weekPct: 1 + ((x.at - (now - 10 * HOUR)) / HOUR) * 0.5 } : x));
    const alone = both(s, ["a"]);
    expect(alone.burn.d1).toEqual(alone.factory.d1);
    const withB = both(s, ["a", "b"]).burn.d1;
    // b has no readings: half the account-time, and a's own use over the full 24 hours.
    expect(withB?.coverage).toBe(49);
    expect(withB?.hours).toBe(24);
    expect(withB?.rate).toBeCloseTo(alone.factory.d1?.rate ?? NaN, 1);
    expect(withB?.rate).toBeLessThanOrEqual(alone.factory.d1?.rate ?? NaN);
  });

  it("weights coverage by each account's full-account size", () => {
    const s = line("a", now - 2 * DAY, now, 0.5);
    const size = (id: string) => (id === "a" ? 2 : 1);
    expect(fixedRates(both(s, ["a", "b"]).factory, s, ["a", "b"], now, size).d1?.coverage).toBe(66);
    // A missing or broken size counts as 1.
    expect(fixedRates(both(s, ["a", "b"]).factory, s, ["a", "b"], now, () => Number.NaN).d1?.coverage).toBe(50);
  });

  it("a partially observed idle stretch is a lower bound of 0, not unavailable", () => {
    const s = line("a", now - 2 * HOUR, now, 0, 30);
    const { burn } = both(s, ["a"]);
    expect(burn.d1).toEqual({ rate: 0, hours: 24, coverage: 8 });
    expect(burn.d7).toEqual({ rate: 0, hours: 168, coverage: 1 });
  });

  it("no coverage stays unavailable: no readings, only stale, NaN or future readings, or no pool", () => {
    const factory = both(line("x", now - 2 * DAY, now, 0.5), ["x"]).factory;
    expect(fixedRates(factory, [], ["a"], now)).toEqual(NONE);
    expect(fixedRates(factory, run("a", now - 2 * DAY, now, 0, true), ["a"], now)).toEqual(NONE);
    const nan = line("a", now - 2 * DAY, now, 0.5).map((x) => ({ ...x, weekPct: Number.NaN }));
    expect(fixedRates(factory, nan, ["a"], now)).toEqual(NONE);
    expect(fixedRates(factory, line("a", now + MIN, now + DAY, 0.5), ["a"], now)).toEqual(NONE);
    expect(fixedRates(factory, line("x", now - 2 * DAY, now, 0.5), [], now)).toEqual(NONE);
    // Readings of an account outside the pool never count.
    expect(fixedRates(factory, line("x", now - 2 * DAY, now, 0.5), ["a"], now)).toEqual(NONE);
  });

  it("an incomplete window never reads 100% coverage", () => {
    // 15 minutes unobserved: 99.85% of 7 days floors to 99.
    const s = line("a", now - 8 * DAY, now, 0.5).filter((x) => x.at !== now - 6 * HOUR && x.at !== now - 6 * HOUR + 5 * MIN);
    expect(both(s, ["a"]).burn.d7).toMatchObject({ hours: 168, coverage: 99 });
    expect(both(s, ["a"]).burn.d1).toMatchObject({ hours: 24, coverage: 98 });
  });
});

describe("fixedRates partial Now (observed lower bound over the full hour)", () => {
  it("a stale idle account beside an active one: Now is the active account's observed use, with its coverage", () => {
    const s = [...line("a", now - 3 * HOUR, now, 2, 10), ...run("b", now - 3 * HOUR, now, 0, true)];
    const { factory, burn } = both(s, ["a", "b"]);
    expect(factory.now?.rate).toBeGreaterThan(0);
    expect(burn.now).toEqual({ rate: 2, hours: 1, coverage: 50 });
  });

  it("nothing observed in the hour on any account stays unavailable", () => {
    const s = [...line("a", now - 2 * DAY, now - 2 * HOUR, 0.5), ...run("b", now - 2 * DAY, now, 0, true)];
    const { burn } = both(s, ["a", "b"]);
    expect(burn.now).toBeNull();
    expect(burn.d1).toMatchObject({ hours: 24 });
  });

  it("a measured idle hour on part of the pool is a lower bound of 0, not unavailable", () => {
    const { burn } = both(line("a", now - 2 * HOUR, now, 0, 30), ["a", "b"]);
    expect(burn.now).toEqual({ rate: 0, hours: 1, coverage: 50 });
  });

  it("complete Now is unchanged, with no coverage mark", () => {
    const s = [...line("a", now - 2 * DAY, now, 0.5), ...line("b", now - 2 * DAY, now, 0.25)];
    const { factory, burn } = both(s, ["a", "b"]);
    expect(burn.now).toEqual(factory.now);
    expect(burn.now?.coverage).toBeUndefined();
  });

  it("resets the high-water mark after a gap: a small post-gap correction is not a refill (both providers)", () => {
    for (const kind of ["claude", "codex"] as const) {
      const s = [{ ...sample("a", now - 3 * HOUR, 90), kind }, ...line("a", now - 50 * MIN, now, 0, 89, kind)];
      // 50 of the pool's 120 account-minutes observed, with no use in them.
      expect(both(s, ["a", "b"]).burn.now).toEqual({ rate: 0, hours: 1, coverage: 41 });
    }
  });

  it("use across a gap is never bridged into Now", () => {
    // a rises 0.5 an hour, then jumps 40 points across a 20 minute gap: only the observed 40 minutes count.
    const s = [...line("a", now - 3 * HOUR, now - 40 * MIN, 0.5), ...line("a", now - 20 * MIN, now, 0.5, 40)];
    const r = both(s, ["a"]).burn.now;
    expect(r).toMatchObject({ hours: 1, coverage: 66 });
    expect(r?.rate).toBeLessThan(1);
  });
});
