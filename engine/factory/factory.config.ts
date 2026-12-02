// Burn's own config: only the values the engine reads (runner/src/pace/settings.ts).
// The zone is the build profile's (profile.d.ts).
/// <reference path="./profile.d.ts" />
export const config = { zone: BURN_PROFILE_ZONE } as const;

export const legacyConfig = {
  pace: {
    sampleMs: 5 * 60_000,
    keepMs: 35 * 24 * 60 * 60_000,
    targetLow: 90,
    cap: 95,
  },
} as const;
