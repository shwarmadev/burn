// Three runs:
// - factory: the pace tests in engine/factory (from Factory, owned by Burn) as Factory ran them, under Node.
// - shimmed: the same tests with Factory's code reading files through Burn's shims and host (burn/test/node-host.ts),
//   as it does in JavaScriptCore. The tests themselves keep real node:fs to write their fixtures.
// - burn: Burn's own tests (burn/**/*.test.ts), with Factory's code on Burn's shims as in JavaScriptCore.
import { fileURLToPath } from "node:url";
import { defineConfig, type Plugin } from "vitest/config";

const at = (p: string) => fileURLToPath(new URL(p, import.meta.url));
const SHIMS: Record<string, string> = {
  "node:fs": at("burn/shims/fs.ts"),
  "node:path": at("burn/shims/path.ts"),
  "node:child_process": at("burn/shims/child_process.ts"),
};
const factoryCode = (id: string) => id.startsWith(at("factory/")) && !id.endsWith(".test.ts") && !id.includes("/fixtures/");

// Vitest resolves node: builtins before any plugin's resolveId, so the specifiers are rewritten in Factory's code instead.
const shims: Plugin = {
  name: "burn-shims",
  enforce: "pre",
  transform: (code, id) =>
    factoryCode(id) ? code.replace(/from "(node:(?:fs|path|child_process))"/g, (_, m: string) => `from ${JSON.stringify(SHIMS[m])}`) : null,
};

// The build profile values the tests run with (factory/profile.d.ts), set here instead of read from a profile: the pace
// tests were written for a zone at UTC+10 with daylight saving to UTC+11 from October to April, and an A$30,000 monthly
// budget. Melbourne keeps those rules.
const define = {
  BURN_PROFILE_ZONE: JSON.stringify("Australia/Melbourne"),
  BURN_PROFILE_ZONE_LABEL: JSON.stringify("Melbourne"),
  BURN_PROFILE_BUDGET_AUD: JSON.stringify(30_000),
};

export default defineConfig({
  test: {
    projects: [
      { define, test: { name: "factory", include: ["factory/**/*.test.ts"] } },
      { define, plugins: [shims], test: { name: "shimmed", include: ["factory/**/*.test.ts"], setupFiles: ["burn/test/setup.ts"] } },
      { define, plugins: [shims], test: { name: "burn", include: ["burn/**/*.test.ts"], setupFiles: ["burn/test/setup.ts"] } },
    ],
  },
});
