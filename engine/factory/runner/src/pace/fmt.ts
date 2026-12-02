// Release-zone time helpers the pace maths uses, copied from the old factory's src/fmt.ts (span, zoneFormat, when,
// zoneToday). The zone is settings release.utcOffsetHours (settings.ts), as the old code read it through useZone.
import { config } from "./settings";

const offsetHours = () => config().settings["release.utcOffsetHours"];
/** ms shifted into the release zone, read with UTC getters or a UTC formatter. */
const inZone = (ms: number) => new Date(ms + offsetHours() * 3_600_000);
/** An Intl formatter (en-GB) that reads ms in the release zone. */
export const zoneFormat = (o: Intl.DateTimeFormatOptions) => {
  const f = new Intl.DateTimeFormat("en-GB", { ...o, timeZone: "UTC" });
  return { format: (ms: number) => f.format(inZone(ms)), formatToParts: (ms: number) => f.formatToParts(inZone(ms)) };
};

/** "14:10" in the release zone. */
export const ZONE_HM = { format: (ms: number) => inZone(ms).toISOString().slice(11, 16) };
/** "2026-10-09" in the release zone. */
export const dayKey = { format: (ms: number) => inZone(ms).toISOString().slice(0, 10) };
const wd = zoneFormat({ weekday: "short" });
const dm = zoneFormat({ day: "numeric", month: "short" });
/** "14:10" today, "Mon 08:00" within 6 days, "21 Oct 22:55" further off, release-zone time. */
export const when = (ms: number, now: number) =>
  dayKey.format(ms) === dayKey.format(now)
    ? ZONE_HM.format(ms)
    : Math.abs(ms - now) > 6 * 86_400_000
      ? `${dm.format(ms)} ${ZONE_HM.format(ms)}`
      : `${wd.format(ms)} ${ZONE_HM.format(ms)}`;

export const span = (ms: number) => {
  const m = Math.max(0, Math.round(ms / 60_000));
  return m < 60 ? `${m}m` : m < 48 * 60 ? `${Math.floor(m / 60)}h ${String(m % 60).padStart(2, "0")}m` : `${Math.round(m / 1440)} days`;
};

/** Start of today in the release zone. */
export const zoneToday = (now: number) => Date.parse(`${dayKey.format(now)}T00:00:00Z`) - offsetHours() * 3_600_000;
