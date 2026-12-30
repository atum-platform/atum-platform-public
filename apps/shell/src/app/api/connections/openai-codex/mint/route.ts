import { connectionServices, failure, createConnectionRoutes } from '../../../../../lib/connection-device-flow.ts';
import { createMintRoute } from '../../../../../lib/connection-mint.ts';

export const runtime = 'nodejs';
export async function POST(request: Request): Promise<Response> {
  try { return await createMintRoute(connectionServices())(request); }
  catch (error) { return failure(error); }
}
