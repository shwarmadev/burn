// Codex's ideal is idealPace: one constant pace that never runs dry to the last credit's expiry. It is a target, so
// burning over it must never lift it. The plan of stretches it replaced did just that: its first stretch was raised to
// whatever drained the active account to its next credit claim, so as that account filled under a fast burn the shown
// ideal climbed several %/h, then fell back at the claim. Also the credit rules drain follows.
import { describe, expect, it } from "vitest";
import { creditGain, drain, idealPace, idealUntil, weeklySupply, WEEK, type PoolAccount } from "./burn";

const HOUR = 3_600_000;
const STEP = HOUR / 4;
const syd = (s: string) => Date.parse(`${s}+11:00`);
const utc = (s: string) => Date.parse(`${s}Z`);

// An invented pool on Fri 23 Oct 15:30 Sydney (04:30Z): Codex 1 idle at 93% to its reset, Codex 2 the active account,
// Codex 3 nearly maxed at 98% with one credit left.
const now = utc("2026-10-23T04:30:00");
const poolWith = (active: number): PoolAccount[] => [
  { id: "codex-1", kind: "codex", pct: 93, resetsAt: utc("2026-10-23T20:10:00"), size: 1, credits: [utc("2026-10-29T21:15:00"), utc("2026-11-06T22:40:00")] },
  { id: "codex-2", kind: "codex", pct: active, resetsAt: utc("2026-10-29T15:50:00"), size: 1, credits: [utc("2026-10-29T19:30:00"), utc("2026-11-06T22:55:00")] },
  { id: "codex-3", kind: "codex", pct: 98, resetsAt: utc("2026-10-27T08:15:00"), size: 1, credits: [utc("2026-11-06T22:45:00")] },
];
const idealFor = (pool: PoolAccount[], at = now) => idealPace(pool, at, idealUntil(pool, null, at), null).rate;

describe("the Codex ideal holds as the active account fills (23 Oct)", () => {
  const steps = [4, 25, 46, 67, 88];
  const ideals = steps.map((pct) => idealFor(poolWith(pct)));

  it("is 2.25 or 2.26 %/h at every reading (one grid step of wobble), never climbing with the burn", () => {
    for (const r of ideals) {
      expect(r).toBeGreaterThanOrEqual(2.25);
      expect(r).toBeLessThanOrEqual(2.26);
    }
  });

  it("never rises by more than a grid step from one reading to the next: running over it does not lift it", () => {
    for (let i = 1; i < ideals.length; i++) expect(ideals[i]).toBeLessThanOrEqual((ideals[i - 1] ?? 0) + 0.01);
  });

  it("holds once the account maxes and claims its credit: the refill was already counted", () => {
    const claimed = poolWith(0).map((a) => (a.id === "codex-2" ? { ...a, resetsAt: now + WEEK, credits: a.credits.slice(1) } : a));
    expect(idealFor(claimed)).toBeCloseTo(idealFor(poolWith(88)), 1);
  });

  it("sits above the weekly supply alone (the credits add refills)", () => {
    expect(idealFor(poolWith(46))).toBeGreaterThan(weeklySupply(poolWith(46)));
  });
});

/** Burned to `until` (what was asked less the shortfall) and hours dry at a constant pace. */
const outcome = (pool: PoolAccount[], r: number, from: number, end: number) => {
  const run = drain(pool, r, from, false, end, { pct: Infinity, refillAt: end, refillPct: Infinity });
  let asked = 0;
  for (let t = from; t < end; t += STEP) asked += r / 4;
  const dry = (drain(pool, r, from, false, end, null, true).chart?.dry ?? []).reduce((n, s) => n + (s.to - s.from) / HOUR, 0);
  return { burned: asked - run.budgetUsed, dry, run };
};

// An invented 19 Oct 10:15 Sydney pool: 3 accounts at 5%, 0% and 20%, two restart-week credits each (Fri 30 Oct, Sat 7 Nov).
describe("Codex's ideal on 19 Oct: never dry, every credit claimed", () => {
  const at = syd("2026-10-19T10:15:00");
  const pool: PoolAccount[] = [
    { id: "codex-1", kind: "codex", pct: 5, resetsAt: syd("2026-10-25T05:20:00"), size: 1, credits: [syd("2026-10-30T09:40:00"), syd("2026-11-07T14:05:00")] },
    { id: "codex-2", kind: "codex", pct: 0, resetsAt: syd("2026-10-26T13:10:00"), size: 1, credits: [syd("2026-10-30T08:25:00"), syd("2026-11-07T14:30:00")] },
    { id: "codex-3", kind: "codex", pct: 20, resetsAt: syd("2026-10-25T05:05:00"), size: 1, credits: [syd("2026-10-30T10:15:00"), syd("2026-11-07T14:20:00")] },
  ];
  const until = idealUntil(pool, null, at);
  const constant = idealPace(pool, at, until, null).rate;
  const flat = outcome(pool, constant, at, until);
  const old = outcome(pool, 5.4, at, until);

  it("2.42 %/h, never dry to 7 Nov 14:30; a max-burn 5.4 burns more but is dry over 150 hours", () => {
    expect(constant).toBe(2.42);
    expect(flat.dry).toBe(0);
    expect(Math.round(flat.burned)).toBe(1114);
    expect(old.dry).toBeGreaterThan(150);
    expect(Math.round(old.burned)).toBe(1400);
  });

  it("claims all six credits before they expire, none lapse", () => {
    expect(flat.run.claims).toHaveLength(6);
    for (const c of flat.run.claims) expect(c.at).toBeLessThan(c.expires);
    expect(flat.run.lapsed).toEqual([]);
  });
});

// An invented audit pool (19 Oct 17:00 Sydney): Codex 1 at 7%, Codex 2 at 0%, Codex 3 at 27%, one credit each by Fri
// 30 Oct 07:00 and one by Sat 7 Nov 12:00, burning 1.0 pool-%/h.
describe("19 Oct 17:00: what the credits are worth at each pace", () => {
  const at = syd("2026-10-19T17:00:00");
  const c30 = syd("2026-10-30T07:00:00");
  const c7 = syd("2026-11-07T12:00:00");
  const audit: PoolAccount[] = [
    { id: "codex-1", kind: "codex", pct: 7, resetsAt: syd("2026-10-25T07:10:00"), size: 1, credits: [c30, c7] },
    { id: "codex-2", kind: "codex", pct: 0, resetsAt: syd("2026-10-26T16:20:00"), size: 1, credits: [c30, c7] },
    { id: "codex-3", kind: "codex", pct: 27, resetsAt: syd("2026-10-25T07:00:00"), size: 1, credits: [c30, c7] },
  ];
  const end = idealUntil(audit, null, at);

  it("judged to 7 Nov; weekly supply is 3 x 95 / 168 = 1.70 pool-%/h", () => {
    expect(end).toBe(c7);
    expect(weeklySupply(audit)).toBeCloseTo((3 * 95) / 168, 6);
  });

  it("credits are worth what they add to the burn: 0 at today's 1.0 (it claims one, the room goes unused), 0 at the 1.7 supply", () => {
    expect(drain(audit, 1, at, false, end).claims.map((c) => c.id)).toEqual(["codex-3"]);
    expect(creditGain(audit, 1, at, end)).toBe(0);
    expect(creditGain(audit, 1.7, at, end)).toBe(0);
  });

  it("all six refunds (570) burned at a flat 5.6, half at 3.0 (285)", () => {
    expect(creditGain(audit, 5.6, at, end)).toBeCloseTo(570, 0);
    expect(creditGain(audit, 3, at, end)).toBeCloseTo(285, 0);
  });
});

describe("the last-chance claim: only when the refund takes longer to burn than the delay it causes", () => {
  const at = syd("2026-10-19T12:00:00");
  // One account at 50%, 5 days to its reset, a credit expiring within the first step: claiming restarts the week,
  // delaying its next free refill by about 2 days (48h). The refund (the 50% used) takes 50 / rate hours to burn.
  const one: PoolAccount[] = [{ id: "a", kind: "codex", pct: 50, resetsAt: at + 5 * 24 * HOUR, size: 1, credits: [at + STEP] }];
  const run = (rate: number) => drain(one, rate, at, false, at + 2 * WEEK);

  it("claims at 0.5 %/h: the 50% refund lasts 100h, longer than the 48h delay", () => {
    const r = run(0.5);
    expect(r.claims.map((c) => c.why)).toEqual(["expiring"]);
    expect(r.lapsed).toEqual([]);
  });

  it("holds at 1.25 %/h (the old rule claimed here): 40h to burn the refund is less than the 48h delay", () => {
    const r = run(1.25);
    expect(r.claims).toEqual([]);
    expect(r.lapsed).toEqual([{ id: "a", expires: at + STEP }]);
  });
});

describe("lapsed", () => {
  it("counts a credit expiring exactly at the horizon (an idle account never claims it)", () => {
    const at = syd("2026-10-19T12:00:00");
    const end = at + WEEK;
    const idle: PoolAccount[] = [{ id: "a", kind: "codex", pct: 0, resetsAt: at + 3 * 24 * HOUR, size: 1, credits: [end] }];
    expect(drain(idle, 0, at, false, end).lapsed).toEqual([{ id: "a", expires: end }]);
  });
});

describe("simple pools", () => {
  const at = syd("2026-10-19T12:00:00");
  it("one account, no credits: the fresh week binds, 95% over the 144h after the reset", () => {
    // 50% used, resets in 24h, judged to a week: the 45% left lasts the day at up to 1.875 %/h, but the fresh 95% must
    // then last 144h, so the never-dry pace is 0.65 (0.66 x 144 = 95.04, one step dry).
    const one: PoolAccount[] = [{ id: "a", kind: "codex", pct: 50, resetsAt: at + 24 * HOUR, size: 1, credits: [] }];
    const end = idealUntil(one, null, at);
    expect(end).toBe(at + WEEK);
    const rate = idealPace(one, at, end, null).rate;
    expect(rate).toBe(0.65);
    expect(outcome(one, rate, at, end).dry).toBe(0);
    expect(outcome(one, 0.66, at, end).dry).toBeGreaterThan(0);
  });

  it("an empty pool reads 0", () => {
    expect(idealPace([], at, at + WEEK, null).rate).toBe(0);
  });
});
