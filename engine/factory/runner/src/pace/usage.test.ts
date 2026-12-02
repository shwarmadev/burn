// readUsage reads Control's files, and its config.json holds tokens. Only the fields usage.ts needs may come
// back: no token, secret, password or refresh value, under any key, at any depth.
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { APPLE_EPOCH, readUsage } from "./usage";

const SECRETS = ["sk-ant-oat01-SECRET", "refresh-SECRET", "hunter2-SECRET", "codex-SECRET-token", "id-token-SECRET"];
const apple = (ms: number) => ms / 1000 - APPLE_EPOCH;
const now = Date.UTC(2026, 9, 15, 2, 0);

let dir = "";
afterEach(() => {
  if (dir) rmSync(dir, { recursive: true, force: true });
});

function keysOf(v: unknown, out: string[] = []): string[] {
  if (Array.isArray(v)) for (const x of v) keysOf(x, out);
  else if (typeof v === "object" && v !== null)
    for (const [k, x] of Object.entries(v)) {
      out.push(k);
      keysOf(x, out);
    }
  return out;
}

describe("readUsage secrets", () => {
  it("returns only the allowed fields from a config.json full of secrets", () => {
    dir = mkdtempSync(join(tmpdir(), "pace-usage-"));
    writeFileSync(
      join(dir, "config.json"),
      JSON.stringify({
        token: SECRETS[0],
        claude_paid_fallback_account_uuid: "c2",
        claude_profiles: [
          { account_uuid: "c1", email: "anna@example.com", accessToken: SECRETS[0], refreshToken: SECRETS[1], password: SECRETS[2] },
          { account_uuid: "c2", email: "ben@example.com", oauth: { access_token: SECRETS[0], refresh_token: SECRETS[1] } },
        ],
        codex: {
          active_account_id: "x1",
          api_key: SECRETS[3],
          profiles: [{ account_id: "x1", email: "cara@example.com", plan: "promax", tokens: { id_token: SECRETS[4], refresh_token: SECRETS[1] }, secret: SECRETS[2] }],
        },
      }),
    );
    const meter = (pct: number) => ({ utilization: pct, resetsAt: apple(now + 3 * 86_400_000) });
    writeFileSync(
      join(dir, "native-claude-cache.json"),
      JSON.stringify({ accounts: { c1: { updatedAt: apple(now - 60_000), token: SECRETS[0], usage: { weekly: meter(40), fiveHour: meter(10) } }, c2: { updatedAt: apple(now), usage: { weekly: meter(5) } } } }),
    );
    writeFileSync(
      join(dir, "native-codex-cache.json"),
      JSON.stringify({ accounts: { x1: { updatedAt: apple(now), refreshToken: SECRETS[1], usage: { weekly: meter(70), availableResetCredits: 1, resetCreditExpiries: [apple(now + 86_400_000)] } } } }),
    );

    const usage = readUsage(dir, now, "c1");
    expect(usage.available).toBe(true);
    if (!usage.available) return;
    expect(usage.accounts.map((a) => [a.id, a.kind, a.who, a.active, a.paid, a.plan, a.week?.pct])).toEqual([
      ["c1", "claude", "anna", true, false, null, 40],
      ["c2", "claude", "ben", false, true, null, 5],
      ["x1", "codex", "cara", true, false, "promax", 70],
    ]);
    const text = JSON.stringify(usage);
    for (const s of SECRETS) expect(text).not.toContain(s);
    expect(text).not.toContain("@example.com");
    for (const k of keysOf(usage)) expect(k).not.toMatch(/token|secret|password|refresh/i);
    const allowed = ["id", "kind", "label", "who", "active", "paid", "enrolled", "plan", "resetCredits", "fiveHour", "week", "updatedAt", "stale"];
    for (const a of usage.accounts) expect(Object.keys(a).sort()).toEqual([...allowed].sort());
  });

  it("says unavailable when the files are missing", () => {
    dir = mkdtempSync(join(tmpdir(), "pace-usage-"));
    expect(readUsage(dir, now).available).toBe(false);
  });
});
