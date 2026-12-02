// The pace estimators on built histories: steady, sparse, none, a single reading, and a reset mid-hour.
import { describe, expect, it } from "vitest";
import { basisText, MIN_SIZE_RISE, MIN_SIZE_WINDOWS, planSizes, sizeBasisText, workPerPct, type Reading, type SpendTotal } from "./estimate";
import type { TokenUse } from "./token-logs";

const MIN = 60_000;
const HOUR = 60 * MIN;
const DAY = 24 * HOUR;
const now = Date.UTC(2026, 9, 18, 0, 0);
const start = now - 2 * DAY;

/** A history built hour by hour: work logged at :10, readings at :50. */
function build() {
  const readings: Reading[] = [];
  const uses: TokenUse[] = [];
  const spend: SpendTotal[] = [];
  const pct = new Map<string, number>();
  const read = (id: string, at: number) => readings.push({ at, accountId: id, pct: pct.get(id) ?? 0 });
  return {
    readings,
    uses,
    spend,
    /** Hour `h` from `start`: `rises` per account (own-%), `work` API-eq US$ logged, every account read at :50. */
    hour(h: number, rises: Record<string, number>, work: number, ids: string[]) {
      const t = start + h * HOUR;
      if (work) uses.push({ at: t + 10 * MIN, usd: work });
      for (const [id, r] of Object.entries(rises)) pct.set(id, (pct.get(id) ?? 0) + r);
      for (const id of ids) read(id, t + 50 * MIN);
    },
    reset(id: string) {
      pct.set(id, 0);
    },
  };
}

describe("plan size from % moved per unit of work, against Pro", () => {
  const accounts = [
    { id: "pro1", plan: "pro" },
    { id: "max1", plan: "promax" },
  ];
  const ids = accounts.map((a) => a.id);

  it("steady: Pro moves 1% per US$2 of work, Pro Max 1% per US$2.60, so Pro Max is 1.3 Pro, from 2 days", () => {
    const b = build();
    for (let h = 0; h < 48; h++) b.hour(h, h % 2 ? { max1: 1 } : { pro1: 2 }, h % 2 ? 2.6 : 4, ids);
    const sizes = planSizes(accounts, b.readings, b.uses, now, 7 * DAY);
    expect(sizes.get("promax")?.value).toBe(1.3);
    expect(sizes.get("promax")?.days).toBe(2);
    expect(sizes.get("promax")?.windows).toBe(24);
    expect(basisText(sizes.get("promax") ?? null)).toBe("estimated from 2 days");
    // Every hour reads the same, so there is no range to show.
    expect(sizeBasisText(sizes.get("promax") ?? null)).toBe("measured from 24 hours over 2 days");
    expect(sizes.has("pro")).toBe(false); // Pro is the unit, never estimated
  });

  it("sparse: two Pro Max hours is not enough, so it reads estimating", () => {
    const b = build();
    for (let h = 0; h < 10; h++) b.hour(h, { pro1: 2 }, 4, ids);
    b.hour(10, { max1: 1 }, 2.6, ids);
    b.hour(11, { max1: 1 }, 2.6, ids);
    const sizes = planSizes(accounts, b.readings, b.uses, now, 7 * DAY);
    expect(sizes.get("promax")).toBeNull();
    expect(basisText(sizes.get("promax") ?? null)).toBe("estimating");
    expect(sizeBasisText(sizes.get("promax") ?? null)).toBe("not yet measured");
  });

  it("too little: enough hours but under MIN_SIZE_RISE of total rise is not measured yet", () => {
    const b = build();
    for (let h = 0; h < 20; h++) b.hour(h, { pro1: 2 }, 4, ids);
    // MIN_SIZE_WINDOWS Pro Max hours of 1% each: enough hours, too little rise.
    expect(MIN_SIZE_WINDOWS).toBeLessThan(MIN_SIZE_RISE);
    for (let h = 0; h < MIN_SIZE_WINDOWS; h++) b.hour(20 + h, { max1: 1 }, 2.6, ids);
    expect(planSizes(accounts, b.readings, b.uses, now, 7 * DAY).get("promax")).toBeNull();
    // The same hours at 2% each clear both bars.
    const c = build();
    for (let h = 0; h < 20; h++) c.hour(h, { pro1: 2 }, 4, ids);
    for (let h = 0; h < MIN_SIZE_WINDOWS; h++) c.hour(20 + h, { max1: 2 }, 5.2, ids);
    expect(planSizes(accounts, c.readings, c.uses, now, 7 * DAY).get("promax")?.value).toBe(1.3);
  });

  it("noisy: the size is the ratio of sums and the range spans the middle half of the plan's hours", () => {
    const b = build();
    for (let h = 0; h < 20; h++) b.hour(h, { pro1: 2 }, 4, ids); // Pro: US$2 per 1%
    // Pro Max hours alternate US$2 and US$3.2 per 1% (sizes 1.0 and 1.6), 2% each: US$5.2 per 2%, so 1.3 overall.
    for (let h = 0; h < 12; h++) b.hour(20 + h, { max1: 2 }, h % 2 ? 6.4 : 4, ids);
    const e = planSizes(accounts, b.readings, b.uses, now, 7 * DAY).get("promax") ?? null;
    expect(e?.value).toBe(1.3);
    expect([e?.low, e?.high]).toEqual([1, 1.6]);
    expect(sizeBasisText(e)).toBe("measured from 12 hours over 2 days, range 1 to 1.6");
  });

  it("mixed pool: Pro Lite and Pro Max are each measured against the Pro accounts", () => {
    const mixed = [
      { id: "pro1", plan: "pro" },
      { id: "pro2", plan: "pro" },
      { id: "lite1", plan: "prolite" },
      { id: "max1", plan: "promax" },
    ];
    const all = mixed.map((a) => a.id);
    const b = build();
    // Pro: US$2 per 1% on both accounts; Pro Lite US$0.8 per 1% (0.4); Pro Max US$3 per 1% (1.5).
    const turns: Array<[string, number]> = [["pro1", 4], ["pro2", 4], ["lite1", 1.6], ["max1", 6]];
    for (let h = 0; h < 40; h++) {
      const [id, work] = turns[h % 4] ?? ["pro1", 4];
      b.hour(h, { [id]: 2 }, work, all);
    }
    const sizes = planSizes(mixed, b.readings, b.uses, now, 7 * DAY);
    expect(sizes.get("prolite")?.value).toBe(0.4);
    expect(sizes.get("promax")?.value).toBe(1.5);
    expect(sizes.has("pro")).toBe(false);
  });

  it("no data: estimating for every non-Pro plan, never a guessed size", () => {
    const sizes = planSizes(accounts, [], [], now, 7 * DAY);
    expect([...sizes]).toEqual([["promax", null]]);
  });

  it("an hour with a reset mid-hour, or two accounts rising at once, is left out", () => {
    const b = build();
    for (let h = 0; h < 30; h++) b.hour(h, h % 2 ? { max1: 1 } : { pro1: 2 }, h % 2 ? 2.6 : 4, ids);
    // Hour 30: Pro Max's week resets mid-hour while a huge run logs; hour 11: both rise. Either would skew the ratio.
    b.reset("max1");
    b.hour(30, { max1: 1 }, 500, ids);
    b.hour(31, { pro1: 1, max1: 1 }, 500, ids);
    expect(planSizes(accounts, b.readings, b.uses, now, 7 * DAY).get("promax")?.value).toBe(1.3);
  });

  it("only the last `span` counts: a stale estimate ages out to estimating", () => {
    const b = build();
    for (let h = 0; h < 10; h++) b.hour(h, h % 2 ? { max1: 1 } : { pro1: 2 }, h % 2 ? 2.6 : 4, ids);
    expect(planSizes(accounts, b.readings, b.uses, now, 6 * HOUR).get("promax")).toBeNull();
  });
});

describe("US$ per 1% of one account's week (prices runs and Claude's extra usage)", () => {
  const ids = ["a1", "a2"];

  it("no data: estimating, never a made-up rate", () => {
    expect(workPerPct([], [], [], now, 7 * DAY)).toBeNull();
    expect(basisText(workPerPct([], [], [], now, 7 * DAY))).toBe("estimating");
  });

  it("a single reading: no rise to measure, so still estimating", () => {
    const b = build();
    b.hour(0, { a1: 5 }, 10, ["a1"]);
    expect(b.readings).toHaveLength(1);
    expect(workPerPct(b.readings, b.uses, [], now, 7 * DAY)).toBeNull();
  });

  it("several readings: a1 moves 1% per US$2 and a2 1% per US$3, the median of the solo hours, from 1 day", () => {
    const b = build();
    b.hour(-1, {}, 0, ids); // a baseline reading before the first hour
    for (let h = 0; h < 5; h++) b.hour(h, h % 2 ? { a2: 1 } : { a1: 2 }, h % 2 ? 3 : 4, ids);
    const e = workPerPct(b.readings, b.uses, [], now, 7 * DAY);
    expect(e).toEqual({ value: 2, days: 1, windows: 5 });
    expect(basisText(e)).toBe("estimated from 1 day");
  });

  it("hours with extra spend are left out: an account at its limit skews the hour's work", () => {
    const b = build();
    b.hour(-1, {}, 0, ids);
    for (let h = 0; h < 4; h++) b.hour(h, { a1: 1 }, 2, ids);
    // Hours 4 to 7: a2 sits at its limit on extra usage, so the hour's work is a1's and a2's, but only a1's % moves.
    const spend: SpendTotal[] = [{ at: start + 3 * HOUR + 50 * MIN, accountId: "a2", usd: 0 }];
    for (let h = 4; h < 8; h++) {
      b.hour(h, { a1: 1 }, 20, ids);
      spend.push({ at: start + h * HOUR + 50 * MIN, accountId: "a2", usd: (h - 3) * 40 });
    }
    expect(workPerPct(b.readings, b.uses, spend, now, 7 * DAY)?.value).toBe(2);
    expect(workPerPct(b.readings, b.uses, [], now, 7 * DAY)?.value).toBe(11); // without the spend rows it would be skewed
  });
});
