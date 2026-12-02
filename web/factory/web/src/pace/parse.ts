// Turns `paceReports.get` into chip rows. `report` and `doctor` are JSON text written by the runner, so every field is
// checked before it renders: a provider whose report does not parse or does not match is left out, and the chip says
// "no reading yet" when neither does. `accounts` and `fiveHour` may be missing (the runner's ProviderBurn has no
// accounts or 5-hour outlook yet); they fall back to none. So may the usage pill's `rates`, `series` and `forecast`: a
// bad point or part is dropped, the rest kept. `ledger` is null when missing or malformed; a bad credit is dropped, and
// a budget not in A$ is none. Fields added with the 18 Oct ideal fix read from a report stored before it for one
// sample: `onExtra` false, `extraAudPerHour` 0, `bandHigh` the ledger's ideal (else `safe`), an old-shape rate null.
// Fields added with the 19 Oct credit worth fix (a credit's `atBurn`; the ledger's `creditGain` and `supply`) read null.
import type { DoctorRow, PaceAccount, PaceBudget, PaceEstimates, PaceForecast, PaceKind, PaceLedger, PaceOutlook, PaceRate, PaceReport, PaceRow, PaceState } from "./types";

type Stored = { computedAt: number; report: string; doctor?: string; spend?: string } | null;
export type PaceReports = { claude: Stored; codex: Stored };

type Obj = Record<string, unknown>;
const isObj = (x: unknown): x is Obj => typeof x === "object" && x !== null && !Array.isArray(x);
const num = (x: unknown): x is number => typeof x === "number" && Number.isFinite(x);
const numOrNull = (x: unknown): x is number | null => x === null || num(x);
const str = (x: unknown): x is string => typeof x === "string";
const strOrNull = (x: unknown): x is string | null => x === null || str(x);
const STATES: readonly PaceState[] = ["on pace", "under", "over", "stale", "maxed"];
const isState = (x: unknown): x is PaceState => STATES.some((s) => s === x);

const json = (text: string | undefined): unknown => {
  if (text === undefined) return undefined;
  try {
    return JSON.parse(text);
  } catch {
    return undefined;
  }
};

const track = (x: unknown) =>
  Array.isArray(x) && x.every((p) => isObj(p) && num(p.at) && num(p.pct)) ? x.map((p: Obj) => ({ at: Number(p.at), pct: Number(p.pct) })) : [];

function account(a: unknown): PaceAccount | null {
  if (!isObj(a) || !str(a.id) || !str(a.label) || typeof a.inPool !== "boolean") return null;
  const { leftOut, pct, projected, resetsAt } = a;
  if (!strOrNull(leftOut) || !numOrNull(pct) || !numOrNull(projected) || !numOrNull(resetsAt)) return null;
  return { id: a.id, label: a.label, inPool: a.inPool, leftOut, pct, projected, resetsAt, track: track(a.track), paid: a.paid === true, active: a.active === true };
}

function outlook(o: unknown): PaceOutlook | null {
  if (!isObj(o)) return null;
  const { room, withRoom, pool, rate, emptyAt, nextReset, warn } = o;
  if (!num(room) || !num(withRoom) || !num(pool) || !numOrNull(rate) || !numOrNull(emptyAt) || !numOrNull(nextReset)) return null;
  return { room, withRoom, pool, rate, emptyAt, nextReset, warn: warn === true };
}

/** The items of `x` that `pick` reads, dropping the rest; [] when `x` is not a list. */
const listOf = <T>(x: unknown, pick: (item: unknown) => T | null): T[] =>
  Array.isArray(x) ? x.map(pick).filter((v): v is T => v !== null) : [];

const ratePoint = (p: unknown) => (isObj(p) && num(p.at) && numOrNull(p.rate) ? { at: p.at, rate: p.rate } : null);
const roomPoint = (p: unknown) => (isObj(p) && num(p.at) && num(p.room) ? { at: p.at, room: p.room } : null);
const stretch = (p: unknown) => (isObj(p) && num(p.from) && num(p.to) ? { from: p.from, to: p.to } : null);
const time = (t: unknown) => (num(t) ? t : null);

const credit = (c: unknown): PaceLedger["credits"][number] | null =>
  isObj(c) && str(c.account) && str(c.label) && num(c.expires) && numOrNull(c.at) && num(c.worth) && typeof c.lapse === "boolean"
    ? {
        account: c.account,
        label: c.label,
        expires: c.expires,
        at: c.at,
        worth: c.worth,
        lapse: c.lapse,
        atBurn: num(c.atBurn) ? c.atBurn : null,
      }
    : null;

function budget(b: unknown): PaceBudget | null {
  if (!isObj(b)) return null;
  const { budgetAud, spentAud, leftAud, by, audPerHour } = b;
  if (!num(budgetAud) || !num(spentAud) || !num(leftAud) || !num(by) || !numOrNull(audPerHour)) return null;
  return { budgetAud, spentAud, leftAud, by, audPerHour };
}

const sizeRow = (r: unknown): PaceEstimates["sizes"][number] | null =>
  isObj(r) && str(r.plan) && numOrNull(r.size) && str(r.basis) ? { plan: r.plan, size: r.size, basis: r.basis } : null;

function estimates(e: unknown): PaceEstimates | null {
  if (!isObj(e)) return null;
  const d = e.usdPerPct;
  const usdPerPct = isObj(d) && numOrNull(d.value) && str(d.basis) ? { value: d.value, basis: d.basis } : null;
  return { sizes: listOf(e.sizes, sizeRow), usdPerPct };
}

function ledger(l: unknown): PaceLedger | null {
  if (!isObj(l)) return null;
  const { ideal, binding } = l;
  if (!num(ideal) || !numOrNull(binding)) return null;
  const g = l.creditGain;
  const creditGain = isObj(g) && num(g.atBurn) && num(g.atIdeal) ? { atBurn: g.atBurn, atIdeal: g.atIdeal } : null;
  return { ideal, binding, budget: budget(l.budget), credits: listOf(l.credits, credit), creditGain, supply: num(l.supply) ? l.supply : null };
}

// Burn: a partial window's `coverage` (1 to 99, engine fixed-windows.ts) is kept; anything else reads as a plain rate.
const coverage = (c: unknown) => (num(c) && c > 0 && c < 100 ? { coverage: Math.floor(c) } : {});
const spanRate = (x: unknown): PaceRate | null =>
  isObj(x) && num(x.rate) && num(x.hours) ? { rate: x.rate, hours: x.hours, ...(x.rate === 0 && x.belowResolution === true ? { belowResolution: true } : {}), ...coverage(x.coverage) } : null;

function rates(r: unknown): PaceReport["rates"] {
  if (!isObj(r)) return null;
  return { now: spanRate(r.now), d1: spanRate(r.d1), d3: spanRate(r.d3), d7: spanRate(r.d7) };
}

function forecast(f: unknown): PaceForecast | null {
  if (!isObj(f)) return null;
  const out = {
    atBurn: listOf(f.atBurn, roomPoint),
    atIdeal: listOf(f.atIdeal, roomPoint),
    extra: listOf(f.extra, stretch),
    dry: listOf(f.dry, stretch),
    resets: listOf(f.resets, time),
    credits: listOf(f.credits, time),
  };
  return out.atBurn.length || out.atIdeal.length ? out : null;
}

/** One provider's report, or null when it is not the shape the chip reads. */
export function parseReport(kind: PaceKind, x: unknown): PaceReport | null {
  if (!isObj(x) || !str(x.name) || !isState(x.state) || !str(x.line) || typeof x.measured !== "boolean") return null;
  const { pool, burn, safe, bandLow, roomLeft, resetsLeft, resetsUnknown, useBy, dryAt } = x;
  if (!num(pool) || !numOrNull(burn) || !num(safe) || !num(bandLow) || !num(roomLeft)) return null;
  if (!num(resetsLeft) || !num(resetsUnknown) || !numOrNull(useBy) || !numOrNull(dryAt)) return null;
  const accounts = Array.isArray(x.accounts) ? x.accounts.map(account).filter((a): a is PaceAccount => a !== null) : [];
  const l = ledger(x.ledger);
  return {
    kind,
    name: x.name,
    state: x.state,
    pool,
    burn,
    measured: x.measured,
    safe,
    bandLow,
    bandHigh: num(x.bandHigh) ? x.bandHigh : (l?.ideal ?? safe),
    onExtra: x.onExtra === true,
    extraAudPerHour: num(x.extraAudPerHour) ? x.extraAudPerHour : 0,
    roomLeft,
    resetsLeft,
    resetsUnknown,
    useBy,
    dryAt,
    line: x.line,
    accounts,
    fiveHour: outlook(x.fiveHour),
    rates: rates(x.rates),
    series: listOf(x.series, ratePoint),
    series7d: listOf(x.series7d, ratePoint),
    forecast: forecast(x.forecast),
    ledger: l,
    estimates: estimates(x.estimates),
    ...(num(x.nowEst) ? { nowEst: x.nowEst } : {}),
  };
}

function doctorRow(kind: PaceKind, d: unknown): DoctorRow | null {
  if (!isObj(d) || !str(d.id) || !str(d.label) || typeof d.fresh !== "boolean") return null;
  const { lastSeen, weekPct, plan } = d;
  if (!numOrNull(lastSeen) || !numOrNull(weekPct) || !strOrNull(plan)) return null;
  return { id: d.id, label: d.label, kind, fresh: d.fresh, lastSeen, weekPct, active: d.active === true, plan };
}

/** Both providers' rows, Claude first; providers with no valid report are left out. */
export function paceRows(reports: PaceReports): PaceRow[] {
  const rows: PaceRow[] = [];
  for (const kind of ["claude", "codex"] as const) {
    const stored = reports[kind];
    if (!stored || !num(stored.computedAt)) continue;
    const report = parseReport(kind, json(stored.report));
    if (!report) continue;
    const d = json(stored.doctor);
    const doctor = Array.isArray(d) ? d.map((r) => doctorRow(kind, r)).filter((r): r is DoctorRow => r !== null) : [];
    rows.push({ kind, computedAt: stored.computedAt, report, doctor });
  }
  return rows;
}
