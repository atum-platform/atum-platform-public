import { handleMatrixDomain } from "@/lib/matrix-domain-server";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

interface Context {
  params: Promise<{ companyId: string; projectId: string }>;
}

function resource(companyId: string, projectId: string) {
  return { kind: "company" as const, action: "project-sources" as const, id: companyId, projectId };
}

export async function GET(request: Request, context: Context) {
  const { companyId, projectId } = await context.params;
  return handleMatrixDomain(request, resource(companyId, projectId));
}

export async function POST(request: Request, context: Context) {
  const { companyId, projectId } = await context.params;
  return handleMatrixDomain(request, resource(companyId, projectId));
}
