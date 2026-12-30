import assert from 'node:assert/strict';
import { test } from 'node:test';
import { OFFICIAL_ACCOUNTS_PROFILE, OfficialAccountsSchema } from '@atum/protocol';
import { matrixDomainHandler, matrixRpcError, MatrixAuthorityError, type Rpc } from './matrix-authority.ts';
import { matrixOfficialAccounts } from './matrix-official-accounts.ts';

const owner = { issuer: 'https://mas.example/', subject: 'verified-subject', principal: '18700000-0000-4000-8000-000000000001' };
const FOUNDER = '@user-0123456789abcdef0123456789abcdef:atumplatform.com';
const PARTNER = '@user-fedcba9876543210fedcba9876543210:atumplatform.com';
const answer = {
  founder: { user_id: FOUNDER },
  accounts: [
    { user_id: FOUNDER, tier: 'official', role: 'founder', handle: 'founder' },
    { user_id: PARTNER, tier: 'verified', role: null, handle: null },
  ],
};

function fixture({ active = true, enabled = true, result = answer as unknown, failure }: {
  active?: boolean; enabled?: boolean; result?: unknown; failure?: unknown } = {}) {
  const calls: Array<{ name: string; args: unknown }> = [];
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === 'matrix_resolve_principal') return owner;
    if (failure !== undefined) throw failure;
    if (name === 'official_accounts') return structuredClone(result);
    throw new Error(`unexpected RPC ${name}`);
  };
  const mas = { async introspect() {
    calls.push({ name: 'introspect', args: null });
    return { active, sub: owner.subject, client_id: 'native', token_type: 'access_token', scope: 'openid',
      nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 3600 };
  } };
  const handle = matrixDomainHandler({ issuer: owner.issuer, nativeClientId: 'native' }, mas as never, rpc,
    undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
    undefined, undefined, undefined, undefined, undefined, matrixOfficialAccounts(rpc, () => enabled));
  return { handle, calls, names: () => calls.map(call => call.name) };
}
const get = (headers: Record<string, string> = { authorization: 'Bearer test-only' }, query = '') =>
  new Request(`https://api.example/api/matrix/v1/official-accounts${query}`, { headers });

test('answers the versioned list for the signed-in owner, read once and bound to them', async () => {
  const f = fixture();
  const response = await f.handle(get(), 'official-accounts');
  assert.equal(response.status, 200);
  const body = await response.json();
  assert.deepEqual(body, { profile: OFFICIAL_ACCOUNTS_PROFILE, ...answer });
  assert.equal(OfficialAccountsSchema.safeParse(body).success, true);
  assert.deepEqual(f.calls.at(-1), { name: 'official_accounts', args: { p_owner: owner.principal } });
  assert.deepEqual(f.names(), ['introspect', 'matrix_resolve_principal', 'official_accounts']);
  assert.equal(response.headers.get('cache-control'), 'no-store');
  assert.equal(response.headers.get('x-content-type-options'), 'nosniff');
  assert.equal(response.headers.get('referrer-policy'), 'no-referrer');
  assert.equal(JSON.stringify(body).includes(owner.principal), false);
});

test('a genuine empty list is an answer, not a failure', async () => {
  const response = await fixture({ result: { founder: null, accounts: [] } }).handle(get(), 'official-accounts');
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { profile: OFFICIAL_ACCOUNTS_PROFILE, founder: null, accounts: [] });
});

test('refuses a missing or inactive token before anything is read', async () => {
  const missing = fixture();
  assert.equal((await missing.handle(get({}), 'official-accounts')).status, 401);
  assert.deepEqual(missing.calls, []);
  const inactive = fixture({ active: false });
  assert.equal((await inactive.handle(get(), 'official-accounts')).status, 401);
  assert.deepEqual(inactive.names(), ['introspect']);
});

test('refuses a browser, a cookie or a caller-named principal before introspection', async () => {
  for (const headers of [{ origin: 'https://app.example' }, { cookie: 'session=private' }, { 'x-atum-principal': owner.principal }]) {
    const f = fixture();
    const response = await f.handle(get({ authorization: 'Bearer test-only', ...headers }), 'official-accounts');
    assert.equal(response.status, 403);
    assert.deepEqual(await response.json(), { error: 'matrix_403' });
    assert.deepEqual(f.calls, []);
  }
});

test('refuses a query, a body or another method after authenticating and before the read', async () => {
  const query = fixture();
  assert.equal((await query.handle(get(undefined, '?owner=someone-else'), 'official-accounts')).status, 400);
  assert.deepEqual(query.names(), ['introspect', 'matrix_resolve_principal']);
  // Node's web Request forbids GET bodies; a Next transport can still supply a stream.
  const body = fixture();
  const withBody = new Request('https://api.example/api/matrix/v1/official-accounts', {
    method: 'POST', headers: { authorization: 'Bearer test-only' }, body: '{}' });
  Object.defineProperty(withBody, 'method', { value: 'GET' });
  assert.equal((await body.handle(withBody, 'official-accounts')).status, 400);
  assert.deepEqual(body.names(), ['introspect', 'matrix_resolve_principal']);
  const post = fixture();
  assert.equal((await post.handle(new Request('https://api.example/api/matrix/v1/official-accounts', {
    method: 'POST', headers: { authorization: 'Bearer test-only' } }), 'official-accounts')).status, 400);
  assert.deepEqual(post.names(), ['introspect', 'matrix_resolve_principal']);
});

test('the gate keeps it dark: 503 after authentication, with nothing read', async () => {
  const f = fixture({ enabled: false });
  const response = await f.handle(get(), 'official-accounts');
  assert.equal(response.status, 503);
  assert.deepEqual(await response.json(), { error: 'matrix_503' });
  assert.deepEqual(f.names(), ['introspect', 'matrix_resolve_principal']);
  // Without the domain module wired at all, the same.
  const bare = matrixDomainHandler({ issuer: owner.issuer, nativeClientId: 'native' }, { async introspect() {
    return { active: true, sub: owner.subject, client_id: 'native', token_type: 'access_token', scope: 'openid',
      nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 3600 };
  } } as never, async () => owner);
  assert.equal((await bare(get(), 'official-accounts')).status, 503);
});

test('a documented future optional field is stripped, not a 503 (contract rule 2)', async () => {
  // The next revision adds founder.updates_room_id; SQL may ship it before the shell knows it.
  const response = await fixture({ result: { ...answer, founder: { user_id: FOUNDER, updates_room_id: '!updates:atumplatform.com' } } })
    .handle(get(), 'official-accounts');
  assert.equal(response.status, 200);
  const body = await response.json();
  assert.deepEqual(body, { profile: OFFICIAL_ACCOUNTS_PROFILE, ...answer }, 'this profile answers without it');
  // Known fields stay exact beside it: a missing one is still unavailable.
  const missing = await fixture({ result: { ...answer, founder: { updates_room_id: '!updates:atumplatform.com' } } })
    .handle(get(), 'official-accounts');
  assert.equal(missing.status, 503);
});

test('carries the additive founder roster presentation beside the unchanged identity answer', async () => {
  const roster = { roster_default: true, roster_order: 0, roster_state: 'available' };
  const response = await fixture({ result: { ...answer, accounts: [{ ...answer.accounts[0], ...roster }, answer.accounts[1]] } })
    .handle(get(), 'official-accounts');
  assert.equal(response.status, 200);
  const body = await response.json();
  assert.deepEqual(body.accounts[0], { ...answer.accounts[0], ...roster });
  assert.deepEqual(body.founder, { user_id: FOUNDER }, 'the wrapper stays exactly its one user ID');
  assert.equal(OfficialAccountsSchema.safeParse(body).success, true);
  // Presentation is never an identity/contact channel.
  assert.doesNotMatch(JSON.stringify(body), /principal|email|gmail|mas_user|issuer/u);
});

test('a malformed database answer is unavailable, never a partial list', async () => {
  const row = answer.accounts[1]!;
  const malformed: Array<[string, unknown]> = [
    ['null', null], ['an array', [answer]], ['a missing founder', { accounts: answer.accounts }],
    ['an extra top-level field', { ...answer, profile: OFFICIAL_ACCOUNTS_PROFILE }],
    ['an extra founder field', { ...answer, founder: { user_id: FOUNDER, principal: owner.principal } }],
    ['an undocumented field beside a documented one', { ...answer, founder: { user_id: FOUNDER, updates_room_id: '!u:atumplatform.com', email: 'a@example.com' } }],
    ['a documented founder field on an account row', { ...answer, accounts: [answer.accounts[0], { ...row, updates_room_id: '!u:atumplatform.com' }] }],
    ['an extra account field', { ...answer, accounts: [answer.accounts[0], { ...row, principal: owner.principal }] }],
    ['an unknown roster state', { ...answer, accounts: [{ ...answer.accounts[0], roster_state: 'hidden' }, row] }],
    ['a negative roster order', { ...answer, accounts: [{ ...answer.accounts[0], roster_order: -1 }, row] }],
    ['a non-boolean roster default', { ...answer, accounts: [{ ...answer.accounts[0], roster_default: 'true' }, row] }],
    ['roster presentation on the founder wrapper', { ...answer, founder: { user_id: FOUNDER, roster_default: true } }],
    ['a missing account field', { ...answer, accounts: [answer.accounts[0], { user_id: PARTNER, tier: 'verified', role: null }] }],
    ['an unknown tier', { ...answer, accounts: [answer.accounts[0], { ...row, tier: 'unverified' }] }],
    ['a founder not listed', { ...answer, accounts: [row] }],
    ['a founder listed as verified', { ...answer, accounts: [{ ...answer.accounts[0], tier: 'verified' }, row] }],
    ['a role without a founder', { founder: null, accounts: answer.accounts }],
    ['a repeated account', { ...answer, accounts: [...answer.accounts, row] }],
    ['a malformed Matrix ID', { ...answer, accounts: [answer.accounts[0], { ...row, user_id: 'partner' }] }],
    ['too many accounts', { founder: null, accounts: Array.from({ length: 65 }, (_, index) =>
      ({ ...row, user_id: `@user-${index.toString(16).padStart(32, '0')}:atumplatform.com` })) }],
  ];
  for (const [why, result] of malformed) {
    const response = await fixture({ result }).handle(get(), 'official-accounts');
    assert.equal(response.status, 503, why);
    assert.deepEqual(await response.json(), { error: 'matrix_503' }, why);
  }
});

test('a spent budget answers 429 with Retry-After; other refusals keep their redacted status', async () => {
  const limited = fixture({ failure: matrixRpcError({ code: 'PT429', message: 'official_accounts_rate_limited', details: '1800' }) });
  const response = await limited.handle(get(), 'official-accounts');
  assert.equal(response.status, 429);
  assert.equal(response.headers.get('retry-after'), '1800');
  assert.deepEqual(await response.json(), { error: 'matrix_429' });
  const denied = fixture({ failure: matrixRpcError({ code: '42501', message: 'account_verification_denied' }) });
  assert.equal((await denied.handle(get(), 'official-accounts')).status, 403);
  for (const failure of [new Error('connection string with a password'), new MatrixAuthorityError(503)]) {
    const unavailable = await fixture({ failure }).handle(get(), 'official-accounts');
    assert.equal(unavailable.status, 503);
    assert.deepEqual(await unavailable.json(), { error: 'matrix_503' });
  }
});
