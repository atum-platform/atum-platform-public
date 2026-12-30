import type { Rpc } from '../matrix-authority';
import type { GoogleToolExecution } from './execution';
import type { MatrixGoogleToolRequest } from './matrix-google-tool-request';

export function googleExecutionInput(access: Record<string, unknown>, request: MatrixGoogleToolRequest,
  executorId: string): GoogleToolExecution {
  return {
    access: access as unknown as GoogleToolExecution['access'],
    request, executorId, invocationId: crypto.randomUUID(), signal: AbortSignal.timeout(110_000),
  };
}

/** Journal provider effects after the caller has consumed the approval. Never retry an uncertain write. */
export async function runGoogleEffect(rpc: Rpc, owner: string, agent: string | null, operationId: string,
  check: () => Promise<void>, execute: () => Promise<unknown>): Promise<unknown> {
  let receipt: unknown = null;
  try {
    try {
      await check();
    } catch {
      receipt = { error: 'refused' };
      throw new Error('pre_dispatch');
    }
    const answer = await execute();
    if (answer && typeof answer === 'object' && (!('error' in answer)
      || !['unavailable','network','cancelled','response_invalid','outcome_unknown'].includes(String(answer.error)))) receipt = answer;
  } catch (error) {
    if (error instanceof Error && ['confirmation_changed','scope_missing','not_allowed','invalid_input',
      'not_found','denied','reconnect','refused','conflict','busy'].includes(error.message)) receipt = { error: error.message };
  }
  try {
    if (await rpc('google_mcp_effect_finish', { p_owner: owner, p_agent: agent,
      p_operation: operationId, p_receipt: receipt }) !== true) receipt = null;
  } catch { receipt = null; }
  return receipt ?? { error: 'outcome_unknown', operationId };
}
