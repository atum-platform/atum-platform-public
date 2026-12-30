import {BoundaryError, connectionServices, failure} from '../../../../../lib/connection-device-flow.ts';
export const runtime = 'nodejs';
async function handle(request: Request): Promise<Response> {
  try {
    const handler = connectionServices().videoGenerationConsent;
    if (!handler) throw new BoundaryError(503);
    return await handler(request);
  } catch (error) { return failure(error); }
}
export const GET = handle;
export const POST = handle;
export const DELETE = handle;
