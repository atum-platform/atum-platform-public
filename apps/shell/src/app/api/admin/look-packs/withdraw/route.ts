import { applyLookPackWithdraw } from "@/lib/look-packs/operator";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function POST(request: Request) {
  return applyLookPackWithdraw(request, { auth: await createClient(), service: createServiceRoleClient() });
}
