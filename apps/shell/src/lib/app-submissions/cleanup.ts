import "server-only";

import { z } from "zod";
import { supabaseQuarantineStore, type QuarantineStorageClient, type QuarantineStore } from "./quarantine";
import { intakeRpc, type IntakeRpcClient } from "./rpc";

export const APP_SUBMISSION_CLEANUP_SCHEDULE_UTC = "23 * * * *";
export const APP_SUBMISSION_CLEANUP_BATCH_LIMIT = 1000;
const REMOVE_CHUNK = 100;

const QUARANTINE_KEY = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\/[0-9a-f]{64}$/u;
const CleanupResultSchema = z.object({
  expired: z.number().int().nonnegative(),
  missing: z.number().int().nonnegative(),
  failure_windows_deleted: z.number().int().nonnegative(),
  delete: z.array(z.string().regex(QUARANTINE_KEY)).max(APP_SUBMISSION_CLEANUP_BATCH_LIMIT),
}).strict();

/**
 * The quarantine sweep (§2.14). The database expires stale submissions (24 hours without
 * completion, 7 days without proof, 30 days without a decision), marks receipts whose object
 * vanished while uploading as `missing`, trims old failed-auth windows, and lists the objects
 * to delete: those of rejected, withdrawn, superseded, changes-requested and expired
 * submissions, and orphans with no file row. Only `<submission>/<sha256>` keys are ever
 * listed, so `stage` renditions are untouched. Bytes are deleted through the Storage API;
 * submission rows stay as audit.
 */
export async function runAppSubmissionCleanup(
  client: IntakeRpcClient & QuarantineStorageClient,
  options: { store?: QuarantineStore; now?: Date } = {},
) {
  const raw = await intakeRpc(client, "app_submission_cleanup", {
    p_now: (options.now ?? new Date()).toISOString(),
    p_limit: APP_SUBMISSION_CLEANUP_BATCH_LIMIT,
  });
  const result = CleanupResultSchema.parse(raw);
  const store = options.store ?? supabaseQuarantineStore(client);
  for (let index = 0; index < result.delete.length; index += REMOVE_CHUNK) {
    await store.remove(result.delete.slice(index, index + REMOVE_CHUNK));
  }
  return {
    expired: result.expired,
    missing: result.missing,
    failure_windows_deleted: result.failure_windows_deleted,
    deleted_objects: result.delete.length,
  };
}
