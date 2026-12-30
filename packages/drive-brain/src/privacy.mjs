// External 0259 control database: bounded single-shot reads/writes only (no persistent LISTEN).
// Never stored in, backed up with, or dropped with a brain.
import { createConnection } from 'node:net';
import postgres from 'postgres';

export class ProviderError extends Error {
  constructor(code, message = code) { super(message); this.code = code; }
}

export const DEFAULT_CONTROL_QUERY_TIMEOUT_MS = 4_000;

function validateQueryTimeoutMs(value) {
  if (!Number.isSafeInteger(value) || value < 1) {
    throw new ProviderError('control_unavailable');
  }
  return value;
}

// Retain underlying TCP sockets so a peer that never returns FIN cannot pin a descriptor
// or keep the event loop alive after timeout teardown.
const destroyTransports = new WeakMap();

function createControlPool(postgresImpl, url, options) {
  const sockets = new Set();
  let ended = false;
  let nextHost = 0;
  const sql = postgresImpl(url, {
    ...options,
    fetch_types: false,
    socket({ host, port, path }) {
      if (ended) throw new ProviderError('control_unavailable');
      const i = nextHost++ % host.length;
      const socket = createConnection(path || { host: host[i], port: port[i] });
      socket.host = host[i];
      socket.port = port[i];
      for (const old of sockets) if (old.destroyed) sockets.delete(old);
      sockets.add(socket);
      return socket;
    },
  });
  destroyTransports.set(sql, () => {
    ended = true;
    for (const socket of sockets) socket.destroy();
    sockets.clear();
  });
  return sql;
}

async function endPool(pool, timeout = 0) {
  try {
    await pool.end?.({ timeout });
  } catch {
    /* ignore teardown errors */
  } finally {
    destroyTransports.get(pool)?.();
  }
}

function forceEndPool(pool) {
  void endPool(pool, 0);
}

function withClientTimeout(workFn, timeoutMs) {
  let timer = null;
  const timeoutPromise = new Promise((_, reject) => {
    timer = setTimeout(() => {
      const err = new ProviderError('control_unavailable');
      err.timedOut = true;
      err.reason = 'query_timeout';
      reject(err);
    }, timeoutMs);
    timer.unref?.();
  });
  let work;
  try {
    work = Promise.resolve().then(workFn);
  } catch (error) {
    clearTimeout(timer);
    return Promise.reject(error);
  }
  work.catch(() => {});
  return Promise.race([work, timeoutPromise]).finally(() => {
    if (timer !== null) {
      clearTimeout(timer);
      timer = null;
    }
  });
}

export const principalId = (value) => {
  if (typeof value !== 'string' || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(value)) {
    throw new ProviderError('invalid_principal');
  }
  return value;
};

function validateGateRow(owner, gate) {
  if (gate === null || gate === undefined) return null;
  if (
    typeof gate !== 'object'
    || Array.isArray(gate)
    || gate.owner !== owner
    || !['on', 'off', 'forgotten'].includes(gate.state)
    || !Number.isSafeInteger(gate.revision)
    || gate.revision < 1
    || (gate.purgeDebt !== undefined && typeof gate.purgeDebt !== 'boolean')
  ) {
    throw new Error('invalid_gate_row');
  }
  return gate;
}

export class PostgresMemoryControl {
  #databaseUrl;
  #postgresImpl;
  #queryTimeoutMs;
  #activePools = new Set();
  #closed = false;

  constructor({ databaseUrl, postgresImpl = postgres, queryTimeoutMs = DEFAULT_CONTROL_QUERY_TIMEOUT_MS }) {
    this.#databaseUrl = databaseUrl;
    this.#postgresImpl = postgresImpl;
    this.#queryTimeoutMs = validateQueryTimeoutMs(queryTimeoutMs);
  }

  get ready() { return !this.#closed; }

  async open() {
    if (this.#closed) throw new ProviderError('control_unavailable');
  }

  async #withSingleShot(queryFn) {
    if (this.#closed) throw new ProviderError('control_unavailable');
    const sql = createControlPool(this.#postgresImpl, this.#databaseUrl, {
      max: 1,
      connect_timeout: 2,
      keep_alive: 15,
      idle_timeout: 5,
      onnotice: () => {},
      connection: { statement_timeout: 2000, application_name: 'atum-brain-memory-control' },
    });
    this.#activePools.add(sql);
    let timedOut = false;
    try {
      const result = await withClientTimeout(() => queryFn(sql), this.#queryTimeoutMs);
      if (this.#closed) throw new Error('control_closed');
      return result;
    } catch (error) {
      if (error?.timedOut === true) {
        timedOut = true;
        forceEndPool(sql);
        const err = new ProviderError('control_unavailable');
        err.reason = 'query_timeout';
        throw err;
      }
      throw new ProviderError('control_unavailable');
    } finally {
      this.#activePools.delete(sql);
      if (!timedOut) {
        await withClientTimeout(() => endPool(sql, 1), this.#queryTimeoutMs).catch(() => {
          forceEndPool(sql);
        });
      }
    }
  }

  async #call(owner, action) {
    principalId(owner);
    return this.#withSingleShot(async (sql) => {
      const [row] = await sql`select atum_private.brain_memory_control(${owner}::uuid, ${action}::text) as control`;
      const state = row?.control;
      if (state && (state.owner !== owner || !['on', 'off', 'forgotten'].includes(state.state)
        || !Number.isSafeInteger(state.revision) || state.revision < 1)) {
        throw new Error('invalid_control_row');
      }
      return state ?? null;
    });
  }

  async readGate(owner) {
    principalId(owner);
    return this.#withSingleShot(async (sql) => {
      const [row] = await sql`select atum_private.chat_memory_gate(${owner}::uuid) as gate`;
      if (row?.gate === undefined) throw new Error('invalid_gate_row');
      return validateGateRow(owner, row.gate);
    });
  }

  read(owner) { return this.readGate(owner); }

  // Explicit trusted account-creation/setup only; a recall never calls this.
  createDefaultOn(owner) { return this.#call(owner, 'create'); }

  set(owner, state) {
    if (!['on', 'off', 'forget'].includes(state)) throw new ProviderError('invalid_state');
    return this.#call(owner, state);
  }

  async close() {
    this.#closed = true;
    const pools = [...this.#activePools];
    this.#activePools.clear();
    for (const sql of pools) forceEndPool(sql);
  }
}

export async function readControl(owner, { databaseUrl, postgresImpl = postgres, queryTimeoutMs = DEFAULT_CONTROL_QUERY_TIMEOUT_MS }) {
  const control = new PostgresMemoryControl({ databaseUrl, postgresImpl, queryTimeoutMs });
  try {
    return await control.read(owner);
  } finally {
    await control.close();
  }
}

export async function setControl(owner, state, { databaseUrl, postgresImpl = postgres, queryTimeoutMs = DEFAULT_CONTROL_QUERY_TIMEOUT_MS }) {
  const control = new PostgresMemoryControl({ databaseUrl, postgresImpl, queryTimeoutMs });
  try {
    return await control.set(owner, state);
  } finally {
    await control.close();
  }
}
