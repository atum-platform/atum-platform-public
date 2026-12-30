import { verifySubmissionDomain } from "@/lib/app-submissions/developer";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function POST(request: Request, context: { params: Promise<{ id: string }> }) {
  const { id } = await context.params;
  return verifySubmissionDomain(request, id, { service: createServiceRoleClient() });
}
