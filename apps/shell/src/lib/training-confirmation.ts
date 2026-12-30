import {BoundaryError, boundedBody, checkRequest, failure, objectBody, ownerSession, reply, requestKey,
  type ConnectionServices} from './connection-device-flow.ts';
import type {ConnectionRpc} from './connection-receipts.ts';

/** Reuse connection session/CSRF and bounded relay lease revocation. No credential operation. */
export function trainingConfirmationRoutes(services: ConnectionServices, rpc: ConnectionRpc) {
  const call = async (owner: string, action: string, input: Record<string, unknown> = {}) => {
    try { return await rpc('provider_training_confirmation', {p_owner:owner,p_action:action,p_input:input}) as Record<string,unknown>; }
    catch (error) {
      const refusal = error instanceof Error && error.cause ? error.cause : error;
      if ((refusal as {code?:string})?.code === 'PT409') throw new BoundaryError(409);
      throw error;
    }
  };
  return async (request: Request): Promise<Response> => {
    try {
      const owner = await ownerSession(request,services,{ownerBearer:true});
      if (!['GET','POST','DELETE'].includes(request.method)) throw new BoundaryError(400);
      checkRequest(request,request.method);
      if (request.method === 'GET') {
        if (await boundedBody(request)) throw new BoundaryError(400);
        return reply(await call(owner,'read'));
      }
      if (!await services.authorizeOwner(owner)) throw new BoundaryError(403);
      if (request.method === 'POST') {
        const body = await objectBody(request);
        const keys = ['wordingVersion','connectionId','transferWordingVersion'];
        if (Object.keys(body).length !== keys.length || keys.some(k=>typeof body[k] !== 'string')
          || Object.keys(body).some(k=>!keys.includes(k))) throw new BoundaryError(400);
        if (body.wordingVersion !== 'chatgpt-google-v1'
          || body.transferWordingVersion !== 'chatgpt-google-transfer-v1') throw new BoundaryError(409);
        return reply(await call(owner,'confirm',body));
      }
      const requestId = requestKey(request);
      if (await boundedBody(request)) throw new BoundaryError(400);
      // SQL commits the admission fence before waiting for live leases and retains a durable receipt.
      let result = await call(owner,'revoke',{requestId});
      if (result.completed !== true) {
        result = await call(owner,'finish',{requestId});
      }
      if (result.completed !== true) throw new BoundaryError(503);
      return reply({current:false,revision:result.revision});
    } catch (error) { return failure(error); }
  };
}
