// Burn's Now change to Factory's chip and page (in web/factory): a report's nowEst, "Now" estimated from
// the 5-hour meter, reads "≈" in the toast and on the page; without one, both read the weekly 1h exactly as Factory.
import { cleanup, render, screen, within } from "@testing-library/react";
import { MotionGlobalConfig } from "framer-motion";
import { afterEach, describe, expect, it } from "vitest";
import { Chip } from "../factory/web/src/pace/Chip.tsx";
import { PacePage } from "../factory/web/src/pace/Page.tsx";
import { paceFixture } from "../factory/web/src/pace/fixture.ts";
import { paceRows } from "../factory/web/src/pace/parse.ts";
import type { PaceRow } from "../factory/web/src/pace/types.ts";

MotionGlobalConfig.skipAnimations = true;
afterEach(cleanup);

const NOW = Date.UTC(2026, 9, 29, 1, 0);
const withEst = (rows: PaceRow[], est: number | null) => rows.map((r) => ({ ...r, report: { ...r.report, nowEst: est } }));

describe("nowEst", () => {
  it("passes through paceRows when it is a number, and is left out otherwise", () => {
    const [claude] = paceFixture(NOW);
    if (!claude) throw new Error("fixture has no rows");
    const stored = (nowEst: unknown) => ({ computedAt: NOW, report: JSON.stringify({ ...claude.report, nowEst }) });
    expect(paceRows({ claude: stored(1.84), codex: null })[0]?.report.nowEst).toBe(1.84);
    expect(paceRows({ claude: stored(null), codex: null })[0]?.report).not.toHaveProperty("nowEst");
    expect(paceRows({ claude: stored("2"), codex: null })[0]?.report).not.toHaveProperty("nowEst");
  });

  it("the toast reads ≈ and says where it comes from", () => {
    render(<Chip rows={withEst(paceFixture(NOW), 1.84)} now={NOW} />);
    const now = screen.getByRole("button", { name: "Usage" }).querySelectorAll(".unow");
    expect([...now].map((n) => n.textContent)).toEqual(["≈1.8", "≈1.8"]);
    expect(now[0]?.getAttribute("title")).toBe("Estimated from the 5-hour meter");
  });

  it("the page's Now reads ≈, coloured against the band like Factory's", () => {
    render(<PacePage rows={withEst(paceFixture(NOW), 1.84)} now={NOW} onClose={() => {}} />);
    for (const col of screen.getAllByRole("region")) {
      const v = within(col).getByText("Now").nextElementSibling;
      expect(v?.textContent).toBe("≈1.8");
      expect(v?.getAttribute("title")).toBe("Estimated from the 5-hour meter");
      expect(v?.className).toMatch(/\b(under|good|over)\b/);
    }
  });

  it("without one, both read Factory's weekly 1h with no ≈", () => {
    const rows = paceFixture(NOW);
    const { container } = render(
      <>
        <Chip rows={rows} now={NOW} />
        <PacePage rows={rows} now={NOW} onClose={() => {}} />
      </>,
    );
    expect(container.textContent).not.toContain("≈");
    for (const n of container.querySelectorAll("[title]")) expect(n.getAttribute("title")).not.toBe("Estimated from the 5-hour meter");
  });
});
