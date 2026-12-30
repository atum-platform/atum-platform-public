import { botApiToken } from "@/lib/bot-api/auth";
import { handleBotMethod } from "@/lib/bot-api/handlers";
export const runtime = "nodejs";
export const dynamic = "force-dynamic";
export const maxDuration = 60;
async function handle(request: Request, context: { params: Promise<{ token: string; method: string }> }) {
  const { token, method } = await context.params;
  return handleBotMethod(request, botApiToken(request, token), method);
}
export { handle as GET, handle as POST };
