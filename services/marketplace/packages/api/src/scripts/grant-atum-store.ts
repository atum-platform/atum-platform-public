import type { ExecArgs } from "@medusajs/framework/types";
import { readFile, stat } from "node:fs/promises";
import { AtumStoreRepository } from "../modules/atum-store/repository";
import {
  giftExport,
  validateGrant,
  type GrantInput,
} from "../modules/atum-store/grants";

/** Host-only, no HTTP grant route. Private input and results never print identities. */
export default async function grantAtumStore(_args: ExecArgs) {
  const action = process.env.ATUM_GRANT_ACTION;
  const file = process.env.ATUM_GRANT_INPUT;
  const applyValue = process.env.ATUM_GRANT_APPLY ?? "no";
  if (
    !["grant", "revoke-grant", "backfill-gifts"].includes(action ?? "") ||
    !file ||
    !["yes", "no"].includes(applyValue)
  )
    throw new Error("grant_command_denied");
  const info = await stat(file);
  if (
    !info.isFile() ||
    (info.mode & 0o077) !== 0 ||
    info.size > 16 * 1024 * 1024
  )
    throw new Error("grant_input_denied");
  const value = JSON.parse(await readFile(file, "utf8"));
  // Validate the entire export before any mutation, including duplicate and new-species denial.
  const grants =
    action === "backfill-gifts"
      ? giftExport(value)
      : action === "grant"
        ? [validateGrant(value as GrantInput)]
        : [];
  if (
    action === "grant" &&
    Object.keys(value).sort().join(",") !==
      "grantedBy,idempotencyKey,itemId,note,principal,reason"
  )
    throw new Error("grant_input_denied");
  if (
    action === "revoke-grant" &&
    (!value || Object.keys(value).sort().join(",") !== "grantId,principal")
  )
    throw new Error("grant_input_denied");
  const repo = new AtumStoreRepository();
  const counts: Record<string, number> = {
    input: action === "revoke-grant" ? 1 : grants.length,
  };
  try {
    if (action === "revoke-grant") {
      const result = await repo.revokeGrant(
        value.principal,
        value.grantId,
        applyValue === "yes",
      );
      counts[result.outcome] = 1;
    } else {
      for (const input of grants) {
        const result = await repo.grant(input, applyValue === "yes");
        counts[result.outcome] = (counts[result.outcome] ?? 0) + 1;
      }
    }
    console.log(
      "GRANTS " +
        JSON.stringify({ action, apply: applyValue === "yes", counts }),
    );
  } finally {
    await repo.pool.end();
  }
}
