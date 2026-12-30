import { handleMatrixDomain } from "@/lib/matrix-domain-server";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";
export const maxDuration = 60;
type Context = { params: Promise<{ assistantId: string; generation: string }> };

function parsedGeneration(value: string): number {
  return /^[1-9][0-9]{0,15}$/u.test(value) && Number.isSafeInteger(Number(value)) ? Number(value) : 0;
}

export async function POST(request: Request, context: Context) {
  const { assistantId, generation } = await context.params;
  return handleMatrixDomain(request, {
    kind: "agent",
    id: assistantId,
    action: "home-checkpoint-archive",
    generation: parsedGeneration(generation),
  });
}
