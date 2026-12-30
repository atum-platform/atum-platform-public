import { handleAdminDeliveryAction } from "@/lib/bot-api/handlers";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function POST(request: Request) {
  return handleAdminDeliveryAction(request, "replay");
}
