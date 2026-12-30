import { connectionServices, failure } from '../../../../../lib/connection-device-flow.ts';
import { createUncarryRoute } from '../../../../../lib/chatgpt-carry.ts';

export const runtime = 'nodejs';
// The platform side of the ChatGPT un-carry (plan 2026-11-21-self-work §12): drain, fence, persist the Atum selection, revoke the cloud copy.
export async function POST(request: Request): Promise<Response> {
  try { return await createUncarryRoute(connectionServices())(request); }
  catch (error) { return failure(error); }
}
