import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { beforeEach, describe, expect, it } from "vitest";
import { APPLE_EPOCH } from "../factory/runner/src/pace/usage";
import { createEngine, createTokens, menuTitle, type Reports } from "./engine";
import { nodeHost, type Answer } from "./test/node-host";

const MIN = 60_000;
const apple = (ms: number) => ms / 1000 - APPLE_EPOCH;
const now = Date.parse("2026-10-28T03:00:00Z");
const TOKEN = "sk-ant-oat01-TEST-SECRET";

/** A Control folder (sampler.test.ts's shape) with a saved login for c1 that expires in a day. */
function fcDir(at: number, pct: { claude: number; five: number; codex: number }, dir = mkdtempSync(join(tmpdir(), "burn-engine-"))) {
  writeFileSync(
    join(dir, "config.json"),
    JSON.stringify({
      claude_profiles: [{ account_uuid: "c1", email: "anna@example.com" }],
      codex: { active_account_id: "x1", profiles: [{ account_id: "x1", email: "cara@example.com", plan: "pro" }] },
    }),
  );
  const meter = (p: number) => ({ utilization: p, resetsAt: apple(at + 3 * 86_400_000) });
  writeFileSync(join(dir, "native-claude-cache.json"), JSON.stringify({ accounts: { c1: { updatedAt: apple(at), usage: { weekly: meter(pct.claude), fiveHour: meter(pct.five) } } } }));
  writeFileSync(join(dir, "native-codex-cache.json"), JSON.stringify({ accounts: { x1: { updatedAt: apple(at), usage: { weekly: meter(pct.codex) } } } }));
  mkdirSync(join(dir, "credentials", "claude"), { recursive: true });
  writeFileSync(join(dir, "credentials", "claude", "c1.json"), JSON.stringify({ claudeAiOauth: { accessToken: TOKEN, refreshToken: "REFRESH-SECRET", expiresAt: at + 86_400_000 } }));
  return dir;
}

let host = nodeHost();
const use = (answer?: Answer) => {
  host = nodeHost(answer);
  globalThis.__burn = host;
};
beforeEach(() => use());

const tick = async (e: ReturnType<typeof createEngine>, at: number) => JSON.parse(await e.tick(at)) as { did: { sampled: number } | null; reports: Reports; title: string };

describe("engine", () => {
  it("samples every 5 minutes and answers both reports as core stores them", async () => {
    const dir = fcDir(now, { claude: 40, five: 10, codex: 20 });
    const e = createEngine({ fcDir: dir, codexHome: join(dir, "no-codex") });
    const first = await tick(e, now);
    expect(first.did).toEqual({ sampled: 2 });
    for (const kind of ["claude", "codex"] as const) {
      const r = first.reports[kind];
      expect(r?.computedAt).toBe(now);
      const report = JSON.parse(r?.report ?? "null") as { accounts: Array<{ id: string }>; nowEst: number | null };
      expect(report.accounts.map((a) => a.id)).toEqual([kind === "claude" ? "c1" : "x1"]);
      expect(report.nowEst).toBeNull(); // no 5-hour history yet
      expect(Array.isArray(JSON.parse(r?.doctor ?? "null"))).toBe(true);
    }
    expect((JSON.parse(await e.tick(now + 30_000)) as { title: string }).title).toBe("C ? X ?");
    const again = await tick(e, now + MIN);
    expect(again.did).toBeNull();
    expect(again.reports).toEqual(first.reports);
    expect((await tick(e, now + 5 * MIN)).did).toEqual({ sampled: 2 });
  });

  it("checks credits with the saved access token only, and never shows a secret", async () => {
    use(() => ({ status: 500, body: {} }));
    const dir = fcDir(now, { claude: 40, five: 10, codex: 20 });
    const e = createEngine({ fcDir: dir, codexHome: "" });
    const out = await e.tick(now);
    expect(host.fetched.map((f) => f.url)).toEqual(["https://api.anthropic.com/api/oauth/usage?cedar_ember=1"]);
    expect(host.fetched[0]?.headers.Authorization).toBe(`Bearer ${TOKEN}`);
    expect(host.fetched[0]?.timeoutMs).toBe(20_000);
    const seen = out + JSON.stringify(host.logs);
    for (const secret of [TOKEN, "REFRESH-SECRET", "@example.com"]) expect(seen).not.toContain(secret);
    // Polled at most every 30 minutes.
    await e.tick(now + 10 * MIN);
    expect(host.fetched).toHaveLength(1);
  });

  it("estimates Now from the 5-hour meter once it has a ratio", async () => {
    const dir = mkdtempSync(join(tmpdir(), "burn-engine-"));
    const e = createEngine({ fcDir: dir, codexHome: "" });
    // Two days of 5-minute samples (the weekly meter stays under 100): the 5-hour meter up 1 a sample (12 %/h), the weekly 0.15 a sample.
    let last: Reports | null = null;
    for (let t = now - 2 * 86_400_000, k = 0; t <= now; t += 5 * MIN, k++) {
      fcDir(t, { claude: 0.15 * k, five: (k % 60) + 1, codex: 0 }, dir);
      last = (await tick(e, t)).reports;
    }
    const report = JSON.parse(last?.claude?.report ?? "null") as { nowEst: number | null };
    expect(report.nowEst).toBeCloseTo(1.8, 1);
  }, 60_000);

  it("reports each rate over its full window: two days of history make 3 and 7 days partial lower bounds, not 48 hour rates", async () => {
    const dir = mkdtempSync(join(tmpdir(), "burn-engine-"));
    const e = createEngine({ fcDir: dir, codexHome: "" });
    let last: Reports | null = null;
    for (let t = now - 2 * 86_400_000, k = 0; t <= now; t += 5 * MIN, k++) {
      fcDir(t, { claude: 0.15 * k, five: (k % 60) + 1, codex: 0 }, dir);
      last = (await tick(e, t)).reports;
    }
    type Rate = { rate: number; hours: number; coverage?: number } | null;
    const { rates } = JSON.parse(last?.claude?.report ?? "null") as { rates: { now: Rate; d1: Rate; d3: Rate; d7: Rate } };
    expect(rates.now?.hours).toBe(1);
    expect(rates.d1?.hours).toBe(24);
    expect(rates.d1?.rate).toBeCloseTo(1.8, 1);
    // Burn: 3 and 7 days are the observed 48 hours over their full span, a lower bound with its coverage.
    expect(rates.d3).toMatchObject({ hours: 72, coverage: 66 });
    expect(rates.d3?.rate).toBeCloseTo(1.2, 1);
    expect(rates.d7).toMatchObject({ hours: 168, coverage: 28 });
    expect(rates.d1?.coverage).toBeUndefined();
  }, 60_000);

  it("counts extra-usage spend in Now while every account is full, at the report's US$ per 1%", async () => {
    const dir = mkdtempSync(join(tmpdir(), "burn-engine-"));
    const e = createEngine({ fcDir: dir, codexHome: "" });
    const HOUR = 60 * MIN;
    const full = now - 2 * HOUR;
    // US$5 of logged work a sample (US$60/h) against 1.8 %/h: US$33.33 per 1%. Then c1 is full and on extra usage, US$100/h: 3 %/h.
    const minutes: Array<[number, number]> = [];
    for (let t = now - 2 * 86_400_000; t <= now; t += 5 * MIN) minutes.push([t, 5]);
    e.setOwn(JSON.stringify({ upTo: now, claude: minutes, codex: [] }));
    e.addPeer(JSON.stringify({ upTo: now, claude: [], codex: [] }), 0);
    for (let h = 3; h >= 0; h--) host.store("spend.put", { account: "c1", at: now - h * HOUR, usedUsd: 400 - 100 * h });
    let title = "";
    let last: Reports | null = null;
    for (let t = now - 2 * 86_400_000, k = 0; t <= now; t += 5 * MIN, k++) {
      fcDir(t, t > full ? { claude: 100, five: 100, codex: 0 } : { claude: 0.15 * k, five: (k % 60) + 1, codex: 0 }, dir);
      const out = await tick(e, t);
      last = out.reports;
      title = out.title;
    }
    const report = JSON.parse(last?.claude?.report ?? "null") as { nowEst: number | null; estimates: { usdPerPct: { value: number } }; rates: { now: { rate: number } } };
    expect(report.estimates.usdPerPct.value).toBeCloseTo(33.33, 1);
    expect(report.nowEst).toBeCloseTo(3, 1);
    expect(title).toContain(`C ≈${report.nowEst?.toFixed(1)} X`);
    // The same burn Factory's own 1 hour rate reads.
    expect(report.nowEst).toBeCloseTo(report.rates.now.rate, 1);
  }, 60_000);

  it("holds the laptop's minutes from tails, within a week, and an answer ends an away", () => {
    const e = createEngine({ fcDir: "/nope", codexHome: "" });
    expect(e.addPeer("null", 0)).toBeNull();
    const old = now - 8 * 86_400_000;
    expect(e.addPeer(JSON.stringify({ upTo: now - 5 * MIN, claude: [[old, 1], [now - 20 * MIN, 1]], codex: [] }), 0)).toBe(now - 5 * MIN);
    expect(e.addPeer(JSON.stringify({ upTo: now, claude: [[now - 10 * MIN, 2]], codex: [[now - 9 * MIN, 3]] }), now - 15 * MIN)).toBe(now);
    e.setOwn(JSON.stringify({ upTo: now, claude: [], codex: [] }));
    e.peerAway();
    expect(e.addPeer("null", now)).toBe(now);
  });
});

describe("menuTitle", () => {
  it("shows each provider's Now to one place, like the page", () => {
    expect(menuTitle({ claude: { rate: 2.449 }, codex: null })).toBe("C 2.4 X ?");
    expect(menuTitle({ claude: { rate: 0 }, codex: { rate: 12 } })).toBe("C 0.0 X 12.0");
  });
  it("marks an estimate with ≈, like the page", () => {
    expect(menuTitle({ claude: { rate: 3, est: true }, codex: { rate: 1 } })).toBe("C ≈3.0 X 1.0");
  });
  it("marks a partial Now as at least its rate, rounded down, with its coverage, like the page", () => {
    expect(menuTitle({ claude: { rate: 2.49, coverage: 50 }, codex: { rate: 0.5 } })).toBe("C ≥2.4 50% X 0.5");
    expect(menuTitle({ claude: { rate: 0, coverage: 41 }, codex: null })).toBe("C ≥0.0 41% X ?");
    // The estimate still wins when the engine has one (the engine passes est instead of the partial rate).
    expect(menuTitle({ claude: { rate: 3, est: true }, codex: { rate: 0, belowResolution: true } })).toBe("C ≈3.0 X <1");
  });
  it("reads <1 when the rate is under what the meter can see, like the page", () => {
    expect(menuTitle({ claude: { rate: 4 }, codex: { rate: 0, belowResolution: true } })).toBe("C 4.0 X <1");
  });
});

describe("createTokens", () => {
  it("answers this machine's minutes, and the tail since a time", () => {
    const home = mkdtempSync(join(tmpdir(), "burn-tokens-"));
    const t = createTokens({ claudeDir: join(home, "projects"), codexHome: home });
    expect(JSON.parse(t.since(0))).toBeNull();
    expect(JSON.parse(t.read(now))).toEqual({ upTo: now, claude: [], codex: [] });
    expect(JSON.parse(t.since(now - MIN))).toEqual({ upTo: now, claude: [], codex: [] });
  });
});
