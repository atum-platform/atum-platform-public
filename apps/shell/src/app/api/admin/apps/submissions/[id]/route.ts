import { adminReadSubmission } from "@/lib/app-submissions/admin";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function GET(_request: Request, context: { params: Promise<{ id: string }> }) {
  const { id } = await context.params;
  return adminReadSubmission(id, { auth: await createClient(), service: createServiceRoleClient() });
}
