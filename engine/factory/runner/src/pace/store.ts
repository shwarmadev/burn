// Where the sampler keeps pace data: core's `samples` and `paceReports` functions (docs/spec/layer-9-pace.md, Core
// contracts). The Convex adapter lands with core's functions; tests and the parity run use memoryStore.
import type { BoardEstimates } from "./sampler";
import type { AccountBurn, ProviderBurn, Sample } from "./burn";
import type { boardFields } from "./burn-rate";
import type { Outlook } from "./five-hour";
import type { DoctorRow } from "./doctor";
import type { SpendReading } from "./spend";
import type { Account } from "./usage";

/** Core takes samples in batches of up to this many. */
export const SAMPLE_BATCH = 50;

export type PaceReportRow = {
  kind: Account["kind"];
  computedAt: number;
  /** What the board chip reads (web/src/pace/types.ts PaceReport): the provider, its accounts and its 5-hour outlook. */
  /** The board's extras (used, rates, series) are optional so older stored rows still read. */
  report: ProviderBurn & { accounts: Omit<AccountBurn, "history">[]; fiveHour: Outlook | null } & Partial<ReturnType<typeof boardFields>> & {
    /** The estimates the board shows with their basis (sampler.ts estimatesNow). Left out by reports from before them. */
    estimates?: BoardEstimates;
  };
  doctor: DoctorRow[];
  /** Claude only: the hourly spend readings (one row per provider holds them, no spend table). */
  spend: SpendReading[];
};

export type PaceStore = {
  samples: {
    put: (rows: Sample[]) => Promise<void>;
    /** Samples with from <= at < to, oldest first; `kind` left out means both. */
    range: (q: { kind?: Account["kind"]; from: number; to: number }) => Promise<Sample[]>;
    prune: (before: number) => Promise<void>;
  };
  paceReports: { put: (row: PaceReportRow) => Promise<void>; get: () => Promise<PaceReportRow[]> };
  /** Claude extra spend in US$ (core spend.put / spend.range). `range`: one account's readings at or after `from`, oldest first. */
  spend: { put: (row: SpendUsd) => Promise<void>; range: (q: { account: string; from: number }) => Promise<SpendUsd[]> };
};

/** One spend reading as core keeps it: the account's month-to-date extra spend in US$. */
export type SpendUsd = { account: string; at: number; usedUsd: number; limitUsd?: number };

/** Splits rows into core-sized batches. */
export function batches<T>(rows: T[], size = SAMPLE_BATCH): T[][] {
  const out: T[][] = [];
  for (let i = 0; i < rows.length; i += size) out.push(rows.slice(i, i + size));
  return out;
}

/** An in-memory store with the same behaviour, for tests and the parity run. */
export function memoryStore(): PaceStore & { all: () => Sample[] } {
  let samples: Sample[] = [];
  const reports = new Map<Account["kind"], PaceReportRow>();
  const spend: SpendUsd[] = [];
  return {
    all: () => [...samples],
    samples: {
      put: async (rows) => {
        for (const b of batches(rows)) samples.push(...b);
        samples.sort((a, b) => a.at - b.at);
      },
      range: async ({ kind, from, to }) => samples.filter((s) => s.at >= from && s.at < to && (kind === undefined || s.kind === kind)),
      prune: async (before) => {
        samples = samples.filter((s) => s.at >= before);
      },
    },
    paceReports: {
      put: async (row) => {
        reports.set(row.kind, row);
      },
      get: async () => [...reports.values()],
    },
    spend: {
      put: async (row) => void spend.push(row),
      range: async ({ account, from }) => spend.filter((r) => r.account === account && r.at >= from).sort((a, b) => a.at - b.at),
    },
  };
}
