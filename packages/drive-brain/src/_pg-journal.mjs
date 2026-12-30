// Shared Postgres `atum_knowledge_private` journal bootstrap & advisory-lock base
// used by both `ErasureJournal` (knowledge-erasure.mjs) and `PostgresCollectorJournal`
// (collector-runtime.mjs).
import postgres from 'postgres';
import { ProviderError, principalId } from './privacy.mjs';

export const KNOWLEDGE_JOURNAL_CONNECTION_OPTIONS = Object.freeze({
  lock_timeout: 2_000,
  statement_timeout: 10_000,
});

export function journalUnavailable(error) {
  const safe = new ProviderError('journal_unavailable');
  if (/^[0-9A-Z]{5}$/.test(error?.code ?? '')) safe.sqlState = error.code;
  return safe;
}

export class PostgresKnowledgeJournalBase {
  #principal;
  #pool;
  #connection = null;
  #lost = false;
  #closing = null;
  #extraBootstrapSql;

  constructor({ principal, databaseUrl, extraBootstrapSql = '', postgresImpl = postgres }) {
    this.#principal = principalId(principal);
    this.#extraBootstrapSql = extraBootstrapSql;
    this.#pool = postgresImpl(databaseUrl, {
      max: 1,
      onnotice: () => {},
      connect_timeout: 10,
      // A backend waiting on DDL can retain its advisory lock after an
      // interrupted client disconnects, until PostgreSQL finishes the query.
      connection: { ...KNOWLEDGE_JOURNAL_CONNECTION_OPTIONS },
      onclose: () => { if (this.#connection) this.#lost = true; },
    });
  }

  get _principal() { return this.#principal; }
  get _connection() { return this.#connection; }

  assertAvailable() {
    if (!this.#connection || this.#lost) throw new ProviderError('journal_unavailable');
  }

  async open() {
    try {
      this.#connection = await this.#pool.reserve();
      const sql = this.#connection;
      const [role] = await sql`select rolsuper, rolbypassrls, rolcreatedb, rolcreaterole from pg_roles where rolname = current_user`;
      if (!role || Object.values(role).some(Boolean)) throw new ProviderError('privileged_database_role');
      const [lock] = await sql`select pg_try_advisory_lock(179092, 16) as acquired`;
      if (!lock.acquired) throw new ProviderError('account_already_owned');
      await sql.unsafe(`create schema if not exists atum_knowledge_private;
        revoke all on schema atum_knowledge_private from public;
        create table if not exists atum_knowledge_private.binding (
          singleton boolean primary key default true check (singleton), principal uuid not null);
        create table if not exists atum_knowledge_private.events (
          seq bigint generated always as identity primary key, record text not null check (record is json object));
        ${this.#extraBootstrapSql}
        revoke all on all tables in schema atum_knowledge_private from public;`);
      const [column] = await sql`select data_type from information_schema.columns
        where table_schema = 'atum_knowledge_private' and table_name = 'events' and column_name = 'record'`;
      if (column?.data_type !== 'text') throw new ProviderError('journal_schema_mismatch');
      await sql`insert into atum_knowledge_private.binding (principal) values (${this.#principal}) on conflict do nothing`;
      const [binding] = await sql`select principal from atum_knowledge_private.binding`;
      if (binding.principal !== this.#principal.toLowerCase()) throw new ProviderError('database_owner_mismatch');
      return (await sql`select record from atum_knowledge_private.events order by seq`).map((row) => JSON.parse(row.record));
    } catch (error) {
      await this.close();
      throw error instanceof ProviderError ? error : journalUnavailable(error);
    }
  }

  async append(records) {
    this.assertAvailable();
    if (!records.length) return;
    try {
      await this.#connection`insert into atum_knowledge_private.events (record)
        select value from jsonb_array_elements_text(${this.#connection.json(records.map((record) => JSON.stringify(record)))}::jsonb)
        with ordinality as entries(value, position) order by position`;
    } catch (error) {
      throw journalUnavailable(error);
    }
  }

  // A blocked query can itself be what keeps CollectorBrain.stop() waiting.
  // End this dedicated pool before waiting for the serial tail on cancellation.
  interrupt() {
    this.#lost = true;
    this.#closing ??= this.#pool.end({ timeout: 0 });
    this.#closing.catch(() => {});
  }

  async close() {
    const connection = this.#connection;
    this.#connection = null;
    if (connection && !this.#lost) connection.release();
    this.#closing ??= this.#pool.end({ timeout: 2 });
    await this.#closing;
  }
}
