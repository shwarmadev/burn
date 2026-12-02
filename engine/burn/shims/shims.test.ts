// The shims against the Node modules they stand in for, on the same files: Factory's code must not tell them apart.
import * as real from "node:fs";
import { tmpdir } from "node:os";
import * as path from "node:path";
import { describe, expect, it } from "vitest";
import * as fs from "./fs";
import { BurnBuffer } from "./globals";
import { join } from "./path";
import { execFile } from "./child_process";

function tree() {
  const dir = real.mkdtempSync(path.join(tmpdir(), "burn-shims-"));
  real.mkdirSync(path.join(dir, "sub", "deep"), { recursive: true });
  for (const name of ["b.jsonl", "a.jsonl", "Z.txt", "é.jsonl", "10.jsonl", "9.jsonl"]) real.writeFileSync(path.join(dir, name), `${name}\nline two ✓\n`);
  real.writeFileSync(path.join(dir, "sub", "deep", "x.jsonl"), "");
  return dir;
}

describe("path shim", () => {
  it("joins as node:path does", () => {
    const cases = [["/a", "b"], ["/a/", "/b/"], ["a", "../b"], ["/a/b", "..", "c"], ["/", ".."], ["a", ""], [""], ["", ""], ["./a", "./b"], ["/a//b", "c/"], ["..", "..", "a"], ["/x", "sessions"]];
    for (const c of cases) expect(join(...c), JSON.stringify(c)).toBe(path.join(...c));
  });
});

describe("fs shim", () => {
  const dir = tree();
  it("lists a directory in Node's order, with types", () => {
    expect(fs.readdirSync(dir)).toEqual(real.readdirSync(dir));
    const mine = fs.readdirSync(dir, { withFileTypes: true }).map((e) => [e.name, e.isDirectory(), e.isFile()]);
    const theirs = real.readdirSync(dir, { withFileTypes: true }).map((e) => [e.name, e.isDirectory(), e.isFile()]);
    expect(mine).toEqual(theirs);
  });
  it("stats and reads as Node does", () => {
    const p = path.join(dir, "é.jsonl");
    const a = fs.statSync(p);
    const b = real.statSync(p);
    expect([a.size, a.mtimeMs, a.isFile(), a.isDirectory()]).toEqual([b.size, b.mtimeMs, b.isFile(), b.isDirectory()]);
    expect(fs.statSync(dir).isDirectory()).toBe(true);
    expect(fs.readFileSync(p, "utf8")).toBe(real.readFileSync(p, "utf8"));
    expect(fs.existsSync(p)).toBe(true);
    expect(fs.existsSync(path.join(dir, "nope"))).toBe(false);
  });
  it("reads byte ranges through descriptors", () => {
    const p = path.join(dir, "a.jsonl");
    const fd = fs.openSync(p, "r");
    const buf = BurnBuffer.alloc(8);
    expect(fs.readSync(fd, buf, 2, 6, 3)).toBe(6);
    fs.closeSync(fd);
    const want = Buffer.alloc(8);
    real.readSync(real.openSync(p, "r"), want, 2, 6, 3);
    expect([...buf]).toEqual([...want]);
    expect(() => fs.readSync(fd, buf, 0, 1, 0)).toThrow(/EBADF/);
  });
  it("throws ENOENT as Node does", () => {
    const missing = path.join(dir, "nope");
    for (const f of [() => fs.readFileSync(missing, "utf8"), () => fs.readdirSync(missing), () => fs.statSync(missing), () => fs.openSync(missing, "r")]) {
      expect(f).toThrow(expect.objectContaining({ code: "ENOENT" }));
    }
  });
});

describe("Buffer shim", () => {
  it("decodes, finds and slices as Buffer does", () => {
    const bytes = new TextEncoder().encode('{"a":"✓ é"}\n{"b":1}\npartial');
    const mine = BurnBuffer.alloc(bytes.length);
    mine.set(bytes);
    const theirs = Buffer.from(bytes);
    expect(mine.lastIndexOf(10)).toBe(theirs.lastIndexOf(10));
    const end = mine.lastIndexOf(10);
    expect(mine.subarray(0, end)).toBeInstanceOf(BurnBuffer);
    expect((mine.subarray(0, end) as BurnBuffer).toString("utf8")).toBe(theirs.subarray(0, end).toString("utf8"));
    // A cut multi-byte character decodes to U+FFFD, as Buffer's does.
    expect((mine.subarray(0, 8) as BurnBuffer).toString("utf8")).toBe(theirs.subarray(0, 8).toString("utf8"));
  });
});

describe("child_process shim", () => {
  it("never runs a program", async () => {
    const err = await new Promise<Error | null>((done) => execFile("/usr/bin/true", [], {}, (e) => done(e)));
    expect(err?.message).toMatch(/never runs programs/);
  });
});
