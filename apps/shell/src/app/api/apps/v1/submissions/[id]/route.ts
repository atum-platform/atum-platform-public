import { readSubmission } from "@/lib/app-submissions/developer";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function GET(request: Request, context: { params: Promise<{ id: string }> }) {
  const { id } = await context.params;
  return readSubmission(request, id, { service: createServiceRoleClient() });
}
