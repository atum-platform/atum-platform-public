import { closeSync, constants, existsSync, fstatSync, fsyncSync, lstatSync, openSync, readFileSync, readdirSync, renameSync, unlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';

export const systems = ['turns_and_cloud', 'apps_and_agents', 'drive', 'knowledge', 'storage',
  'commerce', 'apple_and_google', 'matrix', 'telemetry', 'principal'];
export const externalSystems = ['drive', 'knowledge', 'storage', 'matrix', 'telemetry'];
export const runnableSystems = [...externalSystems, 'apple_and_google', 'principal'];
export const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/u;
const phases = ['pending', 'running', 'done', 'failed', 'blocked'];
const targetHours = 24;
const stalledMinutes = 60;

export class Unverified extends Error {}
export class Pending extends Unverified {}
export function requireFact(condition, code) {
  if (!condition) throw new Unverified(code);
}

export function safeCode(error) {
  return error instanceof Unverified && /^[a-z][a-z0-9_]{0,63}$/u.test(error.message)
    ? error.message : 'effect_unverified';
}

function validateRow(row, requestId) {
  requireFact(row?.request === requestId && Object.keys(row.steps ?? {}).length === systems.length &&
    systems.every(system => phases.includes(row.steps[system])), 'queue_request_unverified');
  return row;
}

// SQL serializes operators by request ID. The checkpoint must be on the same
// durable private volume across operator handoffs. fsync the replacement and
// its directory before the first irreversible external call.
export function checkpoint(directory, requestId) {
  const realDirectory = lstatSync(directory);
  requireFact(uuid.test(requestId) && realDirectory.isDirectory() && realDirectory.uid === process.getuid() &&
    !(realDirectory.mode & 0o077), 'checkpoint_permissions');
  const path = join(directory, `${requestId}.json`);
  let saved = { requestId, systems: {} };
  try {
    const fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW);
    try {
      const file = fstatSync(fd);
      requireFact(file.isFile() && file.uid === process.getuid() && !(file.mode & 0o077), 'checkpoint_permissions');
      saved = JSON.parse(readFileSync(fd, 'utf8'));
    } finally { closeSync(fd); }
    requireFact(saved?.requestId === requestId && saved.systems && typeof saved.systems === 'object', 'checkpoint_mismatch');
  } catch (error) { if (error.code !== 'ENOENT') throw error; }
  const syncDirectory = () => {
    const fd = openSync(directory, constants.O_RDONLY | constants.O_DIRECTORY);
    try { fsyncSync(fd); } finally { closeSync(fd); }
  };
  // A killed process can leave a complete temporary checkpoint beside the last
  // committed one. Discard only this request's temp files under the SQL lock.
  for (const name of readdirSync(directory)) {
    if (name.startsWith(`${requestId}.`) && name.endsWith('.tmp') && uuid.test(name.slice(37, -4))) {
      unlinkSync(join(directory, name));
      syncDirectory();
    }
  }
  const replace = next => {
    const temporary = join(directory, `${requestId}.${randomUUID()}.tmp`);
    try {
      const fd = openSync(temporary, 'wx', 0o600);
      try { writeFileSync(fd, JSON.stringify(next)); fsyncSync(fd); } finally { closeSync(fd); }
      renameSync(temporary, path);
      syncDirectory();
      saved = next;
    } finally { if (existsSync(temporary)) unlinkSync(temporary); }
  };
  return {
    read: system => structuredClone(saved.systems[system] ?? {}),
    write(system, value) { replace({ requestId, systems: { ...saved.systems, [system]: value } }); },
    clear(system) {
      if (!Object.hasOwn(saved.systems, system)) return;
      const { [system]: _, ...systems } = saved.systems;
      if (Object.keys(systems).length) replace({ requestId, systems });
      else this.remove();
    },
    remove() {
      if (existsSync(path)) { unlinkSync(path); syncDirectory(); }
    },
  };
}

export async function runRequest({ queue, requestId, system, effects, openJournal, afterEffect = async () => {} }) {
  requireFact(uuid.test(requestId) && runnableSystems.includes(system), 'invalid_request_or_step');
  return queue.exclusive(requestId, async () => {
    const journal = openJournal();
    const row = validateRow(await queue.read(requestId), requestId);
    if (row.state === 'completed') return 'completed';
    requireFact(row.state === 'in_progress' && row.mas_lock_confirmed === true, 'fence_unconfirmed');
    const dependencies = system === 'principal' ? systems.slice(0, -1)
      : system === 'matrix' ? ['turns_and_cloud', 'apps_and_agents', 'apple_and_google'] : systems.slice(0, 2);
    requireFact(dependencies.every(key => row.steps[key] === 'done'), 'predecessor_pending');
    const state = row.steps[system];
    if (state === 'done') {
      requireFact(system !== 'principal', 'completion_unverified');
      return 'done';
    }
    await queue.preflight?.(system === 'apple_and_google' ? 'principal' : system);
    const transition = { pending: 'start', failed: 'retry_with_backoff', blocked: 'operator_resolved' }[state];
    if (transition) requireFact(await queue.transition(requestId, system, transition, null) === 'running', 'step_start_unverified');
    let note = system === 'principal' ? null : 'external_readback';
    if (system === 'apple_and_google') {
      const effect = effects[system];
      requireFact(typeof effect === 'function', 'step_unavailable');
      note = await effect({ requestId, principal: row.principal, queue });
      requireFact(['apple_revoked', 'apple_not_linked', 'apple_no_code', 'apple_code_expired_or_refused'].includes(note),
        'apple_outcome_unverified');
    } else if (system !== 'principal') {
      const saved = journal.read(system);
      try {
        const scope = await queue.scope(requestId, system);
        requireFact(scope?.requestId === requestId && scope.principal === row.principal && scope.system === system,
          'scope_unverified');
        const effect = effects[system];
        requireFact(typeof effect === 'function', 'step_unavailable');
        const replay = Boolean(row.replay_generation && saved.replayGeneration !== row.replay_generation);
        if (replay) saved.replayGeneration = row.replay_generation;
        requireFact(await effect({ requestId, principal: row.principal, scope, saved, queue,
          replay, save: () => journal.write(system, saved) }) === true, 'effect_unverified');
        if (row.replay_generation && Object.keys(saved).length) {
          saved.replayGeneration = row.replay_generation;
          journal.write(system, saved);
        }
      } catch (error) {
        if (!(error instanceof Pending)) {
          requireFact(await queue.transition(requestId, system, 'needs_operator', safeCode(error)) === 'blocked', 'step_block_unverified');
        }
        throw error;
      }
      // Crash or transport loss at this boundary leaves the step running.
      // A new operator runs the same readback/effect before attesting.
      await afterEffect(system);
    }
    // D2's S10 function performs the database erasure and marks completed in
    // this same transaction. No external work or operator assertion follows it.
    requireFact(await queue.transition(requestId, system, 'verified', note) === 'done',
      'step_attestation_unverified');
    const latest = validateRow(await queue.read(requestId), requestId);
    requireFact(latest.steps[system] === 'done', 'step_readback_unverified');
    if (system === 'principal') {
      requireFact(latest.state === 'completed', 'completion_unverified');
      return 'completed';
    }
    return 'done';
  });
}

export function queueMetrics(rows, now = Date.now()) {
  const result = { open: rows.length, oldestAgeSeconds: 0, targetExceeded: 0, deadlineExceeded: 0,
    fenced: 0, stalled: Object.fromEntries(systems.map(system => [system, 0])) };
  for (const row of rows) {
    const age = (now - Date.parse(row.requested_at)) / 1000;
    const deadline = Date.parse(row.completes_by);
    requireFact(Number.isFinite(age) && Number.isFinite(deadline), 'queue_metrics_unverified');
    result.oldestAgeSeconds = Math.max(result.oldestAgeSeconds, Math.floor(age));
    if (age >= targetHours * 3600) result.targetExceeded++;
    if (now >= deadline) result.deadlineExceeded++;
    if (!row.mas_lock_confirmed) result.fenced++;
    for (const { system, state, updated_at } of row.details) {
      requireFact(systems.includes(system) && phases.includes(state) && Number.isFinite(Date.parse(updated_at)), 'queue_metrics_unverified');
      if (state === 'blocked' || state === 'failed' ||
          (state === 'running' && now - Date.parse(updated_at) >= stalledMinutes * 60_000)) result.stalled[system]++;
    }
  }
  return result;
}
