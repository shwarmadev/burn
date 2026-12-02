import { AnimatePresence, motion } from "framer-motion";
import { useEffect, useRef, useState } from "react";
import { atLeast, rate } from "./format";
import { bandTone, Dollar, idealOf, isStale, PacePage, SHAPE, TONE } from "./Page";
import type { PaceRow } from "./types";
import "./pace.css";

// The usage chip (layer 9, mock A chip 1): a one-line toast fixed bottom right on every tab with each provider's burn
// now (last hour) and its 24h avg, then its ideal in its own green box at the same size. The shape and the 24h number
// carry the runner's state (the 24h avg against the band, bandLow to bandHigh); the now number is coloured against the
// same band. The $ badge shows only while the provider is on extra usage now (the runner's onExtra). Shapes carry the
// state, never colour alone: square on pace, triangle under, diamond over, hollow square maxed, the word "stale" when
// the report is old. Click, or Enter or Space once tabbed to, opens the full usage page (Page.tsx); Esc or Close
// returns, focus back on the toast. The page fades in and out once; nothing repaints continuously.

export { STALE_AFTER_MS } from "./Page";

export function Chip({ rows, now }: { rows: PaceRow[] | undefined; now: number }) {
  const [open, setOpen] = useState(false);
  const button = useRef<HTMLButtonElement>(null);

  useEffect(() => {
    if (!open) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key !== "Escape") return;
      e.preventDefault();
      setOpen(false);
    };
    document.addEventListener("keydown", onKey);
    return () => document.removeEventListener("keydown", onKey);
  }, [open]);

  if (!rows?.length) return <div className="usage utoast">Usage: no reading yet</div>;
  return (
    <div className="usage">
      <AnimatePresence onExitComplete={() => button.current?.focus()}>
        {open && (
          <motion.div key="page" className="upage-wrap" initial={{ opacity: 0 }} animate={{ opacity: 1 }} exit={{ opacity: 0 }} transition={{ duration: 0.12 }}>
            <PacePage rows={rows} now={now} onClose={() => setOpen(false)} />
          </motion.div>
        )}
      </AnimatePresence>
      <button ref={button} type="button" className="utoast" aria-label="Usage" aria-expanded={open} onClick={() => setOpen((o) => !o)}>
        {rows.map((r, i) => (
          <span key={r.kind} className="uitem" data-kind={r.kind}>
            {i > 0 && (
              <span className="usep" aria-hidden="true">
                |
              </span>
            )}
            <ToastItem row={r} now={now} />
          </span>
        ))}
      </button>
    </div>
  );
}

function ToastItem({ row, now }: { row: PaceRow; now: number }) {
  const r = row.report;
  const stale = isStale(row, now);
  const tone = stale ? "" : TONE[r.state];
  // Burn: a "Now" estimated from the 5-hour meter (report nowEst) reads ≈.
  const est = r.nowEst != null;
  const now1h = r.nowEst ?? r.rates?.now?.rate;
  return (
    <>
      <b className="uname">{r.name}</b>
      {r.onExtra && <Dollar />}
      {stale ? (
        <span className="ustale">stale</span>
      ) : (
        <>
          <span className={`shape ${tone}`} aria-hidden="true">
            {SHAPE[r.state]}
          </span>
          <span className="sr">{r.state}</span>
        </>
      )}
      {r.burn === null ? (
        <span className="usm">no reading</span>
      ) : (
        <>
          <span className="usm">now</span>
          {now1h === undefined ? (
            <span className="usm">not yet</span>
          ) : (
            <>{/* A partial Now (engine fixed-windows.ts coverage) reads "≥" with its coverage, like the 24h. */}<span className={`ubig unow ${stale ? "" : bandTone(now1h, r)}`} title={est ? "Estimated from the 5-hour meter" : r.rates?.now?.coverage != null ? `At least: readings cover ${r.rates.now.coverage}% of the pool's last hour` : undefined}>{est ? `≈${rate(now1h)}` : r.rates?.now?.belowResolution ? "<1" : r.rates?.now?.coverage != null ? atLeast(now1h) : rate(now1h)}</span>{!est && r.rates?.now?.coverage != null && <span className="usm">{r.rates.now.coverage}% coverage</span>}</>
          )}
          <span className="usm" aria-hidden="true">
            ·
          </span>
          <span className="usm">24h</span>
          {/* Burn: the 24h average over its fixed 24 hours (engine fixed-windows.ts), never the raw burn in its place. A
              partially observed day is a lower bound: "≥" with its coverage. */}
          {r.rates?.d1 ? (
            r.rates.d1.coverage == null ? (
              <span className={`ubig ${tone}`}>{rate(r.rates.d1.rate)}</span>
            ) : (
              <>
                <span className={`ubig ${tone}`} title={`At least: readings cover ${r.rates.d1.coverage}% of the pool's last 24 hours`}>{atLeast(r.rates.d1.rate)}</span>
                <span className="usm">{r.rates.d1.coverage}% coverage</span>
              </>
            )
          ) : (
            <span className="usm">not yet</span>
          )}
          {/* The ideal in its own green box, at the 24h number's size. */}
          <span className="uideal-box">
            <span className="usm">ideal</span>
            <span className="ubig">{rate(idealOf(r))}</span>
            <span className="usm">%/h</span>
          </span>
        </>
      )}
    </>
  );
}
