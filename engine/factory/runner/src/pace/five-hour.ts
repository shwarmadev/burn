// The 5-hour limits: each provider's pool against its 5-hour windows, next to the weekly burn (burn.ts).
// - Room: an account has 5-hour room under FIVE_HOUR_ROOM. At or over it, Control switches away and never
//   switches to it, so a pool with no account under it stalls lanes once the active account hits its limit.
// - Gaps: every stretch where no pool account had 5-hour room, kept in five_hour_gaps (start, end, and whether
//   Control used the Claude paid fallback during it). The watch (server.ts, every minute) opens and closes
//   them; on first run the table is seeded from Control's Claude decision log (one line a minute).
// - Outlook: the pool's 5-hour use per hour (rises in 5-hour % over the last FIVE_HOUR_LOOKBACK of samples) against
//   the room left. A warning when, at that rate, the room runs out before the pool's next 5-hour reset.
// Codex readings carry no 5-hour number today, so Codex shows "no 5-hour reading" and logs nothing.
// The pool is the same as the weekly burn's: enrolled, fresh, and the paid fallback only while it counts as room.
// Read by Home (the Usage card's warnings) and the Usage page.
// Ported from the old factory unchanged but for its SQLite parts: there is no five_hour_gaps table, so the watch,
// seeding and gap reads are gone; gaps come from the stored samples through gapsFrom (gapsFromSamples) and are passed
// to fiveHourNow.
import { rise, type Sample } from "./burn";
import { countsAsRoom, type Account, type Usage } from "./usage";

const MIN = 60_000;
const HOUR = 60 * MIN;
const DAY = 24 * HOUR;
/** Control's five_hour_threshold: at or over it an account is switched away from and never chosen. */
export const FIVE_HOUR_ROOM = 90;
/** The 5-hour use rate is read over this much recent history. */
export const FIVE_HOUR_LOOKBACK = 2 * HOUR;
/** The Usage page lists gaps this far back. */
export const GAP_DAYS = 7;

export type Kind = Account["kind"];
export type FiveHourReading = { id: string; pct: number; resetsAt: number | null };
export type Gap = { id: number; kind: Kind; startedAt: number; endedAt: number | null; paid: boolean };

/** Pool accounts with a 5-hour reading: enrolled, fresh, and counted as room (the paid fallback per countsAsRoom). */
export function fiveHourPool(usage: Usage, kind: Kind, now: number): FiveHourReading[] {
  if (!usage.available) return [];
  return usage.accounts
    .filter((a) => a.kind === kind && a.enrolled && !a.stale && countsAsRoom(a) && a.fiveHour !== null)
    .map((a) => ({ id: a.id, pct: a.fiveHour?.pct ?? 0, resetsAt: a.fiveHour?.resetsAt !== null && (a.fiveHour?.resetsAt ?? 0) > now ? (a.fiveHour?.resetsAt ?? null) : null }));
}

/** True when no account has 5-hour room, false when one does, null with no reading at all. */
export const noRoom = (pool: Array<{ pct: number }>): boolean | null => (pool.length ? pool.every((a) => a.pct >= FIVE_HOUR_ROOM) : null);

/**
 * Folds a series of readings into gaps, oldest first: a gap opens at the first reading with no room and closes at the
 * first reading with room. `paid` marks a gap where any reading inside it saw the paid fallback in use. A null reading
 * (nothing to judge) neither opens nor closes. The last gap stays open (endedAt null) if the series ends inside it.
 */
export function gapsFrom(series: Array<{ at: number; out: boolean | null; paid: boolean }>): Array<Omit<Gap, "id" | "kind">> {
  const gaps: Array<Omit<Gap, "id" | "kind">> = [];
  let open: Omit<Gap, "id" | "kind"> | null = null;
  for (const r of [...series].sort((a, b) => a.at - b.at)) {
    if (r.out === null) continue;
    if (r.out) {
      if (!open) {
        open = { startedAt: r.at, endedAt: null, paid: false };
        gaps.push(open);
      }
      if (r.paid) open.paid = true;
    } else if (open) {
      open.endedAt = r.at;
      open = null;
    }
  }
  return gaps;
}

/**
 * One provider's gaps from stored samples: each sample time's fresh 5-hour readings, judged by noRoom. The samples
 * carry no paid-fallback flag, so `paid` is always false here.
 */
export function gapsFromSamples(samples: Array<Pick<Sample, "at" | "kind" | "fiveHourPct" | "stale">>, kind: Kind): Gap[] {
  const byAt = new Map<number, Array<{ pct: number }>>();
  for (const x of samples) {
    if (x.kind !== kind) continue;
    const list = byAt.get(x.at) ?? [];
    if (!x.stale && x.fiveHourPct !== null) list.push({ pct: x.fiveHourPct });
    byAt.set(x.at, list);
  }
  const series = [...byAt].map(([at, pool]) => ({ at, out: noRoom(pool), paid: false }));
  return gapsFrom(series)
    .map((g, i) => ({ ...g, id: i + 1, kind }))
    .reverse();
}

/** Pool 5-hour use per hour over the last FIVE_HOUR_LOOKBACK: rises summed across accounts (a reset counts from 0). Null under 30 minutes of history. */
export function fiveHourRate(samples: Array<Pick<Sample, "at" | "kind" | "accountId" | "fiveHourPct" | "stale">>, kind: Kind, now: number): number | null {
  const recent = samples.filter((s) => s.kind === kind && !s.stale && s.fiveHourPct !== null && s.at >= now - FIVE_HOUR_LOOKBACK && s.at <= now).sort((a, b) => a.at - b.at);
  const first = recent[0];
  if (!first || now - first.at < 30 * MIN) return null;
  const last = new Map<string, number>();
  let total = 0;
  for (const s of recent) {
    const prev = last.get(s.accountId);
    if (prev !== undefined) total += rise(prev, s.fiveHourPct ?? 0);
    last.set(s.accountId, s.fiveHourPct ?? 0);
  }
  return total / ((now - first.at) / HOUR);
}

export type Outlook = {
  /** Points of 5-hour room left across the pool (each account up to FIVE_HOUR_ROOM). */
  room: number;
  /** Accounts with room now, of `pool`. */
  withRoom: number;
  pool: number;
  /** Pool 5-hour use, % an hour; null with too little history. */
  rate: number | null;
  /** When the room runs out at that rate (null when it does not, or no rate). */
  emptyAt: number | null;
  /** The soonest 5-hour reset across the pool. */
  nextReset: number | null;
  /** True when the room runs out before that reset. */
  warn: boolean;
};

/** Where the pool's 5-hour room is heading. */
export function outlook(pool: FiveHourReading[], rate: number | null, now: number): Outlook {
  const room = pool.reduce((n, a) => n + Math.max(0, FIVE_HOUR_ROOM - a.pct), 0);
  const nextReset = pool.map((a) => a.resetsAt).filter((t): t is number => t !== null && t > now).reduce<number | null>((m, t) => (m === null || t < m ? t : m), null);
  const emptyAt = rate !== null && rate > 0 ? now + (room / rate) * HOUR : null;
  const warn = pool.length > 0 && emptyAt !== null && (nextReset === null || emptyAt < nextReset);
  return { room: Math.round(room), withRoom: pool.filter((a) => a.pct < FIVE_HOUR_ROOM).length, pool: pool.length, rate: rate === null ? null : Math.round(rate * 10) / 10, emptyAt, nextReset, warn };
}

/** Gaps that overlap [from, to), with the part inside counted. */
export function gapTotals(gaps: Gap[], from: number, to: number) {
  const inside = gaps.filter((g) => g.startedAt < to && (g.endedAt ?? to) > from);
  return {
    count: inside.length,
    ms: inside.reduce((n, g) => n + Math.min(to, g.endedAt ?? to) - Math.max(from, g.startedAt), 0),
    paid: inside.filter((g) => g.paid).length,
  };
}

export type FiveHourReport = { kind: Kind; name: string; outlook: Outlook; gaps: Gap[]; today: ReturnType<typeof gapTotals>; week: ReturnType<typeof gapTotals> };

/** Both providers' outlook and last GAP_DAYS of gaps (`gaps`, newest first, any kind). `dayStart`: release-zone midnight today. */
export function fiveHourNow(gaps: Gap[], usage: Usage, samples: Sample[], now: number, dayStart: number): FiveHourReport[] {
  const since = now - GAP_DAYS * DAY;
  const all = gaps.filter((g) => g.endedAt === null || g.endedAt >= since);
  return (["claude", "codex"] as const).map((kind) => {
    const gaps = all.filter((g) => g.kind === kind);
    const pool = fiveHourPool(usage, kind, now);
    return {
      kind,
      name: kind === "claude" ? "Claude" : "Codex",
      outlook: outlook(pool, fiveHourRate([...samples, ...pool.map((a) => ({ at: now, kind, accountId: a.id, fiveHourPct: a.pct, stale: false }))], kind, now), now),
      gaps,
      today: gapTotals(gaps, dayStart, now),
      week: gapTotals(gaps, since, now),
    };
  });
}
