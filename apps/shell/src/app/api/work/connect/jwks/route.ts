import {reply, failure} from '@/lib/connection-device-flow';
import {connectAssertionSigner} from '@/lib/atum-connect-assertion';
export const runtime = 'nodejs';
export async function GET(): Promise<Response> {
  try { return reply(connectAssertionSigner(process.env).jwks); }
  catch (error) { return failure(error); }
}
