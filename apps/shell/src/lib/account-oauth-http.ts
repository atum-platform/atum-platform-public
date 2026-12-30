import { accountOAuth, type OAuthDependencies, type ComputerAuthority } from './account-oauth.ts';
import { HttpBodyMissingError, HttpBodyTooLargeError, readBoundedEmpty, readBoundedText } from './http-body.ts';

/** Typed HTTP seam. Authenticators derive owner/generation from verified credentials, never JSON.
 * Register behind existing Matrix auth and supervisor credential middleware during assembly.
 */
export function accountOAuthHttp(deps: OAuthDependencies & {
  authenticateOwner(request: Request): Promise<string>;
  authenticateComputer(request: Request): Promise<ComputerAuthority>;
}) {
  const api = accountOAuth(deps);
  const reply = (body: unknown, status = 200) => Response.json(body, {status,headers:{
    'cache-control':'no-store', 'x-content-type-options':'nosniff', 'referrer-policy':'no-referrer'}});
  async function hasBody(request: Request) {
    try {
      await readBoundedEmpty(request);
      return false;
    } catch (error) {
      if (error instanceof HttpBodyTooLargeError) return true;
      throw error;
    }
  }
  return async (request: Request, operation: 'connect'|'disconnect'|'mint') => {
    try {
      if(request.method !== 'POST' || new URL(request.url).search) return reply({state:'invalid'},400);
      if(operation==='mint') {
        const authority = await deps.authenticateComputer(request);
        if(await hasBody(request)) return reply({state:'invalid'},400);
        return reply(await api.mint(authority));
      }
      const owner = await deps.authenticateOwner(request);
      if(operation==='disconnect') {
        if(await hasBody(request)) return reply({state:'invalid'},400);
        return reply(await api.disconnect(owner));
      }
      // An already completed browser/device flow is imported once by the authenticated owner.
      // Bound the request before parsing; never echo the request or a provider error.
      let raw: string;
      try {
        raw = await readBoundedText(request, 8192, { requireBody: true });
      } catch (error) {
        if (error instanceof HttpBodyMissingError || error instanceof HttpBodyTooLargeError) {
          return reply({state:'invalid'},400);
        }
        throw error;
      }
      const id=await api.connect(owner,JSON.parse(raw));
      return reply({state:'connected',connection_id:id});
    } catch {
      // Auth adapters fail closed; no upstream exceptions/tokens are exposed.
      return reply({state:'unavailable'},503);
    }
  };
}
