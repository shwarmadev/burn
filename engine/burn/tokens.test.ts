import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { LOG_SPAN } from "../factory/runner/src/pace/token-logs";
import { applyTail, awayUpTo, createMinutes, cutOf, keepSpan, mergeTokens, minutesSince, toMinutes, type Minutes } from "./tokens";

const MIN = 60_000;
const HOUR = 60 * MIN;
const now = Date.parse("2026-10-28T03:00:00Z");
const m = (upTo: number, claude: Array<[number, number]> = [], codex: Array<[number, number]> = []): Minutes => ({ upTo, claude, codex });

describe("toMinutes", () => {
  it("sums uses per minute, oldest first", () => {
    const t = now - 10 * MIN;
    expect(toMinutes([{ at: t + 59_999, usd: 2 }, { at: t - 1, usd: 1 }, { at: t, usd: 0.5 }])).toEqual([[t - MIN, 1], [t, 2.5]]);
  });
});

describe("minutesSince and applyTail", () => {
  it("send a tail and fold it back in whole", () => {
    const t = now - 30 * MIN;
    const box = m(now, [[t, 1], [t + MIN, 2], [t + 2 * MIN, 3]], [[t, 9]]);
    const tail = minutesSince(box, t + MIN);
    expect(tail).toEqual(m(now, [[t + MIN, 2], [t + 2 * MIN, 3]], []));
    // The held copy had an older, smaller reading of t+MIN: the tail replaces it.
    const held = m(now - 5 * MIN, [[t, 1], [t + MIN, 1.5]], [[t, 9]]);
    expect(applyTail(held, tail, t + MIN)).toEqual(box);
    expect(applyTail(null, tail, t + MIN)).toEqual(tail);
  });
});

describe("cutOf", () => {
  it("is the start of the estimators' grid hour holding upTo", () => {
    const from = now - LOG_SPAN;
    expect(cutOf(now, now)).toBe(now);
    expect(cutOf(now + MIN, now)).toBe(now);
    expect(cutOf(now - 1, now)).toBe(from + (LOG_SPAN / HOUR - 1) * HOUR);
    expect(cutOf(now - 90 * MIN, now)).toBe(now - 2 * HOUR);
    expect(cutOf(now - 2 * HOUR, now)).toBe(now - 2 * HOUR);
  });
});

describe("mergeTokens", () => {
  it("hands over nothing until both machines have read", () => {
    expect(mergeTokens(null, m(now, [[now - MIN, 1]]), now)).toEqual({ claude: [], codex: [] });
    expect(mergeTokens(m(now, [[now - MIN, 1]]), null, now)).toEqual({ claude: [], codex: [] });
  });
  it("adds both machines at each minute's middle, oldest first", () => {
    const a = now - 20 * MIN;
    const b = now - 10 * MIN;
    const out = mergeTokens(m(now, [[b, 1]], [[a, 4]]), m(now, [[a, 2], [b, 3]]), now);
    expect(out.claude).toEqual([{ at: a + MIN / 2, usd: 2 }, { at: b + MIN / 2, usd: 1 }, { at: b + MIN / 2, usd: 3 }]);
    expect(out.codex).toEqual([{ at: a + MIN / 2, usd: 4 }]);
  });
  it("drops work from the grid hour holding the older reading on", () => {
    const upTo = now - 70 * MIN; // in the hour [now-2h, now-1h)
    const out = mergeTokens(m(now, [[now - 3 * HOUR, 1], [now - 2 * HOUR - MIN, 2], [now - 2 * HOUR, 3], [now - 30 * MIN, 4]]), m(upTo), now);
    expect(out.claude.map((u) => u.usd)).toEqual([1, 2]);
  });
  it("hands over the server's work to now while the laptop is away, and the laptop's held work with it", () => {
    const own = m(now, [[now - 30 * MIN, 4]]);
    // The laptop went to sleep 8 hours ago: by its upTo, nothing from that hour on would be handed over.
    const laptop = m(now - 8 * HOUR, [[now - 9 * HOUR, 2]]);
    expect(mergeTokens(own, laptop, now).claude.map((u) => u.usd)).toEqual([2]);
    expect(mergeTokens(own, awayUpTo(laptop, now), now).claude.map((u) => u.usd)).toEqual([2, 4]);
    // Away before it ever answered: the server's work alone.
    expect(mergeTokens(own, awayUpTo(null, now), now).claude.map((u) => u.usd)).toEqual([4]);
    expect(awayUpTo(laptop, now)).toEqual({ ...laptop, upTo: now });
  });
});

describe("createMinutes", () => {
  it("reads both CLIs' logs with Factory's reader, incrementally", () => {
    const home = mkdtempSync(join(tmpdir(), "burn-tokens-"));
    const claudeDir = join(home, "claude", "projects", "p");
    const codexDay = join(home, "codex", "sessions", "2026", "10", "28");
    mkdirSync(claudeDir, { recursive: true });
    mkdirSync(codexDay, { recursive: true });
    const at = new Date(now - 5 * MIN).toISOString();
    const usage = { input_tokens: 1_000_000, output_tokens: 0 };
    const line = (id: string) => JSON.stringify({ type: "assistant", timestamp: at, message: { id, model: "claude-opus-5-5", usage } });
    const file = join(claudeDir, "s.jsonl");
    writeFileSync(file, `${line("m1")}\n${line("m1")}\n`);
    writeFileSync(
      join(codexDay, "rollout-1.jsonl"),
      [
        { type: "turn_context", timestamp: at, payload: { model: "gpt-6.1-sol" } },
        { type: "event_msg", timestamp: at, payload: { type: "token_count", info: { total_token_usage: { input_tokens: 1_000_000, cached_input_tokens: 0, output_tokens: 0 } } } },
      ].map((j) => JSON.stringify(j)).join("\n") + "\n",
    );
    const read = createMinutes(join(home, "claude", "projects"), join(home, "codex"));
    const first = read(now);
    expect(first.upTo).toBe(now);
    expect(first.claude).toHaveLength(1);
    expect(first.claude[0]?.[1]).toBeGreaterThan(0);
    expect(first.codex).toHaveLength(1);
    // A second message in the same minute adds to it; the duplicated m1 line counted once.
    writeFileSync(file, `${line("m1")}\n${line("m1")}\n${line("m2")}\n`);
    const second = read(now + MIN);
    expect(second.claude[0]?.[1]).toBeCloseTo(2 * (first.claude[0]?.[1] ?? 0), 10);
  });
});

describe("keepSpan", () => {
  it("drops minutes past a week before upTo", () => {
    expect(keepSpan(m(now, [[now - LOG_SPAN - MIN, 1], [now - LOG_SPAN, 2]], [[now - 1, 3]]))).toEqual(m(now, [[now - LOG_SPAN, 2]], [[now - 1, 3]]));
  });
});
