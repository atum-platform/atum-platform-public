import { handleAccountDeletionProgress } from "@/lib/matrix-domain-server";
export const runtime = "nodejs";
export const dynamic = "force-dynamic";
// The credential-free deletion progress read (spec/account-deletion/v1 §3.5): header
// Atum-Deletion-Status only, no session, no cookie, no CORS.
export async function GET(request: Request, context: { params: Promise<{ requestId: string }> }) {
  const { requestId } = await context.params;
  return handleAccountDeletionProgress(request, requestId);
}
