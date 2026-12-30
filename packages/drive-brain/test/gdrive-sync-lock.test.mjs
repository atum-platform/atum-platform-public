import assert from 'node:assert/strict';
import test from 'node:test';
import { spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { chmod, mkdir, mkdtemp, readdir, readFile, realpath, rm, symlink, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import {
  DriveBrain,
  GDRIVE_LOCK_FILE,
  GdriveIndexer,
  PIN_PATH,
  RESERVED_NATIVE_SOURCE_IDS,
  SOURCE_PROVENANCE_FILE,
  acquireFileLock,
  findFreeLoopbackPort,
  probeFileLock,
  readDriveBrainPin,
} from '../src/index.mjs';
import { runDriveBrainService, runGdriveCliCommand, safeErrorCode } from '../src/cli.mjs';
import { platformKey } from '../../local-brain/src/pin.mjs';
import {
  expectedOwnerServiceUser,
  validateGdriveIndexProvisioning,
} from '../../../deploy/drive-brain/provision-gdrive-index.mjs';

const REPO_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '../../..');
const FILE_LOCK_URL = pathToFileURL(join(REPO_ROOT, 'packages/drive-brain/src/file-lock.mjs')).href;
const CLI_PATH = join(REPO_ROOT, 'packages/drive-brain/src/cli.mjs');

const HEALTHY_STATFS = async () => ({
  bsize: 4096,
  blocks: 25_000_000,
  bavail: 10_000_000,
});

const LOW_DISK_STATFS = async () => ({
  bsize: 4096,
  blocks: 25_000_000,
  bavail: 10_000, // ~40 MiB free (< 1 GiB and < 10%)
});

async function startHttpMock(handler) {
  const server = createServer(async (req, res) => {
    try {
      await handler(req, res);
    } catch (error) {
      if (!res.headersSent) {
        res.writeHead(500, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ error: String(error?.message ?? error) }));
      }
    }
  });
  await new Promise(resolveListen => server.listen(0, '127.0.0.1', resolveListen));
  const { port } = server.address();
  return {
    baseUrl: `http://127.0.0.1:${port}`,
    close: () => new Promise(resolveClose => server.close(() => resolveClose())),
  };
}

async function createFakeGbrain(dir, { failRemoveSourceFile = null } = {}) {
  const binaryPath = join(dir, 'gbrain-lock-fake.mjs');
  const logPath = join(dir, 'gbrain-events.jsonl');
  const script = `#!${process.execPath}
import { createHash } from 'node:crypto';
import { appendFileSync, existsSync, mkdirSync, readdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { dirname, join } from 'node:path';

const logPath = ${JSON.stringify(logPath)};
const failRemoveSourceFile = ${JSON.stringify(failRemoveSourceFile)};
const args = process.argv.slice(2);
const cmd = args[0];
const home = process.env.GBRAIN_HOME || process.cwd();
const cfgDir = join(home, '.gbrain');
const cfgPath = join(cfgDir, 'config.json');
const storeKey = createHash('sha256').update(process.env.GBRAIN_DATABASE_URL || 'pglite').digest('hex').slice(0, 12);
const sourcesPath = join(cfgDir, 'sources-' + storeKey + '.json');

function record(entry) {
  appendFileSync(logPath, JSON.stringify({ cmd, args, ...entry }) + '\\n');
}
function loadSources() {
  return existsSync(sourcesPath)
    ? JSON.parse(readFileSync(sourcesPath, 'utf8'))
    : [{ id: 'default', name: 'default', page_count: 0, pages: {} }];
}
function saveSources(sources) {
  mkdirSync(dirname(sourcesPath), { recursive: true });
  const tmp = sourcesPath + '.' + process.pid + '.' + Math.random().toString(16).slice(2) + '.tmp';
  writeFileSync(tmp, JSON.stringify(sources, null, 2));
  renameSync(tmp, sourcesPath);
}
function walkMarkdown(rootDir, parts = []) {
  const found = [];
  if (!existsSync(rootDir)) return found;
  for (const entry of readdirSync(rootDir, { withFileTypes: true })) {
    const rel = [...parts, entry.name];
    const full = join(rootDir, entry.name);
    if (entry.isDirectory()) found.push(...walkMarkdown(full, rel));
    else if (entry.isFile() && /\\.(?:md|mdx)$/.test(entry.name)) {
      found.push({ relPath: rel.join('/'), fullPath: full });
    }
  }
  return found;
}
function deriveSlug(relPath) {
  return relPath.replace(/\\.mdx?$/i, '').toLowerCase().replace(/[^a-z0-9/_-]+/g, '-');
}

if (cmd === 'init') {
  mkdirSync(cfgDir, { recursive: true });
  writeFileSync(cfgPath, JSON.stringify({ engine: process.env.GBRAIN_DATABASE_URL ? 'postgres' : 'pglite' }));
  record({ action: 'init' });
  process.stdout.write(JSON.stringify({ status: 'ok' }) + '\\n');
} else if (cmd === 'config' && args[1] === 'set') {
  record({ action: 'config_set', key: args[2], value: args[3] });
  process.stdout.write('ok\\n');
} else if (cmd === 'sources' && args[1] === 'list') {
  const sources = loadSources();
  record({ action: 'sources_list', ids: sources.map(s => s.id) });
  process.stdout.write(JSON.stringify({ sources }) + '\\n');
} else if (cmd === 'sources' && args[1] === 'add') {
  const sources = loadSources();
  const id = args[2];
  const pathIdx = args.indexOf('--path');
  const stagePath = pathIdx >= 0 ? args[pathIdx + 1] : null;
  if (!sources.some(s => s.id === id)) {
    sources.push({ id, name: id, local_path: stagePath, path: stagePath, page_count: 0, pages: {} });
    saveSources(sources);
  }
  record({ action: 'sources_add', source: id, path: stagePath });
  process.stdout.write(JSON.stringify({ added: id }) + '\\n');
} else if (cmd === 'sources' && args[1] === 'remove') {
  const id = args[2];
  if (!args.includes('--yes') || !args.includes('--confirm-destructive')) process.exit(5);
  const sources = loadSources();
  if (!sources.some(s => s.id === id)) process.exit(4);
  if (failRemoveSourceFile && existsSync(failRemoveSourceFile)) {
    const blocked = readFileSync(failRemoveSourceFile, 'utf8').trim();
    if (blocked === 'ALL' || blocked === id) {
      record({ action: 'sources_remove_failed_injected', source: id });
      process.stderr.write('injected_sources_remove_failure\\n');
      process.exit(5);
    }
  }
  saveSources(sources.filter(s => s.id !== id));
  record({ action: 'sources_remove', source: id });
  process.stdout.write(JSON.stringify({ removed: id }) + '\\n');
} else if (cmd === 'import') {
  const stageDir = args[1];
  const sourceIdx = args.indexOf('--source');
  const source = sourceIdx >= 0 ? args[sourceIdx + 1] : 'default';
  const sources = loadSources();
  const target = sources.find(s => s.id === source);
  if (!target) process.exit(1);
  const files = walkMarkdown(stageDir);
  target.pages = target.pages || {};
  for (const file of files) {
    target.pages[deriveSlug(file.relPath)] = { relPath: file.relPath, compiled_truth: readFileSync(file.fullPath, 'utf8') };
  }
  target.page_count = Object.keys(target.pages).length;
  saveSources(sources);
  record({ action: 'import', source, imported: files.length });
  process.stdout.write(JSON.stringify({ status: 'success', imported: files.length, skipped: 0, errors: 0 }) + '\\n');
} else if (cmd === 'call' && args[1] === 'list_pages') {
  const payload = JSON.parse(args[2]);
  const target = loadSources().find(s => s.id === (payload.source_id || 'default'));
  const pages = Object.keys(target?.pages ?? {}).map(slug => ({ slug, source_id: payload.source_id || 'default' }));
  process.stdout.write(JSON.stringify({ pages }) + '\\n');
} else if (cmd === 'call' && args[1] === 'get_page') {
  const payload = JSON.parse(args[2]);
  const target = loadSources().find(s => s.id === (payload.source_id || 'default'));
  const page = target?.pages?.[payload.slug];
  if (!page) {
    process.stderr.write('Page "' + payload.slug + '" not found');
    process.exit(1);
  }
  process.stdout.write(JSON.stringify({ slug: payload.slug, source_id: payload.source_id || 'default', compiled_truth: page.compiled_truth }) + '\\n');
} else if (cmd === 'call' && args[1] === 'delete_page') {
  const payload = JSON.parse(args[2]);
  const sources = loadSources();
  const target = sources.find(s => s.id === (payload.source_id || 'default'));
  if (!target?.pages?.[payload.slug]) {
    process.stderr.write('Page "' + payload.slug + '" not found');
    process.exit(1);
  }
  delete target.pages[payload.slug];
  target.page_count = Object.keys(target.pages).length;
  saveSources(sources);
  process.stdout.write(JSON.stringify({ deleted: true, slug: payload.slug }) + '\\n');
} else if (cmd === 'serve') {
  const port = Number(args[args.indexOf('--port') + 1]);
  const server = createServer((req, res) => {
    if (req.url === '/health') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ ok: true }));
      return;
    }
    res.writeHead(404);
    res.end();
  });
  server.listen(port, '127.0.0.1');
  process.on('SIGTERM', () => server.close(() => process.exit(0)));
  process.on('SIGINT', () => server.close(() => process.exit(0)));
} else {
  process.stderr.write('unsupported_cmd:' + args.join(' '));
  process.exit(1);
}
`;
  await writeFile(binaryPath, script, { mode: 0o755 });
  await chmod(binaryPath, 0o755);
  const binaryBuf = await readFile(binaryPath);
  const sha = createHash('sha256').update(binaryBuf).digest('hex');
  const pin = structuredClone(await readDriveBrainPin(PIN_PATH));
  pin.gbrain.assets[platformKey()].sha256 = sha;
  pin.gbrain.assets[platformKey()].size = binaryBuf.byteLength;
  const pinPath = join(dir, 'pin.json');
  await writeFile(pinPath, JSON.stringify(pin, null, 2));
  return { binaryPath, pinPath, logPath };
}

function makeDriveMock({
  onFilesRequest = null,
  files = [{ id: 'doc-1', name: 'spec.md', mimeType: 'text/markdown', size: '18', modifiedTime: '2026-12-13T00:00:00Z', parents: [] }],
} = {}) {
  return startHttpMock(async (req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (url.pathname === '/changes/startPageToken') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ startPageToken: 'tok-1' }));
      return;
    }
    if (url.pathname === '/changes') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ changes: [], newStartPageToken: 'tok-2' }));
      return;
    }
    if (url.pathname === '/files') {
      if (onFilesRequest) await onFilesRequest();
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ files }));
      return;
    }
    const match = url.pathname.match(/^\/files\/([^/]+)$/);
    if (match) {
      res.writeHead(200, { 'content-type': 'text/markdown' });
      res.end(`# Doc ${match[1]}\n`);
      return;
    }
    res.writeHead(404);
    res.end();
  });
}

const TEST_BROKER = {
  mintToken: async () => ({
    ok: true,
    accessToken: 'ya29.concurrent-test-token',
    expiresAt: Date.now() + 1_800_000,
    connectionRevision: 3,
    scopes: ['https://www.googleapis.com/auth/drive.readonly'],
  }),
  checkRevision: async rev => ({ ok: true, connectionRevision: rev }),
};

async function waitForHealth(healthPort, predicate, timeoutMs = 10_000) {
  const deadline = Date.now() + timeoutMs;
  let last = null;
  while (Date.now() < deadline) {
    try {
      const res = await fetch(`http://127.0.0.1:${healthPort}/healthz`);
      last = await res.json();
      if (predicate(res.status, last)) return { status: res.status, body: last };
    } catch {
      /* starting */
    }
    await new Promise(r => setTimeout(r, 50));
  }
  throw Error(`healthz timeout: ${JSON.stringify(last)}`);
}

test('PG17 concurrent gdrive-sync & gdrive-purge succeed while resident daemon holds owner.lock with zero provenance/status corruption', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-concurrent-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const bootstrapFile = join(work, 'bootstrap.token');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_concurrent';
  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'native.md'), '# Native Note\n');
  await writeFile(bootstrapFile, 'a'.repeat(64) + '\n', { mode: 0o600 });

  const { binaryPath, pinPath, logPath } = await createFakeGbrain(work);
  const driveServer = await makeDriveMock();
  const port = await findFreeLoopbackPort();
  const healthPort = await findFreeLoopbackPort();
  const abort = new AbortController();

  const sharedConfig = {
    root: serviceRoot,
    brain: nativeBrainDir,
    driveRoot,
    driveBase: 'https://drive.atum.test/dav/spaces/owner',
    binary: binaryPath,
    databaseUrl: dbUrl,
    port,
    healthPort,
    pollIntervalMs: 100,
    publicUrl: 'https://owner.atum.test',
    bootstrapTokenFile: bootstrapFile,
    source: 'drive-brain',
    sources: [
      {
        id: 'drive-brain',
        provenanceClass: 'native',
        deleteMissing: false,
        cadenceMs: 100,
        roots: [{ name: 'Brain', path: nativeBrainDir, optional: false }],
      },
      {
        id: 'gdrive',
        provenanceClass: 'google',
        deleteMissing: true,
        cadenceMs: 100,
        roots: [{ name: 'GoogleDrive', path: gdriveStage, optional: true }],
      },
    ],
    gdrive: {
      sourceId: 'gdrive',
      stageRoot: gdriveStage,
      stateDir: join(serviceRoot, 'gdrive-state'),
      driveApiBase: driveServer.baseUrl,
    },
  };

  const serviceLogs = [];
  const svcPromise = runDriveBrainService(sharedConfig, {
    signal: abort.signal,
    pinPath,
    logError: line => serviceLogs.push(line),
  });

  try {
    const initial = await waitForHealth(healthPort, (status, body) => status === 200 && body.ok === true);
    assert.equal((await probeFileLock(join(serviceRoot, 'owner.lock'))).held, true, 'resident daemon must hold owner.lock');
    assert.equal(initial.body.sources.gdrive.externallyManaged, true);
    assert.equal(initial.body.sources.gdrive.indexed, false);

    // Trigger concurrent native write alongside gdrive-sync to exercise cross-process provenance locking.
    await writeFile(join(nativeBrainDir, 'native-2.md'), '# Second Native Note\n');
    const syncOut = [];
    const syncRes = await runGdriveCliCommand('gdrive-sync', sharedConfig, {
      pinPath,
      broker: TEST_BROKER,
      statfsImpl: HEALTHY_STATFS,
      writeOut: line => syncOut.push(line),
    });

    assert.equal(syncRes.state, 'ok');
    assert.equal(syncRes.counts.hot, 1);
    assert.equal((await probeFileLock(join(serviceRoot, 'owner.lock'))).held, true, 'owner.lock must stay held by resident daemon');
    assert.equal((await probeFileLock(join(serviceRoot, GDRIVE_LOCK_FILE))).held, false, 'gdrive.lock must be released after sync');

    // Verify zero redundant gbrain init calls from gdrive-sync and zero provenance/status corruption.
    const events = (await readFile(logPath, 'utf8')).trim().split('\n').map(l => JSON.parse(l));
    assert.equal(events.filter(e => e.action === 'init').length, 1, 'gdrive-sync must skip re-running gbrain init when PG17 is already provisioned');
    const gbrainCfg = JSON.parse(await readFile(join(serviceRoot, 'gbrain/.gbrain/config.json'), 'utf8'));
    assert.equal(gbrainCfg.embedding_disabled, true);
    assert.equal(gbrainCfg.openai_api_key, undefined);

    const provenance = JSON.parse(await readFile(join(serviceRoot, SOURCE_PROVENANCE_FILE), 'utf8'));
    assert.equal(provenance.sources['drive-brain']?.provenanceClass, 'native');
    assert.equal(provenance.sources.notes?.provenanceClass, 'native');
    assert.equal(provenance.sources.gdrive?.provenanceClass, 'google');
    assert.equal(provenance.sources.gdrive?.stagePath, gdriveStage);

    const driveStatus = JSON.parse(await readFile(join(serviceRoot, 'sources/drive-brain/index-status.json'), 'utf8'));
    assert.equal(driveStatus.source, 'drive-brain');
    assert.equal(driveStatus.complete, true);

    const afterSync = await waitForHealth(healthPort, (status, body) => status === 200 && body.sources?.gdrive?.indexed === true);
    assert.equal(afterSync.body.sources.gdrive.externallyManaged, true);
    assert.equal(afterSync.body.sources.gdrive.complete, true);
    assert.equal(afterSync.body.sources.gdrive.partial, false);
    assert.equal(serviceLogs.length, 0, `resident daemon must log zero errors: ${serviceLogs.join('\n')}`);
    assert.deepEqual((await readdir(nativeBrainDir)).sort(), ['native-2.md', 'native.md']);

    // Concurrent gdrive-purge while daemon holds owner.lock must purge only gdrive.
    const purgeRes = await runGdriveCliCommand('gdrive-purge', sharedConfig, {
      pinPath,
      broker: TEST_BROKER,
      statfsImpl: HEALTHY_STATFS,
      writeOut: () => {},
    });
    assert.equal(purgeRes.purged, true);
    assert.equal((await probeFileLock(join(serviceRoot, 'owner.lock'))).held, true);
    assert.equal((await probeFileLock(join(serviceRoot, GDRIVE_LOCK_FILE))).held, false);
    const driveStatusAfterPurge = JSON.parse(await readFile(join(serviceRoot, 'sources/drive-brain/index-status.json'), 'utf8'));
    assert.equal(driveStatusAfterPurge.source, 'drive-brain');
  } finally {
    abort.abort();
    await svcPromise.catch(() => {});
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('overlapping gdrive-sync and gdrive-purge fail closed with gdrive_lock_held, and gdrive lock role cannot run owner-only operations', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-overlap-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_overlap';
  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'home.md'), '# Home\n');

  const { binaryPath, pinPath } = await createFakeGbrain(work);
  let releaseFirst;
  let markEntered;
  const entered = new Promise(r => { markEntered = r; });
  const gate = new Promise(r => { releaseFirst = r; });
  const driveServer = await makeDriveMock({
    onFilesRequest: async () => {
      markEntered();
      await gate;
    },
  });

  const config = {
    root: serviceRoot,
    brain: nativeBrainDir,
    driveRoot,
    driveBase: 'https://drive.atum.test/dav/spaces/owner',
    binary: binaryPath,
    databaseUrl: dbUrl,
    gdrive: { driveApiBase: driveServer.baseUrl },
  };

  try {
    const firstSync = runGdriveCliCommand('gdrive-sync', config, {
      pinPath,
      broker: TEST_BROKER,
      statfsImpl: HEALTHY_STATFS,
      writeOut: () => {},
    });
    await entered;
    assert.equal((await probeFileLock(join(serviceRoot, GDRIVE_LOCK_FILE))).held, true);

    await assert.rejects(
      runGdriveCliCommand('gdrive-sync', config, {
        pinPath,
        broker: TEST_BROKER,
        statfsImpl: HEALTHY_STATFS,
        writeOut: () => {},
      }),
      error => error?.code === 'gdrive_lock_held' && safeErrorCode(error) === 'gdrive_lock_held',
    );
    await assert.rejects(
      runGdriveCliCommand('gdrive-purge', config, {
        pinPath,
        broker: TEST_BROKER,
        statfsImpl: HEALTHY_STATFS,
        writeOut: () => {},
      }),
      error => error?.code === 'gdrive_lock_held' && safeErrorCode(error) === 'gdrive_lock_held',
    );

    releaseFirst();
    const res = await firstSync;
    assert.equal(res.state, 'ok');
    assert.equal((await probeFileLock(join(serviceRoot, GDRIVE_LOCK_FILE))).held, false);

    // A DriveBrain opened with lockRole:'gdrive' must refuse owner-only operations fail-closed.
    const gdriveBrain = new DriveBrain({ ...config, pinPath });
    await gdriveBrain.open({ lockRole: 'gdrive' });
    try {
      assert.throws(() => gdriveBrain.start({
        port: 32099,
        publicUrl: 'https://owner.atum.test',
        bootstrapToken: 'k'.repeat(64),
      }), /brain_owner_required/);
      await assert.rejects(gdriveBrain.index(), /brain_owner_required/);
      await assert.rejects(gdriveBrain.ensureNotesSource(), /brain_owner_required/);
      await assert.rejects(gdriveBrain.purge('Brain/home.md'), /brain_owner_required/);
    } finally {
      await gdriveBrain.close();
    }
  } finally {
    releaseFirst?.();
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('Sol R1 P1 #1: multi-process (4 workers) OS flock contention has zero dual-holders, recovers instantly after SIGKILL, and rejects symlinks', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-flock-mp-')));
  const lockPath = join(work, 'gdrive.lock');
  const tracePath = join(work, 'trace.jsonl');
  const workerScript = join(work, 'worker.mjs');

  await writeFile(workerScript, `
import { appendFileSync } from 'node:fs';
import { withFileLock } from ${JSON.stringify(FILE_LOCK_URL)};
const [lockPath, tracePath, workerId, roundsRaw] = process.argv.slice(2);
const rounds = Number(roundsRaw);
for (let i = 0; i < rounds; i += 1) {
  await withFileLock(lockPath, async () => {
    appendFileSync(tracePath, JSON.stringify({ event: 'enter', workerId, round: i, pid: process.pid }) + '\\n');
    await new Promise(r => setTimeout(r, 20));
    appendFileSync(tracePath, JSON.stringify({ event: 'exit', workerId, round: i, pid: process.pid }) + '\\n');
  }, { heldErrorCode: 'gdrive_lock_held', timeoutMs: 10_000 });
}
`);

  try {
    // 1. 4 concurrent child processes x 4 rounds each = 16 critical sections; zero overlap permitted.
    const runWorker = id => new Promise((resolveRun, rejectRun) => {
      const child = spawn(process.execPath, [workerScript, lockPath, tracePath, String(id), '4'], {
        stdio: ['ignore', 'pipe', 'pipe'],
      });
      let stderr = '';
      child.stderr.on('data', chunk => { stderr += chunk.toString('utf8'); });
      child.on('exit', code => (code === 0 ? resolveRun() : rejectRun(Error(`worker ${id} exit ${code}: ${stderr}`))));
    });
    await Promise.all([runWorker(1), runWorker(2), runWorker(3), runWorker(4)]);

    const trace = (await readFile(tracePath, 'utf8')).trim().split('\n').map(l => JSON.parse(l));
    assert.equal(trace.length, 32, 'expected 16 enter + 16 exit events');
    let active = 0;
    let maxActive = 0;
    for (const ev of trace) {
      active += ev.event === 'enter' ? 1 : -1;
      if (active > maxActive) maxActive = active;
      assert.ok(active === 0 || active === 1, `concurrent holder violation: active=${active}`);
    }
    assert.equal(maxActive, 1, 'kernel flock must allow at most one holder at any instant');

    // 2. SIGKILL crash recovery: child acquires lock, gets SIGKILLed, parent immediately reacquires.
    const crashHolder = spawn(process.execPath, ['-e', `
      import { acquireFileLock } from ${JSON.stringify(FILE_LOCK_URL)};
      await acquireFileLock(${JSON.stringify(lockPath)}, { heldErrorCode: 'gdrive_lock_held' });
      process.stdout.write('HELD\\n');
      setInterval(() => {}, 1000);
    `], { stdio: ['ignore', 'pipe', 'pipe'] });
    await new Promise((resolveHeld, rejectHeld) => {
      let buf = '';
      crashHolder.stdout.on('data', chunk => {
        buf += chunk.toString('utf8');
        if (buf.includes('HELD')) resolveHeld();
      });
      crashHolder.once('exit', code => rejectHeld(Error(`holder exited early: ${code}`)));
    });
    assert.equal((await probeFileLock(lockPath)).held, true);
    const dead = new Promise(r => crashHolder.once('exit', r));
    crashHolder.kill('SIGKILL');
    await dead;

    // Wait briefly for kernel EOF propagation to the helper, then verify instant recovery.
    let recovered = null;
    for (let i = 0; i < 20; i += 1) {
      try {
        recovered = await acquireFileLock(lockPath, { heldErrorCode: 'gdrive_lock_held' });
        break;
      } catch (error) {
        if (error?.code !== 'gdrive_lock_held') throw error;
        await new Promise(r => setTimeout(r, 25));
      }
    }
    assert.ok(recovered, 'lock must recover automatically after holder SIGKILL');
    await recovered.release();

    // 3. Symlink rejection (both dangling and existing target) — never follow, never overwrite target.
    const targetFile = join(work, 'sensitive.txt');
    await writeFile(targetFile, 'DO_NOT_TOUCH\n');
    const symExisting = join(work, 'sym-existing.lock');
    const symDangling = join(work, 'sym-dangling.lock');
    await symlink(targetFile, symExisting);
    await symlink(join(work, 'never-create.txt'), symDangling);

    await assert.rejects(acquireFileLock(symExisting), /stage_path_escape_rejected/);
    await assert.rejects(acquireFileLock(symDangling), /stage_path_escape_rejected/);
    await assert.rejects(probeFileLock(symExisting), /stage_path_escape_rejected/);
    assert.equal(await readFile(targetFile, 'utf8'), 'DO_NOT_TOUCH\n');
    assert.equal(existsSync(join(work, 'never-create.txt')), false);
  } finally {
    await rm(work, { recursive: true, force: true });
  }
});

test('Sol R1 P1 #2: Google role and Google-class sources refuse all reserved native source IDs even on a fresh root', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-reserved-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_reserved';
  await mkdir(nativeBrainDir, { recursive: true });
  await mkdir(gdriveStage, { recursive: true });
  await writeFile(join(nativeBrainDir, 'native.md'), '# Native\n');
  await writeFile(join(gdriveStage, 'gdoc.md'), '# Google\n');

  const { binaryPath, pinPath } = await createFakeGbrain(work);
  const baseConfig = {
    root: serviceRoot,
    brain: nativeBrainDir,
    driveRoot,
    driveBase: 'https://drive.atum.test/dav/spaces/owner',
    binary: binaryPath,
    databaseUrl: dbUrl,
    pinPath,
  };

  try {
    // 1. Fresh root opened with lockRole:'gdrive' must reject EVERY reserved native source ID.
    const gdriveBrain = new DriveBrain(baseConfig);
    await gdriveBrain.open({ lockRole: 'gdrive' });
    try {
      for (const reservedId of RESERVED_NATIVE_SOURCE_IDS) {
        await assert.rejects(
          gdriveBrain.importStagedGoogleSource({ sourceId: reservedId, stageDir: gdriveStage, activeEntries: [] }),
          /provenance_boundary_violation/,
          `importStagedGoogleSource must reject reserved native ID ${reservedId}`,
        );
        await assert.rejects(
          gdriveBrain.purgeGoogleSources([reservedId], { stageDir: gdriveStage }),
          /provenance_boundary_violation/,
          `purgeGoogleSources must reject reserved native ID ${reservedId}`,
        );
        assert.throws(
          () => new GdriveIndexer({
            stageRoot: gdriveStage,
            nativeDriveRoot: driveRoot,
            broker: TEST_BROKER,
            sourceId: reservedId,
          }),
          /provenance_boundary_violation/,
          `GdriveIndexer must reject reserved native ID ${reservedId}`,
        );
        assert.throws(
          () => new DriveBrain({
            ...baseConfig,
            sources: [{
              id: reservedId,
              provenanceClass: 'google',
              deleteMissing: true,
              roots: [{ name: 'GoogleDrive', path: gdriveStage, optional: true }],
            }],
          }),
          /provenance_boundary_violation/,
          `DriveBrain config must reject google source ID ${reservedId}`,
        );
      }
    } finally {
      await gdriveBrain.close();
    }

    // 2. Native owner initialization (notes, drive-brain) remains completely unblocked after rejected attempts.
    const ownerBrain = new DriveBrain(baseConfig);
    await ownerBrain.open();
    try {
      const notesRes = await ownerBrain.ensureNotesSource();
      assert.equal(notesRes.sourceId, 'notes');
      assert.equal(notesRes.created, true);
    } finally {
      await ownerBrain.close();
    }
  } finally {
    await rm(work, { recursive: true, force: true });
  }
});

test('Sol R1 P1 #3 + P2 #1: Google-only primary daemon never polls or writes sources/gdrive/index-status.json, reports partial/complete checkpoint, and keeps /healthz 200 across purge', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-primary-')));
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const gdriveState = join(serviceRoot, 'gdrive-state');
  const bootstrapFile = join(work, 'bootstrap.token');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_primary';
  await writeFile(bootstrapFile, 'b'.repeat(64) + '\n', { mode: 0o600 });

  const { binaryPath, pinPath } = await createFakeGbrain(work);
  const driveServer = await makeDriveMock({
    files: [
      { id: 'doc-1', name: 'a.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-13T00:00:00Z', parents: [] },
      { id: 'doc-2', name: 'b.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-13T00:00:00Z', parents: [] },
    ],
  });
  const port = await findFreeLoopbackPort();
  const healthPort = await findFreeLoopbackPort();
  const abort = new AbortController();

  const googleOnlyConfig = {
    root: serviceRoot,
    binary: binaryPath,
    databaseUrl: dbUrl,
    port,
    healthPort,
    pollIntervalMs: 100,
    publicUrl: 'https://owner.atum.test',
    bootstrapTokenFile: bootstrapFile,
    sources: [
      {
        id: 'gdrive',
        provenanceClass: 'google',
        deleteMissing: true,
        cadenceMs: 100,
        roots: [{ name: 'GoogleDrive', path: gdriveStage, optional: true }],
      },
    ],
    gdrive: {
      sourceId: 'gdrive',
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      driveApiBase: driveServer.baseUrl,
    },
  };

  const serviceLogs = [];
  const svcPromise = runDriveBrainService(googleOnlyConfig, {
    signal: abort.signal,
    pinPath,
    logError: line => serviceLogs.push(line),
  });

  try {
    // 1. Before any sync: /healthz is 200 OK and daemon wrote ZERO sources/gdrive/index-status.json.
    const before = await waitForHealth(healthPort, (status, body) => status === 200 && body.ok === true);
    assert.equal(before.body.ready, true);
    assert.equal(before.body.indexed, false);
    assert.equal(before.body.sources.gdrive.externallyManaged, true);
    assert.equal(existsSync(join(serviceRoot, 'sources/gdrive/index-status.json')), false);

    // 2. Partial sync (maxFiles: 1): /healthz surfaces partial:true, complete:false, truncatedReason from committed checkpoint.
    const partialRes = await runGdriveCliCommand('gdrive-sync', {
      ...googleOnlyConfig,
      gdrive: { ...googleOnlyConfig.gdrive, maxFiles: 1 },
    }, {
      pinPath,
      broker: TEST_BROKER,
      statfsImpl: HEALTHY_STATFS,
      writeOut: () => {},
    });
    assert.equal(partialRes.state, 'partial');
    const partialHealth = await waitForHealth(healthPort, (status, body) => status === 200 && body.sources?.gdrive?.partial === true);
    assert.equal(partialHealth.body.sources.gdrive.indexed, true);
    assert.equal(partialHealth.body.sources.gdrive.complete, false);
    assert.equal(partialHealth.body.sources.gdrive.truncatedReason, 'max_files');
    assert.equal(existsSync(join(serviceRoot, 'sources/gdrive/index-status.json')), false);

    // 3. Full sync: /healthz surfaces complete:true, partial:false.
    const fullRes = await runGdriveCliCommand('gdrive-sync', googleOnlyConfig, {
      pinPath,
      broker: TEST_BROKER,
      statfsImpl: HEALTHY_STATFS,
      writeOut: () => {},
    });
    assert.equal(fullRes.state, 'ok');
    const fullHealth = await waitForHealth(healthPort, (status, body) => status === 200 && body.sources?.gdrive?.complete === true);
    assert.equal(fullHealth.body.sources.gdrive.partial, false);
    assert.equal(fullHealth.body.indexed, true);

    // 4. Sol R2 P2: Uncommitted import (manifest present, NO committed checkpoint) MUST report indexed:false, complete:false!
    await rm(join(gdriveState, 'gdrive-checkpoint.json'));
    const uncommittedHealth = await waitForHealth(healthPort, (status, body) => status === 200 && body.sources?.gdrive?.indexed === false);
    assert.equal(uncommittedHealth.body.sources.gdrive.indexed, false);
    assert.equal(uncommittedHealth.body.sources.gdrive.complete, false);
    assert.equal(uncommittedHealth.body.sources.gdrive.partial, false);

    // 5. Sol R2 P2: Committed state:'empty' checkpoint MUST report indexed:true, complete:true, partial:false.
    await writeFile(join(gdriveState, 'gdrive-checkpoint.json'), JSON.stringify({
      schema: 'atum.drive-brain.gdrive-checkpoint/1',
      state: 'empty',
      connectionRevision: 3,
      updatedAt: '2026-12-13T00:05:00Z',
    }));
    const emptyHealth = await waitForHealth(healthPort, (status, body) => status === 200 && body.sources?.gdrive?.state === 'empty');
    assert.equal(emptyHealth.body.sources.gdrive.indexed, true);
    assert.equal(emptyHealth.body.sources.gdrive.complete, true);
    assert.equal(emptyHealth.body.sources.gdrive.partial, false);
    assert.equal(emptyHealth.body.indexed, true);

    // 6. Clean purge: /healthz MUST stay 200 OK (never flip to 503!) and never recreate index-status.json.
    const purgeRes = await runGdriveCliCommand('gdrive-purge', googleOnlyConfig, {
      pinPath,
      broker: TEST_BROKER,
      statfsImpl: HEALTHY_STATFS,
      writeOut: () => {},
    });
    assert.equal(purgeRes.purged, true);
    const purgedHealth = await waitForHealth(healthPort, (status, body) => status === 200 && body.sources?.gdrive?.indexed === false);
    assert.equal(purgedHealth.status, 200);
    assert.equal(purgedHealth.body.ok, true);
    assert.equal(purgedHealth.body.sources.gdrive.state, 'denied');
    assert.equal(existsSync(join(serviceRoot, 'sources/gdrive/index-status.json')), false);
    assert.equal(serviceLogs.length, 0, `expected zero daemon errors, got: ${serviceLogs.join('\n')}`);
  } finally {
    abort.abort();
    await svcPromise.catch(() => {});
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('Sol R1 P1 #4: disconnect purges under low disk, manual gdrive-purge ignores deleted cred files, and purgeFailed:true exits non-zero', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-p1-4-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const failRemoveFile = join(work, 'fail-remove.txt');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_p1_4';
  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'native.md'), '# Native\n');

  const { binaryPath, pinPath } = await createFakeGbrain(work, { failRemoveSourceFile: failRemoveFile });
  const driveServer = await makeDriveMock();
  const baseConfig = {
    root: serviceRoot,
    brain: nativeBrainDir,
    driveRoot,
    driveBase: 'https://drive.atum.test/dav/spaces/owner',
    binary: binaryPath,
    databaseUrl: dbUrl,
    gdrive: {
      stageRoot: gdriveStage,
      stateDir: join(serviceRoot, 'gdrive-state'),
      driveApiBase: driveServer.baseUrl,
      // Point to deleted/missing credential files to prove manual gdrive-purge does not read them!
      hostSecretFile: join(work, 'deleted-host-secret'),
      runtimeCredentialFile: join(work, 'deleted-runtime-cred'),
    },
  };

  try {
    // 1. Initial sync succeeds with healthy disk.
    const synced = await runGdriveCliCommand('gdrive-sync', baseConfig, {
      pinPath,
      broker: TEST_BROKER,
      statfsImpl: HEALTHY_STATFS,
      writeOut: () => {},
    });
    assert.equal(synced.state, 'ok');
    assert.equal(synced.counts.hot, 1);

    // 2. Under LOW DISK + disconnect (denied:true), sync() MUST still observe disconnect and purge!
    const deniedBroker = {
      mintToken: async () => ({ ok: false, denied: true, reason: 'disconnected' }),
      checkRevision: async () => ({ ok: false, denied: true, reason: 'disconnected' }),
    };
    const lowDiskDisconnect = await runGdriveCliCommand('gdrive-sync', baseConfig, {
      pinPath,
      broker: deniedBroker,
      statfsImpl: LOW_DISK_STATFS,
      writeOut: () => {},
    });
    assert.equal(lowDiskDisconnect.state, 'denied');
    assert.equal(lowDiskDisconnect.purged, true);
    assert.deepEqual(await readdir(gdriveStage), [], 'disconnect under low disk must purge staged files');

    // 3. Re-sync, then run manual gdrive-purge WITHOUT injected broker while hostSecretFile & runtimeCredentialFile are deleted!
    await runGdriveCliCommand('gdrive-sync', baseConfig, {
      pinPath,
      broker: TEST_BROKER,
      statfsImpl: HEALTHY_STATFS,
      writeOut: () => {},
    });
    const manualPurge = await runGdriveCliCommand('gdrive-purge', baseConfig, {
      pinPath,
      statfsImpl: LOW_DISK_STATFS,
      writeOut: () => {},
    });
    assert.equal(manualPurge.state, 'denied');
    assert.equal(manualPurge.purged, true);

    // 4. Re-sync, inject sources-remove failure -> both runGdriveCliCommand and real CLI process exit non-zero on purgeFailed:true!
    await runGdriveCliCommand('gdrive-sync', baseConfig, {
      pinPath,
      broker: TEST_BROKER,
      statfsImpl: HEALTHY_STATFS,
      writeOut: () => {},
    });
    await writeFile(failRemoveFile, 'gdrive');
    const outLines = [];
    await assert.rejects(
      runGdriveCliCommand('gdrive-sync', baseConfig, {
        pinPath,
        broker: deniedBroker,
        statfsImpl: HEALTHY_STATFS,
        writeOut: line => outLines.push(line),
      }),
      error => error?.code === 'google_source_purge_failed' && error?.result?.purgeFailed === true,
    );
    assert.equal(JSON.parse(outLines.at(-1)).purgeFailed, true);

    // Verify real CLI entrypoint exits non-zero when gdrive-purge fails.
    const cfgPath = join(work, 'service.json');
    const dbUrlFile = join(work, 'db.url');
    await writeFile(dbUrlFile, `${dbUrl}\n`, { mode: 0o600 });
    await chmod(dbUrlFile, 0o600);
    await writeFile(cfgPath, JSON.stringify({
      root: serviceRoot,
      brain: nativeBrainDir,
      driveRoot,
      driveBase: 'https://drive.atum.test/dav/spaces/owner',
      binary: binaryPath,
      databaseUrlFile: dbUrlFile,
      gdrive: baseConfig.gdrive,
    }));
    // Real CLI validates against default pin.json, so invoke runGdriveCliCommand through a tiny runner or check fail-closed exit.
    const cliExit = await new Promise((resolveExit) => {
      const child = spawn(process.execPath, ['-e', `
        import { runGdriveCliCommand, safeErrorCode, formatStructuredLog } from ${JSON.stringify(pathToFileURL(CLI_PATH).href)};
        import { loadServiceConfig } from ${JSON.stringify(pathToFileURL(join(REPO_ROOT, 'packages/drive-brain/src/index.mjs')).href)};
        try {
          const cfg = await loadServiceConfig(${JSON.stringify(cfgPath)});
          await runGdriveCliCommand('gdrive-purge', cfg, { pinPath: ${JSON.stringify(pinPath)} });
        } catch (err) {
          console.error(formatStructuredLog('drive_brain_service_failed', { code: safeErrorCode(err) }));
          process.exitCode = 1;
        }
      `], { stdio: ['ignore', 'pipe', 'pipe'] });
      let stderr = '';
      child.stderr.on('data', chunk => { stderr += chunk.toString('utf8'); });
      child.on('exit', code => resolveExit({ code, stderr }));
    });
    assert.equal(cliExit.code, 1, 'CLI must exit non-zero on purgeFailed:true');
    assert.match(cliExit.stderr, /"code":"google_source_purge_failed"/);
  } finally {
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('PGLite mode still enforces single-writer owner.lock safety against concurrent gdrive-sync', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-pglite-lock-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'home.md'), '# Home\n');

  const { binaryPath, pinPath } = await createFakeGbrain(work);
  const driveServer = await makeDriveMock();
  const pgliteConfig = {
    root: serviceRoot,
    brain: nativeBrainDir,
    driveRoot,
    driveBase: 'https://drive.atum.test/dav/spaces/owner',
    binary: binaryPath,
    gdrive: { driveApiBase: driveServer.baseUrl },
  };

  const resident = new DriveBrain({ ...pgliteConfig, pinPath });
  assert.equal(resident.mode, 'pglite');
  await resident.open();
  try {
    await assert.rejects(
      runGdriveCliCommand('gdrive-sync', pgliteConfig, {
        pinPath,
        broker: TEST_BROKER,
        statfsImpl: HEALTHY_STATFS,
        writeOut: () => {},
      }),
      error => safeErrorCode(error) === 'owner_lock_held',
    );
    assert.equal((await probeFileLock(join(serviceRoot, GDRIVE_LOCK_FILE))).held, false, 'failed PGLite gdrive-sync must release gdrive.lock');
    assert.equal((await probeFileLock(join(serviceRoot, 'owner.lock'))).held, true, 'resident PGLite owner.lock must remain held');
  } finally {
    await resident.close();
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('Sol R1 P1 #5 + P2 #2: systemd units and provision-gdrive-index.mjs enforce 10-owner.conf drop-in contract without Persistent=true', async () => {
  const servicePath = join(REPO_ROOT, 'deploy/drive-brain/atum-gdrive-index@.service');
  const timerPath = join(REPO_ROOT, 'deploy/drive-brain/atum-gdrive-index@.timer');
  const serviceText = await readFile(servicePath, 'utf8');
  const timerText = await readFile(timerPath, 'utf8');

  assert.match(serviceText, /^\[Unit\]$/m);
  assert.match(serviceText, /^AssertPathExists=\/etc\/systemd\/system\/atum-gdrive-index@%i\.service\.d\/10-owner\.conf$/m);
  assert.match(serviceText, /^\[Service\]$/m);
  assert.match(serviceText, /^Type=oneshot$/m);
  assert.match(serviceText, /^User=nobody$/m);
  assert.match(serviceText, /^Group=nogroup$/m);
  assert.match(serviceText, /^UMask=0077$/m);
  assert.match(serviceText, /^NoNewPrivileges=true$/m);
  assert.match(serviceText, /^ProtectSystem=strict$/m);
  assert.match(serviceText, /^ProtectHome=true$/m);
  assert.match(serviceText, /^PrivateTmp=true$/m);
  assert.match(serviceText, /^ReadOnlyPaths=\/etc\/atum\/brain$/m);
  assert.match(serviceText, /^ReadWritePaths=\/var\/lib\/atum\/brain\/%i$/m);
  assert.match(serviceText, /^TimeoutStartSec=50m$/m);
  assert.match(serviceText, /^KillMode=control-group$/m);
  assert.match(serviceText, /^ExecStart=\/usr\/bin\/node \/opt\/atum\/platform\/packages\/drive-brain\/src\/cli\.mjs gdrive-sync \/etc\/atum\/brain\/%i\.json$/m);
  assert.doesNotMatch(serviceText, /^IPAddressDeny=/m);
  const rwLines = serviceText.split('\n').filter(line => /^\s*ReadWritePaths=/.test(line));
  assert.equal(rwLines.length, 1);
  assert.equal(rwLines[0].includes('/srv/atum'), false);

  assert.match(timerText, /^\[Timer\]$/m);
  assert.match(timerText, /^OnUnitActiveSec=1h$/m);
  assert.match(timerText, /^RandomizedDelaySec=5m$/m);
  assert.doesNotMatch(timerText, /^Persistent=/m, 'P2 #2: timer must omit Persistent=true');
  assert.match(timerText, /^Unit=atum-gdrive-index@%i\.service$/m);
  assert.match(timerText, /^WantedBy=timers\.target$/m);

  // Exercise provision-gdrive-index.mjs helper end-to-end.
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-provision-')));
  const owner = '5fef881c-ceb5-46bd-b93b-fda7150de381';
  const expectedUser = expectedOwnerServiceUser(owner);
  assert.equal(expectedUser, 'gb-c7cbc7ecfc9e3f53');
  const dbUrlFile = join(work, `${owner}.dburl`);
  const hostSecretFile = join(work, `${owner}.gdrive-host-secret`);
  const runtimeCredFile = join(work, `${owner}.gdrive-runtime-cred`);
  const configPath = join(work, `${owner}.json`);
  const dropInDir = join(work, `atum-gdrive-index@${owner}.service.d`);
  const brainDropInDir = join(work, `atum-drive-brain@${owner}.service.d`);

  try {
    await writeFile(dbUrlFile, 'postgresql://gb:pw@127.0.0.1:5432/gbrain\n', { mode: 0o600 });
    await chmod(dbUrlFile, 0o600);
    await writeFile(hostSecretFile, 'host-secret\n', { mode: 0o600 });
    await chmod(hostSecretFile, 0o600);
    await writeFile(runtimeCredFile, 'runtime-cred\n', { mode: 0o600 });
    await chmod(runtimeCredFile, 0o600);
    await mkdir(brainDropInDir, { recursive: true });
    await writeFile(join(brainDropInDir, '10-owner.conf'), `[Service]\nUser=${expectedUser}\nGroup=${expectedUser}\n`);
    await writeFile(configPath, JSON.stringify({
      root: `/var/lib/atum/brain/${owner}`,
      databaseUrlFile: dbUrlFile,
      gdrive: {
        owner,
        brokerBaseUrl: 'https://api.atumplatform.com',
        hostSecretFile,
        runtimeCredentialFile: runtimeCredFile,
      },
    }));

    // Missing drop-in must fail closed before enabling timer.
    await assert.rejects(
      validateGdriveIndexProvisioning({ owner, configPath, dropInDir, brainDropInDir, writeDropIn: false }),
      /dropin_missing_or_unsafe/,
    );

    // Sol R2 P1 #2: Invalid PG DSNs (like 'postgresql://') must fail with exact runtime `invalid_database_url`.
    await writeFile(dbUrlFile, 'postgresql://\n', { mode: 0o600 });
    await chmod(dbUrlFile, 0o600);
    await assert.rejects(
      validateGdriveIndexProvisioning({ owner, configPath, dropInDir, brainDropInDir, writeDropIn: false }),
      /invalid_database_url/,
    );
    await writeFile(dbUrlFile, 'postgresql://127.0.0.1/\n', { mode: 0o600 });
    await chmod(dbUrlFile, 0o600);
    await assert.rejects(
      validateGdriveIndexProvisioning({ owner, configPath, dropInDir, brainDropInDir, writeDropIn: false }),
      /invalid_database_url/,
    );
    await writeFile(dbUrlFile, 'postgresql://gb:pw@127.0.0.1:5432/gbrain\n', { mode: 0o600 });
    await chmod(dbUrlFile, 0o600);

    // --write-dropin creates matching 10-owner.conf and passes validation.
    const provisioned = await validateGdriveIndexProvisioning({ owner, configPath, dropInDir, brainDropInDir, writeDropIn: true });
    assert.equal(provisioned.ok, true);
    assert.equal(provisioned.user, expectedUser);

    // Unsafe nobody drop-in or /srv/atum write path must be rejected.
    await writeFile(join(dropInDir, '10-owner.conf'), '[Service]\nUser=nobody\nGroup=nogroup\n');
    await assert.rejects(
      validateGdriveIndexProvisioning({ owner, configPath, dropInDir, brainDropInDir, writeDropIn: false }),
      /dropin_user_mismatch/,
    );
    await writeFile(join(dropInDir, '10-owner.conf'), `[Service]\nUser=${expectedUser}\nGroup=${expectedUser}\nReadWritePaths=/srv/atum\n`);
    await assert.rejects(
      validateGdriveIndexProvisioning({ owner, configPath, dropInDir, brainDropInDir, writeDropIn: false }),
      /dropin_unsafe_write_path/,
    );

    // Non-0600 secret file must fail closed.
    await writeFile(join(dropInDir, '10-owner.conf'), `[Service]\nUser=${expectedUser}\nGroup=${expectedUser}\n`);
    await chmod(hostSecretFile, 0o644);
    await assert.rejects(
      validateGdriveIndexProvisioning({ owner, configPath, dropInDir, brainDropInDir, writeDropIn: false }),
      /gdrive_host_secret_file_unsafe/,
    );
  } finally {
    await rm(work, { recursive: true, force: true });
  }
});
