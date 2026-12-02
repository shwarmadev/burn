import { useId, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { atLeast, dayLabel, hhmm, rate } from "./format";
import type { PaceForecast, PaceRatePoint } from "./types";

// The usage page's two charts, static SVG drawn at the pixel size of their box (no animation, no scaling of text).
// Colours come from pace.css classes, never literals.

const H = 3_600_000;
const DAY = 24 * H;

/** "M x,y L x,y ..." for points, starting a new run after each gap (null). */
function path(points: Array<{ x: number; y: number | null }>) {
  let d = "";
  let pen = false;
  for (const p of points) {
    if (p.y === null) {
      pen = false;
      continue;
    }
    d += `${pen ? "L" : "M"}${p.x.toFixed(1)},${p.y.toFixed(1)} `;
    pen = true;
  }
  return d.trim();
}

/** Round up to one decimal, at least 0.1, so the axis top reads cleanly. */
const top = (n: number) => Math.max(0.1, Math.ceil(n * 10) / 10);

/**
 * A box whose size CSS sets (pace.css .ubox heights); renders `children(w, h)` at its measured pixel size so the
 * charts fill it exactly. Falls back to 620 x 150 where ResizeObserver is missing (jsdom).
 */
export function Sized({ className, children }: { className: string; children: (w: number, h: number) => ReactNode }) {
  const ref = useRef<HTMLDivElement>(null);
  const [size, setSize] = useState({ w: 620, h: 150 });
  useLayoutEffect(() => {
    const el = ref.current;
    if (!el || typeof ResizeObserver === "undefined") return;
    const read = () => {
      const w = Math.round(el.clientWidth);
      const h = Math.round(el.clientHeight);
      if (w > 0 && h > 0) setSize((s) => (s.w === w && s.h === h ? s : { w, h }));
    };
    read();
    const ro = new ResizeObserver(read);
    ro.observe(el);
    return () => ro.disconnect();
  }, []);
  return (
    <div ref={ref} className={className}>
      {children(size.w, size.h)}
    </div>
  );
}

export type BurnRange = "24h" | "7d";

/**
 * Burn (%/h) over the last 24 hours or 7 days, with the goldilocks band (bandLow to bandHigh) shaded, the ideal as a
 * dashed line, and the average for the range (`avg`). `compact`: the phone size, fewer ticks and no line labels.
 */
export function BurnChart(props: {
  series: PaceRatePoint[];
  range: BurnRange;
  now: number;
  bandLow: number;
  bandHigh: number;
  ideal: number;
  /** Burn: `coverage` marks a partial window's lower bound (engine fixed-windows.ts), labelled "≥" with it. */
  avg: { label: string; value: number; coverage?: number } | null;
  w: number;
  h: number;
  compact: boolean;
}) {
  const { series, range, now, bandLow, bandHigh, ideal, avg, w, h, compact } = props;
  const span = range === "24h" ? DAY : 7 * DAY;
  const from = now - span;
  const shown = series.filter((p) => p.at >= from && p.at <= now);
  const yMax = top(Math.max(bandHigh, ideal, avg?.value ?? 0, ...shown.map((p) => p.rate ?? 0)) * 1.08);
  const fs = compact ? 9 : 10;
  const x0 = compact ? 22 : 30;
  const x1 = w - 4;
  const yt = 6;
  const yb = h - (compact ? 13 : 16);
  const x = (t: number) => x0 + ((t - from) / span) * (x1 - x0);
  const y = (v: number) => yb - (Math.min(v, yMax) / yMax) * (yb - yt);
  const line = path(shown.map((p) => ({ x: x(p.at), y: p.rate === null ? null : y(p.rate) })));
  const last = shown.findLast((p) => p.rate !== null);
  const ticks = range === "24h" ? (compact ? [0, 12, 24] : [0, 6, 12, 18, 24]) : compact ? [0, 3.5, 7] : [0, 1, 2, 3, 4, 5, 6, 7];
  const tickAt = (k: number) => from + k * (range === "24h" ? H : DAY);
  const tickText = (k: number) => (range === "24h" ? hhmm(tickAt(k)) : dayLabel(tickAt(k)));
  const label = `Burn over the last ${range === "24h" ? "24 hours" : "7 days"}, goldilocks band ${rate(bandLow)} to ${rate(bandHigh)} %/h, ideal ${rate(ideal)} %/h`;
  return (
    <svg className="uchart" width={w} height={h} viewBox={`0 0 ${w} ${h}`} role="img" aria-label={label}>
      <rect className="ugold" x={x0} y={y(bandHigh)} width={x1 - x0} height={Math.max(0, y(bandLow) - y(bandHigh))} />
      <line className="ugoldedge" x1={x0} x2={x1} y1={y(bandHigh)} y2={y(bandHigh)} />
      <line className="ugoldedge" x1={x0} x2={x1} y1={y(bandLow)} y2={y(bandLow)} />
      <line className="uideal" x1={x0} x2={x1} y1={y(ideal)} y2={y(ideal)} />
      {avg && <line className="uavg" x1={x0} x2={x1} y1={y(avg.value)} y2={y(avg.value)} />}
      {line && <path className="useries" d={line} />}
      {last?.rate != null && <circle className="udot" cx={x(last.at)} cy={y(last.rate)} r={compact ? 2.5 : 3} />}
      {ticks.map((k, i) => (
        <text key={k} className="utick" style={{ fontSize: fs }} x={x0 + (k / (range === "24h" ? 24 : 7)) * (x1 - x0)} y={h - 2} textAnchor={i === 0 ? "start" : i === ticks.length - 1 ? "end" : "middle"}>
          {tickText(k)}
        </text>
      ))}
      {[0, yMax / 2, yMax].map((v) => (
        <text key={v} className="utick" style={{ fontSize: fs }} x={x0 - 4} y={y(v) + 3} textAnchor="end">
          {v === 0 ? "0" : rate(v)}
        </text>
      ))}
      {!compact && (
        <>
          <text className="ulabel ugl" style={{ fontSize: fs }} x={x0 + 6} y={y(bandHigh) - 4}>
            goldilocks {rate(bandLow)} to {rate(bandHigh)}
          </text>
          <text className="ulabel ugi" style={{ fontSize: fs }} x={x1 - 8} y={y(ideal) + 12} textAnchor="end">
            ideal {rate(ideal)}
          </text>
          {avg && (
            <text className="ulabel uga" style={{ fontSize: fs }} x={x0 + 6} y={y(avg.value) - 4}>
              {avg.label} {avg.coverage == null ? rate(avg.value) : `${atLeast(avg.value)} · ${avg.coverage}% coverage`}
            </text>
          )}
        </>
      )}
    </svg>
  );
}

/**
 * Whole days the forecast covers: at least 14, more when the runner runs it on to the ideal's horizon (Codex's last
 * credit expiry, Claude's month end). Read by the chart's x axis and the panel's "Next N days" title.
 */
export const forecastDays = (forecast: PaceForecast, now: number) =>
  Math.max(14, Math.round((Math.max(now, ...forecast.atBurn.map((p) => p.at), ...forecast.atIdeal.map((p) => p.at)) - now) / DAY));

/** Room left over the forecast's days (%, all accounts) at the 24h average and at the ideal, with resets and stretches. */
export function ForecastChart({ forecast, now, w, h, compact }: { forecast: PaceForecast; now: number; w: number; h: number; compact: boolean }) {
  const id = useId().replace(/:/g, "");
  const span = forecastDays(forecast, now);
  const to = now + span * DAY;
  const yMax = Math.max(1, ...forecast.atBurn.map((p) => p.room), ...forecast.atIdeal.map((p) => p.room));
  const fs = compact ? 9 : 10;
  const x0 = compact ? 22 : 30;
  const x1 = w - 4;
  const yt = 8;
  const yb = h - (compact ? 13 : 16);
  const x = (t: number) => x0 + ((Math.min(Math.max(t, now), to) - now) / (to - now)) * (x1 - x0);
  const y = (v: number) => yb - (v / yMax) * (yb - yt);
  const line = (pts: PaceForecast["atBurn"]) => path(pts.filter((p) => p.at >= now && p.at <= to).map((p) => ({ x: x(p.at), y: y(p.room) })));
  const zone = (fill: string) => (s: { from: number; to: number }, i: number) => (
    <rect key={`${fill}${i}`} x={x(s.from)} y={yt} width={Math.max(1, x(s.to) - x(s.from))} height={yb - yt} fill={`url(#${fill})`} />
  );
  // About 8 labels wide (3 compact), always the first and last day.
  const every = Math.max(1, Math.ceil(span / (compact ? 2 : 7)));
  const days = [...Array.from({ length: Math.floor(span / every) + 1 }, (_, i) => i * every).filter((d) => span - d >= every / 2), span];
  return (
    <svg className="uchart" width={w} height={h} viewBox={`0 0 ${w} ${h}`} role="img" aria-label={`Room left over the next ${span} days`}>
      <defs>
        <pattern id={`${id}x`} width="6" height="6" patternUnits="userSpaceOnUse" patternTransform="rotate(45)">
          <rect className="uhatch-extra" width="2" height="6" />
        </pattern>
        <pattern id={`${id}d`} width="6" height="6" patternUnits="userSpaceOnUse" patternTransform="rotate(45)">
          <rect className="uhatch-dry" width="2" height="6" />
        </pattern>
      </defs>
      {forecast.extra.map(zone(`${id}x`))}
      {forecast.dry.map(zone(`${id}d`))}
      {forecast.resets.filter((t) => t > now && t < to).map((t) => (
        <line key={t} className="ureset" x1={x(t)} x2={x(t)} y1={yt} y2={yb} />
      ))}
      <path className="uline dashed" d={line(forecast.atIdeal)} />
      <path className="uline" d={line(forecast.atBurn)} />
      {forecast.credits.filter((t) => t > now && t < to).map((t) => (
        <rect key={t} className="ucredit" x={x(t) - 3.5} y={yt - 3.5} width={7} height={7} transform={`rotate(45 ${x(t)} ${yt})`} />
      ))}
      {days.map((d, i) => (
        <text key={d} className="utick" style={{ fontSize: fs }} x={x0 + (d / span) * (x1 - x0)} y={h - 2} textAnchor={i === 0 ? "start" : i === days.length - 1 ? "end" : "middle"}>
          {dayLabel(now + d * DAY)}
        </text>
      ))}
      {[0, yMax / 2, yMax].map((v) => (
        <text key={v} className="utick" style={{ fontSize: fs }} x={x0 - 4} y={y(v) + 3} textAnchor="end">
          {Math.round(v)}
        </text>
      ))}
    </svg>
  );
}
