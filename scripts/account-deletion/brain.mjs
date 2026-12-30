import { execFile } from 'node:child_process';
import { lstat } from 'node:fs/promises';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { promisify } from 'node:util';
import { Pending, requireFact } from './operator.mjs';
import { probeFileLock } from '../../packages/drive-brain/src/file-lock.mjs';

const runExecFile = promisify(execFile);

export function brainWriterUnits(principal) {
  return [
    `atum-drive-brain@${principal}.service`,
    `atum-drive-sync@${principal}.timer`,
    `atum-drive-sync@${principal}.service`,
    `atum-gdrive-index@${principal}.timer`,
    `atum-gdrive-index@${principal}.service`,
  ];
}

const ACTIVE_UNIT_STATES = new Set(['active', 'activating', 'reloading', 'deactivating']);
const UNIT_ABSENT_RE = /\b(?:does not exist|not loaded|no such file|not found|unit file .* does not exist)\b/i;

export function createSystemctlRunner({ binary = process.env.ATUM_SYSTEMCTL_BIN || 'systemctl' } = {}) {
  return async (args) => {
    try {
      const { stdout, stderr } = await runExecFile(binary, args, { timeout: 30_000, maxBuffer: 1024 * 1024 });
      return { ok: true, code: 0, stdout: String(stdout ?? ''), stderr: String(stderr ?? '') };
    } catch (error) {
      if (typeof error?.code === 'number') {
        return {
          ok: false,
          code: error.code,
          stdout: String(error.stdout ?? ''),
          stderr: String(error.stderr ?? ''),
        };
      }
      throw error;
    }
  };
}

export async function fenceBrainWriters({
  principal,
  accountDir = null,
  systemctl = null,
  fencedUnits = undefined,
  probeLock = probeFileLock,
  drainTimeoutMs = 5_000,
  pollMs = 50,
} = {}) {
  const units = brainWriterUnits(principal);
  const hasCompleteAttestation = Array.isArray(fencedUnits) && units.every(unit => fencedUnits.includes(unit));
  if (typeof systemctl !== 'function' && !hasCompleteAttestation) {
    throw new Pending('brain_writers_not_fenced');
  }
  if (typeof systemctl === 'function') {
    for (const unit of units) {
      let res;
      try {
        res = await systemctl(['disable', '--now', unit]);
      } catch {
        throw new Pending('brain_writers_not_fenced');
      }
      if (res && res.ok === false && !UNIT_ABSENT_RE.test(`${res.stderr ?? ''} ${res.stdout ?? ''}`)) {
        throw new Pending('brain_writers_not_fenced');
      }
    }
    for (const unit of units) {
      let stateRes;
      try {
        stateRes = await systemctl(['is-active', unit]);
      } catch {
        throw new Pending('brain_writers_not_fenced');
      }
      const state = String(stateRes?.stdout ?? '').trim().toLowerCase();
      if (ACTIVE_UNIT_STATES.has(state)) {
        throw new Pending('brain_writer_unit_active');
      }
    }
  }
  if (!accountDir) return;
  const locks = [
    { file: join(accountDir, 'gdrive.lock'), pendingCode: 'brain_gdrive_writer_active' },
    { file: join(accountDir, 'owner.lock'), pendingCode: 'brain_owner_writer_active' },
  ];
  const deadline = Date.now() + Math.max(0, drainTimeoutMs);
  for (const { file, pendingCode } of locks) {
    while (true) {
      let exists = true;
      try {
        await lstat(file);
      } catch (error) {
        if (error?.code === 'ENOENT') exists = false;
        else throw error;
      }
      if (!exists) break;
      const status = await probeLock(file);
      if (!status?.held) break;
      if (Date.now() >= deadline) {
        throw new Pending(pendingCode);
      }
      await delay(Math.min(pollMs, Math.max(1, deadline - Date.now())));
    }
  }
}

export function knowledgeEffect({
  configPath,
  maintenanceUrl,
  connect,
  runtimeModule,
  systemctl = null,
  probeLock = probeFileLock,
  drainTimeoutMs = 5_000,
}) {
  return async ({ principal, scope, saved, save, queue, replay }) => {
    requireFact(scope.writesFenced === true && ['bound', 'never_bound'].includes(scope.binding), 'brain_scope_unverified');
    if (scope.fencedUnits !== undefined) {
      const requiredUnits = brainWriterUnits(principal);
      requireFact(
        Array.isArray(scope.fencedUnits) && requiredUnits.every(unit => scope.fencedUnits.includes(unit)),
        'brain_scope_unverified',
      );
    }
    const { createConfiguredRuntime, readRuntimeConfig } = await runtimeModule();
    const config = await readRuntimeConfig(configPath);
    const runtime = await createConfiguredRuntime(configPath);
    try {
      const account = config.accounts[principal];
      const accountDir = join(config.root, principal);
      const fenceWriters = () => fenceBrainWriters({
        principal,
        accountDir,
        systemctl,
        fencedUnits: scope.fencedUnits,
        probeLock,
        drainTimeoutMs,
      });
      const verifyFiles = async () => {
        try { await lstat(accountDir); }
        catch (error) { if (error.code === 'ENOENT') return; throw error; }
        throw new Pending('brain_files_remaining');
      };
      if (scope.binding === 'never_bound') {
        requireFact(!account && !saved.database && (await runtime.control.read(principal)) == null, 'brain_binding_unverified');
        await fenceWriters();
        await verifyFiles();
        return true;
      }
      requireFact(account && maintenanceUrl, 'brain_binding_unverified');
      const target = new URL(account.databaseUrl);
      const maintenance = new URL(maintenanceUrl);
      const database = decodeURIComponent(target.pathname.slice(1));
      requireFact(/^[A-Za-z_][A-Za-z0-9_]{0,62}$/u.test(database) && database !== 'postgres' && !database.startsWith('template') &&
        target.hostname === maintenance.hostname && (target.port || '5432') === (maintenance.port || '5432') &&
        maintenance.pathname === '/postgres', 'brain_database_binding_unverified');
      const admin = connect(maintenanceUrl);
      try {
        const readDatabase = async () => (await admin`select oid::text, datistemplate from pg_database where datname=${database}`)[0];
        const current = await readDatabase();
        if (!current && !saved.database && replay) {
          const control = await runtime.control.read(principal);
          requireFact(control?.state === 'forgotten' && control.cleanup?.journal === 'withdrawn', 'brain_withdrawal_unverified');
          await fenceWriters();
          await verifyFiles();
          return true;
        }
        if (!saved.database || (replay && current)) {
          requireFact(current && !current.datistemplate, 'brain_database_scope_unverified');
          await fenceWriters();
          const client = connect(account.databaseUrl);
          try {
            // The existing managed journal binds the whole dedicated database
            // to exactly one principal. A wrong or uninitialized DB is blocked.
            const [bound] = await client`select principal, (select oid::text from pg_database where datname=current_database()) as oid
              from atum_knowledge_private.binding where singleton`;
            requireFact(bound?.principal === principal && bound.oid === current.oid, 'brain_database_owner_mismatch');
          } finally { await client.end({ timeout: 2 }); }
          await queue?.check?.();
          const control = await runtime.pool.setMemory(principal, 'forget');
          if (control.state !== 'forgotten' || control.cleanup?.journal !== 'withdrawn') throw new Pending('brain_withdrawal_pending');
          await verifyFiles();
          saved.database = { name: database, oid: current.oid, host: target.host, withdrawalId: control.withdrawalId };
          save();
        }
        const recorded = saved.database;
        requireFact(recorded.name === database && recorded.host === target.host && (!current || recorded.oid === current.oid),
          'brain_database_replaced');
        const readback = await runtime.control.read(principal);
        requireFact(readback?.state === 'forgotten' && readback.withdrawalId === recorded.withdrawalId, 'brain_withdrawal_unverified');
        if (current) {
          // Fence writers and verify active gdrive/owner locks drained before DROP DATABASE.
          await fenceWriters();
          // Do not terminate other connections automatically. A live engine
          // keeps DROP blocked and the operator must finish draining that host.
          await queue?.check?.();
          await admin`drop database ${admin(database)}`;
        }
        requireFact(!await readDatabase(), 'brain_database_remaining');
        await verifyFiles();
        return true;
      } finally { await admin.end({ timeout: 2 }); }
    } finally { await runtime.close(); }
  };
}
