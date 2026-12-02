// What the Swift side (Sources/BurnCore/Engine.swift) installs as globalThis.__burn before the bundle runs: file reads,
// Burn's SQLite store, the no-cache credit fetch and the log. All synchronous but fetch, whose callback Swift calls on
// the engine's queue. Paths are absolute; reads are read-only.

export type DirEntry = { name: string; dir: boolean };
export type Stat = { size: number; mtimeMs: number; dir: boolean };

export type Host = {
  exists(path: string): boolean;
  /** The file as UTF-8, or null when missing or unreadable. FC's credential files come back cut to accessToken and expiresAt. */
  readText(path: string): string | null;
  /** Entries in the order the OS lists them (POSIX readdir, as Node's readdirSync), or null when not a readable directory. */
  readDir(path: string): DirEntry[] | null;
  stat(path: string): Stat | null;
  /** Reads `length` bytes at `position` into `buf` from `offset`; answers the bytes read. */
  readInto(path: string, buf: Uint8Array, offset: number, length: number, position: number): number;
  /** The bytes as UTF-8, invalid sequences replaced (Buffer.toString). */
  utf8(bytes: Uint8Array): string;
  fetch(url: string, headers: string, timeoutMs: number, done: (status: number, body: string | null, error: string | null) => void): void;
  /** One store operation (store.ts). Plain objects both ways, so every number crosses as the same double. */
  store(op: string, arg: unknown): unknown;
  log(kind: string, data: string): void;
  /** The Claude CLI's keychain credentials, cut as the vault is, or null when unreadable. Only the server's sampler host has it. */
  liveClaude?(): string | null;
};

declare global {
  var __burn: Host;
}

export const host = (): Host => globalThis.__burn;
