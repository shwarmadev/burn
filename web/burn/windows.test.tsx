// Burn's fixed windows on the page (web/factory's Page.tsx and charts.tsx): the engine leaves a rate null when its full window is not
// covered (engine/burn/fixed-windows.ts), and the page then shows it as unavailable. It never stands the report's raw
// burn in for the 24h average, in the numbers or on the chart.
import { cleanup, render, screen, within } from "@testing-library/react";
import { MotionGlobalConfig } from "framer-motion";
import { afterEach, describe, expect, it } from "vitest";
import { PacePage } from "../factory/web/src/pace/Page.tsx";
import { paceFixture } from "../factory/web/src/pace/fixture.ts";
import type { PaceRow } from "../factory/web/src/pace/types.ts";

MotionGlobalConfig.skipAnimations = true;
afterEach(cleanup);

const NOW = Date.UTC(2026, 10, 11, 2, 48);
const RAW_BURN = 13.66;
/** The fixture's rows with 24h, 3d and 7d unavailable and a raw burn the page must not show for them. */
const unavailable = (rows: PaceRow[]) =>
  rows.map((r) => ({ ...r, report: { ...r.report, burn: RAW_BURN, rates: { now: { rate: 2.5, hours: 1 }, d1: null, d3: null, d7: null } } }));

const num = (col: HTMLElement, label: string) => within(col).getByText(label).nextElementSibling?.textContent;

describe("fixed windows", () => {
  it("an unavailable 24h, 3 day or 7 day average reads 'not yet', never the raw burn", () => {
    render(<PacePage rows={unavailable(paceFixture(NOW))} now={NOW} onClose={() => {}} />);
    for (const col of screen.getAllByRole("region")) {
      expect(num(col, "Now")).toBe("2.5");
      expect(num(col, "24h avg")).toBe("not yet");
      expect(num(col, "3 day avg")).toBe("not yet");
      expect(num(col, "7 day avg")).toBe("not yet");
      expect(col.textContent).not.toContain(String(RAW_BURN));
    }
  });

  it("the burn chart draws no 24h average line from the raw burn", () => {
    const { container } = render(<PacePage rows={unavailable(paceFixture(NOW))} now={NOW} onClose={() => {}} />);
    expect(container.querySelectorAll(".uavg")).toHaveLength(0);
    expect(container.querySelector(".uga")).toBeNull();
  });

  it("a covered 24h average reads the report's own rate, on the page and the chart", () => {
    const rows = paceFixture(NOW).map((r) => ({ ...r, report: { ...r.report, burn: RAW_BURN, rates: { now: null, d1: { rate: 3.21, hours: 24 }, d3: null, d7: null } } }));
    const { container } = render(<PacePage rows={rows} now={NOW} onClose={() => {}} />);
    for (const col of screen.getAllByRole("region")) expect(num(col, "24h avg")).toBe("3.2");
    expect([...container.querySelectorAll(".uga")].map((n) => n.textContent)).toEqual(["24h avg 3.2", "24h avg 3.2"]);
  });
});
