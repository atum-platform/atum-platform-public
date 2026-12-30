#!/usr/bin/env node
// Operator command for migration 0271: the cloud-controlled roster presentation
// policy that the app catalog and official-account answer resolve for one
// authenticated person. Dry run by default: it reads the plan and prints what
// --apply would do. It changes presentation only (default/order/state and the
// narrow internal audience assignment); it never writes a Matrix account, room,
// consent, link, launch, bot or provider row.
//
//   ATUM_ROSTER_POLICY_DATABASE_URL=postgresql://... \
//   node --experimental-strip-types scripts/matrix-authority/roster-policy.mjs \
//     --entry-kind app --entry-id 6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001 --audience public \
//     --default true --order 6 --state coming_soon \
//     --operator op:minh --reason 'public placeholder roster' [--apply]
//   node ... roster-policy.mjs --entry-kind app --entry-id <uuid> --audience internal --clear \
//     --operator op:minh --reason '...' [--apply]
//   node ... roster-policy.mjs --assign-principal <uuid> --operator op:minh --reason '...' [--apply]
//   node ... roster-policy.mjs --unassign-principal <uuid> --operator op:minh --reason '...' [--apply]
//
// Request IDs derive from the operator, action, target and the generation the
// plan read, so rerunning a command that already applied replays it or changes
// nothing; it never applies twice. Prints ROSTER_POLICY_PLAN, then
// ROSTER_POLICY_DRY_RUN, ROSTER_POLICY_OK or ROSTER_POLICY_REFUSED <code>
// (exit 1). Never a database URL, a secret or an account email.
import { createHash } from 'node:crypto';
import { realpathSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import pg from 'pg';

/** Named-argument RPC over a pg client, with pgRpc's redacted status wording. */
export function pgRpc(client) {
  let queue = Promise.resolve();
  return (name, args) => {
    if (!/^[a-z][a-z0-9_]*$/.test(name) || !Object.keys(args).every(key => /^p_[a-z0-9_]+$/.test(key)))
      return Promise.reject(new Error('rpc_shape'));
    const keys = Object.keys(args);
    const sql = `select atum.${name}(${keys.map((key, index) => `${key} => $${index + 1}`).join(', ')}) as r`;
    const call = queue.then(async () => (await client.query(sql, keys.map(key => args[key]))).rows[0]?.r);
    queue = call.then(() => undefined, () => undefined);
    return call;
  };
}

const OPERATOR = /^[A-Za-z0-9._@:+-]{1,128}$/;
const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
const CODE = /^[a-z][a-z0-9_]{2,63}$/;
const ENTRY_KIND = ['app', 'official_account'];
const AUDIENCE = ['internal', 'public'];
const STATE = ['available', 'coming_soon'];

export class RosterPolicyRefusal extends Error {
  constructor(code) { super(code); this.code = code; }
}

/** Same operator/action/target/generation → the same request ID. */
export function requestId(operator, action, target, generation) {
  const hex = createHash('sha256').update(JSON.stringify(['atum.roster-policy/1', operator, action, target, generation]))
    .digest('hex');
  const variant = ((Number.parseInt(hex[16], 16) & 3) | 8).toString(16);
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-8${hex.slice(13, 16)}-${variant}${hex.slice(17, 20)}-${hex.slice(20, 32)}`;
}

function boolean(value) {
  if (value === 'true') return true;
  if (value === 'false') return false;
  throw new Error('usage');
}

/** Flags to a checked command; anything else is a usage error (exit 2). */
export function parseRosterPolicyArgs(argv) {
  const values = {};
  const input = { apply: false, clear: false, assignPrincipal: null, unassignPrincipal: null };
  for (let index = 0; index < argv.length; index += 1) {
    const flag = argv[index];
    if (flag === '--apply' || flag === '--clear') { input[flag.slice(2)] = true; continue; }
    if (!['--entry-kind', '--entry-id', '--audience', '--default', '--order', '--state',
      '--assign-principal', '--unassign-principal', '--operator', '--reason'].includes(flag)
      || Object.hasOwn(values, flag) || index + 1 >= argv.length) throw new Error('usage');
    values[flag] = argv[index += 1];
  }
  input.operator = values['--operator'];
  input.reason = values['--reason'];
  if (typeof input.operator !== 'string' || !OPERATOR.test(input.operator) || input.operator.startsWith('migration:')
    || typeof input.reason !== 'string' || input.reason.trim().length < 1 || input.reason.length > 200) throw new Error('usage');
  if (values['--assign-principal'] !== undefined || values['--unassign-principal'] !== undefined) {
    if (values['--assign-principal'] !== undefined && values['--unassign-principal'] !== undefined) throw new Error('usage');
    if (Object.hasOwn(values, '--entry-kind') || Object.hasOwn(values, '--entry-id') || Object.hasOwn(values, '--audience')
      || Object.hasOwn(values, '--default') || Object.hasOwn(values, '--order') || Object.hasOwn(values, '--state')
      || input.clear) throw new Error('usage');
    const principal = values['--assign-principal'] ?? values['--unassign-principal'];
    if (!UUID.test(principal)) throw new Error('usage');
    input.assignPrincipal = values['--assign-principal'] === undefined ? null : principal;
    input.unassignPrincipal = values['--unassign-principal'] === undefined ? null : principal;
    return input;
  }
  input.entryKind = values['--entry-kind'];
  input.entryId = values['--entry-id'];
  input.audience = values['--audience'];
  if (!ENTRY_KIND.includes(input.entryKind) || !AUDIENCE.includes(input.audience)
    || typeof input.entryId !== 'string' || input.entryId.length < 1 || input.entryId.length > 64
    || (input.entryKind === 'app' && !UUID.test(input.entryId))
    || (input.entryKind === 'official_account' && input.entryId !== 'founder')) throw new Error('usage');
  if (input.clear) {
    if (['--default', '--order', '--state'].some(flag => Object.hasOwn(values, flag))) throw new Error('usage');
    return input;
  }
  input.default = boolean(values['--default']);
  input.order = values['--order'];
  input.state = values['--state'];
  if (!/^\d{1,10}$/u.test(input.order ?? '') || !STATE.includes(input.state)) throw new Error('usage');
  input.order = Number(input.order);
  if (!Number.isSafeInteger(input.order) || input.order > 2147483647) throw new Error('usage');
  return input;
}

const targetOf = input => input.assignPrincipal ?? input.unassignPrincipal ?? `${input.entryKind}:${input.entryId}:${input.audience}`;
const actionOf = input => input.assignPrincipal ? 'assign' : input.unassignPrincipal ? 'unassign'
  : input.clear ? 'clear' : 'set';

/**
 * Runs one command. `rpc` is pgRpc over a service-role session; `transaction`
 * runs `work` atomically; `lastError()` names the SQL refusal behind pgRpc's
 * redacted status. Returns the printed lines and whether it committed.
 */
export async function runRosterPolicy({ rpc, transaction, lastError = () => null, input }) {
  const lines = [];
  const before = lastError();
  const action = actionOf(input);
  try {
    return await transaction(async () => {
      if (input.assignPrincipal || input.unassignPrincipal) {
        const principal = targetOf(input);
        const plan = await rpc('roster_audience_plan', { p_principal: principal });
        if (plan === null || typeof plan !== 'object' || plan.principal !== principal) throw new RosterPolicyRefusal('plan_unavailable');
        lines.push(`ROSTER_POLICY_PLAN action=${action} principal=${principal} exists=${plan.exists === true}`
          + ` kind=${plan.kind ?? 'none'} state=${plan.state ?? 'none'} audience=${plan.audience ?? 'none'}`);
        if (input.assignPrincipal) {
          if (plan.exists !== true || plan.kind !== 'human' || plan.state !== 'active') throw new RosterPolicyRefusal('roster_policy_denied');
        }
        if (!input.apply) {
          lines.push('ROSTER_POLICY_DRY_RUN nothing changed; add --apply');
          return { ok: true, lines, commit: false };
        }
        const generation = Number.isSafeInteger(plan.generation) ? plan.generation : 0;
        const result = input.assignPrincipal
          ? await rpc('roster_audience_assign', { p_operator: input.operator, p_request: requestId(input.operator, action, principal, generation),
            p_principal: principal, p_reason: input.reason })
          : await rpc('roster_audience_clear', { p_operator: input.operator, p_request: requestId(input.operator, action, principal, generation),
            p_principal: principal, p_reason: input.reason });
        lines.push(`ROSTER_POLICY_OK action=${action} principal=${principal} audience=${result.audience ?? 'public'}`
          + `${result.replayed ? ' replayed=true' : ''}`);
        return { ok: true, lines, commit: true };
      }

      const plan = await rpc('roster_policy_plan', { p_entry_kind: input.entryKind, p_entry_id: input.entryId });
      if (plan === null || typeof plan !== 'object' || !Array.isArray(plan.rows)) throw new RosterPolicyRefusal('plan_unavailable');
      const current = plan.rows.find(row => row.audience === input.audience) ?? null;
      const generation = Number.isSafeInteger(current?.generation) ? current.generation : 0;
      const currentText = current === null ? 'none'
        : `${current.roster_default}/${current.roster_order}/${current.roster_state}`;
      lines.push(`ROSTER_POLICY_PLAN action=${action} entry=${input.entryKind}:${input.entryId} audience=${input.audience}`
        + ` current=${currentText} generation=${generation}`);
      if (!input.apply) {
        lines.push('ROSTER_POLICY_DRY_RUN nothing changed; add --apply');
        return { ok: true, lines, commit: false };
      }
      const result = input.clear
        ? await rpc('roster_policy_clear', { p_operator: input.operator,
          p_request: requestId(input.operator, action, targetOf(input), generation),
          p_entry_kind: input.entryKind, p_entry_id: input.entryId, p_audience: input.audience, p_reason: input.reason })
        : await rpc('roster_policy_set', { p_operator: input.operator,
          p_request: requestId(input.operator, action, targetOf(input), generation),
          p_entry_kind: input.entryKind, p_entry_id: input.entryId, p_audience: input.audience,
          p_roster_default: input.default, p_roster_order: input.order, p_roster_state: input.state, p_reason: input.reason });
      lines.push(`ROSTER_POLICY_OK action=${action} entry=${input.entryKind}:${input.entryId} audience=${input.audience}`
        + ` generation=${result.generation}${result.replayed ? ' replayed=true' : ''}`);
      return { ok: true, lines, commit: true };
    });
  } catch (error) {
    const raw = lastError() === before ? null : lastError();
    const code = error instanceof RosterPolicyRefusal ? error.code
      : raw && CODE.test(raw.message ?? '') ? raw.message : raw?.code ? `sqlstate_${raw.code}` : 'unavailable';
    lines.push(`ROSTER_POLICY_REFUSED ${code}`);
    return { ok: false, lines, code };
  }
}

const invokedPath = process.argv[1] ? realpathSync(path.resolve(process.argv[1])) : null;
if (invokedPath === realpathSync(fileURLToPath(import.meta.url))) {
  let input;
  try { input = parseRosterPolicyArgs(process.argv.slice(2)); }
  catch {
    console.error('usage: roster-policy.mjs --entry-kind app|official_account --entry-id ID --audience internal|public'
      + ' (--default true|false --order N --state available|coming_soon | --clear)'
      + ' | --assign-principal UUID | --unassign-principal UUID'
      + ' --operator OP --reason TEXT [--apply]');
    process.exit(2);
  }
  const url = process.env.ATUM_ROSTER_POLICY_DATABASE_URL;
  if (!url) {
    console.error('ATUM_ROSTER_POLICY_DATABASE_URL is required');
    process.exit(2);
  }
  const db = new pg.Client({ connectionString: url, statement_timeout: 10_000, application_name: 'atum-roster-policy' });
  await db.connect();
  try {
    await db.query('set role service_role');
    let last = null;
    const watched = {
      query: async (...args) => {
        try { return await db.query(...args); }
        catch (error) { last = { code: error?.code, message: error?.message }; throw error; }
      },
    };
    const rpc = pgRpc(watched);
    const result = await runRosterPolicy({
      rpc, lastError: () => last, input,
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
