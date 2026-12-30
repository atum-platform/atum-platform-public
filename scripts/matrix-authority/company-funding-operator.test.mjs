import assert from 'node:assert/strict';
import { test } from 'node:test';
import { parseCompanyFundingArgs, requestId, runCompanyFunding } from './company-funding-operator.mjs';

const company = 'd6e07954-be2e-42d0-bcda-7b9efe7e02ce';
const base = ['--operator', 'op:minh', '--reason', 'owner D1'];
const plan = { company, exists: true, kind: 'organization', state: 'active', retired: false, members: { active: 1 },
  companyAI: { enabled: true, state: 'attention' }, ledgerAccounts: false,
  balances: { available: 0, promo: 0, held: 0 }, starter: { candidate: true, claimed: false, target: company, targetIsThisCompany: true, provisional: true },
  ownerGrants: [], retirement: null };

function fixture({ result = {}, failure = null } = {}) {
  const calls = [];
  const commits = [];
  let last = null;
  const rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === failure) {
      last = { code: 'P0001', message: 'company_wallet_not_empty' };
      throw Object.assign(new Error('refused'), { code: 'P0001' });
    }
    return structuredClone(name === 'company_operator_funding_plan' ? plan : result);
  };
  const run = argv => runCompanyFunding({
    rpc, lastError: () => last, input: parseCompanyFundingArgs(argv), now: () => new Date(0),
    transaction: async work => { const outcome = await work(); commits.push(outcome.commit === true); return outcome; },
  });
  return { calls, commits, run };
}

test('accepts only the narrow vocabulary', () => {
  assert.equal(parseCompanyFundingArgs(['--grant', '--company', company, '--protons', '80000', ...base]).protons, 80000);
  for (const argv of [
    [], ['--plan'], ['--plan', '--company', company, '--apply'],
    ['--grant', '--company', company, '--protons', '100001', ...base],
    ['--grant', '--company', company, '--protons', '0', ...base],
    ['--grant', '--company', company, '--protons', '1.5', ...base],
    ['--grant', '--company', company, '--protons', '10'],
    ['--retire', '--company', company, '--protons', '10', ...base],
    ['--retire', '--grant', '--company', company, ...base],
    ['--retire', '--company', company, '--operator', 'migration:x', '--reason', 'r'],
    ['--reverse', '--company', company, ...base],
  ]) assert.throws(() => parseCompanyFundingArgs(argv), /usage/, argv.join(' '));
});

test('request IDs are deterministic per operator, target, amount and sequence', () => {
  assert.equal(requestId('op:minh', 'grant', company, 80000, 1), requestId('op:minh', 'grant', company, 80000, 1));
  assert.notEqual(requestId('op:minh', 'grant', company, 80000, 1), requestId('op:minh', 'grant', company, 80000, 2));
  assert.match(requestId('op:minh', 'retire', company), /^[0-9a-f]{8}-[0-9a-f]{4}-8[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
});

test('a dry run calls the real entry point and never commits', async () => {
  const f = fixture({ result: { operation: '00000000-0000-4000-8000-000000000001', balances: { available: 80000e6 } } });
  const outcome = await f.run(['--grant', '--company', company, '--protons', '80000', ...base]);
  assert.equal(outcome.ok, true);
  assert.deepEqual(f.commits, [false]);
  const grant = f.calls.find(call => call.name === 'company_operator_grant_promo');
  assert.equal(grant.args.p_amount, 80000 * 1_000_000);
  assert.equal(grant.args.p_request, requestId('op:minh', 'grant', company, 80000, 1));
  assert.match(outcome.lines.at(-1), /^COMPANY_FUNDING_DRY_RUN action=grant .* granted=80000 reason=company_owner_grant .* available=80000 \(rolled back; add --apply\)$/);
  assert.match(outcome.lines[0], / starter=next_here provisional=true creatorBound=false /);
});

test('--apply commits and the receipt carries ids and amounts only', async () => {
  const f = fixture({ result: { retired: true, aiFenced: true } });
  const outcome = await f.run(['--retire', '--company', company, ...base, '--apply']);
  assert.deepEqual(f.commits, [true]);
  assert.match(outcome.lines.at(-1), /^COMPANY_FUNDING_OK action=retire .* retired=true aiFenced=true$/);
  assert.equal(outcome.receipt.request, requestId('op:minh', 'retire', company));
  assert.equal(JSON.stringify(outcome.receipt).includes('@'), false);
});

test('a SQL refusal prints its closed code', async () => {
  const f = fixture({ failure: 'company_operator_retire' });
  const outcome = await f.run(['--retire', '--company', company, ...base, '--apply']);
  assert.equal(outcome.ok, false);
  assert.equal(outcome.lines.at(-1), 'COMPANY_FUNDING_REFUSED company_wallet_not_empty');
});
