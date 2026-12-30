import { handleMatrixDomain } from "@/lib/matrix-domain-server";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function GET(request: Request, context: { params: Promise<{ companyId: string }> }) {
  const { companyId } = await context.params;
  return handleMatrixDomain(request, { kind: "company", action: "team-space-scheduled", id: companyId });
}

export const POST = GET;
