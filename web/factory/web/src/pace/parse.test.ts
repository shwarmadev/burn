import { describe, expect, it } from "vitest";
import { paceFixture } from "./fixture";
import storedOld from "./fixtures/stored-before-ideal-fix.json";
import { paceRows } from "./parse";

const NOW = Date.UTC(2026, 9, 15, 3, 0);
const [claude, codex] = paceFixture(NOW);
if (!claude || !codex) throw new Error("fixture has both providers");
const stored = (r: typeof claude) => ({ computedAt: r.computedAt, report: JSON.stringify(r.report), doctor: JSON.stringify(r.doctor) });

describe("paceRows (layer 9)", () => {
  it("parses both providers' JSON text back to the chip rows", () => {
    expect(paceRows({ claude: stored(claude), codex: stored(codex) })).toEqual([claude, codex]);
  });

  it("gives no rows when neither provider has a report, so the chip says no reading yet", () => {
    expect(paceRows({ claude: null, codex: null })).toEqual([]);
  });

  it("leaves out a provider whose report is not JSON or not the right shape", () => {
    const bad = { computedAt: NOW, report: "{not json" };
    const wrong = { computedAt: NOW, report: JSON.stringify({ ...claude.report, burn: "fast" }) };
    expect(paceRows({ claude: bad, codex: stored(codex) }).map((r) => r.kind)).toEqual(["codex"]);
    expect(paceRows({ claude: wrong, codex: null })).toEqual([]);
  });

  it("reads the runner's ProviderBurn without accounts, 5-hour or doctor", () => {
    const { accounts: _a, fiveHour: _f, ...burn } = claude.report;
    const rows = paceRows({ claude: { computedAt: NOW, report: JSON.stringify({ ...burn, extra: "ignored" }) }, codex: null });
    expect(rows).toHaveLength(1);
    expect(rows[0]?.report).toMatchObject({ name: "Claude", accounts: [], fiveHour: null });
    // The usage pill's history fields are optional until the runner writes them.
    const { rates: _r, series: _s, forecast: _fc, ledger: _l, ...bare } = burn;
    const old = paceRows({ claude: { computedAt: NOW, report: JSON.stringify(bare) }, codex: null })[0]?.report;
    expect(old).toMatchObject({ rates: null, series: [], forecast: null, ledger: null });
    expect(rows[0]?.doctor).toEqual([]);
  });

  it("drops single bad accounts and doctor rows, keeping the good ones", () => {
    const report = { ...claude.report, accounts: [...claude.report.accounts, { id: 1 }] };
    const doctor = JSON.stringify([...claude.doctor, { label: "no id" }]);
    const rows = paceRows({ claude: { computedAt: NOW, report: JSON.stringify(report), doctor }, codex: null });
    expect(rows[0]?.report.accounts).toEqual(claude.report.accounts);
    expect(rows[0]?.doctor).toEqual(claude.doctor);
  });

  it("reads an account's paid and active flags, false when missing", () => {
    const accounts = claude.report.accounts.map(({ paid: _p, active: _a, ...a }) => a);
    const rows = paceRows({ claude: { computedAt: NOW, report: JSON.stringify({ ...claude.report, accounts }) }, codex: null });
    expect(rows[0]?.report.accounts.every((a) => !a.paid && !a.active)).toBe(true);
    expect(claude.report.accounts.find((a) => a.paid)?.label).toBe("Claude 3");
    expect(claude.report.accounts.find((a) => a.active)?.label).toBe("Claude 4");
  });

  it("keeps good rates, series points and forecast parts, dropping bad ones", () => {
    const report = {
      ...claude.report,
      rates: { now: { rate: 1, hours: 1 }, d1: { rate: 2 }, d3: { rate: 2.5, hours: 72 }, d7: "x" },
      series: [{ at: NOW, rate: 2 }, { at: NOW, rate: "2" }, { at: NOW + 1, rate: null }],
      forecast: { atBurn: [{ at: NOW, room: 5 }, { at: "t", room: 1 }], atIdeal: "no", extra: [{ from: 1, to: 2 }], dry: [{ from: 1 }], resets: [3, "4"], credits: [5] },
    };
    const r = paceRows({ claude: { computedAt: NOW, report: JSON.stringify(report) }, codex: null })[0]?.report;
    expect(r?.rates).toEqual({ now: { rate: 1, hours: 1 }, d1: null, d3: { rate: 2.5, hours: 72 }, d7: null });
    expect(r?.series).toEqual([{ at: NOW, rate: 2 }, { at: NOW + 1, rate: null }]);
    expect(r?.forecast).toEqual({ atBurn: [{ at: NOW, room: 5 }], atIdeal: [], extra: [{ from: 1, to: 2 }], dry: [], resets: [3], credits: [5] });
  });

  it("reads a new-shape report with every field: band, onExtra, A$ per hour, rates with hours, the ledger's A$ budget", () => {
    const r = paceRows({ claude: stored(claude), codex: null })[0]?.report;
    expect(r).toMatchObject({ bandLow: 2.73, bandHigh: 5.21, onExtra: false, extraAudPerHour: 0 });
    expect(r?.rates?.d7).toEqual({ rate: 4.4, hours: 168 });
    expect(r?.ledger?.budget).toEqual({ budgetAud: 20_000, spentAud: 5_214.37, leftAud: 14_785.63, by: NOW + 13 * 86_400_000, audPerHour: 152.4 });
    const on = { ...claude.report, onExtra: true, extraAudPerHour: 12 };
    expect(paceRows({ claude: { computedAt: NOW, report: JSON.stringify(on) }, codex: null })[0]?.report).toMatchObject({ onExtra: true, extraAudPerHour: 12 });
  });

  it("reads the ledger, dropping a bad credit; a budget not in A$ is none; a ledger without its ideal is none", () => {
    const ledger = claude.report.ledger;
    if (!ledger) throw new Error("fixture has a Claude ledger");
    const credits = [{ account: "c1", label: "Claude 1", expires: NOW, at: null, worth: 0, lapse: true }, { account: "c2" }];
    const r = paceRows({ claude: { computedAt: NOW, report: JSON.stringify({ ...claude.report, ledger: { ...ledger, credits } }) }, codex: null })[0]?.report;
    expect(r?.ledger).toEqual({ ...ledger, credits: [{ ...credits[0], atBurn: null }] });
    const x3 = { account: "x3", label: "Codex 3", expires: NOW, at: NOW - 1, worth: 95, lapse: false, atBurn: NOW - 2 };
    const read = paceRows({ claude: { computedAt: NOW, report: JSON.stringify({ ...claude.report, ledger: { ...ledger, credits: [x3], creditGain: { atBurn: 0, atIdeal: 345.6 }, supply: 1.7 } }) }, codex: null })[0]?.report;
    expect(read?.ledger).toMatchObject({ supply: 1.7, creditGain: { atBurn: 0, atIdeal: 345.6 }, credits: [x3] });
    const usd = { ...ledger, budget: { pct: 850, usd: 13_500, rate: 1.9, by: NOW } };
    expect(paceRows({ claude: { computedAt: NOW, report: JSON.stringify({ ...claude.report, ledger: usd }) }, codex: null })[0]?.report.ledger?.budget).toBeNull();
    const { ideal: _i, ...noIdeal } = ledger;
    expect(paceRows({ claude: { computedAt: NOW, report: JSON.stringify({ ...claude.report, ledger: noIdeal }) }, codex: null })[0]?.report.ledger).toBeNull();
  });

  // Synthetic stored rows in the shape from before the 18 Oct ideal fix (invented values, see the fixture): the shape the
  // board reads for one poll after the runner restarts.
  it("reads stored reports from before the 18 Oct ideal fix: onExtra false, the old ideal as the band top, no verdict, old rates not yet", () => {
    const rows = paceRows(storedOld);
    expect(rows.map((r) => r.kind)).toEqual(["claude", "codex"]);
    const [c, x] = rows.map((r) => r.report);
    expect(c).toMatchObject({ onExtra: false, extraAudPerHour: 0, bandLow: 3.85, bandHigh: 4.6, rates: { now: null, d1: null, d3: null, d7: null } });
    expect(x).toMatchObject({ onExtra: false, bandHigh: 2.4 });
    expect(c?.ledger).toMatchObject({ ideal: 4.6, budget: null });
    expect(c?.ledger && "verdict" in c.ledger).toBe(false);
    expect(c && "usdPerPct" in c).toBe(false);
    // The old forecast's at-safe line is not the ideal's, so it is left out; the at-burn line still draws.
    expect(c?.forecast?.atIdeal).toEqual([]);
    expect(c?.forecast?.atBurn.length).toBeGreaterThan(0);
    expect(x?.ledger?.credits.length).toBeGreaterThan(0);
    // From before the credit worth fix: no supply, no claim at today's burn, no worth.
    expect(x?.ledger?.supply).toBeNull();
    expect(x?.ledger?.creditGain).toBeNull();
    expect(x?.ledger?.credits[0]).toMatchObject({ atBurn: null });
  });

  it("drops a forecast with no line to draw", () => {
    const report = { ...claude.report, forecast: { atBurn: [], atIdeal: [] } };
    expect(paceRows({ claude: { computedAt: NOW, report: JSON.stringify(report) }, codex: null })[0]?.report.forecast).toBeNull();
  });
});
