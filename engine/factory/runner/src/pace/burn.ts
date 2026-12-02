// Usage burn: can each provider's pool of subscriptions keep up with the rate we use it?
// Control drains one account at a time, so one account's own rate says little; the pool is judged whole.
// - Burn: the rises in weekly % summed across the pool's accounts, per hour, over the last 24h. Points come from
//   usage_samples (one per account every 5 minutes, kept 35 days); for Claude, Control's decision log
//   fills in the time before the first sample.
// - Ideal: one constant pace held from now (idealPace). Claude: the highest whose overflow, once every window and
//   credit is out, fits the paid budget left, so it spends its month's budget by the month's end. Codex: the highest
//   that never runs dry to the horizon (its last credit's expiry, at least a week), credits claimed as soon as an
//   account maxes (a credit restarts the week). It is a steady target, not a forecast of today's burn: burning above
//   it lowers it, below it raises it, on it holds it; only new room (a weekly reset passing early in the horizon, an
//   account added or returning, a bigger size) raises it while over. The band runs from the weekly limits alone
//   (bandLow, ledger.ts) to the ideal (bandHigh): under below it, over above it, else on pace.
// - Safe rate (steady supply, shown apart, never a cap): the highest steady rate the pool carries to the ledger's
//   horizon when the account whose reset comes first is spent first (room left at a reset is lost), each account up to
//   95%, and each weekly reset gives 95% again. Reset credits count under each provider's rule (see PoolAccount):
//   a Claude credit is a top-up inside the current week, a Codex credit restarts the week from the claim.
// - Units: % of a full-size account (Claude Max 20x, Codex Pro). Other Codex plans (Pro Lite, Pro Max) count at the size
//   measured from history each check (estimate.ts planSizes); until measured they count as 1 Pro, flagged provisional.
// - The numbers (cap, band low, sample interval, the alert's margin, each provider's reset rule) are Convex
//   rows read through src/settings.ts config(); the seed in app/convex/settingsSeed.ts holds today's values.
// - Extra usage (Claude only; Codex has none): the monthly budget (spend.budgetAud, the build profile's) is part of the pool, spent
//   in full and never saved. The ideal spends what is left by the month's end, the safe rate adds it over the hours to
//   then (budgetRate), drain spends it once the accounts and credits are out, and extra
//   spend counts in the burn as points in full-account % (spend.ts spendPoints, at claude.usdPerPct). `onExtra` (the
//   board's $ badge) is true only while the budget is being spent.
// - "Runs dry" is when the pool, burning at today's rate, has no room left before the next reset refills it. A hint
//   names the best time to spend a reset credit (see hintFor).
// Accounts removed from Control's config are dropped completely (history too); accounts not updated for 30
// minutes are named silent but kept in the pool at their last % for SILENT_GRACE more, then left out of the pool and
// the burn together and shown "as of" their last reading. Each sample stores the account's plan then,
// so a plan change reweighs only what follows. The paid Claude fallback's normal weekly allowance counts while
// COUNT_PAID_FALLBACK_ALLOWANCE (usage.ts) is on and caps at 95% too; its pay-as-you-go extra counts as the budget.
// Samples hold only what readUsage exposes (account id, label, percents, times, stale): no emails or tokens.
// Read by Home (the Usage pace tile and panel), GET /usage/burn.json, the Pace snapshot and the "runs dry" alert.
// Ported from the old factory unchanged but for its SQLite parts: recordSamples is sampleRows (the store writes them),
// burnNow takes the samples and spend rows read from the store, and the "runs dry" incident alert is left out.
import { span, zoneFormat } from "./fmt";
import { capacityRows, horizonOf as ledgerHorizon, idealOf } from "./ledger";
import { config } from "./settings";
import { sizeBasisText, type Estimate } from "./estimate";
import { audPerPct, budgetOf, budgetPool, extraAudPerHour, extraId, spendPoints, usdPerOf, type Budget, type BudgetPool, type SpendReading } from "./spend";
import { COUNT_PAID_FALLBACK_ALLOWANCE, STALE_AFTER, type Account, type ProviderCheck, type Usage, type WeeklyPoint } from "./usage";

const MIN = 60_000;
const HOUR = 60 * MIN;
const DAY = 24 * HOUR;
export const WEEK = 7 * DAY;
/** Minutes between usage samples: settings burn.sampleEveryMin. */
export const sampleEvery = () => config().settings["burn.sampleEveryMin"] * MIN;
export const KEEP_FOR = 35 * DAY;
export const cap = () => config().settings["burn.capPct"];
/** A reset credit restarts the account's week (Codex today) rather than topping it up inside it (Claude): settings burn.<provider>.resetRule. */
export const restartsWeek = (kind: Account["kind"]) => config().settings[`burn.${kind}.resetRule`] === "restart-week";
/** The burn rate is read over this much recent history. */
export const RATE_LOOKBACK = DAY;
/** Under this much history the burn is estimated from this week's totals, and alerts wait. */
export const MIN_RATE_SPAN = 6 * HOUR;
/** How far back the charts reach. */
export const CHART_BACK = 2 * DAY;
/**
 * How far back the board's 7 day rate and 7 day series read (burn-rate.ts boardRates): 7 days plus the series' 12 hour
 * window, so its first point is whole. The sampler reads samples this far back once an hour.
 */
export const WEEK_BACK = 7 * DAY + 12 * HOUR;
/** The pool is simulated in steps of STEP, to horizonOf (the latest reset credit expiry, at least a week). */
const STEP = 15 * MIN;
/** An account Control has not updated for this long is named silent on the tile (its age shown). */
export const SILENT_AFTER = STALE_AFTER;
/**
 * A silent account stays in the pool at its last % for this long past SILENT_AFTER, then is dropped from the pool and
 * from the burn together (its reading is shown "as of"). The ideal and the burn always count the same accounts: an
 * account that drops out of one but not the other swings the ideal when it comes back (Codex 3.4 to 5.18, 10-08).
 */
export const SILENT_GRACE = 3 * HOUR;
const planOf = (plan: string | null) => (plan === null ? undefined : config().plans.find((p) => p.plan === plan));
/** An account's size in full-account units without a measurement: Pro's 1, and 1 for every plan not yet measured. */
export const sizeOf = (a: { plan: string | null }) => planOf(a.plan)?.size ?? 1;
/**
 * The warning for an account whose plan has no burnPlans row while its provider has some (Codex today): it is counted
 * at size 1 until measured. Adding the plan to settings.ts BURN_PLANS clears it. Shown
 * on its Pace account row and as a Floor flag (sync/truth.ts). Null for a listed plan, or a provider with no plan rows.
 */
export function planWarning(a: { kind: string; label: string; plan: string | null }): string | null {
  const listed = config().plans.filter((p) => p.provider === a.kind);
  if (!listed.length || listed.some((p) => p.plan === a.plan)) return null;
  return `${a.label} reports ${a.plan === null ? "no plan" : `plan ${a.plan}`}, not in plan settings, counted as size 1`;
}
/** "Pro Max" for "promax"; an unknown plan keeps its own name. */
export const planName = (plan: string) => planOf(plan)?.name ?? plan;
/**
 * How each non-Pro plan in `accounts` is counted, for the tile: "Pro Max = 1.42 Pro, measured from 9 hours over 3 days,
 * range 1.2 to 1.6", or "Pro Max size not yet measured, counted as 1 Pro (figures provisional)". `sizes` is this
 * check's estimate.ts planSizes; left out (tests, parity), every non-Pro plan reads as not yet measured.
 */
export function sizeBasis(accounts: Array<{ plan: string | null }>, sizes?: Map<string, Estimate | null>) {
  const plans = [...new Set(accounts.map((a) => a.plan))].filter((p): p is string => p !== null && p !== "pro" && planOf(p) !== undefined).sort();
  return plans
    .map((p) => {
      const e = sizes?.get(p) ?? null;
      return e ? `${planName(p)} = ${e.value} Pro, ${sizeBasisText(e)}` : `${planName(p)} size not yet measured, counted as 1 Pro (figures provisional)`;
    })
    .join(" · ");
}

export type Sample = {
  at: number;
  kind: Account["kind"];
  accountId: string;
  label: string;
  weekPct: number | null;
  weekResetsAt: number | null;
  fiveHourPct: number | null;
  stale: boolean;
  resetsLeft: number | null;
  /** The plan then (Codex), null for Claude and for samples from before plans were stored. */
  plan: string | null;
};

/** One sample per account, for the store (the old recordSamples' rows; the sampler keeps the cadence and prunes past KEEP_FOR). */
export function sampleRows(usage: Usage, now: number): Sample[] {
  if (!usage.available) return [];
  return usage.accounts.map((a) => ({
    at: now,
    kind: a.kind,
    accountId: a.id,
    label: a.label,
    weekPct: a.week?.pct ?? null,
    weekResetsAt: a.week?.resetsAt ?? null,
    fiveHourPct: a.fiveHour?.pct ?? null,
    stale: a.stale,
    resetsLeft: a.resetCredits?.length ?? null,
    plan: a.plan,
  }));
}

/** A fresh sample as a weekly point, sized by the plan it was on. */
export const samplePoint = (s: Sample): WeeklyPoint => ({ at: s.at, kind: s.kind, accountId: s.accountId, pct: s.weekPct ?? 0, size: sizeOf(s) });

/** Weekly % points for the burn and the charts: fresh samples, plus Claude decision log points before the first sample. */
export function weeklyPoints(samples: Sample[], claudeLog: WeeklyPoint[]): WeeklyPoint[] {
  const fromSamples = samples.filter((s) => !s.stale && s.weekPct !== null).map(samplePoint);
  const firstClaude = samples.find((s) => s.kind === "claude")?.at ?? Infinity;
  return [...claudeLog.filter((p) => p.at < firstClaude), ...fromSamples].sort((a, b) => a.at - b.at);
}

// ---------------------------------------------------------------------------------------------
// Pool maths

/** A fall of more than this many points is a refill (a weekly reset or a reset credit); smaller falls are noise. */
export const REFILL_DROP = 5;
/** Use between two readings of one account: the rise, or after a refill everything since 0. Never negative. */
export const rise = (prev: number, cur: number) => (cur >= prev ? cur - prev : prev - cur > REFILL_DROP ? cur : 0);
/**
 * Use between two readings in full-account units: the rise times the account's size. Across a plan change the two
 * numbers are % of different allowances, so that one step counts as unknown (0), never as a refill.
 */
export const used = (prev: WeeklyPoint, cur: WeeklyPoint) => ((prev.size ?? 1) === (cur.size ?? 1) ? rise(prev.pct, cur.pct) * (cur.size ?? 1) : 0);
/**
 * The reading the next rise is measured from: `cur`, except after a small dip (a meter correction, at most
 * REFILL_DROP) the higher reading before it stays the mark, so 40 then 39 then 40 counts no use, not 1.
 */
export const mark = (prev: WeeklyPoint | undefined, cur: WeeklyPoint): WeeklyPoint =>
  prev !== undefined && (prev.size ?? 1) === (cur.size ?? 1) && cur.pct < prev.pct && prev.pct - cur.pct <= REFILL_DROP ? { ...cur, pct: prev.pct } : cur;

/**
 * Use summed across accounts, per hour since the oldest point in the last RATE_LOOKBACK. A refill counts from 0
 * (see rise); each point carries its account's size then (see used).
 */
export function burnRate(points: WeeklyPoint[], now: number): { perHour: number; span: number } | null {
  const recent = points.filter((p) => p.at >= now - RATE_LOOKBACK && p.at <= now).sort((a, b) => a.at - b.at);
  const first = recent[0];
  if (!first || now <= first.at) return null;
  const last = new Map<string, WeeklyPoint>();
  let total = 0;
  for (const p of recent) {
    const prev = last.get(p.accountId);
    if (prev !== undefined) total += used(prev, p);
    last.set(p.accountId, mark(prev, p));
  }
  return { perHour: total / ((now - first.at) / HOUR), span: now - first.at };
}

/**
 * `size` in full-account units; `credits` one expiry time per reset credit left. `kind` picks the reset rule from
 * settings burn.<kind>.resetRule (restartsWeek); today:
 * - Claude (keep-week-end): a reset clears this week's usage, but the week's end does not move. The refill is a one-off top-up
 *   usable only until that end (use it or lose it), so it is worth most when the account maxes early in its week.
 * - Codex (restart-week): a reset clears usage and starts a fresh 7-day week from the claim. The gain is the shift: (old end -
 *   claim) / 7 of a week, up to about 6/7 when claimed on a maxed account on day 1.
 */
export type PoolAccount = { id: string; kind: Account["kind"]; pct: number; resetsAt: number | null; size: number; credits: number[] };
export type Track = Array<{ at: number; pct: number }>;

/** How far the pool is judged: to the latest reset credit expiry (a Claude grant or a Codex credit), at least a week. */
export const horizonOf = (pool: PoolAccount[], now: number) => Math.max(now + WEEK, ...pool.flatMap((a) => a.credits.filter((t) => t > now)));

/**
 * A reset credit used in the simulation. `why`: "maxed" (Codex, claimed as soon as the account maxes), "dry" (Claude,
 * claimed so the pool does not run dry, see drain), or "expiring" (last chance before the credit lapses).
 * `expires`: the expiry of the credit it used (the soonest one the account held). `end`: the account's week end just
 * before the claim (Claude keeps it, Codex moves it to a week after the claim).
 */
export type Claim = { id: string; at: number; why: "maxed" | "dry" | "expiring"; expires: number; end: number };

/** A span of time, e.g. one the pool runs dry for. */
export type Stretch = { from: number; to: number };
/** What drain records with `chart`: pool room (sum of (cap - %) x size) every CHART_STEP from now, the stretches
 * the extra-usage budget carries and the pool runs dry, and each weekly reset passed (once per time). */
export type Chart = { room: Array<{ at: number; room: number }>; extra: Stretch[]; dry: Stretch[]; resets: number[] };
/**
 * How often the forecast records room, and how far it runs: at least FORECAST_SPAN, on to the ideal's `until` (Codex's
 * last credit expiry, Claude's month end) so the at-ideal line shows the pool drained where the ideal is judged, never
 * past FORECAST_MAX. Every 2 hours keeps the stored report small (at most 373 points a line).
 */
export const CHART_STEP = 2 * HOUR;
export const FORECAST_SPAN = 14 * DAY;
export const FORECAST_MAX = 31 * DAY;
/** Where the board's forecast ends for an ideal judged to `until` (see CHART_STEP). */
export const forecastEnd = (now: number, until: number) => Math.min(now + FORECAST_MAX, Math.max(now + FORECAST_SPAN, until));
/** The board's forecast (web/src/pace/types.ts PaceForecast), now to forecastEnd: room at today's burn and at the
 * ideal, with the burn run's extra and dry stretches and weekly resets, and the credit claims the ideal makes. */
export type Forecast = { atBurn: Chart["room"]; atIdeal: Chart["room"]; extra: Stretch[]; dry: Stretch[]; resets: number[]; credits: number[] };

/**
 * Burns `rate` (full-account % an hour) from the pool until `until` (default horizonOf), soonest reset first, each
 * account up to the cap (settings burn.capPct). A weekly reset sets an account back to 0 and its next reset a week on.
 * Reset credits, claimed the way that gains most:
 * - restart-week (Codex): as soon as an account with a credit is maxed (the earlier, the bigger the shift).
 * - keep-week-end (Claude): only when the pool would otherwise run dry at D, but as early as that can help: on the credit holder that
 *   maxed first, from the moment it maxed (more time to spend the top-up before its week ends), yet not before the
 *   point where every account's current week ends before D (room claimed then is lost before D). The simulation is
 *   rerun with that claim until it lasts or no credit is left, so each credit is placed against the crunch it fixes.
 * - Either: on the last step before a credit expires, if that still gains.
 * `dryAt`: when the pool first has no room for the work (null if it lasts). `atReset`: each account's % just before
 * its next weekly reset. `maxedAt`: when each account first reaches CAP before that reset. `claims`: credits used.
 * With `track`, each account's % every hour up to its next reset. With `chart`, the result also carries `chart` (see
 * Chart) and the run goes on past the dry point to `until`.
 * `budget` (Claude's extra usage, in pool-%): a last resort, spent only once the accounts and reset credits are out
 * (what Control does), refilled once at its refillAt (the month's end).
 * Also returned: `lost`, pool-% left unused at weekly resets before `until`; `lapsed`, credits that expired unclaimed
 * (one expiring at `until` included); `budgetUsed`, pool-% drawn from the budget before its refill; `room`, pool room
 * where the run stopped (at `until` unless it broke off dry).
 */
export function drain(pool: PoolAccount[], rate: number | Plan, now: number, track = false, until = horizonOf(pool, now), budget: BudgetPool | null = null, chart = false) {
  const planned: Array<{ id: string; at: number }> = [];
  for (;;) {
    const run = simulate(pool, rate, now, track, until, planned, budget, chart);
    if (run.result) return run.result;
    planned.push(run.ask);
  }
}

/** One pass of drain. `planned`: Claude claims to make at the start of those steps. `ask`: a claim the pass wants added. */
function simulate(pool: PoolAccount[], rate: number | Plan, now: number, track: boolean, until: number, planned: Array<{ id: string; at: number }>, budget: BudgetPool | null, chart: boolean) {
  const CAP = cap();
  const restart = { claude: restartsWeek("claude"), codex: restartsWeek("codex") };
  const state = pool.map((a) => ({
    id: a.id,
    kind: a.kind,
    pct: a.pct,
    reset: a.resetsAt ?? Infinity,
    size: a.size,
    credits: a.credits.filter((t) => t > now).sort((x, y) => x - y),
    done: false,
    /** When it last reached CAP in its current week (null while it has room). */
    maxedFrom: a.pct >= CAP - 1e-9 ? now : (null as number | null),
  }));
  const tracks = new Map<string, Track>(pool.map((a) => [a.id, [{ at: now, pct: a.pct }]]));
  const atReset = new Map<string, number>();
  const maxedAt = new Map<string, number>();
  const claims: Claim[] = [];
  const lapsed: Array<{ id: string; expires: number }> = [];
  let lost = 0;
  let budgetUsed = 0;
  const drawn: Chart = { room: [], extra: [], dry: [], resets: [] };
  const roomNow = () => Math.round(state.reduce((n, s) => n + Math.max(0, CAP - s.pct) * s.size, 0) * 10) / 10;
  /** Adds one step to the stretch it continues, or starts one. */
  const mark = (list: Stretch[], from: number) => {
    const last = list.at(-1);
    if (last && last.to === from) last.to = from + STEP;
    else list.push({ from, to: from + STEP });
  };
  if (chart) drawn.room.push({ at: now, room: roomNow() });
  let dryAt: number | null = null;
  let extra = budget?.pct ?? 0;
  let refilled = false;
  /** The latest current-week end across the pool at each step (it only moves later). */
  const latest: Array<{ at: number; end: number }> = [];
  const claim = (s: (typeof state)[number], t: number, why: Claim["why"]) => {
    const expires = s.credits.shift() ?? t;
    claims.push({ id: s.id, at: t, why, expires, end: s.reset });
    s.pct = 0;
    s.maxedFrom = null;
    if (restart[s.kind]) s.reset = t + WEEK;
  };
  for (let t = now; t < until; t += STEP) {
    const per = (rateAt(rate, t) * STEP) / HOUR;
    if (budget && !refilled && t >= budget.refillAt) {
      extra = budget.refillPct;
      refilled = true;
    }
    for (const s of state) {
      for (const c of s.credits) if (c <= t) lapsed.push({ id: s.id, expires: c });
      s.credits = s.credits.filter((c) => c > t);
      while (t >= s.reset) {
        lost += Math.max(0, CAP - s.pct) * s.size;
        if (!s.done) {
          s.done = true;
          atReset.set(s.id, s.pct);
          if (track) tracks.get(s.id)?.push({ at: s.reset, pct: s.pct });
        }
        if (chart && !drawn.resets.includes(s.reset)) drawn.resets.push(s.reset);
        s.pct = 0;
        s.maxedFrom = null;
        s.reset += WEEK;
      }
      if (restart[s.kind] && s.credits.length && s.pct >= CAP - 1e-9) claim(s, t, "maxed");
      if (!restart[s.kind] && s.credits.length && planned.some((p) => p.id === s.id && p.at === t)) claim(s, t, "dry");
    }
    latest.push({ at: t, end: Math.max(...state.map((s) => s.reset)) });
    let need = per;
    let onBudget = false;
    const fromBudget = () => {
      if (need <= 1e-9 || extra <= 0) return;
      const take = Math.min(need, extra);
      extra -= take;
      need -= take;
      if (!refilled) budgetUsed += take;
      onBudget = true;
    };
    const spend = () => {
      for (const s of [...state].sort((x, y) => x.reset - y.reset)) {
        if (need <= 1e-9) break;
        const take = Math.min(need, Math.max(0, CAP - s.pct) * s.size);
        s.pct += take / s.size;
        need -= take;
        if (s.pct >= CAP - 1e-9 && s.maxedFrom === null) s.maxedFrom = t + STEP;
        if (!s.done && !maxedAt.has(s.id) && s.pct >= CAP - 1e-9) maxedAt.set(s.id, t + STEP);
      }
    };
    spend();
    // A Codex account that maxed during this step claims at once, as it would at the next step's start.
    const codex = need > 1e-9 ? state.find((s) => restart[s.kind] && s.credits.length && s.pct >= CAP - 1e-9) : undefined;
    if (codex) {
      claim(codex, t, "maxed");
      spend();
    }
    if (need > 1e-9) {
      // Out of room with a Claude credit left: ask for a claim as early as it can still help (see drain), then rerun.
      const firstUseful = latest.find((x) => x.end > t)?.at ?? t;
      const ask = state
        .filter((s) => !restart[s.kind] && s.credits.length)
        // Never after this step: a holder that maxed during it (maxedFrom = t + STEP) claims at its start, or the
        // rerun runs dry before the claim and the credit goes unused.
        .map((s) => ({ id: s.id, at: Math.min(t, Math.max(s.maxedFrom ?? t, firstUseful)), reset: s.reset }))
        .filter((c) => !planned.some((p) => p.id === c.id && p.at === c.at))
        .sort((x, y) => x.at - y.at || y.reset - x.reset)[0];
      if (ask) return { ask: { id: ask.id, at: ask.at }, result: null };
    }
    // Last resort: the extra-usage budget.
    fromBudget();
    if (chart && onBudget) mark(drawn.extra, t);
    if (chart && need > 1e-9) mark(drawn.dry, t);
    if (need > 1e-9 && dryAt === null) {
      dryAt = Math.round(t + ((per - need) / per) * STEP);
      if (!track && !chart) break;
    }
    // Last chance before a credit expires: Claude gets its use back (worth its % now, until its week ends);
    // Codex restarts its week only when the refund (its used %) takes longer to burn at this rate than the delay the
    // restart puts on its next free refill (a week less the time to its reset).
    for (const s of state) {
      const c = s.credits[0];
      if (c === undefined || c > t + STEP) continue;
      const delay = (WEEK - Math.max(0, s.reset - (t + STEP))) / HOUR;
      const pays = !restart[s.kind] ? s.pct > 0 : s.pct > 0 && (s.pct * s.size) / rateAt(rate, t + STEP) > delay;
      if (pays) claim(s, t + STEP, "expiring");
    }
    if (track && (t + STEP - now) % HOUR === 0) for (const s of state) if (!s.done) tracks.get(s.id)?.push({ at: t + STEP, pct: Math.round(s.pct * 10) / 10 });
    if (chart && (t + STEP - now) % CHART_STEP === 0) drawn.room.push({ at: t + STEP, room: roomNow() });
  }
  /** False when the run broke off at the dry point (no track or chart asked). */
  const reachedUntil = dryAt === null || track || chart;
  for (const s of state) {
    if (!s.done) atReset.set(s.id, s.pct);
    // The loop stops a step short of `until`, so a credit expiring right at it (the last expiry is the horizon) lapses here.
    if (reachedUntil) for (const c of s.credits) if (c <= until) lapsed.push({ id: s.id, expires: c });
  }
  for (const a of pool) if (a.pct >= CAP) maxedAt.set(a.id, now);
  return { ask: null, result: { dryAt, atReset, maxedAt, claims, until, tracks, lost, lapsed, budgetUsed, room: roomNow(), ...(chart ? { chart: drawn } : {}) } };
}

/**
 * The ideal: one constant pace p (pool-%/h) held from now to `until`. Drained at p (soonest reset first, each account
 * to the cap, weekly resets refilling, credits claimed per their rule), the overflow is the burn in steps where no
 * account or credit has room.
 * - Claude (budget): the highest p whose overflow fits the paid budget left. `until` is the month's end; overflow x
 *   spend.ts audPerPct is the A$ it costs, and p spends the A$ left. Claude's A$/h on extra usage at the ideal is
 *   p x audPerPct, so ideal now and the pace on extra usage are one number.
 * - No budget (Codex): the highest p that never runs dry to `until` (horizonOf: the latest credit expiry, at least a
 *   week), so work never waits on a reset. Credits are claimed as soon as an account maxes (drain); a faster pace that
 *   claims earlier burns more in total but leaves dry stretches between resets, which we never want.
 * A grid scan from 0, not a bisection: claim timing makes the overflow jumpy, so a pace above one that runs dry can
 * last again. Coarse steps of 0.1 first, then PACE_STEP inside the first one that fails; at most a few hundred runs.
 * `overflow`: pool-% past the pool at the ideal (0 without a budget).
 */
export function idealPace(pool: PoolAccount[], now: number, until: number, budget: BudgetPool | null) {
  const left = budget?.pct ?? 0;
  let rate = 0;
  let over = 0;
  for (const step of [10 * PACE_STEP, PACE_STEP]) {
    for (let p = round2(rate + step); pool.length && until > now && p <= PACE_MAX; p = round2(p + step)) {
      const o = overflowAt(pool, p, now, until);
      if (o > left + OVER_EPS) break;
      rate = p;
      over = o;
    }
  }
  return { rate, overflow: over, until };
}

/** Pool-% burned at `p` beyond what the pool has, to `until`: an endless budget counts every step's shortfall
 * (budgetUsed) without stopping at the first dry one. */
const overflowAt = (pool: PoolAccount[], p: number | Plan, now: number, until: number) =>
  drain(pool, p, now, false, until, { pct: Infinity, refillAt: until, refillPct: Infinity }).budgetUsed;

/**
 * What the reset credits are worth at a pace or plan: pool-% burned to `until` with them less burned without them
 * (the shortfall without, less the shortfall with). A credit only adds what gets burned: at a pace the weekly windows
 * already carry it adds 0, and room it frees that is still unused at `until` does not count.
 */
export const creditGain = (pool: PoolAccount[], rate: number | Plan, now: number, until: number) =>
  Math.max(0, overflowAt(pool.map((a) => ({ ...a, credits: [] })), rate, now, until) - overflowAt(pool, rate, now, until));

/** A pace plan (pool-%/h): each piece's rate holds from its `from` to the next piece's, the last one on. */
export type Plan = Array<{ from: number; rate: number }>;
/** The rate a constant pace or a plan burns at `t`. */
export function rateAt(rate: number | Plan, t: number) {
  if (typeof rate === "number") return rate;
  let r = rate[0]?.rate ?? 0;
  for (const p of rate) if (p.from <= t) r = p.rate;
  return r;
}
/** Where the ideal is judged to: the budget's refill (Claude's month end), else the latest credit expiry, else the
 * latest next reset; without a budget, at least a week from `now` (horizonOf). */
export function idealUntil(pool: PoolAccount[], budget: BudgetPool | null, now = 0) {
  if (budget) return budget.refillAt;
  const credits = pool.flatMap((a) => a.credits);
  return Math.max(now && pool.length ? horizonOf(pool, now) : 0, ...(credits.length ? credits : pool.flatMap((a) => (a.resetsAt === null ? [] : [a.resetsAt]))));
}
/** The grid the ideal is read on (pool-%/h): the board shows 2 decimals. PACE_MAX bounds the scan. */
const PACE_STEP = 0.01;
const PACE_MAX = 100;
/** Pool-% of overflow under this is rounding, not a dry step. */
const OVER_EPS = 1e-6;

/**
 * The pool burned at the ideal pace to `until` (at least FORECAST_SPAN), the real budget spent once the accounts and
 * credits are out: the claims for the credits table and the forecast's "at ideal" line.
 */
export const atIdealRun = (pool: PoolAccount[], ideal: number | Plan, now: number, until: number, budget: BudgetPool | null) =>
  drain(pool, ideal, now, false, Math.max(until, now + FORECAST_SPAN), budget, true);

/** The pool's room to `end` in a chart run (drain with `chart`). */
export const roomIn = (run: ReturnType<typeof drain>, end: number) => (run.chart?.room ?? []).filter((p) => p.at <= end);

/**
 * The board's forecast, now to forecastEnd of the ideal's run: drain with `chart` at today's burn, and the ideal's run
 * (atIdealRun). Both lines span the same days, so the at-ideal line ends where the ideal is judged (room near 0 there).
 */
export function forecastOf(pool: PoolAccount[], burn: number, ideal: ReturnType<typeof drain>, now: number, budget: BudgetPool | null): Forecast {
  const end = forecastEnd(now, ideal.until);
  const atBurn = drain(pool, burn, now, false, end, budget, true);
  const drawn = atBurn.chart ?? { room: [], extra: [], dry: [], resets: [] };
  return { atBurn: drawn.room, atIdeal: roomIn(ideal, end), extra: drawn.extra, dry: drawn.dry, resets: drawn.resets, credits: ideal.claims.map((c) => c.at).filter((t) => t <= end) };
}

/** The extra-usage budget spread evenly to its refill: what is left / hours to the month's end (at least an hour). 0 with none. */
export const budgetRate = (b: BudgetPool | null, now: number) => (b ? b.pct / (Math.max(HOUR, b.refillAt - now) / HOUR) : 0);

/**
 * The highest steady rate (% an hour) the pool carries to its horizon without running dry: in effect (room left in
 * this week + fresh weeks to the horizon + what the reset credits add under their rules) / hours to the horizon,
 * except that room which cannot be spent before its week ends does not count. Plus budgetRate: the budget is spread
 * to the billing reset, not spent inside the horizon.
 */
export function safeRate(pool: PoolAccount[], now: number, until = horizonOf(pool, now), budget: BudgetPool | null = null): number {
  if (!pool.length) return 0;
  return included(pool, now, until) + budgetRate(budget, now);
}

function included(pool: PoolAccount[], now: number, until: number) {
  const CAP = cap();
  const weeks = (until - now) / WEEK + 1;
  const room = pool.reduce((n, a) => n + (Math.max(0, CAP - a.pct) + CAP * (weeks + a.credits.length)) * a.size, 0);
  let lo = 0;
  let hi = room / ((until - now) / HOUR) + 1;
  for (let i = 0; i < 24; i++) {
    const mid = (lo + hi) / 2;
    if (drain(pool, mid, now, false, until).dryAt === null) lo = mid;
    else hi = mid;
  }
  return lo;
}

/** A reset Control has not caught up with yet rolls on by a week. */
/** Factory's figure and the provider's are compared only when read this close together, */
export const CHECK_WITHIN = 10 * MIN;
/** and called a mismatch when further apart than this many points (both round to whole %). */
export const CHECK_TOLERANCE = 2;

const nextReset = (resetsAt: number | null, after: number) => {
  if (resetsAt === null) return null;
  let t = resetsAt;
  while (t <= after) t += WEEK;
  return t;
};

// ---------------------------------------------------------------------------------------------
// The report

export type VerdictState = "on pace" | "under" | "over" | "stale" | "maxed";
export const VERDICT_ICON: Record<VerdictState, string> = { "on pace": "✓", under: "▽", over: "▲", stale: "◌", maxed: "■" };

export type AccountBurn = {
  kind: Account["kind"];
  id: string;
  label: string;
  paid: boolean;
  enrolled: boolean;
  active: boolean;
  /** Counted in the pool's room and verdict. */
  inPool: boolean;
  /** In the pool on a stated assumption (usage.ts withAssumed), not a reading. */
  assumed: boolean;
  /** Why not, in a few words: "paid fallback", "reading as of Mon 11:57" (not updated for 30 minutes). */
  leftOut: string | null;
  /** Codex plan from Control ("pro", "promax"); null for Claude. */
  plan: string | null;
  /** Full-account units: 1, or the plan's burnPlans size (Pro Lite, Pro Max). */
  size: number;
  pct: number | null;
  resetsAt: number | null;
  updatedAt: number | null;
  /** Reset credits left (null when unknown). */
  resetsLeft: number | null;
  /** How old Control's reading is (ms); null when it has none. Over SILENT_AFTER the tile names the account. */
  age: number | null;
  /** The provider's own weekly %, read apart from Control (usage.ts ProviderCheck); null when none is on the server. */
  check: ProviderCheck | null;
  /** `pct` minus the check's %, when both were read within CHECK_WITHIN of each other; else null. */
  gap: number | null;
  /** % just before its next reset if the pool burns at today's rate, soonest reset first. */
  projected: number | null;
  /** Weekly % over the last CHART_BACK. */
  history: Track;
  /** When a reset credit was used in that time (the samples' count dropped). */
  resetsUsedAt: number[];
  /** The projection from now to its reset. */
  track: Track;
};

export type ProviderBurn = {
  kind: Account["kind"];
  name: string;
  state: VerdictState;
  /** Accounts in the pool. */
  pool: number;
  /** Full-account % an hour across the pool, 2 decimals; null with no account in the pool. */
  burn: number | null;
  /** False when the burn is estimated from this week's totals (under MIN_RATE_SPAN of history). */
  measured: boolean;
  /** How much history the burn is read over (ms). */
  span: number;
  /** Steady supply: the highest steady rate that never runs dry to `horizon` (safeRate). Shown apart, never a cap. */
  safe: number;
  /**
   * The band a healthy burn sits in: `bandLow` (ledger.ts), the lowest rate that wastes none of the weekly limits;
   * `bandHigh`, the ideal (idealPace), which spends Claude's whole budget and never runs Codex dry. Pool-%/h, 2 decimals.
   */
  bandLow: number;
  bandHigh: number;
  /** Claude is spending extra usage now: spend rose over the last hour, or the active account has it on and is at the cap. False for Codex. */
  onExtra: boolean;
  /** A$ of extra usage spent over the last hour (spend.ts extraAudPerHour); 0 when flat and for Codex. */
  extraAudPerHour: number;
  /** Full-account % left before 95% across the pool now (reset credits not included). */
  roomLeft: number;
  /** Reset credits left across the pool; `resetsUnknown` pool accounts whose count is not known. */
  resetsLeft: number;
  resetsUnknown: number;
  /** The soonest expiry of a credit left. */
  useBy: number | null;
  dryAt: number | null;
  /** The first reset after `dryAt` that refills the pool. */
  refillAt: number | null;
  nextReset: number | null;
  /** True when an account in the pool counts at a size other than 1 (a measured Pro Lite or Pro Max). */
  sized: boolean;
  /** Same as sizeBasis (kept for older readers of the report). */
  sizeNote: string;
  /** How each non-Pro plan is counted (sizeBasis): its measured size with hours and range, or "not yet measured"; "" with none. */
  sizeBasis: string;
  /** Accounts with no reading for SILENT_AFTER, with its age: "Codex 3 (2h 05m old)", "Codex 4 (never read)". */
  silent: string[];
  /** Accounts whose figure is off the provider's own by more than CHECK_TOLERANCE: "Codex 1 reads 22%, Codex CLI log 25%". */
  mismatch: string[];
  /** What the provider's subscriptions cost a month, one price per enrolled account, dearest first: "US$500 + US$200 + US$200 a month". "" for Claude. */
  spendText: string;
  /** The accounts by plan, and how many Control cannot read: "5 Max 20x", "3 Pro, 1 unreadable since 00:11". */
  mix: string;
  /** True when `dryAt` already counts reset credits claimed before it (the panel says "with resets used"). */
  dryWithResets: boolean;
  /** Labels of pool accounts counted on a stated assumption (usage.ts withAssumed). */
  assumed: string[];
  /** "Codex 3 assumed at 0% since 16:19 (why)." or "". */
  assumedNote: string;
  /** Where the ledger and `safe` are judged to (ledger.ts horizonOf): 30 days out, or a later credit's or the budget's due. */
  horizon: number;
  /** When a reset credit gains most at today's burn, or "" with no credit left. */
  resetHint: string;
  /** Called-out values, shared by the tile, the panel and the Pace line. */
  burnText: string;
  safeText: string;
  /** "band 1.8 to 2.3%/h" */
  bandText: string;
  roomText: string;
  /** "2 resets left · use by Oct 22", or "" with none. */
  resetsText: string;
  dryText: string;
  /** One line for the Pace snapshot, e.g. "Claude: over. Burning 3.1%/h, safe 1.2%/h; ..." */
  line: string;
  /** The board's 14 day forecast, only when burnReport is asked for it (opts.forecast); null with no burn. */
  forecast?: Forecast | null;
  /** The capacity ledger: the ideal, its binding deadline, the credits table and Claude's budget. Null with no pool. */
  ledger: ProviderLedger | null;
};

/**
 * One credit: when the ideal's run (atIdealRun) claims it (null: it lapses), its refund `worth` (cap x size in
 * pool-%), and `atBurn`, when today's burn claims it (null: it lapses at this pace).
 */
export type LedgerCredit = { account: string; label: string; expires: number; at: number | null; worth: number; lapse: boolean; atBurn: number | null };

export type ProviderLedger = {
  /** The ideal pace now (pool-%/h, 2 decimals): both providers' constant pace (idealPace). Same as ProviderBurn.bandHigh. */
  ideal: number;
  /** When the ideal is judged to (idealPace `until`): Claude's month end, Codex's last credit expiry. */
  binding: number | null;
  credits: LedgerCredit[];
  /** What all the credits add, in pool-% burned to `binding` (creditGain), at today's burn and at the ideal. */
  creditGain: { atBurn: number; atIdeal: number };
  /** Weekly supply (pool-%/h, 2 decimals): every account's cap x size over a week's hours. Burn below it and weekly room is lost. */
  supply: number;
  /** Claude's extra-usage budget this month in A$ (spend.ts Budget) and its A$/h on extra usage at the ideal; null for Codex. */
  /** audPerHour: null while Claude's US$ per 1% is still estimating (estimate.ts workPerPct). */
  budget: (Budget & { audPerHour: number | null }) | null;
};
export type BurnReport = { accounts: AccountBurn[]; providers: ProviderBurn[] };

export const pctPerHour = (n: number) => `${n >= 1 ? n.toFixed(1) : n.toFixed(2)}%/h`;
/** "1.8 to 2.3%/h" */
export const bandRange = (low: number, high: number) => `${pctPerHour(low).replace("%/h", "")} to ${pctPerHour(high)}`;
const hoursText = (ms: number) => {
  const h = Math.round(ms / HOUR);
  return h === 1 ? "1 hour" : `${h} hours`;
};
const monthDay = zoneFormat({ month: "short", day: "numeric" });
/** "Oct 22": the last release-zone day a credit can be used (an expiry at the zone's midnight belongs to the day before). */
export const useByText = (ms: number) => {
  const parts = monthDay.formatToParts(ms - MIN);
  return `${parts.find((x) => x.type === "month")?.value ?? ""} ${parts.find((x) => x.type === "day")?.value ?? ""}`;
};

/** Every account with its pool status and projection, plus one verdict per provider. */
export function burnReport(
  usage: Usage,
  points: WeeklyPoint[],
  now: number,
  fmt: (ms: number) => string,
  opts: {
    countPaid?: boolean;
    resets?: Map<string, Array<{ at: number; left: number }>>;
    /** Claude's budget this month (spend.ts budgetOf); left out, no budget. */
    budget?: Budget | null;
    forecast?: boolean;
    /** Whether a Claude account has extra usage on (sampler extraOn, Anthropic's latest reading). */
    extraOn?: (account: string) => boolean;
    /** A$ of extra usage over the last hour (spend.ts extraAudPerHour). */
    extraAudPerHour?: number;
    /**
     * Each plan's size in Pro accounts as estimate.ts planSizes measured it (null: still estimating). Given, it is the
     * only source: an account on a plan still estimating counts as one account (its % is a share of its own limit), so
     * an unmeasured plan never zeroes the pool. Left out (tests, the old engine's parity), the plan settings stand.
     */
    sizes?: Map<string, Estimate | null>;
    /**
     * Claude's US$ per 1% on extra usage as estimate.ts workPerPct measured it. Null: still estimating, so the budget
     * cannot be turned into % and stays out of the ideal, and no A$/h is shown. Left out, claude.usdPerPct stands.
     */
    usdPerPct?: Estimate | null;
  } = {},
): BurnReport {
  if (!usage.available) return { accounts: [], providers: [] };
  const sizes = opts.sizes;
  /** An account's size in Pro accounts: 1 with no plan or on Pro, else its plan's estimate, 1 while estimating. */
  const sizeFor = (a: { plan: string | null }) => (!sizes || a.plan === null || a.plan === "pro" ? sizeOf(a) : (sizes.get(a.plan)?.value ?? 1));
  const s = config().settings;
  /** A$ per % of Claude extra usage: the estimate when given (null: none yet), else the settings price. */
  const audPer = opts.usdPerPct === undefined ? audPerPct(s) : opts.usdPerPct === null ? null : opts.usdPerPct.value / s["spend.usdPerAud"];
  const planById = new Map(usage.accounts.map((a) => [a.id, a]));
  const countPaid = opts.countPaid ?? COUNT_PAID_FALLBACK_ALLOWANCE;
  const silent = (a: Account) => a.updatedAt === null || now - a.updatedAt > SILENT_AFTER;
  const gone = (a: Account) => a.updatedAt === null || now - a.updatedAt > SILENT_AFTER + SILENT_GRACE;
  const leftOut = (a: Account) =>
    a.paid && !countPaid
      ? "paid fallback"
      : gone(a) && !a.assumed
          ? a.updatedAt === null
            ? "not reporting"
            : `reading as of ${fmt(a.updatedAt)}`
          : !a.week
            ? "no weekly number"
            : null;
  // Readings sized by today's estimate, so a re-estimate re-sizes the whole history (each check re-estimates).
  if (sizes) {
    points = points.map((p) => {
      const a = planById.get(p.accountId);
      return a ? { ...p, size: sizeFor(a) } : p;
    });
  }
  const byAccount = new Map<string, Track>();
  for (const p of points) {
    if (p.at < now - CHART_BACK) continue;
    const list = byAccount.get(p.accountId) ?? [];
    list.push({ at: p.at, pct: p.pct });
    byAccount.set(p.accountId, list);
  }
  const usedAt = (id: string) => {
    const counts = (opts.resets?.get(id) ?? []).filter((r) => r.at >= now - CHART_BACK);
    return counts.filter((r, i) => i > 0 && r.left < (counts[i - 1]?.left ?? 0)).map((r) => r.at);
  };
  const accounts: AccountBurn[] = [];
  const providers = (["claude", "codex"] as const).map((kind): ProviderBurn => {
    const name = kind === "claude" ? "Claude" : "Codex";
    // Accounts removed from Control (not in its config) are left out completely, history included.
    const mine = usage.accounts.filter((a) => a.kind === kind && a.enrolled);
    const counted = mine.filter((a) => leftOut(a) === null);
    const pool: PoolAccount[] = counted.map((a) => ({
      id: a.id,
      kind,
      pct: a.week?.pct ?? 0,
      resetsAt: nextReset(a.week?.resetsAt ?? null, now),
      size: sizeFor(a),
      credits: (a.resetCredits ?? []).filter((t) => t > now),
    }));
    // The burn counts the pool's accounts and no others (a silent one past its grace leaves both), plus every
    // enrolled Claude account's extra spend: the budget it comes from is in the ideal whatever the account's state.
    const budget = kind === "claude" ? (opts.budget ?? null) : null;
    const counts = new Set([...counted.map((a) => a.id), ...(budget ? mine.map((a) => extraId(a.id)) : [])]);
    const measured = burnRate(points.filter((p) => p.kind === kind && counts.has(p.accountId)), now);
    // Too little history: each pool account's % this week over the time its week has run (at least MIN_RATE_SPAN), summed.
    const estimate = pool.reduce((n, a) => n + (a.pct * a.size) / (Math.max(MIN_RATE_SPAN, now - ((a.resetsAt ?? now + WEEK) - WEEK)) / HOUR), 0);
    const isMeasured = measured !== null && measured.span >= MIN_RATE_SPAN;
    const burn = pool.length ? Math.round((isMeasured && measured ? measured.perHour : estimate) * 100) / 100 : null;
    const pooled = audPer === null ? null : budgetPool(budget, config().settings, audPer);
    const horizon = ledgerHorizon(pool, config().settings[`burn.${kind}.resetRule`], now, pooled?.refillAt ?? null);
    const safe = round2(safeRate(pool, now, horizon, pooled));
    const pace = idealPace(pool, now, idealUntil(pool, pooled, now), pooled);
    // Both providers hold one steady pace to the horizon. Codex once followed a greedy plan whose first stretch was
    // re-optimized every report, so it rose while the pool burned above it (3.64 to 3.82 in 3 hours at 4.0) and
    // swung to 8: a steady pace falls when burn runs above it, rises when below, and holds when on it.
    const plan = pace.rate;
    const bandHigh = round2(rateAt(plan, now));
    // The ledger's low end and the simulated ideal are found two ways; with no budget or credits they are the same pace
    // and can differ by a grid step (1.07 against 1.06), so the low end never sits above the ideal.
    const bandLow = Math.min(bandHigh, round2(idealOf(capacityRows(pool, now, cap(), horizon), now).rate));
    const ideal = pool.length ? atIdealRun(pool, plan, now, pace.until, pooled) : null;
    const labelOf = (id: string) => counted.find((x) => x.id === id)?.label ?? id;
    const run = drain(pool, burn ?? 0, now, true, horizon, pooled);
    const roomLeft = Math.round(pool.reduce((n, a) => n + Math.max(0, cap() - a.pct) * a.size, 0));
    const resetsLeft = pool.reduce((n, a) => n + a.credits.length, 0);
    const resetsUnknown = counted.filter((a) => a.resetCredits === null).length;
    const useBy = pool.flatMap((a) => a.credits).reduce<number | null>((m, t) => (m === null || t < m ? t : m), null);
    const resets = pool.map((a) => a.resetsAt).filter((t): t is number => t !== null);
    const soonest = (after: number) => resets.map((t) => nextReset(t, after) ?? Infinity).reduce((m, t) => Math.min(m, t), Infinity);
    const next = resets.length ? soonest(now) : null;
    const refillAt = run.dryAt !== null && resets.length ? soonest(run.dryAt) : null;
    const resetHint = hintFor(kind, pool, run, counted, now, fmt);
    // Credits the dry date already spends (claimed at the times the hint names).
    const withResets = run.dryAt !== null && run.claims.some((c) => c.at <= (run.dryAt ?? 0));
    const unreadable = mine.filter(silent);
    const assumed = counted.filter((a) => a.assumed);
    const mismatch: string[] = [];
    for (const a of mine) {
      const inPool = leftOut(a) === null;
      const projected = inPool ? run.atReset.get(a.id) : undefined;
      // An assumed % is not a reading, so it is never checked.
      const check = a.check ?? null;
      const gap = check && a.week && !a.assumed && a.updatedAt !== null && Math.abs(a.updatedAt - check.at) <= CHECK_WITHIN ? Math.round((a.week.pct - check.pct) * 10) / 10 : null;
      if (gap !== null && Math.abs(gap) > CHECK_TOLERANCE) mismatch.push(`${a.label} reads ${Math.round(a.week?.pct ?? 0)}%, ${check?.source} ${Math.round(check?.pct ?? 0)}%`);
      accounts.push({
        kind,
        id: a.id,
        label: a.label,
        paid: a.paid,
        enrolled: a.enrolled,
        active: a.active,
        inPool,
        assumed: inPool && !!a.assumed,
        leftOut: leftOut(a),
        plan: a.plan,
        size: sizeFor(a),
        pct: a.week?.pct ?? null,
        resetsAt: nextReset(a.week?.resetsAt ?? null, now),
        updatedAt: a.updatedAt,
        resetsLeft: a.resetCredits?.filter((t) => t > now).length ?? null,
        age: a.updatedAt === null ? null : Math.max(0, now - a.updatedAt),
        check,
        gap,
        projected: projected === undefined ? null : Math.round(projected),
        history: byAccount.get(a.id) ?? [],
        resetsUsedAt: usedAt(a.id),
        track: inPool ? (run.tracks.get(a.id) ?? []) : [],
      });
    }
    // The $ badge: extra spend rose over the last hour, or the account being drained has extra usage on and is full
    // (it spends from its next request; a reading confirms within the hour).
    const extraAud = kind === "claude" ? (opts.extraAudPerHour ?? 0) : 0;
    const onExtra = kind === "claude" && (extraAud > 0 || mine.some((a) => a.active && opts.extraOn?.(a.id) === true && (a.week?.pct ?? 0) >= cap() - 1e-9));
    // A full pool on extra usage is spending the budget, so it is judged by the band, not called maxed.
    const state: VerdictState =
      burn === null ? "stale" : roomLeft === 0 && resetsLeft === 0 && !onExtra ? "maxed" : burn > bandHigh ? "over" : burn < bandLow ? "under" : "on pace";
    const burnText = burn === null ? "no account reporting" : `burning ${isMeasured ? "" : "about "}${pctPerHour(burn)}`;
    const safeText = `steady supply ${pctPerHour(safe)}`;
    const bandText = `band ${bandRange(bandLow, bandHigh)}`;
    const roomText = `room left ${roomLeft}%`;
    const resetsText =
      resetsLeft || resetsUnknown
        ? `${resetsLeft}${resetsUnknown ? "+" : ""} ${resetsLeft === 1 && !resetsUnknown ? "reset" : "resets"} left${useBy !== null ? ` · use by ${useByText(useBy)}` : ""}`
        : "";
    const dryText = burn === null ? "" : run.dryAt === null ? (horizon > now + WEEK ? `lasts to ${useByText(horizon)}` : "lasts to reset") : run.dryAt <= now ? "dry now" : `runs dry ${fmt(run.dryAt)}${withResets ? ", with resets used" : ""}`;
    const how = isMeasured && measured ? `measured over the last ${hoursText(measured.span)}` : "estimated from this week's totals until 6 hours of samples exist";
    const line =
      burn === null
        ? `${name}: no account in the pool is reporting.`
        : `${name}: ${state}. ${capital(burnText)}, ${bandText} (${how}); ${roomText} across ${pool.length} ${pool.length === 1 ? "account" : "accounts"}${resetsText ? `, ${resetsText}` : ""}; ${dryText}${refillAt !== null ? `, refills ${fmt(refillAt)}` : ""}.${assumed.length ? ` ${assumedText(assumed, fmt)}` : ""}${resetHint ? ` ${resetHint}` : ""}`;
    return {
      kind,
      name,
      state,
      pool: pool.length,
      burn,
      measured: isMeasured,
      span: measured?.span ?? 0,
      safe,
      bandLow,
      bandHigh,
      onExtra,
      extraAudPerHour: extraAud,
      roomLeft,
      resetsLeft,
      resetsUnknown,
      useBy,
      dryAt: run.dryAt,
      refillAt,
      nextReset: next,
      sized: pool.some((a) => a.size !== 1),
      sizeNote: sizeBasis(counted, sizes),
      sizeBasis: sizeBasis(counted, sizes),
      silent: unreadable.map((a) => `${a.label} (${a.updatedAt === null ? "never read" : `${span(now - a.updatedAt)} old`})`),
      mismatch,
      spendText: kind === "codex" ? spendText(mine) : "",
      horizon,
      resetHint,
      mix:
        (kind === "claude" ? `${mine.length} Max 20x` : planMix(mine)) +
        (unreadable.length ? `, ${unreadable.length} unreadable${unreadable.every((a) => a.updatedAt !== null) ? ` since ${fmt(Math.min(...unreadable.map((a) => a.updatedAt ?? now)))}` : ""}` : ""),
      dryWithResets: withResets,
      assumed: assumed.map((a) => a.label),
      assumedNote: assumedText(assumed, fmt),
      burnText,
      safeText,
      bandText,
      roomText,
      resetsText,
      dryText,
      line,
      ...(opts.forecast ? { forecast: burn === null || !ideal ? null : forecastOf(pool, burn, ideal, now, pooled) } : {}),
      ledger: ideal
        ? {
            ideal: bandHigh,
            binding: pace.until,
            credits: creditTable(pool, ideal.claims, run.claims, labelOf),
            creditGain: { atBurn: round2(creditGain(pool, burn ?? 0, now, pace.until)), atIdeal: round2(creditGain(pool, plan, now, pace.until)) },
            supply: round2(weeklySupply(pool)),
            budget: budget ? { ...budget, audPerHour: audPer === null ? null : round2(bandHigh * audPer) } : null,
          }
        : null,
    };
  });
  return { accounts, providers };
}

const capital = (s: string) => s.charAt(0).toUpperCase() + s.slice(1);
const round2 = (n: number) => Math.round(n * 100) / 100;

/** Every account's cap x size over a week's hours (pool-%/h): the burn the weekly windows alone supply. */
export const weeklySupply = (pool: PoolAccount[]) => pool.reduce((n, a) => n + cap() * a.size, 0) / (WEEK / HOUR);

/** Every credit the pool holds, soonest expiry first per account, with its claim in the ideal's run and at today's burn. */
function creditTable(pool: PoolAccount[], claims: Claim[], burnClaims: Claim[], labelOf: (id: string) => string): LedgerCredit[] {
  return pool.flatMap((a) =>
    [...a.credits].sort((x, y) => x - y).map((expires) => {
      const ideal = claims.find((c) => c.id === a.id && c.expires === expires);
      const burn = burnClaims.find((c) => c.id === a.id && c.expires === expires);
      return { account: a.id, label: labelOf(a.id), expires, at: ideal?.at ?? null, worth: round2(cap() * a.size), lapse: !ideal, atBurn: burn?.at ?? null };
    }),
  );
}

/** "3 days", "20 hours" */
const lead = (ms: number) => (ms >= 36 * HOUR ? `${Math.round(ms / DAY)} days` : hoursText(ms));

/** "Claude 1 Sun 16:30, once it maxes, 4 days before its week ends" for one claim; "now" within the next step. */
function claimText(kind: Account["kind"], c: Claim, label: string, now: number, fmt: (ms: number) => string) {
  const at = c.at <= now + STEP ? "now" : fmt(c.at);
  if (c.why === "expiring") return `${label} ${at}, just before it expires`;
  return !restartsWeek(kind) ? `${label} ${at}, once it maxes, ${lead(c.end - c.at)} before its week ends` : `${label} ${at}, once it maxes, ${lead(c.end - c.at)} early`;
}

/**
 * When to spend a reset credit at today's burn: the first claim the dry-date simulation makes (see drain), so the hint
 * and "runs dry, with resets used" always agree. Claude claims only when the pool would otherwise run dry, as early
 * as that helps (the top-up is lost if unused by that week's end); Codex claims as soon as an account with a credit is
 * maxed (its week restarts then, so earlier gains more).
 */
function hintFor(kind: Account["kind"], pool: PoolAccount[], run: ReturnType<typeof drain>, accounts: Account[], now: number, fmt: (ms: number) => string) {
  const credits = pool.flatMap((a) => a.credits);
  if (!credits.length) return "";
  // A claim only to beat an expiry gains little: the pool lasts without credits, so they go unused at this burn.
  const c = run.claims.find((x) => x.why !== "expiring");
  if (!c) return `At this burn the pool lasts without resets, so they go unused${!restartsWeek(kind) ? ` (use by ${useByText(Math.max(...credits))})` : ""}. The credits table shows when the ideal claims them.`;
  const label = accounts.find((x) => x.id === c.id)?.label ?? c.id;
  const text = claimText(kind, c, label, now, fmt);
  return !restartsWeek(kind) ? `Best reset: ${text}; lost if unused by ${fmt(c.end)}.` : `Best reset: ${text}; its week restarts then.`;
}

/** "Codex 3 assumed: fresh week since 00:19 (box login needs redoing)." */
const assumedText = (xs: Account[], fmt: (ms: number) => string) =>
  xs.map((a) => `${a.label} assumed at ${Math.round(a.week?.pct ?? 0)}% since ${fmt(a.assumed?.from ?? 0)}${a.assumed?.why ? ` (${a.assumed.why})` : ""}.`).join(" ");
/** "US$500 + US$200 + US$200 a month": one price per account, dearest first; a plan with no known price shows "US$?". */
export function spendText(accounts: Array<{ plan: string | null }>) {
  if (!accounts.length) return "";
  const prices = accounts.map((a) => planOf(a.plan)?.usd ?? null).sort((x, y) => (y ?? -1) - (x ?? -1));
  return `${prices.map((n) => (n === null ? "US$?" : `US$${n}`)).join(" + ")} a month`;
}
/** "3 Pro", "2 Pro + 1 Pro Max"; accounts with no plan (Claude) count as "accounts". */
export function planMix(accounts: Array<{ plan: string | null }>) {
  const by = new Map<string, number>();
  for (const a of accounts) {
    const name = a.plan === null ? (accounts.length === 1 ? "account" : "accounts") : planName(a.plan);
    by.set(name, (by.get(name) ?? 0) + 1);
  }
  return [...by].map(([name, n]) => `${n} ${name}`).join(" + ");
}

/**
 * The burn report from what the store holds, with each provider's forecast: Claude's extra spend in its burn, this
 * month's budget left in its ideal, and onExtra from the last hour's spend and `extraOn` (the sampler's last poll).
 * `stored`: samples oldest first, which may reach back WEEK_BACK (the report reads its last CHART_BACK; `week`, every
 * point from WEEK_BACK on, feeds the board's rates), and spend rows from monthStart plus each account's last row before it.
 * The Claude decision log is read only for time before the first sample.
 */
export function burnNow(
  stored: { samples: Sample[]; spend: SpendReading[] },
  usage: Usage,
  now: number,
  fmt: (ms: number) => string,
  claudeLog: (since: number) => WeeklyPoint[] = () => [],
  extraOn: (account: string) => boolean = () => false,
  sizes?: Map<string, Estimate | null>,
  dollars?: Estimate | null,
) {
  const since = now - CHART_BACK;
  const s = config().settings;
  const spend = stored.spend;
  const claude = new Set(usage.available ? usage.accounts.filter((a) => a.kind === "claude" && a.enrolled).map((a) => a.id) : []);
  // Extra spend counts in Claude's burn at the estimated US$ per 1%; with no estimate yet it cannot be turned into %.
  const perPct = dollars === undefined ? s["claude.usdPerPct"] : (dollars?.value ?? null);
  const extraPoints = (rows: SpendReading[]) => (perPct === null ? [] : spendPoints(rows, usdPerOf(s), perPct));
  const extra = extraPoints(spend.filter((r) => claude.has(r.account))).filter((p) => p.at >= since);
  const samples = stored.samples.filter((x) => x.at >= since);
  const firstClaude = samples.find((s) => s.kind === "claude")?.at ?? Infinity;
  const log = firstClaude > since + sampleEvery() ? claudeLog(since) : [];
  const resets = new Map<string, Array<{ at: number; left: number }>>();
  for (const x of samples) {
    if (x.resetsLeft === null) continue;
    const list = resets.get(x.accountId) ?? [];
    list.push({ at: x.at, left: x.resetsLeft });
    resets.set(x.accountId, list);
  }
  const points = [...weeklyPoints(samples, log), ...extra].sort((a, b) => a.at - b.at);
  // The board's 1 hour and 7 day rates and its 7 day series read further back: every sample and spend reading given from WEEK_BACK on.
  const weekFrom = now - WEEK_BACK;
  const weekExtra = extraPoints(spend.filter((r) => claude.has(r.account))).filter((p) => p.at >= weekFrom && p.at < since);
  const older = weeklyPoints(stored.samples.filter((x) => x.at >= weekFrom && x.at < since), []);
  // The board's rates read `week` too, so it is sized by today's estimates as burnReport sizes `points`.
  const plans = new Map(usage.available ? usage.accounts.map((a) => [a.id, a.plan] as const) : []);
  const resize = (p: WeeklyPoint): WeeklyPoint => {
    const plan = plans.get(p.accountId);
    if (!sizes || plan === undefined || plan === null || plan === "pro") return p;
    return { ...p, size: sizes.get(plan)?.value ?? 1 };
  };
  const week = [...older, ...weekExtra, ...points].sort((a, b) => a.at - b.at).map(resize);
  const claudeSpend = spend.filter((r) => claude.has(r.account));
  return { ...burnReport(usage, points, now, fmt, { resets, budget: budgetOf(claudeSpend, now, s), forecast: true, extraOn, extraAudPerHour: extraAudPerHour(claudeSpend, now, s), ...(sizes ? { sizes } : {}), ...(dollars !== undefined ? { usdPerPct: dollars } : {}) }), week };
}
