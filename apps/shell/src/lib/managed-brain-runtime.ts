import { managedRecall, type MatrixRecallDomain } from "./managed-recall.ts";

/**
 * Fail-closed stub for retired managed-brain recall routes (`/api/matrix/v1/recall`
 * and `/api/matrix/v1/cloud/controller/executors/{id}/recall`). Preserves exact
 * auth/schema HTTP status semantics for frozen iOS v1.0 and older desktop clients
 * while never opening a runtime.
 */
export function managedBrainRuntimeBinding() {
  const recall: MatrixRecallDomain = managedRecall({ resolveAccount: async () => null });
  return {
    recall,
    runtime: async () => null,
    close: async () => {},
  };
}

// Both authenticated native/domain and controller fronts use this fail-closed stub.
export const managedBrainRuntime = managedBrainRuntimeBinding();
