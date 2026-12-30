import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { deletionQueue } from './database.mjs';
import { computeDriveErasureDigest, computeDriveWritePurgeDigest, driveEffect } from './drive.mjs';
import { checkpoint, runRequest } from './operator.mjs';
import { storageEffect } from './storage.mjs';
import { assertFixture, connectFixture, digest, fixtureOperator, seedRequest,
  verifyFixturePredecessors, verifyFixtureStep } from './proof-fixture.mjs';

const databaseUrl = process.env.ATUM_DELETION_FIXTURE_DATABASE_URL;
const sql = connectFixture(databaseUrl);
const runner = connectFixture(databaseUrl, { role: 'account_deletion_runner' });
const directory = mkdtempSync(join(tmpdir(), 'atum-deletion-proof-'));
const subject = '01J0000000000000000000000A';
const issuer = 'https://deletion-proof.test/';
try {
  await assertFixture(sql);
  const [{ principal }] = await sql`select atum.matrix_resolve_principal(${issuer},${subject})->>'principal' as principal`;
  const userId = 'deletion-fixture';
  const space = 'deletion-fixture-home';
  const spaceId = `deletion-fixture-storage$${space}`;
  const rootItemId = `${spaceId}!${space}`;
  const rootPermissions = `/graph/v1beta1/drives/${encodeURIComponent(spaceId)}/items/${encodeURIComponent(rootItemId)}/permissions`;
  await sql`insert into atum_private.drive_mappings(principal,issuer,subject,state,opencloud_user_id,personal_space_id)
    values(${principal},${issuer},${subject},'active',${userId},${spaceId})`;
  // Exercise the real queue, JSON transport and SQL digest over a nonempty
  // scope, including replay after the provider has already erased the bytes.
  await sql`insert into atum_private.drive_write_operations
    (principal,operation_key,fingerprint,kind,space_id,parent_id,on_conflict,declared_length,
     checksum,phase,state,provider_session_id)
    select ${principal},gen_random_uuid(),extensions.digest(s,'sha256'),'upload',${spaceId},
      ${rootItemId},'keep_both',1,'sha1 '||repeat('a',40),'failed','failed',s
    from unnest(array['sess-z','sess-A']) s`;
  const { requestId, token } = await seedRequest(sql, { principal, subject });
  const [manifest] = await sql`select request,principal,requested_at::text,completes_by::text,receipt_hash,identity_digests::text
    from atum_private.account_deletion_restore_manifest() where request=${requestId}`;
  const restore = async () => (await sql`select atum_private.account_deletion_restore_replay(
    ${manifest.request},${manifest.principal},${manifest.requested_at}::text::timestamptz,
    ${manifest.completes_by}::text::timestamptz,${manifest.receipt_hash},
    ${manifest.identity_digests}::text::bytea[],${issuer},${fixtureOperator}) as state`)[0].state;
  await verifyFixturePredecessors(sql, requestId, principal);
  await verifyFixtureStep(sql, requestId, 'commerce', 'commerce_empty_verified');
  await sql`insert into atum_private.account_deletion_apple_revocation(request,outcome) values(${requestId},'apple_not_linked')`;
  await verifyFixtureStep(sql, requestId, 'apple_and_google', 'apple_not_linked');
  await sql`insert into atum_private.account_deletion_external_inventory values
    (${requestId},'knowledge','{"binding":"never_bound","writesFenced":true}'),
    (${requestId},'matrix','{"userId":"@fixture:deletion-proof.test"}'),
    (${requestId},'telemetry','{"ingressFenced":true,"inventoryComplete":true,"retentionPolicy":"account_deletion_2026_11","posthog":[],"sentry":[]}')`;

  let exists = true;
  const missing = { status: 404, data: { error: { code: 'itemNotFound' } } };
  const graph = async (path, { method } = {}) => {
    if (method === 'DELETE') {
      assert.equal(path, `/graph/v1.0/users/${userId}`);
      exists = false;
      return { status: 204 };
    }
    if (!exists) return missing;
    if (path.endsWith('/drive')) {
      return { data: { id: spaceId, driveType: 'personal', root: { id: spaceId }, owner: { user: { id: userId } } } };
    }
    assert.equal(path, `/graph/v1.0/users/${userId}`);
    return { status: 200, data: { id: userId, onPremisesSamAccountName: subject, accountEnabled: true } };
  };
  const drive = driveEffect({ graph, ownerClient: async owner => {
    assert.equal(owner, userId);
    return async path => {
      assert.ok([rootPermissions, '/graph/v1beta1/me/drive/sharedByMe'].includes(path));
      return { data: { value: [] } };
    };
  },
    purgeUploads: async target => ({ schemaVersion: 1, purgedCount: target.sessionIds.length,
      remainingForScope: 0, remainingForSpace: 0, scopeDigest: computeDriveWritePurgeDigest(target) }),
    // SQL-only proof: no OpenCloud volume exists. CI D3 reads the real one.
    verifyErasure: async target => ({ schemaVersion: 1, homeAbsent: true, peerHomes: 1,
      scopeDigest: computeDriveErasureDigest(target) }),
    anonymous: async () => assert.fail('no links in fixture'), ingress: async () => assert.fail('no links in fixture') });
  const pet = `p/${principal}/synthetic.json`;
  const files = new Set([pet]);
  let storageReads = 0;
  const storage = storageEffect(async (path, { method, body }) => {
    if (method === 'POST') {
      storageReads++;
      return { data: { folders: [], hasNext: false, objects: [...files]
        .filter(name => path.endsWith('/account-pets') && name.startsWith(body.prefix)).map(name => ({ name })) } };
    }
    assert.ok(path.endsWith('/account-pets'));
    for (const name of body.prefixes) assert.ok(files.delete(name));
    return { data: [] };
  });
  const effects = { drive, storage, knowledge: async ({ scope }) => scope.binding === 'never_bound',
    matrix: async ({ scope }) => scope.accounts[0].subject === subject,
    telemetry: async ({ scope }) => scope.inventoryComplete === true && scope.posthog.length === 0 };
  const queue = deletionQueue(runner, fixtureOperator);
  assert.ok((await queue.metrics()).some(row => row.details.length === 10));
  await queue.exclusive(requestId, async () => {
    assert.equal(await queue.appleOutcome(requestId), 'apple_not_linked');
  });
  const run = system => runRequest({ queue, requestId, system, effects, openJournal: () => checkpoint(directory, requestId) });
  const external = ['drive', 'knowledge', 'storage', 'matrix', 'telemetry'];
  for (const system of external) assert.equal(await run(system), 'done');
  const [purged] = await sql`select count(*)::int n from atum_private.drive_write_operations
    where principal=${principal} and staging_purged_request=${requestId} and staging_purged_at is not null`;
  assert.equal(purged.n, 2);
  assert.equal(exists, false);
  assert.equal(files.size, 0);
  const readsBeforeRestore = storageReads;

  // SQL still has a live request and done steps, providers are newer and
  // already erased. Reissuing the manifest must still re-read all stores.
  assert.equal(await restore(), 'in_progress');
  for (const system of external) assert.equal(await run(system), 'done');
  assert.ok(storageReads > readsBeforeRestore);
  assert.equal(await run('principal'), 'completed');
  const readReceipt = async () => (await sql`select atum.account_deletion_progress(${requestId}) as result`)[0].result;
  const completed = await readReceipt();
  assert.equal(completed.state, 'completed');
  assert.equal(completed.tokenHash, digest(token));
  assert.equal(completed.steps.length, 10);

  // The complete SQL snapshot is newer than the restored Storage store.
  // Reverify the old external bytes while preserving the same completion receipt.
  files.add(pet);
  assert.equal(await restore(), 'external_replay_required');
  await assert.rejects(run('principal'), /predecessor_pending/u);
  for (const system of external) assert.equal(await run(system), 'done');
  assert.equal(files.size, 0);
  assert.equal(await run('principal'), 'completed');
  const receipt = await readReceipt();
  assert.equal(receipt.tokenHash, completed.tokenHash);
  assert.equal(receipt.state, 'completed');
  const [mapping] = await sql`select state,opencloud_user_id,personal_space_id from atum_private.drive_mappings where principal=${principal}`;
  assert.deepEqual(mapping, { state: 'deleted', opencloud_user_id: userId, personal_space_id: spaceId });
  console.log('ACCOUNT_DELETION_SQL_PROOF_OK steps=10 drive_tombstone=true restore_directions=2');
} finally {
  await Promise.all([sql.end({ timeout: 2 }), runner.end({ timeout: 2 })]);
  rmSync(directory, { recursive: true });
}
