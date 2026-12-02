// Burn partial windows (engine/burn/fixed-windows.ts): a 24h, 3 day or 7 day rate whose window was not fully observed
// carries `coverage` and is a lower bound. The parser keeps it, and the page, the burn chart and the usage toast show
// it as "≥ rate" with "N% coverage" (web/factory's Page.tsx, charts.tsx and Chip.tsx). Complete rates read as before.
import { cleanup, render, screen, within } from "@testing-library/react";
import { MotionGlobalConfig } from "framer-motion";
import { afterEach, describe, expect, it } from "vitest";
import { Chip } from "../factory/web/src/pace/Chip.tsx";
import { PacePage } from "../factory/web/src/pace/Page.tsx";
import { paceFixture } from "../factory/web/src/pace/fixture.ts";
import { paceRows } from "../factory/web/src/pace/parse.ts";
import type { PaceRate, PaceRow } from "../factory/web/src/pace/types.ts";

MotionGlobalConfig.skipAnimations = true;
afterEach(cleanup);

const NOW = Date.UTC(2026, 10, 11, 2, 48);
type Rates = { now: PaceRate | null; d1: PaceRate | null; d3: PaceRate | null; d7: PaceRate | null };
const withRates = (rows: PaceRow[], rates: Rates) => rows.map((r) => ({ ...r, report: { ...r.report, burn: 13.66, rates } }));
const PARTIAL: Rates = { now: { rate: 2.5, hours: 1 }, d1: { rate: 3.81, hours: 24, coverage: 87 }, d3: { rate: 1.29, hours: 72, coverage: 52 }, d7: { rate: 0, hours: 168, coverage: 1 } };
const num = (col: HTMLElement, label: string) => within(col).getByText(label).parentElement?.textContent?.slice(label.length);
const stored = (r: PaceRow) => ({ computedAt: r.computedAt, report: JSON.stringify(r.report), doctor: JSON.stringify(r.doctor) });

describe("partial windows", () => {
  it("the parser keeps a partial rate's coverage, and drops a broken or full one", () => {
    const [claude, codex] = withRates(paceFixture(NOW), PARTIAL);
    const [c, x] = paceRows({ claude: stored(claude as PaceRow), codex: stored(codex as PaceRow) });
    expect(c?.report.rates).toEqual(PARTIAL);
    expect(x?.report.rates?.d1).toEqual({ rate: 3.81, hours: 24, coverage: 87 });
    const odd = withRates(paceFixture(NOW), { now: null, d1: { rate: 1, hours: 24, coverage: Number.NaN }, d3: { rate: 1, hours: 72, coverage: 100 }, d7: { rate: 1, hours: 168, coverage: 0 } });
    const [o] = paceRows({ claude: stored(odd[0] as PaceRow), codex: stored(odd[1] as PaceRow) });
    // NaN serialises to null; 0 and 100 are not partial. Each is read as the plain rate it is.
    expect(o?.report.rates).toEqual({ now: null, d1: { rate: 1, hours: 24 }, d3: { rate: 1, hours: 72 }, d7: { rate: 1, hours: 168 } });
  });

  it("the page shows each partial average as at least its rate, with its coverage; a complete Now stays plain", () => {
    render(<PacePage rows={withRates(paceFixture(NOW), PARTIAL)} now={NOW} onClose={() => {}} />);
    for (const col of screen.getAllByRole("region")) {
      expect(num(col, "Now")).toBe("2.5");
      expect(num(col, "24h avg")).toBe("≥3.887% coverage");
      // 1.29 reads 1.2: a lower bound is rounded down, never up.
      expect(num(col, "3 day avg")).toBe("≥1.252% coverage");
      expect(num(col, "7 day avg")).toBe("≥0.01% coverage");
    }
  });

  it("the burn chart's average line label says at least and its coverage", () => {
    const { container } = render(<PacePage rows={withRates(paceFixture(NOW), PARTIAL)} now={NOW} onClose={() => {}} />);
    expect([...container.querySelectorAll(".uga")].map((n) => n.textContent)).toEqual(["24h avg ≥3.8 · 87% coverage", "24h avg ≥3.8 · 87% coverage"]);
  });

  it("the usage toast shows a partial 24h as at least its rate, with its coverage", () => {
    const { container } = render(<Chip rows={withRates(paceFixture(NOW), PARTIAL)} now={NOW} />);
    const items = [...container.querySelectorAll(".uitem")];
    expect(items.length).toBeGreaterThan(0);
    for (const item of items) {
      expect(item.textContent).toContain("24h≥3.887% coverage");
      expect(item.textContent).not.toContain("13.7");
    }
  });

  it("complete rates read exactly as before: no ≥ and no coverage", () => {
    const full: Rates = { now: { rate: 2.5, hours: 1 }, d1: { rate: 3.21, hours: 24 }, d3: { rate: 1.2, hours: 72 }, d7: { rate: 4.4, hours: 168 } };
    const { container } = render(<PacePage rows={withRates(paceFixture(NOW), full)} now={NOW} onClose={() => {}} />);
    expect(container.textContent).not.toContain("≥");
    expect(container.textContent).not.toContain("coverage");
    cleanup();
    const chip = render(<Chip rows={withRates(paceFixture(NOW), full)} now={NOW} />);
    expect(chip.container.textContent).not.toContain("≥");
    expect(chip.container.textContent).not.toContain("coverage");
  });
});

describe("partial Now", () => {
  const NOWP: Rates = { ...PARTIAL, now: { rate: 2.49, hours: 1, coverage: 50 } };
  const noEst = (rows: PaceRow[]) => rows.map((r) => ({ ...r, report: { ...r.report, nowEst: null } }));

  it("the parser keeps a partial Now's coverage", () => {
    const [claude, codex] = noEst(withRates(paceFixture(NOW), NOWP));
    const [c] = paceRows({ claude: stored(claude as PaceRow), codex: stored(codex as PaceRow) });
    expect(c?.report.rates?.now).toEqual({ rate: 2.49, hours: 1, coverage: 50 });
  });

  it("the page shows a partial Now as at least its rate, with its coverage", () => {
    render(<PacePage rows={noEst(withRates(paceFixture(NOW), NOWP))} now={NOW} onClose={() => {}} />);
    for (const col of screen.getAllByRole("region")) expect(num(col, "Now")).toBe("≥2.450% coverage");
  });

  it("the usage toast shows a partial Now as at least its rate, with its coverage", () => {
    const { container } = render(<Chip rows={noEst(withRates(paceFixture(NOW), NOWP))} now={NOW} />);
    const nows = [...container.querySelectorAll(".unow")];
    expect(nows.length).toBeGreaterThan(0);
    for (const n of nows) {
      expect(n.textContent).toBe("≥2.4");
      expect(n.getAttribute("title")).toContain("50%");
      expect(n.parentElement?.textContent).toContain("≥2.450% coverage");
    }
  });

  it("the 5-hour estimate still wins over a partial Now", () => {
    const rows = withRates(paceFixture(NOW), NOWP).map((r) => ({ ...r, report: { ...r.report, nowEst: 3 } }));
    const { container } = render(<Chip rows={rows} now={NOW} />);
    for (const n of container.querySelectorAll(".unow")) expect(n.textContent).toBe("≈3.0");
    cleanup();
    render(<PacePage rows={rows} now={NOW} onClose={() => {}} />);
    for (const col of screen.getAllByRole("region")) expect(num(col, "Now")).toBe("≈3.0");
  });
});
