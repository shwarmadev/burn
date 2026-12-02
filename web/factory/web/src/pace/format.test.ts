import { describe, expect, it } from "vitest";
import { aud, bandRange, dayLabel, dayTime, hhmm, pctPerHour, rate } from "./format";

const NOW = Date.UTC(2026, 9, 15, 1, 27); // 12:27 in Sydney (AEDT, UTC+11)

describe("pace text (usage pill)", () => {
  it("keeps the old tile's %/h text unchanged", () => {
    expect(pctPerHour(1.71)).toBe("1.7%/h");
    expect(pctPerHour(0.456)).toBe("0.46%/h");
    expect(bandRange(2.1, 2.64)).toBe("2.1 to 2.6%/h");
  });

  it.each<[number, string]>([
    [2.4, "2.4"],
    [0.7, "0.7"],
    [3, "3.0"],
    [0, "0.0"],
    [0.04, "0.04"],
    [12.345, "12.3"],
  ])("rate(%s) is %s: one decimal, two only under 0.1", (n, text) => {
    expect(rate(n)).toBe(text);
  });

  it.each<[number, string]>([
    [5_214.37, "A$5,214"],
    [14_785.63, "A$14,786"],
    [70.65, "A$71"],
    [20_000, "A$20,000"],
    [0.4, "A$0"],
  ])("aud(%s) is %s, whole dollars with thousands commas", (n, text) => {
    expect(aud(n)).toBe(text);
  });

  it("hhmm and dayLabel read Sydney time", () => {
    expect(hhmm(NOW)).toBe("12:27");
    expect(hhmm(NOW + 6 * 3_600_000)).toBe("18:27");
    expect(dayLabel(NOW)).toBe("Thu 15");
    expect(dayLabel(NOW + 2 * 86_400_000)).toBe("Sat 17");
  });
});

describe("burn ledger text (mock A)", () => {
  it("writes Sydney day times in 24 hour", () => {
    expect(dayTime(Date.UTC(2026, 9, 31, 13))).toBe("Sun 1 Nov 00:00");
    expect(dayTime(NOW)).toBe("Thu 15 Oct 12:27");
  });
});
