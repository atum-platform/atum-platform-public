import { handleMatrixDomain } from "@/lib/matrix-domain-server";

export const runtime = "nodejs";

export async function GET(request: Request, { params }: { params: Promise<{ assistantId: string }> }) {
  const { assistantId } = await params;
  return handleMatrixDomain(request, { kind: "agent", id: assistantId, action: "sources" });
}
