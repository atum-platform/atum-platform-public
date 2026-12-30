import { handleMatrixDomain } from "@/lib/matrix-domain-server";
export const runtime = "nodejs";
export const dynamic = "force-dynamic";
// The shared post-response worker may drain lifecycle rows before observing no
// first-value work for a disconnected link.
export const maxDuration = 60;
export async function POST(request: Request, context: { params: Promise<{ slug: string }> }) {
  return handleMatrixDomain(request, { kind: "app", slug: (await context.params).slug, action: "disconnect" });
}
