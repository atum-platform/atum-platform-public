import { connectionServices, failure } from '../../../../../lib/connection-device-flow.ts';
import { createOpenCodeMintRoute } from '../../../../../lib/connection-mint.ts';

export const runtime = 'nodejs';
// The host bridge's POST /v1/runtime/account/opencode-go/mint lands here. It mints no Codex/ChatGPT credential, ever.
export async function POST(request: Request): Promise<Response> {
  try { return await createOpenCodeMintRoute(connectionServices())(request); }
  catch (error) { return failure(error); }
}
