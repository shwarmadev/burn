// The Node and web globals Factory's copied code calls that a bare JavaScriptCore context lacks. Installed only where
// missing, so under Node (tests, parity) the real ones stand.
import { host } from "../host";

/** Buffer as token-logs.ts and usage.ts use it: alloc, then lastIndexOf, subarray and toString("utf8"). */
export class BurnBuffer extends Uint8Array {
  static alloc(size: number) {
    return new BurnBuffer(size);
  }
  override toString(_encoding?: "utf8"): string {
    return host().utf8(this);
  }
}

/** AbortSignal.timeout only carries its time to the fetch shim (fetch.ts), which hands it to Swift's request timeout. */
export type TimeoutSignal = { timeoutMs: number };

const g = globalThis as Record<string, unknown>;
if (g.Buffer === undefined) g.Buffer = BurnBuffer;
if (g.AbortSignal === undefined) g.AbortSignal = { timeout: (ms: number): TimeoutSignal => ({ timeoutMs: ms }) };
if (g.console === undefined) {
  const line = (...xs: unknown[]) => host().log("console", JSON.stringify(xs.map(String)));
  g.console = { log: line, warn: line, error: line, info: line };
}
