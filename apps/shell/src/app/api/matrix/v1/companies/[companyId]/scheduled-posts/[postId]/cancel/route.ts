import { handleMatrixDomain } from "@/lib/matrix-domain-server";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function POST(request: Request, context: { params: Promise<{ companyId: string; postId: string }> }) {
  const { companyId, postId } = await context.params;
  return handleMatrixDomain(request, { kind: "company", action: "team-space-scheduled-cancel", id: companyId, scheduledPostId: postId });
}
