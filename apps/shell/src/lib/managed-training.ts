import 'server-only';

interface TrainingDatabase {
  rpc(name: string, args: Record<string, unknown>): PromiseLike<{ data: any; error: any }>;
}

export class ManagedTrainingError extends Error {}

export function managedExecutionErrorStatus(code: string): number {
  if (code === 'insufficient_protons') return 402;
  if (['hire_paused', 'hire_task_required', 'training_required', 'funding_required', 'model_reserved', 'denied', 'workspace_route_required'].includes(code)) return 403;
  if (code === 'authentication_expired') return 401;
  // Authority rejection at completion is finalized before this response. Keep
  // the established 4xx recovery contract so the desktop clears its journal.
  // Ambiguous provider failures retain their separate 5xx/pending contract.
  return 409;
}

interface ExecutionContext { taskId: string | null; identityId: string; conversationId: string }

export function executionContext(request: Request): ExecutionContext | null {
  const taskId = request.headers.get('x-atum-training-task-id');
  const identityId = request.headers.get('x-atum-assistant-identity-id');
  const conversationId = request.headers.get('x-atum-conversation-id');
  const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
  if (!identityId && !conversationId && !taskId) return null;
  if (!identityId || !uuid.test(identityId) || !conversationId
    || !/^[A-Za-z0-9][A-Za-z0-9._:-]{0,255}$/.test(conversationId)
    || (taskId && !uuid.test(taskId))) throw new ManagedTrainingError('training_task_invalid');
  return { taskId, identityId, conversationId };
}

function executionError(message: string | undefined) {
  return new ManagedTrainingError(['training_required', 'hire_paused', 'hire_task_required', 'training_task_invalid'].includes(message ?? '')
    ? message : 'training_unavailable');
}

/** Check the same live authority before reserving wallet funds. No body leaves SQL. */
export async function authorizeManagedExecution(db: TrainingDatabase, accountId: string, request: Request) {
  const context = executionContext(request);
  if (!context) return;
  const { error } = await db.rpc('authorize_agent_execution', {
    target_user_id: accountId, target_identity_id: context.identityId,
    target_conversation_id: context.conversationId, target_task_id: context.taskId,
  });
  if (error) throw executionError(error.message);
}

/** Hydrate one pinned instructional skill at the server/provider boundary.
 * The immutable suffix is byte-stable across tools/retries and never returned
 * to the desktop. No price, status, timestamp or dynamic grant data enters it.
 */
export async function applyManagedTraining(
  db: TrainingDatabase, accountId: string, request: Request,
  payload: { messages: any[]; [key: string]: any },
) {
  const context = executionContext(request);
  if (!context) return payload;
  const { taskId, identityId, conversationId } = context;
  const { data, error } = await db.rpc('resolve_training_task', {
    target_user_id: accountId, target_identity_id: identityId,
    target_conversation_id: conversationId, target_task_id: taskId,
  });
  if (error) throw executionError(error.message);
  if (!data) return payload;
  if (typeof data.instructions !== 'string' || !data.instructions
    || Buffer.byteLength(data.instructions, 'utf8') > 16384) throw new ManagedTrainingError('training_unavailable');
  const suffix = `\n\n<atum-training>\n${data.instructions}\n</atum-training>`;
  const messages = payload.messages.map(message => ({ ...message }));
  if (messages[0]?.role === 'system' && typeof messages[0].content === 'string') {
    messages[0].content += suffix;
  } else {
    messages.unshift({ role: 'system', content: suffix });
  }
  return { ...payload, messages };
}
