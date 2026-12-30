import { serveLookAsset } from "@/lib/look-packs/http";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";
type Context = { params: Promise<{ sha256: string }> };

export async function GET(request: Request, context: Context) {
  const { sha256 } = await context.params;
  return serveLookAsset(request, sha256, createServiceRoleClient());
}

export { GET as HEAD };
