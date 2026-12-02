// The month's usage-credit spend for the pace page (ask 183: calendar month with a saved history). credits.ts saves
// each Claude account's extra-usage spend once an hour (spend_history); spendMonths turns those rows into calendar
// months in the release zone. Anthropic sends spend this billing month, so a drop is a billing reset and the new value
// counts from zero (a reset inside an hour keeps the spend before it in peak_minor). What an account had already spent at its first saved reading counts once, as the baseline: a
// step in the running total, never a block, since its hours are not known.
// Ported from the old factory unchanged but for readSpend (SQLite): the rows now come from the store (store.ts).
// Money the user sees is A$: core stores US$ (sampler.ts toUsd multiplies by spend.usdPerAud) and budgetOf divides by
// the same setting, so the round trip is exact to the cent.
import { ZONE, zoneMidnight, zoneOffsetHours, type Settings } from "./settings";

const HOUR = 3_600_000;

/** peakMinor: the highest reading before a billing reset inside the hour, else null. */
export type SpendReading = { account: string; hour: number; at: number; usedMinor: number; peakMinor: number | null; limitMinor: number | null; currency: string; decimals: number; enabled: boolean };

/** One account's latest reading in the month, for the page's account list. */
export type SpendAccount = { label: string; currency: string; usedMinor: number; limitMinor: number | null; decimals: number; enabled: boolean; at: number };
/**
 * One calendar month in the release zone ("2026-10", from its first midnight to the next month's). US$ throughout.
 * baselineUsd: spend already on accounts at their first saved reading (in spentUsd). points: the running total, from
 * the month's start (or the first reading, at the baseline): flat to each block's start, up to its end. blocks:
 * stretches that added spend, touching ones merged. unconverted: currencies with no US$ rate, left out of every total.
 */
export type SpendMonth = {
  month: string; from: number; to: number;
  spentUsd: number; baselineUsd: number; historyFrom: number;
  points: Array<{ at: number; usd: number }>;
  blocks: Array<{ from: number; to: number; usd: number }>;
  accounts: SpendAccount[];
  unconverted: string[];
};

/** since: readings before it only set where the next one counts from (readSpend's earlier reading); no month for them. */
type Opts = { usdPer: (currency: string) => number | null; label: (account: string) => string; since?: number };

/** "2026-10" and its bounds for a time, in the release zone, each bound at its own instant's offset (October 2026 starts 30 Sep 14:00 UTC, before daylight saving). */
export function monthOf(at: number) {
  const d = new Date(at + zoneOffsetHours(ZONE, at) * HOUR);
  const y = d.getUTCFullYear(), m = d.getUTCMonth();
  return { month: `${y}-${String(m + 1).padStart(2, "0")}`, from: zoneMidnight(y, m), to: zoneMidnight(y, m + 1) };
}

const round2 = (n: number) => Math.round(n * 100) / 100;

/** What a reading adds after `prev`: a drop is a billing reset, so the new value counts from zero. */
const added = (prev: number, next: number) => (next >= prev ? next - prev : next);

export function spendMonths(rows: SpendReading[], o: Opts): SpendMonth[] {
  const since = o.since ?? -Infinity;
  if (!rows.some((r) => r.at >= since)) return [];
  let historyFrom = Infinity;
  for (const r of rows) historyFrom = Math.min(historyFrom, r.at);
  type Ev = { at: number; from: number; usd: number; base: boolean };
  const months = new Map<string, { m: ReturnType<typeof monthOf>; evs: Ev[]; accounts: Map<string, SpendReading>; unconverted: Set<string> }>();
  const monthFor = (at: number) => {
    const m = monthOf(at);
    let x = months.get(m.month);
    if (!x) months.set(m.month, (x = { m, evs: [], accounts: new Map(), unconverted: new Set() }));
    return x;
  };
  const byAccount = new Map<string, SpendReading[]>();
  for (const r of rows) {
    const list = byAccount.get(r.account);
    if (list) list.push(r);
    else byAccount.set(r.account, [r]);
  }
  for (const list of byAccount.values()) {
    const sorted = [...list].sort((a, b) => a.hour - b.hour);
    let prev: SpendReading | null = null;
    for (const r of sorted) {
      if (r.at < since) {
        prev = r;
        continue;
      }
      const x = monthFor(r.at);
      x.accounts.set(r.account, r);
      const rate = o.usdPer(r.currency);
      // A reset inside the hour: what climbed to the peak, then the new value from zero.
      const minor = r.peakMinor === null
        ? (prev ? added(prev.usedMinor, r.usedMinor) : r.usedMinor)
        : (prev ? added(prev.usedMinor, r.peakMinor) : r.peakMinor) + r.usedMinor;
      // A block runs from the reading before (at most an hour back), never before the month's start.
      if (rate === null) x.unconverted.add(r.currency);
      else if (minor > 0) x.evs.push({ at: r.at, from: prev ? Math.max(prev.at, r.at - HOUR, x.m.from) : r.at, usd: (minor / 10 ** r.decimals) * rate, base: prev === null });
      prev = r;
    }
  }
  return [...months.values()]
    .sort((a, b) => a.m.from - b.m.from)
    .map(({ m, evs, accounts, unconverted }) => {
      evs.sort((a, b) => a.at - b.at);
      let run = 0;
      // The line stays flat until each block starts and climbs across it; a baseline is a straight step up.
      const points: SpendMonth["points"] = m.from >= historyFrom ? [{ at: m.from, usd: 0 }] : [];
      const add = (at: number, usd: number) => {
        const last = points.at(-1);
        if (!last || last.at !== at || last.usd !== usd) points.push({ at, usd });
      };
      for (const e of evs) {
        const lastAt = points.at(-1)?.at;
        if (!e.base) add(Math.max(e.from, lastAt ?? e.from), round2(run));
        else if (lastAt !== undefined) add(e.at, round2(run));
        run += e.usd;
        add(e.at, round2(run));
      }
      // Blocks by start, so one account's long stretch still covers another's shorter one inside it.
      const blocks: SpendMonth["blocks"] = [];
      for (const e of evs.filter((x) => !x.base).sort((a, b) => a.from - b.from)) {
        const last = blocks.at(-1);
        if (last && e.from <= last.to + 5 * 60_000) {
          last.to = Math.max(last.to, e.at);
          last.usd = round2(last.usd + e.usd);
        } else blocks.push({ from: e.from, to: e.at, usd: round2(e.usd) });
      }
      return {
        ...m,
        spentUsd: round2(run),
        baselineUsd: round2(evs.filter((e) => e.base).reduce((n, e) => n + e.usd, 0)),
        historyFrom,
        points,
        blocks,
        accounts: [...accounts.values()]
          .map((r) => ({ label: o.label(r.account), currency: r.currency, usedMinor: r.usedMinor, limitMinor: r.limitMinor, decimals: r.decimals, enabled: r.enabled, at: r.at }))
          .sort((a, b) => a.label.localeCompare(b.label)),
        unconverted: [...unconverted].sort(),
      };
    });
}

/** US$ per unit of a currency: US$ is 1, A$ is the setting spend.usdPerAud; any other is null (left out, named). */
export const usdPerOf = (s: { "spend.usdPerAud": number }) => (currency: string) => (currency === "USD" ? 1 : currency === "AUD" ? s["spend.usdPerAud"] : null);

// ---------------------------------------------------------------------------------------------
// Extra usage in the Claude burn and ideal (burn fix 1). Spend counts in full-account % at the setting
// claude.usdPerPct (US$ of extra usage per 1% of a Max 20x week).

/** The weekly-point id of an account's extra-usage spend, so it never mixes with its weekly %. */
export const extraId = (account: string) => `extra:${account}`;
export const isExtraId = (id: string) => id.startsWith("extra:");

/**
 * Each account's extra-usage spend as a running total in full-account %, one Claude point per reading (burn.ts
 * WeeklyPoint, size 1). The total only climbs: a billing reset counts its new spend from zero, as spendMonths does, and
 * a reset inside the hour adds what climbed to its peak first. A currency with no US$ rate adds no points.
 */
export function spendPoints(rows: SpendReading[], usdPer: (currency: string) => number | null, usdPerPct: number) {
  const out: Array<{ at: number; kind: "claude"; accountId: string; pct: number; size: number }> = [];
  const last = new Map<string, { usedMinor: number; total: number }>();
  for (const r of [...rows].sort((a, b) => a.at - b.at)) {
    const rate = usdPer(r.currency);
    if (rate === null) continue;
    const prev = last.get(r.account);
    const minor = !prev
      ? r.usedMinor
      : r.peakMinor === null
        ? added(prev.usedMinor, r.usedMinor)
        : added(prev.usedMinor, r.peakMinor) + r.usedMinor;
    const total = (prev?.total ?? 0) + ((minor / 10 ** r.decimals) * rate) / usdPerPct;
    last.set(r.account, { usedMinor: r.usedMinor, total });
    out.push({ at: r.at, kind: "claude", accountId: extraId(r.account), pct: total, size: 1 });
  }
  return out;
}

/**
 * Claude's extra-usage budget this month (the calendar month in the release zone, as on the pace page), in A$.
 * `spentAud`: the month's spend, the baseline included. `leftAud`: spend.budgetAud less that, never below 0. `by`: the
 * month's end, when it refills. Burn.ts adds the A$/h at the ideal pace for the report.
 */
export type Budget = { budgetAud: number; spentAud: number; leftAud: number; by: number };

export function budgetOf(rows: SpendReading[], now: number, s: Settings): Budget {
  const m = monthOf(now);
  const spentUsd = spendMonths(rows, { since: m.from, usdPer: usdPerOf(s), label: (id) => id }).find((x) => x.month === m.month)?.spentUsd ?? 0;
  const spentAud = round2(spentUsd / s["spend.usdPerAud"]);
  return { budgetAud: s["spend.budgetAud"], spentAud, leftAud: round2(Math.max(0, s["spend.budgetAud"] - spentAud)), by: m.to };
}

/** A$ per pool-% of Claude extra usage: claude.usdPerPct over spend.usdPerAud, the one place A$ and pool-% meet. */
export const audPerPct = (s: Settings) => s["claude.usdPerPct"] / s["spend.usdPerAud"];

/**
 * The budget in pool-% for the drain (burn.ts): what is left, due at the month's end, and the full budget it
 * refills to then, converted at `perPct` A$ per % (the sampler passes the estimate, estimate.ts usdPerPct).
 */
export function budgetPool(b: Budget | null, s: Settings, perPct = audPerPct(s)): BudgetPool | null {
  if (!b) return null;
  const pct = (aud: number) => aud / perPct;
  return { pct: pct(b.leftAud), refillAt: b.by, refillPct: pct(b.budgetAud) };
}
export type BudgetPool = { pct: number; refillAt: number; refillPct: number };

/**
 * A$ of extra usage spent per hour lately, summed over accounts: each account's rise from the reading before its
 * latest one, if that latest one is under an hour old, over the time between them (at least an hour). 0 when flat.
 * Readings are stored at most once an hour, so this is the last hour's spend. Burn.ts reads it for the $ badge.
 */
export function extraAudPerHour(rows: SpendReading[], now: number, s: Settings): number {
  const byAccount = new Map<string, SpendReading[]>();
  for (const r of rows) if (r.at <= now) byAccount.set(r.account, [...(byAccount.get(r.account) ?? []), r]);
  let aud = 0;
  for (const list of byAccount.values()) {
    const sorted = list.sort((a, b) => a.at - b.at);
    const last = sorted.at(-1);
    const prev = sorted.at(-2);
    if (!last || !prev || last.at < now - HOUR) continue;
    const rate = usdPerOf(s)(last.currency);
    if (rate === null) continue;
    const minor = last.peakMinor === null ? added(prev.usedMinor, last.usedMinor) : added(prev.usedMinor, last.peakMinor) + last.usedMinor;
    aud += ((minor / 10 ** last.decimals) * rate) / s["spend.usdPerAud"] / (Math.max(HOUR, last.at - prev.at) / HOUR);
  }
  return round2(aud);
}

/** The start of `now`'s month in the release zone: budgetOf needs readings from here (readSpend adds the one before). */
export const monthStart = (now: number) => monthOf(now).from;
