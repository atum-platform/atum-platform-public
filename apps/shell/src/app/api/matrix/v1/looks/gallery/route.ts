import { serveLookGallery } from "@/lib/look-packs/http";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function GET(request: Request) {
  return serveLookGallery(request, createServiceRoleClient());
}

export { GET as HEAD };
