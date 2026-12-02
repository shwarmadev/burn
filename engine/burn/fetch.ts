// The `get` Burn hands pollClaudeCredits in place of fetch: the request runs in Swift on an ephemeral session that never
// caches (Credits.swift noStoreSession), so the Bearer header never reaches disk. Only what credits.ts reads of a
// response is here: ok, status and json().
import { host } from "./host";
import type { TimeoutSignal } from "./shims/globals";

type Init = { headers?: Record<string, string>; signal?: unknown };
export type HostResponse = { ok: boolean; status: number; json: () => Promise<unknown> };

const timeoutOf = (signal: unknown) =>
  typeof signal === "object" && signal !== null && typeof (signal as Partial<TimeoutSignal>).timeoutMs === "number" ? (signal as TimeoutSignal).timeoutMs : 20_000;

export function hostFetch(url: string, init: Init = {}): Promise<HostResponse> {
  return new Promise((resolve, reject) => {
    host().fetch(url, JSON.stringify(init.headers ?? {}), timeoutOf(init.signal), (status, body, error) => {
      if (error !== null) return reject(new Error(error));
      resolve({ ok: status >= 200 && status < 300, status, json: async () => JSON.parse(body ?? "null") as unknown });
    });
  });
}
