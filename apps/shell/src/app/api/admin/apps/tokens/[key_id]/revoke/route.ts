import { adminRevokeDeveloperToken } from "@/lib/app-submissions/admin";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function POST(request: Request, context: { params: Promise<{ key_id: string }> }) {
  const { key_id: keyId } = await context.params;
  return adminRevokeDeveloperToken(request, keyId, { auth: await createClient(), service: createServiceRoleClient() });
}
