import {ownerAuthentication, ownerSession, reply, failure} from '@/lib/connection-device-flow';
import {connectAssertionSigner} from '@/lib/atum-connect-assertion';
import {ensureOwnerBearer} from '@/lib/owner-bearer-startup';
export const runtime = 'nodejs';
export async function POST(request: Request): Promise<Response> {
  try {
    if (request.headers.has('authorization')) await ensureOwnerBearer();
    const owner = await ownerSession(request, ownerAuthentication(), {ownerBearer:true});
    return reply(connectAssertionSigner(process.env).mint(owner));
  } catch (error) { return failure(error); }
}
