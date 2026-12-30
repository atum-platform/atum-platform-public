import { requireFact } from './operator.mjs';

// postgres.js is pinned by @atum/drive-brain. Reserve one session
// per invocation so the advisory lock survives the external HTTP transactions
// and releases if the process or its connection dies.
export function deletionQueue(pool, operator) {
  let sql;
  let backend;
  return {
    async exclusive(id, work) {
      sql = await pool.reserve();
      let acquired = false;
      try {
        const [row] = await sql`select pg_backend_pid() as pid, pg_try_advisory_lock(hashtextextended(${id}::text, 5613)) as ok`;
        acquired = row.ok === true;
        requireFact(acquired, 'request_already_running');
        backend = row.pid;
        return await work();
      } finally {
        try { if (acquired) await sql`select pg_advisory_unlock(hashtextextended(${id}::text, 5613))`; }
        finally { sql.release(); sql = undefined; backend = undefined; }
      }
    },
    async check() {
      const [row] = await sql`select pg_backend_pid() as pid`;
      requireFact(backend && row?.pid === backend, 'operator_lock_lost');
    },
    async preflight(system) {
      const [hooks] = await sql`select
        has_function_privilege(to_regprocedure('atum_private.account_deletion_runner_step(uuid,text,text,text,text)'), 'EXECUTE') as transition,
        has_function_privilege(to_regprocedure('atum_private.account_deletion_operator_external_scope(uuid,text)'), 'EXECUTE') as scope,
        has_function_privilege(to_regprocedure('atum_private.account_deletion_operator_drive_tombstone(uuid)'), 'EXECUTE') as drive,
        has_function_privilege(to_regprocedure('atum_private.account_deletion_operator_drive_write_scope(uuid)'), 'EXECUTE') as drive_write_scope,
        has_function_privilege(to_regprocedure('atum_private.account_deletion_operator_drive_write_attest(uuid,jsonb)'), 'EXECUTE') as drive_write_attest`;
      requireFact(
        hooks.transition
          && (system === 'principal' || hooks.scope)
          && (system !== 'drive' || (hooks.drive && hooks.drive_write_scope && hooks.drive_write_attest)),
        'operator_database_hooks_unavailable',
      );
    },
    async read(id) {
      const [row] = await sql`select request::text, principal::text, state, replay_generation::text, mas_lock_confirmed, steps
        from atum_private.account_deletion_runner_read(${id}::uuid)`;
      return row;
    },
    async transition(id, system, event, note) {
      const [row] = await sql`select atum_private.account_deletion_runner_step(${id}::uuid, ${system}::text, ${event}::text,
        ${operator}::text, ${note}::text) as state`;
      return row.state;
    },
    async scope(id, system) {
      const [row] = await sql`select atum_private.account_deletion_operator_external_scope(${id}::uuid, ${system}::text) as value`;
      return row.value;
    },
    async finishDrive(id) {
      const [row] = await sql`select atum_private.account_deletion_operator_drive_tombstone(${id}::uuid) as value`;
      return row.value;
    },
    async driveWriteScope(id) {
      const [row] = await sql`select atum_private.account_deletion_operator_drive_write_scope(${id}::uuid) as value`;
      return row.value;
    },
    async driveWriteAttest(id, receipt) {
      const [row] = await sql`select atum_private.account_deletion_operator_drive_write_attest(${id}::uuid, ${sql.json(receipt)}::jsonb) as value`;
      return row.value;
    },
    async google(id, operation = null, outcome = null) {
      const [row] = await sql`select atum_private.account_deletion_operator_google(
        ${id}::uuid, ${operator}::text, ${operation}::uuid, ${outcome}::text) as value`;
      return row.value;
    },
    async appleOutcome(id) {
      const [row] = await sql`select atum_private.account_deletion_runner_apple_outcome(${id}::uuid) as outcome`;
      return row?.outcome;
    },
    async metrics() {
      return pool`select * from atum_private.account_deletion_runner_metrics()`;
    },
  };
}
