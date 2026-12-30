import { connectionServices, failure, createConnectionRoutes } from '../../../../../lib/connection-device-flow.ts';

export const runtime = 'nodejs';
export async function POST(request: Request): Promise<Response> {
  try { return await createConnectionRoutes(connectionServices()).connect(request); }
  catch (error) { return failure(error); }
}
