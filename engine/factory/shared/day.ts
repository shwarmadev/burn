// Calendar days in the factory's zone (config.zone, from the build profile). The daily ticket cap counts from this midnight.

/** The wall clock in `zone` at `t`, plus its UTC offset in ms. */
function wallClock(t: number, zone: string) {
  const parts = Object.fromEntries(
    new Intl.DateTimeFormat("en-US", { timeZone: zone, hourCycle: "h23", year: "numeric", month: "numeric", day: "numeric", hour: "numeric", minute: "numeric", second: "numeric" })
      .formatToParts(t)
      .map((p) => [p.type, Number(p.value)]),
  );
  const midnight = Date.UTC(parts.year ?? 0, (parts.month ?? 1) - 1, parts.day ?? 1);
  const offset = midnight + ((parts.hour ?? 0) * 3600 + (parts.minute ?? 0) * 60 + (parts.second ?? 0)) * 1000 - (t - (t % 1000));
  return { midnight, offset };
}

/** The UTC offset of `zone` at `t`, in ms (e.g. +10 h or +11 h in an AEST/AEDT zone). */
export const zoneOffset = (t: number, zone: string) => wallClock(t, zone).offset;

/** Epoch ms of the most recent midnight in `zone` at or before `now`. Uses the offset at midnight, so DST change days are right. */
export function dayStart(now: number, zone: string): number {
  const { midnight, offset } = wallClock(now, zone);
  const guess = midnight - offset;
  return midnight - wallClock(guess, zone).offset;
}

const HOUR_MS = 3_600_000;
/** "Tonight" on the board: since 18:00 in `zone` today, or since yesterday's 18:00 before then. */
export function tonightStart(now: number, zone: string): number {
  // 18:00 is 6 h before the next midnight: right on a daylight-saving day too, as the clocks change at 2 or 3 am.
  const midnight = dayStart(now, zone);
  const today = dayStart(midnight + 30 * HOUR_MS, zone) - 6 * HOUR_MS;
  return now >= today ? today : midnight - 6 * HOUR_MS;
}
