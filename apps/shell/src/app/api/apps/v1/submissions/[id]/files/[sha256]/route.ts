import { uploadSubmissionFile } from "@/lib/app-submissions/developer";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function PUT(request: Request, context: { params: Promise<{ id: string; sha256: string }> }) {
  const { id, sha256 } = await context.params;
  return uploadSubmissionFile(request, id, sha256, { service: createServiceRoleClient() });
}
