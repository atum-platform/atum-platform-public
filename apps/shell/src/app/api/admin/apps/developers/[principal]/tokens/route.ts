import { adminIssueDeveloperToken } from "@/lib/app-submissions/admin";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function POST(request: Request, context: { params: Promise<{ principal: string }> }) {
  const { principal } = await context.params;
  return adminIssueDeveloperToken(request, principal, { auth: await createClient(), service: createServiceRoleClient() });
}
