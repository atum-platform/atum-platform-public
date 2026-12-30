import assert from 'node:assert/strict';
import { test } from 'node:test';
import { matrixDomainHandler, MatrixAuthorityError, type Rpc } from './matrix-authority.ts';
import { matrixAliasDirectory } from './matrix-alias-directory.ts';
import type { MatrixCompanyWorkspace } from './matrix-company-workspace.ts';

const owner = { issuer: 'https://mas.example/', subject: 'verified-subject', principal: '13200000-0000-4000-8000-000000000001' };
const requestId = '13200000-0000-4000-8000-000000000002';
function fixture(active = true, rpcError?: MatrixAuthorityError, company?: MatrixCompanyWorkspace, projection: unknown = []) {
  const calls: Array<{ name: string; args: unknown }> = [];
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === 'matrix_resolve_principal') return owner;
    if (rpcError) throw rpcError;
    if (name === 'matrix_agents_projection') return projection;
    if (name === 'alias_directory_check') return { handle: 'alice', available: true, code: null };
    if (name === 'alias_of') return { handle: 'alice', generation: 1 };
    return { handle: 'alice', state: 'assigned', principal: owner.principal, generation: 1 };
  };
  const mas = { async introspect() { calls.push({ name: 'introspect', args: null }); return { active,
    sub: owner.subject, client_id: 'native', token_type: 'access_token', scope: 'openid',
    nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 3600 }; } };
  const handle = matrixDomainHandler({ issuer: owner.issuer, nativeClientId: 'native' }, mas as never, rpc,
    undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, company,
    matrixAliasDirectory(rpc));
  return { handle, calls };
}
const post = (body: string, activeHeaders = true) => new Request('https://api.example/api/matrix/v1/aliases/claim', {
  method: 'POST', headers: { 'content-type': 'application/json', ...(activeHeaders ? { authorization: 'Bearer test-only' } : {}) }, body,
});

test('company and alias consumers retain their independent handler positions', async () => {
  let observed: unknown;
  const f = fixture(true, undefined, async (actor, _request, resource) => {
    observed = { actor, resource };
    return Response.json({ companies: [] });
  });
  const request = new Request('https://api.example/api/matrix/v1/companies', { headers: { authorization: 'Bearer test-only' } });
  const resource = { kind: 'company', action: 'list' } as const;
  const response = await f.handle(request, resource);
  assert.equal(response.status, 200);
  assert.deepEqual(observed, { actor: owner, resource });
  // Company list also checks the starter-grant identity binding (best-effort, never blocking); this
  // fixture's status answer is not a boolean, so the bind defers and records why (0390).
  assert.deepEqual(f.calls.map(call => call.name), ['introspect', 'matrix_resolve_principal', 'matrix_allowance_identity_status',
    'matrix_allowance_identity_deferred']);
});

test('rejects browser, cookie and caller principal authority before introspection', async () => {
  for (const headers of [{ origin: 'https://app.example' }, { cookie: 'session=private' }, { 'x-atum-principal': owner.principal }]) {
    const f = fixture();
    const request = post(JSON.stringify({ handle: 'alice', requestId }));
    for (const [key, value] of Object.entries(headers)) request.headers.set(key, value);
    assert.equal((await f.handle(request, { kind: 'alias', action: 'claim' })).status, 403);
    assert.deepEqual(f.calls, []);
  }
});

test('rejects nonempty GET transport bodies after authenticating and before alias lookup', async () => {
  const f = fixture();
  // Node's web Request forbids GET bodies; a Next transport can still supply
  // a stream, so emulate that method at the handler boundary.
  const request = new Request('https://api.example/api/matrix/v1/aliases/check?handle=alice', {
    method: 'POST', headers: { authorization: 'Bearer test-only' }, body: 'unexpected',
  });
  Object.defineProperty(request, 'method', { value: 'GET' });
  assert.equal((await f.handle(request, { kind: 'alias', action: 'check' })).status, 400);
  assert.deepEqual(f.calls.map(call => call.name), ['introspect', 'matrix_resolve_principal']);
});

test('current resolves the MAS owner before accepting only its exact query grammar', async () => {
  const human = fixture();
  const response = await human.handle(new Request('https://api.example/api/matrix/v1/aliases/current', {
    headers: { authorization: 'Bearer test-only' },
  }), { kind: 'alias', action: 'current' });
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { handle: 'alice', generation: 1 });
  assert.deepEqual(human.calls, [
    { name: 'introspect', args: null },
    { name: 'matrix_resolve_principal', args: { p_issuer: owner.issuer, p_subject: owner.subject } },
    { name: 'alias_of', args: { p_principal: owner.principal } },
  ]);

  const malformed = fixture();
  const bad = await malformed.handle(new Request('https://api.example/api/matrix/v1/aliases/current?owner=foreign', {
    headers: { authorization: 'Bearer test-only' },
  }), { kind: 'alias', action: 'current' });
  assert.equal(bad.status, 400);
  assert.deepEqual(malformed.calls.map(call => call.name), ['introspect', 'matrix_resolve_principal']);
});

test('current refuses a foreign assistant selection without treating it as an absent alias', async () => {
  const f = fixture(true, undefined, undefined, [{
    id: '13200000-0000-4000-8000-000000000099',
    principal: '13200000-0000-4000-8000-000000000098', status: 'active',
  }]);
  const response = await f.handle(new Request(
    'https://api.example/api/matrix/v1/aliases/current?assistantId=13200000-0000-4000-8000-000000000003',
    { headers: { authorization: 'Bearer test-only' } },
  ), { kind: 'alias', action: 'current' });
  assert.equal(response.status, 404);
  assert.deepEqual(f.calls.map(call => call.name), ['introspect', 'matrix_resolve_principal', 'matrix_agents_projection']);
});

test('authenticates before reading a claim body and never calls registry for invalid tokens', async () => {
  const missing = fixture();
  const response = await missing.handle(post('malformed JSON', false), { kind: 'alias', action: 'claim' });
  assert.equal(response.status, 401);
  assert.deepEqual(missing.calls, []);
  const inactive = fixture(false);
  assert.equal((await inactive.handle(post('malformed JSON'), { kind: 'alias', action: 'claim' })).status, 401);
  assert.ok(!inactive.calls.some(call => call.name === 'alias_claim'));
});

test('passes only verified owner and unchanged replay UUID to the real consumer seam', async () => {
  const f = fixture();
  const response = await f.handle(post(JSON.stringify({ handle: 'alice', requestId })), { kind: 'alias', action: 'claim' });
  assert.equal(response.status, 200);
  assert.deepEqual(f.calls.at(-1), { name: 'alias_claim', args: { p_owner: owner.principal, p_target: owner.principal, p_handle: 'alice', p_request: requestId } });
  assert.equal(response.headers.get('cache-control'), 'no-store');
  assert.equal(response.headers.get('referrer-policy'), 'no-referrer');
  const foreign = fixture();
  assert.equal((await foreign.handle(post(JSON.stringify({ handle: 'alice', requestId, owner: 'foreign' })), { kind: 'alias', action: 'claim' })).status, 400);
  assert.ok(!foreign.calls.some(call => call.name === 'alias_claim'));
});

test('rejects duplicate query keys and wrong methods after auth; policy failures remain redacted', async () => {
  const f = fixture();
  const query = new Request('https://api.example/api/matrix/v1/aliases/check?handle=alice&handle=bob', { headers: { authorization: 'Bearer test-only' } });
  assert.equal((await f.handle(query, { kind: 'alias', action: 'check' })).status, 400);
  assert.ok(!f.calls.some(call => call.name === 'alias_directory_check'));
  assert.equal((await f.handle(post('{}'), { kind: 'alias', action: 'check' })).status, 400);
  const closed = fixture(true, new MatrixAuthorityError(403));
  const response = await closed.handle(post(JSON.stringify({ handle: 'alice', requestId })), { kind: 'alias', action: 'claim' });
  assert.equal(response.status, 403);
  assert.deepEqual(await response.json(), { error: 'matrix_403' });
});
