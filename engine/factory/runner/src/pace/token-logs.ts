// The token use the server's agents logged, priced at API list prices (settings.ts API_PRICES): the work signal for the
// pace estimators (estimate.ts: plan sizes and Claude's US$ per 1%). Read-only: files are only opened for reading, and only token counts, model ids and
// times are taken from them (never message text).
// - Claude Code: ~/.claude/projects/**/*.jsonl. Each assistant line carries message.model and message.usage; Claude Code
//   writes one line per content block with the same usage, so a message counts once (by message.id).
// - Codex CLI: ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl. token_count events carry the session's running total
//   (payload.info.total_token_usage), so a turn's use is the rise from the event before; the model comes from the
//   latest turn_context line. input_tokens includes cached_input_tokens.
// readTokenLogs walks the files changed in the last week and reads each from where it left off (cached by path).
import { closeSync, existsSync, openSync, readdirSync, readSync, statSync } from "node:fs";
import { join } from "node:path";
import { apiPrice } from "./settings";

const DAY = 86_400_000;
/** How far back the logs are read: the estimators fit a rolling 7 days. */
export const LOG_SPAN = 7 * DAY;

/** One priced use: `usd` at API list prices, at `at` (ms). */
export type TokenUse = { at: number; usd: number };

const isRecord = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null && !Array.isArray(v);
const n = (v: unknown) => (typeof v === "number" && Number.isFinite(v) ? v : 0);
const parse = (line: string): Record<string, unknown> | null => {
  try {
    const j: unknown = JSON.parse(line);
    return isRecord(j) ? j : null;
  } catch {
    return null; // a half-written line
  }
};
const timeOf = (j: Record<string, unknown>) => (typeof j.timestamp === "string" ? Date.parse(j.timestamp) : NaN);

/**
 * A Claude Code assistant line as { id, use }, or null for any other line or an unpriced model. Cache writes are priced
 * by lifetime when the line splits them (1 hour at 2x input, 5 minutes at the list cache write), else all at 5 minutes.
 */
export function claudeLine(line: string): { id: string; use: TokenUse } | null {
  if (!line.includes('"assistant"') || !line.includes('"usage"')) return null;
  const j = parse(line);
  const m = j && j.type === "assistant" && isRecord(j.message) ? j.message : null;
  const u = m && isRecord(m.usage) ? m.usage : null;
  const at = j ? timeOf(j) : NaN;
  if (!m || !u || typeof m.id !== "string" || typeof m.model !== "string" || !Number.isFinite(at)) return null;
  const p = apiPrice(m.model);
  if (!p) return null;
  const split = isRecord(u.cache_creation) ? u.cache_creation : null;
  const hour = split ? n(split.ephemeral_1h_input_tokens) : 0;
  const fiveMin = split ? n(split.ephemeral_5m_input_tokens) : n(u.cache_creation_input_tokens);
  const usd = (n(u.input_tokens) * p.input + n(u.output_tokens) * p.output + n(u.cache_read_input_tokens) * p.cacheRead + fiveMin * p.cacheWrite + hour * 2 * p.input) / 1e6;
  return { id: m.id, use: { at, usd } };
}

/** A Codex session's running state: the last running total and the model in use. */
export type CodexState = { model: string | null; input: number; cached: number; output: number };
export const codexStart = (): CodexState => ({ model: null, input: 0, cached: 0, output: 0 });

/** Folds one Codex line into the session state; a token_count event returns the priced rise since the last one. */
export function codexLine(state: CodexState, line: string): TokenUse | null {
  const isTurn = line.includes('"turn_context"');
  if (!isTurn && !line.includes('"token_count"')) return null;
  const j = parse(line);
  const p = j && isRecord(j.payload) ? j.payload : null;
  if (!j || !p) return null;
  if (j.type === "turn_context") {
    if (typeof p.model === "string") state.model = p.model;
    return null;
  }
  const total = p.type === "token_count" && isRecord(p.info) && isRecord(p.info.total_token_usage) ? p.info.total_token_usage : null;
  const at = timeOf(j);
  if (!total || !Number.isFinite(at)) return null;
  const now = { input: n(total.input_tokens), cached: n(total.cached_input_tokens), output: n(total.output_tokens) };
  // A total below the last one is a new count (a resumed session): take it whole.
  const back = now.input < state.input || now.output < state.output;
  const d = back ? now : { input: now.input - state.input, cached: Math.max(0, now.cached - state.cached), output: now.output - state.output };
  Object.assign(state, now);
  const price = state.model ? apiPrice(state.model) : null;
  if (!price || d.input + d.output <= 0) return null;
  return { at, usd: ((d.input - d.cached) * price.input + d.cached * price.cacheRead + d.output * price.output) / 1e6 };
}

/** Each .jsonl file under `dir` (any depth) changed since `since`. */
function jsonlFiles(dir: string, since: number, out: Array<{ path: string; size: number }> = []) {
  if (!existsSync(dir)) return out;
  for (const e of readdirSync(dir, { withFileTypes: true })) {
    const path = join(dir, e.name);
    if (e.isDirectory()) jsonlFiles(path, since, out);
    else if (e.name.endsWith(".jsonl")) {
      const st = statSync(path);
      if (st.mtimeMs >= since) out.push({ path, size: st.size });
    }
  }
  return out;
}

/** Bytes from `from` to `to` as whole lines, and the offset after the last whole line. */
function readFrom(path: string, from: number, to: number) {
  const buf = Buffer.alloc(to - from);
  const fd = openSync(path, "r");
  try {
    readSync(fd, buf, 0, buf.length, from);
  } finally {
    closeSync(fd);
  }
  const end = buf.lastIndexOf(10);
  return end < 0 ? { lines: [], next: from } : { lines: buf.subarray(0, end).toString("utf8").split("\n"), next: from + end + 1 };
}

type FileState = { offset: number; codex: CodexState };
/** The most read from one file at a time. */
const CHUNK = 16 << 20;

/**
 * A reader that keeps its place in each file: every call reads only what was appended since, and returns the priced
 * use of the last LOG_SPAN for each provider. `claudeDir`: ~/.claude/projects; `codexHome`: ~/.codex. A file that
 * shrank is read again from the start.
 */
export function createTokenLogReader(claudeDir: string, codexHome: string) {
  const files = new Map<string, FileState>();
  const seen = new Map<string, number>(); // Claude message id -> time
  const uses = { claude: [] as TokenUse[], codex: [] as TokenUse[] };

  function readDir(kind: "claude" | "codex", dir: string, since: number) {
    for (const f of jsonlFiles(dir, since)) {
      const prev = files.get(f.path);
      const state = prev && prev.offset <= f.size ? prev : { offset: 0, codex: codexStart() };
      // In chunks, so a long session file never needs one huge buffer.
      while (state.offset < f.size) {
        const to = Math.min(f.size, state.offset + CHUNK);
        const { lines, next } = readFrom(f.path, state.offset, to);
        // No whole line yet: wait for the rest, unless one line fills a whole chunk (skip it).
        if (next === state.offset) {
          if (to - state.offset < CHUNK) break;
          state.offset = to;
          continue;
        }
        state.offset = next;
        for (const line of lines) {
          if (kind === "codex") {
            const u = codexLine(state.codex, line);
            if (u && u.at >= since) uses.codex.push(u);
            continue;
          }
          const c = claudeLine(line);
          if (!c || c.use.at < since || seen.has(c.id)) continue;
          seen.set(c.id, c.use.at);
          uses.claude.push(c.use);
        }
      }
      files.set(f.path, state);
    }
  }

  return (now: number) => {
    const since = now - LOG_SPAN;
    readDir("claude", claudeDir, since);
    readDir("codex", join(codexHome, "sessions"), since);
    uses.claude = uses.claude.filter((u) => u.at >= since);
    uses.codex = uses.codex.filter((u) => u.at >= since);
    for (const [id, at] of seen) if (at < since) seen.delete(id);
    return { claude: [...uses.claude], codex: [...uses.codex] };
  };
}
