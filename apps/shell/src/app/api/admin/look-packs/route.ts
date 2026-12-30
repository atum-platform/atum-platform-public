import { listLookPackReviews } from "@/lib/look-packs/operator";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function GET() {
  return listLookPackReviews({ auth: await createClient(), service: createServiceRoleClient() });
}
