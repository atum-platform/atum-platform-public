#!/usr/bin/env node
// Operator command for migration 0390 (company funding go-live, owner decision D1).
// Dry run by default: it runs the real SQL entry point inside a transaction and
// rolls it back, so the preview is exactly what --apply would do (or the exact
// refusal). Nothing is committed without --apply.
//
//   ATUM_COMPANY_FUNDING_DATABASE_URL=postgresql://... \
//   node scripts/matrix-authority/company-funding-operator.mjs --plan --company <uuid>
//   node ... --retire --company <uuid> --operator op:minh --reason '...' [--apply] [--receipt FILE]
//   node ... --grant --company <uuid> --protons 80000 --operator op:minh --reason '...' [--sequence 1] [--apply]
//   node ... --reverse --request <grant request uuid> --operator op:minh --reason '...' [--apply]
//
// Request IDs derive from operator, action and target (and amount and sequence
// for a grant), so rerunning an applied command replays it and never applies
// twice. Prints COMPANY_FUNDING_PLAN, then COMPANY_FUNDING_DRY_RUN,
// COMPANY_FUNDING_OK or COMPANY_FUNDING_REFUSED <code> (exit 1). Never a
// database URL, a secret, a name or an address.
import { createHash } from 'node:crypto';
import { realpathSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import pg from 'pg';
import { pgRpc } from './roster-policy.mjs';

const OPERATOR = /^[A-Za-z0-9._@:+-]{1,128}$/;
const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
const CODE = /^[a-z][a-z0-9_]{2,63}$/;
const MICRO = 1_000_000;
const MAX_PROTONS = 100_000;

export class CompanyFundingRefusal extends Error {
  constructor(code) { super(code); this.code = code; }
}

/** Same inputs → the same request ID (a UUIDv8 over a domain-separated hash). */
export function requestId(...parts) {
  const hex = createHash('sha256').update(JSON.stringify(['atum.company-funding-operator/1', ...parts])).digest('hex');
  const variant = ((Number.parseInt(hex[16], 16) & 3) | 8).toString(16);
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-8${hex.slice(13, 16)}-${variant}${hex.slice(17, 20)}-${hex.slice(20, 32)}`;
}

const ACTIONS = ['--plan', '--retire', '--grant', '--reverse'];
const VALUED = ['--company', '--protons', '--sequence', '--request', '--operator', '--reason', '--receipt'];

/** Flags to a checked command; anything else is a usage error (exit 2). */
export function parseCompanyFundingArgs(argv) {
  const values = {};
  const input = { action: null, apply: false };
  for (let index = 0; index < argv.length; index += 1) {
    const flag = argv[index];
    if (flag === '--apply') { input.apply = true; continue; }
    if (ACTIONS.includes(flag)) {
      if (input.action) throw new Error('usage');
      input.action = flag.slice(2);
      continue;
    }
    if (!VALUED.includes(flag) || Object.hasOwn(values, flag) || index + 1 >= argv.length) throw new Error('usage');
    values[flag] = argv[index += 1];
  }
  if (!input.action) throw new Error('usage');
  const allowed = {
    plan: ['--company'],
    retire: ['--company', '--operator', '--reason', '--receipt'],
    grant: ['--company', '--protons', '--sequence', '--operator', '--reason', '--receipt'],
    reverse: ['--request', '--operator', '--reason', '--receipt'],
  }[input.action];
  if (Object.keys(values).some(flag => !allowed.includes(flag))) throw new Error('usage');
  if (input.action === 'plan' && input.apply) throw new Error('usage');
  if (input.action !== 'reverse') {
    if (!UUID.test(values['--company'] ?? '')) throw new Error('usage');
    input.company = values['--company'];
  }
  if (input.action === 'plan') return input;
  input.operator = values['--operator'];
  input.reason = values['--reason'];
  if (typeof input.operator !== 'string' || !OPERATOR.test(input.operator) || input.operator.startsWith('migration:')
    || typeof input.reason !== 'string' || input.reason.trim().length < 1 || input.reason.length > 200) throw new Error('usage');
  input.receipt = values['--receipt'] ?? null;
  if (input.action === 'grant') {
    const protons = values['--protons'] ?? '';
    const sequence = values['--sequence'] ?? '1';
    if (!/^[1-9]\d{0,5}$/u.test(protons) || Number(protons) > MAX_PROTONS || !/^[1-9]\d{0,3}$/u.test(sequence))
      throw new Error('usage');
    input.protons = Number(protons);
    input.sequence = Number(sequence);
  }
  if (input.action === 'reverse') {
    if (!UUID.test(values['--request'] ?? '')) throw new Error('usage');
    input.request = values['--request'];
  }
  return input;
}

const protons = micro => (Number(micro) / MICRO).toString();

function planLine(plan) {
  if (plan?.exists !== true) return `COMPANY_FUNDING_PLAN company=${plan?.company ?? 'unknown'} exists=false`;
  const members = Object.entries(plan.members ?? {}).map(([state, n]) => `${state}:${n}`).join(',') || 'none';
  const ai = plan.companyAI ? `${plan.companyAI.enabled ? 'on' : 'off'}/${plan.companyAI.state}` : 'none';
  const s = plan.starter ?? {};
  return `COMPANY_FUNDING_PLAN company=${plan.company} kind=${plan.kind} state=${plan.state} retired=${plan.retired}`
    + ` members=${members} companyAI=${ai} ledgerAccounts=${plan.ledgerAccounts}`
    + ` available=${protons(plan.balances?.available ?? 0)} promo=${protons(plan.balances?.promo ?? 0)}`
    + ` held=${protons(plan.balances?.held ?? 0)}`
    + ` starter=${s.claimedByThisCompany ? 'claimed_here' : s.claimed ? `claimed_by:${s.claimCompany}`
      : s.targetIsThisCompany ? 'next_here' : s.target ? `next:${s.target}` : 'none'}`
    + `${!s.claimed && s.target && s.provisional ? ' provisional=true' : ''}`
    + ` creatorBound=${s.creatorBound === true} ownerGrants=${(plan.ownerGrants ?? []).length}`
    + ` retirement=${plan.retirement ? 'recorded' : 'none'}`;
}

/**
 * Runs one command. `rpc` is pgRpc over a service-role session; `transaction`
 * runs `work` atomically and commits only when it returns commit=true;
 * `lastError()` names the SQL refusal behind pgRpc. Returns printed lines,
 * whether it succeeded, and a receipt object.
 */
export async function runCompanyFunding({ rpc, transaction, lastError = () => null, input, now = () => new Date() }) {
  const lines = [];
  const before = lastError();
  const receipt = { schema: 'atum.company-funding-operator.receipt/1', action: input.action, apply: input.apply,
    at: now().toISOString() };
  try {
    return await transaction(async () => {
      let company = input.company;
      let request = null;
      if (input.action === 'reverse') {
        request = input.request;
        const located = await rpc('company_operator_grant_reverse', {
          p_operator: input.operator, p_request: request, p_note: input.reason });
        company = located?.company;
        if (!UUID.test(company ?? '')) throw new CompanyFundingRefusal('grant_unavailable');
        const plan = await rpc('company_operator_funding_plan', { p_company: company });
        lines.push(planLine(plan));
        receipt.result = located;
        receipt.planAfter = plan;
        lines.push(`${input.apply ? 'COMPANY_FUNDING_OK' : 'COMPANY_FUNDING_DRY_RUN'} action=reverse request=${request}`
          + ` company=${company} reversed=${protons(located.amount)} operation=${located.operation}`
          + ` available=${protons(located.balances?.available ?? 0)}${located.replayed ? ' replayed=true' : ''}`
          + `${input.apply ? '' : ' (rolled back; add --apply)'}`);
        return { ok: true, lines, receipt, commit: input.apply };
      }
      const planBefore = await rpc('company_operator_funding_plan', { p_company: company });
      if (planBefore === null || typeof planBefore !== 'object') throw new CompanyFundingRefusal('plan_unavailable');
      lines.push(planLine(planBefore));
      receipt.planBefore = planBefore;
      if (input.action === 'plan') return { ok: true, lines, receipt, commit: false };
      if (planBefore.exists !== true) throw new CompanyFundingRefusal('matrix_not_found');

      let result;
      if (input.action === 'retire') {
        request = requestId(input.operator, 'retire', company);
        result = await rpc('company_operator_retire', {
          p_operator: input.operator, p_request: request, p_company: company, p_note: input.reason });
      } else {
        request = requestId(input.operator, 'grant', company, input.protons, input.sequence);
        result = await rpc('company_operator_grant_promo', {
          p_operator: input.operator, p_request: request, p_company: company,
          p_amount: input.protons * MICRO, p_note: input.reason });
      }
      const planAfter = await rpc('company_operator_funding_plan', { p_company: company });
      receipt.request = request;
      receipt.result = result;
      receipt.planAfter = planAfter;
      const detail = input.action === 'retire'
        ? `retired=${result.retired === true} aiFenced=${result.aiFenced === true}`
        : `granted=${input.protons} reason=company_owner_grant operation=${result.operation}`
          + ` available=${protons(result.balances?.available ?? 0)}`;
      lines.push(planLine(planAfter));
      lines.push(`${input.apply ? 'COMPANY_FUNDING_OK' : 'COMPANY_FUNDING_DRY_RUN'} action=${input.action}`
        + ` request=${request} company=${company} ${detail}${result.replayed ? ' replayed=true' : ''}`
        + `${input.apply ? '' : ' (rolled back; add --apply)'}`);
      return { ok: true, lines, receipt, commit: input.apply };
    });
  } catch (error) {
    const raw = lastError() === before ? null : lastError();
    const code = error instanceof CompanyFundingRefusal ? error.code
      : raw && CODE.test(raw.message ?? '') ? raw.message : raw?.code ? `sqlstate_${raw.code}` : 'unavailable';
    lines.push(`COMPANY_FUNDING_REFUSED ${code}`);
    return { ok: false, lines, code, receipt: { ...receipt, refused: code } };
  }
}

const invokedPath = process.argv[1] ? realpathSync(path.resolve(process.argv[1])) : null;
if (invokedPath === realpathSync(fileURLToPath(import.meta.url))) {
  let input;
  try { input = parseCompanyFundingArgs(process.argv.slice(2)); }
  catch {
    console.error('usage: company-funding-operator.mjs --plan --company UUID'
      + ' | --retire --company UUID | --grant --company UUID --protons N [--sequence N]'
      + ' | --reverse --request UUID; mutating forms need --operator OP --reason TEXT [--apply] [--receipt FILE]');
    process.exit(2);
  }
  const url = process.env.ATUM_COMPANY_FUNDING_DATABASE_URL;
  if (!url) {
    console.error('ATUM_COMPANY_FUNDING_DATABASE_URL is required');
    process.exit(2);
  }
  const db = new pg.Client({ connectionString: url, statement_timeout: 15_000, application_name: 'atum-company-funding' });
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
    const result = await runCompanyFunding({
      rpc: pgRpc(watched), lastError: () => last, input,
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
    if (input.receipt) writeFileSync(input.receipt, `${JSON.stringify(result.receipt, null, 2)}\n`, { mode: 0o600 });
    process.exitCode = result.ok ? 0 : 1;
  } finally {
    await db.end();
  }
}
