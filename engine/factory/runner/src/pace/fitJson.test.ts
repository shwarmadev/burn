// Pace report parts fit core's 64000 character limit by thinning their longest arrays.
import { describe, expect, it } from "vitest";
import { fitJson, PACE_JSON_MAX } from "./fitJson";

describe("fitJson", () => {
  it("returns a report that fits as plain JSON", () => {
    const report = { burn: 1.5, series: [1, 2, 3] };
    expect(fitJson(report)).toBe(JSON.stringify(report));
  });

  it("thins the longest arrays of an oversized report until it fits, keeping fields and each track's ends", () => {
    const point = (i: number) => ({ at: 1_800_000_000_000 + i * 60_000, pct: i / 10, label: `point ${i}` });
    const report = {
      kind: "claude",
      burn: 5,
      series: Array.from({ length: 1500 }, (_, i) => point(i)),
      forecast: { atBurn: Array.from({ length: 400 }, (_, i) => point(i)) },
      accounts: [{ id: "c1", weekly: 34 }],
    };
    expect(JSON.stringify(report).length).toBeGreaterThan(PACE_JSON_MAX);
    const text = fitJson(report);
    expect(text.length).toBeLessThanOrEqual(PACE_JSON_MAX);
    const out = JSON.parse(text) as typeof report;
    expect(out).toMatchObject({ kind: "claude", burn: 5, accounts: [{ id: "c1", weekly: 34 }] });
    expect(out.series.length).toBeLessThan(1500);
    expect(out.series[0]).toEqual(point(0));
    expect(out.series.at(-1)).toEqual(point(1499));
    expect(out.forecast.atBurn.at(-1)).toEqual(point(399));
    expect(report.series).toHaveLength(1500); // the caller's report is not touched
  });

  it("never drops an account: 8 accounts with 220-point tracks all survive and tracks are thinned", () => {
    const track = Array.from({ length: 220 }, (_, i) => ({ at: 1_800_000_000_000 + i * 60_000, pct: i / 10, label: `point ${i}` }));
    const report = { accounts: Array.from({ length: 8 }, (_, i) => ({ id: `acct${i}`, weekly: i, track })) };
    expect(JSON.stringify(report).length).toBeGreaterThan(PACE_JSON_MAX);
    const text = fitJson(report);
    expect(text.length).toBeLessThanOrEqual(PACE_JSON_MAX);
    const out = JSON.parse(text) as typeof report;
    expect(out.accounts.map((a) => a.id)).toEqual(report.accounts.map((a) => a.id));
    expect(out.accounts.some((a) => a.track.length < 220)).toBe(true);
    expect(out.accounts.every((a) => a.track.length >= 3 && a.track[0]?.at === track[0]?.at && a.track.at(-1)?.at === track[219]?.at)).toBe(true);
  });

  it("never thins the doctor rows, even when they are the longest array", () => {
    const rows = Array.from({ length: 40 }, (_, i) => ({ id: `acct${i}`, fresh: true, lastSeen: 1_800_000_000_000, cardId: `card${i}` }));
    const series = Array.from({ length: 3000 }, (_, i) => i);
    const text = fitJson({ rows, series });
    expect(text.length).toBeLessThanOrEqual(PACE_JSON_MAX);
    expect((JSON.parse(text) as { rows: unknown[] }).rows).toEqual(rows);
  });

  it("returns the text as is when nothing is left to thin", () => {
    const big = { note: "x".repeat(70_000) };
    expect(fitJson(big)).toBe(JSON.stringify(big));
  });
});
