// The reference side of shots.ts: Factory's Chip (web/factory, with Burn's changes), on Factory's paceFixture,
// with Factory's tokens and styles, mounted as App.tsx mounts it.
import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { Chip } from "../../factory/web/src/pace/Chip.tsx";
import { paceFixture } from "../../factory/web/src/pace/fixture.ts";
import "../../factory/web/src/tokens.css";
import "../../factory/web/src/styles.css";

const root = document.getElementById("root");
if (!root) throw new Error("No #root element");
const now = Date.now();
createRoot(root).render(
  <StrictMode>
    <Chip rows={paceFixture(now)} now={now} />
  </StrictMode>,
);
