import assert from 'node:assert/strict';
import test from 'node:test';
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { chmod, mkdir, mkdtemp, readFile, realpath, rm, unlink, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  DriveBrain,
  MATRIX_SOURCE_ID,
  MATRIX_STATE_FILE,
  MatrixBrainIndexer,
  MatrixMemoryControl,
  PIN_PATH,
  findFreeLoopbackPort,
  readDriveBrainPin,
  revokeMatrixOAuthClients,
} from '../src/index.mjs';
import { loadCliServiceConfig, runDriveBrainService, runMatrixCliCommand } from '../src/cli.mjs';
import { platformKey } from '../../local-brain/src/pin.mjs';

const OWNER_A = '61000000-0000-4000-8000-000000000001';
const AGENT_A = '62000000-0000-4000-8000-000000000001';
const BASE_TS = 1_796_000_000_000;
const TEST_BOOTSTRAP_TOKEN = 'c'.repeat(64);

class FakeGateControlPort {
  #rows = new Map();
  readCalls = 0;

  constructor(initialRows = {}) {
    for (const [owner, row] of Object.entries(initialRows)) {
      this.#rows.set(owner, { owner, ...row });
    }
  }

  async open() {}
  async close() {}

  async readGate(owner) {
    this.readCalls += 1;
    const row = this.#rows.get(owner);
    return row ? structuredClone(row) : null;
  }

  async read(owner) {
    return this.readGate(owner);
  }

  setRow(owner, row) {
    if (row === null) this.#rows.delete(owner);
    else this.#rows.set(owner, { owner, ...row });
  }
}

async function createFakeGbrain(dir, {
  listPagesExtraSlugFile = null,
  listPagesTruncatedFile = null,
} = {}) {
  const binaryPath = join(dir, 'gbrain-g1-fake.mjs');
  const logPath = join(dir, 'gbrain-g1-events.jsonl');
  const script = `#!${process.execPath}
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import { appendFileSync, existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';

const logPath = ${JSON.stringify(logPath)};
const listPagesExtraSlugFile = ${JSON.stringify(listPagesExtraSlugFile)};
const listPagesTruncatedFile = ${JSON.stringify(listPagesTruncatedFile)};
const args = process.argv.slice(2);
const cmd = args[0];
const home = process.env.GBRAIN_HOME || process.cwd();
const cfgDir = join(home, '.gbrain');
const cfgPath = join(cfgDir, 'config.json');
const storeKey = createHash('sha256').update(process.env.GBRAIN_DATABASE_URL || 'pglite').digest('hex').slice(0, 12);
const sourcesPath = join(cfgDir, 'sources-' + storeKey + '.json');

function record(entry) {
  appendFileSync(logPath, JSON.stringify({ cmd, args, pid: process.pid, ...entry }) + '\\n');
}
function loadSources() {
  return existsSync(sourcesPath)
    ? JSON.parse(readFileSync(sourcesPath, 'utf8'))
    : [{ id: 'default', name: 'default', page_count: 0, pages: {}, deleted_pages: {}, versions: {} }];
}
function saveSources(sources) {
  mkdirSync(dirname(sourcesPath), { recursive: true });
  writeFileSync(sourcesPath, JSON.stringify(sources, null, 2));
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
  const wordChars = '\\\\p{Ll}\\\\p{Lm}\\\\p{Lo}\\\\p{M}\\\\p{N}';
  const keepRe = new RegExp('[^' + wordChars + '.\\\\s_\\\\-]', 'gu');
  return relPath
    .replace(/\\.mdx?$/i, '')
    .split('/')
    .map(seg => seg.normalize('NFD').replace(/[\\u0300-\\u036f]/g, '').normalize('NFC').toLowerCase().replace(keepRe, '').replace(/[\\s]+/g, '-').replace(/-+/g, '-').replace(/^-|-$/g, ''))
    .filter(Boolean)
    .join('/');
}
function parseCallTokens(rest) {
  let cliSource = null;
  const positional = [];
  for (let i = 0; i < rest.length; i += 1) {
    if (rest[i] === '--source') { cliSource = rest[i + 1]; i += 1; continue; }
    if (rest[i].startsWith('--source=')) { cliSource = rest[i].slice('--source='.length); continue; }
    positional.push(rest[i]);
  }
  return { cliSource, tool: positional[0], payload: positional[1] ? JSON.parse(positional[1]) : {} };
}

if (cmd === 'init') {
  mkdirSync(cfgDir, { recursive: true });
  writeFileSync(cfgPath, JSON.stringify({ engine: 'postgres', embedding_disabled: true }));
  record({ action: 'init' });
  process.stdout.write(JSON.stringify({ status: 'ok' }) + '\\n');
} else if (cmd === 'config' && args[1] === 'set') {
  record({ action: 'config_set', key: args[2], value: args[3] });
  process.stdout.write('ok\\n');
} else if (cmd === 'serve' && args.includes('--http')) {
  const port = Number(args[args.indexOf('--port') + 1]);
  const server = createServer(async (req, res) => {
    const pathname = (req.url || '/').split('?')[0];
    if (req.method === 'GET' && pathname === '/health') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ ok: true, pid: process.pid }) + '\\n');
      return;
    }
    res.writeHead(404);
    res.end();
  });
  server.listen(port, '127.0.0.1', () => {
    record({ action: 'serve_http_listening', port });
  });
  const shutdown = () => {
    server.closeAllConnections?.();
    server.close(() => process.exit(0));
  };
  process.on('SIGTERM', shutdown);
  process.on('SIGINT', shutdown);
} else if (cmd === 'sources' && args[1] === 'list') {
  process.stdout.write(JSON.stringify({ sources: loadSources() }) + '\\n');
} else if (cmd === 'sources' && args[1] === 'add') {
  const sources = loadSources();
  const id = args[2];
  const pathIdx = args.indexOf('--path');
  const stagePath = pathIdx >= 0 ? args[pathIdx + 1] : null;
  if (!sources.some(s => s.id === id)) {
    sources.push({ id, name: id, local_path: stagePath, path: stagePath, page_count: 0, pages: {}, deleted_pages: {}, versions: {} });
    saveSources(sources);
  }
  process.stdout.write(JSON.stringify({ added: id }) + '\\n');
} else if (cmd === 'import') {
  const stageDir = args[1];
  const sourceIdx = args.indexOf('--source');
  const source = sourceIdx >= 0 ? args[sourceIdx + 1] : 'default';
  const noEmbed = args.includes('--no-embed');
  const sources = loadSources();
  const target = sources.find(s => s.id === source);
  if (!target) { process.stderr.write('unknown_source'); process.exit(1); }
  const files = walkMarkdown(stageDir);
  target.pages = target.pages || {};
  target.deleted_pages = target.deleted_pages || {};
  target.versions = target.versions || {};
  for (const file of files) {
    const slug = deriveSlug(file.relPath);
    const content = readFileSync(file.fullPath, 'utf8');
    target.pages[slug] = { relPath: file.relPath, compiled_truth: content };
    delete target.deleted_pages[slug];
    const history = Array.isArray(target.versions[slug]) ? target.versions[slug] : [];
    history.push({ id: history.length + 1, snapshot_at: new Date().toISOString(), compiled_truth: content });
    target.versions[slug] = history;
  }
  target.page_count = Object.keys(target.pages).length;
  saveSources(sources);
  record({ action: 'import', source, imported: files.length, noEmbed });
  process.stdout.write(JSON.stringify({ status: 'success', imported: files.length, skipped: 0, errors: 0 }) + '\\n');
} else if (cmd === 'call') {
  const { cliSource, tool, payload } = parseCallTokens(args.slice(1));
  if (tool === 'list_pages') {
    const sourceId = payload.source_id || cliSource || 'default';
    const target = loadSources().find(s => s.id === sourceId);
    const pages = Object.keys(target?.pages ?? {}).map(slug => ({ slug, source_id: sourceId }));
    if (!payload.slug_prefix || !payload.include_deleted) throw Error('missing_native_prefix_or_deleted');
    if (listPagesExtraSlugFile && existsSync(listPagesExtraSlugFile)) {
      const extraSlug = readFileSync(listPagesExtraSlugFile, 'utf8').trim();
      if (extraSlug && !pages.some(p => p.slug === extraSlug)) pages.push({ slug: extraSlug, source_id: sourceId });
    }
    const truncated = Boolean(listPagesTruncatedFile && existsSync(listPagesTruncatedFile));
    const matching = pages.filter(p => p.slug.startsWith(payload.slug_prefix));
    if (truncated && readFileSync(listPagesTruncatedFile, 'utf8') === 'malformed') {
      process.stdout.write(JSON.stringify([{}]));
    } else if (truncated && readFileSync(listPagesTruncatedFile, 'utf8') === 'full') {
      const rows = Array.from({ length: 100 }, (_, i) => ({ slug: 'other/' + i, source_id: sourceId }));
      process.stdout.write(JSON.stringify(payload.offset ? [{}] : rows));
    } else {
      record({ action: 'list_pages', sourceId, count: matching.length, truncated });
      process.stdout.write(JSON.stringify(truncated ? { pages: matching, has_more: true } : matching));
    }
  } else if (tool === 'get_page') {
    const sourceId = payload.source_id || cliSource || 'default';
    const target = loadSources().find(s => s.id === sourceId);
    const page = target?.pages?.[payload.slug] ?? (payload.include_deleted ? target?.deleted_pages?.[payload.slug] : null);
    if (!page) { process.stderr.write('Page "' + payload.slug + '" not found'); process.exit(1); }
    process.stdout.write(JSON.stringify({ slug: payload.slug, source_id: sourceId, compiled_truth: page.compiled_truth }) + '\\n');
  } else if (tool === 'delete_page') {
    const sourceId = payload.source_id || cliSource || 'default';
    const sources = loadSources();
    const target = sources.find(s => s.id === sourceId);
    const live = target?.pages?.[payload.slug];
    const tombstone = target?.deleted_pages?.[payload.slug];
    if (!live && !tombstone) { process.stderr.write('Page "' + payload.slug + '" not found'); process.exit(1); }
    delete target.pages[payload.slug];
    if (target.deleted_pages) delete target.deleted_pages[payload.slug];
    if (payload.purge === true && target.versions) delete target.versions[payload.slug];
    target.page_count = Object.keys(target.pages).length;
    saveSources(sources);
    record({ action: 'delete_page', sourceId, slug: payload.slug, purge: payload.purge === true });
    process.stdout.write(JSON.stringify({ status: 'purged', purged: true, slug: payload.slug, source_id: sourceId }) + '\\n');
  } else if (tool === 'get_versions') {
    const sourceId = cliSource || 'default';
    const target = loadSources().find(s => s.id === sourceId);
    process.stdout.write(JSON.stringify(target?.versions?.[payload.slug] ?? []) + '\\n');
  } else if (tool === 'search') {
    const sourceId = payload.source_id || cliSource || 'default';
    const target = loadSources().find(s => s.id === sourceId);
    const q = String(payload.query || '').toLowerCase();
    const results = Object.entries(target?.pages ?? {})
      .filter(([, p]) => !q || String(p.compiled_truth || '').toLowerCase().includes(q))
      .map(([slug, p]) => ({ slug, source_id: sourceId, compiled_truth: p.compiled_truth }));
    process.stdout.write(JSON.stringify({ results }) + '\\n');
  } else {
    process.stderr.write('unsupported_tool:' + tool);
    process.exit(1);
  }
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

function makeMessageItem({ roomId, roomKind = 'agent', roomLabel = 'Chat', eventId, body, ts, policyEpoch = 1 }) {
  return {
    roomLabel,
    record: {
      event: {
        event_id: eventId,
        type: 'm.room.message',
        sender: '@owner:matrix.test',
        origin_server_ts: ts,
        content: { msgtype: 'm.text', body },
      },
    },
    decision: {
      action: 'ingest',
      roomId,
      roomKind,
      revision: 1,
      observedTime: ts + 10,
      authorKind: 'owner',
      policyEpoch,
      visibility: 'joined',
      accountFence: false,
      googleDerived: false,
      ...(roomKind === 'agent' ? { agentPrincipal: AGENT_A } : {}),
    },
  };
}

function makeSuppressItem({ roomId, roomKind = 'agent', cause = 'opted_out', policyEpoch = 1, occurredAt = BASE_TS + 5000 }) {
  return {
    decision: {
      action: 'suppress',
      roomId,
      roomKind,
      cause,
      policyEpoch,
      occurredAt,
      ...(roomKind === 'agent' ? { agentPrincipal: AGENT_A } : {}),
    },
  };
}

test('Wave G1 (T1.7): expectedRevision is mandatory across MatrixBrainIndexer.applyBatch and CLI matrix-ingest', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-g1-t17-')));
  const driveRoot = join(work, 'drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const matrixStage = join(serviceRoot, 'matrix-stage');
  const matrixState = join(serviceRoot, 'matrix-state');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_g1_t17';
  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'doc.md'), '# Doc\nhello\n');

  const { binaryPath, pinPath } = await createFakeGbrain(work);
  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveRoot,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    databaseUrl: dbUrl,
    pinPath,
  });
  await brain.open();
  await brain.index();

  const controlPort = new FakeGateControlPort({ [OWNER_A]: { state: 'on', revision: 4, purgeDebt: false } });
  const control = new MatrixMemoryControl({
    owner: OWNER_A,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths: await brain.getProtectedPathsForMatrix(),
    control: controlPort,
  });
  await control.open();

  const indexer = new MatrixBrainIndexer({
    owner: OWNER_A,
    stageRoot: matrixStage,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths: await brain.getProtectedPathsForMatrix(),
    control,
    gbrain: brain,
  });

  try {
    await assert.rejects(indexer.applyBatch([]), /expected_revision_required/);
    await assert.rejects(indexer.applyBatch([], { expectedRevision: 0 }), /invalid_expected_revision/);
    await assert.rejects(indexer.applyBatch([], { expectedRevision: 3 }), /stale_control_revision/);

    const ok = await indexer.applyBatch([], { expectedRevision: 4 });
    assert.equal(ok.ok, true);
    assert.equal(ok.revision, 4);

    // CLI matrix-ingest without expectedRevision is refused fail-closed.
    const cliBatchPath = join(work, 'cli-no-rev.json');
    await writeFile(cliBatchPath, JSON.stringify({ owner: OWNER_A, accountId: OWNER_A, principalId: OWNER_A, items: [] }), { mode: 0o600 });
    await assert.rejects(
      runMatrixCliCommand('matrix-ingest', {
        root: join(work, 'cli-root'),
        brain: nativeBrainDir,
        driveRoot,
        driveBase: 'https://drive.atum.test/files',
        binary: binaryPath,
        databaseUrl: 'postgresql://atum:secret@127.0.0.1:5432/atum_g1_t17_cli',
        matrix: { enabled: true, owner: OWNER_A },
      }, { pinPath, control: new FakeGateControlPort({ [OWNER_A]: { state: 'on', revision: 4 } }), batchFile: cliBatchPath }),
      /expected_revision_required/,
    );
  } finally {
    await control.close();
    await brain.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('Wave G1 (T1.8, T1.12, §4.3): purgeVerified with prefix listing after local state wipe, preserved sink_epoch, unverified fail-closed, sticky tombstone, and $0 --no-embed', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-g1-purge-')));
  const driveRoot = join(work, 'drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const matrixStage = join(serviceRoot, 'matrix-stage');
  const matrixState = join(serviceRoot, 'matrix-state');
  const listPagesExtraSlugFile = join(work, 'extra-slug.flag');
  const listPagesTruncatedFile = join(work, 'truncated.flag');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_g1_purge';
  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'keep.md'), '# Keep\nDRIVE-KEEP\n');

  const { binaryPath, pinPath, logPath } = await createFakeGbrain(work, {
    listPagesExtraSlugFile,
    listPagesTruncatedFile,
  });
  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveRoot,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    databaseUrl: dbUrl,
    pinPath,
  });
  await brain.open();
  await brain.index();

  const controlPort = new FakeGateControlPort({ [OWNER_A]: { state: 'on', revision: 2, purgeDebt: false } });
  const protectedPaths = await brain.getProtectedPathsForMatrix();
  const control = new MatrixMemoryControl({
    owner: OWNER_A,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths,
    control: controlPort,
  });
  await control.open();

  const indexer = new MatrixBrainIndexer({
    owner: OWNER_A,
    stageRoot: matrixStage,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths,
    control,
    gbrain: brain,
  });

  const roomTarget = '!incognito-target:matrix.test';
  const roomControl = '!control-keep:matrix.test';
  const roomTombstone = '!tombstone-room:matrix.test';

  try {
    const b1 = await indexer.applyBatch([
      makeMessageItem({ roomId: roomTarget, eventId: '$t1', body: 'SECRET-X-MUST-PURGE', ts: BASE_TS + 100, policyEpoch: 4 }),
      makeMessageItem({ roomId: roomControl, eventId: '$c1', body: 'CONTROL-ROOM-SURVIVES', ts: BASE_TS + 200, policyEpoch: 1 }),
      makeMessageItem({ roomId: roomTombstone, eventId: '$d1', body: 'TOMBSTONE-ORIG-TEXT', ts: BASE_TS + 300, policyEpoch: 2 }),
    ], { expectedRevision: 2 });
    assert.equal(b1.activePages, 3);
    assert.equal(b1.purgeVerified, false);

    const events1 = (await readFile(logPath, 'utf8')).trim().split('\n').map(l => JSON.parse(l));
    assert.ok(events1.some(e => e.action === 'import' && e.source === 'matrix' && e.noEmbed === true),
      'Matrix import MUST preserve $0 --no-embed guarantee');

    const targetSlug = (await indexer.query('SECRET-X-MUST-PURGE')).results[0].slug;

    await unlink(join(matrixState, MATRIX_STATE_FILE));
    assert.equal(existsSync(join(matrixState, MATRIX_STATE_FILE)), false);

    await writeFile(listPagesExtraSlugFile, `${targetSlug}-ghost`);
    const unverifiedRes = await indexer.applyBatch([
      makeSuppressItem({ roomId: roomTarget, cause: 'opted_out', policyEpoch: 4 }),
    ], { expectedRevision: 2 });
    assert.equal(unverifiedRes.purgeVerified, false);
    assert.equal(unverifiedRes.sinkEpoch, 4);
    assert.deepEqual(unverifiedRes.roomPurges[roomTarget].remainingSlugs, [`${targetSlug}-ghost`]);
    await unlink(listPagesExtraSlugFile);

    for (const shape of ['1', 'malformed', 'full']) {
      await writeFile(listPagesTruncatedFile, shape);
      await assert.rejects(
        indexer.applyBatch([makeSuppressItem({ roomId: roomTarget, cause: 'opted_out', policyEpoch: 4 })], { expectedRevision: 2 }),
        /matrix_redaction_purge_failed/,
      );
    }
    await unlink(listPagesTruncatedFile);

    const verifiedRes = await indexer.applyBatch([
      makeSuppressItem({ roomId: roomTarget, cause: 'opted_out', policyEpoch: 2 }),
    ], { expectedRevision: 2 });
    assert.equal(verifiedRes.purgeVerified, true);
    assert.equal(verifiedRes.sinkEpoch, 4);
    assert.equal((await indexer.query('SECRET-X-MUST-PURGE')).results.length, 0);
    assert.equal((await brain.getPageVersions(MATRIX_SOURCE_ID, targetSlug)).length, 0);
    assert.equal((await indexer.query('CONTROL-ROOM-SURVIVES')).results.length, 1);

    const staleAttempt = await indexer.applyBatch([
      makeMessageItem({ roomId: roomTarget, eventId: '$stale-3', body: 'STALE-EPOCH-3', ts: BASE_TS + 600, policyEpoch: 3 }),
      makeMessageItem({ roomId: roomTarget, eventId: '$stale-4', body: 'STALE-EPOCH-4', ts: BASE_TS + 700, policyEpoch: 4 }),
    ], { expectedRevision: 2 });
    assert.equal(staleAttempt.counts.staleEpoch, 2);

    const resumed = await indexer.applyBatch([
      makeMessageItem({ roomId: roomTarget, eventId: '$fresh-5', body: 'POST-OFF-RESUMED-Y', ts: BASE_TS + 800, policyEpoch: 5 }),
    ], { expectedRevision: 2 });
    assert.equal(resumed.counts.ingested, 1);
    assert.equal((await indexer.query('POST-OFF-RESUMED-Y')).results.length, 1);

    const delRes = await indexer.applyBatch([
      makeSuppressItem({ roomId: roomTombstone, cause: 'tombstoned', policyEpoch: 3 }),
    ], { expectedRevision: 2 });
    assert.equal(delRes.purgeVerified, true);
    assert.equal(delRes.roomPurges[roomTombstone].tombstoned, true);

    const optOutAfterDel = await indexer.applyBatch([
      makeSuppressItem({ roomId: roomTombstone, cause: 'opted_out', policyEpoch: 4 }),
    ], { expectedRevision: 2 });
    assert.equal(optOutAfterDel.roomPurges[roomTombstone].tombstoned, true);

    const resurrectAttempt = await indexer.applyBatch([
      makeMessageItem({ roomId: roomTombstone, eventId: '$resurrect', body: 'RESURRECTED-TOMBSTONE-FORBIDDEN', ts: BASE_TS + 900, policyEpoch: 5 }),
    ], { expectedRevision: 2 });
    assert.equal(resurrectAttempt.counts.staleEpoch, 1);
    assert.equal(resurrectAttempt.counts.ingested, 0);
  } finally {
    await control.close();
    await brain.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('Wave G1 Option A: native revokeMatrixOAuthClients revokes ONLY matrix clients and runDriveBrainService binds config.port directly with zero proxy', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-g1-native-oauth-')));
  const driveRoot = join(work, 'drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const tokenFile = join(work, 'bootstrap.token');
  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'note.md'), '# Note\nDIRECT-SERVE\n');
  await writeFile(tokenFile, TEST_BOOTSTRAP_TOKEN, { mode: 0o600 });

  // 1. Verify native /admin/api/revoke-client revokes ONLY matrix clients, leaving Drive/Google/Notes untouched.
  const revoked = [];
  const adminServer = createServer(async (req, res) => {
    const pathname = (req.url || '/').split('?')[0];
    const chunks = [];
    for await (const c of req) chunks.push(c);
    const body = chunks.length ? JSON.parse(Buffer.concat(chunks).toString('utf8')) : {};
    if (req.method === 'POST' && pathname === '/admin/login') {
      if (body.token !== TEST_BOOTSTRAP_TOKEN) { res.writeHead(401); res.end(); return; }
      res.writeHead(200, { 'content-type': 'application/json', 'set-cookie': 'gbrain_admin=sess123; HttpOnly' });
      res.end(JSON.stringify({ ok: true }));
      return;
    }
    if (req.headers.cookie !== 'gbrain_admin=sess123') { res.writeHead(401); res.end(); return; }
    if (req.method === 'GET' && pathname === '/admin/api/clients') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        clients: [
          { clientId: 'cid-drive', source: 'drive-brain', federatedRead: ['drive-brain', 'default', 'notes'] },
          { clientId: 'cid-google', source: 'gdrive', federatedRead: ['gdrive'] },
          { clientId: 'cid-notes', source: 'notes', federatedRead: ['notes'] },
          { client_id: 'cid-legacy', grant: { sourceId: 'drive-brain', federatedRead: ['drive-brain', 'matrix'] } },
          { client_id: 'cid-matrix', status: 'active', grant: { clientId: 'cid-matrix', sourceId: 'matrix', federatedRead: ['matrix'] } },
          { client_id: 'cid-retired', status: 'revoked', grant: { sourceId: 'matrix', revoked: true } },
          { clientId: 'cid-already-revoked', source: 'matrix', revoked: true },
        ],
      }));
      return;
    }
    if (req.method === 'POST' && pathname === '/admin/api/revoke-client') {
      revoked.push(body.clientId);
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ revoked: true }));
      return;
    }
    res.writeHead(404);
    res.end();
  });
  await new Promise(resolve => adminServer.listen(0, '127.0.0.1', resolve));
  const adminPort = adminServer.address().port;

  try {
    const res = await revokeMatrixOAuthClients({
      baseUrl: `http://127.0.0.1:${adminPort}`,
      bootstrapToken: TEST_BOOTSTRAP_TOKEN,
    });
    assert.deepEqual(res.revokedClientIds, ['cid-matrix']);
    assert.deepEqual(revoked, ['cid-matrix']);
    await assert.rejects(
      revokeMatrixOAuthClients({ baseUrl: `http://127.0.0.1:${adminPort}`, bootstrapToken: TEST_BOOTSTRAP_TOKEN, source: 'drive-brain' }),
      /provenance_boundary_violation/,
    );

    // 2. Verify runDriveBrainService binds native `gbrain serve --http` directly on config.port even with matrix config present.
    const { binaryPath, pinPath, logPath } = await createFakeGbrain(work);
    const servicePort = await findFreeLoopbackPort();
    const healthPort = await findFreeLoopbackPort();
    const abort = new AbortController();
    const svcPromise = runDriveBrainService({
      root: serviceRoot,
      brain: nativeBrainDir,
      driveRoot,
      driveBase: 'https://drive.atum.test/files',
      binary: binaryPath,
      databaseUrl: 'postgresql://atum:secret@127.0.0.1:5432/atum_g1_direct_serve',
      port: servicePort,
      healthPort,
      publicUrl: 'https://brain.atum.test',
      bootstrapTokenFile: tokenFile,
      pollIntervalMs: 60_000,
      matrix: { enabled: true, owner: OWNER_A },
    }, { signal: abort.signal, pinPath, logError: () => {} });
    try {
      const deadline = Date.now() + 10_000;
      let ok = false;
      while (Date.now() < deadline && !ok) {
        try {
          const h = await fetch(`http://127.0.0.1:${healthPort}/healthz`, { signal: AbortSignal.timeout(500) });
          if (h.status === 200) ok = true;
        } catch {}
        if (!ok) await new Promise(r => setTimeout(r, 50));
      }
      assert.equal(ok, true, 'service must reach /healthz 200 directly');
      const events = (await readFile(logPath, 'utf8')).trim().split('\n').map(l => JSON.parse(l));
      const listenEvent = events.find(e => e.action === 'serve_http_listening');
      assert.equal(listenEvent?.port, servicePort, 'native gbrain serve must bind config.port directly with zero MCP proxy');
    } finally {
      abort.abort();
      await svcPromise.catch(() => {});
    }
  } finally {
    await new Promise(resolve => adminServer.close(() => resolve()));
    await rm(work, { recursive: true, force: true });
  }
});

test('Matrix admin fails closed on missing cookie or negative acknowledgement and retries after durable Forget', async t => {
  const stateDir = await realpath(await mkdtemp(join(tmpdir(), 'matrix-admin-retry-')));
  t.after(() => rm(stateDir, { recursive: true, force: true }));
  let cookie = false;
  let confirmed = false;
  let purges = 0;
  let attempts = 0;
  const revoke = () => revokeMatrixOAuthClients({
    baseUrl: 'http://127.0.0.1:1234', bootstrapToken: TEST_BOOTSTRAP_TOKEN,
    fetchImpl: async (url, options) => {
      if (url.endsWith('/admin/login')) return Response.json({ ok: true },
        { headers: cookie ? { 'set-cookie': 'gbrain_admin=fixture; HttpOnly' } : {} });
      assert.equal(options.headers.cookie, 'gbrain_admin=fixture');
      if (url.endsWith('/admin/api/clients')) return Response.json({ clients: [
        { client_id: 'm', grant: { sourceId: 'matrix', federatedRead: ['matrix'] } },
      ] });
      attempts++;
      return Response.json({ revoked: confirmed });
    },
  });
  await assert.rejects(revoke(), { detail: 'admin_login_failed' });
  cookie = true;
  const options = {
    owner: OWNER_A, stateDir, control: { read: async () => ({ owner: OWNER_A, state: 'forgotten', revision: 8 }) },
    onRevokeClient: revoke, onForget: async () => { purges++; },
  };
  const first = new MatrixMemoryControl(options);
  await assert.rejects(first.open(), { detail: 'admin_revoke_failed' });
  await first.close();
  confirmed = true;
  const restarted = new MatrixMemoryControl(options);
  assert.equal((await restarted.open()).terminalForgotten, true);
  await restarted.close();
  assert.equal(purges, 1);
  assert.equal(attempts, 2);
});

test('service and matrix-ingest accept legacy owner config without opening retired credentials', async t => {
  const dir = await realpath(await mkdtemp(join(tmpdir(), 'brain-legacy-')));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const path = join(dir, 'owner.json');
  const legacy = {
    mode: 'pglite', port: 17432, upstreamPort: 17433, noteEffectsEnabled: true,
    matrixIngestTokenFile: join(dir, 'retired'), matrixControlDbUrlFile: join(dir, 'control'),
    workProjectsOnly: true, matrix: { owner: OWNER_A, enabled: true, upstreamPort: 17433 },
  };
  await writeFile(path, JSON.stringify(legacy));
  assert.deepEqual(await loadCliServiceConfig([path]), legacy);
  assert.deepEqual(await loadCliServiceConfig(['matrix-ingest', '--batch-file', join(dir, 'batch'), path]), legacy);
});
