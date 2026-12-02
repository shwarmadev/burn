// node:path's join for Factory's copied code (POSIX): joins with "/", then normalizes "." , ".." and repeated slashes.
export function join(...parts: string[]): string {
  const joined = parts.filter((p) => p.length > 0).join("/");
  if (!joined) return ".";
  const absolute = joined.startsWith("/");
  const out: string[] = [];
  for (const seg of joined.split("/")) {
    if (!seg || seg === ".") continue;
    if (seg === "..") {
      if (out.length && out[out.length - 1] !== "..") out.pop();
      else if (!absolute) out.push("..");
      continue;
    }
    out.push(seg);
  }
  const body = out.join("/");
  const trailing = joined.endsWith("/") && body ? "/" : "";
  return (absolute ? "/" : "") + body + trailing || (absolute ? "/" : ".");
}
