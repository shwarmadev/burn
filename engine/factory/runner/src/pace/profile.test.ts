// The build profile's values reach the engine (factory/profile.d.ts). engine/vitest.config.ts sets the tests' values.
import { describe, expect, it } from "vitest";
import { config as factory } from "../../../factory.config";
import { config, ZONE } from "./settings";
import { monthOf } from "./spend";

describe("build profile", () => {
  it("sets the zone, its name and the monthly budget", () => {
    expect(factory.zone).toBe("Australia/Melbourne");
    expect(ZONE).toBe("Australia/Melbourne");
    expect(config().settings["release.zoneName"]).toBe("Melbourne");
    expect(config().settings["spend.budgetAud"]).toBe(30_000);
  });

  it("turns the month at midnight in the zone, on both sides of daylight saving", () => {
    // 1 Nov 00:00 at UTC+11 (daylight saving) is 31 Oct 13:00 UTC.
    expect(monthOf(Date.UTC(2026, 9, 31, 12, 59)).month).toBe("2026-10");
    expect(monthOf(Date.UTC(2026, 9, 31, 13)).month).toBe("2026-11");
    // 1 May 00:00 at UTC+10 (standard time, after 5 Apr) is 30 Apr 14:00 UTC.
    expect(monthOf(Date.UTC(2026, 3, 30, 13, 59)).month).toBe("2026-04");
    expect(monthOf(Date.UTC(2026, 3, 30, 14)).month).toBe("2026-05");
  });
});
