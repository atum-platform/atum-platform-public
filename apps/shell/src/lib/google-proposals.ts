import { BoundaryError, checkRequest, objectBody, ownerSession, reply, failure,
  type ConnectionServices } from './connection-device-flow';
import type { Rpc } from './matrix-authority';
import { approveGoogleWorkWrite, type GoogleOwnerCustody } from './google/work-proposals';

/** Human-only native-card API. Delivery stream positions come from the shared Synapse reader. */
export function googleProposalRoute(deps: GoogleOwnerCustody & {
  services: Pick<ConnectionServices, 'authenticateOwner' | 'authenticateOwnerBearer' | 'authorizeOwner'>;
  rpc: Rpc; boundary(room: string): Promise<number>;
}) {
  return async (request: Request, proposalId?: string, action?: string): Promise<Response> => {
    try {
      const owner = await ownerSession(request, deps.services, {ownerBearer:true});
      checkRequest(request, proposalId ? 'POST' : 'GET');
      if (!await deps.services.authorizeOwner(owner)) throw new BoundaryError(403);
      if (process.env.ATUM_GOOGLE_MCP_ENABLED !== 'true') throw new BoundaryError(503);
      if (proposalId && (!/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(proposalId)
        || !['delivered','approve','decline'].includes(action ?? ''))) throw new BoundaryError(400);
      const proposals = await deps.rpc('google_mcp_owner_cards', {p_owner:owner});
      if (!Array.isArray(proposals)) throw new BoundaryError(503);
      if (!proposalId) return reply({proposals});
      const body = await objectBody(request);
      if (Object.keys(body).join(',') !== 'digest' || typeof body.digest !== 'string'
        || !/^[a-f0-9]{64}$/.test(body.digest)) throw new BoundaryError(400);
      const proposal = proposals.find(p => p.proposalId === proposalId && p.digest === body.digest);
      if (!proposal) throw new BoundaryError(409);
      const work = proposal.source === 'work';
      if (work && action === 'approve') {
        await approveGoogleWorkWrite(deps, owner, proposalId, body.digest, async () => {
          if (await ownerSession(request, deps.services, {ownerBearer:true}) !== owner) throw new BoundaryError(403);
        });
      } else {
        // Work has no Matrix stream or typed approval. A delivery report only marks the card as seen.
        let boundary: number | null = null;
        if (action === 'delivered') boundary = work ? 0 : await deps.boundary(proposal.room);
        if (await deps.rpc('google_mcp_owner_decide', {p_owner:owner,p_operation:proposalId,
          p_digest:body.digest,p_action:action,p_boundary:boundary}) !== true) throw new BoundaryError(409);
      }
      return reply({proposalId,digest:body.digest,status:action === 'delivered' ? 'delivered'
        : action === 'approve' ? 'confirmed' : 'declined'});
    } catch (error) { return failure(error); }
  };
}
