import "server-only";

import { runManagedChat } from "@/lib/managed-completion";

export const runtime = "nodejs";
export const maxDuration = 180;
export { providerRetryAfter } from "@/lib/managed-completion";

export async function POST(request: Request) {
  return runManagedChat(request);
}
