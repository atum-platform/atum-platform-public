import {BoundaryError} from './connection-device-flow.ts';
import {introspectedRequestIdentity, nativeDomainAdmission, type MatrixAuthorityConfig, type MasAuthority} from './matrix-authority.ts';
import type {ConnectionRpc} from './connection-receipts.ts';
import {masFailureOf} from './mas-transport.ts';

/** Reuse native domain admission and resolve only the verified MAS identity. */
export function hostOwnerBearer(config: MatrixAuthorityConfig, mas: Pick<MasAuthority,'introspect'>, rpc: ConnectionRpc) {
  const admission = nativeDomainAdmission(config);
  return async (request: Request): Promise<string> => {
    const token = /^Bearer ([^\s]+)$/.exec(request.headers.get('authorization') ?? '')?.[1];
    if (!token || token.length > 16384) throw new BoundaryError(401);
    let result: unknown;
    try { result = await mas.introspect(token); }
    catch (error) {
      console.error('[atum.owner-bearer]', {authentication:'unavailable', failure:masFailureOf(error)});
      throw new BoundaryError(503);
    }
    let identity: ReturnType<typeof introspectedRequestIdentity>;
    try { identity = introspectedRequestIdentity(result, admission, token, request.headers.get("x-atum-matrix-authorization")); }
    catch { throw new BoundaryError(401); }
    try {
      const input = {p_issuer:identity.issuer,p_subject:identity.subject};
      const ready = await rpc('matrix_identity_handle',input) as {principal?:unknown;legacy?:boolean}|null;
      const principal = ready && ready.legacy !== true ? ready
        : await rpc('matrix_resolve_principal',input) as {principal?:unknown}|null;
      if (typeof principal?.principal !== 'string' ||
        !/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(principal.principal)) throw new BoundaryError(401);
      return principal.principal;
    } catch (error) {
      if (error instanceof BoundaryError) throw error;
      // Composition preserves the RPC error as a cause, never in the public envelope.
      const refusal = error instanceof Error && error.cause ? error.cause : error;
      const denied = typeof refusal === 'object' && refusal !== null && 'message' in refusal && refusal.message === 'matrix_denied';
      throw new BoundaryError(denied ? 401 : 503);
    }
  };
}
