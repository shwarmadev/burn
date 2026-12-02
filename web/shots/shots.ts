// Screenshot diff: Factory's own usage chip and page (web/factory, mounted as Factory's App.tsx mounts it, from shots/factory) against
// Burn's (web/dist/index.html), both on Factory's paceFixture at a fixed clock, with every other request blocked.
// Compares the toast (Factory's corner chip vs Burn's drop-down) and the full page (Factory's, opened from the chip, vs
// Burn's window) pixel by pixel at 1456 x 900 (the size Factory's page is laid out for) and 1100 x 800.
// The fixture has no nowEst, so Burn's Now estimate does not show: the two must match.
// Run: npm run build && npm run shots. PNGs land in shots/out.
import { createServer } from "node:http";
import { mkdirSync, readFileSync } from "node:fs";
import { build } from "vite";
import react from "@vitejs/plugin-react";
import { chromium, type Page } from "playwright-core";
import { inline, profileDefine } from "../vite.config.ts";

const at = (p: string) => new URL(p, import.meta.url).pathname;
const OUT = at("./out/");
const CLOCK = new Date("2026-10-29T10:00:00+11:00");
mkdirSync(OUT, { recursive: true });

await build({
  configFile: false,
  logLevel: "warn",
  root: at("./factory"),
  base: "./",
  plugins: [react(), inline()],
  // Factory's page reads the same build profile values as Burn's dist (run both with the same BURN_PROFILE).
  define: profileDefine(),
  build: { outDir: at("./out/factory"), emptyOutDir: true, assetsInlineLimit: Number.MAX_SAFE_INTEGER, cssCodeSplit: false, modulePreload: false },
});
const pages: Record<string, string> = { "/factory": at("./out/factory/index.html"), "/burn": at("../dist/index.html") };
const server = createServer((req, res) => {
  const file = pages[(req.url ?? "/").split("?")[0] ?? ""];
  if (!file) return res.writeHead(404).end();
  res.writeHead(200, { "content-type": "text/html" }).end(readFileSync(file));
}).listen(0, "127.0.0.1");
await new Promise((r) => server.once("listening", r));
const port = (server.address() as { port: number }).port;
const base = `http://127.0.0.1:${port}`;

const browser = await chromium.launch({ channel: "chrome" });
async function open(path: string, width: number, height: number) {
  const page = await browser.newPage({ viewport: { width, height }, deviceScaleFactor: 2 });
  await page.clock.setFixedTime(CLOCK);
  await page.route("**/*", (r) => (r.request().url().startsWith(base) ? r.continue() : r.abort()));
  page.on("pageerror", (e) => console.log(`page error ${path}: ${e.message}`));
  await page.goto(`${base}${path}`);
  return page;
}

async function shot(page: Page, sel: string, name: string) {
  const el = page.locator(sel);
  await el.waitFor({ timeout: 20_000 });
  // Two placement differences are levelled, both Burn's by design: Factory pins the toast to the bottom right corner
  // (a fractional x, so text rasterises differently) where Burn's drop-down holds it in place; and Burn's window opens
  // the page on load, so Close shows the focus ring Factory shows when its page is opened by keyboard.
  await page.addStyleTag({ content: ".usage{position:fixed!important;left:0!important;top:0!important;right:auto!important;bottom:auto!important;margin:0!important}" });
  await page.evaluate(() => (document.activeElement as HTMLElement | null)?.blur());
  await page.mouse.move(page.viewportSize()?.width ?? 0, page.viewportSize()?.height ?? 0);
  await page.evaluate(() => document.fonts.ready);
  // Settles two frames, so the shot is not taken mid-paint.
  await page.evaluate(() => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r))));
  return el.screenshot({ path: `${OUT}${name}.png`, animations: "disabled" });
}

/** Differing pixels between two PNGs, counted in the browser. */
async function diff(page: Page, a: Buffer, b: Buffer) {
  return page.evaluate(
    async ([a, b]) => {
      const img = async (s: string) => createImageBitmap(await (await fetch(`data:image/png;base64,${s}`)).blob());
      const [x, y] = [await img(a), await img(b)];
      if (x.width !== y.width || x.height !== y.height) return `size ${x.width}x${x.height} vs ${y.width}x${y.height}`;
      const px = (i: ImageBitmap) => {
        const c = new OffscreenCanvas(i.width, i.height).getContext("2d");
        if (!c) throw new Error("no 2d context");
        c.drawImage(i, 0, 0);
        return c.getImageData(0, 0, i.width, i.height).data;
      };
      const [p, q] = [px(x), px(y)];
      let n = 0;
      let max = 0;
      for (let i = 0; i < p.length; i++) {
        if (i % 4 === 3) continue;
        const d = Math.abs((p[i] ?? 0) - (q[i] ?? 0));
        max = Math.max(max, d);
        // Up to 8/255 per channel is edge anti-aliasing from compositing, invisible; more is a real difference.
        if (d > 8) n++;
      }
      return n === 0 ? (max === 0 ? "identical" : `identical (anti-aliasing only, max channel delta ${max})`) : `${n} channel values differ (max delta ${max})`;
    },
    [a.toString("base64"), b.toString("base64")] as const,
  );
}

/** One paint of `sel` on a fresh page; `opener` is clicked first (Factory's page opens from its toast). */
async function paint(path: string, size: readonly [number, number], sel: string, name: string, opener?: string) {
  const page = await open(path, ...size);
  if (opener) await page.locator(opener).click();
  const png = await shot(page, sel, name);
  await page.close();
  return png;
}

let failed = false;
const ref = await open("/burn?fixture=1&view=compact", 400, 300);
/**
 * Factory's paint then Burn's, back to back, up to 5 pairs. Chrome sometimes lands text half a device pixel over for a
 * stretch of paints (same DOM, same boxes; seen on both sides), so a lone pair can differ by noise alone. A real
 * difference differs in every pair.
 */
async function compare(label: string, factory: () => Promise<Buffer>, burn: () => Promise<Buffer>) {
  let d = "";
  for (let i = 0; i < 5 && !d.startsWith("identical"); i++) d = await diff(ref, await factory(), await burn());
  console.log(`${label}: ${d}`);
  if (!d.startsWith("identical")) failed = true;
}
for (const size of [[1456, 900], [1100, 800]] as const) {
  const n = size.join("x");
  await compare(`toast ${n}`, () => paint("/factory", size, ".utoast", `toast-factory-${n}`), () => paint("/burn?fixture=1&view=compact", size, ".utoast", `toast-burn-${n}`));
  await compare(`page ${n}`, () => paint("/factory", size, ".upage", `page-factory-${n}`, ".utoast"), () => paint("/burn?fixture=1", size, ".upage", `page-burn-${n}`));
}
await browser.close();
server.close();
console.log(failed ? "DIFFERENT" : "IDENTICAL");
