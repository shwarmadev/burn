// Claude's extra-usage budget in A$ (spend.ts budgetOf) on the 18 Oct fixture, the US$ round trip through core
// (sampler.ts toUsd / fromUsd), and month bounds in Sydney time at each instant's own offset.
import { describe, expect, it } from "vitest";
import { monthEnd, now, spendRows } from "./fixtures/synthetic-2026-10-18";
import { fromUsd, toUsd } from "./sampler";
import { config } from "./settings";
import { audPerPct, budgetOf, budgetPool, extraAudPerHour, monthOf, monthStart, usdPerOf, type SpendReading } from "./spend";

const s = config().settings;
const HOUR = 3_600_000;

describe("the budget in A$", () => {
  it("A$5,000 spent from the stored US$3,300 at 0.66; A$25,000 left to 1 Nov", () => {
    const b = budgetOf(spendRows, now, s);
    expect(b.spentAud).toBe(5000);
    expect(b.leftAud).toBe(25000);
    expect(b.by).toBe(monthEnd);
    expect(b.budgetAud).toBe(30000);
    expect(b).toEqual({ budgetAud: 30000, spentAud: 5000, leftAud: 25000, by: monthEnd });
    // In pool-% for the drain: 25,000 / (23.6 / 0.66 = A$35.76 per pool-%).
    expect(audPerPct(s)).toBeCloseTo(35.76, 2);
    expect(budgetPool(b, s)?.pct).toBeCloseTo(699.15, 2);
  });

  it("left never goes below 0", () => {
    const over = [...spendRows, { ...fromUsd({ account: "claude-c", at: now - HOUR, usedUsd: 30000 }), enabled: true }];
    expect(budgetOf(over, now, s).leftAud).toBe(0);
  });

  it("the A$ round trip through core's US$ is exact to the cent: A$5,123.47 -> US$3,381.49 -> A$5,123.47", () => {
    const aud: SpendReading = { account: "a", hour: 0, at: now, usedMinor: 512347, peakMinor: null, limitMinor: 800000, currency: "AUD", decimals: 2, enabled: true };
    const stored = toUsd(aud, usdPerOf(s));
    // Unrounded these would be US$3,381.4902 and A$5,123.4697: both legs must round to the cent.
    expect(stored).toEqual({ account: "a", at: now, usedUsd: 3381.49, limitUsd: 5280 });
    if (!stored) throw new Error("no row");
    const back = budgetOf([{ ...fromUsd(stored), at: monthStart(now) + HOUR }], now, s);
    expect(back.spentAud).toBe(5123.47);
  });

  it("extra A$ per hour: 0 when flat, the last hour's rise when spending", () => {
    expect(extraAudPerHour(spendRows, now, s)).toBe(0);
    const last = spendRows.at(-1);
    if (!last) throw new Error("no rows");
    const rose = [...spendRows, { ...last, at: now - 60_000, usedMinor: last.usedMinor + 792 }];
    expect(extraAudPerHour(rose, now, s)).toBe(12);
    // A rise older than an hour is not "now".
    expect(extraAudPerHour(rose, now + 2 * HOUR, s)).toBe(0);
  });
});

describe("Sydney calendar months", () => {
  it("October 2026 starts 1 Oct 00:00 Sydney (30 Sep 14:00 UTC, still +10), not 30 Sep 23:00", () => {
    const oct = monthOf(now);
    expect(oct.month).toBe("2026-10");
    expect(oct.from).toBe(Date.UTC(2026, 8, 30, 14));
    expect(oct.to).toBe(Date.UTC(2026, 9, 31, 13));
    expect(monthStart(now)).toBe(oct.from);
  });

  it("November ends 1 Dec 00:00 Sydney (30 Nov 13:00 UTC)", () => {
    const nov = monthOf(Date.UTC(2026, 10, 15));
    expect(nov).toEqual({ month: "2026-11", from: Date.UTC(2026, 9, 31, 13), to: Date.UTC(2026, 10, 30, 13) });
  });

  it("each bound sits on its own side: a minute before 1 Oct Sydney is September, the minute after is October", () => {
    const start = Date.UTC(2026, 8, 30, 14);
    expect(monthOf(start - 60_000).month).toBe("2026-09");
    expect(monthOf(start).month).toBe("2026-10");
    // April's end crosses daylight saving's end (5 Apr 2026): 1 May 00:00 Sydney is 30 Apr 14:00 UTC.
    expect(monthOf(Date.UTC(2026, 3, 20)).to).toBe(Date.UTC(2026, 3, 30, 14));
  });
});
