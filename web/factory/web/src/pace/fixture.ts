import type { PaceAccount, PaceForecast, PaceRatePoint, PaceRow } from "./types";

// Pace rows shaped like mock USAGE-CHIP-1015 option B, with the 18 Oct 2026 ideals: Claude under at 2.4 against its
// band of 2.73 to 4.07 %/h with October's A$ budget, Codex over at 3.6 against 2.2 to 3.29 %/h. Used by the chip tests
// and the `?preview` board.

const H = 3_600_000;
const DAY = 24 * H;

const account = (id: string, label: string, pct: number, resetsAt: number, extra: Partial<PaceAccount> = {}): PaceAccount => ({
  id, label, inPool: true, leftOut: null, pct, projected: Math.min(95, pct + 10), resetsAt, track: [], paid: false, active: false, ...extra,
});

/** 24 hours of burn every 15 minutes: a slow morning, a busy night, easing off towards now. */
function series(now: number, base: number, swing: number): PaceRatePoint[] {
  return Array.from({ length: 97 }, (_, i) => {
    const x = i / 96;
    const wave = Math.sin(x * Math.PI * 1.6 - 0.6) + 0.25 * Math.sin(x * Math.PI * 9);
    return { at: now - DAY + i * 15 * 60_000, rate: Math.max(0, Math.round((base + swing * wave) * 100) / 100) };
  });
}

/** Room left over 14 days at two rates: drains at `rate` %/h, refills by `refill` at each reset, never below 0. */
function room(now: number, start: number, rate: number, resets: number[], refill: number) {
  const out: Array<{ at: number; room: number }> = [];
  let left = start;
  for (let t = now; t <= now + 14 * DAY; t += H) {
    if (resets.some((r) => r > t - H && r <= t)) left += refill;
    out.push({ at: t, room: Math.round(left * 10) / 10 });
    left = Math.max(0, left - rate);
  }
  return out;
}

function forecast(now: number, start: number, burn: number, ideal: number, refill: number, withExtra: boolean): PaceForecast {
  const resets = [1.1, 1.2, 4.0, 6.1, 8.1, 8.2, 11.0, 13.1].map((d) => now + d * DAY);
  const atBurn = room(now, start, burn, resets, refill);
  const dry: PaceForecast["dry"] = [];
  for (let i = 0; i < atBurn.length; i++) {
    const p = atBurn[i];
    if (p?.room !== 0) continue;
    const last = dry.at(-1);
    if (last && last.to === p.at - H) last.to = p.at;
    else dry.push({ from: p.at, to: p.at });
  }
  return {
    atBurn,
    atIdeal: room(now, start, ideal, resets, refill),
    extra: withExtra ? dry.map((d) => ({ from: d.from - 2 * H, to: d.from })) : [],
    dry,
    resets,
    credits: [now + 8.2 * DAY],
  };
}

export function paceFixture(now: number): PaceRow[] {
  const resetAt = (d: number) => now + d * DAY;
  return [
    {
      kind: "claude",
      computedAt: now - 2 * 60_000,
      report: {
        kind: "claude", name: "Claude", state: "under", pool: 5, burn: 2.4, measured: true, safe: 3.0, bandLow: 2.73, bandHigh: 5.21,
        onExtra: false, extraAudPerHour: 0,
        roomLeft: 142, resetsLeft: 2, resetsUnknown: 0, useBy: now + 6 * DAY, dryAt: null,
        line: "Claude: under. Burning 2.4%/h, band 2.73 to 5.21%/h (measured over the last 24 hours); room left 142% across 5 accounts; lasts to reset.",
        accounts: [
          account("c1", "Claude 1", 97, resetAt(1.1)),
          account("c2", "Claude 2", 97, resetAt(4)),
          account("c3", "Claude 3", 100, resetAt(1.2), { paid: true }),
          account("c4", "Claude 4", 17, resetAt(6.1), { active: true }),
          account("c5", "Claude 5", 97, resetAt(8.1)),
        ],
        fiveHour: { room: 310, withRoom: 4, pool: 5, rate: 12.5, emptyAt: now + 24.8 * H, nextReset: now + 3 * H, warn: false },
        rates: { now: { rate: 1.0, hours: 1 }, d1: { rate: 2.4, hours: 24 }, d3: { rate: 2.1, hours: 72 }, d7: { rate: 4.4, hours: 168 } },
        series: series(now, 2.4, 1.6),
        series7d: [],
        forecast: forecast(now, 60, 2.4, 5.21, 95, true),
        ledger: {
          ideal: 5.21, binding: now + 13 * DAY, credits: [], creditGain: null, supply: 2.83,
          // A$20,000 a month, A$5,214 spent; on extra usage at the ideal 5.21 %/h the rest is spent by 1 Nov at A$152/h.
          budget: { budgetAud: 20_000, spentAud: 5_214.37, leftAud: 14_785.63, by: now + 13 * DAY, audPerHour: 152.4 },
        },
        estimates: { sizes: [], usdPerPct: { value: 21.4, basis: "estimated from 5 days" } },
      },
      doctor: [
        { id: "c1", label: "Claude 1", kind: "claude", fresh: true, lastSeen: now - 3 * 60_000, weekPct: 97, active: false, plan: null },
        { id: "c4", label: "Claude 4", kind: "claude", fresh: false, lastSeen: now - 52 * 60_000, weekPct: 17, active: true, plan: null },
      ],
    },
    {
      kind: "codex",
      computedAt: now - 2 * 60_000,
      report: {
        kind: "codex", name: "Codex", state: "over", pool: 3, burn: 3.6, measured: true, safe: 2.69, bandLow: 2.2, bandHigh: 3.09,
        onExtra: false, extraAudPerHour: 0,
        roomLeft: 120, resetsLeft: 1, resetsUnknown: 0, useBy: now + 5 * DAY, dryAt: now + 50 * H,
        line: "Codex: over. Burning 3.6%/h, band 2.2 to 3.09%/h; room left 120% across 3 accounts.",
        accounts: [
          account("x1", "Codex 1", 55, resetAt(2.5), { active: true }),
          account("x2", "Codex 2", 80, resetAt(4.5)),
          account("x3", "Codex 3", 40, resetAt(6.5)),
        ],
        fiveHour: null,
        rates: { now: { rate: 3.2, hours: 1 }, d1: { rate: 3.6, hours: 24 }, d3: { rate: 2.6, hours: 72 }, d7: { rate: 3.0, hours: 168 } },
        series: series(now, 3.6, 1.1),
        series7d: [],
        forecast: forecast(now, 40, 3.6, 3.09, 95, false),
        ledger: null,
        estimates: { sizes: [{ plan: "Pro Max", size: 1.5, basis: "estimated from 4 days" }], usdPerPct: null },
      },
      doctor: [{ id: "x1", label: "Codex 1", kind: "codex", fresh: true, lastSeen: now - 60_000, weekPct: 55, active: true, plan: "pro" }],
    },
  ];
}
