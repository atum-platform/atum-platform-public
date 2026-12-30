#!/usr/bin/env node
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { api } from './http.mjs';
import { checkpoint, Pending, queueMetrics, requireFact, runnableSystems, runRequest, safeCode, uuid } from './operator.mjs';
import { deletionQueue } from './database.mjs';
import { createHostErasureVerifier, createHostUploadPurger, driveEffect, openCloudDeletionClients } from './drive.mjs';
import { createSystemctlRunner, knowledgeEffect } from './brain.mjs';
import { storageEffect } from './storage.mjs';
import { matrixEffect } from './matrix.mjs';
import { telemetryEffect } from './telemetry.mjs';

const env = name => {
  const value = process.env[`ATUM_DELETION_${name}`];
  requireFact(value, 'operator_configuration_missing');
  return value;
};
const access = prefix => {
  const id = process.env[`ATUM_DELETION_${prefix}_ACCESS_ID`];
  const secret = process.env[`ATUM_DELETION_${prefix}_ACCESS_SECRET`];
  requireFact(Boolean(id) === Boolean(secret), 'operator_configuration_missing');
  return id ? { 'CF-Access-Client-Id': id, 'CF-Access-Client-Secret': secret } : {};
};
export async function service(system, connect, check, {
  systemctl = createSystemctlRunner(),
  runtimeModule = () => import('../../packages/drive-brain/src/knowledge-erasure.mjs'),
} = {}) {
  const vendor = (prefix, code, headers = {}) => api({ origin: env(`${prefix}_ORIGIN`), token: env(`${prefix}_TOKEN`),
    headers: { ...access(prefix), ...headers }, code, check });
  if (system === 'matrix') return matrixEffect({ mas: vendor('MAS', 'mas'), synapse: vendor('SYNAPSE', 'matrix'),
    serverName: env('MATRIX_SERVER_NAME') });
  if (system === 'storage') return storageEffect(vendor('STORAGE', 'storage', { apikey: env('STORAGE_TOKEN') }));
  if (system === 'telemetry') return telemetryEffect({ posthog: vendor('POSTHOG', 'posthog'), sentry: vendor('SENTRY', 'sentry') });
  if (system === 'apple_and_google') return async ({ requestId, principal, queue }) => {
    const prepared = await queue.google(requestId);
    if (prepared) {
      const { revokeGoogleRefreshCredential } = await import('../../apps/shell/src/lib/google-connection-authority.ts');
      const sealingKey = Buffer.from(process.env.GOOGLE_GRANT_SEALING_KEY ?? '', 'base64url');
      const keyVersion = Number(process.env.ATUM_GOOGLE_GRANT_SEALING_KEY_VERSION ?? '1');
      await check();
      const outcome = await revokeGoogleRefreshCredential(principal, prepared, { sealingKey, keyVersion });
      const status = await queue.google(requestId, prepared.operationId, outcome);
      if (status?.state !== 'disconnected') throw new Pending('google_revocation_pending');
    }
    const outcome = await queue.appleOutcome(requestId);
    if (!outcome) throw new Pending('apple_outcome_unverified');
    return outcome;
  };
  if (system === 'knowledge') return knowledgeEffect({ configPath: env('BRAIN_CONFIG'),
    maintenanceUrl: process.env.ATUM_DELETION_BRAIN_MAINTENANCE_URL, connect,
    runtimeModule, systemctl });
  if (system === 'drive') {
    const config = { gatewayUrl: env('DRIVE_CS3_ORIGIN'), serviceAccountId: env('DRIVE_SERVICE_ID'),
      serviceAccountSecret: env('DRIVE_SERVICE_SECRET'), machineAuthKey: env('DRIVE_MACHINE_KEY') };
    const clients = await openCloudDeletionClients({ config, graphOrigin: env('DRIVE_GRAPH_ORIGIN'),
      proxyOrigin: env('DRIVE_PRIVATE_ORIGIN'), check });
    const opsScript = process.env.ATUM_DELETION_DRIVE_OPS_SCRIPT
      || fileURLToPath(new URL('../../deploy/drive/production/ops.sh', import.meta.url));
    return driveEffect({ ...clients,
      ingress: api({ origin: env('DRIVE_INGRESS_ORIGIN'), code: 'drive_ingress_link' }),
      linkOrigin: env('DRIVE_LINK_ORIGIN'),
      purgeUploads: createHostUploadPurger({ opsScript }),
      verifyErasure: createHostErasureVerifier({ opsScript }) });
  }
  return undefined;
}

async function main() {
  const [command, id, system, ...rest] = process.argv.slice(2);
  requireFact(!rest.length && (command === 'metrics' ? !id && !system : command === 'run' && uuid.test(id) &&
    runnableSystems.includes(system)), 'usage_run_request_step_or_metrics');
  const postgres = createRequire(new URL('../../packages/drive-brain/package.json', import.meta.url))('postgres');
  const connect = url => postgres(url, { max: 1, connect_timeout: 10, onnotice: () => {},
    connection: { statement_timeout: 30_000, application_name: 'atum-account-deletion-operator' } });
  const pool = connect(env('DATABASE_URL'));
  try {
    if (command === 'metrics') {
      console.log(JSON.stringify({ event: 'account_deletion_queue', ...queueMetrics(await deletionQueue(pool).metrics()) }));
      return;
    }
    const operator = env('OPERATOR');
    requireFact(/^[A-Za-z0-9._+-]{1,100}$/u.test(operator), 'operator_name_invalid');
    const queue = deletionQueue(pool, operator);
    const openJournal = () => checkpoint(env('CHECKPOINT_DIR'), id);
    const effects = system === 'principal' ? {} : { [system]: async request => (await service(system, connect, queue.check))(request) };
    const state = await runRequest({ queue, requestId: id, system, effects, openJournal });
    console.log(JSON.stringify({ event: 'account_deletion_step', system, state }));
  } finally { await pool.end({ timeout: 2 }); }
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  try { await main(); }
  catch (error) {
    console.error(JSON.stringify({ event: 'account_deletion_operator_exit', code: safeCode(error) }));
    process.exitCode = 1;
  }
}
