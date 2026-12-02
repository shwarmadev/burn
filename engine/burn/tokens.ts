// The estimators' work signal from both machines. Factory reads only the server's agent logs; Burn adds the laptop's, so
// every hour's work is counted wherever it ran, for the most accurate readings.
// - Each machine runs Factory's own reader (token-logs.ts createTokenLogReader) over its ~/.claude/projects and
//   ~/.codex, and sums its priced uses per minute (`Minutes`): `burn sampler` does it for the server (own), `burn reader`
//   for the laptop (peer), whose minutes the sampler fetches over ssh (`burn tokens --since`). Only times and US$
//   leave a machine.
// - A minute's total stands at the minute's middle, so a use moves at most 30 s: an hour window (estimate.ts) can gain
//   or lose half a minute of work at its edges, both ways alike.
// - mergeTokens hands the sampler both machines' uses, cut where the older reading ends: the estimators' hours run on a
//   grid back from `now` (estimate.ts soloHours), and from the grid hour holding the cut on, an hour would see one
//   machine's work only and read low. Dropping that work leaves those hours empty, which the estimators skip. With no
//   peer reading yet, nothing is handed over: every estimate reads "estimating" rather than a box-only guess.
// - A laptop that ssh cannot reach is asleep or away, and does no agent work: the sampler marks it away (engine.ts) and
//   its minutes count as read up to now. When it answers again, its tail since its last read replaces those minutes.
import { LOG_SPAN, type TokenUse } from "../factory/runner/src/pace/token-logs";
import { createTokenLogReader } from "../factory/runner/src/pace/token-logs";

const MIN = 60_000;
const HOUR = 60 * MIN;

export type Kind = "claude" | "codex";
/** One machine's priced uses per minute: [minute start (ms), US$]. `upTo`: when its logs were last read. */
export type Minutes = { upTo: number; claude: Array<[number, number]>; codex: Array<[number, number]> };

/** Sums uses per minute, oldest first. */
export function toMinutes(uses: TokenUse[]): Array<[number, number]> {
  const by = new Map<number, number>();
  for (const u of uses) {
    const m = Math.floor(u.at / MIN) * MIN;
    by.set(m, (by.get(m) ?? 0) + u.usd);
  }
  return [...by].sort((a, b) => a[0] - b[0]);
}

/** A reader of this machine's logs as Minutes (one createTokenLogReader kept for the process, so each read is incremental). */
export function createMinutes(claudeDir: string, codexHome: string) {
  const read = createTokenLogReader(claudeDir, codexHome);
  return (now: number): Minutes => {
    const uses = read(now);
    return { upTo: now, claude: toMinutes(uses.claude), codex: toMinutes(uses.codex) };
  };
}

/** The minutes at or after `since`: what `burn tokens --since` sends. */
export const minutesSince = (m: Minutes, since: number): Minutes => ({
  upTo: m.upTo,
  claude: m.claude.filter(([t]) => t >= since),
  codex: m.codex.filter(([t]) => t >= since),
});

/** Folds a fetched tail (minutesSince) into what is held: minutes at or after `since` are replaced whole. */
export function applyTail(held: Minutes | null, tail: Minutes, since: number): Minutes {
  if (!held) return tail;
  const keep = (xs: Array<[number, number]>) => xs.filter(([t]) => t < since);
  return { upTo: tail.upTo, claude: [...keep(held.claude), ...tail.claude], codex: [...keep(held.codex), ...tail.codex] };
}

/** The minutes within LOG_SPAN of upTo (what the reader itself keeps). */
export const keepSpan = (m: Minutes): Minutes => minutesSince(m, m.upTo - LOG_SPAN);

/** Where both machines' readings are whole: the start of the estimators' grid hour holding the older `upTo`. */
export function cutOf(upTo: number, now: number, span = LOG_SPAN) {
  const from = now - span;
  return upTo >= now ? now : from + Math.floor((upTo - from) / HOUR) * HOUR;
}

/** An away peer's minutes (asleep or unreachable: no agent work), read up to `now`; none held yet reads as no work. */
export const awayUpTo = (peer: Minutes | null, now: number): Minutes => ({ claude: [], codex: [], ...peer, upTo: now });

/** Both machines' uses for the sampler (SamplerDeps.readTokens), cut where the older reading ends. */
export function mergeTokens(own: Minutes | null, peer: Minutes | null, now: number): Record<Kind, TokenUse[]> {
  if (!own || !peer) return { claude: [], codex: [] };
  const cut = cutOf(Math.min(own.upTo, peer.upTo), now);
  const uses = (kind: Kind) =>
    [...own[kind], ...peer[kind]]
      .filter(([t]) => t + MIN / 2 < cut)
      .map(([t, usd]) => ({ at: t + MIN / 2, usd }))
      .sort((a, b) => a.at - b.at);
  return { claude: uses("claude"), codex: uses("codex") };
}
