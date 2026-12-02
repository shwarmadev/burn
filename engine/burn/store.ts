// Factory's PaceStore (store.ts) over Burn's SQLite (Sources/BurnCore/Store.swift), with memoryStore's order: samples
// oldest first and in the order put, spend oldest first. Reports stay in memory, as in memoryStore: the sampler writes
// both providers every sample, and Burn reads them from here.
import type { PaceReportRow, PaceStore, SpendUsd } from "../factory/runner/src/pace/store";
import type { Sample } from "../factory/runner/src/pace/burn";
import { host } from "./host";

const call = <T>(op: string, arg: unknown): T => host().store(op, arg) as T;

export function hostStore(): PaceStore {
  const reports = new Map<PaceReportRow["kind"], PaceReportRow>();
  return {
    samples: {
      put: async (rows: Sample[]) => void call<null>("samples.put", rows),
      range: async (q) => call<Sample[]>("samples.range", q),
      prune: async (before) => void call<null>("samples.prune", { before }),
    },
    paceReports: {
      put: async (row) => void reports.set(row.kind, row),
      get: async () => [...reports.values()],
    },
    spend: {
      put: async (row: SpendUsd) => void call<null>("spend.put", row),
      range: async (q) => call<SpendUsd[]>("spend.range", q),
    },
  };
}
