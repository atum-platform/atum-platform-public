import { handleMatrixControllerKeys } from "@/lib/matrix-domain-server";
export const runtime = "nodejs";
export const dynamic = "force-dynamic";
// Public controller signing keys (S1, spec/device-service/v1): a device pins them before it
// trusts a controller frame. No bearer, no cookie.
export function GET(request: Request) { return handleMatrixControllerKeys(request); }
