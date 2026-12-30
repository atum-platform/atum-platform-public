import { handleBotCapabilityFile } from "@/lib/bot-api/handlers";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";
export const maxDuration = 60;

export async function GET(request: Request, context: { params: Promise<{ path: string[] }> }) {
  const { path } = await context.params;
  return handleBotCapabilityFile(request, path);
}
