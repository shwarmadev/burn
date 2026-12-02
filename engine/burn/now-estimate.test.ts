import { describe, expect, it } from "vitest";
import type { Sample } from "../factory/runner/src/pace/burn";
import type { WeeklyPoint } from "../factory/runner/src/pace/usage";
import { RATIO_MIN_FIVE, fiveHourRatios, nowEstimate } from "./now-estimate";

const MIN = 60_000;
const HOUR = 60 * MIN;
const DAY = 24 * HOUR;
const now = Date.parse("2026-10-28T03:00:00Z");

const sample = (accountId: string, at: number, weekPct: number | null, fiveHourPct: number | null, stale = false): Sample => ({
  at, kind: "claude", accountId, label: accountId, weekPct, weekResetsAt: null, fiveHourPct, stale, resetsLeft: null, plan: null,
});

/** Every 5 min from `from` to now: the 5-hour meter up `five` a step (a reset after 60 shows the step's use), the weekly meter up `ratio`x that. */
function history(id: string, from: number, five: number, ratio: number) {
  const out: Sample[] = [];
  let week = 0;
  for (let t = from, k = 0; t <= now; t += 5 * MIN, k++) {
    week += five * ratio;
    out.push(sample(id, t, week, ((k * five) % 60) + five));
  }
  return out;
}

describe("fiveHourRatios", () => {
  it("reads weekly per 5-hour % from rising pairs, skipping resets, gaps and stale readings", () => {
    const s = history("a", now - 3 * DAY, 1, 0.15);
    const r = fiveHourRatios(s);
    expect(r.get("a")).toBeCloseTo(0.15, 10);
    expect(r.get("*")).toBeCloseTo(0.15, 10);
    // A 20 minute gap and a stale reading add nothing.
    const gap = [sample("b", now - 40 * MIN, 1, 1), sample("b", now - 20 * MIN, 9, 2), sample("b", now - 15 * MIN, 50, 90, true)];
    expect(fiveHourRatios([...s, ...gap]).get("*")).toBeCloseTo(0.15, 10);
  });
  it("leaves an account with too little 5-hour use to the pooled ratio", () => {
    const few = history("b", now - (RATIO_MIN_FIVE / 2) * 5 * MIN, 1, 0.5);
    const r = fiveHourRatios([...history("a", now - 3 * DAY, 1, 0.15), ...few]);
    expect(r.has("b")).toBe(false);
    expect(r.get("*")).toBeGreaterThan(0.15);
  });
});

describe("nowEstimate", () => {
  it("is the last hour's 5-hour use at the account's ratio, in %/h", () => {
    // 12 five-hour points an hour at 0.15 weekly each: 1.8 %/h.
    expect(nowEstimate(history("a", now - 7 * DAY, 1, 0.15), ["a"], now)).toBeCloseTo(1.8, 2);
  });
  it("counts a 5-hour reset as the use since it", () => {
    // b resets every 2.5 hours, so the last hour holds one.
    expect(nowEstimate(history("b", now - 7 * DAY, 2, 0.1), ["b"], now)).toBeCloseTo(2.4, 2);
  });
  it("adds the pool's accounts", () => {
    const s = [...history("a", now - 7 * DAY, 1, 0.15), ...history("b", now - 7 * DAY, 2, 0.1)];
    expect(nowEstimate(s, ["a", "b"], now)).toBeCloseTo(1.8 + 2.4, 2);
  });
  it("is left out when an account's 5-hour readings leave a gap in the hour (11 Nov: a 40 minute gap read 1.8)", () => {
    const a = history("a", now - 7 * DAY, 1, 0.15).filter((s) => s.at <= now - 55 * MIN || s.at >= now - 15 * MIN);
    expect(nowEstimate(a, ["a"], now)).toBeNull();
  });
  it("is left out when an account's last 5-hour reading is older than the gap tolerance", () => {
    const a = history("a", now - 7 * DAY, 1, 0.15);
    expect(nowEstimate(a.filter((s) => s.at <= now - 15 * MIN), ["a"], now)).toBeNull();
  });
  it("keeps the estimate through one missed 5-hour reading", () => {
    const a = history("a", now - 7 * DAY, 1, 0.15).filter((s) => s.at !== now - 30 * MIN);
    expect(nowEstimate(a, ["a"], now)).toBeCloseTo(1.8, 2);
  });
  it("is left out when an account has no recent readings or no ratio, or the pool is empty", () => {
    const a = history("a", now - 7 * DAY, 1, 0.15);
    expect(nowEstimate(a, [], now)).toBeNull();
    expect(nowEstimate(a, ["a", "ghost"], now)).toBeNull();
    // c has a ratio but no readings in the last 2 hours: its use is unknown, not 0.
    const old = history("c", now - 7 * DAY, 1, 0.15).filter((s) => s.at < now - 3 * HOUR);
    expect(nowEstimate([...a, ...old], ["a", "c"], now)).toBeNull();
    expect(nowEstimate([...a, ...old], ["a"], now)).toBeCloseTo(1.8, 2);
  });
  it("adds extra-usage spend points, as Factory's rates do, so a full hour on extra usage reads its spend", () => {
    // a is full: its meters stay put for the last 2 hours. Extra usage climbs 3 full-account % an hour, read hourly.
    const full = history("a", now - 7 * DAY, 1, 0.15).map((x) => (x.at > now - 2 * HOUR ? { ...x, fiveHourPct: 100, weekPct: 100 } : x));
    const extra: WeeklyPoint[] = [3, 2, 1, 0].map((h) => ({ at: now - h * HOUR, kind: "claude", accountId: "extra:a", pct: 9 - 3 * h, size: 1 }));
    expect(nowEstimate(full, ["a"], now)).toBe(0);
    expect(nowEstimate(full, ["a"], now, extra)).toBeCloseTo(3, 2);
    // Spend starting inside the hour does not shorten it: extra spend is saved only while an account spends.
    expect(nowEstimate(full, ["a"], now, extra.slice(3).map((p) => ({ ...p, at: now - 30 * MIN })))).toBe(0);
    // Extra points never stand in for a pool account's readings.
    expect(nowEstimate(full, ["a", "ghost"], now, extra)).toBeNull();
  });
  it("reads 0 through an idle hour", () => {
    const s = history("a", now - 7 * DAY, 1, 0.15).map((x) => (x.at > now - 2 * HOUR ? { ...x, fiveHourPct: 30, weekPct: 99 } : x));
    expect(nowEstimate(s, ["a"], now)).toBe(0);
  });
});
