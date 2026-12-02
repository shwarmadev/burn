// Burn's engine: Factory's pace sampler (engine/factory, from Factory, owned and edited by Burn) wired as
// runner/src/main.ts wires it, with Burn's host in place of Convex and the runner. Swift (Sources/BurnCore/Engine.swift)
// loads the bundle into JavaScriptCore and calls tick once a minute; the sampler keeps its own 5 minute cadence. It runs
// on the server (`burn sampler`), which never sleeps, as Factory's runner does; the laptop's app only shows its reports.
// Differences from Factory's wiring, each forced by Burn's rules:
// - Store: Burn's SQLite (store.ts), reports in memory. No doctor cards and no calibration rows: both are Factory's
//   runner cards and runs, which Burn does not have.
// - Credits: Control's vault, fetched by Swift on a session that never caches. Never refreshed. `live` (the
//   Claude CLI's keychain token, readLiveClaude) when the host has it: the server's, as Factory's runner reads it.
// - Token logs: the server's (own) and the laptop's (peer; tokens.ts), where Factory reads only the server's.
// - Control: the server's and the laptop's (peer.ts). Each account reads from whichever machine read it last, and
//   credits fall back to the laptop's check where the server's failed. Factory reads only the server's.
// - Each report also carries `nowEst`, "Now" estimated from the 5-hour meter plus extra spend (now-estimate.ts).
// - Each report's rates keep their fixed 1h, 24h, 3d or 7d window: Factory's where it is covered, else for 24h, 3d and 7d
//   the use observed in it as a lower bound with its `coverage`, else null (fixed-windows.ts). Now too.
// Reports come out as core stores them (core-convex.ts: each part through fitJson), for the board's paceRows.
import "./shims/globals";
import { pollClaudeCredits, tokenOf } from "../factory/runner/src/pace/credits";
import { fitJson } from "../factory/runner/src/pace/fitJson";
import { CREDIT_POLL_MS, createSampler, fromUsd, toUsd } from "../factory/runner/src/pace/sampler";
import { PACE, config } from "../factory/runner/src/pace/settings";
import { spendPoints, usdPerOf, type SpendReading } from "../factory/runner/src/pace/spend";
import type { PaceReportRow } from "../factory/runner/src/pace/store";
import { readUsage } from "../factory/runner/src/pace/usage";
import { host } from "./host";
import { hostFetch } from "./fetch";
import { LOOKBACK, fixedRates, type Rates } from "./fixed-windows";
import { RATIO_LOOKBACK, nowEstimate } from "./now-estimate";
import { mergeCache, mergeCredits, type PeerCredits, type PeerReadings } from "./peer";
import { overlays, readFileSync } from "./shims/fs";
import { join } from "./shims/path";
import { hostStore } from "./store";
import { applyTail, awayUpTo, createMinutes, keepSpan, mergeTokens, minutesSince, type Minutes } from "./tokens";

/** One provider's report as core keeps it (convex paceReports.get): the board's paceRows reads this. */
export type Stored = { computedAt: number; report: string; doctor: string };
export type Reports = { claude: Stored | null; codex: Stored | null };

// credits.ts types `get` as fetch; hostFetch answers the part of a Response it reads (ok, status, json).
const get = hostFetch as unknown as typeof fetch;
const CACHES = { claude: "native-claude-cache.json", codex: "native-codex-cache.json" } as const;
/** How far back "Now"'s extra spend is read: spend is stored hourly, and the hour's rate needs the reading before it. */
const EXTRA_BACK = 3 * 60 * 60_000;

/** JSON text as a value, null when missing or unreadable (usage.ts readJson). */
const parsed = (text: string | null): unknown => {
  try {
    return text === null ? null : (JSON.parse(text) as unknown);
  } catch {
    return null;
  }
};

/**
 * readLiveClaude over the host: the Claude CLI's keychain token (Swift runs the same `security` read and cuts the item
 * to accessToken and expiresAt), parsed by Factory's own tokenOf. Null when the host has no keychain or it is unreadable.
 */
async function liveClaude() {
  const text = host().liveClaude?.() ?? null;
  return text === null ? null : tokenOf(parsed(text));
}

export function createEngine(o: { fcDir: string; codexHome: string }) {
  const store = hostStore();
  let own: Minutes | null = null;
  let peer: Minutes | null = null;
  let away = false;
  let readings: PeerReadings | null = null;
  const nowEst = new Map<PaceReportRow["kind"], number | null>();
  // Each report's rates over their fixed windows: complete, partial or null (fixed-windows.ts), as of its computedAt.
  const rates = new Map<PaceReportRow["kind"], Rates | null>();
  let read = false;
  // The sampler reads Control's caches with the peer's merged in (peer.ts mergeCache).
  for (const kind of ["claude", "codex"] as const) {
    overlays.set(join(o.fcDir, CACHES[kind]), (own) => {
      if (!readings) return own;
      const merged = mergeCache(parsed(own), readings[kind]);
      return merged === null || merged === undefined ? null : JSON.stringify(merged);
    });
  }
  const vault = join(o.fcDir, "credentials", "claude");
  const sampler = createSampler({
    store,
    fcDir: o.fcDir,
    codexHome: o.codexHome,
    sampleMs: PACE.sampleMs,
    keepMs: PACE.keepMs,
    log: async (kind, data) => host().log(kind, JSON.stringify(data)),
    pollCredits: async (known, ids, now) => mergeCredits(await pollClaudeCredits(known, vault, ids, now, get, liveClaude), known, readings?.credits ?? null, now),
    readTokens: (now) => mergeTokens(own, away ? awayUpTo(peer, now) : peer, now),
  });

  async function estimates(now: number) {
    const rows = await store.paceReports.get();
    const samples = await store.samples.range({ from: now - Math.max(RATIO_LOOKBACK, LOOKBACK), to: now + 1 });
    read = true;
    for (const row of rows) {
      const inPool = row.report.accounts.filter((a) => a.inPool);
      const pool = inPool.map((a) => a.id);
      const sizes = new Map(inPool.map((a) => [a.id, a.size]));
      const r = row.report.rates ?? { now: null, d1: null, d3: null, d7: null };
      rates.set(row.kind, fixedRates(r, samples.filter((s) => s.kind === row.kind && s.at <= row.computedAt), pool, row.computedAt, (id) => sizes.get(id) ?? 1));
      nowEst.set(row.kind, nowEstimate(samples.filter((s) => s.kind === row.kind), pool, now, row.kind === "claude" ? await extraPoints(row.report, now) : []));
    }
  }

  /**
   * Every enrolled Claude account's extra-usage spend as burn points, as burnNow adds them to Factory's rates: at the
   * report's estimated US$ per 1% (none while it has no estimate).
   */
  async function extraPoints(report: PaceReportRow["report"], now: number) {
    const perPct = report.estimates?.usdPerPct?.value ?? null;
    if (perPct === null) return [];
    const ids = report.accounts.filter((a) => a.kind === "claude" && a.enrolled).map((a) => a.id);
    const rows = (await Promise.all(ids.map((account) => store.spend.range({ account, from: now - EXTRA_BACK })))).flat();
    return spendPoints(rows.map(fromUsd), usdPerOf(config().settings), perPct);
  }

  return {
    /** This machine's token minutes (TokenReader.read), held for the next sample. */
    setOwn(json: string) {
      own = JSON.parse(json) as Minutes | null;
    },
    /**
     * Folds what the peer sent (`burn tokens --since since`, null when it has not read yet) into its held minutes,
     * dropping minutes past LOG_SPAN, and ends any away. Answers the held minutes' upTo: the next fetch asks from a
     * little before it.
     */
    addPeer(json: string, since: number): number | null {
      const tail = JSON.parse(json) as Minutes | null;
      if (tail) peer = keepSpan(applyTail(peer, tail, since));
      away = false;
      return peer?.upTo ?? null;
    },
    /** ssh could not reach the peer: it is asleep or away, so its minutes count as read up to now until it answers. */
    peerAway() {
      away = true;
    },
    /** What the peer's reader read of its Control (`burn readings`, peer.ts), used from the next sample on. */
    setPeer(json: string) {
      readings = JSON.parse(json) as PeerReadings | null;
    },
    /** Samples when due (every PACE.sampleMs); answers what it did and both providers' reports as core stores them. */
    async tick(now: number): Promise<string> {
      const did = await sampler.maybeSample(now);
      if (did?.sampled || !read) await estimates(now);
      const out: Reports = { claude: null, codex: null };
      const titles: Record<PaceReportRow["kind"], TitleRate | null> = { claude: null, codex: null };
      for (const row of await store.paceReports.get()) {
        const fixed = rates.get(row.kind) ?? null;
        out[row.kind] = { computedAt: row.computedAt, report: fitJson({ ...row.report, rates: fixed, nowEst: nowEst.get(row.kind) ?? null }), doctor: fitJson(row.doctor) };
        // The same choice as the page's Now (web/factory/web/src/pace/Chip.tsx): the estimate when there is one.
        const est = nowEst.get(row.kind) ?? null;
        titles[row.kind] = est === null ? (fixed?.now ?? null) : { rate: est, est: true };
      }
      return JSON.stringify({ did, reports: out, title: menuTitle(titles) });
    },
  };
}

type TitleRate = { rate: number; est?: boolean; belowResolution?: boolean; coverage?: number };

/** Rounded down, like the page's atLeast (web/factory/web/src/pace/format.ts), so a lower bound never reads high. */
const atLeast = (n: number) => `≥${(n < 0.1 ? n : Math.floor(n * 10 + 1e-9) / 10).toFixed(n > 0 && n < 0.1 ? 2 : 1)}`;

/**
 * The menu-bar title: each provider's Now (%/h), read as the page reads it: "C ≈2.4 X <1"; "?" until it has a rate. A
 * partial Now (fixed-windows.ts) reads "≥2.4 50%": at least the observed use, with the pool coverage behind it.
 */
export const menuTitle = (now: Record<PaceReportRow["kind"], TitleRate | null>) =>
  (["claude", "codex"] as const)
    .map((k) => {
      const r = now[k];
      const shown =
        r === null ? "?"
        : r.belowResolution ? "<1"
        : r.est ? `≈${r.rate.toFixed(1)}`
        : r.coverage != null ? `${atLeast(r.rate)} ${r.coverage}%`
        : r.rate.toFixed(1);
      return `${k === "claude" ? "C" : "X"} ${shown}`;
    })
    .join(" ");

/** The token reader for `burn sampler` (the server) and `burn reader` (the laptop): this machine's minutes, read incrementally. */
export function createTokens(o: { claudeDir: string; codexHome: string }) {
  const read = createMinutes(o.claudeDir, o.codexHome);
  let last: Minutes | null = null;
  return {
    read(now: number): string {
      last = read(now);
      return JSON.stringify(last);
    },
    /** The last read's minutes at or after `since` (what the server fetches from the laptop). */
    since(since: number): string {
      return JSON.stringify(last ? minutesSince(last, since) : null);
    },
  };
}

/**
 * The peer's side of peer.ts, run by `burn reader` on the laptop every minute: its Control caches as they are,
 * and every CREDIT_POLL_MS a credits check of its enrolled Claude accounts with its own logins (read in place, never
 * refreshed). No keychain read: the laptop never reads its keychain.
 */
export function createReadingsReader(o: { fcDir: string }) {
  let credits: PeerCredits | null = null;
  const vault = join(o.fcDir, "credentials", "claude");
  const cache = (kind: keyof typeof CACHES) => {
    try {
      return parsed(readFileSync(join(o.fcDir, CACHES[kind]), "utf8"));
    } catch {
      return null;
    }
  };
  return {
    /** readings.json (PeerReadings) as of `now`. */
    async read(now: number): Promise<string> {
      const usage = readUsage(o.fcDir, now);
      const ids = usage.available ? usage.accounts.filter((a) => a.kind === "claude" && a.enrolled).map((a) => a.id) : [];
      if (ids.length && (!credits || now - credits.at >= CREDIT_POLL_MS)) {
        const got = await pollClaudeCredits(new Map(), vault, ids, now, get);
        credits = { at: now, states: [...got.credits], spend: got.spend };
      }
      const out: PeerReadings = { at: now, claude: cache("claude"), codex: cache("codex"), credits };
      return JSON.stringify(out);
    },
  };
}

/** Old Burn's spend_history rows in US$ as the sampler stores them (sampler.ts toUsd), for the one-time move to spend_usd. */
export function spendToUsd(rows: SpendReading[]) {
  const usdPer = usdPerOf(config().settings);
  return rows.flatMap((r) => toUsd(r, usdPer) ?? []);
}

(globalThis as Record<string, unknown>).burnEngine = { createEngine, createTokens, createReadingsReader, spendToUsd };
