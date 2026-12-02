import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { MotionGlobalConfig } from "framer-motion";
import { readFileSync } from "node:fs";
import path from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { ForecastChart, forecastDays } from "./charts";
import { Chip } from "./Chip";
import { paceFixture } from "./fixture";
import { paceRows } from "./parse";
import type { PaceLedger, PaceRatePoint, PaceReport, PaceRow, PaceState } from "./types";

// Framer Motion finishes the page's fade at once, so a closed page is gone on the next render.
MotionGlobalConfig.skipAnimations = true;

const NOW = Date.UTC(2026, 9, 15, 1, 27); // 12:27 Sydney
const MIN = 60_000;
const H = 60 * MIN;
const DAY = 24 * H;

/** 7 days of hourly burn, built here so the tests do not lean on the fixture's (it may not have one yet). */
const week: PaceRatePoint[] = Array.from({ length: 169 }, (_, i) => ({ at: NOW - 7 * DAY + i * H, rate: 2 + Math.sin(i / 8) }));
const claudeLedger = (): PaceLedger => ({
  ideal: 5.21,
  binding: NOW + 13 * DAY,
  credits: [],
  creditGain: null,
  supply: 2.83,
  budget: { budgetAud: 20_000, spentAud: 5_214.37, leftAud: 14_785.63, by: Date.UTC(2026, 9, 31, 13), audPerHour: 152.4 },
});
const codexLedger = (): PaceLedger => ({
  ideal: 3.09,
  binding: NOW + 20 * DAY,
  budget: null,
  supply: 1.7,
  credits: [
    { account: "x1", label: "Codex 1", expires: Date.UTC(2026, 9, 30, 13, 0), at: null, worth: 0, lapse: true, atBurn: null },
    { account: "x1", label: "Codex 1", expires: Date.UTC(2026, 10, 7, 13, 0), at: null, worth: 0, lapse: true, atBurn: null },
    // At the ideal Codex 3 claims Tue 20 Oct 04:48 Sydney; at today's burn Thu 22 Oct 11:20.
    { account: "x3", label: "Codex 3", expires: Date.UTC(2026, 9, 30, 13, 0), at: Date.UTC(2026, 9, 19, 17, 48), worth: 5, lapse: false, atBurn: Date.UTC(2026, 9, 22, 0, 20) },
  ],
  creditGain: { atBurn: 0, atIdeal: 345.6 },
});
/** The same ledger as stored before the worth fields (19 Oct): no claim at today's burn, no worth, no supply. */
const oldCodexLedger = (): PaceLedger => ({ ...codexLedger(), supply: null, creditGain: null, credits: codexLedger().credits.map((c) => ({ ...c, atBurn: null })) });

type Over = { claude?: Partial<PaceReport>; codex?: Partial<PaceReport>; computedAt?: number };
const rows = (over: Over = {}): PaceRow[] =>
  paceFixture(NOW).map((r) =>
    r.kind === "claude"
      ? { ...r, computedAt: over.computedAt ?? r.computedAt, report: { ...r.report, series7d: week, ledger: claudeLedger(), ...over.claude } }
      : { ...r, report: { ...r.report, series7d: [], ledger: codexLedger(), ...over.codex } },
  );
/** What a sighted reader sees: the element without its screen reader words. */
const seen = (el: Element | null | undefined) => {
  const c = el?.cloneNode(true);
  if (!(c instanceof HTMLElement)) return "";
  for (const sr of c.querySelectorAll(".sr")) sr.remove();
  return (c.textContent ?? "").replace(/\s+/g, " ").trim();
};
/** Every text node in order, one space apart: how the page reads, cell by cell. */
const words = (el: Element | null | undefined) => {
  if (!el) return "";
  const out: string[] = [];
  const walk = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
  for (let n = walk.nextNode(); n; n = walk.nextNode()) out.push(n.textContent ?? "");
  return out.join(" ").replace(/\s+/g, " ").trim();
};
const item = (kind: string) => document.querySelector(`.uitem[data-kind="${kind}"]`);
const toast = () => screen.getByRole("button", { name: /usage/i });
const openPage = () => fireEvent.click(toast());
const page = () => screen.getByRole("dialog", { name: "Usage pace" });
const column = (name: string) => within(page()).getByRole("region", { name });

afterEach(() => (document.body.innerHTML = ""));

describe("usage chip (mock A, chip 1)", () => {
  it("shows each provider's burn now and its 24h avg, then its ideal in its own box; no money", () => {
    render(<Chip rows={rows()} now={NOW} />);
    expect(seen(item("claude"))).toBe("Claude▲now1.0·24h2.4ideal5.2%/h");
    expect(seen(item("codex"))).toBe("|Codex◆now3.2·24h3.6ideal3.1%/h");
    expect(seen(item("claude")?.querySelector(".uideal-box"))).toBe("ideal5.2%/h");
    expect(document.querySelector(".utoast")?.textContent).not.toContain("A$");
  });

  it("renders a below-resolution Codex hour as <1 in the pill and pop-out after JSON parsing", () => {
    const row = rows({ codex: { rates: { now: { rate: 0, hours: 1, belowResolution: true }, d1: null, d3: null, d7: null } } }).find((r) => r.kind === "codex");
    if (!row) throw new Error("Codex fixture missing");
    const parsed = paceRows({ claude: null, codex: { computedAt: NOW, report: JSON.stringify(row.report) } });
    render(<Chip rows={parsed} now={NOW} />);
    expect(item("codex")?.querySelector(".unow")?.textContent).toBe("<1");
    openPage();
    const nowValue = within(column("Codex")).getByText("Now").parentElement;
    expect(nowValue?.querySelector(".unv")?.textContent).toBe("<1");
  });

  it("keeps a measured zero numeric when no resolution flag was stored", () => {
    render(<Chip rows={rows({ codex: { rates: { now: { rate: 0, hours: 1 }, d1: null, d3: null, d7: null } } })} now={NOW} />);
    expect(item("codex")?.querySelector(".unow")?.textContent).toBe("0.0");
  });

  it("reads the ideal from the ledger, else the band's top for reports from before it", () => {
    render(<Chip rows={rows({ claude: { ledger: { ...claudeLedger(), ideal: 5.4 } }, codex: { ledger: null } })} now={NOW} />);
    expect(seen(item("claude")?.querySelector(".uideal-box"))).toBe("ideal5.4%/h");
    expect(seen(item("codex")?.querySelector(".uideal-box"))).toBe("ideal3.1%/h");
  });

  it.each<[number, string]>([
    [2.7, "under"],
    [2.73, "good"],
    [5.21, "good"],
    [5.3, "over"],
  ])("colours the now number %s against the band, 2.73 to 5.21: %s", (n, tone) => {
    render(<Chip rows={rows({ claude: { rates: { now: { rate: n, hours: 1 }, d1: null, d3: null, d7: null } } })} now={NOW} />);
    expect(item("claude")?.querySelector(".unow")?.className).toBe(`ubig unow ${tone}`);
  });

  it("says not yet for now until the runner has an hour of readings, and drops its colour when stale", () => {
    render(<Chip rows={rows({ claude: { rates: null } })} now={NOW} />);
    // Burn: with no rates the 24h average is unavailable too, never the raw burn (burn/chip-windows.test.tsx).
    expect(seen(item("claude"))).toBe("Claude▲nownot yet·24hnot yetideal5.2%/h");
    document.body.innerHTML = "";
    render(<Chip rows={rows({ computedAt: NOW - 31 * MIN })} now={NOW} />);
    expect(item("claude")?.querySelector(".unow")?.className.trim()).toBe("ubig unow");
  });

  it.each<[PaceState, string, string]>([
    ["on pace", "■", "good"],
    ["under", "▲", "under"],
    ["over", "◆", "over"],
    ["maxed", "□", ""],
  ])("%s shows %s, names the state for screen readers and colours the 24h number", (state, shape, tone) => {
    render(<Chip rows={rows({ claude: { state } })} now={NOW} />);
    expect(item("claude")?.querySelector(".shape")?.textContent).toBe(shape);
    expect(item("claude")?.querySelector(".sr")?.textContent).toBe(state);
    expect(item("claude")?.querySelector(".ubig:not(.unow)")?.className.trim()).toBe(`ubig ${tone}`.trim());
  });

  it("says stale, without a shape or colour, when the report is over 30 minutes old; fresh at exactly 30", () => {
    render(<Chip rows={rows({ computedAt: NOW - 31 * MIN })} now={NOW} />);
    expect(item("claude")?.textContent).toContain("stale");
    expect(item("claude")?.querySelector(".shape")).toBeNull();
    expect(item("codex")?.querySelector(".shape")?.textContent).toBe("◆");
    document.body.innerHTML = "";
    render(<Chip rows={rows({ computedAt: NOW - 30 * MIN })} now={NOW} />);
    expect(item("claude")?.textContent).not.toContain("stale");
  });

  it("says no reading while the report has not arrived, or has no burn", () => {
    render(<Chip rows={undefined} now={NOW} />);
    expect(seen(document.querySelector(".usage"))).toBe("Usage: no reading yet");
    document.body.innerHTML = "";
    render(<Chip rows={rows({ claude: { burn: null } })} now={NOW} />);
    expect(seen(item("claude"))).toContain("no reading");
    expect(item("claude")?.querySelector(".ubig")).toBeNull();
  });

  it("shows the $ badge only while on extra usage, never for the paid fallback account alone", () => {
    render(<Chip rows={rows()} now={NOW} />);
    expect(rows()[0]?.report.accounts.some((a) => a.paid)).toBe(true);
    openPage();
    expect(document.querySelector(".udollar")).toBeNull();
    expect(seen(column("Claude"))).toContain("5 accounts, on subscription");
    document.body.innerHTML = "";
    render(<Chip rows={rows({ claude: { onExtra: true, extraAudPerHour: 12 } })} now={NOW} />);
    expect(seen(item("claude"))).toBe("Claude$▲now1.0·24h2.4ideal5.2%/h");
    openPage();
    const claude = column("Claude");
    expect(seen(claude.querySelector(".uch"))).toMatch(/^Claude\$5 accounts, on extra usage/);
    // The badge sits on the account being drained now (Claude 4), not on the paid fallback (Claude 3).
    expect([...claude.querySelectorAll(".uacc")].filter((a) => a.querySelector(".udollar")).map((a) => a.querySelector(".uan")?.textContent)).toEqual(["Claude 4$"]);
    expect(column("Codex").querySelector(".udollar")).toBeNull();
  });
});

describe("usage page (mock A)", () => {
  it("counts reset credits for reports from before the ledger: 1 credit, 2 credits", () => {
    render(<Chip rows={rows({ codex: { ledger: null, resetsLeft: 1, resetsUnknown: 0 } })} now={NOW} />);
    openPage();
    expect(column("Codex").textContent).toContain("1 reset credit left.");
    fireEvent.keyDown(document, { key: "Escape" });
    document.body.innerHTML = "";
    render(<Chip rows={rows({ codex: { ledger: null, resetsLeft: 2, resetsUnknown: 0 } })} now={NOW} />);
    openPage();
    expect(column("Codex").textContent).toContain("2 reset credits left.");
    document.body.innerHTML = "";
  });

  it("opens full page from the chip with Claude and Codex side by side, no tabs", () => {
    render(<Chip rows={rows()} now={NOW} />);
    expect(screen.queryByRole("dialog")).toBeNull();
    openPage();
    expect(toast().getAttribute("aria-expanded")).toBe("true");
    expect(within(page()).getAllByRole("region").map((r) => r.getAttribute("aria-label"))).toEqual(["Claude", "Codex"]);
    expect(screen.queryByRole("tab")).toBeNull();
    expect(words(page().querySelector(".utop"))).toBe("Usage pace %/h is points of one full-size account used per hour, summed across accounts Updated 12:25, Melbourne time Close Esc");
  });

  it("shows now, the 24h, 3 day and 7 day averages, and the ideal now boxed in %/h", () => {
    render(<Chip rows={rows()} now={NOW} />);
    openPage();
    expect(words(column("Claude").querySelector(".unums"))).toBe("Now 1.0 24h avg 2.4 3 day avg 2.1 7 day avg 4.4 Ideal now 5.2 %/h");
    expect(words(column("Codex").querySelector(".unums"))).toBe("Now 3.2 24h avg 3.6 3 day avg 2.6 7 day avg 3.0 Ideal now 3.1 %/h");
    expect([...column("Claude").querySelectorAll(".unv")].map((n) => n.className)).toEqual(["unv under", "unv under", "unv under", "unv good", "unv"]);
    expect(column("Claude").querySelector(".uid .unl")?.textContent).toBe("Ideal now");
  });

  it("says not yet for a rate the runner has not sent", () => {
    render(<Chip rows={rows({ claude: { rates: { now: null, d1: { rate: 2.4, hours: 24 }, d3: null, d7: null } } })} now={NOW} />);
    openPage();
    expect(words(column("Claude").querySelector(".unums"))).toBe("Now not yet 24h avg 2.4 3 day avg not yet 7 day avg not yet Ideal now 5.2 %/h");
  });

  it("while A$ per 1% is estimating, says so plainly and shows no A$ an hour", () => {
    const base = claudeLedger();
    const ledger = { ...base, budget: base.budget && { ...base.budget, audPerHour: null } };
    render(<Chip rows={rows({ claude: { ledger, estimates: { sizes: [], usdPerPct: { value: null, basis: "estimating" } } } })} now={NOW} />);
    openPage();
    const extra = words(column("Claude").querySelector(".umid"));
    expect(extra).toContain("A$ per 1% of extra usage: estimating");
    expect(extra).not.toContain("/h");
  });

  it("names each plan size with its basis, or says it is not yet measured", () => {
    const sizes = [
      { plan: "Pro Max", size: 1.42, basis: "measured from 9 hours over 3 days, range 1.2 to 1.6" },
      { plan: "Pro Lite", size: null, basis: "not yet measured" },
    ];
    render(<Chip rows={rows({ codex: { estimates: { sizes, usdPerPct: null } } })} now={NOW} />);
    openPage();
    expect([...column("Codex").querySelectorAll(".usize")].map((p) => p.textContent)).toEqual([
      "Pro Max = 1.42 Pro, measured from 9 hours over 3 days, range 1.2 to 1.6",
      "Pro Lite size not yet measured, counted as 1 Pro (figures provisional)",
    ]);
  });

  it("gives Claude its October extra usage in A$: spent, left of A$20,000, and the A$ an hour at the ideal pace", () => {
    render(<Chip rows={rows()} now={NOW} />);
    openPage();
    const extra = words(column("Claude").querySelector(".umid"));
    expect(extra).toBe("Extra usage, October month ends Sat 31 Oct A$5,214 spent A$14,786 left of A$20,000 On extra usage: A$152/h at ideal pace , estimated from 5 days");
    expect(extra).not.toContain("%/h");
    expect((column("Claude").querySelector(".uxbar i") as HTMLElement).style.width).toBe(`${(5_214.37 / 20_000) * 100}%`);
    expect(seen(column("Claude"))).toContain("No reset credits on Claude accounts.");
  });

  it("gives Codex its reset credits line: worth at each pace, lapses per pace, use-by days, the best next at both paces", () => {
    render(<Chip rows={rows()} now={NOW} />);
    openPage();
    const codex = column("Codex");
    expect(seen(codex.querySelector(".ucl .uwide"))).toBe(
      "3 reset credits, worth 0 at this pace, 346 at the ideal. 2 lapse at this pace, 2 at the ideal. Use by Fri 30 Oct and Sat 7 Nov. Best next at the ideal: Codex 3, Tue 20 Oct 04:48, once it is full; at this pace Thu 22 Oct 11:20.",
    );
    expect(seen(codex.querySelector(".ucl .unarrow"))).toBe("3 reset credits, worth 0 at this pace, 346 at the ideal. Next at the ideal: Codex 3, Tue 20 Oct 04:48");
    expect(words(codex.querySelector(".ucard.umid"))).toContain("Weekly supply 1.7%/h burn below it and weekly room is lost");
    expect(codex.textContent).not.toContain("Extra usage");
    expect([...codex.querySelectorAll(".uac")].map((c) => c.textContent)).toEqual(["2 credits", "", "1 credit"]);
  });

  it("says a credit lapses at this pace when only the ideal claims it, and lapses only at this pace", () => {
    // Codex 3 is the ideal's next claim and lapses at today's burn; the Codex 1 credits claim at both paces.
    const credits = codexLedger().credits.map((c) => (c.account === "x3" ? { ...c, atBurn: null } : { ...c, at: c.expires - DAY, lapse: false, atBurn: c.expires - DAY }));
    render(<Chip rows={rows({ codex: { ledger: { ...codexLedger(), credits } } })} now={NOW} />);
    openPage();
    const line = seen(column("Codex").querySelector(".ucl .uwide"));
    expect(line).toContain(". 1 lapse at this pace. Use by");
    expect(line).toContain("; it lapses at this pace.");
  });

  it("reads a ledger stored before the worth fields: lapses at the ideal, no worth, no supply row", () => {
    render(<Chip rows={rows({ codex: { ledger: oldCodexLedger() } })} now={NOW} />);
    openPage();
    const codex = column("Codex");
    expect(seen(codex.querySelector(".ucl .uwide"))).toBe("3 reset credits. 2 lapse at the ideal. Use by Fri 30 Oct and Sat 7 Nov. Best next at the ideal: Codex 3, Tue 20 Oct 04:48, once it is full.");
    expect(seen(codex)).not.toContain("Weekly supply");
  });

  it("does not show expiry at this pace, the subscriptions box, cost per 1%, or any US$", () => {
    render(<Chip rows={rows({ claude: { onExtra: true, extraAudPerHour: 12 } })} now={NOW} />);
    openPage();
    const text = page().textContent ?? "";
    for (const gone of ["expires", "Subscriptions alone", "ceiling", "Cost per", "US$", "—"]) expect(text).not.toContain(gone);
  });

  it("draws burn with the goldilocks band from bandLow to bandHigh, the ideal and the 24h avg; 7d swaps the series", () => {
    render(<Chip rows={rows()} now={NOW} />);
    openPage();
    const claude = column("Claude");
    const chart = () => claude.querySelector(".uburn svg");
    expect(chart()?.getAttribute("aria-label")).toBe("Burn over the last 24 hours, goldilocks band 2.7 to 5.2 %/h, ideal 5.2 %/h");
    const band = chart()?.querySelector(".ugold");
    expect(Number(band?.getAttribute("height"))).toBeGreaterThan(0);
    expect([...(chart()?.querySelectorAll(".ulabel") ?? [])].map((t) => t.textContent)).toEqual(["goldilocks 2.7 to 5.2", "ideal 5.2", "24h avg 2.4"]);
    const toggle = within(claude).getByRole("group", { name: "Claude burn chart range" });
    expect(within(toggle).getByRole("button", { name: "24h" }).getAttribute("aria-pressed")).toBe("true");
    const day = chart()?.querySelector(".useries")?.getAttribute("d");
    act(() => fireEvent.click(within(toggle).getByRole("button", { name: "7d" })));
    expect(within(toggle).getByRole("button", { name: "7d" }).getAttribute("aria-pressed")).toBe("true");
    expect(chart()?.getAttribute("aria-label")).toMatch(/^Burn over the last 7 days/);
    expect(chart()?.querySelector(".useries")?.getAttribute("d")).not.toBe(day);
    expect([...(chart()?.querySelectorAll(".ulabel") ?? [])].map((t) => t.textContent)).toContain("7 day avg 4.4");
    // Codex keeps its own range; a report with no 7 day history says so.
    const codex = column("Codex");
    act(() => fireEvent.click(within(codex).getByRole("button", { name: "7d" })));
    expect(codex.querySelector(".uburn svg")).toBeNull();
    expect(seen(codex.querySelector(".uburn"))).toBe("No 7 day history yet.");
  });

  it("keeps the 14 day chart and legend: extra usage for Claude, reset credits for Codex", () => {
    render(<Chip rows={rows()} now={NOW} />);
    openPage();
    expect(words(column("Claude").querySelector(".ukey"))).toBe("at 24h avg at ideal on extra usage dry");
    expect(words(column("Codex").querySelector(".ukey"))).toBe("at 24h avg at ideal dry reset credit used");
    expect(column("Claude").querySelector(".ufore svg .uline.dashed")?.getAttribute("d")).toBeTruthy();
  });

  it("runs the forecast past 14 days when the runner does: Codex judged to its last credit, 19 days out", () => {
    const room = (days: number) => Array.from({ length: days * 12 + 1 }, (_, i) => ({ at: NOW + i * 2 * H, room: 280 - i }));
    const long = { atBurn: room(19), atIdeal: room(19), extra: [], dry: [], resets: [], credits: [NOW + 18 * DAY] };
    expect(forecastDays(long, NOW)).toBe(19);
    expect(forecastDays({ ...long, atBurn: room(14), atIdeal: room(14) }, NOW)).toBe(14);
    // Never under 14, even with a short or empty run.
    expect(forecastDays({ ...long, atBurn: [], atIdeal: [] }, NOW)).toBe(14);
    const { container } = render(<ForecastChart forecast={long} now={NOW} w={600} h={200} compact={false} />);
    expect(container.querySelector("svg")?.getAttribute("aria-label")).toBe("Room left over the next 19 days");
    // The day-18 credit is drawn, inside the chart, and the last tick is day 19.
    expect(container.querySelectorAll(".ucredit")).toHaveLength(1);
    const ticks = [...container.querySelectorAll(".utick")].filter((t) => t.getAttribute("text-anchor") === "end" && Number(t.getAttribute("y")) === 198);
    expect(ticks.at(-1)?.getAttribute("x")).toBe("596");
  });

  it("titles the room card with the forecast's days", () => {
    render(<Chip rows={rows()} now={NOW} />);
    openPage();
    expect(seen(column("Codex").querySelector(".ufore")?.closest(".ucard")?.querySelector("h4") ?? null)).toMatch(/^Next \d+ days, room left \(%\)$/);
  });

  it("lists each account with its use, a bar, and when it resets", () => {
    render(<Chip rows={rows()} now={NOW} />);
    openPage();
    const accs = [...column("Claude").querySelectorAll(".uacc")];
    expect(accs.map((a) => seen(a.querySelector(".uan")) + " " + seen(a.querySelector(".uap")))).toEqual(["Claude 1 97%", "Claude 2 97%", "Claude 3 100%", "Claude 4 17%", "Claude 5 97%"]);
    expect(accs[2]?.querySelector(".ubar i")?.className).toBe("full");
    expect(seen(accs[0]?.querySelector(".uar"))).toMatch(/^resets \w{3} \d+ \w{3} \d\d:\d\d$/);
  });

  it("closes with Esc or Close, focus back on the chip", async () => {
    render(<Chip rows={rows()} now={NOW} />);
    openPage();
    expect(document.activeElement?.textContent).toBe("Close Esc");
    act(() => fireEvent.keyDown(document, { key: "Escape" }));
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
    expect(document.activeElement).toBe(toast());
    openPage();
    act(() => fireEvent.click(within(page()).getByRole("button", { name: /close/i })));
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
    expect(document.activeElement).toBe(toast());
  });

  it("marks a stale column and drops its colours", () => {
    render(<Chip rows={rows({ computedAt: NOW - 31 * MIN })} now={NOW} />);
    openPage();
    expect(seen(column("Claude").querySelector(".ust"))).toBe("Stale, updated 11:56");
    expect([...column("Claude").querySelectorAll(".unv")].map((n) => n.className.trim())).toEqual(["unv", "unv", "unv", "unv", "unv"]);
  });
});

describe("usage styles", () => {
  const css = readFileSync(path.join(process.cwd(), "web/src/pace/pace.css"), "utf8");
  it("uses token colours only and never animates in CSS", () => {
    expect(css).not.toMatch(/#[0-9a-f]{3,8}\b|rgba?\(|hsla?\(/i);
    expect(css).not.toMatch(/animation|infinite|@keyframes|transition/i);
  });
});
