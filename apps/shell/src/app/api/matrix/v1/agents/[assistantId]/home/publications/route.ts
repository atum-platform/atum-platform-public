import { handleMatrixDomain } from "@/lib/matrix-domain-server";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";
export const maxDuration = 60;
type Context = { params: Promise<{ assistantId: string }> };

export async function POST(request: Request, context: Context) {
  const { assistantId } = await context.params;
  return handleMatrixDomain(request, { kind: "agent", id: assistantId, action: "home-publications" });
}
