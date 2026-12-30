import { handleMatrixBrowserDomain } from "@/lib/matrix-domain-server";
export const runtime = "nodejs";
export const dynamic = "force-dynamic";
function handle(request: Request) { return handleMatrixBrowserDomain(request, "wallet-history"); }
// Unsupported verbs get the same redacted CORS refusal before provider access.
// Only GET reaches this resource; the shared browser policy rejects the rest.
export { handle as GET, handle as POST, handle as PUT, handle as PATCH, handle as DELETE, handle as HEAD };
// Next's automatic OPTIONS response does not carry the required exact CORS policy.
export function OPTIONS(request: Request) { return handleMatrixBrowserDomain(request, "wallet-history"); }
