import "server-only";

import { z } from "zod";
import type { Rpc } from "./matrix-authority.ts";
import { createServiceRoleClient } from "./supabase/service.ts";
import { matrixJson, matrixOrigin, TEAM_SPACE_BRIDGE_PATH, teamSpaceWave2Capabilities } from "./team-space-wave2.ts";

const batchSize = 8;
const maxBatches = 3;
const claims = z.array(z.object({ id: z.string().uuid(), lease: z.string().uuid() })).max(batchSize);
const outcome = z.discriminatedUnion("state", [
  z.object({ state: z.literal("retry") }),
  z.object({ state: z.literal("sent"), eventId: z.string().regex(/^\$[!-~]{1,511}$/u) }),
  z.object({ state: z.literal("failed"), reason: z.enum([
    "destination_unavailable", "posting_denied", "encrypted_room", "thread_unavailable", "expired",
  ]) }),
]);

export async function sweepTeamSpaceScheduledPosts(rpc: Rpc,
  deliver: (input: { id: string; lease: string }) => Promise<unknown>) {
  const totals = { claimed: 0, sent: 0, failed: 0, retry: 0 };
  for (let batch = 0; batch < maxBatches; batch++) {
    const rows = claims.parse(await rpc("team_space_scheduled_claim", { p_limit: batchSize }));
    totals.claimed += rows.length;
    const finished = await Promise.all(rows.map(async row => {
      try {
        const result = outcome.parse(await deliver(row));
        const settled = await rpc("team_space_scheduled_finish", {
          p_id: row.id, p_lease: row.lease, p_event: result.state === "sent" ? result.eventId : null,
          p_failure: result.state === "failed" ? result.reason : null,
        });
        return settled === true ? result.state : "retry";
      } catch {
        // The claim already sets the next eligible time. Keep its lease
        // on an unknown result and let the next attempt recover the native receipt.
        return "retry";
      }
    }));
    for (const state of finished) totals[state]++;
    if (rows.length < batchSize) break;
  }
  return totals;
}

export async function runTeamSpaceScheduledPosts(env = process.env) {
  if (!teamSpaceWave2Capabilities(env).scheduledPosts) return null;
  const service = createServiceRoleClient();
  if (!service) throw new Error("scheduled_posts_unavailable");
  const origin = matrixOrigin(env.ATUM_MATRIX_HOMESERVER_URL);
  const rpc: Rpc = async (name, args) => {
    const { data, error } = await service.schema("atum").rpc(name, args);
    if (error) throw new Error("scheduled_posts_unavailable");
    return data;
  };
  return sweepTeamSpaceScheduledPosts(rpc, input =>
    matrixJson(fetch, origin, TEAM_SPACE_BRIDGE_PATH + "/deliver", env.ATUM_TEAM_SPACE_MATRIX_BRIDGE_TOKEN!, input));
}
