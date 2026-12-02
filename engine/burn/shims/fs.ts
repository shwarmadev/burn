// node:fs for Factory's copied code, over the Swift host: only the synchronous reads it calls (usage.ts, token-logs.ts,
// credits.ts). A missing path throws ENOENT as Node does; the copied code checks existsSync first or catches.
import { host, type Stat } from "../host";

const enoent = (path: string) => Object.assign(new Error(`ENOENT: no such file or directory, '${path}'`), { code: "ENOENT" });

/**
 * Files Burn reads as something else: the path's text (null when missing) in, what the copied code sees out (null
 * reads as missing). engine.ts merges the laptop's Control caches in this way (peer.ts).
 */
export const overlays = new Map<string, (own: string | null) => string | null>();

export function existsSync(path: string): boolean {
  const overlay = overlays.get(path);
  return overlay ? overlay(host().readText(path)) !== null : host().exists(path);
}

export function readFileSync(path: string, _encoding: "utf8"): string {
  const own = host().readText(path);
  const overlay = overlays.get(path);
  const text = overlay ? overlay(own) : own;
  if (text === null) throw enoent(path);
  return text;
}

type Dirent = { name: string; isDirectory: () => boolean; isFile: () => boolean };
export function readdirSync(path: string): string[];
export function readdirSync(path: string, options: { withFileTypes: true }): Dirent[];
export function readdirSync(path: string, options?: { withFileTypes: true }): string[] | Dirent[] {
  const entries = host().readDir(path);
  if (entries === null) throw enoent(path);
  return options?.withFileTypes ? entries.map((e) => ({ name: e.name, isDirectory: () => e.dir, isFile: () => !e.dir })) : entries.map((e) => e.name);
}

const stats = (s: Stat) => ({ size: s.size, mtimeMs: s.mtimeMs, isDirectory: () => s.dir, isFile: () => !s.dir });
export function statSync(path: string): ReturnType<typeof stats> {
  const s = host().stat(path);
  if (s === null) throw enoent(path);
  return stats(s);
}

// Descriptors are paths: each read opens, seeks and closes on the Swift side.
const open = new Map<number, string>();
let nextFd = 3;

export function openSync(path: string, _flags: "r"): number {
  if (!host().exists(path)) throw enoent(path);
  const fd = nextFd++;
  open.set(fd, path);
  return fd;
}

export function readSync(fd: number, buf: Uint8Array, offset: number, length: number, position: number): number {
  const path = open.get(fd);
  if (path === undefined) throw Object.assign(new Error("EBADF: bad file descriptor"), { code: "EBADF" });
  return host().readInto(path, buf, offset, length, position);
}

export function closeSync(fd: number): void {
  open.delete(fd);
}
