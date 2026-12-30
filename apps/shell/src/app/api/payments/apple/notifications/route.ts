import { handleAppleNotifications } from "@/lib/matrix-domain-server";
export const runtime = "nodejs";
export const dynamic = "force-dynamic";
export function POST(request: Request) { return handleAppleNotifications(request); }
