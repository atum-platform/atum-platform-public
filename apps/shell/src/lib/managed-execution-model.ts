import 'server-only';

import { selectManagedModel, type ApprovedModelCandidate, type ModelPolicy } from './managed-model-selection';
import { executionContext, ManagedTrainingError } from './managed-training';

interface Database { rpc(name: string, args: Record<string, unknown>): PromiseLike<{ data: any; error: any }> }
interface Candidate extends ApprovedModelCandidate { snapshot: Record<string, unknown> }
interface ModelOptions {
  taskId: string;
  policies: ModelPolicy[];
  candidates: Candidate[];
  denials: Record<string, string>;
  pin: { requested_alias: string; candidate: Candidate; workspace_protected: boolean; explicit_choice: boolean } | null;
}
const normalizedFailure: Record<string, string> = { owner_managed_kill_switch: 'managed_model_disabled',
  owner_managed_alias_unavailable: 'managed_model_unavailable', owner_managed_denied: 'denied',
  authentication_required: 'authentication_expired' };
const failure = (reason?: string) => {
  const message = normalizedFailure[reason ?? ''] ?? reason;
  return new ManagedTrainingError(
    ['hire_paused', 'hire_task_required', 'training_required', 'training_task_invalid', 'execution_route_changed', 'model_requirements_conflict',
    'model_spending_confirmation_required', 'managed_request_conflict', 'insufficient_protons',
    'managed_model_disabled', 'managed_model_unavailable', 'funding_required', 'model_reserved', 'denied',
    'authentication_expired', 'workspace_route_required'].includes(message ?? '')
    ? message : 'training_unavailable');
};

/** Shared agent/skill selection runs only on the hosted, authorized candidate
 * set. The person's tier is the automatic price ceiling. An explicit model
 * choice may opt out of preference ranking, but never out of hard requirements.
 */
export async function reserveManagedExecution(db: Database, accountId: string, request: Request, alias: string, requestId: string) {
  const context = executionContext(request);
  if (!context) return null;
  const args = { target_user_id: accountId, target_identity_id: context.identityId,
    target_conversation_id: context.conversationId, target_task_id: context.taskId,
    target_workspace_protected: request.headers.get('x-atum-workspace-protected') === '1' };
  const result = await db.rpc('execution_model_options', args);
  if (result.error) throw failure(result.error.message);
  if (!result.data) return null;
  const options = result.data as ModelOptions;
  const explicitChoice = request.headers.get('x-atum-model-choice') === 'explicit';
  if (options.pin && (options.pin.requested_alias !== alias || options.pin.explicit_choice !== explicitChoice
    || options.pin.workspace_protected !== args.target_workspace_protected)) throw failure('execution_route_changed');
  if (!options.candidates.some(candidate => candidate.alias === alias)) {
    // Read the same catalog/funding/privacy denial that removed the baseline.
    // Never create an unpinned ordinary reservation as a fallback.
    throw failure(options.denials?.[alias] ?? 'managed_model_unavailable');
  }
  let candidate: Candidate;
  if (options.pin) candidate = options.pin.candidate;
  else {
    const selection = selectManagedModel({ candidates: options.candidates, policies: options.policies,
      baselineAlias: alias, explicitAlias: explicitChoice ? alias : null });
    if (selection.state !== 'selected') throw failure(selection.state === 'spending_confirmation_required'
      ? 'model_spending_confirmation_required' : selection.reason);
    candidate = selection.candidate as Candidate;
  }
  // The SQL transaction rechecks the exact candidate and pins the route before
  // calling the existing once-only turn reservation. No new wallet mechanism.
  const reserved = await db.rpc('reserve_execution_turn', { ...args, target_request_id: requestId,
    target_requested_alias: alias, target_candidate: candidate, target_explicit_choice: explicitChoice });
  if (reserved.error) throw failure(reserved.error.message);
  return reserved;
}

/** Check even requests with no context headers: removing those headers cannot
 * detach a paid/private task from a reservation created for that task.
 */
export async function authorizeExecutionReservation(db: Database, accountId: string, request: Request, reservationId: string, alias: string): Promise<string> {
  const context = executionContext(request);
  const { data, error } = await db.rpc('authorize_execution_reservation', {
    target_user_id: accountId, target_reservation_id: reservationId, target_requested_alias: alias,
    target_identity_id: context?.identityId ?? null, target_conversation_id: context?.conversationId ?? null,
    target_task_id: context?.taskId ?? null, target_workspace_protected: request.headers.get('x-atum-workspace-protected') === '1',
  });
  if (error || typeof data !== 'string') throw failure(error?.message);
  return data;
}
