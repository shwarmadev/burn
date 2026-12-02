// A Host over Node's fs and an in-memory store with memoryStore's order (store.ts), for tests: Factory's copied code
// then runs through Burn's shims (vitest.config.ts) the way it runs in JavaScriptCore, minus Swift.
import { closeSync, existsSync, openSync, readdirSync, readFileSync, readSync, statSync } from "node:fs";
import type { Sample } from "../../factory/runner/src/pace/burn";
import type { SpendUsd } from "../../factory/runner/src/pace/store";
import type { Host } from "../host";

/** A fetch answer for tests: status and JSON body, or an error. Unset, every request fails ("no network in tests"). */
export type Answer = (url: string, headers: Record<string, string>) => { status: number; body: unknown } | { error: string };
export type Fetched = { url: string; headers: Record<string, string>; timeoutMs: number };

export function nodeHost(answer?: Answer): Host & { logs: Array<[string, string]>; fetched: Fetched[] } {
  const fetched: Fetched[] = [];
  let samples: Sample[] = [];
  const spend: SpendUsd[] = [];
  const logs: Array<[string, string]> = [];
  const ops: Record<string, (a: never) => unknown> = {
    "samples.put": (rows: Sample[]) => {
      samples.push(...rows);
      samples.sort((a, b) => a.at - b.at);
      return null;
    },
    "samples.range": ({ kind, from, to }: { kind?: Sample["kind"]; from: number; to: number }) =>
      samples.filter((s) => s.at >= from && s.at < to && (kind === undefined || s.kind === kind)),
    "samples.prune": ({ before }: { before: number }) => {
      samples = samples.filter((s) => s.at >= before);
      return null;
    },
    "spend.put": (row: SpendUsd) => {
      spend.push(row);
      return null;
    },
    "spend.range": ({ account, from }: { account: string; from: number }) =>
      spend.filter((r) => r.account === account && r.at >= from).sort((a, b) => a.at - b.at),
  };
  const safe = <T>(f: () => T): T | null => {
    try {
      return f();
    } catch {
      return null;
    }
  };
  return {
    logs,
    fetched,
    exists: (p) => existsSync(p),
    readText: (p) => safe(() => readFileSync(p, "utf8")),
    readDir: (p) => safe(() => readdirSync(p, { withFileTypes: true }).map((e) => ({ name: e.name, dir: e.isDirectory() }))),
    stat: (p) => safe(() => {
      const s = statSync(p);
      return { size: s.size, mtimeMs: s.mtimeMs, dir: s.isDirectory() };
    }),
    readInto: (p, buf, offset, length, position) => {
      const fd = openSync(p, "r");
      try {
        return readSync(fd, buf, offset, length, position);
      } finally {
        closeSync(fd);
      }
    },
    utf8: (bytes) => new TextDecoder().decode(bytes),
    fetch: (url, headers, timeoutMs, done) => {
      const h = JSON.parse(headers) as Record<string, string>;
      fetched.push({ url, headers: h, timeoutMs });
      const a = answer?.(url, h) ?? { error: `no network in tests: ${url}` };
      // Asynchronously, as Swift answers on its queue after the request.
      setTimeout(() => ("error" in a ? done(0, null, a.error) : done(a.status, JSON.stringify(a.body), null)));
    },
    store: (op, arg) => {
      const f = ops[op];
      if (!f) throw new Error(`unknown store op ${op}`);
      // Through JSON both ways, as Swift copies values across the bridge: no object is shared with the store.
      return JSON.parse(JSON.stringify(f(JSON.parse(JSON.stringify(arg)) as never) ?? null)) as unknown;
    },
    log: (kind, data) => void logs.push([kind, data]),
  };
}
