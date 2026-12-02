// Burn's page: Factory's usage chip (web/factory/web/src/pace, with Burn's Now and window changes). The window is the
// full usage page, laid out exactly as the Chip lays it out once opened; the menu-bar drop-down (?view=compact) is the
// Chip's toast. The app pushes the engine's tick ({did, reports, title}) in with window.burn.push; rows come from
// Factory's paceRows, as Live.tsx makes them. `now` is the newest push or minute tick, as App.tsx's paceNow.
// ?fixture=1 shows Factory's paceFixture instead (screenshots, shots/shots.ts).
// Messages to the app (webkit.messageHandlers.burn): {ready}, {open} (the toast was clicked), {close} (the page's
// Close or Esc), and the drop-down's {width, height}.
import { StrictMode, useEffect, useState, useSyncExternalStore } from "react";
import { createRoot } from "react-dom/client";
import { Chip } from "../factory/web/src/pace/Chip.tsx";
import { PacePage } from "../factory/web/src/pace/Page.tsx";
import { paceFixture } from "../factory/web/src/pace/fixture.ts";
import { paceRows, type PaceReports } from "../factory/web/src/pace/parse.ts";
import type { PaceRow } from "../factory/web/src/pace/types.ts";
import "../factory/web/src/tokens.css";
import "../factory/web/src/styles.css";
import "./burn.css";

type Tick = { reports: PaceReports };
type Bridge = { postMessage: (m: unknown) => void };
declare global {
  interface Window {
    burn: { push: (tick: Tick) => void };
    webkit?: { messageHandlers?: { burn?: Bridge } };
  }
}
const post = (m: unknown) => window.webkit?.messageHandlers?.burn?.postMessage(m);

const params = new URLSearchParams(location.search);
const compact = params.get("view") === "compact";
document.documentElement.classList.add(compact ? "burn-compact" : "burn-page");

let rows: PaceRow[] | undefined = params.has("fixture") ? paceFixture(Date.now()) : undefined;
const listeners = new Set<() => void>();
window.burn = {
  push(tick) {
    rows = paceRows(tick.reports);
    for (const l of listeners) l();
  },
};
const subscribe = (l: () => void) => {
  listeners.add(l);
  return () => listeners.delete(l);
};

// WebKit can fire the load before this module runs, so the page says when it can take a push.
post({ ready: true });

if (compact) {
  // The drop-down's toast opens the window rather than the page over itself (Burn has no board under it).
  window.addEventListener(
    "click",
    (e) => {
      if (!(e.target instanceof Element) || !e.target.closest(".utoast")) return;
      e.preventDefault();
      e.stopPropagation();
      post({ open: true });
    },
    true,
  );
  // The drop-down sizes itself to the toast.
  new ResizeObserver(() => {
    const r = document.body.getBoundingClientRect();
    post({ width: Math.ceil(r.width), height: Math.ceil(r.height) });
  }).observe(document.body);
} else {
  // The Chip closes its page on Esc; the window does the same.
  document.addEventListener("keydown", (e) => {
    if (e.key === "Escape") post({ close: true });
  });
}

function App() {
  const current = useSyncExternalStore(subscribe, () => rows);
  const [now, setNow] = useState(Date.now);
  useEffect(() => setNow(Date.now()), [current]);
  useEffect(() => {
    const t = setInterval(() => setNow(Date.now()), 60_000);
    return () => clearInterval(t);
  }, []);
  if (compact || !current?.length) return <Chip rows={current} now={now} />;
  // The Chip's open state: the page in .usage > .upage-wrap, so Factory's styles apply as they do there.
  return (
    <div className="usage">
      <div className="upage-wrap">
        <PacePage rows={current} now={now} onClose={() => post({ close: true })} />
      </div>
    </div>
  );
}

const root = document.getElementById("root");
if (!root) throw new Error("No #root element");
createRoot(root).render(
  <StrictMode>
    <App />
  </StrictMode>,
);
