// Pace report parts as JSON text that fits core's limit (convex/paceReports.ts MAX_JSON), so a report that grew past it
// is stored thinner instead of refused (a refused put left the board on the last report that fit).
export const PACE_JSON_MAX = 64_000;

/** A time-series item: a number, or a point `{ at: number, ... }`. */
const isPoint = (v: unknown) =>
  typeof v === "number" || (typeof v === "object" && v !== null && !Array.isArray(v) && typeof (v as { at?: unknown }).at === "number");

/**
 * The time-series array anywhere in `root` (3+ items, all points) whose JSON is longest, or null when none. Other arrays
 * (`accounts`, the doctor rows) are never thinned, only searched: a dropped row would lose an account or the open card
 * id the sampler reads back, and a track nested inside one still counts.
 */
function longestSeries(root: unknown): unknown[] | null {
  let best: unknown[] | null = null;
  let bestLen = 0;
  const stack: unknown[] = [root];
  while (stack.length > 0) {
    const v = stack.pop();
    if (v === null || typeof v !== "object") continue;
    if (Array.isArray(v)) {
      if (v.length >= 3 && v.every(isPoint)) {
        const len = JSON.stringify(v).length;
        if (len > bestLen) [best, bestLen] = [v, len];
      }
      stack.push(...v);
    } else stack.push(...Object.values(v));
  }
  return best;
}

/**
 * `value` as JSON of at most `max` characters: while too long, the longest time series (numbers or `{ at }` points) drops every other item (keeping its
 * first and last), so tracks and series keep their shape at a coarser step; accounts and doctor rows are never dropped. Unchanged when it already fits; returned
 * as is when nothing is left to thin (core then refuses it, as before).
 */
export function fitJson(value: unknown, max = PACE_JSON_MAX): string {
  let text = JSON.stringify(value);
  if (text.length <= max) return text;
  const copy: unknown = JSON.parse(text);
  for (let arr = longestSeries(copy); arr !== null && text.length > max; arr = longestSeries(copy)) {
    const last = arr.length - 1;
    arr.splice(0, arr.length, ...arr.filter((_, i) => i % 2 === 0 || i === last));
    text = JSON.stringify(copy);
  }
  return text;
}
