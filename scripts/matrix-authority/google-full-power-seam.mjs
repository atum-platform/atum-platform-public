#!/usr/bin/env node
// 0290 real-byte seam: the Shell's Google authority (apps/shell/src/lib/google-connection-authority.ts) against the real SQL.
// It carries the bytes the two languages must agree on: the ordered scope array the Shell stores (validated by
// atum_private.google_scopes_valid), the sealed refresh credential, the controller prepare response the Shell's parser accepts
// (latchedAt 0, no grant rewrite) and the confirm that releases the access token. Google itself is a local stand-in: the token
// endpoint answers with synthetic bytes. The caller supplies a disposable loopback database with 0241 and 0290 applied.
import assert from 'node:assert/strict';
import { createHash, randomBytes, randomInt, randomUUID } from 'node:crypto';
import pg from 'pg';
import { GOOGLE_CONNECTION_PROFILE, GOOGLE_SCOPES, googleConnectionAuthority }
  from '../../apps/shell/src/lib/google-connection-authority.ts';
import { domainRpcError } from '../../apps/shell/src/lib/domain-rpc-error.ts';

const url = process.env.ATUM_GOOGLE_FULL_POWER_PROOF_DATABASE_URL;
assert.ok(url, 'Explicitly disposable ATUM_GOOGLE_FULL_POWER_PROOF_DATABASE_URL required');
assert.ok(['localhost', '127.0.0.1', '[::1]'].includes(new URL(url).hostname), 'loopback proof only');

const client = new pg.Client({ connectionString: url, statement_timeout: 15_000 });
const one = async (sql, args = []) => (await client.query(sql, args)).rows[0]?.r;
const nonce = randomUUID().replaceAll('-', '');
const issuer = `https://google-full-power.invalid/${nonce}`;
const controller = randomUUID();
const controllerToken = randomBytes(32).toString('base64url');
const controllerDigest = createHash('sha256').update(controllerToken).digest('hex');

// The Shell's own adapter shape: named arguments, SQL errors mapped by the shared mapper.
const rpc = async (name, args) => {
  const keys = Object.keys(args);
  const call = `select atum.${name}(${keys.map((key, index) => `${key} => $${index + 1}`).join(', ')}) as r`;
  try { return await one(call, keys.map((key) => args[key])); }
  catch (error) { throw domainRpcError(name, { code: error.code, message: error.message, details: error.detail }); }
};

const sealingKey = randomBytes(32);
const env = {
  ATUM_MATRIX_GOOGLE_ENABLED: 'true',
  ATUM_GOOGLE_WEB_CLIENT_ID: 'seam.apps.googleusercontent.com',
  ATUM_GOOGLE_WEB_CLIENT_SECRET: 'seam-client-secret',
  ATUM_GOOGLE_REDIRECT_URI: 'https://api.seam.invalid/api/matrix/v1/google/callback',
  GOOGLE_GRANT_SEALING_KEY: sealingKey.toString('base64url'),
  ATUM_GOOGLE_GRANT_SEALING_KEY_VERSION: '1',
};
const accessToken = `ya29.seam-${randomBytes(18).toString('base64url')}`;
const refreshToken = `1//seam-${randomBytes(24).toString('base64url')}`;
let refreshPresented = null;
const google = async (target, init) => {
  const body = new URLSearchParams(String(init?.body));
  assert.equal(String(target), 'https://oauth2.googleapis.com/token');
  if (body.get('grant_type') === 'authorization_code') {
    assert.ok(body.get('code_verifier'), 'PKCE verifier reaches Google');
    return new Response(JSON.stringify({ access_token: accessToken, token_type: 'Bearer', expires_in: 3599,
      refresh_token: refreshToken, scope: GOOGLE_SCOPES.join(' ') }), { status: 200 });
  }
  assert.equal(body.get('grant_type'), 'refresh_token');
  refreshPresented = body.get('refresh_token');
  return new Response(JSON.stringify({ access_token: accessToken, token_type: 'Bearer', expires_in: 3599,
    scope: GOOGLE_SCOPES.join(' ') }), { status: 200 });
};
const authority = googleConnectionAuthority(rpc, { env: () => env, fetchImpl: google });

await client.connect();
try {
  // A funded, trusted cloud executor holding a live term and one dispatched turn (the same shape as the pgTAP fixture).
  const offer = randomInt(1_000_000, 2_000_000_000);
  const runtimeRevision = randomBytes(5).toString('hex');
  await client.query(`insert into atum.cloud_trial_offers(version,disclosure_version,enabled,model_alias,
      model_micro_protons,compute_seconds,concurrent_tasks) values($1,1,true,'default',3000,120,1)`, [offer]);
  await client.query(`insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',1,true)`);
  await client.query(`insert into atum_private.cloud_controllers(id,active,capacity) values($1,true,2)`, [controller]);
  await client.query(`insert into atum_private.cloud_controller_credentials(controller,digest) values($1,$2)`, [controller, controllerDigest]);
  await client.query(`insert into atum_private.cloud_runtime_revisions(revision,capabilities,definition_revision,active)
    values($1,'["browser","files","models","shell"]',7,true)`, [runtimeRevision]);
  await client.query(`insert into atum_private.cloud_dispatch_policy(model_ceiling_micro_protons,compute_seconds,aliases)
    values(600,60,'["default"]')`);
  const owner = await one('select atum.matrix_resolve_principal($1,$2) r', [issuer, `OWNER${nonce}`]);
  const agent = await one('select atum.matrix_assign_agent($1,$2,$3,$4)::text r', [
    owner.principal, issuer, `AGENT${nonce}`, `@agent-${nonce}:google-full-power.invalid`]);
  await one(`select atum.cloud_trial_decide($1,$2,'accept',$3,1) r`, [owner.principal, randomUUID(), offer]);
  const enrollment = await one('select atum.cloud_enrollment_create($1,$2) r', [owner.principal, {
    requestId: randomUUID(), kind: 'cloud', agentPrincipal: agent, ownerDevice: 'GOOGLE-MAC', disclosureVersion: 1 }]);
  const executor = enrollment.enrollment.executorId;
  const session = await one(`select atum.cloud_controller_session_begin($1,$2,$3,'create') r`, [controller, executor, controllerDigest]);
  await one(`select atum.cloud_controller_session_finish($1,$2,$3,$4,$5,clock_timestamp()+interval '30 minutes') r`,
    [controller, executor, controllerDigest, session.operationId, `Google${nonce}`]);
  await one(`select atum.cloud_enrollment_handoff($1,$2,'GOOGLE-MAC') r`, [owner.principal, enrollment.enrollment.enrollmentId]);
  await one(`select atum.cloud_enrollment_trust($1,$2,'{"report":"trusted","crossSigned":true,"backupReadable":true}') r`, [controller, executor]);
  await one(`select atum.matrix_agent_set_answering_mode($1,$2,'cloud','local') r`, [owner.principal, agent]);
  const lease = await one('select atum.cloud_controller_lease($1,$2) r', [controller, {
    operation: 'acquire', executorId: executor, protocol: 3,
    readiness: { runtimeRevision, capabilities: ['browser', 'files', 'models', 'shell'], definitionRevision: 7 } }]);
  assert.equal(lease.held, true);

  // 1. Connect through the Shell's real owner route; the Shell seals PKCE, SQL stores it, Google's URL carries all thirteen scopes.
  const identity = { issuer, subject: `OWNER${nonce}`, principal: owner.principal };
  const connect = await authority.owner(identity, new Request('https://api.seam.invalid/api/matrix/v1/google/connect', {
    method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ profile: GOOGLE_CONNECTION_PROFILE, requestId: randomUUID(), returnTo: 'desktop' }) }), 'google-connect');
  assert.equal(connect.status, 200);
  const offered = await connect.json();
  const authorize = new URL(offered.authorizeUrl);
  assert.equal(authorize.searchParams.get('scope'), GOOGLE_SCOPES.join(' '));
  assert.equal(GOOGLE_SCOPES.length, 13);

  // 2. Google's redirect: the Shell exchanges the code, seals the refresh token and SQL accepts the Shell's scope array.
  const callback = await authority.callback(new Request(
    `https://api.seam.invalid/api/matrix/v1/google/callback?state=${authorize.searchParams.get('state')}&code=seam-code`));
  assert.deepEqual([callback.status, (await callback.json()).state], [200, 'connected']);
  const status = await authority.owner(identity, new Request('https://api.seam.invalid/api/matrix/v1/google/status'), 'google-status');
  const ready = await status.json();
  assert.equal(status.status, 200);
  assert.equal(ready.state, 'ready');
  assert.deepEqual(ready.scopes, [...GOOGLE_SCOPES]);
  assert.equal(await one('select atum_private.google_scopes_valid(scopes) r from atum_private.google_connections where owner=$1',
    [owner.principal]), true);
  assert.equal(await one('select refresh_ciphertext !~ $2 r from atum_private.google_connections where owner=$1',
    [owner.principal, refreshToken.slice(0, 12)]), true, 'the database holds no clear refresh token');

  // 3. A turn of an agent of the account (here its default assistant) under the live term; its grant before the mint.
  const body = { operation: 'claim', executorId: executor, roomId: '!google-seam:test', eventId: '$google', requestHash: 'a'.repeat(64),
    senderDevice: 'PHONE', protocol: 3, admission: 'automatic', leaseToken: lease.leaseToken };
  const claim = await one('select atum.cloud_controller_invocation($1,$2) r', [controller, body]);
  const dispatched = await one('select atum.cloud_controller_invocation($1,$2) r', [controller,
    { ...body, operation: 'dispatch', invocationId: claim.invocationId }]);
  assert.equal(dispatched.grants.model.alias, 'default');
  assert.equal(dispatched.grants.model.googlePolicy, undefined, 'a ready account does not project the protected grant');

  // 4. The controller mint through the Shell's real code: SQL prepare, Google refresh, SQL confirm.
  const minted = await authority.controllerToken(controller, controllerDigest, {
    profile: GOOGLE_CONNECTION_PROFILE, operation: 'mint', requestId: randomUUID(), executorId: executor,
    leaseToken: lease.leaseToken, invocationId: claim.invocationId });
  assert.equal(minted.accessToken, accessToken);
  assert.equal(refreshPresented, refreshToken, 'the Shell opened the sealed refresh token and presented it to Google');
  assert.deepEqual(minted.scopes, [...GOOGLE_SCOPES]);
  assert.doesNotMatch(JSON.stringify(minted), new RegExp(refreshToken.slice(0, 12)));

  // 5. Nothing was latched or rewritten, and the gateway still serves the turn on its model.
  assert.equal(await one('select count(*)::int r from atum_private.google_agent_latches where owner=$1', [owner.principal]), 0);
  const checked = await one('select atum.cloud_model_grant_check($1,$2,$3) r', [
    createHash('sha256').update(dispatched.grants.model.token).digest('hex'), controller, controllerDigest]);
  assert.deepEqual([checked.state, checked.alias], ['active', 'default']);
  console.log(`GOOGLE_FULL_POWER_SEAM_OK scopes=${GOOGLE_SCOPES.length} alias=${checked.alias} latches=0`);
} finally {
  await client.query('rollback').catch(() => {});
  await client.end().catch(() => {});
}
