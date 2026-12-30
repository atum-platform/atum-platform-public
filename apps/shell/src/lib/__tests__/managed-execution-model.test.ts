import { describe, expect, it, vi } from 'vitest';
vi.mock('server-only', () => ({}));
import { reserveManagedExecution, authorizeExecutionReservation } from '../managed-execution-model';
const identity = '13100000-0000-4000-8000-00000000001a';
const task = '13100000-0000-4000-8000-00000000001b';
const request = (extra: Record<string, string> = {}) => new Request('http://localhost', { headers: {
  'x-atum-assistant-identity-id': identity, 'x-atum-conversation-id': 'conversation', 'x-atum-training-task-id': task, ...extra,
} });
const candidate = (alias: string, family: string, cost: number) => ({ alias, modelId: `${family}/concrete-model`, family,
  capabilities: ['text', 'tools'], routeVersion: 'route-version-1', provider: 'openrouter', providerRoute: 'approved-route',
  priceBookVersion: 'price-version-1', quotedMicrocredits: cost, snapshot: { provider_model: `${family}/concrete-model` } });
function harness() {
  const options: any = { taskId: task, candidates: [candidate('binh-minh', 'gemini', 10), candidate('nguyet-thuc', 'deepseek', 10)],
    denials: {}, policies: [{ preferred: [{ kind: 'family', id: 'deepseek' }], requiredCapabilities: ['tools'] }], pin: null };
  const rpc = vi.fn(async (name, args) => name === 'execution_model_options' ? { data: options, error: null }
    : name === 'reserve_execution_turn' ? { data: { reservation_id: 'result', access_alias: args.target_candidate.alias }, error: null }
    : { data: null, error: { message: 'training_task_invalid' } });
  return { rpc, options };
}
describe('shared model selection at the execution boundary', () => {
  it('uses a preferred family within the approved price ceiling before reserving', async () => {
    const db = harness();
    const result = await reserveManagedExecution(db, 'account', request(), 'binh-minh', 'request');
    expect(result?.data.access_alias).toBe('nguyet-thuc');
    expect(db.rpc.mock.calls[1]![1]).toMatchObject({ target_candidate: db.options.candidates[1], target_requested_alias: 'binh-minh', target_task_id: task });
  });
  it('honors an explicit compatible choice and never substitutes a more expensive preference', async () => {
    const db = harness();
    expect((await reserveManagedExecution(db, 'account', request({ 'x-atum-model-choice': 'explicit' }), 'binh-minh', 'request'))?.data.access_alias).toBe('binh-minh');
    db.options.candidates[1].quotedMicrocredits = 11;
    expect((await reserveManagedExecution(db, 'account', request(), 'binh-minh', 'request'))?.data.access_alias).toBe('binh-minh');
  });
  it('rejects incompatible hard requirements before any wallet reservation', async () => {
    const db = harness();
    db.options.policies[0].requiredCapabilities = ['vision'];
    await expect(reserveManagedExecution(db, 'account', request(), 'binh-minh', 'request')).rejects.toThrow('model_requirements_conflict');
    expect(db.rpc).toHaveBeenCalledTimes(1);
  });
  it.each(['funding_required', 'model_reserved', 'managed_model_disabled', 'workspace_route_required'])('preserves %s when authority excludes the requested baseline', async reason => {
    const db = harness();
    db.options.candidates = db.options.candidates.filter((candidate: any) => candidate.alias !== 'binh-minh');
    db.options.denials = { 'binh-minh': reason };
    await expect(reserveManagedExecution(db, 'account', request(), 'binh-minh', 'request')).rejects.toThrow(reason);
    expect(db.rpc).toHaveBeenCalledTimes(1);
  });
  it('uses the retained full candidate on recovery and refuses a changed tier', async () => {
    const db = harness();
    db.options.pin = { requested_alias: 'binh-minh', candidate: db.options.candidates[0], workspace_protected: false, explicit_choice: false };
    expect((await reserveManagedExecution(db, 'account', request(), 'binh-minh', 'request'))?.data.access_alias).toBe('binh-minh');
    await expect(reserveManagedExecution(db, 'account', request(), 'nhat-thuc', 'request')).rejects.toThrow('execution_route_changed');
  });
  it('checks reservation bindings even when all private task headers were removed', async () => {
    const db = harness();
    await expect(authorizeExecutionReservation(db, 'account', new Request('http://localhost'), 'reservation', 'binh-minh')).rejects.toThrow('training_task_invalid');
    expect(db.rpc.mock.calls[0]).toEqual(['authorize_execution_reservation', expect.objectContaining({ target_identity_id: null, target_task_id: null, target_reservation_id: 'reservation' })]);
  });
});
