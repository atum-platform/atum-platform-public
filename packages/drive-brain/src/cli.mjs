// Root-owned per-account JSON: root, brain (or roots array, or multi-source sources array),
// driveBase, binary, port, publicUrl, bootstrapTokenFile, and optional databaseUrlFile (0600
// credential plane), source, exclude, maxFileBytes, maxFiles, maxTotalBytes, batchSize,
// maxElapsedMs, pollIntervalMs, healthPort.
// Subcommands: serve (default), gdrive-sync, gdrive-purge, matrix-ingest, matrix-sync,
// matrix-purge, matrix-control.
// Native `gbrain serve --http` binds `config.port` directly — zero Node MCP reverse proxy.
import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { readPrivateFileAsync, readPrivateFileSync } from './_helpers.mjs';
import {
  DEFAULT_SOURCE,
  DriveBrain,
  GDRIVE_CHECKPOINT_FILE,
  GDRIVE_SOURCE_ID,
  GdriveIndexer,
  MatrixBrainIndexer,
  MatrixControlError,
  MatrixMemoryControl,
  createLoopbackGoogleDriveBroker,
  createShellGoogleDriveBroker,
  loadServiceConfig,
  normalizeSources,
  readReconciliationManifest,
  revokeMatrixOAuthClients,
  validateDatabaseUrl,
} from './index.mjs';
import { normalizeRoots } from './projection.mjs';

const KNOWN_ERROR_CODES = new Set([
  'pinned_binary_required',
  'invalid_database_url',
  'database_url_file_or_env_required',
  'database_url_file_unsafe',
  'invalid_datastore_identity',
  'invalid_brain_source',
  'invalid_brain_sources',
  'duplicate_brain_source',
  'unknown_brain_source',
  'invalid_provenance_class',
  'invalid_source_cadence',
  'provenance_boundary_violation',
  'invalid_google_deep_link',
  'invalid_cli_args',
  'private_https_drive_base_required',
  'brain_root_required',
  'invalid_brain_roots',
  'invalid_index_limits',
  'real_brain_root_required',
  'path_escape_rejected',
  'stage_path_escape_rejected',
  'brain_file_changed_or_too_large',
  'index_must_be_outside_drive',
  'real_index_root_required',
  'gbrain_downgrade',
  'datastore_missing',
  'datastore_unknown',
  'engine_init_failed',
  'engine_config_failed',
  'source_registration_failed',
  'native_import_incomplete',
  'native_import_purged_content',
  'native_import_aborted',
  'native_purge_failed',
  'brain_owner_required',
  'private_server_config_required',
  'https_endpoint_required',
  'native_brain_server_exited',
  'native_brain_server_unready',
  'projector_cleanup_pending',
  'index_already_running',
  'stop_native_server_before_index',
  'stop_native_server_before_purge',
  'brain_source_path_required',
  'config_or_file_missing',
  'invalid_health_port',
  'insufficient_disk_space',
  'gdrive_stage_root_required',
  'gdrive_broker_required',
  'gdrive_broker_loopback_required',
  'gdrive_broker_token_file_unsafe',
  'gdrive_sync_aborted',
  'gdrive_not_configured',
  'gdrive_lock_held',
  'matrix_lock_held',
  'owner_lock_held',
  'google_source_purge_failed',
  'matrix_not_configured',
  'matrix_redaction_purge_failed',
  'matrix_source_purge_failed',
  'matrix_ingest_aborted',
  'memory_off',
  'memory_forgotten',
  'expected_revision_required',
  'invalid_expected_revision',
  'control_unavailable',
  'stale_control_revision',
  'account_mismatch',
  'invalid_principal',
]);

export function parseCliArgs(argv = []) {
  const args = Array.isArray(argv) ? [...argv] : [];
  let command = 'serve';
  if (
    args[0] === 'gdrive-sync'
    || args[0] === 'gdrive-purge'
    || args[0] === 'matrix-ingest'
    || args[0] === 'matrix-sync'
    || args[0] === 'matrix-purge'
    || args[0] === 'matrix-control'
  ) {
    command = args.shift();
  }
  let configPath = null;
  let action = null;
  let batchFile = null;
  const sourcesFiles = [];
  const sourceJsonItems = [];

  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if (arg === '--sources-file' || arg === '--sources-config') {
      const value = args[i + 1];
      if (!value || value.startsWith('--')) throw Error('invalid_cli_args');
      sourcesFiles.push(value);
      i += 1;
      continue;
    }
    if (arg === '--source-json') {
      const value = args[i + 1];
      if (!value) throw Error('invalid_cli_args');
      sourceJsonItems.push(value);
      i += 1;
      continue;
    }
    if (arg === '--action' && command === 'matrix-control') {
      const value = args[i + 1];
      if (!value || !['status', 'on', 'off', 'forget'].includes(value)) throw Error('invalid_cli_args');
      action = value;
      i += 1;
      continue;
    }
    if (arg === '--batch-file' && (command === 'matrix-ingest' || command === 'matrix-sync')) {
      const value = args[i + 1];
      if (!value || value.startsWith('--')) throw Error('invalid_cli_args');
      batchFile = value;
      i += 1;
      continue;
    }
    if (arg.startsWith('--')) throw Error('invalid_cli_args');
    if (!configPath) configPath = arg;
    else throw Error('invalid_cli_args');
  }

  if (!configPath) throw Error('config_or_file_missing');

  return {
    command,
    configPath,
    sourcesFiles,
    sourceJsonItems,
    ...(action ? { action } : {}),
    ...(batchFile ? { batchFile } : {}),
  };
}

function parseSourcesPayload(raw) {
  if (Array.isArray(raw)) return raw;
  if (raw && typeof raw === 'object' && Array.isArray(raw.sources)) return raw.sources;
  if (raw && typeof raw === 'object' && typeof raw.id === 'string') return [raw];
  throw Error('invalid_brain_sources');
}

export async function loadCliServiceConfig(argv = []) {
  const { configPath, sourcesFiles, sourceJsonItems } = parseCliArgs(argv);
  const config = await loadServiceConfig(configPath);
  const extraSources = [];

  for (const filePath of sourcesFiles) {
    const parsed = JSON.parse(await readFile(filePath, 'utf8'));
    extraSources.push(...parseSourcesPayload(parsed));
  }
  for (const rawJson of sourceJsonItems) {
    const parsed = JSON.parse(rawJson);
    extraSources.push(...parseSourcesPayload(parsed));
  }

  if (extraSources.length > 0) {
    let combined;
    if (Array.isArray(config.sources)) {
      combined = [...config.sources, ...extraSources];
    } else if (config.brain !== undefined || config.roots !== undefined) {
      const baseRoots = normalizeRoots({ brain: config.brain ?? null, roots: config.roots ?? null })
        .map(({ name, path, optional }) => ({ name, path, optional }));
      combined = [
        {
          id: config.source ?? DEFAULT_SOURCE,
          roots: baseRoots,
          provenanceClass: 'native',
          deleteMissing: Boolean(config.deleteMissing),
          ...(config.driveBase !== undefined ? { driveBase: config.driveBase } : {}),
        },
        ...extraSources,
      ];
    } else {
      combined = extraSources;
    }
    normalizeSources({
      sources: combined,
      driveBase: config.driveBase,
      exclude: config.exclude ?? [],
      defaultSource: DEFAULT_SOURCE,
    });
    config.sources = combined;
  }

  return config;
}

export function safeErrorCode(error) {
  const message = typeof error?.message === 'string' ? error.message : '';
  if (KNOWN_ERROR_CODES.has(message)) return message;
  if (typeof error?.code === 'string' && KNOWN_ERROR_CODES.has(error.code)) return error.code;
  if (/another local brain/i.test(message)) return 'owner_lock_held';
  if (error?.code === 'ENOENT') return 'config_or_file_missing';
  if (error?.code === 'EACCES' || error?.code === 'EPERM') return 'permission_denied';
  if (error instanceof SyntaxError) return 'invalid_json';
  return 'unexpected_error';
}

export function formatStructuredLog(event, { code = null, mode = 'unknown', extra = {} } = {}) {
  return JSON.stringify({ event, ...(code ? { code } : {}), mode, ...extra });
}

export async function startHealthServer({ healthPort, getStatus }) {
  if (!Number.isInteger(healthPort) || (healthPort !== 0 && (healthPort < 1024 || healthPort > 65535))) {
    throw Error('invalid_health_port');
  }
  const server = createServer(async (req, res) => {
    const pathname = (req.url ?? '').split('?')[0];
    if (req.method !== 'GET' || pathname !== '/healthz') {
      res.writeHead(404, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ok: false, error: 'not_found' }) + '\n');
      return;
    }
    try {
      const status = await getStatus();
      res.writeHead(status.ok ? 200 : 503, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify(status) + '\n');
    } catch (error) {
      res.writeHead(503, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ok: false, error: safeErrorCode(error) }) + '\n');
    }
  });
  await new Promise((resolveListen, rejectListen) => {
    server.once('error', rejectListen);
    server.listen(healthPort, '127.0.0.1', () => {
      server.removeListener('error', rejectListen);
      resolveListen();
    });
  });
  return {
    server,
    port: server.address().port,
    close: () => new Promise(resolveClose => server.close(() => resolveClose())),
  };
}

export async function runDriveBrainService(config, {
  signal = undefined,
  logError = line => console.error(line),
  pinPath = undefined,
  readyTimeoutMs = 30_000,
  onHealthListening,
} = {}) {
  const brain = new DriveBrain({ ...config, ...(pinPath ? { pinPath } : {}) });
  const defaultPollMs = brain.mode === 'postgres' ? 60_000 : 300_000;
  const pollIntervalMs = Number.isInteger(config.pollIntervalMs) && config.pollIntervalMs >= 50
    ? config.pollIntervalMs
    : defaultPollMs;

  const gdriveManagedSourceId = config?.gdrive && typeof config.gdrive === 'object' && !Array.isArray(config.gdrive)
    ? (typeof config.gdrive.sourceId === 'string' && config.gdrive.sourceId ? config.gdrive.sourceId : GDRIVE_SOURCE_ID)
    : null;

  const sourceStates = brain.sources.map(src => ({
    src,
    id: src.id,
    provenanceClass: src.provenanceClass,
    externallyManaged: Boolean(
      gdriveManagedSourceId && src.id === gdriveManagedSourceId && src.provenanceClass === 'google',
    ),
    cadenceMs: src.cadenceMs ?? pollIntervalMs,
    nextDueAt: 0,
    datastoreVerified: false,
    lastIndexError: null,
    indexingNow: false,
    verifyInFlight: null,
    pollInFlight: null,
    sleepAbort: null,
    isPrimary: src.id === brain.source,
  }));
  const primaryState = sourceStates.find(s => s.isPrimary) ?? sourceStates[0];

  let ready = false;
  let wasUnhealthy = false;
  let pollSleepAbort = null;
  let health = null;

  const abort = new AbortController();
  const onExternalAbort = () => abort.abort();
  if (signal) {
    if (signal.aborted) abort.abort();
    else signal.addEventListener('abort', onExternalAbort, { once: true });
  }

  const wakeSource = (state) => { state.sleepAbort?.abort(); };
  const wakeAllSources = () => { for (const state of sourceStates) wakeSource(state); };
  const wakePoll = () => {
    pollSleepAbort?.abort();
    wakeSource(primaryState);
  };

  const verifyLiveOnce = async (state, snapshot = null) => {
    if (state.verifyInFlight) return state.verifyInFlight;
    state.verifyInFlight = (async () => {
      try {
        const ok = await brain.verifyDatastoreState(snapshot, { signal: abort.signal, sourceId: state.id });
        if (ok) {
          state.datastoreVerified = true;
          if (state.isPrimary) wasUnhealthy = false;
        } else {
          state.datastoreVerified = false;
        }
        return ok;
      } catch (error) {
        state.datastoreVerified = false;
        if (abort.signal.aborted && error?.message === 'native_import_aborted') return false;
        throw error;
      } finally {
        state.verifyInFlight = null;
      }
    })();
    return state.verifyInFlight;
  };

  const pollSourceOnce = async (state, { allowStartupThrow = false } = {}) => {
    if (state.externallyManaged) return;
    if (state.pollInFlight) return state.pollInFlight;
    state.pollInFlight = (async () => {
      try {
        if (abort.signal.aborted) return;
        const snapshot = await brain.snapshot({ signal: abort.signal, sourceId: state.id });
        if (abort.signal.aborted) return;

        let needsIndex = await brain.changed(snapshot, { sourceId: state.id });
        if (!needsIndex && (!state.datastoreVerified || brain.mode === 'postgres')) {
          if (brain.mode === 'pglite' && brain.child) {
            ready = false;
            await brain.stop();
          }
          const liveOk = await verifyLiveOnce(state, snapshot);
          if (!liveOk) needsIndex = true;
        }

        if (needsIndex) {
          if (brain.mode === 'pglite' && brain.child) {
            ready = false;
            await brain.stop();
          }
          state.indexingNow = true;
          try {
            await brain.index(snapshot, { signal: abort.signal, sourceId: state.id });
            state.datastoreVerified = true;
            if (state.isPrimary) wasUnhealthy = false;
            state.lastIndexError = null;
          } finally {
            state.indexingNow = false;
          }
        } else {
          state.lastIndexError = null;
        }
      } catch (error) {
        if (abort.signal.aborted && error?.message === 'native_import_aborted') return;
        state.lastIndexError = safeErrorCode(error);
        logError(formatStructuredLog('drive_brain_index_failed', {
          code: state.lastIndexError,
          mode: brain.mode,
          extra: {
            source: state.id,
            provenanceClass: state.provenanceClass,
            freshnessAdvanced: false,
          },
        }));
        if (allowStartupThrow && state.isPrimary && !brain.child) {
          const hasReady = await brain.hasMatchingReceipt(state.id).catch(() => false);
          if (!state.datastoreVerified || !hasReady) throw error;
        }
      } finally {
        state.nextDueAt = Date.now() + state.cadenceMs;
        state.pollInFlight = null;
      }
    })();
    return state.pollInFlight;
  };

  const readExternalGdriveHealth = async (state) => {
    const manifest = await readReconciliationManifest(join(brain.paths.root, 'sources', state.id));
    const gdriveStateDir = config?.gdrive?.stateDir ?? join(brain.paths.root, 'gdrive-state');
    let checkpoint = null;
    try {
      checkpoint = JSON.parse(await readFile(join(gdriveStateDir, GDRIVE_CHECKPOINT_FILE), 'utf8'));
    } catch {
      checkpoint = null;
    }
    const checkpointState = typeof checkpoint?.state === 'string' ? checkpoint.state : null;
    const manifestMatched = Boolean(manifest && manifest.datastoreId === brain.datastoreId);
    let indexed = false;
    let complete = false;
    let partial = false;
    if (checkpointState === 'empty') {
      indexed = true;
      complete = true;
    } else if (checkpointState === 'ok') {
      indexed = manifestMatched;
      complete = manifestMatched;
    } else if (checkpointState === 'partial') {
      indexed = manifestMatched;
      partial = manifestMatched;
    }
    const indexedAt = checkpoint?.updatedAt ?? null;
    return {
      provenanceClass: state.provenanceClass,
      deleteMissing: state.src.deleteMissing,
      cadenceMs: state.cadenceMs,
      externallyManaged: true,
      indexed,
      complete,
      partial,
      ...(checkpointState ? { state: checkpointState } : {}),
      ...(indexedAt ? { indexedAt } : {}),
      ...(partial && checkpoint?.truncatedReason ? { truncatedReason: checkpoint.truncatedReason } : {}),
    };
  };

  const buildSourcesHealth = async () => {
    const out = {};
    for (const state of sourceStates) {
      if (state.externallyManaged) {
        try {
          out[state.id] = await readExternalGdriveHealth(state);
        } catch (error) {
          out[state.id] = {
            provenanceClass: state.provenanceClass,
            deleteMissing: state.src.deleteMissing,
            cadenceMs: state.cadenceMs,
            externallyManaged: true,
            indexed: false,
            complete: false,
            partial: false,
            lastIndexError: safeErrorCode(error),
          };
        }
        continue;
      }
      try {
        const receipt = await brain.readReceipt(state.id);
        const indexed = Boolean(state.datastoreVerified && await brain.hasMatchingReceipt(state.id));
        out[state.id] = {
          provenanceClass: state.provenanceClass,
          deleteMissing: state.src.deleteMissing,
          cadenceMs: state.cadenceMs,
          indexed,
          complete: Boolean(receipt?.complete),
          partial: Boolean(receipt?.partial),
          ...(receipt?.indexedAt ? { indexedAt: receipt.indexedAt } : {}),
          ...(receipt?.truncatedReason ? { truncatedReason: receipt.truncatedReason } : {}),
          ...(state.lastIndexError ? { lastIndexError: state.lastIndexError } : {}),
        };
      } catch (error) {
        out[state.id] = {
          provenanceClass: state.provenanceClass,
          deleteMissing: state.src.deleteMissing,
          cadenceMs: state.cadenceMs,
          indexed: false,
          complete: false,
          partial: false,
          lastIndexError: state.lastIndexError ?? safeErrorCode(error),
        };
      }
    }
    return out;
  };

  const startNativeListener = async () => {
    const bootstrapToken = (await readFile(config.bootstrapTokenFile, 'utf8')).trim();
    brain.start({ ...config, bootstrapToken });
    await brain.waitForReady({ timeoutMs: readyTimeoutMs, signal: abort.signal });
    ready = true;
  };

  try {
    await brain.open();
    // Provision native `notes` source on startup so host-only native note-write OAuth registration succeeds.
    await brain.ensureNotesSource({ signal: abort.signal });

    if (config.healthPort !== undefined && config.healthPort !== null) {
      health = await startHealthServer({
        healthPort: config.healthPort,
        getStatus: async () => {
          const alive = ready && await brain.checkHealth({ timeoutMs: 1_500 });
          if (ready && !alive) {
            wasUnhealthy = true;
            for (const state of sourceStates) state.datastoreVerified = false;
          } else if (alive && !primaryState.externallyManaged && !primaryState.indexingNow
            && brain.mode === 'postgres') {
            try {
              const verified = await verifyLiveOnce(primaryState);
              if (!verified) {
                wasUnhealthy = false;
                primaryState.nextDueAt = 0;
                wakePoll();
              }
            } catch {
              wasUnhealthy = true;
              primaryState.datastoreVerified = false;
            }
          } else if (alive && !primaryState.externallyManaged && wasUnhealthy && brain.mode === 'pglite') {
            wasUnhealthy = false;
            primaryState.nextDueAt = 0;
            wakePoll();
          }
          let indexed;
          let ok;
          if (primaryState.externallyManaged) {
            const ext = await readExternalGdriveHealth(primaryState).catch(() => ({ indexed: false }));
            indexed = Boolean(ext.indexed);
            ok = Boolean(alive);
          } else {
            indexed = primaryState.datastoreVerified && await brain.hasMatchingReceipt(primaryState.id);
            ok = Boolean(alive && indexed);
          }
          return {
            ok,
            mode: brain.mode,
            ready: Boolean(alive),
            indexed,
            ...(primaryState.lastIndexError ? { lastIndexError: primaryState.lastIndexError } : {}),
            ...(ok ? {} : {
              error: !alive ? 'native_brain_server_unready' : 'initial_index_pending',
            }),
            ...(brain.isMultiSource || primaryState.externallyManaged ? { sources: await buildSourcesHealth() } : {}),
          };
        },
      });
      onHealthListening?.(health.server.address());
    }

    if (brain.mode === 'postgres') {
      // Fast synchronous Brain/Work projects/ projector cleanup before native `gbrain serve --http`
      // binds `config.port` directly. Zero HTTP proxy, zero full-corpus startup delay.
      if (!abort.signal.aborted) {
        const sweep = await brain.sweepWorkProjects({ signal: abort.signal });
        if (Object.values(sweep).some(result => result.pending > 0)) throw Error('projector_cleanup_pending');
      }
      if (!abort.signal.aborted) {
        await pollSourceOnce(primaryState, { allowStartupThrow: true });
      }
      if (!abort.signal.aborted) {
        await startNativeListener();
      }

      if (!abort.signal.aborted) {
        const runPostgresSourceLoop = async (state) => {
          while (!abort.signal.aborted) {
            if (!wasUnhealthy && Date.now() >= state.nextDueAt) {
              await pollSourceOnce(state, { allowStartupThrow: false });
            }
            if (abort.signal.aborted) break;
            const sleepMs = wasUnhealthy
              ? Math.max(25, Math.min(state.cadenceMs, pollIntervalMs))
              : Math.max(25, state.nextDueAt - Date.now());
            state.sleepAbort = new AbortController();
            const sleepSignal = AbortSignal.any([abort.signal, state.sleepAbort.signal]);
            await delay(sleepMs, 'interval', { signal: sleepSignal }).catch(() => 'wake');
            state.sleepAbort = null;
          }
        };

        const sourceLoops = sourceStates
          .filter(state => !state.externallyManaged)
          .map(state => runPostgresSourceLoop(state));
        try {
          while (!abort.signal.aborted) {
            if (ready && brain.child) {
              const alive = await brain.checkHealth({ timeoutMs: 1_500 });
              if (!alive) {
                wasUnhealthy = true;
                for (const state of sourceStates) state.datastoreVerified = false;
              } else if (wasUnhealthy) {
                wasUnhealthy = false;
                for (const state of sourceStates) {
                  state.datastoreVerified = false;
                  state.nextDueAt = 0;
                  wakeSource(state);
                }
              }
            }
            if (abort.signal.aborted) break;
            pollSleepAbort = new AbortController();
            const sleepSignal = AbortSignal.any([abort.signal, pollSleepAbort.signal]);
            const outcome = await Promise.race([
              delay(Math.max(25, pollIntervalMs), 'interval', { signal: sleepSignal }).catch(() => (abort.signal.aborted ? 'stop' : 'wake')),
              brain.exited.then(() => 'exit'),
            ]);
            pollSleepAbort = null;
            if (outcome === 'exit' && !abort.signal.aborted) {
              ready = false;
              throw Error('native_brain_server_exited');
            }
          }
        } finally {
          abort.abort();
          wakeAllSources();
          await Promise.allSettled(sourceLoops);
        }
      }
    } else {
      // Legacy PGLite fixture mode: single-writer datastore serializes indexing and serve --http.
      while (!abort.signal.aborted) {
        if (ready && brain.child) {
          const alive = await brain.checkHealth({ timeoutMs: 1_500 });
          if (!alive) {
            wasUnhealthy = true;
            for (const state of sourceStates) state.datastoreVerified = false;
          } else if (wasUnhealthy) {
            wasUnhealthy = false;
            for (const state of sourceStates) {
              state.datastoreVerified = false;
              state.nextDueAt = 0;
            }
          }
        }

        if (!ready || !wasUnhealthy) {
          for (const state of sourceStates) {
            if (state.externallyManaged) continue;
            if (abort.signal.aborted) break;
            if (Date.now() < state.nextDueAt) continue;
            await pollSourceOnce(state, { allowStartupThrow: state.isPrimary && !brain.child });
          }
        }

        if (abort.signal.aborted) break;

        if (!brain.child) {
          await startNativeListener();
        }

        if (abort.signal.aborted) break;

        const nowMs = Date.now();
        let sleepMs = pollIntervalMs;
        if (!wasUnhealthy) {
          const polled = sourceStates.filter(s => !s.externallyManaged);
          const minRemaining = polled.length > 0
            ? Math.min(...polled.map(s => Math.max(0, s.nextDueAt - nowMs)))
            : pollIntervalMs;
          sleepMs = Math.max(25, minRemaining);
        }

        pollSleepAbort = new AbortController();
        const sleepSignal = AbortSignal.any([abort.signal, pollSleepAbort.signal]);
        const waiters = [delay(sleepMs, 'interval', { signal: sleepSignal }).catch(() => (abort.signal.aborted ? 'stop' : 'wake'))];
        if (brain.exited) waiters.push(brain.exited.then(() => 'exit'));
        const outcome = await Promise.race(waiters);
        pollSleepAbort = null;
        if (outcome === 'exit' && !abort.signal.aborted) {
          ready = false;
          throw Error('native_brain_server_exited');
        }
      }
    }
  } catch (error) {
    logError(formatStructuredLog('drive_brain_service_failed', {
      code: safeErrorCode(error),
      mode: brain.mode,
    }));
    throw error;
  } finally {
    ready = false;
    abort.abort();
    if (signal) signal.removeEventListener('abort', onExternalAbort);
    await Promise.allSettled(sourceStates.map(state => state.pollInFlight));
    await health?.close();
    await brain.close();
  }
}

export async function runGdriveCliCommand(command, config, {
  signal = undefined,
  pinPath = undefined,
  broker = undefined,
  fetchImpl = undefined,
  statfsImpl = undefined,
  now = undefined,
  writeOut = line => process.stdout.write(line),
} = {}) {
  const gdriveCfg = config?.gdrive;
  if (!gdriveCfg || typeof gdriveCfg !== 'object' || Array.isArray(gdriveCfg)) {
    throw Error('gdrive_not_configured');
  }
  const brain = new DriveBrain({ ...config, ...(pinPath ? { pinPath } : {}) });
  try {
    await brain.open({ lockRole: 'gdrive' });
    let effectiveBroker = broker;
    if (!effectiveBroker) {
      if (command === 'gdrive-purge') {
        effectiveBroker = {
          mintToken: async () => ({ ok: false, denied: true, reason: 'manual_purge' }),
          checkRevision: async () => ({ ok: false, denied: true, reason: 'manual_purge' }),
        };
      } else if (gdriveCfg.brokerProxyUrl || gdriveCfg.brokerTokenFile || gdriveCfg.brokerToken) {
        const brokerToken = gdriveCfg.brokerTokenFile
          ? readPrivateTokenFile(gdriveCfg.brokerTokenFile, 'gdrive_broker_token_file_unsafe')
          : (process.env.ATUM_GDRIVE_BROKER_TOKEN ?? gdriveCfg.brokerToken ?? '');
        if (!gdriveCfg.brokerProxyUrl || !brokerToken || !gdriveCfg.owner) {
          throw Error('gdrive_broker_required');
        }
        effectiveBroker = createLoopbackGoogleDriveBroker({
          baseUrl: gdriveCfg.brokerProxyUrl,
          owner: gdriveCfg.owner,
          token: brokerToken,
          ...(fetchImpl ? { fetchImpl } : {}),
        });
      } else {
        const hostSecret = gdriveCfg.hostSecretFile
          ? (await readFile(gdriveCfg.hostSecretFile, 'utf8')).trim()
          : (process.env.ATUM_GDRIVE_HOST_SECRET ?? gdriveCfg.hostSecret ?? '');
        const runtimeCredential = gdriveCfg.runtimeCredentialFile
          ? (await readFile(gdriveCfg.runtimeCredentialFile, 'utf8')).trim()
          : (process.env.ATUM_GDRIVE_RUNTIME_CREDENTIAL ?? gdriveCfg.runtimeCredential ?? '');
        if (!gdriveCfg.brokerBaseUrl || !hostSecret || !runtimeCredential) {
          throw Error('gdrive_broker_required');
        }
        effectiveBroker = createShellGoogleDriveBroker({
          baseUrl: gdriveCfg.brokerBaseUrl,
          hostSecret,
          computer: gdriveCfg.computer ?? '',
          incarnation: gdriveCfg.incarnation ?? '',
          runtimeCredential,
          owner: gdriveCfg.owner ?? '',
          agent: gdriveCfg.agent ?? '',
          generation: gdriveCfg.generation ?? 1,
          processCredentialId: gdriveCfg.processCredentialId ?? '',
          ...(fetchImpl ? { fetchImpl } : {}),
        });
      }
    }
    const protectedPaths = await brain.getProtectedNativePaths();
    const indexer = new GdriveIndexer({
      stageRoot: gdriveCfg.stageRoot ?? join(brain.paths.root, 'gdrive-stage'),
      stateDir: gdriveCfg.stateDir ?? join(brain.paths.root, 'gdrive-state'),
      nativeDriveRoot: config.driveRoot ?? brain.driveRoot
        ?? (brain.primarySource?.provenanceClass === 'native' ? dirname(brain.brain) : null),
      protectedPaths,
      broker: effectiveBroker,
      gbrain: brain,
      ...(gdriveCfg.sourceId ? { sourceId: gdriveCfg.sourceId } : {}),
      ...(Array.isArray(gdriveCfg.purgeSourceIds) ? { purgeSourceIds: gdriveCfg.purgeSourceIds } : {}),
      ...(gdriveCfg.rootFolderId ? { rootFolderId: gdriveCfg.rootFolderId } : {}),
      ...(gdriveCfg.rootName ? { rootName: gdriveCfg.rootName } : {}),
      ...(gdriveCfg.driveApiBase ? { driveApiBase: gdriveCfg.driveApiBase } : {}),
      ...(gdriveCfg.maxFileBytes !== undefined ? { maxFileBytes: gdriveCfg.maxFileBytes } : {}),
      ...(gdriveCfg.maxTotalBytes !== undefined ? { maxTotalBytes: gdriveCfg.maxTotalBytes } : {}),
      ...(gdriveCfg.maxFiles !== undefined ? { maxFiles: gdriveCfg.maxFiles } : {}),
      ...(gdriveCfg.maxElapsedMs !== undefined ? { maxElapsedMs: gdriveCfg.maxElapsedMs } : {}),
      ...(gdriveCfg.minFreeBytes !== undefined ? { minFreeBytes: gdriveCfg.minFreeBytes } : {}),
      ...(gdriveCfg.minFreeRatio !== undefined ? { minFreeRatio: gdriveCfg.minFreeRatio } : {}),
      ...(fetchImpl ? { fetchImpl } : {}),
      ...(statfsImpl ? { statfsImpl } : {}),
      ...(now ? { now } : {}),
    });
    const result = command === 'gdrive-purge'
      ? await indexer.purge({ reason: 'manual_purge', signal })
      : await indexer.sync({ signal });
    writeOut(JSON.stringify({
      event: command === 'gdrive-purge' ? 'drive_brain_gdrive_purged' : 'drive_brain_gdrive_synced',
      mode: brain.mode,
      state: result.state,
      ...(result.connectionRevision !== undefined ? { connectionRevision: result.connectionRevision } : {}),
      ...(result.counts ? { counts: result.counts } : {}),
      ...(result.purged !== undefined ? { purged: result.purged } : {}),
      ...(result.purgeFailed !== undefined ? { purgeFailed: result.purgeFailed } : {}),
      ...(result.purgedAt ? { purgedAt: result.purgedAt } : {}),
      ...(result.truncatedReason ? { truncatedReason: result.truncatedReason } : {}),
      ...(result.reason ? { reason: result.reason } : {}),
    }) + '\n');
    if (result?.purgeFailed === true) {
      const code = typeof result.reason === 'string' && KNOWN_ERROR_CODES.has(result.reason)
        ? result.reason
        : 'google_source_purge_failed';
      const err = Error(code);
      err.code = code;
      err.result = result;
      throw err;
    }
    return result;
  } finally {
    await brain.close();
  }
}

function readPrivateControlUrlFile(filePath) {
  return validateDatabaseUrl(readPrivateFileSync(filePath, 'database_url_file_unsafe'), { allowSocket: false });
}

function resolveMatrixControlDatabaseUrl(matrixCfg, injectedControl) {
  if (injectedControl) return null;
  if (matrixCfg.controlDatabaseUrl !== undefined) {
    throw Error('database_url_file_or_env_required');
  }
  if (typeof matrixCfg.controlDatabaseUrlFile === 'string' && matrixCfg.controlDatabaseUrlFile) {
    return readPrivateControlUrlFile(matrixCfg.controlDatabaseUrlFile);
  }
  if (process.env.ATUM_BRAIN_CONTROL_DATABASE_URL) {
    return validateDatabaseUrl(process.env.ATUM_BRAIN_CONTROL_DATABASE_URL.trim(), { allowSocket: false });
  }
  return null;
}

function readPrivateTokenFile(filePath, errorCode = 'database_url_file_unsafe') {
  return readPrivateFileSync(filePath, errorCode);
}

// Concurrent PG17 Matrix CLI commands (`matrix-ingest`, `matrix-sync`, `matrix-purge`, `matrix-control`)
// acquire `matrix.lock` via flock (mirroring `gdrive-sync` / `gdrive-purge` on `gdrive.lock`) so
// collectors & host cron never contend on owner.lock and never require an HTTP proxy gate.
export async function runMatrixCliCommand(command, config, {
  signal = undefined,
  pinPath = undefined,
  control = undefined,
  action = 'status',
  batchFile = null,
  items = null,
  batch = null,
  adminBaseUrl = null,
  fetchImpl = fetch,
  now = undefined,
  syncDir = undefined,
  writeOut = line => process.stdout.write(line),
} = {}) {
  const matrixCfg = config?.matrix;
  if (command === 'matrix-ingest' && matrixCfg?.enabled === false) throw Error('matrix_not_configured');
  if (!matrixCfg || typeof matrixCfg !== 'object' || Array.isArray(matrixCfg) || !matrixCfg.owner) {
    throw Error('matrix_not_configured');
  }

  let batchPayload = null;
  if (command === 'matrix-ingest' || command === 'matrix-sync') {
    if (batch && typeof batch === 'object' && !Array.isArray(batch)) {
      batchPayload = batch;
    } else if (batchFile) {
      const raw = command === 'matrix-ingest'
        ? await readPrivateFileAsync(batchFile, {
          maxBytes: 16 * 1024 * 1024,
          requireNonEmpty: true,
          errorFactory: () => Error('invalid_cli_args'),
        })
        : await readFile(batchFile, 'utf8');
      const parsed = JSON.parse(raw);
      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed) || !Array.isArray(parsed.items)) {
        throw new MatrixControlError('account_mismatch');
      }
      batchPayload = parsed;
    } else if (Array.isArray(items)) {
      batchPayload = { owner: matrixCfg.owner, accountId: matrixCfg.owner, principalId: matrixCfg.owner, items };
    } else {
      batchPayload = { owner: matrixCfg.owner, accountId: matrixCfg.owner, principalId: matrixCfg.owner, items: [] };
    }
    if (command === 'matrix-ingest') {
      if (!Array.isArray(batchPayload.items) || batchPayload.items.some(item => !item || typeof item !== 'object' || Array.isArray(item))) {
        throw Error('invalid_cli_args');
      }
      if (batchPayload.expectedRevision == null) throw Error('expected_revision_required');
      if (!Number.isSafeInteger(batchPayload.expectedRevision) || batchPayload.expectedRevision < 1) {
        throw Error('invalid_expected_revision');
      }
    }
    const claimed = [batchPayload.owner, batchPayload.accountId, batchPayload.principalId].filter(v => v !== undefined && v !== null);
    if (claimed.length === 0 || claimed.some(v => v !== matrixCfg.owner)) {
      throw new MatrixControlError('account_mismatch');
    }
  }

  const brain = new DriveBrain({ ...config, ...(pinPath ? { pinPath } : {}) });
  let matrixControl = null;
  try {
    await brain.open({ lockRole: 'matrix' });
    const gdriveStageRoot = config?.gdrive?.stageRoot ?? null;
    const protectedPaths = await brain.getProtectedPathsForMatrix({ gdriveStageRoot });
    const stageRoot = matrixCfg.stageRoot ?? join(brain.paths.root, 'matrix-stage');
    const stateDir = matrixCfg.stateDir ?? join(brain.paths.root, 'matrix-state');
    const controlDatabaseUrl = resolveMatrixControlDatabaseUrl({
      ...matrixCfg, controlDatabaseUrlFile: matrixCfg.controlDatabaseUrlFile ?? config.matrixControlDbUrlFile,
    }, control);

    const resolveAdminRevoke = async ({ signal: revokeSignal } = {}) => {
      const targetUrl = adminBaseUrl
        ?? matrixCfg.adminBaseUrl
        ?? (Number.isInteger(config?.port) ? `http://127.0.0.1:${config.port}` : null);
      if (!targetUrl || !config?.bootstrapTokenFile) throw new MatrixControlError('control_unavailable');
      const bootstrapToken = (await readFile(config.bootstrapTokenFile, 'utf8')).trim();
      return revokeMatrixOAuthClients({
        baseUrl: targetUrl,
        bootstrapToken,
        fetchImpl,
        signal: revokeSignal,
      });
    };

    let indexer = null;
    matrixControl = new MatrixMemoryControl({
      owner: matrixCfg.owner,
      stateDir,
      nativeDriveRoot: config.driveRoot ?? brain.driveRoot ?? dirname(brain.brain),
      protectedPaths,
      ...(control ? { control } : (controlDatabaseUrl ? { databaseUrl: controlDatabaseUrl } : {})),
      ...(matrixCfg.refreshTimeoutMs !== undefined ? { refreshTimeoutMs: matrixCfg.refreshTimeoutMs } : {}),
      ...(matrixCfg.queryTimeoutMs !== undefined ? { queryTimeoutMs: matrixCfg.queryTimeoutMs } : {}),
      ...(now ? { now } : {}),
      ...(syncDir ? { syncDir } : {}),
      onRevokeClient: ({ signal: revokeSignal }) => resolveAdminRevoke({ signal: revokeSignal }),
      onForget: async ({ signal: forgetSignal }) => {
        await indexer.purge({ reason: 'forgotten', signal: forgetSignal });
      },
    });
    indexer = new MatrixBrainIndexer({
      owner: matrixCfg.owner,
      stageRoot,
      stateDir,
      nativeDriveRoot: config.driveRoot ?? brain.driveRoot ?? dirname(brain.brain),
      gdriveStageRoot,
      protectedPaths,
      control: matrixControl,
      gbrain: brain,
      ...(matrixCfg.optedOutRooms ? { optedOutRooms: matrixCfg.optedOutRooms } : {}),
      ...(matrixCfg.windowMaxMessages !== undefined ? { windowMaxMessages: matrixCfg.windowMaxMessages } : {}),
      ...(now ? { now } : {}),
      ...(syncDir ? { syncDir } : {}),
    });

    if (command === 'matrix-purge') {
      const revoked = await resolveAdminRevoke({ signal }).then(() => true, () => false);
      const purged = await indexer.purge({ reason: 'manual_purge', signal });
      if (!revoked) throw new MatrixControlError('control_unavailable', 'admin_revoke_failed');
      writeOut(JSON.stringify({
        event: 'drive_brain_matrix_purged',
        mode: brain.mode,
        owner: purged.owner,
        sourceId: purged.sourceId,
        purged: purged.purged,
        purgedAt: purged.purgedAt,
      }) + '\n');
      return purged;
    }

    await matrixControl.open({ signal });

    if (command === 'matrix-control') {
      const state = action && action !== 'status'
        ? await matrixControl.setState(action, { signal })
        : matrixControl.getState();
      const payload = {
        event: 'drive_brain_matrix_control',
        mode: brain.mode,
        action: action || 'status',
        owner: state.owner,
        state: state.state,
        revision: state.revision,
        terminalForgotten: state.terminalForgotten,
        purgedAt: state.purgedAt,
        grantedSources: matrixControl.getGrantedSources(brain.sources.map(s => s.id)),
      };
      writeOut(JSON.stringify(payload) + '\n');
      return payload;
    }

    const result = await indexer.applyBatch(batchPayload, {
      requireExplicitOwner: true,
      verifyFresh: true,
      expectedRevision: batchPayload.expectedRevision ?? null,
      signal,
    });
    writeOut(JSON.stringify({
      event: 'drive_brain_matrix_synced',
      mode: brain.mode,
      owner: result.owner,
      sourceId: result.sourceId,
      revision: result.revision,
      counts: result.counts,
      activePages: result.activePages,
      redactedSlugs: result.redactedSlugs,
      removedSlugs: result.removedSlugs,
      ...(typeof result.purgeVerified === 'boolean' ? { purgeVerified: result.purgeVerified } : {}),
      ...(Number.isSafeInteger(result.sinkEpoch) ? { sinkEpoch: result.sinkEpoch } : {}),
      ...(result.roomPurges ? { roomPurges: result.roomPurges } : {}),
    }) + '\n');
    return result;
  } finally {
    await matrixControl?.close().catch(() => {});
    await brain.close();
  }
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  const abort = new AbortController();
  for (const sig of ['SIGTERM', 'SIGINT']) process.on(sig, () => abort.abort());
  let logged = false;
  const logError = line => {
    logged = true;
    console.error(line);
  };
  try {
    const argv = process.argv.slice(2);
    const { command, action, batchFile } = parseCliArgs(argv);
    const config = await loadCliServiceConfig(argv);
    if (command === 'gdrive-sync' || command === 'gdrive-purge') {
      await runGdriveCliCommand(command, config, { signal: abort.signal });
    } else if (
      command === 'matrix-ingest'
      || command === 'matrix-sync'
      || command === 'matrix-purge'
      || command === 'matrix-control'
    ) {
      await runMatrixCliCommand(command, config, {
        signal: abort.signal,
        ...(action ? { action } : {}),
        ...(batchFile ? { batchFile } : {}),
      });
    } else {
      await runDriveBrainService(config, { signal: abort.signal, logError });
    }
  } catch (error) {
    if (!logged) {
      console.error(formatStructuredLog('drive_brain_service_failed', { code: safeErrorCode(error) }));
    }
    process.exitCode = 1;
  }
}
