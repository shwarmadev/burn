import { useEffect, useRef, useState } from "react";
import { BurnChart, ForecastChart, forecastDays, Sized, type BurnRange } from "./charts";
import { atLeast, aud, dayTime, hhmm, rate } from "./format";
import type { PaceLedger, PaceRate, PaceReport, PaceRow, PaceState } from "./types";

// The full usage page (mock A, picked 18 Oct 2026): the bottom chip opens it over the board; Esc or Close returns to
// the chip. Claude and Codex sit side by side in equal columns (stacked on a phone), each with the same cards top to
// bottom: the five rates with the ideal boxed, Claude's extra usage budget or the reset credits, burn (24h or 7d) with
// the goldilocks band, the room forecast (14 days, or on to the ideal's horizon), and the accounts. Fits one screen at 1456 x 900 and 390 x 844 with no
// scrolling. All money is A$. Nothing animates.

export const STALE_AFTER_MS = 30 * 60_000;
export const SHAPE: Record<PaceState, string> = { "on pace": "■", under: "▲", over: "◆", maxed: "□", stale: "" };
export const TONE: Record<PaceState, string> = { "on pace": "good", under: "under", over: "over", maxed: "", stale: "" };
const WORD: Record<PaceState, string> = { "on pace": "In the goldilocks band", under: "Under ideal", over: "Over ideal", maxed: "Maxed out", stale: "Stale" };

/** A rate's colour against the band, as the runner judges the 24h avg: amber under bandLow, orange over bandHigh. */
export const bandTone = (n: number, r: Pick<PaceReport, "bandLow" | "bandHigh">) => (n < r.bandLow ? "under" : n > r.bandHigh ? "over" : "good");
export const isStale = (row: PaceRow, now: number) => row.report.state === "stale" || now - row.computedAt > STALE_AFTER_MS;
/** The one ideal pace (%/h) everywhere: the ledger's, else the band's top for reports from before the ledger. */
export const idealOf = (r: PaceReport) => r.ledger?.ideal ?? r.bandHigh;

/** The $ badge: only while the provider is on extra usage now (runner ProviderBurn.onExtra). */
export const Dollar = () => (
  <b className="udollar" title="On extra usage now">
    $
  </b>
);

const fmtDayMonth = new Intl.DateTimeFormat("en-AU", { timeZone: BURN_PROFILE_ZONE, weekday: "short", day: "numeric", month: "short" });
const fmtMonth = new Intl.DateTimeFormat("en-AU", { timeZone: BURN_PROFILE_ZONE, month: "long" });
/** "Fri 30 Oct" in the build profile's zone (profile.d.ts). */
const dayMonth = (ms: number) => {
  const p = fmtDayMonth.formatToParts(ms);
  const v = (t: Intl.DateTimeFormatPartTypes) => p.find((x) => x.type === t)?.value ?? "";
  return `${v("weekday")} ${v("day")} ${v("month")}`;
};

export function PacePage({ rows, now, onClose }: { rows: PaceRow[]; now: number; onClose: () => void }) {
  const close = useRef<HTMLButtonElement>(null);
  useEffect(() => close.current?.focus(), []);
  const updated = Math.max(...rows.map((r) => r.computedAt));
  return (
    <div className="upage" role="dialog" aria-modal="true" aria-label="Usage pace">
      <header className="utop">
        <b className="utitle">Usage pace</b>
        <span className="umut uhint">%/h is points of one full-size account used per hour, summed across accounts</span>
        <span className="umut uupd">{`Updated ${hhmm(updated)}, ${BURN_PROFILE_ZONE_LABEL} time`}</span>
        <button ref={close} type="button" className="uclose" onClick={onClose}>
          Close <kbd>Esc</kbd>
        </button>
      </header>
      <div className="uwrap">
        {rows.map((row) => (
          <Column key={row.kind} row={row} stale={isStale(row, now)} />
        ))}
      </div>
    </div>
  );
}

function Column({ row, stale }: { row: PaceRow; stale: boolean }) {
  const r = row.report;
  const [range, setRange] = useState<BurnRange>("24h");
  const state = stale ? "stale" : r.state;
  const ideal = idealOf(r);
  // Burn: the 24h average over its fixed 24 hours (engine fixed-windows.ts), never the raw burn in its place. A partial
  // window (coverage set) is a lower bound, labelled "≥" with its coverage here, on the chart and in Num.
  const d1 = r.rates?.d1 ?? null;
  const series = range === "24h" ? r.series : r.series7d;
  const avgRate = range === "24h" ? d1 : (r.rates?.d7 ?? null);
  const avg = avgRate === null ? null : { label: range === "24h" ? "24h avg" : "7 day avg", value: avgRate.rate, coverage: avgRate.coverage };
  const n = r.accounts.length;
  const forecast = r.forecast;
  return (
    <section className="ucol" data-kind={r.kind} aria-label={r.name}>
      <div className="uch">
        <b className="uname">{r.name}</b>
        {r.onExtra && <Dollar />}
        <span className="umut">
          {n} {n === 1 ? "account" : "accounts"}, {r.onExtra ? "on extra usage" : "on subscription"}
        </span>
        <span className={`ust ${TONE[state]}`}>
          {SHAPE[state] && <span aria-hidden="true">{SHAPE[state]} </span>}
          {stale ? `Stale, updated ${hhmm(row.computedAt)}` : WORD[state]}
        </span>
      </div>

      <div className="ucard unums">
        {/* Burn: a "Now" estimated from the 5-hour meter (report nowEst) reads ≈. */}
        <Num label="Now" v={r.nowEst == null ? r.rates?.now : { rate: r.nowEst, hours: 1 }} est={r.nowEst != null} r={r} stale={stale} />
        <Num label="24h avg" v={d1} r={r} stale={stale} />
        <Num label="3 day avg" v={r.rates?.d3} r={r} stale={stale} />
        <Num label="7 day avg" v={r.rates?.d7} r={r} stale={stale} />
        <div className="un uid">
          <span className="unl">Ideal now</span>
          <span className="unv">
            {rate(ideal)}
            <span className="uunit">%/h</span>
          </span>
        </div>
      </div>

      {r.ledger?.budget ? <Extra budget={r.ledger.budget} at={row.computedAt} basis={r.estimates?.usdPerPct?.basis ?? null} /> : <CreditsCard report={r} ledger={r.ledger} />}

      <div className="ucard ugrow">
        <div className="uchd">
          <h4>Burn, %/h</h4>
          <div className="utog" role="group" aria-label={`${r.name} burn chart range`}>
            {(["24h", "7d"] as const).map((k) => (
              <button key={k} type="button" aria-pressed={range === k} className={range === k ? "on" : ""} onClick={() => setRange(k)}>
                {k}
              </button>
            ))}
          </div>
        </div>
        {series.length ? (
          <Sized className="ubox uburn">
            {(w, h) => <BurnChart series={series} range={range} now={row.computedAt} bandLow={r.bandLow} bandHigh={r.bandHigh} ideal={ideal} avg={avg} w={w} h={h} compact={w < 420} />}
          </Sized>
        ) : (
          <p className="uempty ubox uburn">{range === "24h" ? "No burn history yet." : "No 7 day history yet."}</p>
        )}
      </div>

      <div className="ucard ugrow">
        <div className="uchd">
          <h4>Next {forecast ? forecastDays(forecast, row.computedAt) : 14} days, room left (%)</h4>
        </div>
        {forecast ? (
          <>
            <Sized className="ubox ufore">{(w, h) => <ForecastChart forecast={forecast} now={row.computedAt} w={w} h={h} compact={w < 420} />}</Sized>
            <div className="ukey">
              <span><i className="k" />at 24h avg</span>
              <span><i className="k dash" />at ideal</span>
              {r.kind === "claude" && <span><i className="k hx" />on extra usage</span>}
              <span><i className="k hd" />dry</span>
              {r.kind === "codex" && <span><i className="k cr" />reset credit used</span>}
            </div>
          </>
        ) : (
          <p className="uempty ubox ufore">No forecast yet.</p>
        )}
      </div>

      <div className="ucard">
        <div className="uchd uaccd">
          <h4>Accounts</h4>
        </div>
        <Accounts report={r} ledger={r.ledger} />
        {r.ledger?.budget && (
          <p className="ucl ucl-acc">
            <CreditsText report={r} ledger={r.ledger} short={false} />
          </p>
        )}
      </div>
    </section>
  );
}

function Num({ label, v, r, stale, est = false }: { label: string; v: PaceRate | null | undefined; r: PaceReport; stale: boolean; est?: boolean }) {
  return (
    <div className="un">
      <span className="unl">{label}</span>
      {v ? (
        <span className={`unv ${stale ? "" : bandTone(v.rate, r)}`} title={est ? "Estimated from the 5-hour meter" : v.coverage != null ? `At least: readings cover ${v.coverage}% of the pool's time in this window` : undefined}>
          {est ? "≈" : ""}
          {v.belowResolution ? "<1" : v.coverage != null ? atLeast(v.rate) : rate(v.rate)}
        </span>
      ) : (
        <span className="unv unot">not yet</span>
      )}
      {v?.coverage != null && <span className="unl">{v.coverage}% coverage</span>}
    </div>
  );
}

/**
 * Claude's extra usage this month in A$, and what an hour at the ideal pace costs once on extra usage, with the basis
 * of the A$ per 1% behind it. While that is still estimating there is no A$/h, and it says so.
 */
function Extra({ budget: b, at, basis }: { budget: NonNullable<PaceLedger["budget"]>; at: number; basis: string | null }) {
  const used = b.budgetAud > 0 ? Math.min(100, (b.spentAud / b.budgetAud) * 100) : 0;
  return (
    <div className="ucard umid">
      <div className="uxrow">
        <span>Extra usage, {fmtMonth.format(at)}</span>
        <span className="umut">month ends {dayMonth(b.by - 60_000)}</span>
      </div>
      <div className="uxbar">
        <i style={{ width: `${used}%` }} />
      </div>
      <div className="uxrow">
        <span>
          <b>{aud(b.spentAud)}</b> spent
        </span>
        <span>
          <b>{aud(b.leftAud)}</b> left of {aud(b.budgetAud)}
        </span>
      </div>
      <div className="uxrow">
        {b.audPerHour === null ? (
          <span className="umut">A$ per 1% of extra usage: estimating</span>
        ) : (
          <span>
            On extra usage: <b>{`${aud(b.audPerHour)}/h`}</b> at ideal pace
            {basis && <span className="umut">, {basis}</span>}
          </span>
        )}
      </div>
    </div>
  );
}

/** Codex (and any provider without a budget): its reset credits in one line, and the weekly supply under them. */
function CreditsCard({ report: r, ledger }: { report: PaceReport; ledger: PaceLedger | null }) {
  const supply = ledger?.supply ?? null;
  return (
    <div className="ucard umid">
      <div className="uxrow">
        <span>Reset credits</span>
        <span className="umut uwide">use one once an account is full</span>
      </div>
      {supply !== null && (
        <div className="uxrow">
          <span>
            Weekly supply <b>{`${rate(supply)}%/h`}</b>
          </span>
          <span className="umut uwide">burn below it and weekly room is lost</span>
        </div>
      )}
      <p className="ucl">
        <span className="uwide">
          <CreditsText report={r} ledger={ledger} short={false} />
        </span>
        <span className="unarrow">
          <CreditsText report={r} ledger={ledger} short />
        </span>
      </p>
    </div>
  );
}

/**
 * "6 reset credits, worth 0 at this pace, 570 at the ideal. 5 lapse at this pace. Use by Fri 30 Oct and Sat 7 Nov.
 * Best next at the ideal: Codex 3, Tue 20 Oct 04:48, once it is full; at this pace Thu 22 Oct 11:20." Worth is pool-%
 * burned with the credits less without (runner burn.ts creditGain). `short` is the phone line. Reports from before the ledger only know how many are left;
 * reports from before the worth fields count lapses at the ideal and leave out worth and today's claim time.
 */
function CreditsText({ report: r, ledger, short }: { report: PaceReport; ledger: PaceLedger | null; short: boolean }) {
  if (!ledger) {
    const left = r.resetsLeft + r.resetsUnknown;
    return <>{left ? `${r.resetsLeft}${r.resetsUnknown ? "+" : ""} reset credit${r.resetsLeft === 1 && !r.resetsUnknown ? "" : "s"} left.` : `No reset credits on ${r.name} accounts.`}</>;
  }
  const all = ledger.credits;
  if (!all.length) return <>No reset credits on {r.name} accounts.</>;
  const gain = ledger.creditGain;
  const atBoth = gain !== null;
  const lapseIdeal = all.filter((c) => c.lapse || c.at === null).length;
  const lapseBurn = all.filter((c) => c.atBurn === null).length;
  const worth = gain ? `, worth ${Math.round(gain.atBurn)} at this pace, ${Math.round(gain.atIdeal)} at the ideal` : "";
  const lapse = atBoth
    ? lapseBurn || lapseIdeal
      ? ` ${lapseBurn} lapse at this pace${lapseIdeal ? `, ${lapseIdeal} at the ideal` : ""}.`
      : ""
    : lapseIdeal
      ? ` ${lapseIdeal} lapse at the ideal.`
      : "";
  const next = all.filter((c) => !c.lapse && c.at !== null).sort((a, b) => (a.at ?? 0) - (b.at ?? 0))[0];
  const nextAtBurn = !atBoth || !next ? "" : next.atBurn !== null ? `; at this pace ${dayTime(next.atBurn)}` : "; it lapses at this pace";
  const days = [...new Set([...all].sort((a, b) => a.expires - b.expires).map((c) => dayMonth(c.expires - 60_000)))];
  const count = `${all.length} reset ${all.length === 1 ? "credit" : "credits"}`;
  if (short) return <>{`${count}${worth}.${next?.at ? ` Next at the ideal: ${next.label}, ${dayTime(next.at)}` : ""}`}</>;
  return (
    <>
      <b>{count}</b>
      {worth}.{lapse} Use by {days.join(" and ")}.
      {next?.at ? ` Best next at the ideal: ${next.label}, ${dayTime(next.at)}, once it is full${nextAtBurn}.` : ""}
    </>
  );
}

function Accounts({ report: r, ledger }: { report: PaceReport; ledger: PaceLedger | null }) {
  const credits = new Map<string, number>();
  for (const c of ledger?.credits ?? []) credits.set(c.account, (credits.get(c.account) ?? 0) + 1);
  return (
    <>
    <div className="uaccs">
      {r.accounts.map((a) => {
        const pct = a.pct === null ? null : Math.max(0, a.pct);
        const cr = credits.get(a.id) ?? 0;
        return (
          <div className={`uacc${a.inPool ? "" : " out"}`} key={a.id} title={a.leftOut ?? undefined}>
            <span className="uan">
              {a.label}
              {r.onExtra && a.active && <Dollar />}
            </span>
            <span className="ubar">
              <i className={pct !== null && pct >= 100 ? "full" : ""} style={{ width: `${Math.min(100, Math.max(1, pct ?? 0))}%` }} />
            </span>
            <span className="uap">{pct === null ? "no reading" : `${Math.round(pct)}%`}</span>
            <span className="uar">{a.resetsAt === null ? "" : `resets ${dayTime(a.resetsAt)}`}</span>
            <span className="uac">{cr ? `${cr} ${cr === 1 ? "credit" : "credits"}` : ""}</span>
          </div>
        );
      })}
    </div>
      {r.estimates?.sizes.map((e) => (
        <p className="umut usize" key={e.plan}>
          {e.size === null ? `${e.plan} size not yet measured, counted as 1 Pro (figures provisional)` : `${e.plan} = ${e.size} Pro, ${e.basis}`}
        </p>
      ))}
    </>
  );
}
