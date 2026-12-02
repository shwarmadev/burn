// Burn fixed windows in the usage toast (web/factory's Chip.tsx and format.ts): the toast's 24h number is the report's covered
// 24h average (engine/burn/fixed-windows.ts) or "not yet", never the raw burn in its place (SEV1 review, 11 Nov).
import { cleanup, render } from "@testing-library/react";
import { MotionGlobalConfig } from "framer-motion";
import { afterEach, describe, expect, it } from "vitest";
import { Chip } from "../factory/web/src/pace/Chip.tsx";
import { paceFixture } from "../factory/web/src/pace/fixture.ts";
import type { PaceRow } from "../factory/web/src/pace/types.ts";

MotionGlobalConfig.skipAnimations = true;
afterEach(cleanup);

const NOW = Date.UTC(2026, 10, 11, 2, 48);
const RAW_BURN = 13.66;
const withRates = (rows: PaceRow[], d1: { rate: number; hours: number } | null) =>
  rows.map((r) => ({ ...r, report: { ...r.report, burn: RAW_BURN, rates: { now: { rate: 2.5, hours: 1 }, d1, d3: null, d7: null } } }));
/** The text right after a toast item's "24h" label. */
const toast24h = (item: Element) => [...item.querySelectorAll(".usm")].find((n) => n.textContent === "24h")?.nextElementSibling?.textContent;

describe("usage toast fixed windows", () => {
  it("an unavailable 24h average reads 'not yet', never the raw burn", () => {
    const { container } = render(<Chip rows={withRates(paceFixture(NOW), null)} now={NOW} />);
    const items = [...container.querySelectorAll(".uitem")];
    expect(items.length).toBeGreaterThan(0);
    for (const item of items) {
      expect(toast24h(item)).toBe("not yet");
      expect(item.textContent).not.toContain("13.7");
    }
  });

  it("a covered 24h average reads the report's own d1 rate, not the raw burn", () => {
    const { container } = render(<Chip rows={withRates(paceFixture(NOW), { rate: 3.21, hours: 24 })} now={NOW} />);
    const items = [...container.querySelectorAll(".uitem")];
    expect(items.length).toBeGreaterThan(0);
    for (const item of items) expect(toast24h(item)).toBe("3.2");
  });
});
