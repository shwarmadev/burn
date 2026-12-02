import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { beforeEach, describe, expect, it } from "vitest";
import type { CreditState } from "../factory/runner/src/pace/credits";
import { CREDIT_POLL_MS } from "../factory/runner/src/pace/sampler";
import type { SpendReading } from "../factory/runner/src/pace/spend";
import { APPLE_EPOCH } from "../factory/runner/src/pace/usage";
import { PEER_CREDITS_FOR, mergeCache, mergeCredits, type PeerReadings, type Polled } from "./peer";
import { createReadingsReader, createEngine, type Reports } from "./engine";
import { overlays, readFileSync } from "./shims/fs";
import { nodeHost, type Answer } from "./test/node-host";

const MIN = 60_000;
const now = Date.parse("2026-10-29T01:15:00Z");
const apple = (ms: number) => ms / 1000 - APPLE_EPOCH;
const BOX_TOKEN = "sk-ant-oat01-BOX-SECRET";
const LAPTOP_TOKEN = "sk-ant-oat01-LAPTOP-SECRET";

let host = nodeHost();
const use = (answer?: Answer) => {
  host = nodeHost(answer);
  globalThis.__burn = host;
};
beforeEach(() => use());

const entry = (at: number, weekly: number) => ({ updatedAt: apple(at), usage: { weekly: { utilization: weekly, resetsAt: apple(now + 86_400_000) } } });
const state = (over: Partial<CreditState> = {}): CreditState => ({ expiries: [], knownAt: now, error: null, week: { pct: 56, at: now }, spendAt: now, ...over });
const spendRow = (account: string, usedMinor: number): SpendReading => ({
  account, hour: Math.floor(now / 3_600_000) * 3_600_000, at: now, usedMinor, peakMinor: null, limitMinor: 300_000_00, currency: "USD", decimals: 2, enabled: true,
});

describe("mergeCache", () => {
  it("takes each account from whichever machine read it last, and keeps every account either lists", () => {
    const mine = { schema_version: 1, accounts: { c3: entry(now - 2 * 86_400_000, 0), c5: entry(now - MIN, 98), only: entry(now, 1) } };
    const theirs = { schema_version: 9, accounts: { c3: entry(now - MIN, 56), c5: entry(now - 3 * 86_400_000, 97), laptopOnly: entry(now, 2) } };
    expect(mergeCache(mine, theirs)).toEqual({
      schema_version: 1,
      accounts: { c3: theirs.accounts.c3, c5: mine.accounts.c5, only: mine.accounts.only, laptopOnly: theirs.accounts.laptopOnly },
    });
  });

  it("keeps the server's reading on a tie, and lets an entry with a time beat one without", () => {
    const mine = { accounts: { a: entry(now, 10), b: { usage: {} } } };
    const theirs = { accounts: { a: entry(now, 20), b: entry(now - 86_400_000, 30) } };
    expect(mergeCache(mine, theirs)).toEqual({ accounts: { a: mine.accounts.a, b: theirs.accounts.b } });
  });

  it("stands either side alone when the other is missing or unreadable", () => {
    const one = { accounts: { a: entry(now, 10) } };
    expect(mergeCache(one, null)).toBe(one);
    expect(mergeCache(one, { accounts: [] })).toBe(one);
    expect(mergeCache(null, one)).toBe(one);
    expect(mergeCache("junk", one)).toBe(one);
    expect(mergeCache(null, null)).toBeNull();
  });
});

describe("mergeCredits", () => {
  const failed = state({ expiries: null, knownAt: null, error: "HTTP 401", week: null, spendAt: null });

  it("gives an account the server could not check the laptop's state and spend, merged over what was known", () => {
    const known = new Map([["c3", state({ knownAt: now - 60 * MIN, expiries: [now + 86_400_000], spendAt: now - 60 * MIN })]]);
    const mine: Polled = { credits: new Map([["c3", failed], ["c5", state({ week: { pct: 98, at: now } })]]), spend: [spendRow("c5", 1)] };
    const laptop = { at: now - 5 * MIN, states: [["c3", state({ knownAt: now - 5 * MIN, expiries: [] })], ["c5", state({ week: { pct: 1, at: now } })]] as Array<[string, CreditState]>, spend: [spendRow("c3", 7), spendRow("c5", 9)] };
    const got = mergeCredits(mine, known, laptop, now);
    expect(got.credits.get("c3")).toEqual(state({ knownAt: now - 5 * MIN, expiries: [] }));
    // The server's own good check stands.
    expect(got.credits.get("c5")?.week?.pct).toBe(98);
    expect(got.spend).toEqual([spendRow("c5", 1), spendRow("c3", 7)]);
  });

  it("keeps the server's failure when the laptop failed too, has no such account, or has stopped", () => {
    const mine: Polled = { credits: new Map([["c4", failed]]), spend: [] };
    const laptop = (states: Array<[string, CreditState]>, at = now) => ({ at, states, spend: [spendRow("c4", 5)] });
    expect(mergeCredits(mine, new Map(), laptop([["c4", state({ error: "token expired; not refreshed" })]]), now)).toEqual(mine);
    expect(mergeCredits(mine, new Map(), laptop([]), now)).toEqual(mine);
    expect(mergeCredits(mine, new Map(), laptop([["c4", state()]], now - PEER_CREDITS_FOR - 1), now)).toEqual(mine);
    expect(mergeCredits(mine, new Map(), null, now)).toBe(mine);
    expect(mergeCredits(mine, new Map(), laptop([["c4", state()]], now - PEER_CREDITS_FOR), now).credits.get("c4")?.error).toBeNull();
  });
});

describe("overlays", () => {
  it("read a path as the overlay says, missing when it answers null", () => {
    const dir = mkdtempSync(join(tmpdir(), "burn-overlay-"));
    const file = join(dir, "f.json");
    writeFileSync(file, "own");
    overlays.set(file, (own) => `${own}+laptop`);
    overlays.set(join(dir, "gone"), () => null);
    overlays.set(join(dir, "new"), (own) => (own === null ? "laptop only" : own));
    try {
      expect(readFileSync(file, "utf8")).toBe("own+laptop");
      expect(() => readFileSync(join(dir, "gone"), "utf8")).toThrow("ENOENT");
      expect(readFileSync(join(dir, "new"), "utf8")).toBe("laptop only");
    } finally {
      for (const k of ["f.json", "gone", "new"]) overlays.delete(join(dir, k));
    }
  });
});

/** A Control folder: Claude c3 and c5 and Codex x1, each read at the given time and %, with a saved login for each Claude account. */
function fcDir(o: { c3: [number, number]; c5: [number, number]; x1: [number, number]; token: string }) {
  const dir = mkdtempSync(join(tmpdir(), "burn-laptop-"));
  writeFileSync(
    join(dir, "config.json"),
    JSON.stringify({
      claude_profiles: [{ account_uuid: "c3", email: "anna@example.com" }, { account_uuid: "c5", email: "bo@example.com" }],
      codex: { active_account_id: "x1", profiles: [{ account_id: "x1", email: "cara@example.com", plan: "pro" }] },
    }),
  );
  writeFileSync(join(dir, "native-claude-cache.json"), JSON.stringify({ schema_version: 1, accounts: { c3: entry(...o.c3), c5: entry(...o.c5) } }));
  writeFileSync(join(dir, "native-codex-cache.json"), JSON.stringify({ schema_version: 1, accounts: { x1: entry(...o.x1) } }));
  mkdirSync(join(dir, "credentials", "claude"), { recursive: true });
  for (const id of ["c3", "c5"]) {
    writeFileSync(join(dir, "credentials", "claude", `${id}.json`), JSON.stringify({ claudeAiOauth: { accessToken: `${o.token}-${id}`, refreshToken: "REFRESH-SECRET", expiresAt: now + 86_400_000 } }));
  }
  return dir;
}

/** Anthropic's usage answer: 200 for the tokens in `good`, 401 otherwise. */
const anthropic = (good: string[]): Answer => (_url, headers) =>
  good.some((t) => headers.Authorization === `Bearer ${t}`)
    ? { status: 200, body: { seven_day: { utilization: 56 }, cedar_ember: { grants: [] }, extra_usage: { is_enabled: true, used_credits: 12_345, monthly_limit: 3_000_000, currency: "USD", decimal_places: 2 } } }
    : { status: 401, body: {} };

/** The report's account row (burn.ts AccountBurn), the fields checked here. */
type Account = { id: string; pct: number | null; leftOut: string | null; resetsLeft: number | null; check: { pct: number; source: string } | null };
const row = (a: Account) => [a.id, a.pct, a.leftOut === null];

describe("both machines' Control", () => {
  it("the laptop reads its caches as they are and checks credits with its own logins every 30 minutes", async () => {
    use(anthropic([`${LAPTOP_TOKEN}-c3`]));
    const laptop = fcDir({ c3: [now - MIN, 56], c5: [now - 3 * 86_400_000, 97], x1: [now, 73], token: LAPTOP_TOKEN });
    const reader = createReadingsReader({ fcDir: laptop });
    const first = JSON.parse(await reader.read(now)) as PeerReadings;
    expect(first.at).toBe(now);
    expect(first.claude).toEqual(JSON.parse(readFileSync(join(laptop, "native-claude-cache.json"), "utf8")));
    expect(first.codex).toEqual(JSON.parse(readFileSync(join(laptop, "native-codex-cache.json"), "utf8")));
    expect(first.credits?.at).toBe(now);
    const states = new Map(first.credits?.states);
    expect(states.get("c3")?.error).toBeNull();
    expect(states.get("c5")?.error).toBe("HTTP 401");
    expect(first.credits?.spend.map((r) => [r.account, r.usedMinor])).toEqual([["c3", 12_345]]);
    expect(host.fetched).toHaveLength(2);
    const later = JSON.parse(await reader.read(now + CREDIT_POLL_MS - 1)) as PeerReadings;
    expect(later.credits).toEqual(first.credits);
    expect(host.fetched).toHaveLength(2);
    await reader.read(now + CREDIT_POLL_MS);
    expect(host.fetched).toHaveLength(4);
    // Only numbers leave the laptop: no token, no email.
    for (const secret of [LAPTOP_TOKEN, "REFRESH-SECRET", "@example.com"]) expect(JSON.stringify(later) + JSON.stringify(host.logs)).not.toContain(secret);
  });

  it("the server checks the account whose saved login expired with the Claude CLI's keychain token, when it is that account's; the laptop never does", async () => {
    const LIVE = "sk-ant-oat01-LIVE-SECRET";
    // c5's saved copy has expired (the CLI refreshed its own); the keychain holds the CLI's current login, owned by `owner`.
    const setup = (o: { keychain: boolean; owner: string; expiresAt?: number }) => {
      use((url, headers) =>
        url.endsWith("/profile")
          ? headers.Authorization === `Bearer ${LIVE}` ? { status: 200, body: { account: { uuid: o.owner } } } : { status: 401, body: {} }
          : anthropic([`${BOX_TOKEN}-c3`, LIVE])(url, headers),
      );
      if (o.keychain) host.liveClaude = () => JSON.stringify({ claudeAiOauth: { accessToken: LIVE, expiresAt: o.expiresAt ?? now + 3_600_000 } });
      const dir = fcDir({ c3: [now - MIN, 56], c5: [now - MIN, 40], x1: [now, 73], token: BOX_TOKEN });
      writeFileSync(join(dir, "credentials", "claude", "c5.json"), JSON.stringify({ claudeAiOauth: { accessToken: `${BOX_TOKEN}-c5`, refreshToken: "REFRESH-SECRET", expiresAt: now - MIN } }));
      return dir;
    };
    const sample = async (o: { keychain: boolean; owner: string; expiresAt?: number }) => {
      const out = await createEngine({ fcDir: setup(o), codexHome: "" }).tick(now);
      const { reports } = JSON.parse(out) as { reports: Reports };
      const checks = new Map((JSON.parse(reports.claude?.report ?? "null") as { accounts: Account[] }).accounts.map((a) => [a.id, a.check?.pct ?? null]));
      return { out, checks };
    };

    const got = await sample({ keychain: true, owner: "c5" });
    expect(got.checks.get("c3")).toBe(56);
    expect(got.checks.get("c5")).toBe(56);
    // The expired copy is never sent; the live token goes once to the profile call and once for c5's usage.
    expect(host.fetched.map((f) => [f.url.split("/").pop(), f.headers.Authorization])).toEqual([
      ["usage?cedar_ember=1", `Bearer ${BOX_TOKEN}-c3`],
      ["profile", `Bearer ${LIVE}`],
      ["usage?cedar_ember=1", `Bearer ${LIVE}`],
    ]);
    for (const secret of [LIVE, BOX_TOKEN, "REFRESH-SECRET"]) expect(got.out + JSON.stringify(host.logs)).not.toContain(secret);

    // Another account's login, an expired one, or no keychain: c5 is not checked.
    for (const o of [{ keychain: true, owner: "c3" }, { keychain: true, owner: "c5", expiresAt: now }, { keychain: false, owner: "c5" }]) {
      expect((await sample(o)).checks.get("c5")).toBeNull();
      expect(host.fetched.filter((f) => f.headers.Authorization === `Bearer ${BOX_TOKEN}-c5`)).toEqual([]);
    }

    // The laptop's reader never reads the keychain, even on a host that has it.
    const dir = setup({ keychain: true, owner: "c5" });
    let read = 0;
    host.liveClaude = () => (read++, null);
    const states = new Map((JSON.parse(await createReadingsReader({ fcDir: dir }).read(now)) as PeerReadings).credits?.states);
    expect(states.get("c5")?.error).toBe("token expired; not refreshed");
    expect(read).toBe(0);
    expect(host.fetched.map((f) => f.url.split("/").pop())).toEqual(["usage?cedar_ember=1"]);
  });

  it("the server reads each account wherever it was read last, and checks credits the laptop's way where its own fail", async () => {
    // The laptop can read c3 (in use there) and the server c5, as on 29 Oct.
    use(anthropic([`${LAPTOP_TOKEN}-c3`, `${BOX_TOKEN}-c5`]));
    const laptop = fcDir({ c3: [now - MIN, 56], c5: [now - 3 * 86_400_000, 97], x1: [now - 2 * MIN, 73], token: LAPTOP_TOKEN });
    const readings = await createReadingsReader({ fcDir: laptop }).read(now);
    const box = fcDir({ c3: [now - 2 * 86_400_000, 0], c5: [now - MIN, 98], x1: [now - 9 * MIN, 72], token: BOX_TOKEN });
    const report = (r: Reports, kind: "claude" | "codex") => JSON.parse(r[kind]?.report ?? "null") as { accounts: Account[] };

    // Before the laptop answers: the server's own readings, c3 stale.
    const alone = createEngine({ fcDir: box, codexHome: "" });
    const before = JSON.parse(await alone.tick(now)) as { reports: Reports };
    expect(report(before.reports, "claude").accounts.map(row)).toEqual([["c3", 0, false], ["c5", 98, true]]);

    use(anthropic([`${LAPTOP_TOKEN}-c3`, `${BOX_TOKEN}-c5`]));
    const e = createEngine({ fcDir: box, codexHome: "" });
    e.setPeer(readings);
    const out = await e.tick(now);
    const { reports } = JSON.parse(out) as { reports: Reports };
    expect(report(reports, "claude").accounts.map(row)).toEqual([["c3", 56, true], ["c5", 98, true]]);
    // c3's credits and Anthropic's own weekly % come from the laptop's check.
    expect(report(reports, "claude").accounts.map((a) => [a.resetsLeft, a.check?.pct])).toEqual([[0, 56], [0, 56]]);
    expect(report(reports, "codex").accounts.map(row)).toEqual([["x1", 73, true]]);
    // The server checked both with its own logins; c3's failed and took the laptop's check, so no token problem shows.
    expect(host.fetched.map((f) => f.headers.Authorization)).toEqual([`Bearer ${BOX_TOKEN}-c3`, `Bearer ${BOX_TOKEN}-c5`]);
    expect(reports.claude?.doctor).not.toContain("401");
    // Both accounts' spend is stored: c5's from the server, c3's from the laptop.
    const spend = (account: string) => host.store("spend.range", { account, from: 0 }) as Array<{ account: string }>;
    expect([spend("c3").length, spend("c5").length]).toEqual([1, 1]);
    for (const secret of [LAPTOP_TOKEN, BOX_TOKEN, "REFRESH-SECRET", "@example.com"]) expect(out + JSON.stringify(host.logs)).not.toContain(secret);
  });

  it("leaves the server's files as they read once the laptop's readings are null", async () => {
    const box = fcDir({ c3: [now - 2 * 86_400_000, 0], c5: [now - MIN, 98], x1: [now - MIN, 72], token: BOX_TOKEN });
    const e = createEngine({ fcDir: box, codexHome: "" });
    e.setPeer("null");
    const { reports } = JSON.parse(await e.tick(now)) as { reports: Reports };
    expect((JSON.parse(reports.claude?.report ?? "null") as { accounts: Account[] }).accounts.map(row)).toEqual([["c3", 0, false], ["c5", 98, true]]);
  });
});
