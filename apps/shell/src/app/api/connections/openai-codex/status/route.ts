import { connectionServices, failure, createConnectionRoutes } from '../../../../../lib/connection-device-flow.ts';

export const runtime = 'nodejs';
export async function GET(request: Request): Promise<Response> {
  try { return await createConnectionRoutes(connectionServices()).status(request); }
  catch (error) { return failure(error); }
}
