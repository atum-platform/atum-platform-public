import { registryReadiness } from "@/lib/app-registry-readiness";
import { createClient } from "@/lib/supabase/server";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function GET() {
  return registryReadiness({ auth: await createClient() });
}
