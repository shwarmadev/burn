// The Codex CLI's rollout log as the check on Control's Codex figure: readCodexLog takes the newest weekly
// reading and names the account the session ran under; withCredits pins it on that account, not on whichever account
// happens to share the week's reset time (two can, and then Codex 2's 52% would show against Codex 1's 6%).
import { mkdirSync, mkdtempSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { withCredits } from "./credits";
import { readCodexLog, type Account, type Usage } from "./usage";

const now = Date.parse("2026-10-24T03:20:00Z");
const resets = Date.parse("2026-10-30T14:05:37Z");
const A = "00000000-0000-4000-8000-000000000001";
const B = "00000000-0000-4000-8000-000000000005";

/** A codex home with one rollout log for today: a session_meta line (naming `account`, or none) and one weekly reading. */
function codexHome(account: string | null, pct: number, at = now - 60_000) {
  const home = mkdtempSync(join(tmpdir(), "codex-home-"));
  const t = new Date(at);
  const dir = join(home, "sessions", String(t.getFullYear()), String(t.getMonth() + 1).padStart(2, "0"), String(t.getDate()).padStart(2, "0"));
  mkdirSync(dir, { recursive: true });
  const meta = { timestamp: new Date(at - 30_000).toISOString(), type: "session_meta", payload: { id: "sess", ...(account ? { creator_account_id: account } : {}), base_instructions: "x".repeat(2000) } };
  const reading = {
    timestamp: new Date(at).toISOString(),
    type: "event_msg",
    payload: { type: "token_count", rate_limits: { limit_id: "codex", plan_type: "pro", primary: { used_percent: 3, window_minutes: 300, resets_at: at / 1000 + 3600 }, secondary: { used_percent: pct, window_minutes: 10_080, resets_at: resets / 1000 } } },
  };
  const file = join(dir, `rollout-${at}.jsonl`);
  writeFileSync(file, `${JSON.stringify(meta)}\n${JSON.stringify(reading)}\n`);
  utimesSync(file, new Date(at), new Date(at));
  return home;
}

const account = (id: string, label: string, pct: number): Account => ({
  id,
  kind: "codex",
  label,
  who: null,
  active: id === A,
  paid: false,
  enrolled: true,
  plan: "promax",
  resetCredits: [],
  fiveHour: null,
  week: { pct, resetsAt: resets, resetPassed: false },
  updatedAt: now - 30_000,
  stale: false,
});
const usage: Usage = { available: true, accounts: [account(A, "Codex 2", 52), account(B, "Codex 1", 6)] };
const checks = (u: Usage) => (u.available ? u.accounts.map((a) => [a.label, a.check?.pct ?? null]) : []);

describe("readCodexLog", () => {
  it("takes the weekly window and the session's account", () => {
    expect(readCodexLog(codexHome(A, 52), now)).toEqual({ at: now - 60_000, plan: "pro", pct: 52, resetsAt: resets, accountId: A });
  });
  it("names no account when the session_meta has none", () => {
    expect(readCodexLog(codexHome(null, 52), now)?.accountId).toBeNull();
  });
  it("ignores a log not written in the last 30 minutes", () => {
    expect(readCodexLog(codexHome(A, 52, now - 31 * 60_000), now)).toBeNull();
  });
});

describe("withCredits pins the CLI reading on the right Codex account", () => {
  it("by the session's account id, even when both accounts' weeks reset at the same second", () => {
    expect(checks(withCredits(usage, new Map(), codexHome(B, 6), now))).toEqual([
      ["Codex 2", null],
      ["Codex 1", 6],
    ]);
    expect(checks(withCredits(usage, new Map(), codexHome(A, 52), now))).toEqual([
      ["Codex 2", 52],
      ["Codex 1", null],
    ]);
  });
  it("falls back to the reset time when the log names no account", () => {
    expect(checks(withCredits(usage, new Map(), codexHome(null, 52), now))).toEqual([
      ["Codex 2", 52],
      ["Codex 1", null],
    ]);
  });
  it("names no account when the id is unknown here and no week matches", () => {
    const other: Usage = { available: true, accounts: [{ ...account(B, "Codex 1", 6), week: { pct: 6, resetsAt: resets + 86_400_000, resetPassed: false } }] };
    expect(checks(withCredits(other, new Map(), codexHome("someone-else", 9), now))).toEqual([["Codex 1", null]]);
  });
  it("names no account when the id is unknown here, even though a week resets when the log's does", () => {
    // A removed profile's log (or another user's) must not land on an enrolled account that shares its reset time.
    expect(checks(withCredits(usage, new Map(), codexHome("someone-else", 9), now))).toEqual([
      ["Codex 2", null],
      ["Codex 1", null],
    ]);
  });
});
