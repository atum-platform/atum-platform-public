import { canonicalJson } from '@atum/protocol';
import { createHash } from 'node:crypto';
import { BoundaryError } from '../connection-device-flow';
import { CloudAuthorityError } from '../cloud-execution-authority';
import type { Rpc } from '../matrix-authority';
import { GoogleApiExecutor } from './api-executor';
import { googleExecutionInput, runGoogleEffect } from './effect-dispatch';
import type { GoogleToolExecution } from './execution';
import { parseMatrixGoogleToolRequest } from './matrix-google-tool-request';
import { MATRIX_GOOGLE_CHANGE_ACTIONS } from './matrix-google-tools';

export interface GoogleOwnerCustody {
  ownerCheck(owner: string, revision: number): Promise<void>;
  ownerToken(owner: string, action?: GoogleToolExecution['request']['action']): Promise<Record<string, unknown>>;
}

const digest = (value: unknown) => createHash('sha256').update(canonicalJson(value)).digest('hex');

function needsComposePreview(action: GoogleToolExecution['request']['action']) {
  return action === 'send_email' || action === 'create_draft' || action === 'update_draft';
}

export async function proposeGoogleWorkWrite(rpc: Rpc, owner: string, revision: number, input: GoogleToolExecution,
  executor: GoogleApiExecutor, checkDraft: (draft: Record<string, unknown>) => Promise<void>) {
  const request = input.request;
  const draft = needsComposePreview(request.action) ? await executor.preview(input) : { ...request };
  if ('error' in draft) return draft;
  await checkDraft(draft);
  const draftDigest = digest(draft);
  const operationId: unknown = await rpc('google_mcp_work_propose', {
    p_owner: owner, p_revision: revision, p_request: request, p_digest: digest(request),
    p_draft: draft, p_draft_digest: draftDigest,
  });
  if (typeof operationId !== 'string') throw new Error('unavailable');
  return { confirmationRequired: true, proposalId: operationId, operationId, digest: draftDigest, status: 'awaiting_owner' };
}

export async function approveGoogleWorkWrite(deps: GoogleOwnerCustody & { rpc: Rpc }, owner: string,
  operationId: string, draftDigest: string, reauthorize: () => Promise<void>): Promise<void> {
  let access: Record<string, unknown>;
  try { access = await deps.ownerToken(owner); }
  catch (error) {
    if (error instanceof CloudAuthorityError && error.status === 403) throw new BoundaryError(409);
    throw error;
  }
  const revision = Number(access.connectionRevision);
  await reauthorize();
  const claim = await deps.rpc('google_mcp_work_approve', {
    p_owner: owner, p_revision: revision, p_operation: operationId, p_digest: draftDigest,
  });
  if (claim === null) throw new BoundaryError(409);
  const executor = new GoogleApiExecutor();
  const check = async () => {
    try { await reauthorize(); await deps.ownerCheck(owner, revision); }
    catch { throw new Error('refused'); }
  };
  await runGoogleEffect(deps.rpc, owner, null, operationId, check,
    async () => {
      const request = parseMatrixGoogleToolRequest(claim?.request);
      if (!request || !MATRIX_GOOGLE_CHANGE_ACTIONS.has(request.action)
        || digest(request) !== claim.payloadDigest || digest(claim.display) !== draftDigest) throw new Error('invalid_input');
      const input = googleExecutionInput(access, request, owner);
      return needsComposePreview(request.action) ? executor.executeConfirmed(input, claim.display, check) : executor.execute(input);
    });
}
