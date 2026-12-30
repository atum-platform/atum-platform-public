// Used only by disposable account-erasure proofs.
import assert from 'node:assert/strict';
import { createHash, randomBytes, randomUUID } from 'node:crypto';
import { createRequire } from 'node:module';

export const fixtureOperator = 'deletion-proof';
export const digest = token => createHash('sha256').update(token).digest('hex');

export function connectFixture(url, { role, loadPostgres = createRequire(
  new URL('../../packages/drive-brain/package.json', import.meta.url),
) } = {}) {
  assert.ok(['127.0.0.1', 'localhost', 'authority-db'].includes(new URL(url).hostname), 'disposable fixture host required');
  return loadPostgres('postgres')(url, { max: 1, onnotice: () => {}, connection: { role } });
}

export async function assertFixture(sql) {
  const [row] = await sql`select current_setting('atum.cloud_native_test',true) as fixture`;
  assert.equal(row.fixture, 'true', 'database must be bootstrapped as a disposable fixture');
}

export async function seedRequest(sql, { principal, subject, requestId = randomUUID() }) {
  await assertFixture(sql);
  const token = randomBytes(32).toString('base64url');
  await sql.begin(async tx => {
    await tx`insert into atum_private.account_deletion_requests
      (id,principal,idempotency_key,body_digest,recovery_bearer_hash,status_token_hash,mas_subject,completes_by,apple_code_presented)
      values(${requestId},${principal},${requestId},${digest('body')},${digest(token + ':bearer')},
        ${digest(token)},${subject},clock_timestamp()+interval '1 day',false)`;
    await tx`update atum.principals set state='deleting' where id=${principal}`;
    await tx`insert into atum_private.account_deletion_steps(request,system,ordinal)
      select ${requestId}::uuid,s,o from unnest(array['turns_and_cloud','apps_and_agents','drive','knowledge','storage',
        'commerce','apple_and_google','matrix','telemetry','principal']) with ordinality t(s,o)`;
    const [locked] = await tx`select atum.account_deletion_confirm_lock(${requestId},${digest(token)}) as ok`;
    assert.equal(locked.ok, true);
  });
  return { requestId, token };
}

export async function verifyFixturePredecessors(sql, requestId, principal) {
  // The disposable proof has no running workloads, homes, or app partner.
  await sql`select atum_private.account_deletion_operator_prepare(${requestId},${fixtureOperator})`;
  await sql`select atum_private.account_deletion_operator_shutdown(${requestId},${fixtureOperator},
    atum_private.account_deletion_runtime_bindings(${requestId}),
    '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}')`;
  await sql`select atum_private.account_deletion_operator_retire(${requestId},${fixtureOperator})`;
  await sql.begin(async tx => {
    await tx`set local session authorization account_deletion_verifier`;
    await tx`select atum_private.account_deletion_attest_legacy(
      ${requestId},${principal},null,null,${digest('disposable native-only account inventory:' + requestId)})`;
  });
  await sql.begin(async tx => {
    await tx`set local session authorization account_deletion_operator`;
    await tx`select atum_private.account_deletion_operator_legacy(${requestId},${fixtureOperator},null,null)`;
  });
  for (const system of ['turns_and_cloud', 'apps_and_agents']) await verifyFixtureStep(sql, requestId, system);
}

export async function verifyFixtureStep(sql, requestId, system, note = null) {
  for (const event of ['start', 'verified']) {
    const [step] = await sql`select atum_private.account_deletion_operator_step(
      ${requestId},${system},${event},${fixtureOperator},${event === 'verified' ? note : null}) as state`;
    assert.equal(step.state, event === 'start' ? 'running' : 'done');
  }
}
