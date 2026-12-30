#!/usr/bin/env node
// Operator runner for the reviewed Matrix -> Drive Brain collector.
//
// Runs on the existing long-lived Node host that owns the private collector
// configuration or Drive Brain HTTP sink credentials. The default invocation is
// PLAN: it validates the operator-owned job record and exits without reading
// the environment, loading the collector runtime, minting a MAS session or
// making a network call.
//
// Execution modes:
//   --execute  Runs one bounded collection pass and exits (tests / manual runs).
//   --daemon   Runs a resilient long-lived loop reusing the warm Node runtime,
//              Postgres/file journal pool, HTTP keep-alive connections, and MAS
//              session cache with adaptive cadence (catch-up / active / idle /
//              memory_off / transient-error backoff) and graceful SIGTERM/SIGINT
//              shutdown.
//
// The job record is exactly {"version":1,"owner":"<uuid>"} and is read with the
// same absolute/non-symlink/0600/owner-only rules as private runtime config.
// The runner resolves the canonical issuer and MAS subject from the existing
// service-role tables for that one principal on every cycle. It never accepts a
// caller-supplied identity triple, never enumerates owners, and never turns
// memory On, runs setup, re-arms, rotates or compacts anything. The 0259
// control fence, Off/Forget, CAS and the reviewed operator behavior are
// unchanged.
//
// Usage:
//   node --experimental-strip-types scripts/matrix-authority/memory-collector-once.mjs \
//     --record /absolute/operator-owned/job.json
//   ... --execute
//   ... --daemon [--active-interval-ms 30000] [--idle-max-ms 300000] \
//                [--catchup-interval-ms 5000] [--cycle-timeout-ms 120000]
//
// Execute/daemon need the existing deployment names only (values never printed):
// ATUM_SUPABASE_URL, ATUM_SUPABASE_SERVICE_ROLE_KEY, ATUM_MATRIX_* (the MAS
// authority config), ATUM_MATRIX_HOMESERVER_URL, the Drive Brain CLI ingest config
// (`ATUM_MATRIX_BRAIN_CONFIG` invoking `packages/drive-brain/src/cli.mjs matrix-ingest
// --batch-file <path> <config>` under `matrix.lock` flock, zero HTTP gate; or legacy
// HTTP sink env in tests), and a durable checkpoint store
// (`ATUM_MATRIX_COLLECTOR_STATE_DIR` or `ATUM_MANAGED_BRAIN_CONFIG`).

import { execFile as execFileCb } from 'node:child_process';
import { constants as fsConstants } from 'node:fs';
import { chmod, mkdtemp, open as fsOpen, rm, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { isAbsolute, join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { promisify } from 'node:util';
import {
  closedCollectResult,
  closedError,
  readJobRecord,
  recordError,
  resolveOwnerRecord,
  rpcFromService,
} from './memory-collector-record.mjs';

const RUNNER_CODES = new Set([
  'invalid_usage', 'invalid_record_path', 'invalid_record_file', 'invalid_record_json',
  'invalid_record_shape', 'invalid_result', 'not_configured', 'owner_record_unavailable',
  'owner_not_bound', 'memory_off', 'runner_failed', 'close_failed',
]);

export const DAEMON_DEFAULTS = Object.freeze({
  activeIntervalMs: 30_000,
  catchupIntervalMs: 5_000,
  idleMaxMs: 300_000,
  cycleTimeoutMs: 120_000,
  errorBaseMs: 15_000,
});

const INTERVAL_MIN_MS = 10;
const INTERVAL_MAX_MS = 3_600_000;
const CYCLE_TIMEOUT_MIN_MS = 100;
const CYCLE_TIMEOUT_MAX_MS = 600_000;
const UNSIGNED_INT = /^[0-9]+$/u;

function usage() { return recordError('invalid_usage'); }

function parseBoundedInt(raw, min, max) {
  if (typeof raw !== 'string' || !UNSIGNED_INT.test(raw)) throw usage();
  const value = Number(raw);
  if (!Number.isSafeInteger(value) || value < min || value > max) throw usage();
  return value;
}

export function parseArgs(argv) {
  let record = null;
  let execute = false;
  let daemon = false;
  let activeIntervalMs = null;
  let idleMaxMs = null;
  let catchupIntervalMs = null;
  let cycleTimeoutMs = null;

  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    if (arg === '--record') {
      if (record !== null) throw usage();
      const value = argv[index + 1];
      if (typeof value !== 'string' || value.length === 0) throw usage();
      record = value;
      index += 1;
    } else if (arg === '--execute') {
      if (execute) throw usage();
      execute = true;
    } else if (arg === '--daemon') {
      if (daemon) throw usage();
      daemon = true;
    } else if (arg === '--active-interval-ms') {
      if (activeIntervalMs !== null) throw usage();
      activeIntervalMs = parseBoundedInt(argv[index + 1], INTERVAL_MIN_MS, INTERVAL_MAX_MS);
      index += 1;
    } else if (arg === '--idle-max-ms') {
      if (idleMaxMs !== null) throw usage();
      idleMaxMs = parseBoundedInt(argv[index + 1], INTERVAL_MIN_MS, INTERVAL_MAX_MS);
      index += 1;
    } else if (arg === '--catchup-interval-ms') {
      if (catchupIntervalMs !== null) throw usage();
      catchupIntervalMs = parseBoundedInt(argv[index + 1], INTERVAL_MIN_MS, INTERVAL_MAX_MS);
      index += 1;
    } else if (arg === '--cycle-timeout-ms') {
      if (cycleTimeoutMs !== null) throw usage();
      cycleTimeoutMs = parseBoundedInt(argv[index + 1], CYCLE_TIMEOUT_MIN_MS, CYCLE_TIMEOUT_MAX_MS);
      index += 1;
    } else {
      throw usage();
    }
  }
  if (!record) throw usage();
  if (execute && daemon) throw usage();
  const hasDaemonTuning = activeIntervalMs !== null || idleMaxMs !== null
    || catchupIntervalMs !== null || cycleTimeoutMs !== null;
  if (!daemon) {
    if (hasDaemonTuning) throw usage();
    return { record, execute };
  }

  const resolvedActive = activeIntervalMs ?? DAEMON_DEFAULTS.activeIntervalMs;
  const resolvedIdleMax = idleMaxMs ?? Math.max(DAEMON_DEFAULTS.idleMaxMs, resolvedActive);
  const resolvedCatchup = catchupIntervalMs ?? Math.min(DAEMON_DEFAULTS.catchupIntervalMs, resolvedActive);
  const resolvedCycleTimeout = cycleTimeoutMs ?? DAEMON_DEFAULTS.cycleTimeoutMs;
  if (resolvedIdleMax < resolvedActive) throw usage();
  if (resolvedCatchup > resolvedActive) throw usage();

  return {
    record,
    execute: false,
    daemon: true,
    activeIntervalMs: resolvedActive,
    catchupIntervalMs: resolvedCatchup,
    idleMaxMs: resolvedIdleMax,
    cycleTimeoutMs: resolvedCycleTimeout,
  };
}

/** Classify a closed collect result into catch-up, active, or idle cadence. */
export function classifyCollectOutcome(closed) {
  if (closed.complete !== true) return 'catchup';
  if (closed.records > 0 || closed.accepted > 0 || closed.withdrawn > 0 || closed.superseded > 0) {
    return 'active';
  }
  return 'idle';
}

/**
 * Pure adaptive cadence & backoff calculator for `--daemon` mode:
 * - `catchup` (`complete === false`): fast bounded catch-up sleep (default 5s).
 * - `active` (`records > 0` / withdrawals): `activeIntervalMs` (default 30s).
 * - `idle` / `memory_off`: smooth step backoff `60s -> 120s -> 300s` (2x -> 4x -> idleMaxMs).
 * - `error`: bounded exponential backoff `15s -> 30s -> 60s -> 120s -> 240s -> 300s`.
 */
export function nextDaemonSchedule(state, outcome, config = DAEMON_DEFAULTS) {
  const activeIntervalMs = config.activeIntervalMs ?? DAEMON_DEFAULTS.activeIntervalMs;
  const catchupIntervalMs = config.catchupIntervalMs ?? Math.min(DAEMON_DEFAULTS.catchupIntervalMs, activeIntervalMs);
  const idleMaxMs = config.idleMaxMs ?? Math.max(DAEMON_DEFAULTS.idleMaxMs, activeIntervalMs);
  const errorBaseMs = config.errorBaseMs ?? Math.min(DAEMON_DEFAULTS.errorBaseMs, activeIntervalMs);

  if (outcome === 'catchup') {
    return { delayMs: catchupIntervalMs, idleStreak: 0, errorStreak: 0 };
  }
  if (outcome === 'active') {
    return { delayMs: activeIntervalMs, idleStreak: 0, errorStreak: 0 };
  }
  if (outcome === 'idle' || outcome === 'memory_off') {
    const idleStreak = (state?.idleStreak ?? 0) + 1;
    let delayMs;
    if (idleStreak === 1) {
      delayMs = Math.min(idleMaxMs, activeIntervalMs * 2);
    } else if (idleStreak === 2) {
      delayMs = Math.min(idleMaxMs, activeIntervalMs * 4);
    } else {
      delayMs = idleMaxMs;
    }
    return { delayMs: Math.max(activeIntervalMs, delayMs), idleStreak, errorStreak: 0 };
  }
  const errorStreak = (state?.errorStreak ?? 0) + 1;
  const exponent = Math.min(errorStreak - 1, 10);
  const delayMs = Math.min(idleMaxMs, errorBaseMs * (2 ** exponent));
  return { delayMs: Math.max(errorBaseMs, delayMs), idleStreak: 0, errorStreak };
}

function errorCode(error) {
  const code = typeof error?.code === 'string' ? error.code : '';
  return RUNNER_CODES.has(code) ? code : closedError(error);
}

function abortableSleep(ms, signal) {
  if (signal?.aborted) return Promise.resolve();
  return new Promise((resolve) => {
    const onAbort = () => {
      clearTimeout(timer);
      resolve();
    };
    const timer = setTimeout(() => {
      signal?.removeEventListener('abort', onAbort);
      resolve();
    }, ms);
    signal?.addEventListener('abort', onAbort, { once: true });
  });
}

async function createService(env) {
  const url = typeof env.ATUM_SUPABASE_URL === 'string' ? env.ATUM_SUPABASE_URL.trim() : '';
  const key = typeof env.ATUM_SUPABASE_SERVICE_ROLE_KEY === 'string' ? env.ATUM_SUPABASE_SERVICE_ROLE_KEY.trim() : '';
  if (!/^https:\/\/[^/\s]+$/u.test(url) || !key) throw recordError('not_configured');
  const requireFromShell = createRequire(new URL('../../apps/shell/package.json', import.meta.url));
  const { createClient } = requireFromShell('@supabase/supabase-js');
  const { secretKeyCompatibleFetch } = await import('../../apps/shell/src/lib/supabase/secret-key-fetch.ts');
  return createClient(url, key, {
    auth: { autoRefreshToken: false, persistSession: false },
    global: { fetch: secretKeyCompatibleFetch(key) },
  });
}

export async function loadRuntime(env = {}, { fetchImpl = undefined, execFileImpl = execFileAsync, signal } = {}) {
  const { createStandaloneCollectorRuntime } = await import('../../packages/drive-brain/src/collector-runtime.mjs');
  let runtime;
  try {
    const config = env.ATUM_MATRIX_BRAIN_CONFIG?.trim();
    const cli = env.ATUM_MATRIX_BRAIN_CLI?.trim() || DRIVE_BRAIN_CLI_PATH;
    if (config && !isAbsolute(cli)) throw recordError('not_configured');
    runtime = await createStandaloneCollectorRuntime(env, {
      signal,
      async cliControl(owner, probeSignal) {
        let status;
        try {
          const out = await execFileImpl(process.execPath, [cli, 'matrix-control', config, '--action', 'status'],
            { signal: probeSignal, maxBuffer: CLI_INGEST_MAX_BUFFER });
          status = JSON.parse(out.stdout);
        } catch {
          throw recordError(probeSignal?.aborted ? 'aborted' : 'memory_unavailable');
        }
        if (status?.event !== 'drive_brain_matrix_control' || status.action !== 'status'
            || status.owner !== owner || !['on', 'off', 'forgotten'].includes(status.state)) {
          throw recordError('memory_unavailable');
        }
        if (status.state === 'off' && status.revision === null) return null;
        if (!Number.isSafeInteger(status.revision) || status.revision < 1) throw recordError('memory_unavailable');
        return { owner, state: status.state, revision: status.revision };
      },
      ...(fetchImpl ? { fetchImpl } : {}),
    });
  } catch (error) {
    if (error?.code === 'memory_configuration') throw recordError('not_configured');
    throw error;
  }
  if (!runtime) throw recordError('not_configured');
  return { control: runtime.control, pool: runtime.pool, close: () => runtime.close() };
}

async function matrixConfig(env) {
  const { matrixAuthorityConfig, masAuthority } = await import('../../apps/shell/src/lib/matrix-authority.ts');
  let config;
  try { config = matrixAuthorityConfig(env); } catch { throw recordError('not_configured'); }
  if (!config) throw recordError('not_configured');
  const homeserverUrl = env.ATUM_MATRIX_HOMESERVER_URL;
  if (typeof homeserverUrl !== 'string' || homeserverUrl.length === 0) throw recordError('not_configured');
  return { mas: masAuthority(config), homeserverUrl, issuer: config.issuer };
}

async function readPrivateTokenFile(filePath) {
  if (typeof filePath !== 'string' || !isAbsolute(filePath)) throw recordError('not_configured');
  let handle;
  try {
    handle = await fsOpen(filePath, fsConstants.O_RDONLY | (fsConstants.O_NOFOLLOW ?? 0));
  } catch {
    throw recordError('not_configured');
  }
  try {
    const stat = await handle.stat();
    if (!stat.isFile() || stat.size === 0 || stat.size > 4_096
      || (stat.mode & 0o077) !== 0
      || (typeof process.getuid === 'function' && stat.uid !== process.getuid())) {
      throw recordError('not_configured');
    }
    const token = (await handle.readFile('utf8')).trim();
    if (!token) throw recordError('not_configured');
    return token;
  } finally {
    await handle.close();
  }
}

const execFileAsync = promisify(execFileCb);
const DRIVE_BRAIN_CLI_PATH = fileURLToPath(new URL('../../packages/drive-brain/src/cli.mjs', import.meta.url));
const CLI_INGEST_MAX_BUFFER = 4 * 1024 * 1024;

function parseCliStructuredErrorCode(stderr = '') {
  const lines = String(stderr).split(/\r?\n/u).map((line) => line.trim()).filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i -= 1) {
    try {
      const parsed = JSON.parse(lines[i]);
      if (parsed && typeof parsed === 'object' && typeof parsed.code === 'string' && parsed.code) {
        return parsed.code;
      }
    } catch { /* ignore non-JSON diagnostic lines */ }
  }
  return '';
}

function parseCliSyncedResult(stdout = '') {
  const lines = String(stdout).split(/\r?\n/u).map((line) => line.trim()).filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i -= 1) {
    try {
      const parsed = JSON.parse(lines[i]);
      if (parsed && typeof parsed === 'object' && parsed.event === 'drive_brain_matrix_synced') {
        return parsed;
      }
    } catch { /* ignore non-JSON lines */ }
  }
  return null;
}

/**
 * Live concurrent PG17 CLI sink delivering owner-bound Matrix batches directly via
 * `node packages/drive-brain/src/cli.mjs matrix-ingest --batch-file <path> <config>`
 * (serialized on `matrix.lock` via flock; zero HTTP proxy gate).
 */
export async function createCliMatrixSink({
  configPath,
  owner = null,
  cliPath = DRIVE_BRAIN_CLI_PATH,
  execFileImpl = execFileAsync,
  nodePath = process.execPath,
} = {}) {
  if (typeof configPath !== 'string' || !isAbsolute(configPath)) {
    throw recordError('not_configured');
  }
  if (typeof cliPath !== 'string' || !isAbsolute(cliPath)) {
    throw recordError('not_configured');
  }
  const { MatrixCollectorError } = await import('../../apps/shell/src/lib/matrix-collector.ts');
  const fail = (code) => { throw new MatrixCollectorError(code); };
  return {
    async writeBatch(batch, options = {}) {
      if (!batch || typeof batch !== 'object' || Array.isArray(batch)) {
        fail('invalid_request');
      }
      if (owner?.principal && (batch.owner !== owner.principal || batch.accountId !== owner.principal || batch.principalId !== owner.principal)) {
        throw recordError('owner_not_bound');
      }
      if (typeof batch.owner !== 'string' || !batch.owner || batch.accountId !== batch.owner || batch.principalId !== batch.owner) {
        fail('memory_denied');
      }
      if (!Number.isSafeInteger(batch.expectedRevision) || batch.expectedRevision < 1) {
        fail('invalid_request');
      }
      const scratchDir = await mkdtemp(join(tmpdir(), 'atum-matrix-ingest-'));
      const batchFile = join(scratchDir, 'batch.json');
      try {
        await chmod(scratchDir, 0o700);
        const json = JSON.stringify(batch);
        if (Buffer.byteLength(json) > 16 * 1024 * 1024) fail('invalid_request');
        await writeFile(batchFile, json, { mode: 0o600, flag: 'wx' });
        await chmod(batchFile, 0o600);
        let stdout;
        try {
          const out = await execFileImpl(
            nodePath,
            [cliPath, 'matrix-ingest', '--batch-file', batchFile, configPath],
            {
              maxBuffer: CLI_INGEST_MAX_BUFFER,
              ...(options.signal ? { signal: options.signal } : {}),
            },
          );
          stdout = out?.stdout ?? '';
        } catch (error) {
          if (options.signal?.aborted || error?.name === 'AbortError' || error?.code === 'ABORT_ERR') {
            fail('aborted');
          }
          const cliCode = parseCliStructuredErrorCode(error?.stderr ?? '');
          if (
            cliCode === 'memory_off'
            || cliCode === 'memory_forgotten'
            || cliCode === 'stale_control_revision'
            || cliCode === 'revision_mismatch'
          ) {
            fail('memory_off');
          }
          if (cliCode === 'account_mismatch') {
            fail('memory_denied');
          }
          fail('memory_unavailable');
        }
        const parsed = parseCliSyncedResult(stdout);
        if (!parsed || parsed.sourceId !== 'matrix') {
          fail('memory_unavailable');
        }
        if (parsed.owner !== batch.owner) {
          fail('memory_denied');
        }
        if (parsed.revision !== batch.expectedRevision) {
          fail('memory_off');
        }
        return {
          ok: true,
          owner: batch.owner,
          sourceId: 'matrix',
          revision: parsed.revision,
          ...(typeof parsed.purgeVerified === 'boolean' ? { purgeVerified: parsed.purgeVerified } : {}),
          ...(Number.isSafeInteger(parsed.sinkEpoch) ? { sinkEpoch: parsed.sinkEpoch } : {}),
          ...(parsed.roomPurges && typeof parsed.roomPurges === 'object' ? { roomPurges: parsed.roomPurges } : {}),
        };
      } finally {
        await rm(scratchDir, { recursive: true, force: true, maxRetries: 2 });
      }
    },
  };
}

// Live account-bound sink wiring into the shipped collector entrypoint:
// 1. Native concurrent PG17 CLI mode (`ATUM_MATRIX_BRAIN_CONFIG`): invokes
//    `node packages/drive-brain/src/cli.mjs matrix-ingest --batch-file <path> <config>`
//    under `matrix.lock` flock with zero HTTP proxy gate.
// 2. Legacy HTTP sink mode (`ATUM_MATRIX_BRAIN_INGEST_URL` + token/token-file) retained
//    for standalone HTTP sink fixtures.
// Strictly default-off when unconfigured; fails closed on partial/invalid config or owner mismatch.
export async function accountBrainSinkFromEnv(
  env = {},
  owner = null,
  { fetchImpl = undefined, execFileImpl = undefined } = {},
) {
  const rawConfig = typeof env.ATUM_MATRIX_BRAIN_CONFIG === 'string' ? env.ATUM_MATRIX_BRAIN_CONFIG.trim() : '';
  const rawCli = typeof env.ATUM_MATRIX_BRAIN_CLI === 'string' ? env.ATUM_MATRIX_BRAIN_CLI.trim() : '';
  const rawUrl = typeof env.ATUM_MATRIX_BRAIN_INGEST_URL === 'string' ? env.ATUM_MATRIX_BRAIN_INGEST_URL.trim() : '';
  const rawToken = typeof env.ATUM_MATRIX_BRAIN_INGEST_TOKEN === 'string' ? env.ATUM_MATRIX_BRAIN_INGEST_TOKEN.trim() : '';
  const rawTokenFile = typeof env.ATUM_MATRIX_BRAIN_INGEST_TOKEN_FILE === 'string' ? env.ATUM_MATRIX_BRAIN_INGEST_TOKEN_FILE.trim() : '';
  const rawExpectedOwner = typeof env.ATUM_MATRIX_BRAIN_INGEST_OWNER === 'string' ? env.ATUM_MATRIX_BRAIN_INGEST_OWNER.trim() : '';

  if (rawConfig) {
    if (!isAbsolute(rawConfig) || (rawCli && !isAbsolute(rawCli))) {
      throw recordError('not_configured');
    }
    if (rawExpectedOwner && (!owner?.principal || rawExpectedOwner !== owner.principal)) {
      throw recordError('owner_not_bound');
    }
    return createCliMatrixSink({
      configPath: rawConfig,
      owner,
      ...(rawCli ? { cliPath: rawCli } : {}),
      ...(execFileImpl ? { execFileImpl } : {}),
    });
  }

  if (!rawUrl && !rawToken && !rawTokenFile && !rawExpectedOwner) {
    return null;
  }
  if (!rawUrl || (!rawToken && !rawTokenFile)) {
    throw recordError('not_configured');
  }
  let parsedUrl;
  try { parsedUrl = new URL(rawUrl); } catch { throw recordError('not_configured'); }
  if ((parsedUrl.protocol !== 'http:' && parsedUrl.protocol !== 'https:')
    || parsedUrl.username || parsedUrl.password) {
    throw recordError('not_configured');
  }
  if (rawExpectedOwner && (!owner?.principal || rawExpectedOwner !== owner.principal)) {
    throw recordError('owner_not_bound');
  }
  const ingestToken = rawTokenFile ? await readPrivateTokenFile(rawTokenFile) : rawToken;
  const { createAccountBrainMatrixSink } = await import('../../apps/shell/src/lib/matrix-collector.ts');
  const baseSink = createAccountBrainMatrixSink({
    baseUrl: rawUrl,
    ingestToken,
    ...(fetchImpl ? { fetch: fetchImpl } : {}),
  });
  return {
    async writeBatch(batch, options) {
      if (owner?.principal && (batch.owner !== owner.principal || batch.accountId !== owner.principal || batch.principalId !== owner.principal)) {
        throw recordError('owner_not_bound');
      }
      return baseSink.writeBatch(batch, options);
    },
  };
}

export async function compose({
  rpc,
  mas,
  homeserverUrl,
  runtime,
  env = {},
  owner = null,
  fetchImpl = undefined,
  execFileImpl = undefined,
  sink: explicitSink = undefined,
}) {
  const { matrixCollectorOperator } = await import('../../apps/shell/src/lib/matrix-collector-operator.ts');
  const sink = explicitSink ?? await accountBrainSinkFromEnv(env, owner, { fetchImpl, execFileImpl });
  if (!sink) throw recordError('not_configured');
  return matrixCollectorOperator({
    rpc,
    mas,
    homeserverUrl,
    runtime,
    ...(fetchImpl ? { fetch: fetchImpl } : {}),
    sink,
  });
}

function createCollectorSession(principal) {
  return {
    service: null,
    rpc: null,
    authority: null,
    runtime: null,
    leasedRuntime: null,
    operator: null,
    operatorKey: null,
    activeLease: null,
    attachRuntime(runtime) {
      this.runtime = runtime;
      this.leasedRuntime = {
        control: {
          read: async (owner) => {
            const lease = this.activeLease;
            if (!lease || owner !== principal) throw recordError('owner_not_bound');
            lease.signal.throwIfAborted();
            const state = await runtime.control.read(owner, { signal: lease.signal });
            if (state?.state !== 'on' || state.revision !== lease.revision) throw recordError('memory_off');
            lease.signal.throwIfAborted();
            return state;
          },
        },
        pool: {
          use: async (requestedPrincipal, work, options = {}) => {
            if (requestedPrincipal !== principal) {
              throw Object.assign(new Error('memory_not_bound'), { code: 'memory_not_bound' });
            }
            if (!this.activeLease) {
              throw Object.assign(new Error('memory_unavailable'), { code: 'memory_unavailable' });
            }
            const effectiveSignal = options.signal
              ? AbortSignal.any([this.activeLease.signal, options.signal])
              : this.activeLease.signal;
            if (effectiveSignal?.aborted) {
              throw Object.assign(new Error('aborted'), { code: 'aborted' });
            }
            return work(this.activeLease.brain, effectiveSignal);
          },
        },
      };
    },
    forgetOperator() {
      this.operator = null;
      this.operatorKey = null;
      this.authority = null;
      this.rpc = null;
    },
    async closeRuntime() {
      const rt = this.runtime;
      this.runtime = null;
      this.leasedRuntime = null;
      this.forgetOperator();
      this.activeLease = null;
      if (rt) await rt.close();
    },
  };
}

/**
 * Execute one bounded collection cycle for the single allowed owner.
 * Reuses warm session resources when called across cycles in `--daemon` mode,
 * while still re-checking canonical owner status and 0259 control state on
 * every cycle and acquiring `runtime.pool.use()` at most once per cycle.
 */
async function runCycle(job, { env, deps, session, signal = undefined, cycleTimeoutMs = DAEMON_DEFAULTS.cycleTimeoutMs }) {
  const timeoutController = new AbortController();
  const timer = setTimeout(() => {
    timeoutController.abort(recordError('aborted'));
  }, cycleTimeoutMs);
  const cycleSignal = signal
    ? AbortSignal.any([signal, timeoutController.signal])
    : timeoutController.signal;

  const checkAborted = () => {
    if (cycleSignal.aborted) throw recordError('aborted');
  };

  try {
    checkAborted();
    if (!session.service) {
      session.service = await (deps.createService ?? createService)(env);
    }
    checkAborted();
    const resolveOwner = deps.resolveOwner ?? resolveOwnerRecord;
    const owner = await resolveOwner(session.service, job.principal, { signal: cycleSignal });
    checkAborted();
    if (!owner || owner.principal !== job.principal) throw recordError('owner_record_unavailable');

    if (!session.runtime) {
      const runtime = await (deps.loadRuntime ?? loadRuntime)(env, {
        signal: cycleSignal,
        ...(deps.execFile ? { execFileImpl: deps.execFile } : {}),
        ...(deps.fetch ? { fetchImpl: deps.fetch } : {}),
      });
      session.attachRuntime(runtime);
    }
    checkAborted();

    const control = await session.runtime.control.read(job.principal, { signal: cycleSignal });
    checkAborted();
    if (control?.owner !== undefined && control.owner !== job.principal) throw recordError('owner_not_bound');
    if (control != null && (!Number.isSafeInteger(control.revision) || control.revision < 1)) {
      throw recordError('memory_unavailable');
    }
    if (control == null || control.state === 'off' || control.state === 'forgotten') {
      session.forgetOperator();
      return { kind: 'memory_off' };
    }
    if (control.state !== 'on') {
      throw recordError('memory_unavailable');
    }
    const operatorKey = JSON.stringify([owner.principal, owner.issuer, owner.masUser, control.revision]);
    if (session.operatorKey !== operatorKey) session.forgetOperator();

    // Single pool.use() acquisition: proves the principal is an existing configured account
    // before any Matrix session or network work, and reuses that same lease inside
    // operator.collectOnce() instead of opening/closing the pool twice per cycle.
    let enteredOperator = false;
    let result;
    try {
      await session.runtime.pool.use(job.principal, async (brain, poolSignal) => {
        if (!session.authority) {
          session.authority = await (deps.matrixConfig ?? matrixConfig)(env);
        }
        if (owner.issuer !== session.authority.issuer) throw recordError('owner_record_unavailable');
        if (!session.rpc) {
          session.rpc = (deps.rpc ?? rpcFromService)(session.service, () => session.activeLease.signal);
        }
        if (!session.operator) {
          session.operator = await (deps.compose ?? compose)({
            rpc: session.rpc,
            mas: session.authority.mas,
            homeserverUrl: session.authority.homeserverUrl,
            runtime: session.leasedRuntime,
            env,
            owner,
            ...(deps.fetch ? { fetchImpl: deps.fetch } : {}),
            ...(deps.execFile ? { execFileImpl: deps.execFile } : {}),
          });
          session.operatorKey = operatorKey;
        }
        enteredOperator = true;
        checkAborted();
        // A warm Postgres entry has one controller for its entire lifetime.
        // Keep request listeners and cancellation scoped to this cycle.
        const leaseSignal = AbortSignal.any([cycleSignal, poolSignal]);
        session.activeLease = { brain, signal: leaseSignal, revision: control.revision };
        try {
          result = await session.operator.collectOnce(owner, { signal: leaseSignal });
        } finally {
          session.activeLease = null;
        }
      }, { signal: cycleSignal });
    } catch (error) {
      if (enteredOperator) throw error;
      if (error?.code === 'owner_record_unavailable' || error?.code === 'not_configured'
        || error?.code === 'owner_not_bound' || error?.code === 'memory_off'
        || error?.code === 'aborted') {
        throw error;
      }
      throw recordError(error?.code === 'memory_not_bound' ? 'owner_not_bound' : 'memory_unavailable');
    }

    checkAborted();
    return { kind: 'collect', result: closedCollectResult(result) };
  } finally {
    clearTimeout(timer);
  }
}

/** Execute the one allowed owner once. The caller owns the runtime close. */
async function executeOnce(job, { env, out, deps }) {
  const session = createCollectorSession(job.principal);
  let exitCode = 0;
  try {
    const cycle = await runCycle(job, {
      env,
      deps,
      session,
      signal: deps.signal,
      cycleTimeoutMs: DAEMON_DEFAULTS.cycleTimeoutMs,
    });
    if (cycle.kind === 'memory_off') {
      // Expected steady state when chat memory is turned off or forgotten: exit cleanly (0)
      // with zero Matrix/MAS/pool work so systemd timers do not spam unit failures every tick.
      out('SKIP memory_off');
    } else {
      out(`COLLECT ${JSON.stringify(cycle.result)}`);
    }
  } catch (error) {
    out(`ERROR ${errorCode(error)}`);
    exitCode = 1;
  } finally {
    try { await session.closeRuntime(); }
    catch { out('ERROR close_failed'); exitCode = 1; }
  }
  return exitCode;
}

/**
 * Long-lived daemon loop for one operator-approved owner record.
 * Reuses warm runtime/pool/HTTP/MAS state across cycles, adapts cadence
 * smoothly across catch-up/active/idle/memory_off/transient-error states,
 * and exits 0 cleanly on SIGTERM/SIGINT (or injected shutdown signal).
 */
async function executeDaemon(job, { env, out, deps, config }) {
  const session = createCollectorSession(job.principal);
  const shutdownController = new AbortController();
  let shutdownReason = 'aborted';

  const triggerShutdown = (reason) => {
    if (shutdownController.signal.aborted) return;
    shutdownReason = reason;
    shutdownController.abort(recordError('aborted'));
  };

  const onExternalAbort = () => triggerShutdown('aborted');
  if (deps.signal) {
    if (deps.signal.aborted) {
      triggerShutdown('aborted');
    } else {
      deps.signal.addEventListener('abort', onExternalAbort, { once: true });
    }
  }

  const installSignalHandlers = deps.installSignalHandlers !== false;
  const onSigterm = () => triggerShutdown('sigterm');
  const onSigint = () => triggerShutdown('sigint');
  if (installSignalHandlers) {
    process.on('SIGTERM', onSigterm);
    process.on('SIGINT', onSigint);
  }

  const sleepFn = deps.sleep ?? abortableSleep;
  let scheduleState = { idleStreak: 0, errorStreak: 0 };
  let cycleNumber = 0;
  let exitCode = 0;

  out(
    `DAEMON start activeIntervalMs=${config.activeIntervalMs}`
    + ` catchupIntervalMs=${config.catchupIntervalMs}`
    + ` idleMaxMs=${config.idleMaxMs}`
    + ` cycleTimeoutMs=${config.cycleTimeoutMs}`,
  );

  try {
    while (!shutdownController.signal.aborted) {
      cycleNumber += 1;
      let nextDelayMs;

      try {
        const cycle = await runCycle(job, {
          env,
          deps,
          session,
          signal: shutdownController.signal,
          cycleTimeoutMs: config.cycleTimeoutMs,
        });
        if (cycle.kind === 'memory_off') {
          const next = nextDaemonSchedule(scheduleState, 'memory_off', config);
          scheduleState = { idleStreak: next.idleStreak, errorStreak: next.errorStreak };
          nextDelayMs = next.delayMs;
          out('SKIP memory_off');
          out(`HEARTBEAT ${JSON.stringify({ cycle: cycleNumber, outcome: 'memory_off', nextDelayMs })}`);
        } else {
          const outcome = classifyCollectOutcome(cycle.result);
          const next = nextDaemonSchedule(scheduleState, outcome, config);
          scheduleState = { idleStreak: next.idleStreak, errorStreak: next.errorStreak };
          nextDelayMs = next.delayMs;
          out(`COLLECT ${JSON.stringify(cycle.result)}`);
          out(`HEARTBEAT ${JSON.stringify({ cycle: cycleNumber, outcome, nextDelayMs })}`);
        }
      } catch (error) {
        if (shutdownController.signal.aborted) {
          break;
        }
        const code = errorCode(error);
        out(`ERROR ${code}`);
        try {
          await session.closeRuntime();
        } catch {
          out('ERROR close_failed');
        }
        const next = nextDaemonSchedule(scheduleState, 'error', config);
        scheduleState = { idleStreak: next.idleStreak, errorStreak: next.errorStreak };
        nextDelayMs = next.delayMs;
        out(`HEARTBEAT ${JSON.stringify({ cycle: cycleNumber, outcome: 'error', error: code, nextDelayMs })}`);
      }

      if (shutdownController.signal.aborted) {
        break;
      }
      try {
        await sleepFn(nextDelayMs, shutdownController.signal);
      } catch (error) {
        if (shutdownController.signal.aborted) break;
        throw error;
      }
    }
  } finally {
    if (deps.signal) {
      deps.signal.removeEventListener('abort', onExternalAbort);
    }
    if (installSignalHandlers) {
      process.off('SIGTERM', onSigterm);
      process.off('SIGINT', onSigint);
    }
    try {
      await session.closeRuntime();
    } catch {
      out('ERROR close_failed');
      exitCode = 1;
    }
    out(`DAEMON stop reason=${shutdownReason}`);
  }
  return exitCode;
}

export async function run({ argv = process.argv.slice(2), env = process.env, out = console.log, deps = {} } = {}) {
  let args;
  try { args = parseArgs(argv); }
  catch { out('ERROR invalid_usage'); return 1; }

  let job;
  try { job = await readJobRecord(args.record); }
  catch (error) { out(`ERROR ${errorCode(error)}`); return 1; }

  if (args.daemon) {
    return executeDaemon(job, { env, out, deps, config: args });
  }
  if (!args.execute) {
    out('PLAN record_valid=true execute=false');
    return 0;
  }
  return executeOnce(job, { env, out, deps });
}

const entry = process.argv[1];
if (entry && import.meta.url === pathToFileURL(entry).href) {
  run().then((code) => { process.exitCode = code; }).catch(() => {
    console.error('ERROR runner_failed');
    process.exitCode = 1;
  });
}
