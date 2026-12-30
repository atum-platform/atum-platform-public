// Pure record/DB helpers for the one-shot memory collector runner.
//
// The job record is the operator-owned approval: exactly one version and one
// owner principal. It deliberately carries no issuer, MAS subject, token or
// configuration path. The runner resolves the canonical issuer/subject from the
// existing service-role tables for that one principal; it never enumerates
// owners and never accepts a caller-supplied identity triple.

import { constants } from 'node:fs';
import { open } from 'node:fs/promises';
import { isAbsolute } from 'node:path';

export const JOB_RECORD_MAX_BYTES = 4_096;
export const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/iu;

const O_NOFOLLOW = constants.O_NOFOLLOW ?? 0;

export function recordError(code) {
  return Object.assign(new Error(code), { code });
}

/** Closed job-record shape: exactly `version` and `owner`, nothing else. */
export function parseJobRecord(value) {
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw recordError('invalid_record_shape');
  const keys = Object.keys(value).sort();
  if (keys.length !== 2 || keys[0] !== 'owner' || keys[1] !== 'version') throw recordError('invalid_record_shape');
  if (value.version !== 1) throw recordError('invalid_record_shape');
  if (typeof value.owner !== 'string' || !UUID.test(value.owner)) throw recordError('invalid_record_shape');
  return { principal: value.owner };
}

/**
 * Read a bounded, operator-owned, non-symlink job record. The same private-file
 * rules as the managed runtime configuration apply: absolute path, O_NOFOLLOW,
 * regular file, no group/other permission bits, the process owner, and a small
 * size ceiling. The file content is never logged.
 */
export async function readJobRecord(path) {
  if (typeof path !== 'string' || !isAbsolute(path)) throw recordError('invalid_record_path');
  let file;
  try {
    file = await open(path, constants.O_RDONLY | O_NOFOLLOW);
  } catch (error) {
    if (error?.code === 'ELOOP') throw recordError('invalid_record_file');
    throw recordError(error?.code === 'ENOENT' ? 'invalid_record_path' : 'invalid_record_file');
  }
  try {
    const stat = await file.stat();
    if (!stat.isFile() || stat.size === 0 || stat.size > JOB_RECORD_MAX_BYTES
      || (stat.mode & 0o077) !== 0
      || (typeof process.getuid === 'function' && stat.uid !== process.getuid())) {
      throw recordError('invalid_record_file');
    }
    const buffer = Buffer.alloc(JOB_RECORD_MAX_BYTES + 1);
    const { bytesRead } = await file.read(buffer, 0, buffer.length, 0);
    if (bytesRead === 0 || bytesRead > JOB_RECORD_MAX_BYTES) throw recordError('invalid_record_file');
    let value;
    try { value = JSON.parse(buffer.subarray(0, bytesRead).toString('utf8')); }
    catch { throw recordError('invalid_record_json'); }
    return parseJobRecord(value);
  } finally {
    await file.close();
  }
}

// PostgREST builders support cancellation. In-process service adapters may
// return ordinary promises directly.
function withSignal(query, signal) {
  signal?.throwIfAborted();
  return signal && query.abortSignal ? query.abortSignal(signal) : query;
}

/**
 * Resolve the one owner's active-human principal and its canonical identity.
 * Returns null on any missing, suspended, agent, ambiguous or unreadable row.
 * No enumeration and no default owner: the caller supplies exactly one UUID.
 */
export async function resolveOwnerRecord(service, principal, { signal } = {}) {
  if (typeof principal !== 'string' || !UUID.test(principal)) return null;
  let principalResult;
  try {
    const query = service.schema('atum').from('principals').select('state,kind').eq('id', principal);
    principalResult = await withSignal(query, signal).maybeSingle();
  } catch { return null; }
  if (principalResult?.error || !principalResult?.data) return null;
  if (principalResult.data.state !== 'active' || principalResult.data.kind !== 'human') return null;

  let identityResult;
  try {
    const query = service.schema('atum').from('principal_identities').select('issuer,subject').eq('principal', principal);
    identityResult = await withSignal(query, signal).maybeSingle();
  } catch { return null; }
  if (identityResult?.error || !identityResult?.data) return null;
  const issuer = identityResult.data.issuer;
  const subject = identityResult.data.subject;
  if (typeof issuer !== 'string' || issuer.length < 1 || issuer.length > 2_048) return null;
  if (typeof subject !== 'string' || subject.length < 1 || subject.length > 1_024) return null;
  return { principal, issuer, masUser: subject };
}

/** The existing service-role RPC shape, without importing the Next server factory. */
export function rpcFromService(service, getSignal = () => undefined) {
  return async (name, args) => {
    if (typeof name !== 'string' || name.length === 0) throw recordError('rpc_unavailable');
    let result;
    try {
      const signal = getSignal();
      signal?.throwIfAborted();
      const query = service.schema('atum').rpc(name, args);
      result = await withSignal(query, signal);
    }
    catch { throw recordError('rpc_unavailable'); }
    if (result?.error) throw recordError('rpc_unavailable');
    return result?.data;
  };
}

const count = (value) => Number.isSafeInteger(value) && value >= 0 ? value : 0;

/** Strip the cursor, source ids, sender hashes and any text from a collect result. */
export function closedCollectResult(result) {
  if (!result || typeof result !== 'object' || Array.isArray(result)) throw recordError('invalid_result');
  const fence = result.fence && typeof result.fence === 'object' && !Array.isArray(result.fence) ? result.fence : null;
  return {
    complete: result.complete === true,
    pages: count(result.pages),
    records: count(result.records),
    accepted: count(result.accepted),
    duplicate: count(result.duplicate),
    superseded: count(result.superseded),
    withdrawn: count(result.withdrawn),
    skipped: count(result.skipped),
    poisoned: Array.isArray(result.poisoned) ? result.poisoned.length : 0,
    unresolved: Array.isArray(result.unresolvedAttribution) ? result.unresolvedAttribution.length : 0,
    fence: { active: fence?.active === true, since: Number.isSafeInteger(fence?.since) ? fence.since : null },
  };
}

const COLLECTOR_CODES = new Set([
  'not_configured', 'invalid_bound', 'invalid_clock', 'invalid_checkpoint',
  'stale_checkpoint', 'checkpoint_conflict', 'checkpoint_too_large',
  'invalid_matrix_page', 'homeserver_unavailable', 'homeserver_rejected',
  'homeserver_rate_limited', 'agent_projection_unavailable', 'memory_off',
  'memory_unavailable', 'memory_denied', 'ingest_refused', 'invalid_source_event',
  'invalid_receipt', 'invalid_request', 'aborted',
]);

/** Map any thrown value to a closed, non-identifying error category. */
export function closedError(error) {
  const code = typeof error?.code === 'string' ? error.code : '';
  return COLLECTOR_CODES.has(code) ? code : 'memory_unavailable';
}
