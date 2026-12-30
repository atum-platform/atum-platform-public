import { adminUpsertDeveloper } from "@/lib/app-submissions/admin";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function POST(request: Request) {
  return adminUpsertDeveloper(request, { auth: await createClient(), service: createServiceRoleClient() });
}
