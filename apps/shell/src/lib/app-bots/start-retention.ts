import "server-only";

import type { SupabaseClient } from "@supabase/supabase-js";

/** Bounded 30-day retention sweep for Start-chat replay and replacement rows. */
export async function purgeAppBotStartRequests(service: SupabaseClient, limit = 500): Promise<{ purged: number }> {
  const { data, error } = await service.schema("atum").rpc("prune_app_bot_start_requests", {
    p_retention: "30 days",
    p_limit: limit,
  });
  if (error || !Number.isInteger(data) || Number(data) < 0) throw new Error("app_bot_start_purge_unavailable");
  return { purged: Number(data) };
}
