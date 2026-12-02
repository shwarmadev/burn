import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import type { DoctorCards } from "./sampler";
import { APPLE_EPOCH } from "./usage";
import { CREDIT_POLL_MS, createSampler, fromUsd, toUsd } from "./sampler";
import type { CreditState } from "./credits";
import type { SpendReading } from "./spend";
import { memoryStore } from "./store";

const apple = (ms: number) => ms / 1000 - APPLE_EPOCH;

function fcDir(now: number, pct: { claude: number; codex: number }, claudeSeen = now, dir = mkdtempSync(join(tmpdir(), "pace-sampler-"))) {
  writeFileSync(
    join(dir, "config.json"),
    JSON.stringify({
      claude_profiles: [{ account_uuid: "c1", email: "anna@example.com", accessToken: "SECRET-A" }],
      codex: { active_account_id: "x1", profiles: [{ account_id: "x1", email: "cara@example.com", plan: "pro" }] },
    }),
  );
  const meter = (p: number) => ({ utilization: p, resetsAt: apple(now + 3 * 86_400_000) });
  writeFileSync(join(dir, "native-claude-cache.json"), JSON.stringify({ accounts: { c1: { updatedAt: apple(claudeSeen), usage: { weekly: meter(pct.claude), fiveHour: meter(10) } } } }));
  writeFileSync(join(dir, "native-codex-cache.json"), JSON.stringify({ accounts: { x1: { updatedAt: apple(now), usage: { weekly: meter(pct.codex) } } } }));
  return dir;
}

describe("pace sampler", () => {
  it("stores one sample per account and a report per provider, at most once per sampleMs", async () => {
    const store = memoryStore();
    const now = Date.parse("2026-10-15T00:00:00Z");
    const dir = fcDir(now, { claude: 40, codex: 20 });
    const s = createSampler({ store, fcDir: dir, codexHome: join(dir, "no-codex"), sampleMs: 300_000, keepMs: 35 * 86_400_000 });
    expect(await s.maybeSample(now)).toEqual({ sampled: 2 });
    expect(await s.maybeSample(now + 60_000)).toBeNull();
    expect(store.all()).toHaveLength(2);

    const reports = await store.paceReports.get();
    expect(reports.map((r) => r.kind).sort()).toEqual(["claude", "codex"]);
    const claude = reports.find((r) => r.kind === "claude");
    expect(claude?.report.accounts.map((a) => a.id)).toEqual(["c1"]);
    expect(claude?.report.fiveHour).not.toBeUndefined();
    expect(claude?.doctor.map((d) => d.id)).toEqual(["c1"]);
    const text = JSON.stringify(reports);
    expect(text).not.toContain("SECRET-A");
    expect(text).not.toContain("@example.com");
  });

  it("measures a burn once samples span enough time", async () => {
    const store = memoryStore();
    const t0 = Date.parse("2026-10-15T00:00:00Z");
    for (let h = 0; h <= 8; h++) {
      const now = t0 + h * 3_600_000;
      const sampler = createSampler({ store, fcDir: fcDir(now, { claude: 10 + h, codex: 5 }), codexHome: "", sampleMs: 300_000, keepMs: 35 * 86_400_000 });
      await sampler.maybeSample(now);
    }
    const claude = (await store.paceReports.get()).find((r) => r.kind === "claude");
    expect(claude?.report.burn).toBeCloseTo(1, 1);
  });

  it("stores the board's extras: 1 hour, 24 hour, 3 day and 7 day rates, the last 24 hours and a 14 day forecast", async () => {
    const store = memoryStore();
    const t0 = Date.parse("2026-10-15T00:00:00Z");
    const H = 3_600_000;
    const dir = fcDir(t0, { claude: 0, codex: 0 });
    const weekReads: number[] = [];
    const range = store.samples.range;
    store.samples.range = async (q) => {
      if (q.from < q.to - 3 * 86_400_000) weekReads.push(q.to);
      return range(q);
    };
    const raised: string[] = [];
    const cards = { raise: async (c: { q: string }) => (raised.push(c.q), `k${raised.length}`), done: async () => undefined };
    // The Factory's runs: Claude's add up to the measured 42% (0.25%/h for 7 days), Codex's to far under its 16.8%.
    const factoryWeekPct = async () => ({ claude: 42, codex: 5, capped: false, covered: true });
    const s = createSampler({ store, fcDir: dir, codexHome: "", sampleMs: 300_000, keepMs: 35 * 86_400_000, cards, factoryWeekPct, log: async () => {} });
    // Claude rising 0.25%/h and Codex 0.1%/h for 8 days: read every 3 hours, then every 10 min for the last 4 hours.
    const end = t0 + 8 * 24 * H;
    const ticks: number[] = [];
    for (let t = t0; t < end - 4 * H; t += 3 * H) ticks.push(t);
    for (let t = end - 4 * H; t <= end; t += 10 * 60_000) ticks.push(t);
    for (const now of ticks) {
      const h = (now - t0) / H;
      fcDir(now, { claude: h * 0.25, codex: h * 0.1 }, now, dir);
      await s.maybeSample(now);
    }
    // The 7 day read runs at most once an hour, not every sample: 4 or 5 times over the last 4 hours' 25 samples.
    expect(weekReads.filter((at) => at > end - 4 * H - 2 * 86_400_000 + H).length).toBeLessThanOrEqual(5);
    expect(weekReads.length).toBeLessThan(ticks.length);
    const reports = await store.paceReports.get();
    const claude = reports.find((r) => r.kind === "claude")?.report;
    const codex = reports.find((r) => r.kind === "codex")?.report;
    expect(claude?.rates?.now?.rate).toBeCloseTo(0.25, 2);
    expect(claude?.rates?.d1?.rate).toBeCloseTo(0.25, 2);
    expect(claude?.rates?.d3?.rate).toBeCloseTo(0.25, 2);
    expect(claude?.rates?.d7).toEqual({ rate: expect.closeTo(0.25, 2), hours: 168 });
    expect(codex?.rates?.d7?.rate).toBeCloseTo(0.1, 2);
    expect(claude?.series).toHaveLength(97);
    expect(claude?.series?.at(-1)).toEqual({ at: end, rate: expect.closeTo(0.25, 2) });
    expect(claude?.forecast?.atBurn[0]).toEqual({ at: end, room: 95 - 48 });
    expect(claude?.forecast?.atIdeal).toHaveLength(14 * 12 + 1);
    // Pool % used: 24h at 0.25%/h on a one-account pool, and tonight from 18:00 Sydney (07:00 UTC) to 00:00 UTC.
    expect(claude?.used?.d1).toBeCloseTo(6, 1);
    expect(claude?.used?.tonight).toBeCloseTo(17 * 0.25, 1);
    expect(claude?.used?.tonightFrom).toBe(end - 17 * H);
    // Calibration: no logged work (no readTokens), so the run rate is estimating and there is nothing to check yet.
    expect(claude?.estimates?.runUsdPerPct).toEqual({ value: null, basis: "estimating" });
    expect(reports.flatMap((r) => r.doctor).filter((d) => d.calibration)).toEqual([]);
    expect(raised.filter((q) => q.includes("run cost"))).toEqual([]);
    // Each sample finds both ideals by simulation (burn.ts idealPace): seconds under a full parallel run.
  }, 30_000);

  it("calibration reads at the estimated run rate: Codex's from its logged work, none for Claude while estimating", async () => {
    const store = memoryStore();
    const t0 = Date.parse("2026-10-15T00:00:00Z");
    const H = 3_600_000;
    const dir = fcDir(t0, { claude: 0, codex: 0 });
    const raised: string[] = [];
    const cards = { raise: async (c: { q: string }) => (raised.push(c.q), `k${raised.length}`), done: async () => undefined };
    const end = t0 + 8 * 24 * H;
    const last = end - 4 * H;
    // Codex works alone for the last 4 hours: US$4 an hour of logged work moving its week 2% an hour, so US$2 per 1%.
    const work = [0, 1, 2, 3].map((i) => ({ at: last + i * H + 30 * 60_000, usd: 4 }));
    const s = createSampler({
      store,
      fcDir: dir,
      codexHome: "",
      sampleMs: 300_000,
      keepMs: 35 * 86_400_000,
      cards,
      factoryWeekPct: async () => ({ claude: 40, codex: 5, capped: false, covered: true }),
      readTokens: (now) => ({ claude: [], codex: work.filter((u) => u.at <= now) }),
      log: async () => {},
    });
    const ticks: number[] = [];
    for (let t = t0; t < last; t += 3 * H) ticks.push(t);
    for (let t = last; t <= end; t += 10 * 60_000) ticks.push(t);
    for (const now of ticks) {
      const h = (Math.min(now, last) - t0) / H;
      const codex = h * 0.1 + Math.max(0, now - last) / H * 2;
      fcDir(now, { claude: h * 0.25, codex: Math.round(codex * 10) / 10 }, now, dir);
      await s.maybeSample(now);
    }
    const reports = await store.paceReports.get();
    const codex = reports.find((r) => r.kind === "codex");
    const claude = reports.find((r) => r.kind === "claude");
    expect(codex?.report.estimates?.runUsdPerPct).toEqual({ value: 2, basis: "estimated from 1 day" });
    expect(claude?.report.estimates?.runUsdPerPct).toEqual({ value: null, basis: "estimating" });
    const rows = reports.flatMap((r) => r.doctor).filter((d) => d.calibration);
    expect(rows.map((d) => [d.id, d.fresh, d.calibration?.usdPerPct])).toEqual([["calibration:codex", false, 2]]);
    expect(raised).toHaveLength(1);
    expect(raised[0]).toContain("Codex run cost looks off: at the estimated US$2 API-eq per 1%");
  }, 30_000);

  it("Codex on a plan still estimating (all Pro Max, no Pro yardstick) keeps its readings and ideal", async () => {
    const store = memoryStore();
    const t0 = Date.parse("2026-10-15T00:00:00Z");
    const H = 3_600_000;
    const dir = fcDir(t0, { claude: 0, codex: 0 });
    const promax = () =>
      writeFileSync(
        join(dir, "config.json"),
        JSON.stringify({
          claude_profiles: [{ account_uuid: "c1", email: "anna@example.com", accessToken: "SECRET-A" }],
          codex: { active_account_id: "x1", profiles: [{ account_id: "x1", email: "cara@example.com", plan: "promax" }] },
        }),
      );
    const s = createSampler({ store, fcDir: dir, codexHome: "", sampleMs: 300_000, keepMs: 35 * 86_400_000, log: async () => {} });
    for (let now = t0; now <= t0 + 3 * H; now += 10 * 60_000) {
      fcDir(now, { claude: 10, codex: ((now - t0) / H) * 2 }, now, dir);
      promax();
      await s.maybeSample(now);
    }
    const codex = (await store.paceReports.get()).find((r) => r.kind === "codex")?.report;
    expect(codex?.estimates?.sizes).toEqual([{ plan: "Pro Max", size: null, basis: "not yet measured" }]);
    expect(codex?.state).not.toBe("stale");
    expect(codex?.pool).toBe(1);
    expect(codex?.accounts.map((a) => [a.inPool, a.size])).toEqual([[true, 1]]);
    expect(codex?.rates?.now?.rate).toBeCloseTo(2, 1);
    expect(codex?.ledger?.ideal).toBeGreaterThan(0);
  });

  it("calibration: no rows before a full week of priced runs or on a capped read, and one read an hour", async () => {
    const store = memoryStore();
    const now = Date.parse("2026-10-15T00:00:00Z");
    const reads: number[] = [];
    let answer = { claude: 0, codex: 0, capped: false, covered: false };
    const s = createSampler({
      store,
      fcDir: fcDir(now, { claude: 40, codex: 20 }),
      codexHome: "",
      sampleMs: 1,
      keepMs: 35 * 86_400_000,
      factoryWeekPct: async (from) => (reads.push(from), answer),
      log: async () => {},
    });
    const calibrationRows = async () => (await store.paceReports.get()).flatMap((r) => r.doctor.filter((d) => d.calibration));
    await s.maybeSample(now);
    await s.maybeSample(now + 60_000);
    expect(reads).toEqual([now - 7 * 86_400_000]);
    expect(await calibrationRows()).toEqual([]);
    answer = { ...answer, covered: true, capped: true };
    await s.maybeSample(now + 3_600_000);
    expect(reads).toHaveLength(2);
    expect(await calibrationRows()).toEqual([]);
  });

  it("a failed calibration read is logged and the sample still stores its reports", async () => {
    const store = memoryStore();
    const logs: string[] = [];
    const now = Date.parse("2026-10-15T00:00:00Z");
    const s = createSampler({
      store,
      fcDir: fcDir(now, { claude: 40, codex: 20 }),
      codexHome: "",
      sampleMs: 1,
      keepMs: 35 * 86_400_000,
      factoryWeekPct: async () => Promise.reject(new Error("convex down")),
      log: async (kind) => void logs.push(kind),
    });
    expect(await s.maybeSample(now)).toMatchObject({ sampled: 2 });
    expect((await store.paceReports.get()).map((r) => r.kind).sort()).toEqual(["claude", "codex"]);
    expect(logs).toContain("pace.calibrationFailed");
  });

  it("leaves every rate out with under an hour of samples", async () => {
    const store = memoryStore();
    const now = Date.parse("2026-10-15T00:00:00Z");
    await createSampler({ store, fcDir: fcDir(now, { claude: 40, codex: 20 }), codexHome: "", sampleMs: 1, keepMs: 35 * 86_400_000 }).maybeSample(now);
    const claude = (await store.paceReports.get()).find((r) => r.kind === "claude")?.report;
    expect(claude?.rates).toEqual({ now: null, d1: null, d3: null, d7: null });
    // No burn yet (one reading), so the forecast follows the estimate from this week's total.
    expect(claude?.forecast?.atBurn[0]?.room).toBe(55);
  });

  it("says why when Control has no files", async () => {
    const store = memoryStore();
    const s = createSampler({ store, fcDir: mkdtempSync(join(tmpdir(), "pace-empty-")), codexHome: "", sampleMs: 1, keepMs: 1 });
    expect(await s.maybeSample(Date.now())).toMatchObject({ sampled: 0 });
    expect(store.all()).toHaveLength(0);
  });

  it("a stale account raises one runner decide card per stale spell and closes it when fresh again", async () => {
    const store = memoryStore();
    const t0 = Date.parse("2026-10-15T00:00:00Z");
    const MIN = 60_000;
    const calls: string[] = [];
    let n = 0;
    const cards: DoctorCards = {
      raise: async (card) => {
        calls.push(`raise ${card.q} | ${card.pick}`);
        return `card-${++n}`;
      },
      done: async (cardId) => void calls.push(`done ${cardId}`),
    };
    const seen = t0 - 40 * MIN;
    // A fresh sampler each time: the open card id must survive a runner restart, so it lives on the stored report.
    for (const [now, claudeSeen] of [[t0, seen], [t0 + 5 * MIN, seen], [t0 + 10 * MIN, t0 + 9 * MIN], [t0 + 15 * MIN, t0 + 14 * MIN]] as const) {
      const s = createSampler({ store, fcDir: fcDir(now, { claude: 40, codex: 20 }, claudeSeen), codexHome: "", sampleMs: 1, keepMs: 35 * 86_400_000, cards, log: async () => {} });
      await s.maybeSample(now);
      if (now === t0 + 5 * MIN) expect((await store.paceReports.get()).find((r) => r.kind === "claude")?.doctor[0]?.cardId).toBe("card-1");
    }
    expect(calls).toEqual(["raise Control has not read Claude 1 for 40 min. | Open Control and check the login.", "done card-1"]);
    expect((await store.paceReports.get()).find((r) => r.kind === "claude")?.doctor[0]?.cardId).toBeUndefined();
  });

  it("a failed raise or close is logged, never stops the sample, and is tried again next time", async () => {
    const store = memoryStore();
    const t0 = Date.parse("2026-10-15T00:00:00Z");
    const MIN = 60_000;
    const logs: string[] = [];
    let fail = true;
    const cards: DoctorCards = {
      raise: async () => {
        if (fail) throw new Error("card_rule: rowId");
        return "card-1";
      },
      done: async () => {
        throw new Error("network");
      },
    };
    const at = (now: number, claudeSeen: number) => createSampler({ store, fcDir: fcDir(now, { claude: 40, codex: 20 }, claudeSeen), codexHome: "", sampleMs: 1, keepMs: 35 * 86_400_000, cards, log: async (kind) => void logs.push(kind) });
    expect(await at(t0, t0 - 40 * MIN).maybeSample(t0)).toEqual({ sampled: 2 });
    fail = false;
    await at(t0 + 5 * MIN, t0 - 40 * MIN).maybeSample(t0 + 5 * MIN);
    expect((await store.paceReports.get()).find((r) => r.kind === "claude")?.doctor[0]?.cardId).toBe("card-1");
    await at(t0 + 10 * MIN, t0 + 9 * MIN).maybeSample(t0 + 10 * MIN);
    // The close failed: the card id stays on the fresh row so the next sample closes it.
    expect((await store.paceReports.get()).find((r) => r.kind === "claude")?.doctor[0]?.cardId).toBe("card-1");
    expect(logs.filter((k) => k !== "pace.firstReadings")).toEqual(["pace.doctorCardFailed", "pace.doctorCardFailed"]);
  });

  it("fills Claude's time before its first sample from Control's decision log, as the old engine did", async () => {
    const store = memoryStore();
    const now = Date.parse("2026-10-15T00:00:00Z");
    const dir = fcDir(now, { claude: 34, codex: 5 });
    const lines = [24, 18, 12, 6].map((h) => JSON.stringify({ time: new Date(now - h * 3_600_000).toISOString(), accounts: [{ account_uuid: "c1", weekly: 34 - h, freshness: "fresh" }] }));
    writeFileSync(join(dir, "claude-decision-log.jsonl"), `${lines.join("\n")}\n`);
    await createSampler({ store, fcDir: dir, codexHome: "", sampleMs: 1, keepMs: 35 * 86_400_000 }).maybeSample(now);
    expect((await store.paceReports.get()).find((r) => r.kind === "claude")?.report.burn).toBeCloseTo(1, 1);
  });

  it("a dense decision log still stores a report under core's 64000 character limit, without per-account history", async () => {
    const store = memoryStore();
    const now = Date.parse("2026-10-15T00:00:00Z");
    // Five Claude accounts as on the server, each a week from its reset (the longest projected track), plus the forecast.
    const ids = ["c1", "c2", "c3", "c4", "c5"];
    const dir = mkdtempSync(join(tmpdir(), "pace-dense-"));
    writeFileSync(join(dir, "config.json"), JSON.stringify({ claude_profiles: ids.map((id) => ({ account_uuid: id, email: `${id}@example.com` })), codex: { profiles: [] } }));
    const meter = (p: number) => ({ utilization: p, resetsAt: apple(now + 7 * 86_400_000 - 60_000) });
    writeFileSync(join(dir, "native-claude-cache.json"), JSON.stringify({ accounts: Object.fromEntries(ids.map((id) => [id, { updatedAt: apple(now), usage: { weekly: meter(34), fiveHour: meter(10) } }])) }));
    // One line a minute for two days, as the server's log runs.
    const lines = Array.from({ length: 2 * 24 * 60 }, (_, i) => {
      const h = (2 * 24 * 60 - i) / 60;
      return JSON.stringify({ time: new Date(now - h * 3_600_000).toISOString(), accounts: ids.map((id) => ({ account_uuid: id, weekly: Math.max(0, 34 - h), freshness: "fresh" })) });
    });
    writeFileSync(join(dir, "claude-decision-log.jsonl"), `${lines.join("\n")}\n`);
    await createSampler({ store, fcDir: dir, codexHome: "", sampleMs: 1, keepMs: 35 * 86_400_000 }).maybeSample(now);
    const claude = (await store.paceReports.get()).find((r) => r.kind === "claude");
    expect(claude?.report.burn).toBeCloseTo(5, 1);
    expect(claude?.report.forecast?.atBurn.length).toBe(14 * 12 + 1);
    expect(claude?.report.series).toHaveLength(97);
    // Room under the limit for the doctor rows and growth (raised from 48,000 for the ledger's creditGain and supply, 19 Oct).
    expect(JSON.stringify(claude?.report).length).toBeLessThan(49_000);
    expect(claude?.report.accounts[0]).not.toHaveProperty("history");
  });

  describe("Claude credits and extra spend", () => {
    const MIN = 60_000;
    const reading = (account: string, at: number, usedMinor: number, currency = "USD"): SpendReading => ({ account, hour: 0, at, usedMinor, peakMinor: null, limitMinor: 50_000, currency, decimals: 2, enabled: true });
    const ok = (now: number): CreditState => ({ expiries: [], knownAt: now, error: null, week: { pct: 40, at: now }, spendAt: now });

    it("polls every 30 min, stores at most one US$ reading per account per hour, and Claude's burn counts the spend", async () => {
      const t0 = Date.parse("2026-10-15T00:00:00Z");
      const polls: number[] = [];
      let used = 0;
      const store = memoryStore();
      const dir = fcDir(t0, { claude: 40, codex: 5 });
      const s = createSampler({
        store,
        fcDir: dir,
        codexHome: "",
        sampleMs: 5 * MIN,
        keepMs: 35 * 86_400_000,
        pollCredits: async (_known, ids, now) => {
          polls.push(now);
          used += 2360; // US$23.60 a poll
          return { credits: new Map(ids.map((id) => [id, ok(now)])), spend: ids.map((id) => reading(id, now, used)) };
        },
      });
      for (let m = 0; m <= 8 * 60; m += 5) {
        fcDir(t0 + m * MIN, { claude: 40, codex: 5 }, t0 + m * MIN, dir); // Control keeps reading, with no weekly rise
        await s.maybeSample(t0 + m * MIN);
      }
      expect(polls.slice(0, 5).map((p) => (p - t0) / MIN)).toEqual([0, 30, 60, 90, 120]);
      expect(polls).toHaveLength(17);
      const stored = await store.spend.range({ account: "c1", from: 0 });
      expect(stored.slice(0, 3).map((r) => [(r.at - t0) / MIN, r.usedUsd, r.limitUsd])).toEqual([
        [0, 23.6, 500],
        [60, 70.8, 500],
        [120, 118, 500],
      ]);
      expect(stored).toHaveLength(9);
      const claude = (await store.paceReports.get()).find((r) => r.kind === "claude");
      // US$47.20 of spend an hour with no weekly rise and no logged work (no readTokens), so no US$ per 1% estimate:
      // the spend cannot be turned into %, stays out of the burn, and the board says so instead of using a guess.
      expect(claude?.report.measured).toBe(true);
      expect(claude?.report.burn).toBe(0);
      expect(claude?.report.estimates?.usdPerPct).toEqual({ value: null, basis: "estimating" });
      expect(claude?.report.ledger?.budget?.audPerHour).toBeNull();
      // 97 samples, each finding both ideals by simulation (burn.ts idealPace): seconds, not the default 5.
    }, 30_000);

    it("estimates US$ per 1% from the logged work per % moved, and the board carries it with its basis", async () => {
      const t0 = Date.parse("2026-10-15T00:00:00Z");
      const H = 60 * MIN;
      let used = 0;
      const store = memoryStore();
      const dir = fcDir(t0, { claude: 30, codex: 5 });
      // 4 hours on the week (2% an hour for US$40 of work), then 4 on extra usage (US$47.20 an hour for US$40 of work).
      const work = Array.from({ length: 8 }, (_, h) => ({ at: t0 + h * H + 10 * MIN, usd: 40 }));
      const s = createSampler({
        store,
        fcDir: dir,
        codexHome: "",
        sampleMs: 5 * MIN,
        keepMs: 35 * 86_400_000,
        readTokens: (now) => ({ claude: work.filter((u) => u.at <= now), codex: [] }),
        pollCredits: async (_known, ids, now) => {
          if (now >= t0 + 4 * H) used += 2360;
          return { credits: new Map(ids.map((id) => [id, ok(now)])), spend: ids.map((id) => reading(id, now, used)) };
        },
      });
      for (let m = 0; m <= 8 * 60; m += 5) {
        const at = t0 + m * MIN;
        fcDir(at, { claude: 30 + Math.min(m, 240) / 30, codex: 5 }, at, dir);
        await s.maybeSample(at);
      }
      const claude = (await store.paceReports.get()).find((r) => r.kind === "claude")?.report;
      const est = claude?.estimates?.usdPerPct;
      expect(est?.basis).toBe("estimated from 1 day");
      // US$40 of work moves the week 2% an hour, so US$20 per 1%: extra usage is billed at API prices. The extra-usage
      // spend (US$47.20 an hour) does not move the estimate.
      expect(est?.value).toBe(20);
      expect(claude?.estimates?.runUsdPerPct).toEqual({ value: 20, basis: "estimated from 1 day" });
      expect(claude?.ledger?.budget?.audPerHour).not.toBeNull();
    }, 30_000);

    it("converts a non-US$ reading at spend.usdPerAud and skips a currency with no rate", () => {
      expect(toUsd(reading("a", 1, 10_000, "AUD"), (c) => (c === "AUD" ? 0.66 : null))).toEqual({ account: "a", at: 1, usedUsd: 66, limitUsd: 330 });
      expect(toUsd(reading("a", 1, 10_000, "EUR"), () => null)).toBeNull();
      expect(fromUsd({ account: "a", at: 3_600_001, usedUsd: 66 })).toEqual({ account: "a", hour: 3_600_000, at: 3_600_001, usedMinor: 6600, peakMinor: null, limitMinor: null, currency: "USD", decimals: 2, enabled: true });
    });

    it("an account with no working token reads stale in the doctor and raises one card naming why, with no token in it", async () => {
      const now = Date.parse("2026-10-15T00:00:00Z");
      const store = memoryStore();
      const raised: string[] = [];
      const cards: DoctorCards = { raise: async (c) => (raised.push(`${c.q} | ${c.pick}`), "card-1"), done: async () => undefined };
      const s = createSampler({
        store,
        fcDir: fcDir(now, { claude: 40, codex: 5 }),
        codexHome: "",
        sampleMs: 1,
        keepMs: 35 * 86_400_000,
        cards,
        pollCredits: async (_known, ids) => ({ credits: new Map(ids.map((id) => [id, { expiries: null, knownAt: null, error: "token expired; not refreshed", week: null, spendAt: null }])), spend: [] }),
      });
      await s.maybeSample(now);
      const row = (await store.paceReports.get()).find((r) => r.kind === "claude")?.doctor[0];
      expect(row).toMatchObject({ id: "c1", fresh: false, tokenProblem: "its saved login expired", cardId: "card-1" });
      expect(raised).toEqual(["Control has no working Claude token for Claude 1 (its saved login expired), so its extra spend is unread. | Open Control and check the login."]);
    });

    it("a failed poll is logged and the sample still stores its reports; the next poll waits 30 min", async () => {
      const now = Date.parse("2026-10-15T00:00:00Z");
      const store = memoryStore();
      const logs: string[] = [];
      let polls = 0;
      const s = createSampler({
        store,
        fcDir: fcDir(now, { claude: 40, codex: 5 }),
        codexHome: "",
        sampleMs: 1,
        keepMs: 35 * 86_400_000,
        log: async (kind) => void logs.push(kind),
        pollCredits: async () => {
          polls++;
          throw new Error("network down");
        },
      });
      expect(await s.maybeSample(now)).toEqual({ sampled: 2 });
      await s.maybeSample(now + CREDIT_POLL_MS - 1);
      expect(polls).toBe(1);
      expect(logs).toEqual(["pace.creditsFailed", "pace.firstReadings"]);
      expect((await store.paceReports.get()).map((r) => r.kind).sort()).toEqual(["claude", "codex"]);
    });
  });

  it("stores the capacity ledger, the band and Claude's budget in A$, and logs each account's first reading once", async () => {
    const store = memoryStore();
    const t0 = Date.parse("2026-10-15T00:00:00Z");
    const H = 3_600_000;
    const dir = fcDir(t0, { claude: 0, codex: 0 });
    const logged: Array<{ kind: string; data: Record<string, unknown> }> = [];
    const log = async (kind: string, data: Record<string, unknown>) => void logged.push({ kind, data });
    const s = createSampler({ store, fcDir: dir, codexHome: "", sampleMs: 300_000, keepMs: 35 * 86_400_000, log });
    for (let now = t0; now <= t0 + 6 * H; now += 30 * 60_000) {
      fcDir(now, { claude: ((now - t0) / H) * 0.5, codex: 1 }, now, dir);
      await s.maybeSample(now);
    }
    const reports = await store.paceReports.get();
    const claude = reports.find((r) => r.kind === "claude")?.report;
    const codex = reports.find((r) => r.kind === "codex")?.report;
    // One Max account and no extra-usage history: no US$ per 1% yet, so the A$30k budget cannot join the ideal and
    // both ends are the weekly limit; the budget still shows in A$, with no A$/h.
    expect(Math.abs((claude?.bandHigh ?? 0) - (claude?.bandLow ?? 0))).toBeLessThanOrEqual(0.011);
    expect(claude?.ledger?.budget?.audPerHour).toBeNull();
    expect(claude?.ledger?.ideal).toBe(claude?.bandHigh);
    expect(claude?.ledger?.budget).toMatchObject({ budgetAud: 30000, spentAud: 0, leftAud: 30000 });
    expect(claude).toMatchObject({ onExtra: false, extraAudPerHour: 0 });
    expect(codex?.ledger?.budget).toBeNull();
    // One Codex account and no credits: both ends are its weekly limit (the ideal on a 0.01 grid).
    expect(Math.abs((codex?.bandHigh ?? 0) - (codex?.bandLow ?? 0))).toBeLessThanOrEqual(0.011);
    // Nothing the spec removed is stored.
    for (const gone of ["budget", "bare", "plan", "atRisk", "usdPerPct"]) expect(claude).not.toHaveProperty(gone);
    for (const gone of ["cost", "costText", "verdict", "ceiling", "needed", "clamped", "subs"]) expect(claude?.ledger).not.toHaveProperty(gone);
    const firsts = logged.filter((l) => l.kind === "pace.firstReadings");
    expect(firsts).toHaveLength(1);
    expect(firsts[0]?.data).toEqual({ c1: t0, x1: t0 });
  });
});
