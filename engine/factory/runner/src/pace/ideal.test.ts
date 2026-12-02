// The ideal pace proved by simulation on the 18 Oct fixture (fixtures/synthetic-2026-10-18.json, 17:04 Sydney): one constant
// pace held from now. Claude's spends October's budget by 1 Nov 00:00 Sydney once the windows are out, losing nothing at
// a weekly reset; Codex's is the fastest pace that never runs dry to its last credit's expiry, claiming each credit once full.
// Plus what the report carries (band, steady supply, credits table, forecast, A$/h) and the $ badge (onExtra).
import { describe, expect, it } from "vitest";
import { burnNow, burnReport, drain, FORECAST_SPAN, idealPace, idealUntil, type PoolAccount } from "./burn";
import { fx, fxSizes, monthEnd, now, poolOf, spendRows, usage } from "./fixtures/synthetic-2026-10-18";
import { when } from "./fmt";
import { config } from "./settings";
import { audPerPct, budgetOf, budgetPool } from "./spend";
import type { Usage, WeeklyPoint } from "./usage";

const HOUR = 3_600_000;
const round = (n: number) => Math.round(n * 100) / 100;
const s = config().settings;
const fmt = (ms: number) => when(ms, now);
const budget = budgetOf(spendRows, now, s);
const pooled = budgetPool(budget, s);
const left = pooled?.pct ?? 0;
const extraOn = (id: string) => fx.extraOn.includes(id);

/** The ideal as burnReport finds it, and a run at any pace to its `until` with the real budget. */
const claude = idealPace(poolOf("claude"), now, idealUntil(poolOf("claude"), pooled), pooled);
const codex = idealPace(poolOf("codex"), now, idealUntil(poolOf("codex"), null, now), null);
const runAt = (kind: "claude" | "codex", p: number) =>
  drain(poolOf(kind), p, now, false, kind === "claude" ? claude.until : codex.until, kind === "claude" ? pooled : null, true);

/** Each account rising `perHour` own-% an hour to its fixture % over the last day, hourly. */
const history: WeeklyPoint[] = fx.accounts.flatMap((a) =>
  Array.from({ length: 25 }, (_, i) => ({ at: now - (24 - i) * HOUR, kind: a.kind, accountId: a.id, pct: Math.max(0, a.pct - (24 - i) * 0.1), size: a.plan === "promax" ? 1.5 : 1 })),
);
const report = burnReport(usage, history, now, fmt, { budget, forecast: true, extraOn, extraAudPerHour: 0, sizes: fxSizes });
const provider = (kind: "claude" | "codex") => {
  const p = report.providers.find((x) => x.kind === kind);
  if (!p) throw new Error(`no ${kind}`);
  return p;
};

describe("Claude's ideal: one pace that spends the budget by 1 Nov", () => {
  it("5.57, judged to 1 Nov 00:00 Sydney", () => {
    expect(Math.abs(claude.rate - 5.57)).toBeLessThan(0.05);
    expect(claude.until).toBe(monthEnd);
  });

  it("at the ideal: the overflow is the budget left (699.2 pool-% = A$25,000) within 1%, nothing lost at a reset", () => {
    const run = runAt("claude", claude.rate);
    expect(Math.abs(run.budgetUsed - left) / left).toBeLessThan(0.01);
    expect(Math.abs(run.budgetUsed * audPerPct(s) - 25000) / 25000).toBeLessThan(0.01);
    expect(run.lost).toBeLessThan(1e-6);
    expect(run.lapsed).toEqual([]);
    expect(run.dryAt).toBeNull();
  });

  it("just below the ideal leaves budget unspent; just above runs past it", () => {
    expect(runAt("claude", claude.rate - 0.05).budgetUsed).toBeLessThan(left * 0.99);
    const over = drain(poolOf("claude"), claude.rate + 0.01, now, false, monthEnd, { pct: Infinity, refillAt: monthEnd, refillPct: Infinity });
    expect(over.budgetUsed).toBeGreaterThan(left);
  });

  it("ideal now is the pace on extra usage: A$/h / A$ per pool-% is the ideal", () => {
    const p = provider("claude");
    const aud = p.ledger?.budget?.audPerHour ?? 0;
    expect(aud).toBeCloseTo(199.2, 1);
    expect(Math.abs(aud / audPerPct(s) - p.bandHigh)).toBeLessThan(0.005);
    expect(p.bandHigh).toBe(p.ledger?.ideal);
  });

  it("the windows run out mid-month and the pace holds: extra usage only once every account is full", () => {
    const run = runAt("claude", claude.rate);
    const extra = run.chart?.extra ?? [];
    expect(extra.length).toBeGreaterThan(0);
    // Nothing from the budget at first: the windows go first.
    expect(extra[0]?.from ?? 0).toBeGreaterThan(now + 24 * HOUR);
    for (const x of extra) for (const r of run.chart?.room ?? []) if (r.at > x.from && r.at < x.to) expect(r.room).toBe(0);
  });
});

describe("a constant pace before and after the windows run out", () => {
  // One account with 95% of room for 100 hours and 100 pool-% of budget to then: p = (95 + 100) / 100 = 1.95.
  const one: PoolAccount[] = [{ id: "a", kind: "claude", pct: 0, resetsAt: now + 100 * HOUR, size: 1, credits: [] }];
  const b = { pct: 100, refillAt: now + 100 * HOUR, refillPct: 100 };

  it("p = 1.95; extra starts when the window is spent (95 / 1.95 = 48.7 h) and runs at p to the end", () => {
    const ideal = idealPace(one, now, b.refillAt, b);
    expect(ideal.rate).toBeCloseTo(1.95, 2);
    const run = drain(one, ideal.rate, now, false, b.refillAt, b, true);
    const start = run.chart?.extra[0]?.from ?? 0;
    expect(Math.abs((start - now) / HOUR - 95 / 1.95)).toBeLessThan(0.25);
    // The same pace after: the budget drawn is p x the hours on extra usage.
    expect(run.budgetUsed).toBeCloseTo(ideal.rate * ((b.refillAt - start) / HOUR), 0);
    expect(run.budgetUsed).toBeCloseTo(100, 0);
  });

  it("with no budget the ideal is the pace that just uses the window: 0.95", () => {
    expect(idealPace(one, now, b.refillAt, null).rate).toBeCloseTo(0.95, 2);
  });
});

describe("Codex's idealPace (the plan's floor): the fastest constant pace that never runs dry to the last credit's expiry", () => {
  /** Pool-% burned by `until` at `p`: what drains, less the shortfall in dry steps. */
  const usedAt = (p: number) => p * ((codex.until - now) / HOUR) - drain(poolOf("codex"), p, now, false, codex.until, { pct: Infinity, refillAt: codex.until, refillPct: Infinity }).budgetUsed;

  it("3.49, judged to the last expiry (7 Nov 19:21 Sydney)", () => {
    expect(codex.rate).toBe(3.49);
    expect(codex.until).toBe(Math.max(...fx.accounts.flatMap((a) => a.credits)));
  });

  it("at the ideal: never dry to 7 Nov, every credit claimed once full, none lapse; 0.01 faster runs dry", () => {
    const run = runAt("codex", codex.rate);
    expect(run.dryAt).toBeNull();
    expect(run.chart?.dry).toEqual([]);
    expect(run.claims).toHaveLength(6);
    for (const c of run.claims) {
      expect(c.why).toBe("maxed");
      expect(c.at).toBeLessThan(c.expires);
    }
    expect(run.lapsed).toEqual([]);
    expect(drain(poolOf("codex"), codex.rate + 0.01, now, false, codex.until).dryAt).not.toBeNull();
  });

  it("the old rule (7.14, most burned) burns more in total but runs dry between resets", () => {
    expect(usedAt(7.14)).toBeGreaterThan(usedAt(codex.rate));
    expect(runAt("codex", 7.14).chart?.dry.length).toBeGreaterThan(0);
  });
});

describe("the report on the fixture", () => {
  it("Codex: band 2.54 to the steady ideal (no measured cap in the fixture), every credit claimed in the credits table", () => {
    const p = provider("codex");
    const planNow = codex.rate;
    expect(p).toMatchObject({ bandLow: 2.54, bandHigh: planNow, onExtra: false, extraAudPerHour: 0 });
    expect(p.ledger).toMatchObject({ ideal: planNow, binding: codex.until, budget: null });
    const credits = p.ledger?.credits ?? [];
    expect(credits).toHaveLength(6);
    for (const c of credits) {
      expect(c.lapse).toBe(false);
      expect(c.at ?? Infinity).toBeLessThan(c.expires);
      expect(c.worth).toBe(142.5);
    }
    // What the credits add (burned with them less without), never more than their refunds.
    const gain = p.ledger?.creditGain;
    expect(gain?.atIdeal).toBeGreaterThan(0);
    expect(gain?.atIdeal).toBeLessThanOrEqual(6 * 142.5);
    expect(gain?.atBurn).toBeGreaterThanOrEqual(0);
    expect(p.ledger?.supply).toBe(round(poolOf("codex").reduce((n, a) => n + 95 * a.size, 0) / 168));
    // The forecast's credit markers are the ideal's claims, and its at-ideal line is the ideal's run.
    expect(p.forecast?.credits).toEqual(credits.map((c) => c.at).sort((a, b) => (a ?? 0) - (b ?? 0)));
    expect(p.forecast?.atIdeal.length).toBeGreaterThan(100);
    // The forecast runs past 14 days to the ideal's last expiry. The steady pace runs the pool down
    // to about empty there, never below.
    const last = p.forecast?.atIdeal.at(-1);
    expect(last?.at).toBeGreaterThan(Math.max(now + FORECAST_SPAN, codex.until - 2 * HOUR));
    expect(last?.at).toBeLessThanOrEqual(codex.until);
    expect(last?.room).toBeGreaterThanOrEqual(0);
  });

  it("Claude: band 2.74 to the ideal and the budget block in A$, A$/h at the ideal", () => {
    const p = provider("claude");
    expect(p).toMatchObject({ bandLow: 2.74, bandHigh: claude.rate, onExtra: false, extraAudPerHour: 0 });
    expect(p.ledger).toMatchObject({ ideal: claude.rate, binding: monthEnd, credits: [] });
    expect(p.ledger?.budget).toEqual({ budgetAud: 30000, spentAud: 5000, leftAud: 25000, by: monthEnd, audPerHour: Math.round(claude.rate * audPerPct(s) * 100) / 100 });
  });
});

describe("onExtra (the $ badge)", () => {
  const claudeOf = (u: Usage, spend = spendRows, on = extraOn) => burnNow({ samples: [], spend }, u, now, fmt, () => [], on).providers.find((p) => p.kind === "claude");

  it("false today: spend flat, the active account at 8%, the fallback account has extra usage on but is not active", () => {
    expect(claudeOf(usage)).toMatchObject({ onExtra: false, extraAudPerHour: 0 });
    // `paid` (the fallback marker) drives nothing.
    expect(usage.accounts.find((a) => a.id === "claude-c")?.paid).toBe(true);
  });

  it("true when spend rose in the last hour: A$12", () => {
    const rose = [...spendRows, { ...spendRows.at(-1), at: now - 5 * 60_000, usedMinor: 330000 + Math.round(12 * 0.66 * 100) } as (typeof spendRows)[number]];
    expect(claudeOf(usage, rose)).toMatchObject({ onExtra: true, extraAudPerHour: 12 });
  });

  it("true when the active account has extra usage on and is at the cap, spend still flat", () => {
    const full: Usage = {
      ...usage,
      accounts: usage.accounts.map((a) => (a.id === "claude-e" ? { ...a, week: a.week && { ...a.week, pct: 95 } } : a)),
    };
    expect(claudeOf(full, spendRows, (id) => id === "claude-e" || extraOn(id))).toMatchObject({ onExtra: true, extraAudPerHour: 0 });
    // Without extra usage on that account it stays false.
    expect(claudeOf(full)).toMatchObject({ onExtra: false });
  });

  it("Codex never shows it", () => {
    expect(provider("codex").onExtra).toBe(false);
  });
});

describe("the ideal's edge cases", () => {
  const acct = (id: string, pct: number, resetsAt: number | null): PoolAccount => ({ id, kind: "codex", pct, resetsAt, size: 1, credits: [] });

  it("zero usage: a fresh week's window spread over the week, 95 / 168 floored to the 0.01 grid", () => {
    const pool = [acct("a", 0, now + 168 * HOUR)];
    expect(idealPace(pool, now, idealUntil(pool, null), null).rate).toBe(Math.floor((95 / 168) * 100) / 100);
  });

  it("a reset mid-week: never dry binds on the 45% left in the first 24h", () => {
    // 50% used, resets in 24h, judged to 72h: 24p <= 45 binds (48p <= 95 is looser).
    const ideal = idealPace([acct("a", 50, now + 24 * HOUR)], now, now + 72 * HOUR, null);
    expect(ideal.rate).toBe(Math.floor((45 / 24) * 100) / 100);
  });

  it("a missing reset time: judged to the accounts that have one; none at all gives 0, not a hang", () => {
    const pool = [acct("a", 0, now + 100 * HOUR), acct("b", 0, null)];
    expect(idealUntil(pool, null)).toBe(now + 100 * HOUR);
    expect(idealPace(pool, now, idealUntil(pool, null), null).rate).toBeGreaterThan(0.95);
    const none = [acct("b", 0, null)];
    expect(idealPace(none, now, idealUntil(none, null), null).rate).toBe(0);
  });

  it("a short horizon: a slow rise per scan step still counts, so 5h with 45% left reads 9, not the 2 %/h plateau", () => {
    const ideal = idealPace([acct("a", 50, now + 168 * HOUR)], now, now + 5 * HOUR, null);
    expect(ideal.rate).toBeLessThanOrEqual(9);
    expect(ideal.rate).toBeGreaterThan(44 / 5);
  });

  it("an empty pool has no ideal", () => {
    expect(idealPace([], now, now + 100 * HOUR, null).rate).toBe(0);
  });
});

describe("plan sizes from the estimators (estimate.ts planSizes)", () => {
  const settled = new Map(config().plans.map((p) => [p.plan, fxSizes.get(p.plan) ?? { value: p.size ?? 1, days: 5, windows: 20 }] as const));

  it("a plan still estimating counts as one account: its readings and the Codex ideal stay (18 Oct: all Pro Max read stale)", () => {
    const r = burnReport(usage, history, now, fmt, { budget, sizes: new Map([...settled].map(([plan]) => [plan, null])) });
    const max = r.accounts.filter((a) => a.kind === "codex" && a.plan === "promax");
    expect(max.length).toBeGreaterThan(0);
    for (const a of max) expect([a.inPool, a.leftOut, a.size]).toEqual([true, null, 1]);
    expect(r.providers.find((p) => p.kind === "codex")?.sizeBasis).toBe("Pro Max size not yet measured, counted as 1 Pro (figures provisional)");
    const codex = r.providers.find((p) => p.kind === "codex");
    expect(codex?.state).not.toBe("stale");
    expect(codex?.pool).toBeGreaterThan(0);
    expect(codex?.bandHigh).toBeGreaterThan(0);
    expect(codex?.burn).not.toBeNull();
  });

  it("an estimate sizes its plan: the fixture's sizes give the same Codex ideal, a bigger Pro Max a higher one", () => {
    const r = burnReport(usage, history, now, fmt, { budget, sizes: settled });
    expect(r.providers.find((p) => p.kind === "codex")?.sizeBasis).toBe("Pro Max = 1.5 Pro, measured from 20 hours over 5 days");
    expect(r.providers.find((p) => p.kind === "codex")?.bandHigh).toBe(provider("codex").bandHigh);
    const r2 = burnReport(usage, history, now, fmt, { budget, sizes: new Map([...settled].map(([plan, e]) => [plan, plan === "promax" ? { ...e, value: 2 } : e])) });
    expect(r2.providers.find((p) => p.kind === "codex")?.bandHigh).toBeGreaterThan(provider("codex").bandHigh);
  });
});

describe("19 Oct 00:32 Sydney, a later board (Claude 64/29/100/93/12%, A$25,000 of A$30,000 left to 1 Nov)", () => {
  const at = 1792330320000;
  const acc = (id: string, pct: number, resetsAt: number): PoolAccount => ({ id, kind: "claude", pct, resetsAt, size: 1, credits: [] });
  const pool = [acc("c1", 64, 1792706400000), acc("c2", 29, 1792738800000), acc("c3", 100, 1792386000000), acc("c4", 93, 1792576800000), acc("c5", 12, 1792782000000)];
  const october = { budgetAud: 30000, spentAud: 5000, leftAud: 25000, by: 1793451600000 };
  /** The ideal and its A$/h at a US$ per 1%, as burnReport reads them (ledger.ideal, budget.audPerHour). */
  const at$ = (usdPerPct: number) => {
    const aud = usdPerPct / s["spend.usdPerAud"];
    const b = budgetPool(october, s, aud);
    const i = idealPace(pool, at, idealUntil(pool, b), b);
    return { ideal: i.rate, audPerHour: i.rate * aud, overflowAud: i.overflow * aud };
  };
  const includedOnly = idealPace(pool, at, october.by, null).rate;

  it("US$354.74 per 1% (the old spend/work estimator) bought almost no %: the ideal sat at the included-only pace", () => {
    const before = at$(354.74);
    expect(before.ideal).toBe(3.27);
    expect(Math.round(before.audPerHour)).toBe(1758);
    expect(before.ideal - includedOnly).toBeLessThan(0.2);
  });

  it("at US$15.93 per 1% (the Factory's own runs per % moved, 14 to 18 Oct) the ideal spends the whole budget, well above included-only", () => {
    const after = at$(15.93);
    expect(after.ideal).toBeGreaterThan(includedOnly + 3);
    // The overflow at the ideal costs the A$ left, to within one 0.01%/h step.
    expect(after.overflowAud).toBeLessThanOrEqual(october.leftAud);
    expect(after.overflowAud).toBeGreaterThan(october.leftAud * 0.98);
    // A$/h at the ideal is in dollars: about A$170/h, not A$1,758.
    expect(after.audPerHour).toBeGreaterThan(100);
    expect(after.audPerHour).toBeLessThan(250);
  });
});
