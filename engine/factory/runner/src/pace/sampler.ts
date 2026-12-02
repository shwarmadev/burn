// The pace sampler on the runner's independent timer (layer 9). Every config.pace.sampleMs: read Control's usage files,
// store one sample per account, recompute each provider's burn report from the last two days and store it with the
// doctor rows. A stale account raises one runner decide card (cards.raise) and the card closes when the account reads
// fresh again (cards.done); the open card id rides on the stored doctor row, so a restart neither loses nor repeats it.
// Prunes samples older than config.pace.keepMs once a day.
// Every CREDIT_POLL_MS it also checks each enrolled Claude account with Anthropic (pollCredits, credits.ts
// pollClaudeCredits in production): reset credits and Anthropic's weekly % stay in memory for the reports, and the
// month's extra spend goes to core in US$ (store.spend), at most one reading per account per hour, so a month of one
// account's readings fits in one spend.range. Claude's burn and budget read this month's spend back. An account whose
// token is missing or expired reads stale in the doctor. A failed poll is logged and the sample goes on.
// For the board's usage pill each report also carries the 1 hour, 24 hour, 3 day and 7 day rates, the last 24 hours of
// burn and a room forecast of 14 days or more (burn-rate.ts boardFields, burn.ts forecastOf), and the capacity ledger (burn.ts
// burnReport: the ideal, its binding deadline, the credits table and Claude's A$ budget). The samples older than the
// two days are read once an hour (olderSamples), so the 7 day rate costs one wide read an hour, not one every sample.
import { burnNow, CHART_BACK, planName, sampleRows, WEEK_BACK, type Sample } from "./burn";
import { boardFields, firstReadings } from "./burn-rate";
import { withCredits, type CreditState } from "./credits";
import { basisText, planSizes, sizeBasisText, workPerPct, type Estimate, type Reading, type SpendTotal } from "./estimate";
import { calibrationRow, doctor, doctorCards, doctorKey } from "./doctor";
import { fiveHourNow, gapsFromSamples } from "./five-hour";
import { when, zoneToday } from "./fmt";
import { config } from "./settings";
import { monthStart, usdPerOf, type SpendReading } from "./spend";
import type { PaceStore, SpendUsd } from "./store";
import { LOG_SPAN, type TokenUse } from "./token-logs";
import { readClaudeWeekly, readDecisions, readUsage, type Account, type Usage } from "./usage";

/** Core's cards.raise (a runner decide card about nothing, answers go to the floor) and cards.done for the doctor. */
/** `onceKey`: a raise with a key already used returns that card instead of a second one (convex cards.raise). */
export type DoctorCards = { raise: (card: { q: string; pick: string; onceKey?: string }) => Promise<string>; done: (cardId: string) => Promise<void> };

export type SamplerDeps = {
  store: PaceStore;
  fcDir: string;
  codexHome: string;
  sampleMs: number;
  keepMs: number;
  cards?: DoctorCards;
  /** Checks the given Claude accounts once (pollClaudeCredits with the vault, fetch and the CLI keychain bound). Left out, no spend. */
  pollCredits?: (known: Map<string, CreditState>, accountIds: string[], now: number) => Promise<{ credits: Map<string, CreditState>; spend: SpendReading[] }>;
  log?: (kind: string, data: Record<string, unknown>) => Promise<void>;
  /** The Factory's runs' summed weekPct per provider since `from` (core runs.weekPctSince). Left out, no calibration row. */
  factoryWeekPct?: (from: number) => Promise<Record<Account["kind"], number> & { capped: boolean; covered: boolean }>;
  /** The server's logged work per provider over the last LOG_SPAN (token-logs.ts). The estimators' work signal; left out, every estimate reads estimating. */
  readTokens?: (now: number) => Record<Account["kind"], TokenUse[]>;
};

const KINDS: Account["kind"][] = ["claude", "codex"];
const DAY = 86_400_000;
const HOUR = 3_600_000;
/** How often the sampler checks Claude accounts with Anthropic (credits and extra spend). */
export const CREDIT_POLL_MS = 30 * 60_000;
/** Spend is read back from this long before the month starts, so each account's last reading before it is the baseline. */
const BASELINE_BACK = 6 * HOUR;

/** credits.ts poll errors that mean no working token (never the token itself), as plain card words. */
const TOKEN_PROBLEMS: Record<string, string> = {
  "no vault file": "no saved login",
  "no access token": "no saved login",
  "token expired; not refreshed": "its saved login expired",
  "HTTP 401": "its login was refused",
};

/**
 * A poll reading in US$ for core (core stores spend in US$); null for a currency with no rate. spend.ts budgetOf
 * reads it back to A$ by dividing by the same usdPerAud, so A$ in is A$ out.
 */
export function toUsd(r: SpendReading, usdPer: (currency: string) => number | null): SpendUsd | null {
  const rate = usdPer(r.currency);
  if (rate === null) return null;
  const usd = (minor: number) => Math.round(((minor / 10 ** r.decimals) * rate) * 100) / 100;
  return { account: r.account, at: r.at, usedUsd: usd(r.usedMinor), ...(r.limitMinor === null ? {} : { limitUsd: usd(r.limitMinor) }) };
}

/** A stored US$ reading in the shape burn.ts reads (cents, USD). */
export const fromUsd = (r: SpendUsd): SpendReading => ({
  account: r.account,
  hour: Math.floor(r.at / HOUR) * HOUR,
  at: r.at,
  usedMinor: Math.round(r.usedUsd * 100),
  peakMinor: null,
  limitMinor: r.limitUsd === undefined ? null : Math.round(r.limitUsd * 100),
  currency: "USD",
  decimals: 2,
  enabled: true,
});

export function createSampler(deps: SamplerDeps) {
  let lastSample = 0;
  let lastPrune = 0;
  let lastCalibration = -Infinity;
  let lastPoll = Number.NEGATIVE_INFINITY;
  const known = new Map<string, CreditState>();
  const tokenProblems = new Map<string, string>();
  const putHour = new Map<string, number>(); // account -> the hour of its last stored spend reading
  // account -> extra usage on, per Anthropic's latest live reading. Stored spend rows do not keep the flag.
  const extraOn = new Map<string, boolean>();
  let older: { at: number; samples: Sample[] } | null = null;
  // Accounts whose first reading in the 7 day window is logged (pace.firstReadings), once per process, so a short 7 day
  // rate can be explained.
  const firstsLogged = new Set<string>();

  /** Samples from WEEK_BACK to CHART_BACK ago, read at most once an hour (an hour's overlap so no reading is missed). */
  async function olderSamples(now: number) {
    if (!older || now - older.at >= HOUR) older = { at: now, samples: await deps.store.samples.range({ from: now - WEEK_BACK, to: now - CHART_BACK + HOUR }) };
    return older.samples.filter((x) => x.at >= now - WEEK_BACK && x.at < now - CHART_BACK);
  }

  /** Checks Claude accounts with Anthropic when due; stores spend hourly. Failures are logged, never thrown. */
  async function pollCredits(claudeIds: string[], now: number) {
    if (!deps.pollCredits || !claudeIds.length || now - lastPoll < CREDIT_POLL_MS) return;
    lastPoll = now;
    try {
      const got = await deps.pollCredits(known, claudeIds, now);
      tokenProblems.clear();
      for (const [id, state] of got.credits) {
        known.set(id, state);
        const problem = state.error === null ? undefined : TOKEN_PROBLEMS[state.error];
        if (problem) tokenProblems.set(id, problem);
      }
      for (const id of claudeIds) extraOn.set(id, got.spend.filter((r) => r.account === id).sort((a, b) => b.at - a.at)[0]?.enabled ?? false);
      const usdPer = usdPerOf(config().settings);
      for (const r of got.spend) {
        const hour = Math.floor(r.at / HOUR);
        const row = toUsd(r, usdPer);
        if (!row || putHour.get(r.account) === hour) continue;
        await deps.store.spend.put(row);
        putHour.set(r.account, hour);
      }
    } catch (err) {
      // credits.ts never puts a token in an error; cut anyway.
      await deps.log?.("pace.creditsFailed", { error: err instanceof Error ? err.message.slice(0, 200) : "poll failed" });
    }
  }

  /** This month's spend readings (plus each account's baseline before it) and the 7 day rate's, oldest first. */
  async function readSpend(claudeIds: string[], now: number) {
    if (!deps.pollCredits) return [];
    const from = Math.min(now - WEEK_BACK, monthStart(now)) - BASELINE_BACK;
    const rows = (await Promise.all(claudeIds.map((account) => deps.store.spend.range({ account, from })))).flat();
    // Stored rows do not keep the extra-usage flag; the latest live poll's stands for each account's rows.
    return rows.map((r) => ({ ...fromUsd(r), enabled: extraOn.get(r.account) ?? true })).sort((a, b) => a.at - b.at);
  }

  /**
   * The calibration rows (doctor.ts calibrationRow): the Factory's 7 day weekPct against each pool's measured 7 day rise,
   * at this check's estimated run rate (`rates`, estimate.ts workPerPct).
   * Read at most once an hour (a week of runs is a big read); between reads, after a failed read, or with no 7 day rate
   * yet (under a full week covered), the last stored row carries on, so its open card is neither closed nor raised again. No rows until a full
   * week of runs carries weekPct (`covered`), or when the read was capped: either would undercount and raise a false card.
   */
  async function calibration(fields: Map<Account["kind"], ReturnType<typeof boardFields>>, rates: Record<Account["kind"], Estimate | null>, now: number) {
    if (!deps.factoryWeekPct) return [];
    const last = (await deps.store.paceReports.get()).flatMap((r) => r.doctor.filter((d) => d.calibration));
    if (now - lastCalibration < HOUR) return last;
    let read: Awaited<ReturnType<NonNullable<typeof deps.factoryWeekPct>>>;
    try {
      read = await deps.factoryWeekPct(now - 7 * DAY);
    } catch (err) {
      await deps.log?.("pace.calibrationFailed", { error: err instanceof Error ? err.message.slice(0, 300) : String(err).slice(0, 300) });
      return last;
    }
    lastCalibration = now;
    if (!read.covered || read.capped) return [];
    return KINDS.flatMap((kind) => {
      const d7 = fields.get(kind)?.rates.d7;
      const rate = rates[kind];
      if (!d7 || d7.hours < 168 || !rate) return last.filter((d) => d.id === `calibration:${kind}`);
      const row = calibrationRow(kind, read[kind], d7.rate * 168, rate.value, now);
      return row ? [row] : [];
    });
  }

  /** Raises and closes doctor cards; returns the rows with each account's open card id. Failures retry next sample. */
  async function withDoctorCards(rows: ReturnType<typeof doctor>, now: number) {
    const { cards } = deps;
    if (!cards) return rows;
    const open = (await deps.store.paceReports.get()).flatMap((r) => r.doctor.flatMap((d) => (d.cardId ? [{ cardId: d.cardId, key: doctorKey(d.id) }] : [])));
    const ids = new Map(open.map((c) => [c.key, c.cardId]));
    const fail = (err: unknown, what: Record<string, unknown>) =>
      deps.log?.("pace.doctorCardFailed", { ...what, error: err instanceof Error ? err.message.slice(0, 300) : String(err).slice(0, 300) });
    const plan = doctorCards(rows, open, now);
    for (const d of plan.done) {
      try {
        await cards.done(d.cardId);
        for (const [k, v] of ids) if (v === d.cardId) ids.delete(k);
      } catch (err) {
        await fail(err, { cardId: d.cardId });
      }
    }
    for (const r of plan.raise) {
      try {
        ids.set(r.key, await cards.raise({ q: r.q, pick: r.pick }));
      } catch (err) {
        await fail(err, { key: r.key });
      }
    }
    return rows.map((row) => {
      const cardId = ids.get(doctorKey(row.id));
      return cardId ? { ...row, cardId } : row;
    });
  }

  return {
    /** Whether the Claude account had extra usage on at the last credits poll. False before the first poll. */
    extraUsageOn: (account: string) => extraOn.get(account) ?? false,
    /** The Claude accounts with extra usage on at the last poll: the snapshot a merge child bills by (wire/merge.ts). */
    extraOnAccounts: () => [...extraOn].filter(([, on]) => on).map(([id]) => id),
    /** Samples when one is due. Returns what it did, for the runner's pace log line. */
    async maybeSample(now: number): Promise<{ sampled: number; why?: string } | null> {
      if (now - lastSample < deps.sampleMs) return null;
      lastSample = now;
      const read = readUsage(deps.fcDir, now, readDecisions(deps.fcDir)?.active ?? null);
      if (!read.available) return { sampled: 0, why: read.why };
      const claudeIds = read.accounts.filter((a) => a.kind === "claude" && a.enrolled).map((a) => a.id);
      await pollCredits(claudeIds, now);
      const usage = withCredits(read, known, deps.codexHome, now);
      const rows = sampleRows(usage, now);
      await deps.store.samples.put(rows);

      const samples: Sample[] = await deps.store.samples.range({ from: now - CHART_BACK, to: now + 1 });
      // As the old engine (box-routes.ts): Claude's time before the first sample comes from the decision log.
      const spend = await readSpend(claudeIds, now);
      const week = await olderSamples(now);
      const fmt = (ms: number) => when(ms, now);
      const est = estimatesNow(usage, [...week, ...samples], spend, deps.readTokens?.(now) ?? { claude: [], codex: [] }, now);
      const report = burnNow(
        { samples: [...week, ...samples], spend },
        usage,
        now,
        fmt,
        (since) => readClaudeWeekly(deps.fcDir, since),
        (id) => extraOn.get(id) === true,
        est.sizes,
        est.usdPerPct,
      );
      const firsts = [...firstReadings(report.week)].filter(([id]) => !firstsLogged.has(id));
      if (firsts.length) {
        for (const [id] of firsts) firstsLogged.add(id);
        await deps.log?.("pace.firstReadings", Object.fromEntries(firsts));
      }
      const fiveHour = fiveHourNow(KINDS.flatMap((k) => gapsFromSamples(samples, k)), usage, samples, now, zoneToday(now));
      const fields = new Map(
        KINDS.flatMap((kind) => {
          const provider = report.providers.find((p) => p.kind === kind);
          return provider ? [[kind, boardFields(provider, report.accounts, report.week, now)] as const] : [];
        }),
      );
      const doc = await withDoctorCards([...doctor(usage, now, tokenProblems), ...(await calibration(fields, est.workPerPct, now))], now);
      for (const kind of KINDS) {
        const provider = report.providers.find((p) => p.kind === kind);
        if (!provider) continue;
        await deps.store.paceReports.put({
          kind,
          computedAt: now,
          // Per-account history (every decision log line) would pass core's 64000 character report limit; the board
          // draws only `track`, so it stays out of the stored report.
          report: {
            ...provider,
            accounts: report.accounts.filter((a) => a.kind === kind).map(({ history: _history, ...a }) => a),
            fiveHour: fiveHour.find((f) => f.kind === kind)?.outlook ?? null,
            ...fields.get(kind),
            estimates: est.board(kind),
          },
          doctor: doc.filter((d) => d.kind === kind),
          spend: [],
        });
      }
      if (now - lastPrune >= DAY) {
        lastPrune = now;
        await deps.store.samples.prune(now - deps.keepMs);
      }
      return { sampled: rows.length };
    },
  };
}

/**
 * What the board shows for one provider's estimates: Codex's plan sizes, Claude's US$ per 1% on extra usage (null for
 * Codex), and the US$ per 1% of one account's week runs are priced at (runCost.ts reads it back; left out by older
 * reports). Claude's two are one estimate (estimate.ts workPerPct): extra usage is billed at API prices.
 */
export type BoardEstimates = {
  sizes: Array<{ plan: string; size: number | null; basis: string }>;
  usdPerPct: { value: number | null; basis: string } | null;
  runUsdPerPct?: { value: number | null; basis: string };
};

/**
 * This check's estimates (estimate.ts) from the samples, Claude's spend rows and the logged work: each plan's size and
 * each provider's US$ per 1% of one account's week (workPerPct), which prices runs and, for Claude, extra usage.
 * `board(kind)`: what the board shows for a provider, each with its basis.
 */
export function estimatesNow(usage: Usage, samples: Sample[], spend: SpendReading[], uses: Record<Account["kind"], TokenUse[]>, now: number) {
  const accounts = usage.available ? usage.accounts.filter((a) => a.enrolled) : [];
  const readingsOf = (kind: Account["kind"]): Reading[] =>
    samples.filter((x) => x.kind === kind && x.weekPct !== null).map((x) => ({ at: x.at, accountId: x.accountId, pct: x.weekPct ?? 0 }));
  const sizes = planSizes(accounts.filter((a) => a.kind === "codex"), readingsOf("codex"), uses.codex, now, LOG_SPAN);
  const usdPer = usdPerOf(config().settings);
  const totals: SpendTotal[] = spend.flatMap((r) => {
    const rate = usdPer(r.currency);
    return rate === null ? [] : [{ at: r.at, accountId: r.account, usd: (r.usedMinor / 10 ** r.decimals) * rate }];
  });
  const runRates: Record<Account["kind"], Estimate | null> = {
    claude: workPerPct(readingsOf("claude"), uses.claude, totals, now, LOG_SPAN),
    codex: workPerPct(readingsOf("codex"), uses.codex, [], now, LOG_SPAN),
  };
  const dollars = runRates.claude;
  return {
    sizes,
    usdPerPct: dollars,
    workPerPct: runRates,
    board: (kind: Account["kind"]): BoardEstimates => ({
      sizes:
        kind === "codex"
          ? [...sizes].map(([plan, e]) => ({ plan: planName(plan), size: e?.value ?? null, basis: sizeBasisText(e) }))
          : [],
      usdPerPct: kind === "claude" ? { value: dollars?.value ?? null, basis: basisText(dollars) } : null,
      runUsdPerPct: { value: runRates[kind]?.value ?? null, basis: basisText(runRates[kind]) },
    }),
  };
}
