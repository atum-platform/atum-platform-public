import { handleAdminTokens } from "@/lib/bot-api/handlers";
export const runtime = "nodejs";
export const dynamic = "force-dynamic";
export async function POST(request: Request) { return handleAdminTokens(request); }
export async function PATCH(request: Request) { return handleAdminTokens(request); }
export async function DELETE(request: Request) { return handleAdminTokens(request); }
