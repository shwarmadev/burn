// The peer's Control readings, for the accounts the sampling machine cannot read. The server samples (it never
// sleeps); the laptop is its peer. Each machine's Control keeps its own logins, and one can lapse on a machine
// and not the other (29 Oct: Claude 3 rejected on the laptop and in use on the server, Claude 5 the other way round). So
// Burn reads each account wherever it can:
// - The laptop's `burn reader` reads its own Control (createReadingsReader in engine.ts) into readings.json;
//   the server's `burn sampler` fetches it every minute (`burn readings`). Only usage numbers cross, never a token.
// - Usage: per account, the newer of the two machines' Control readings (its own updatedAt; mergeCache).
// - Credits and spend: the server's own check first; an account it could not check takes the laptop's (mergeCredits).
import { mergeCredit, type CreditState } from "../factory/runner/src/pace/credits";
import { CREDIT_POLL_MS } from "../factory/runner/src/pace/sampler";
import type { SpendReading } from "../factory/runner/src/pace/spend";

/** What pollClaudeCredits answers. */
export type Polled = { credits: Map<string, CreditState>; spend: SpendReading[] };

/** One credits check on the peer: each account's state (pollClaudeCredits with nothing known) and spend readings. */
export type PeerCredits = { at: number; states: Array<[string, CreditState]>; spend: SpendReading[] };

/** readings.json: the peer's Control caches as read at `at` (null when missing) and its last credits check. */
export type PeerReadings = { at: number; claude: unknown; codex: unknown; credits: PeerCredits | null };

const isRecord = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null && !Array.isArray(v);
const updatedAt = (entry: unknown) => (isRecord(entry) && typeof entry.updatedAt === "number" ? entry.updatedAt : -Infinity);

/**
 * One native-*-cache.json from both machines: every account either lists, each the entry Control read last.
 * The own file keeps its other fields (schema_version). Either side unreadable, the other stands alone.
 */
export function mergeCache(mine: unknown, theirs: unknown): unknown {
  if (!isRecord(theirs) || !isRecord(theirs.accounts)) return mine;
  if (!isRecord(mine) || !isRecord(mine.accounts)) return theirs;
  const accounts: Record<string, unknown> = { ...mine.accounts };
  for (const [id, entry] of Object.entries(theirs.accounts)) if (updatedAt(entry) > updatedAt(accounts[id])) accounts[id] = entry;
  return { ...mine, accounts };
}

/** A peer check older than this is not used: its reader has stopped or the laptop sleeps (it checks every CREDIT_POLL_MS). */
export const PEER_CREDITS_FOR = 2 * CREDIT_POLL_MS;

/**
 * This machine's credits check with the peer's for accounts this one could not check (an error) and the peer could:
 * that account takes the peer's state (merged over what was known, as pollClaudeCredits merges) and spend readings.
 */
export function mergeCredits(mine: Polled, known: Map<string, CreditState>, peer: PeerCredits | null, now: number): Polled {
  if (!peer || now - peer.at > PEER_CREDITS_FOR) return mine;
  const theirs = new Map(peer.states);
  const credits = new Map(mine.credits);
  const spend = [...mine.spend];
  for (const [id, state] of mine.credits) {
    const t = theirs.get(id);
    if (state.error === null || !t || t.error !== null) continue;
    credits.set(id, mergeCredit(known.get(id), t));
    spend.push(...peer.spend.filter((r) => r.account === id));
  }
  return { credits, spend };
}
