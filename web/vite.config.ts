/// <reference types="vitest/config" />
// Builds Factory's usage chip and page (web/factory, now Burn's own) into one self-contained HTML file the app loads
// from its bundle. Tests run Factory's own pace tests and Burn's (web/burn) from web/factory (Chip.test.tsx reads
// web/src/pace/pace.css from the working directory, as in Factory).
import { defineConfig, type Plugin } from "vite";
import react from "@vitejs/plugin-react";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const here = (p: string) => fileURLToPath(new URL(p, import.meta.url));

/**
 * The page's build profile values (factory/web/src/pace/profile.d.ts): the zone its times read in and the zone's name.
 * A build reads BURN_PROFILE (an absolute path) or, when it is unset, profile/public.json. The tests set their own: they were written for a
 * zone at UTC+10 with daylight saving to UTC+11 from October to April, which Melbourne keeps. shots/shots.ts uses it for
 * Factory's page, so both pages read in the same zone.
 */
export function profileDefine(): Record<string, string> {
  if (process.env.VITEST) return { BURN_PROFILE_ZONE: JSON.stringify("Australia/Melbourne"), BURN_PROFILE_ZONE_LABEL: JSON.stringify("Melbourne") };
  const profile: unknown = JSON.parse(readFileSync(process.env.BURN_PROFILE ?? here("../profile/public.json"), "utf8"));
  const { zone, zoneLabel } = (profile ?? {}) as { zone?: unknown; zoneLabel?: unknown };
  if (typeof zone !== "string" || typeof zoneLabel !== "string" || !zoneLabel) throw new Error("build profile: zone and zoneLabel must be strings");
  new Intl.DateTimeFormat("en-US", { timeZone: zone }); // throws on a zone that is not one
  return { BURN_PROFILE_ZONE: JSON.stringify(zone), BURN_PROFILE_ZONE_LABEL: JSON.stringify(zoneLabel) };
}

/** Inlines the built script and styles into index.html, so the app loads one string with no file or network reads. */
export function inline(): Plugin {
  return {
    name: "burn-inline",
    enforce: "post",
    generateBundle(_, bundle) {
      const page = bundle["index.html"];
      if (!page || page.type !== "asset") return;
      let html = String(page.source);
      for (const [name, f] of Object.entries(bundle)) {
        const at = (attr: string) => new RegExp(`<[^>]*${attr}="\\./${name.replace(/[.]/g, "\\.")}"[^>]*>(</script>)?`);
        if (f.type === "chunk") html = html.replace(at("src"), () => `<script type="module">${f.code.replace(/<\/script/gi, "<\\/script")}</script>`);
        else if (name.endsWith(".css")) html = html.replace(at("href"), () => `<style>${String(f.source)}</style>`);
        else continue;
        delete bundle[name];
      }
      page.source = html;
    },
  };
}

export default defineConfig({
  root: here("./burn"),
  base: "./",
  plugins: [react(), inline()],
  define: profileDefine(),
  build: {
    outDir: here("./dist"),
    emptyOutDir: true,
    assetsInlineLimit: Number.MAX_SAFE_INTEGER,
    cssCodeSplit: false,
    modulePreload: false,
    rollupOptions: { output: { inlineDynamicImports: true } },
  },
  test: {
    root: here("."),
    include: ["factory/web/src/**/*.test.{ts,tsx}", "burn/**/*.test.{ts,tsx}"],
    environment: "jsdom",
  },
});
