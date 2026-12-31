// Run only on a disposable native database with 0684 installed. No network,
// real credentials or persistent rows. The OAuth stand-in is in process.
import assert from 'node:assert/strict';
import { randomBytes, randomUUID } from 'node:crypto';
import pg from 'pg';
import { googleConnectionAuthority, GOOGLE_SCOPES } from '../../apps/shell/src/lib/google-connection-authority.ts';
import { domainRpcError } from '../../apps/shell/src/lib/domain-rpc-error.ts';

const host = process.env.ATUM_GOOGLE_TEST_SOCKET;
assert.ok(host?.startsWith('/'), 'explicit disposable Postgres socket required');
const client = new pg.Client({ host, user: 'postgres', database: 'postgres', statement_timeout: 10000 });
const rpc = async (name, args) => {
  const params = Object.keys(args).map((key, i) => `${key} => $${i + 1}`).join(', ');
  await client.query('savepoint attempt');
  try {
    const result = await client.query(`select atum.${name}(${params}) as answer`, Object.values(args));
    return result.rows[0].answer;
  } catch (error) {
    await client.query('rollback to attempt');
    throw domainRpcError(name, { code: error.code, message: error.message, details: error.detail });
  }
};
const profile = 'atum.google-connection/3';
const env = {
  ATUM_MATRIX_GOOGLE_ENABLED: 'true', ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED: 'true',
  ATUM_GOOGLE_WEB_CLIENT_ID: 'client.invalid', ATUM_GOOGLE_WEB_CLIENT_SECRET: 'synthetic',
  ATUM_GOOGLE_REDIRECT_URI: 'https://api.invalid/api/matrix/v1/google/callback',
  GOOGLE_GRANT_SEALING_KEY: randomBytes(32).toString('base64url'),
};
const gmail = GOOGLE_SCOPES.slice(0, 3);
const drive = GOOGLE_SCOPES[6];
let scopes = gmail;
let sub = '1001';
let refreshCount = 0;
let revoked = false;
const authority = googleConnectionAuthority(rpc, { env: () => env, fetchImpl: async (url, init) => {
  if (url === 'https://oauth2.googleapis.com/revoke') {
    assert.equal(init.body.get('token'), 'synthetic-rotated-refresh');
    revoked = true;
    return new Response();
  }
  assert.equal(url, 'https://oauth2.googleapis.com/token');
  const exchange = init.body.get('grant_type') === 'authorization_code';
  if (!exchange) refreshCount++;
  const claims = { sub, email: 'owner@example.test', email_verified: true, exp: 4000000000,
    iss: 'https://accounts.google.com', aud: env.ATUM_GOOGLE_WEB_CLIENT_ID };
  return Response.json({ scope: scopes.join(' '), expires_in: 3600, token_type: 'Bearer',
    access_token: 'ya29.synthetic-access-token', refresh_token: exchange ? 'synthetic-refresh' : 'synthetic-rotated-refresh',
    id_token: 'header.' + Buffer.from(JSON.stringify(claims)).toString('base64url') + '.sig' });
} });
await client.connect();
try {
  await client.query('begin');
  await client.query('set local role service_role');
  const owner = await rpc('matrix_resolve_principal', { p_issuer: 'https://google.invalid', p_subject: 'OWNER' });
  const call = (kind, body, version = profile) => authority.owner(owner, new Request('https://api.invalid/google/' + kind,
    body ? { method: 'POST', headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ profile: version, requestId: randomUUID(), ...body }) }
      : { headers: { 'X-Atum-Google-Profile': version } }), 'google-' + kind);
  const status = async () => (await call('status')).json();
  const connect = async (expectedRevision, services) => {
    const response = await call('connect', { returnTo: 'desktop', expectedRevision, services });
    const offer = await response.json();
    assert.equal(response.status, 200, JSON.stringify(offer));
    const query = new URL(offer.authorizeUrl).searchParams;
    assert.equal(query.get('scope'), [...gmail, drive].join(' '));
    assert.equal(query.get('include_granted_scopes'), 'false');
    return (await authority.callback(new Request(env.ATUM_GOOGLE_REDIRECT_URI +
      '?state=' + query.get('state') + '&code=test&scope=untrusted'))).json();
  };
  assert.equal((await status()).revision, 0);
  assert.equal((await status()).readOnlyConnectEnabled, true);
  const callback = await connect(0, ['drive', 'gmail']);
  assert.equal(callback.state, 'connected');
  assert.equal(callback.profile, profile);
  assert.equal('readOnlyConnectEnabled' in callback, false);
  assert.deepEqual((await status()).scopes, gmail);
  assert.equal((await call('status', null, 'atum.google-connection/1')).status, 403);
  assert.equal((await call('connect', { returnTo: 'desktop' }, 'atum.google-connection/1')).status, 409);
  const mint = action => authority.mcpOwnerToken(owner.principal, action);
  for (const action of ['search_drive', 'agenda', 'send_email', 'mailbox', undefined]) await assert.rejects(mint(action));
  assert.equal(refreshCount, 0);
  const tokens = await Promise.all([mint('waiting'), mint('read_thread')]);
  assert.deepEqual(tokens[0].scopes, gmail);
  assert.equal(refreshCount, 1);
  sub = '1002';
  assert.equal((await connect(1, ['gmail', 'drive'])).reason, 'google_account_mismatch');
  assert.equal((await status()).revision, 1);
  sub = '1001';
  scopes = [...gmail.slice(0, 2), drive];
  assert.equal((await connect(1, ['drive', 'gmail'])).state, 'connected');
  await assert.rejects(mint('waiting'));
  assert.deepEqual((await mint('search_drive')).scopes, scopes);
  assert.equal(refreshCount, 2);
  env.ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED = 'false';
  const limited = await status();
  assert.equal(limited.readOnlyConnectEnabled, false);
  assert.deepEqual(limited.scopes, scopes);
  assert.equal((await call('connect', { expectedRevision: 2, services: ['gmail'], returnTo: 'desktop' })).status, 403);
  const disconnect = await call('disconnect', { expectedRevision: 2 });
  assert.equal(disconnect.status, 200);
  assert.ok(revoked);
  assert.equal((await status()).state, 'disconnected');
  await assert.rejects(mint('search_drive'));
  // An existing full /1 account keeps the same wire, even when a newer
  // client inspects it. A personal offer cannot silently replace it.
  const legacy = 'atum.google-connection/1';
  scopes = GOOGLE_SCOPES;
  const full = await (await call('connect', { returnTo: 'desktop' }, legacy)).json();
  const query = new URL(full.authorizeUrl).searchParams;
  assert.equal(query.get('scope'), GOOGLE_SCOPES.join(' '));
  const result = await authority.callback(new Request(env.ATUM_GOOGLE_REDIRECT_URI +
    '?state=' + query.get('state') + '&code=legacy'));
  assert.equal((await result.json()).state, 'connected');
  const old = await (await call('status', null, legacy)).json();
  assert.equal(old.profile, legacy);
  assert.deepEqual(old.scopes, GOOGLE_SCOPES);
  assert.equal('readOnlyConnectEnabled' in old, false);
  assert.deepEqual(await status(), { ...old, profile, readOnlyConnectEnabled: false });
  env.ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED = 'true';
  assert.deepEqual(await status(), { ...old, profile, readOnlyConnectEnabled: true });
  assert.equal((await call('connect', { expectedRevision: old.revision, services: ['gmail'], returnTo: 'desktop' })).status, 409);
  assert.deepEqual((await mint('send_email')).scopes, GOOGLE_SCOPES);
  env.ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED = 'false';
  revoked = false;
  assert.equal((await call('disconnect', { expectedRevision: old.revision })).status, 200);
  assert.ok(revoked);
  assert.equal((await status()).state, 'disconnected');
  console.log('GOOGLE_PERSONAL_SEAM_OK');
} finally {
  await client.query('rollback');
  await client.end();
}
