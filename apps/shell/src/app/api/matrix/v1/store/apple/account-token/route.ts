import { handleMatrixDomain } from "@/lib/matrix-domain-server";
export const runtime = "nodejs";
export const dynamic = "force-dynamic";
export function GET(request: Request) {
  return handleMatrixDomain(request, { kind: "apple-purchases", action: "account-token" });
}
