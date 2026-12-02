// Test helpers for the synthetic 18 Oct 2026 fixture (synthetic-2026-10-18.json, 17:04 Sydney; invented accounts and
// figures in a live board's shape): its accounts as burn.ts reads them
// (Usage, PoolAccount) and its spend rows as the sampler reads them back from core (sampler.ts fromUsd).
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { sizeOf, type PoolAccount } from "../burn";
import type { Estimate } from "../estimate";
import { fromUsd } from "../sampler";
import type { SpendUsd } from "../store";
import { STALE_AFTER, type Account, type Usage } from "../usage";

type FxAccount = { id: string; kind: Account["kind"]; label: string; plan: string | null; pct: number; resetsAt: number; updatedAt: number; enrolled: boolean; active: boolean; paid: boolean; credits: number[] };
type Fixture = { now: number; accounts: FxAccount[]; extraOn: string[]; spend: SpendUsd[] };

export const fx = JSON.parse(readFileSync(join(dirname(fileURLToPath(import.meta.url)), "synthetic-2026-10-18.json"), "utf8")) as Fixture;
export const now = fx.now;
const HOUR = 3_600_000;
/** 1 Nov 2026 00:00 Sydney: October's end, when the budget refills. */
export const monthEnd = 1793451600000;
/** Sydney wall time "11-15 16:59" (AEDT, +11, all of the fixture's span). */
export const syd = (ms: number | null) => (ms === null ? null : new Date(ms + 11 * HOUR).toISOString().slice(5, 16).replace("T", " "));

/** The fixture's accounts as Control reports them; Codex credits are the plan's expiries, Claude has none. */
export const usage = {
  available: true as const,
  accounts: fx.accounts.map((a) => ({
    id: a.id,
    kind: a.kind,
    label: a.label,
    who: null,
    active: a.active,
    paid: a.paid,
    enrolled: a.enrolled,
    plan: a.plan,
    resetCredits: a.credits,
    fiveHour: null,
    week: { pct: a.pct, resetsAt: a.resetsAt, resetPassed: false },
    updatedAt: a.updatedAt,
    stale: now - a.updatedAt > STALE_AFTER,
  })),
} satisfies Usage;

/**
 * The fixture's plan sizes, given as if estimate.ts planSizes had measured them, so the fixture's figures stay
 * fixed. A test stand-in only: live sizes are measured each check.
 */
export const fxSizes = new Map<string, Estimate | null>([["promax", { value: 1.5, days: 5, windows: 20 }]]);
const fxSize = (a: { plan: string | null }) => (a.plan === null ? undefined : fxSizes.get(a.plan)?.value) ?? sizeOf(a);

/** One provider's pool as burn.ts builds it, sized by fxSizes. */
export const poolOf = (kind: Account["kind"]): PoolAccount[] =>
  fx.accounts.filter((a) => a.kind === kind).map((a) => ({ id: a.id, kind: a.kind, pct: a.pct, resetsAt: a.resetsAt, size: fxSize(a), credits: a.credits }));

/** The spend rows as readSpend returns them: stored US$ in burn.ts's shape, extra usage on per the last poll. */
export const spendRows = fx.spend.map((r) => ({ ...fromUsd(r), enabled: fx.extraOn.includes(r.account) }));
