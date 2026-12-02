// Codex's ideal on an invented 19 Oct 10:15 Sydney pool: 3 accounts at 5%, 0% and 20%, two restart-week credits each
// (Fri 30 Oct, Sat 7 Nov). The ideal is one steady pace (idealPace), the highest that never runs dry to the last
// expiry. It replaced a greedy plan whose first stretch rose while the pool burned above it.
import { describe, expect, it } from "vitest";
import { burnRate, creditGain, drain, idealPace, idealUntil, weeklySupply, WEEK, type PoolAccount } from "./burn";

const HOUR = 3_600_000;
const STEP = HOUR / 4;
const syd = (s: string) => Date.parse(`${s}+11:00`);
const at = syd("2026-10-19T10:15:00");
const pool: PoolAccount[] = [
  { id: "codex-1", kind: "codex", pct: 5, resetsAt: syd("2026-10-25T05:20:00"), size: 1, credits: [syd("2026-10-30T09:40:00"), syd("2026-11-07T14:05:00")] },
  { id: "codex-2", kind: "codex", pct: 0, resetsAt: syd("2026-10-26T13:10:00"), size: 1, credits: [syd("2026-10-30T08:25:00"), syd("2026-11-07T14:30:00")] },
  { id: "codex-3", kind: "codex", pct: 20, resetsAt: syd("2026-10-25T05:05:00"), size: 1, credits: [syd("2026-10-30T10:15:00"), syd("2026-11-07T14:20:00")] },
];
/** The board's Codex ideal at `now` (pool-%/h, 2 decimals). */
const idealAt = (p: PoolAccount[], now: number) => idealPace(p, now, idealUntil(p, null, now), null).rate;
/** `p` with each account's % raised by `add[id]` (no reset, claim, account or size change). */
const burned = (p: PoolAccount[], add: Record<string, number>) => p.map((a) => ({ ...a, pct: a.pct + (add[a.id] ?? 0) }));

describe("Codex's ideal on 19 Oct", () => {
  const until = idealUntil(pool, null, at);
  const ideal = idealAt(pool, at);

  it("never runs dry to 7 Nov 14:30, and a step faster does", () => {
    expect(until).toBe(syd("2026-11-07T14:30:00"));
    expect(drain(pool, ideal, at, false, until).dryAt).toBeNull();
    expect(drain(pool, ideal + 0.01, at, false, until).dryAt).not.toBeNull();
  });
});

// The greedy plan's regression, replayed on the same pool four days on (23 Oct 10:15 Sydney, same resets and credits):
// 3 hours at 4.0 %/h on account 2 alone, no reset, claim, account or size change, raised its ideal now.
describe("burning above the ideal never raises it", () => {
  const start = syd("2026-10-23T10:15:00");

  it("3 hours at 4.0 %/h on one account: the ideal falls or holds (within 0.01), never rises", () => {
    const before = idealAt(pool, start);
    const after = idealAt(burned(pool, { "codex-2": 12 }), start + 3 * HOUR);
    expect(before).toBeLessThan(4);
    expect(after).toBeLessThanOrEqual(before + 0.01);
  });

  it("a day above it in 3-hour reports: never above where it began, no swing past 0.05 (the greedy plan climbed)", () => {
    // At this pool a window after the claims binds, so burning faster mostly moves claims earlier (a credit restarts
    // the week); claim timing still wobbles it by a grid step or five (2.82, 2.8, 2.77, 2.82).
    let p = pool;
    let now = start;
    const first = idealAt(p, now);
    let prev = first;
    for (let i = 0; i < 8; i++) {
      // 12 points a report (4.0 %/h), on account 2 while it has room, then account 1; none maxes, so no claim.
      const on = (p.find((a) => a.id === "codex-2")?.pct ?? 0) + 12 <= 90 ? "codex-2" : "codex-1";
      p = burned(p, { [on]: 12 });
      now += 3 * HOUR;
      const next = idealAt(p, now);
      expect(next).toBeLessThanOrEqual(first + 0.01);
      expect(Math.abs(next - prev)).toBeLessThanOrEqual(0.05);
      prev = next;
    }
  });

  it("a day under it (no use) holds it within 0.01; six idle days raise it", () => {
    const first = idealAt(pool, start);
    for (let i = 1; i <= 8; i++) expect(Math.abs(idealAt(pool, start + i * 3 * HOUR) - first)).toBeLessThanOrEqual(0.01);
    expect(idealAt(pool, start + 6 * 24 * HOUR)).toBeGreaterThan(first);
  });

  it("a day on it (the ideal's own run): each report holds within 0.01", () => {
    let p = pool;
    let now = start;
    const first = idealAt(p, now);
    for (let i = 0; i < 8; i++) {
      const rate = idealAt(p, now);
      const run = drain(p, rate, now, true, idealUntil(p, null, now));
      const later = now + 3 * HOUR;
      p = p.map((a) => ({ ...a, pct: run.tracks.get(a.id)?.find((x) => x.at === later)?.pct ?? a.pct }));
      now = later;
      expect(Math.abs(idealAt(p, now) - rate)).toBeLessThanOrEqual(0.01);
    }
    expect(Math.abs(idealAt(p, now) - first)).toBeLessThanOrEqual(0.02);
  });

  it("the same reading again (a cached report) does not move it", () => {
    expect(idealAt(pool, start)).toBe(idealAt(pool.map((a) => ({ ...a })), start));
  });
});

describe("a meter correction is not use", () => {
  const point = (at: number, pct: number) => ({ kind: "codex" as const, accountId: "codex-1", at, pct, size: 1 });
  it("40, 39, 40 counts no use; 40, 39, 41 counts 1", () => {
    const now = at + 3 * HOUR;
    expect(burnRate([point(at, 40), point(at + HOUR, 39), point(at + 2 * HOUR, 40)], now)?.perHour).toBe(0);
    expect(burnRate([point(at, 40), point(at + HOUR, 39), point(at + 2 * HOUR, 41)], now)?.perHour).toBeCloseTo(1 / 3, 6);
  });
  it("a real reset still counts the use after it once", () => {
    const now = at + 3 * HOUR;
    expect(burnRate([point(at, 90), point(at + HOUR, 2), point(at + 2 * HOUR, 5)], now)?.perHour).toBeCloseTo(5 / 3, 6);
  });
});

// An invented audit pool (19 Oct 17:00 Sydney): Codex 1 at 7%, Codex 2 at 0%, Codex 3 at 27%, one credit each by Fri
// 30 Oct 07:00 and one by Sat 7 Nov 12:00, burning 1.0 pool-%/h.
describe("19 Oct 17:00: the ideal is what the credits need, and their worth at each pace", () => {
  const now = syd("2026-10-19T17:00:00");
  const c30 = syd("2026-10-30T07:00:00");
  const c7 = syd("2026-11-07T12:00:00");
  const audit: PoolAccount[] = [
    { id: "codex-1", kind: "codex", pct: 7, resetsAt: syd("2026-10-25T07:10:00"), size: 1, credits: [c30, c7] },
    { id: "codex-2", kind: "codex", pct: 0, resetsAt: syd("2026-10-26T16:20:00"), size: 1, credits: [c30, c7] },
    { id: "codex-3", kind: "codex", pct: 27, resetsAt: syd("2026-10-25T07:00:00"), size: 1, credits: [c30, c7] },
  ];
  const end = idealUntil(audit, null, now);
  const best = idealPace(audit, now, end, null).rate;
  const run = drain(audit, best, now, false, end);

  it("the headline is one steady pace to the last expiry, above weekly supply, never dry", () => {
    expect(end).toBe(c7);
    expect(best).toBeGreaterThan(weeklySupply(audit));
    expect(best).toBeLessThan(4.9);
    expect(run.dryAt).toBeNull();
  });

  it("weekly supply is 3 x 95 / 168 = 1.70 pool-%/h", () => {
    expect(weeklySupply(audit)).toBeCloseTo((3 * 95) / 168, 6);
  });

  it("credits are worth what they add to the burn: 0 at today's 1.0 (it claims one, the room goes unused), 0 at the 1.7 supply", () => {
    expect(drain(audit, 1, now, false, end).claims.map((c) => c.id)).toEqual(["codex-3"]);
    expect(creditGain(audit, 1, now, end)).toBe(0);
    expect(creditGain(audit, 1.7, now, end)).toBe(0);
  });

  it("all six refunds (570) burned at a flat 5.6, half at 3.0 (285)", () => {
    expect(creditGain(audit, 5.6, now, end)).toBeCloseTo(570, 0);
    expect(creditGain(audit, 3, now, end)).toBeCloseTo(285, 0);
  });

  it("their worth at the ideal is what they add to the burn at that same pace", () => {
    expect(creditGain(audit, best, now, end)).toBeGreaterThan(0);
    expect(creditGain(audit, best, now, end)).toBeLessThanOrEqual(570 + 1e-6);
  });
});

describe("the last-chance claim: only when the refund takes longer to burn than the delay it causes", () => {
  const now = syd("2026-10-19T12:00:00");
  // One account at 50%, 5 days to its reset, a credit expiring within the first step: claiming restarts the week,
  // delaying its next free refill by about 2 days (48h). The refund (the 50% used) takes 50 / rate hours to burn.
  const one: PoolAccount[] = [{ id: "a", kind: "codex", pct: 50, resetsAt: now + 5 * 24 * HOUR, size: 1, credits: [now + STEP] }];
  const run = (rate: number) => drain(one, rate, now, false, now + 2 * WEEK);

  it("claims at 0.5 %/h: the 50% refund lasts 100h, longer than the 48h delay", () => {
    const r = run(0.5);
    expect(r.claims.map((c) => c.why)).toEqual(["expiring"]);
    expect(r.lapsed).toEqual([]);
  });

  it("holds at 1.25 %/h (the old rule claimed here): 40h to burn the refund is less than the 48h delay", () => {
    const r = run(1.25);
    expect(r.claims).toEqual([]);
    expect(r.lapsed).toEqual([{ id: "a", expires: now + STEP }]);
  });
});

describe("lapsed", () => {
  it("counts a credit expiring exactly at the horizon (an idle account never claims it)", () => {
    const now = syd("2026-10-19T12:00:00");
    const end = now + WEEK;
    const idle: PoolAccount[] = [{ id: "a", kind: "codex", pct: 0, resetsAt: now + 3 * 24 * HOUR, size: 1, credits: [end] }];
    expect(drain(idle, 0, now, false, end).lapsed).toEqual([{ id: "a", expires: end }]);
  });
});

describe("Codex's ideal, simple pools", () => {
  const now = syd("2026-10-19T12:00:00");
  it("one account, no credits: the fresh week after the reset binds (95 over the 144h left)", () => {
    const one: PoolAccount[] = [{ id: "a", kind: "codex", pct: 50, resetsAt: now + 24 * HOUR, size: 1, credits: [] }];
    expect(idealUntil(one, null, now)).toBe(now + WEEK);
    expect(idealAt(one, now)).toBeCloseTo(95 / 144, 1);
  });

  it("an empty pool keeps 0", () => {
    expect(idealPace([], now, now + WEEK, null).rate).toBe(0);
  });
});
