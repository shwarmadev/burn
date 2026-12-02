// Contract with the Swift app: test/fixtures/native-codex-cache.json is what CodexAccountService writes (checked by
// Tests/UsageWatchCoreTests/CodexCacheContractTests.swift). Swift writes `fiveHour` only for a 300 minute window;
// `shortWindow` can be any sub-week window (15 minutes, say), so the engine must never read it as the 5 hour meter.
import { copyFileSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import { APPLE_EPOCH, readUsage } from "../factory/runner/src/pace/usage";

const FIXTURE = fileURLToPath(new URL("./test/fixtures/native-codex-cache.json", import.meta.url));
const ID = "00000000-0000-4000-8000-00000000c0de";
const ms = (apple: number) => (apple + APPLE_EPOCH) * 1000;
// A minute after the fixture's updatedAt, before both resets.
const now = ms(814_990_060);

function dirWith(cache: unknown) {
  const dir = mkdtempSync(join(tmpdir(), "codex-cache-"));
  if (cache === null) copyFileSync(FIXTURE, join(dir, "native-codex-cache.json"));
  else writeFileSync(join(dir, "native-codex-cache.json"), JSON.stringify(cache));
  return dir;
}

describe("Codex cache contract", () => {
  it("reads the 5 hour meter from the file Swift writes", () => {
    const usage = readUsage(dirWith(null), now);
    expect(usage.available).toBe(true);
    if (!usage.available) return;
    const [codex] = usage.accounts;
    expect(codex).toMatchObject({ id: ID, kind: "codex", stale: false });
    expect(codex?.fiveHour).toEqual({ pct: 42.5, resetsAt: ms(815_000_000), resetPassed: false });
    expect(codex?.week).toEqual({ pct: 17, resetsAt: ms(815_400_000), resetPassed: false });
    expect(codex?.resetCredits).toEqual([ms(815_500_000)]);
  });

  it("shows no 5 hour meter when Swift wrote only a shortWindow", () => {
    const cache = { schema_version: 1, accounts: { [ID]: { updatedAt: 814_990_000, usage: { shortWindow: { utilization: 60, resetsAt: 815_000_000 } } } } };
    const usage = readUsage(dirWith(cache), now);
    expect(usage.available && usage.accounts[0]?.fiveHour).toBeNull();
  });
});
