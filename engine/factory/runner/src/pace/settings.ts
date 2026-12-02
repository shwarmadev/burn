// The settings the ported pace maths reads, as the old factory's src/settings.ts config() served them, so the ported
// bodies (config().settings[...], config().plans) stay unchanged. Values copied on 15 Oct from the old factory's live
// settings mirror (written 11 Oct by its sync from the stored settings rows).
// The changes: the release zone follows the factory's zone (config.zone) instead of a stored offset, and the zone's name
// and the monthly budget are the build profile's (factory/profile.d.ts).
import { config as factory, legacyConfig } from "../../../factory.config";
import { TOKEN_PRICES } from "../../../shared/models";

export const ZONE = factory.zone;
/** The sampler's pace settings (factory.config.ts legacyConfig.pace). */
export const PACE = legacyConfig.pace;

/** Hours from UTC of `zone` at `at`, e.g. 11 for an AEDT zone in October. */
export function zoneOffsetHours(zone: string, at: number): number {
  const parts = new Intl.DateTimeFormat("en-US", { timeZone: zone, timeZoneName: "longOffset" }).formatToParts(at);
  const m = /GMT([+-])(\d{2}):(\d{2})/.exec(parts.find((p) => p.type === "timeZoneName")?.value ?? "");
  return m ? (m[1] === "-" ? -1 : 1) * (Number(m[2]) + Number(m[3]) / 60) : 0;
}

export type ResetRule = "keep-week-end" | "restart-week";

export type Settings = {
  "release.utcOffsetHours": number;
  "release.zoneName": string;
  "burn.sampleEveryMin": number;
  "burn.capPct": number;
  "burn.targetLowPct": number;
  "burn.overBy": number;
  "burn.claude.resetRule": ResetRule;
  "burn.codex.resetRule": ResetRule;
  /** Claude's extra-usage budget a month, in A$. The ideal spends all of it by the month's end. */
  "spend.budgetAud": number;
  /** US$ per A$. Spend is stored in US$ (core spend.usedUsd) and read back in A$ by dividing by this same number. */
  "spend.usdPerAud": number;
  /**
   * The old engine's US$ of extra usage per 1% of a full account. Only callers that pass no estimate read it: the
   * old-engine parity run and burn-rate.ts rateViews (tests only). The sampler, the board and run costs use the
   * estimate (estimate.ts workPerPct) and never this.
   */
  "claude.usdPerPct": number;
};

const SETTINGS: Settings = {
  "release.utcOffsetHours": zoneOffsetHours(ZONE, Date.now()),
  "release.zoneName": BURN_PROFILE_ZONE_LABEL,
  "burn.sampleEveryMin": 5,
  // Each account is spent to 95%, never 100 (the cap is kept).
  "burn.capPct": legacyConfig.pace.cap,
  // No longer read here (the band is the ledger's, burn.ts); the old engine's copy in parity.test.ts still reads it.
  "burn.targetLowPct": legacyConfig.pace.targetLow,
  "burn.overBy": 1.1,
  "burn.claude.resetRule": "keep-week-end",
  // Claiming a Codex credit sets the account to 0% and starts a new 7-day week from the claim.
  "burn.codex.resetRule": "restart-week",
  // A$ a month, counted per calendar month in the release zone (the API does not expose the billing period).
  "spend.budgetAud": BURN_PROFILE_BUDGET_AUD,
  "spend.usdPerAud": 0.66,
  "claude.usdPerPct": 23.6,
};

/**
 * A plan's row. `size` is in Pro accounts and set only where it is known by definition (Pro is the unit); every other
 * plan's size is measured each check from history (estimate.ts planSizes), never seeded.
 */
export type BurnPlan = { provider: "claude" | "codex"; plan: string; name: string; size: number | null; usd: number | null };

/** The Codex plans: Pro is the unit; Pro Lite and Pro Max are measured (estimate.ts), counted as 1 Pro until they are. */
export const BURN_PLANS: BurnPlan[] = [
  { provider: "codex", plan: "pro", name: "Pro", size: 1, usd: 200 },
  { provider: "codex", plan: "prolite", name: "Pro Lite", size: null, usd: null },
  { provider: "codex", plan: "promax", name: "Pro Max", size: null, usd: 500 },
];

const CONFIG = { settings: SETTINGS, plans: BURN_PLANS };

/** The settings now. The old factory re-read a mirror file; here they are constants. */
export const config = () => CONFIG;

/** API list prices, US$ per million tokens. `cacheWrite`: Claude's 5-minute cache write (Codex has none). */
export type ApiPrice = { model: string; input: number; output: number; cacheRead: number; cacheWrite: number };

/**
 * What token-logs.ts prices logged use at (the work signal for the pace estimators, estimate.ts) (Anthropic list prices, 16 Oct; Codex from shared/models.ts). `model` matches as a prefix
 * of the logged model id (claude-opus-5-5-20260901 hits claude-opus-5-5), longest first; unknown models are left out.
 */
export const API_PRICES: ApiPrice[] = [
  { model: "claude-opus-5-5", input: 4, output: 20, cacheRead: 0.2, cacheWrite: 5 },
  { model: "claude-opus-5", input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25 },
  { model: "claude-opus-4", input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25 },
  { model: "claude-sonnet-5-5", input: 2, output: 10, cacheRead: 0.2, cacheWrite: 2.5 },
  { model: "claude-sonnet-5", input: 2, output: 10, cacheRead: 0.2, cacheWrite: 2.5 },
  { model: "claude-sonnet-4-6", input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75 },
  { model: "claude-haiku-5-5", input: 0.1, output: 0.5, cacheRead: 0.01, cacheWrite: 0.125 },
  { model: "claude-haiku-4-5", input: 1, output: 5, cacheRead: 0.1, cacheWrite: 1.25 },
  { model: "claude-fable-5", input: 10, output: 50, cacheRead: 0.25, cacheWrite: 12.5 },
  // Codex models: the run-cost list (shared/models.ts TOKEN_PRICES), so runs and the burn price tokens the same way.
  ...Object.entries(TOKEN_PRICES).flatMap(([model, p]) => (p ? [{ model, input: p.inPerM, output: p.outPerM, cacheRead: p.cachedPerM, cacheWrite: 0 }] : [])),
];

/** The price for a logged model id, or null when it is not listed. */
export function apiPrice(model: string): ApiPrice | null {
  let best: ApiPrice | null = null;
  for (const p of API_PRICES) if (model.startsWith(p.model) && p.model.length > (best?.model.length ?? 0)) best = p;
  return best;
}

/** The release zone's midnight starting day `day` of month `month` (0-based, may overflow) of `year`, at that instant's offset. */
export function zoneMidnight(year: number, month: number, day = 1): number {
  const wall = Date.UTC(year, month, day);
  // Twice: the offset is the one at the midnight itself, which may differ from the guess's across a DST change.
  const guess = wall - zoneOffsetHours(ZONE, wall) * 3_600_000;
  return wall - zoneOffsetHours(ZONE, guess) * 3_600_000;
}
