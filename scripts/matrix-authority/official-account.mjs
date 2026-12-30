#!/usr/bin/env node
// Operator command for migration 0187 (spec/official-accounts/v1): which accounts Atum vouches
// for, and the Founder. Dry run by default: it reads atum.account_verification_plan and prints
// what --apply would do. --apply sets the tier and role and, with --handle, assigns that handle
// through 0154's alias_operator_assign (by exception when it is a reserved root such as
// founder), in one transaction. --clear takes the account off the list (the kill switch).
//
//   ATUM_OFFICIAL_ACCOUNT_DATABASE_URL=postgresql://... \
//   node --experimental-strip-types scripts/matrix-authority/official-account.mjs \
//     --matrix-user '@user-<32 hex>:atumplatform.com' --tier official --role founder --handle founder \
//     --operator op:minh --reason 'the Founder account (O7)' [--apply]
//   node ... official-account.mjs --clear --matrix-user '@…' --operator op:minh --reason '…' [--apply]
//
// Request IDs derive from the operator, the Matrix user, the action and the generation the plan
// read, so rerunning a command that already went through replays it or changes nothing; it never
// applies twice. Prints OFFICIAL_ACCOUNT_PLAN, then OFFICIAL_ACCOUNT_DRY_RUN, OFFICIAL_ACCOUNT_OK
// or OFFICIAL_ACCOUNT_REFUSED <code> (exit 1). Never a database URL, a secret or an email address.
import { createHash } from 'node:crypto';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import pg from 'pg';
import { pgRpc } from './human-matrix-users-backfill.mjs';

const MATRIX_USER = /^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?$/;
const HANDLE = /^@?[A-Za-z][A-Za-z0-9_]{2,31}$/;
const OPERATOR = /^[A-Za-z0-9._@:+-]{1,128}$/;
const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
const CODE = /^[a-z][a-z0-9_]{2,63}$/;

export class OfficialAccountRefusal extends Error {
  constructor(code) { super(code); this.code = code; }
}

/** A request ID that is the same for the same operator, Matrix user, action and generation. */
export function requestId(operator, matrixUser, action, generation) {
  const hex = createHash('sha256').update(JSON.stringify(['atum.official-account/1', operator, matrixUser, action, generation]))
    .digest('hex');
  const variant = ((Number.parseInt(hex[16], 16) & 3) | 8).toString(16);
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-8${hex.slice(13, 16)}-${variant}${hex.slice(17, 20)}-${hex.slice(20, 32)}`;
}

/** Flags to a checked command; anything else is a usage error (exit 2). */
export function parseOfficialAccountArgs(argv) {
  const input = { apply: false, clear: false, role: null, tier: null, handle: null };
  const values = {};
  for (let index = 0; index < argv.length; index += 1) {
    const flag = argv[index];
    if (flag === '--apply' || flag === '--clear') { input[flag.slice(2)] = true; continue; }
    if (!['--matrix-user', '--tier', '--role', '--handle', '--operator', '--reason'].includes(flag)
      || Object.hasOwn(values, flag) || index + 1 >= argv.length) throw new Error('usage');
    values[flag] = argv[index += 1];
  }
  input.matrixUser = values['--matrix-user'];
  input.operator = values['--operator'];
  input.reason = values['--reason'];
  if (typeof input.matrixUser !== 'string' || input.matrixUser.length > 1024 || !MATRIX_USER.test(input.matrixUser)
    || typeof input.operator !== 'string' || !OPERATOR.test(input.operator) || input.operator.startsWith('migration:')
    || typeof input.reason !== 'string' || input.reason.length < 1 || input.reason.length > 500) throw new Error('usage');
  if (input.clear) {
    if (['--tier', '--role', '--handle'].some(flag => Object.hasOwn(values, flag))) throw new Error('usage');
    return input;
  }
  input.tier = values['--tier'];
  const role = values['--role'] ?? 'none';
  if (!['official', 'verified'].includes(input.tier) || !['founder', 'none'].includes(role)
    || (role === 'founder' && input.tier !== 'official')) throw new Error('usage');
  input.role = role === 'none' ? null : role;
  if (values['--handle'] !== undefined) {
    if (!HANDLE.test(values['--handle'])) throw new Error('usage');
    input.handle = values['--handle'].replace(/^@/, '').toLowerCase();
  }
  return input;
}

/** What the command would do, from the plan, with any refusal the plan already shows. */
function planned(plan, input) {
  if (plan === null || typeof plan !== 'object' || !(plan.principal === null || UUID.test(plan.principal))
    || !Number.isSafeInteger(plan.generation) || plan.generation < 0) throw new OfficialAccountRefusal('plan_unavailable');
  const handle = input.handle === null ? null : plan.handle;
  if (handle !== null && (handle === undefined || typeof handle !== 'object' || handle.handle !== input.handle
    || !Number.isSafeInteger(handle.generation) || handle.generation < 0)) throw new OfficialAccountRefusal('plan_unavailable');
  const state = input.clear ? 'unchanged' : handle === null ? 'none'
    : handle.state === 'assigned' ? (handle.holder === 'self' ? 'assigned' : 'taken')
    : plan.current_handle !== null ? 'another_held' : handle.reserved ? 'assign_by_exception' : 'assign';
  const refusal = plan.principal === null ? 'account_verification_not_recorded'
    : input.clear ? null
    : plan.active !== true ? 'account_verification_denied'
    : input.role === 'founder' && plan.founder === 'other' ? 'account_verification_role_taken'
    : state === 'taken' ? 'alias_unavailable' : state === 'another_held' ? 'alias_rename_unavailable' : null;
  return { handle: state, refusal, assign: state.startsWith('assign_') || state === 'assign' ? handle : null };
}

/**
 * Runs one command. `rpc` is pgRpc over a service-role session; `transaction(work)` runs
 * `work` atomically (the CLI: begin/commit; the seam proof: a savepoint); `lastError()` names
 * the SQL refusal behind pgRpc's redacted status. Returns the printed lines and whether it
 * went through.
 */
export async function runOfficialAccount({ rpc, transaction, lastError = () => null, input }) {
  const lines = [];
  const before = lastError();
  try {
    return await transaction(async () => {
      const plan = await rpc('account_verification_plan', { p_matrix_user: input.matrixUser, p_handle: input.handle });
      const step = planned(plan, input);
      lines.push(`OFFICIAL_ACCOUNT_PLAN principal=${plan.principal ?? 'none'} action=${input.clear ? 'clear' : 'set'}`
        + ` tier=${input.clear ? 'none' : input.tier} role=${input.clear ? 'none' : input.role ?? 'none'}`
        + ` handle=${step.handle} generation=${plan.generation}`);
      if (step.refusal) throw new OfficialAccountRefusal(step.refusal);
      if (!input.apply) {
        lines.push('OFFICIAL_ACCOUNT_DRY_RUN nothing changed; add --apply');
        return { ok: true, lines, commit: false };
      }
      if (input.clear) {
        const cleared = await rpc('account_verification_clear', { p_operator: input.operator, p_matrix_user: input.matrixUser,
          p_reason: input.reason, p_request: requestId(input.operator, input.matrixUser, 'clear', plan.generation) });
        lines.push(`OFFICIAL_ACCOUNT_OK action=clear generation=${cleared.generation}${cleared.replayed ? ' replayed=true' : ''}`);
        return { ok: true, lines, commit: true };
      }
      const set = await rpc('account_verification_set', { p_operator: input.operator, p_matrix_user: input.matrixUser,
        p_tier: input.tier, p_role: input.role, p_reason: input.reason,
        p_request: requestId(input.operator, input.matrixUser, `set:${input.tier}:${input.role ?? 'none'}`, plan.generation) });
      if (step.assign) {
        await rpc('alias_operator_assign', { p_operator: input.operator, p_handle: input.handle, p_target: plan.principal,
          p_expected_generation: step.assign.generation, p_reason: input.reason, p_exception: step.assign.reserved === true,
          p_request: requestId(input.operator, input.matrixUser, `assign:${input.handle}`, step.assign.generation) });
      }
      lines.push(`OFFICIAL_ACCOUNT_OK handle=${input.handle ?? 'none'} generation=${set.generation} tier=${set.tier}`
        + ` role=${set.role ?? 'none'}${set.replayed ? ' replayed=true' : ''}`);
      return { ok: true, lines, commit: true };
    });
  } catch (error) {
    const raw = lastError() === before ? null : lastError();
    const code = error instanceof OfficialAccountRefusal ? error.code
      : raw && CODE.test(raw.message ?? '') ? raw.message : raw?.code ? `sqlstate_${raw.code}` : 'unavailable';
    lines.push(`OFFICIAL_ACCOUNT_REFUSED ${code}`);
    return { ok: false, lines, code };
  }
}

/** pgRpc over a client that remembers the last SQL error it raised (pgRpc redacts it). */
export function rememberingRpc(client, options) {
  let last = null;
  const watched = {
    query: async (...args) => {
      try { return await client.query(...args); }
      catch (error) { last = { code: error?.code, message: error?.message }; throw error; }
    },
  };
  return { rpc: pgRpc(watched, options), lastError: () => last, reset: () => { last = null; } };
}

const invokedPath = process.argv[1] ? path.resolve(process.argv[1]) : null;
if (invokedPath === fileURLToPath(import.meta.url)) {
  let input;
  try { input = parseOfficialAccountArgs(process.argv.slice(2)); }
  catch {
    console.error('usage: official-account.mjs --matrix-user @… --operator OP --reason TEXT'
      + ' (--tier official|verified [--role founder|none] [--handle NAME] | --clear) [--apply]');
    process.exit(2);
  }
  const url = process.env.ATUM_OFFICIAL_ACCOUNT_DATABASE_URL;
  if (!url) {
    console.error('ATUM_OFFICIAL_ACCOUNT_DATABASE_URL is required');
    process.exit(2);
  }
  const db = new pg.Client({ connectionString: url, statement_timeout: 10_000, application_name: 'atum-official-account' });
  await db.connect();
  try {
    await db.query('set role service_role');
    const { rpc, lastError } = rememberingRpc(db);
    const result = await runOfficialAccount({
      rpc, lastError, input,
      transaction: async (work) => {
        await db.query('begin');
        try {
          const outcome = await work();
          await db.query(outcome.commit ? 'commit' : 'rollback');
          return outcome;
        } catch (error) {
          await db.query('rollback').catch(() => {});
          throw error;
        }
      },
    });
    for (const line of result.lines) console.log(line);
    process.exitCode = result.ok ? 0 : 1;
  } finally {
    await db.end();
  }
}
