// The capacity ledger (bandLow and the horizon) on the 18 Oct fixture (fixtures/synthetic-2026-10-18.json, 17:04 Sydney):
// three Codex Pro Max accounts with six reset credits, five Claude accounts and October's budget due 1 Nov.
import { describe, expect, it } from "vitest";
import { monthEnd, now, poolOf } from "./fixtures/synthetic-2026-10-18";
import { capacityRows, creditDue, expiring, horizonOf, HORIZON, idealOf, type LedgerAccount, type Row } from "./ledger";

const HOUR = 3_600_000;
const DAY = 24 * HOUR;
const WEEK = 7 * DAY;
const CAP = 95;
const bandLow = (kind: "claude" | "codex", horizon: number) => idealOf(capacityRows(poolOf(kind), now, CAP, horizon), now).rate;

describe("the band's low end on the 18 Oct fixture", () => {
  it("Codex: the weekly limits alone 2.54 over the 30 day horizon", () => {
    const horizon = horizonOf(poolOf("codex"), "restart-week", now);
    // The last credit's week ends inside the 30 days, so the horizon is the 30 days.
    expect(horizon).toBe(now + HORIZON);
    expect(Math.abs(bandLow("codex", horizon) - 2.54)).toBeLessThan(0.05);
  });

  it("Claude: the weekly limits alone 2.74", () => {
    const horizon = horizonOf(poolOf("claude"), "keep-week-end", now, monthEnd);
    expect(Math.abs(bandLow("claude", horizon) - 2.74)).toBeLessThan(0.05);
  });
});

describe("ledger rows", () => {
  const one: LedgerAccount = { id: "a", pct: 50, resetsAt: now + 10 * HOUR, size: 1, credits: [] };

  it("the horizon is 30 days out, or later for a credit's or the budget's due", () => {
    expect(horizonOf([one], "restart-week", now)).toBe(now + HORIZON);
    expect(horizonOf([one], "restart-week", now, now + 40 * DAY)).toBe(now + 40 * DAY);
    expect(horizonOf([{ ...one, credits: [now + 30 * DAY] }], "restart-week", now)).toBe(now + 30 * DAY + WEEK);
  });

  it("a partial week at the horizon counts in proportion", () => {
    // Resets 100 hours before the horizon: the last week row is cap x 100 / 168.
    const horizon = now + 30 * DAY;
    const a = { ...one, resetsAt: horizon - 100 * HOUR - 3 * WEEK };
    const weeks = capacityRows([a], now, CAP, horizon).filter((r) => r.kind === "week");
    const last = weeks.at(-1);
    expect(last?.due).toBe(horizon);
    expect(last?.amount).toBeCloseTo((CAP * 100) / 168, 6);
    expect(weeks.slice(0, -1).every((r) => r.amount === CAP)).toBe(true);
  });

  it("room is cap less the %, due at the reset; an account with no known reset counts its room to a week out", () => {
    expect(capacityRows([one], now, CAP, now + HORIZON)[0]).toEqual({ account: "a", kind: "room", opens: now, due: now + 10 * HOUR, amount: 45 });
    expect(capacityRows([{ ...one, resetsAt: null }], now, CAP, now + HORIZON)).toEqual([{ account: "a", kind: "room", opens: now, due: now + WEEK, amount: 45 }]);
  });

  it("credit due: restart-week is expiry + 168h; keep-week-end is the account's first reset after the expiry", () => {
    const expires = now + 30 * HOUR;
    expect(creditDue(one, expires, "restart-week")).toBe(expires + WEEK);
    expect(creditDue(one, expires, "keep-week-end")).toBe(now + 10 * HOUR + WEEK);
    expect(creditDue({ ...one, resetsAt: null }, expires, "keep-week-end")).toBe(expires + WEEK);
  });

  it("capacity that opens later is spent inside its own window: one account at 94% resetting in 100 hours", () => {
    const rows = capacityRows([{ ...one, pct: 94, resetsAt: now + 100 * HOUR }], now, CAP, now + HORIZON);
    // 1% now by the reset, then each week's 95 inside its own 168 hours.
    expect(idealOf(rows, now).rate).toBeCloseTo(95 / 168, 3);
  });

  it("expiring burns soonest due first and loses what is left at each due", () => {
    const rows: Row[] = [
      { account: "a", kind: "room", opens: now, due: now + 10 * HOUR, amount: 20 },
      { account: "b", kind: "room", opens: now, due: now + 20 * HOUR, amount: 20 },
    ];
    expect(expiring(rows, 1, now)).toEqual({ pct: 20, lost: [10, 10] });
    expect(expiring(rows, 2, now).pct).toBeCloseTo(0, 9);
  });
});
