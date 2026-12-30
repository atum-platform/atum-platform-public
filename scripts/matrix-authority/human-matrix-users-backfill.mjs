#!/usr/bin/env node
// Operator backfill for migration 0177: records each active person's own Matrix user ID,
// read from MAS's admin API, for people who have not signed in or used the directory
// since the shell began recording it. Dry run by default; --apply records. Read-only
// against MAS; it writes only through atum.matrix_human_user_record, which refuses
// anything but the person's own identity and never overwrites a recorded ID.
//
//   ATUM_HUMAN_BACKFILL_DATABASE_URL=postgresql://... \
//   ATUM_MATRIX_DOMAIN_ENABLED=true ATUM_MATRIX_ISSUER=... (the shell's ATUM_MATRIX_* values) \
//   node --experimental-strip-types scripts/matrix-authority/human-matrix-users-backfill.mjs [--apply] [--limit=N]
//
// Prints counts and the principal IDs that failed; never a Matrix ID, MAS subject or secret.
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import pg from 'pg';
import { masAuthority, matrixAuthorityConfig, matrixRpcError } from '../../apps/shell/src/lib/matrix-authority.ts';
import { matrixAliasRpcError } from '../../apps/shell/src/lib/matrix-alias-directory.ts';

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
// The grammar 0177 stores, which is also what the shell's userMatrixId accepts from MAS.
const MATRIX_USER = /^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?$/;

/**
 * Calls atum.<name> with named arguments, as PostgREST does, so a renamed parameter fails
 * here too, and hands errors on in PostgREST's shape (`details`, where node-postgres says
 * `detail`), so a per-owner limit keeps its seconds to wait. Calls run one at a time.
 * `isolated` runs each in its own savepoint, for a proof inside one rolled-back
 * transaction: a failed call then undoes only itself, as a failed PostgREST request does.
 */
export function pgRpc(client, { isolated = false } = {}) {
  let queue = Promise.resolve();
  const run = async (sql, values) => {
    if (!isolated) return (await client.query(sql, values)).rows[0]?.r;
    await client.query('savepoint atum_rpc');
    try {
      const value = (await client.query(sql, values)).rows[0]?.r;
      await client.query('release savepoint atum_rpc');
      return value;
    } catch (error) {
      await client.query('rollback to savepoint atum_rpc');
      await client.query('release savepoint atum_rpc');
      throw error;
    }
  };
  return (name, args) => {
    if (!/^[a-z][a-z0-9_]*$/.test(name) || !Object.keys(args).every(key => /^p_[a-z0-9_]+$/.test(key)))
      return Promise.reject(new Error('rpc_shape'));
    const keys = Object.keys(args);
    const sql = `select atum.${name}(${keys.map((key, index) => `${key} => $${index + 1}`).join(', ')}) as r`;
    const call = queue.then(() => run(sql, keys.map(key => args[key])));
    queue = call.catch(() => {});
    return call.catch((error) => {
      const shaped = { code: error?.code, message: error?.message, details: error?.detail };
      throw name.startsWith('alias_') ? matrixAliasRpcError(shaped) : matrixRpcError(shaped);
    });
  };
}

/**
 * Walks one issuer's unrecorded active people in principal order. A person whose MAS
 * read or record fails is listed and stays pending for the next run; nothing is retried
 * within a run.
 */
export async function backfillHumanMatrixUsers({ rpc, userMatrixId, issuer, apply = false, pageSize = 100, limit = Infinity }) {
  const result = { pending: 0, recorded: 0, failed: [] };
  let after = null;
  for (;;) {
    const page = await rpc('matrix_human_users_pending', { p_issuer: issuer, p_after: after, p_limit: pageSize });
    if (!Array.isArray(page) || page.length > pageSize) throw new Error('backfill_unexpected_page');
    for (const row of page) {
      if (row === null || typeof row !== 'object' || !UUID.test(row.principal) || typeof row.masUser !== 'string'
        || (after !== null && row.principal <= after)) throw new Error('backfill_unexpected_page');
      after = row.principal;
      if (result.pending >= limit) return result;
      result.pending += 1;
      if (!apply) continue;
      try {
        const matrixUser = await userMatrixId({ issuer, masUser: row.masUser });
        if (typeof matrixUser !== 'string' || matrixUser.length > 1024 || !MATRIX_USER.test(matrixUser))
          throw new Error('unexpected Matrix user');
        const recorded = await rpc('matrix_human_user_record', {
          p_owner: row.principal, p_issuer: issuer, p_mas_user: row.masUser, p_matrix_user: matrixUser,
        });
        if (recorded?.matrixUser !== matrixUser) throw new Error('unexpected record');
        result.recorded += 1;
      } catch {
        result.failed.push(row.principal);
      }
    }
    if (page.length < pageSize) return result;
  }
}

const invokedPath = process.argv[1] ? path.resolve(process.argv[1]) : null;
if (invokedPath === fileURLToPath(import.meta.url)) {
  const args = process.argv.slice(2);
  const limitArg = args.find(arg => arg.startsWith('--limit='));
  const limit = limitArg === undefined ? Infinity : Number(limitArg.slice('--limit='.length));
  if (args.some(arg => arg !== '--apply' && arg !== limitArg) || !(limit === Infinity || (Number.isSafeInteger(limit) && limit >= 1))) {
    console.error('usage: human-matrix-users-backfill.mjs [--apply] [--limit=N]');
    process.exit(2);
  }
  const url = process.env.ATUM_HUMAN_BACKFILL_DATABASE_URL;
  const config = matrixAuthorityConfig(process.env);
  if (!url || !config) {
    console.error('ATUM_HUMAN_BACKFILL_DATABASE_URL and the shell\'s ATUM_MATRIX_* configuration (ATUM_MATRIX_DOMAIN_ENABLED=true) are required');
    process.exit(2);
  }
  const mas = masAuthority(config);
  const db = new pg.Client({ connectionString: url, statement_timeout: 10_000, application_name: 'atum-human-matrix-users-backfill' });
  await db.connect();
  try {
    await db.query('set role service_role');
    const apply = args.includes('--apply');
    const result = await backfillHumanMatrixUsers({
      rpc: pgRpc(db), userMatrixId: binding => mas.userMatrixId(binding), issuer: config.issuer, apply, limit,
    });
    console.log(`HUMAN_MATRIX_USERS_BACKFILL mode=${apply ? 'apply' : 'dry-run'} pending=${result.pending}`
      + ` recorded=${result.recorded} failed=${result.failed.length}`);
    for (const principal of result.failed) console.log(`failed principal=${principal}`);
    process.exitCode = result.failed.length ? 1 : 0;
  } finally {
    await db.end();
  }
}
