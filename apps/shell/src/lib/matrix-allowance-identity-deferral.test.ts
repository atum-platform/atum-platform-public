import assert from 'node:assert/strict';
import { afterEach, beforeEach, test } from 'node:test';
import { masAuthority, matrixDomainHandler, MatrixAuthorityError, type MatrixAuthorityConfig, type Rpc } from './matrix-authority.ts';
import { masFailureOf } from './mas-transport.ts';
import type { MatrixCompanyWorkspace } from './matrix-company-workspace.ts';

// The production chain behind CO-OPUS R3: the chat host's tunnel admits only listed MAS admin
// paths (deploy/chat/cloudflared.yaml) and answers every other path with its catch-all 404.
const config: MatrixAuthorityConfig = { issuer: 'https://mas.example/', nativeClientId: 'native',
  introspectionClientId: 'reader', introspectionClientSecret: 'test-reader', operatorClientId: 'operator',
  operatorClientSecret: 'test-operator', adminBaseUrl: 'https://admin.example/' };
const masUser = '01J00000000000000000000001';
const owner = { issuer: config.issuer, subject: masUser, principal: '39000000-0000-4000-8000-0000000000a1' };
const googleProvider = '01J000000000000000000000G1';
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } });
const page = (type: string, attributes: Array<Record<string, unknown>>) => ({ meta: {},
  data: attributes.map((a, i) => ({ type, id: `${type}-${i}`, attributes: a, links: { self: '/x' } })),
  links: { self: '/x', first: '/x', last: '/x' } });

const originalFetch = globalThis.fetch;
let adminPaths: string[] = [];
function mas({ tunnelAdmitsUpstreamOauth }: { tunnelAdmitsUpstreamOauth: boolean }) {
  adminPaths = [];
  globalThis.fetch = (async (input: string | URL) => {
    const url = new URL(String(input));
    if (url.pathname.endsWith('/.well-known/openid-configuration')) return json({ issuer: config.issuer,
      token_endpoint: `${config.issuer}oauth2/token`, introspection_endpoint: `${config.issuer}oauth2/introspect` });
    if (url.pathname.endsWith('/oauth2/token')) return json({ access_token: 'test-admin-token', token_type: 'Bearer', expires_in: 60 });
    if (url.pathname.endsWith('/oauth2/introspect')) return json({ active: true, sub: masUser, client_id: 'native',
      token_type: 'access_token', scope: 'openid', nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 3600 });
    adminPaths.push(url.pathname);
    if (url.pathname.startsWith('/api/admin/v1/upstream-oauth') && !tunnelAdmitsUpstreamOauth)
      return new Response('', { status: 404 });
    if (url.pathname === '/api/admin/v1/upstream-oauth-links')
      return json(page('upstream-oauth-link', [{ user_id: masUser, provider_id: googleProvider, subject: '1234567890' }]));
    if (url.pathname === '/api/admin/v1/upstream-oauth-providers') return json({ ...page('upstream-oauth-provider', []),
      data: [{ type: 'upstream-oauth-provider', id: googleProvider, attributes: { issuer: 'https://accounts.google.com' } }] });
    if (url.pathname === '/api/admin/v1/user-emails')
      return json(page('user-email', [{ user_id: masUser, email: 'person@example.com' }]));
    return new Response('', { status: 404 });
  }) as typeof fetch;
  return masAuthority(config);
}
beforeEach(() => { process.env.ATUM_IDENTIFIER_FINGERPRINT_KEY = Buffer.alloc(32, 7).toString('base64url'); });
afterEach(() => { globalThis.fetch = originalFetch; delete process.env.ATUM_IDENTIFIER_FINGERPRINT_KEY; });

function domain(authority: ReturnType<typeof masAuthority>) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const notes: Array<{ event: string; fields: Readonly<Record<string, unknown>> }> = [];
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    // This fixture is an existing usable identity; only allowance enrichment is deferred.
    if (name === 'matrix_identity_handle') return {...owner,handle:{handle:'allowance_person',generation:1}};
    if (name === 'matrix_resolve_principal') return owner;
    if (name === 'matrix_allowance_identity_status') return false;
    if (name === 'matrix_allowance_identity_bind') return { state: 'bound', kind: args.p_identity_kind };
    if (name === 'matrix_allowance_identity_deferred') return true;
    throw new Error('unexpected rpc');
  };
  const company: MatrixCompanyWorkspace = async () => Response.json({ schemaVersion: 1, companies: [] });
  const handle = matrixDomainHandler({ issuer: owner.issuer, nativeClientId: 'native' }, authority, rpc,
    undefined, undefined, undefined, undefined, (event, fields) => void notes.push({ event, fields }),
    undefined, undefined, undefined, undefined, undefined, company);
  const list = () => handle(new Request('https://api.example/api/matrix/v1/companies',
    { headers: { authorization: 'Bearer test-only' } }), { kind: 'company', action: 'list' });
  return { calls, notes, list };
}

test('a tunnel 404 on the upstream-oauth routes is a mas_unavailable carrying admin:http_404', async () => {
  const authority = mas({ tunnelAdmitsUpstreamOauth: false });
  const error = await authority.allowanceIdentity!({ issuer: config.issuer, masUser }).then(() => null, e => e);
  assert.ok(error instanceof MatrixAuthorityError);
  assert.equal(error.reason, 'mas_unavailable');
  assert.deepEqual({ phase: masFailureOf(error)?.phase, kind: masFailureOf(error)?.kind }, { phase: 'admin', kind: 'http_404' });
});

test('the company list still answers, and the deferral is logged and recorded with closed codes only', async () => {
  const f = domain(mas({ tunnelAdmitsUpstreamOauth: false }));
  const response = await f.list();
  assert.equal(response.status, 200);
  assert.deepEqual(f.notes.filter(n => n.event === 'atum_matrix_allowance_identity_deferred').map(n => n.fields),
    [{ reason: 'mas_unavailable', detail: 'admin:http_404' }]);
  assert.deepEqual(f.calls.find(c => c.name === 'matrix_allowance_identity_deferred')?.args,
    { p_owner: owner.principal, p_reason: 'mas_unavailable', p_detail: 'admin:http_404' });
  assert.equal(f.calls.some(c => c.name === 'matrix_allowance_identity_bind'), false);
  assert.equal(JSON.stringify(f.calls).includes('person@example.com'), false);
});

test('once the tunnel admits the routes, the Google identity binds and nothing is deferred', async () => {
  const f = domain(mas({ tunnelAdmitsUpstreamOauth: true }));
  assert.equal((await f.list()).status, 200);
  const bind = f.calls.find(c => c.name === 'matrix_allowance_identity_bind');
  assert.equal(bind?.args.p_identity_kind, 'google');
  assert.match(String(bind?.args.p_identity_key), /^\\x[0-9a-f]{64}$/);
  assert.equal(f.calls.some(c => c.name === 'matrix_allowance_identity_deferred'), false);
  assert.equal(f.notes.some(n => n.event === 'atum_matrix_allowance_identity_deferred'), false);
  assert.ok(adminPaths.includes('/api/admin/v1/upstream-oauth-links'));
});

test('a failing deferral record never changes the company answer', async () => {
  const names: string[] = [];
  const rpc: Rpc = async (name) => {
    names.push(name);
    // This fixture is an existing usable identity; only allowance enrichment is deferred.
    if (name === 'matrix_identity_handle') return {...owner,handle:{handle:'allowance_person',generation:1}};
    if (name === 'matrix_resolve_principal') return owner;
    if (name === 'matrix_allowance_identity_status') return false;
    throw new Error('store down');
  };
  const handle = matrixDomainHandler({ issuer: owner.issuer, nativeClientId: 'native' }, mas({ tunnelAdmitsUpstreamOauth: false }),
    rpc, undefined, undefined, undefined, undefined, () => {}, undefined, undefined, undefined, undefined, undefined,
    async () => Response.json({ schemaVersion: 1, companies: [] }));
  const response = await handle(new Request('https://api.example/api/matrix/v1/companies',
    { headers: { authorization: 'Bearer test-only' } }), { kind: 'company', action: 'list' });
  assert.equal(response.status, 200);
  assert.ok(names.includes('matrix_allowance_identity_deferred'));
});

test('a stalled deferral record delays the company answer by a bounded moment only', async () => {
  let recordStarted = false;
  let signal: AbortSignal | undefined;
  const rpc: Rpc = async (name, _args, options) => {
    // This fixture is an existing usable identity; only allowance enrichment is deferred.
    if (name === 'matrix_identity_handle') return {...owner,handle:{handle:'allowance_person',generation:1}};
    if (name === 'matrix_resolve_principal') return owner;
    if (name === 'matrix_allowance_identity_status') return false;
    if (name === 'matrix_allowance_identity_deferred') {
      recordStarted = true; signal = options?.signal;
      return new Promise(() => {});
    }
    throw new Error('unexpected rpc');
  };
  let companyCalled = false;
  const handle = matrixDomainHandler({ issuer: owner.issuer, nativeClientId: 'native' }, mas({ tunnelAdmitsUpstreamOauth: false }),
    rpc, undefined, undefined, undefined, undefined, () => {}, undefined, undefined, undefined, undefined, undefined,
    async () => { companyCalled = true; return Response.json({ schemaVersion: 1, companies: [] }); });
  const started = Date.now();
  const response = await handle(new Request('https://api.example/api/matrix/v1/companies',
    { headers: { authorization: 'Bearer test-only' } }), { kind: 'company', action: 'list' });
  const waited = Date.now() - started;
  assert.equal(response.status, 200);
  assert.equal(recordStarted, true);
  assert.equal(companyCalled, true);
  // The record's own wait is capped at 250 ms; the bound below leaves room for a loaded runner.
  assert.ok(waited < 2000, `company list waited ${waited} ms on a stalled diagnostic`);
  // The abandoned record is cancelled, not left running: its request signal is aborted.
  assert.ok(signal instanceof AbortSignal);
  assert.equal(signal.aborted, true);
});
