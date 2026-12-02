// What a run would cost on the API ("API-eq", docs/specs/run-cost.md): never money paid, since the runs use subscription
// logins. Claude prints a cost, but on a resumed session `total_cost_usd` is the session's running total, so a run's own
// cost is the difference from the session's last stored total (convex/runs.ts finish). Codex prints only token counts,
// so its cost is priced here (runner/src/wake.ts).
type Provider = "claude" | "codex";

/** The models whose runs are priced here, and the CLI that runs each. */
export const MODELS = { "claude-opus-5-5": "claude", "claude-fable-5-1": "claude", "gpt-6.1-sol": "codex" } as const satisfies Record<string, Provider>;
export type ModelId = keyof typeof MODELS;
export const isModel = (m: string): m is ModelId => Object.hasOwn(MODELS, m);

/**
 * List prices in US$ per million tokens, for providers that print no cost. Update when the price changes.
 * gpt-6.1-sol: standard tier, prompts up to 272K tokens, checked 16 Oct 2026 against OpenAI's pricing page
 * (developers.openai.com/api/docs/pricing). Prompts over 272K cost 4 / 0.20 / 15, so a long-context run reads a little low.
 */
export const TOKEN_PRICES: Partial<Record<ModelId, { inPerM: number; cachedPerM: number; outPerM: number }>> = {
  "gpt-6.1-sol": { inPerM: 2, cachedPerM: 0.1, outPerM: 10 },
};

/**
 * A run's API-eq cost from its token counts, or undefined when the model has no price or the counts are missing.
 * `tokensIn` includes `tokensCached` (as Codex reports it): the cached part is priced at the cached rate, not twice.
 */
export function priceTokens(model: string, tokensIn: number | undefined, tokensOut: number | undefined, tokensCached = 0) {
  const price = isModel(model) ? TOKEN_PRICES[model] : undefined;
  if (!price || tokensIn === undefined || tokensOut === undefined) return undefined;
  const cached = Math.min(Math.max(tokensCached, 0), tokensIn);
  return roundUsd(((tokensIn - cached) * price.inPerM + cached * price.cachedPerM + tokensOut * price.outPerM) / 1_000_000);
}

/**
 * One run's cost from its session's running total and the total stored by the session's previous run. A total below
 * the previous one means a new session under the same id, so the whole total is this run's.
 */
export function sessionCostDelta(total: number, previousTotal: number | undefined) {
  return roundUsd(previousTotal === undefined || total < previousTotal ? total : total - previousTotal);
}

const roundUsd = (usd: number) => Math.round(usd * 1_000_000) / 1_000_000;

/**
 * Claude list prices in US$ per million tokens, by model id prefix (the longest match wins, so claude-opus-5-5 beats
 * claude-opus-5). `writePerM`: a 5-minute cache write; a 1-hour write costs 2x input. Claude prints its own cost, so
 * these only price a cut run, which died before printing it (runner/src/agents/cut.ts). Anthropic's list, 16 Oct 2026.
 */
export const CLAUDE_PRICES = [
  { model: "claude-opus-5-5", inPerM: 4, outPerM: 20, cachedPerM: 0.2, writePerM: 5 },
  { model: "claude-opus-5", inPerM: 5, outPerM: 25, cachedPerM: 0.5, writePerM: 6.25 },
  { model: "claude-opus-4", inPerM: 5, outPerM: 25, cachedPerM: 0.5, writePerM: 6.25 },
  { model: "claude-sonnet-5", inPerM: 2, outPerM: 10, cachedPerM: 0.2, writePerM: 2.5 },
  { model: "claude-sonnet-4-6", inPerM: 3, outPerM: 15, cachedPerM: 0.3, writePerM: 3.75 },
  { model: "claude-haiku-5-5", inPerM: 0.1, outPerM: 0.5, cachedPerM: 0.01, writePerM: 0.125 },
  { model: "claude-haiku-4-5", inPerM: 1, outPerM: 5, cachedPerM: 0.1, writePerM: 1.25 },
  { model: "claude-fable-5", inPerM: 10, outPerM: 50, cachedPerM: 0.25, writePerM: 12.5 },
] as const;

/** One Claude message's usage, as the CLI logs it: plain input, output, cache reads and cache writes by lifetime. */
export type ClaudeUsage = { input: number; output: number; cacheRead: number; write5m: number; write1h: number };

/** A Claude message's API-eq cost, or undefined when the model is not listed. */
export function priceClaude(model: string, u: ClaudeUsage) {
  const price = CLAUDE_PRICES.filter((p) => model.startsWith(p.model)).sort((a, b) => b.model.length - a.model.length)[0];
  if (!price) return undefined;
  return (u.input * price.inPerM + u.output * price.outPerM + u.cacheRead * price.cachedPerM + u.write5m * price.writePerM + u.write1h * 2 * price.inPerM) / 1_000_000;
}

export { roundUsd };
