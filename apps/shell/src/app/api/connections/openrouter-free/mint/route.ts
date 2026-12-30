import { connectionServices, failure } from '../../../../../lib/connection-device-flow.ts';
import { createOpenRouterFreeMintRoute } from '../../../../../lib/connection-mint.ts';

export const runtime = 'nodejs';
export async function POST(request: Request): Promise<Response> {
  try { return await createOpenRouterFreeMintRoute(connectionServices())(request); }
  catch (error) { return failure(error); }
}
