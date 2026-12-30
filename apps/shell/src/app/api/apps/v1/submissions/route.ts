import { beginSubmission, listSubmissions } from "@/lib/app-submissions/developer";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function POST(request: Request) {
  return beginSubmission(request, { service: createServiceRoleClient() });
}

export async function GET(request: Request) {
  return listSubmissions(request, { service: createServiceRoleClient() });
}
