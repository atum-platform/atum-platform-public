import { botApiToken } from "@/lib/bot-api/auth";
import { handleBotFile } from "@/lib/bot-api/handlers";
export const runtime = "nodejs";
export const dynamic = "force-dynamic";
export const maxDuration = 60;
export async function GET(request: Request, context: { params: Promise<{ token: string; path: string[] }> }) {
  const { token, path } = await context.params;
  return handleBotFile(request, botApiToken(request, token), path);
}
