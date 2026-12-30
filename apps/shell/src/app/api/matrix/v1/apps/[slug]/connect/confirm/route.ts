import { handleMatrixDomain } from "@/lib/matrix-domain-server";
export const runtime = "nodejs";
export const dynamic = "force-dynamic";
// Room for post-response lifecycle readiness followed by first-value delivery.
export const maxDuration = 60;
export async function POST(request: Request, context: { params: Promise<{ slug: string }> }) {
  return handleMatrixDomain(request, { kind: "app", slug: (await context.params).slug, action: "confirm" });
}
