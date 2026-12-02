// The pace report rows the board reads (`paceReports.get`, layer 9). The fields are the ones the board shows, named
// as in runner/src/pace/burn.ts ProviderBurn / AccountBurn, five-hour.ts Outlook and doctor.ts DoctorRow. The board
// keeps its own copy (web/tsconfig.json does not compile runner code); web/server/paceSeam.test.ts feeds real sampler
// output through `paceRows` so a drift fails there.

export type PaceKind = "claude" | "codex";
export type PaceState = "on pace" | "under" | "over" | "stale" | "maxed";

export type PaceAccount = {
  id: string;
  label: string;
  inPool: boolean;
  /** Why it is left out of the pool, in a few words; null when it is in. */
  leftOut: string | null;
  pct: number | null;
  /** % just before its next reset at today's burn. */
  projected: number | null;
  resetsAt: number | null;
  track: Array<{ at: number; pct: number }>;
  /** Control's paid fallback account (runner AccountBurn.paid); false when missing. Information only: the $ badge reads PaceReport.onExtra. */
  paid: boolean;
  /** The account Control is draining now (AccountBurn.active); false when missing. */
  active: boolean;
};

/** One point of the 24h burn chart: %/h over a rolling window ending at `at`; null where readings are too thin. */
export type PaceRatePoint = { at: number; rate: number | null };

/**
 * Room left (full-account %, all accounts) as the runner simulates it: at today's 24h burn and at the ideal, for 14
 * days or on to the ideal's horizon (Codex's last credit expiry, Claude's month end; burn.ts forecastEnd). `extra`: stretches spent on extra usage; `dry`: stretches with no room; `resets`: weekly resets (all
 * three at today's burn); `credits`: the reset credit claims the ideal makes.
 */
export type PaceForecast = {
  atBurn: Array<{ at: number; room: number }>;
  atIdeal: Array<{ at: number; room: number }>;
  extra: Array<{ from: number; to: number }>;
  dry: Array<{ from: number; to: number }>;
  resets: number[];
  credits: number[];
};

export type PaceOutlook = {
  room: number;
  withRoom: number;
  pool: number;
  rate: number | null;
  emptyAt: number | null;
  nextReset: number | null;
  warn: boolean;
};

export type PaceReport = {
  kind: PaceKind;
  name: string;
  state: PaceState;
  pool: number;
  burn: number | null;
  measured: boolean;
  /** Steady supply: the highest steady rate the pool carries to the ledger's horizon. Information, not a cap. */
  safe: number;
  /** The band: under bandLow wastes included weekly limits; over bandHigh (the ideal) burns past what is there. */
  bandLow: number;
  bandHigh: number;
  /** True only while Claude's extra usage is being spent (the $ badge); false for Codex and when missing. */
  onExtra: boolean;
  /** A$ of extra usage spent over the last hour; 0 when flat, for Codex and when missing. */
  extraAudPerHour: number;
  roomLeft: number;
  resetsLeft: number;
  resetsUnknown: number;
  useBy: number | null;
  dryAt: number | null;
  line: string;
  accounts: PaceAccount[];
  fiveHour: PaceOutlook | null;
  // The usage pill's pop-out. Optional in the stored report until the runner writes them; null or empty when missing.
  /** Burn over the last hour, 24 hours, 3 days and 7 days, same unit as `burn`, each with the hours it covers. */
  rates: { now: PaceRate | null; d1: PaceRate | null; d3: PaceRate | null; d7: PaceRate | null } | null;
  /** The last 24 hours of burn, oldest first. */
  series: PaceRatePoint[];
  /** The last 7 days of burn, hourly, oldest first; empty in reports from before it. */
  series7d: PaceRatePoint[];
  forecast: PaceForecast | null;
  /** The capacity ledger (runner burn.ts ProviderLedger); null in reports from before it, or with no pool. */
  ledger: PaceLedger | null;
  /** What Pace measured rather than assumed (runner sampler.ts estimatesNow); null in reports from before it. */
  estimates: PaceEstimates | null;
  /** Burn: "Now" estimated from the 5-hour meter (engine now-estimate.ts); null or missing reads the weekly 1h. */
  nowEst?: number | null;
};

/**
 * Codex's plan sizes in Pro accounts and Claude's US$ per 1% on extra usage, each re-estimated every check from what
 * the box saw, with its basis: "estimated from 3 days" or "estimating". A null value is never filled with a guess.
 */
export type PaceEstimates = {
  sizes: Array<{ plan: string; size: number | null; basis: string }>;
  usdPerPct: { value: number | null; basis: string } | null;
};

/** A burn rate (%/h) and the hours of readings it covers (fewer than its span while history is short). */
/**
 * Burn: `coverage` (1 to 99) marks a partial window (engine fixed-windows.ts): the use observed over the full span, so
 * a lower bound, shown "≥". Missing on complete rates and on reports from before it.
 */
export type PaceRate = { rate: number; hours: number; belowResolution?: boolean; coverage?: number };

/**
 * Claude's extra-usage budget this month, in A$ (runner spend.ts Budget): the monthly budget, spent and left, the
 * month's end, and the extra-usage cost per hour at the ideal pace (the ideal %/h x A$ per %); null while A$ per % is
 * still estimating.
 */
export type PaceBudget = { budgetAud: number; spentAud: number; leftAud: number; by: number; audPerHour: number | null };

/**
 * The runner's capacity ledger (runner/src/pace/burn.ts ProviderLedger): the ideal pace, held constant from now, and
 * when it is judged to (Claude's month end, Codex's last credit expiry), each reset credit with its claim in the
 * ideal's run, and Claude's budget.
 */
export type PaceLedger = {
  ideal: number;
  binding: number | null;
  budget: PaceBudget | null;
  /** `at`: the ideal's claim (null: it lapses); `atBurn`: today's burn's (null: it lapses, or a report from before it). */
  credits: Array<{ account: string; label: string; expires: number; at: number | null; worth: number; lapse: boolean; atBurn: number | null }>;
  /**
   * What the credits add at today's burn and at the ideal: pool-% burned with them less without (runner burn.ts
   * creditGain). Null in reports from before it.
   */
  creditGain: { atBurn: number; atIdeal: number } | null;
  /** Weekly supply (pool-%/h): every account's cap over a week's hours. Null in reports from before it. */
  supply: number | null;
};

/** runner/src/pace/doctor.ts: one row per account Control reads. */
export type DoctorRow = {
  id: string;
  label: string;
  kind: PaceKind;
  fresh: boolean;
  lastSeen: number | null;
  weekPct: number | null;
  active: boolean;
  plan: string | null;
};

export type PaceRow = { kind: PaceKind; computedAt: number; report: PaceReport; doctor: DoctorRow[] };
