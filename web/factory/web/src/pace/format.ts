// Text helpers copied from the old factory's burn.ts (runner/src/pace/burn.ts once ported), so the chip reads the
// same numbers as the old pace tile. Keep the output identical. Times read in the build profile's zone (profile.d.ts).

const fmtMonthDay = new Intl.DateTimeFormat("en-US", { timeZone: BURN_PROFILE_ZONE, month: "short", day: "numeric" });

/** "1.7%/h", "0.46%/h": one decimal at 1 or more, else two. */
export const pctPerHour = (n: number) => `${n >= 1 ? n.toFixed(1) : n.toFixed(2)}%/h`;
/** "1.8 to 2.3%/h" */
export const bandRange = (low: number, high: number) => `${pctPerHour(low).replace("%/h", "")} to ${pctPerHour(high)}`;
/** "Oct 22": the last day (in the zone) a credit can be used (an expiry at midnight belongs to the day before). */
export const spendByText = (ms: number) => {
  const parts = fmtMonthDay.formatToParts(ms - 60_000);
  return `${parts.find((x) => x.type === "month")?.value ?? ""} ${parts.find((x) => x.type === "day")?.value ?? ""}`;
};

// The usage pill (mock USAGE-CHIP-1015 option B).
const fmtClock = new Intl.DateTimeFormat("en-GB", { timeZone: BURN_PROFILE_ZONE, hour: "2-digit", minute: "2-digit", hourCycle: "h23" });
const fmtDay = new Intl.DateTimeFormat("en-AU", { timeZone: BURN_PROFILE_ZONE, weekday: "short", day: "numeric" });

/** "2.4", "0.7", "3.0": one decimal, two only under 0.1 so a slow burn never reads 0.0. One unit (%/h) everywhere. */
export const rate = (n: number) => (n > 0 && n < 0.1 ? n.toFixed(2) : n.toFixed(1));
/** Burn: a lower bound (engine fixed-windows.ts partial rates) as "≥" and its rate, rounded down so it never reads high. */
export const atLeast = (n: number) => `≥${rate(n < 0.1 ? n : Math.floor(n * 10 + 1e-9) / 10)}`;
/** "A$5,214": whole Australian dollars. The board shows no US$. */
export const aud = (n: number) => `A$${Math.round(n).toLocaleString("en-US")}`;
/** "12:27" in the zone. */
export const hhmm = (ms: number) => fmtClock.format(ms);
/** "Thu 15" in the zone. */
export const dayLabel = (ms: number) => {
  const parts = fmtDay.formatToParts(ms);
  return `${parts.find((x) => x.type === "weekday")?.value ?? ""} ${parts.find((x) => x.type === "day")?.value ?? ""}`;
};

// The burn ledger panel (mock A, Headline numbers).
const fmtDayTime = new Intl.DateTimeFormat("en-AU", { timeZone: BURN_PROFILE_ZONE, weekday: "short", day: "numeric", month: "short", hour: "2-digit", minute: "2-digit", hourCycle: "h23" });

/** "Sun 1 Nov 00:00" in the zone, 24 hour. */
export const dayTime = (ms: number) => {
  const p = (t: Intl.DateTimeFormatPartTypes) => fmtDayTime.formatToParts(ms).find((x) => x.type === t)?.value ?? "";
  return `${p("weekday")} ${p("day")} ${p("month")} ${p("hour")}:${p("minute")}`;
};
