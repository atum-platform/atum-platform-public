import type { AdminRpcClient } from "@/lib/admin-dashboard";
import { admittedAdmin } from "@/lib/admin-gate";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const privateHeaders = { "Cache-Control": "private, no-store" };

export async function missionControlClient(): Promise<AdminRpcClient | Response> {
  if (!await admittedAdmin()) return new Response(null, { status: 404, headers: privateHeaders });
  const service = createServiceRoleClient();
  if (!service) return unavailable();
  return service as unknown as AdminRpcClient;
}

export function unavailable() {
  return Response.json({ error: "mission_control_unavailable" }, { status: 503, headers: privateHeaders });
}
