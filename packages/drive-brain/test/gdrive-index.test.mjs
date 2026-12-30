import assert from 'node:assert/strict';
import test from 'node:test';
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { chmod, mkdir, mkdtemp, readdir, readFile, realpath, rm, symlink, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  DriveBrain,
  GOOGLE_PROVENANCE_TAG,
  GDRIVE_CHECKPOINT_SCHEMA,
  GDRIVE_INDEX_STATES,
  GDRIVE_STATE_SCHEMA,
  GdriveIndexer,
  MAX_BOUNDED_SLUG_LENGTH,
  MAX_GBRAIN_SLUG_LENGTH,
  MAX_STAGED_SEGMENT_BYTES,
  PIN_PATH,
  assertGdriveStageIsolation,
  boundStagedPath,
  buildGoogleCataloguePages,
  createShellGoogleDriveBroker,
  deriveSlug,
  hasValidStagedLeadingFrontmatter,
  parseGoogleCataloguePagePath,
  preflightGdriveDisk,
  readDriveBrainPin,
  scanDriveEntries,
  validateRelativePath,
} from '../src/index.mjs';
import { parseCliArgs, runGdriveCliCommand } from '../src/cli.mjs';
import { platformKey } from '../../local-brain/src/pin.mjs';

const TEST_OWNER = '47300000-0000-4000-8000-000000000091';
const TEST_AGENT = '47300000-0000-4000-8000-000000000092';
const TEST_COMPUTER = '47300000-0000-4000-8000-000000000093';
const TEST_INCARNATION = '47300000-0000-4000-8000-000000000094';
const TEST_PROCESS = 'c'.repeat(64);
const TEST_HOST_SECRET = 'synthetic-gdrive-host-secret';
const TEST_RUNTIME_CRED = 'synthetic-gdrive-runtime-cred';

const HEALTHY_STATFS = async () => ({
  bsize: 4096,
  blocks: 25_000_000, // ~100 GiB
  bavail: 10_000_000, // ~40 GiB (40%)
});

async function startHttpMock(handler) {
  const server = createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const rawBody = Buffer.concat(chunks).toString('utf8');
    let jsonBody = null;
    if (rawBody) {
      try { jsonBody = JSON.parse(rawBody); } catch { jsonBody = null; }
    }
    try {
      await handler(req, res, { rawBody, jsonBody });
    } catch (error) {
      if (!res.headersSent) {
        res.writeHead(500, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ error: String(error?.message ?? error) }));
      }
    }
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  return {
    baseUrl: `http://127.0.0.1:${port}`,
    close: () => new Promise(resolve => server.close(() => resolve())),
  };
}

async function createFakeGbrain(dir, { failRemoveSourceFile = null } = {}) {
  const binaryPath = join(dir, 'gbrain-gdrive-fake.mjs');
  const logPath = join(dir, 'gbrain-events.jsonl');
  const script = `#!${process.execPath}
import { createHash } from 'node:crypto';
import { appendFileSync, existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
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
    .map(seg => seg.normalize('NFD').replace(/[\\u0300-\\u036f\\u0591-\\u05c7]/g, '').normalize('NFC')
      .replace(/[\\uFE00-\\uFE0F\\u{E0100}-\\u{E01EF}]/gu, '').toLowerCase()
      .replace(keepRe, '').replace(/[\\s]+/g, '-').replace(/-+/g, '-').replace(/^-|-$/g, ''))
    .filter(Boolean)
    .join('/');
}

if (cmd === 'init') {
  mkdirSync(cfgDir, { recursive: true });
  writeFileSync(cfgPath, JSON.stringify({ engine: 'postgres' }));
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
  const yes = args.includes('--yes');
  const confirmDestructive = args.includes('--confirm-destructive');
  const sources = loadSources();
  const exists = sources.some(s => s.id === id);
  if (!exists) {
    record({ action: 'sources_remove_not_found', source: id, yes, confirmDestructive });
    process.stderr.write('Source "' + id + '" not found.\\n');
    process.exit(4);
  }
  if (!yes || !confirmDestructive) {
    record({ action: 'sources_remove_unconfirmed', source: id, yes, confirmDestructive });
    process.stderr.write('Refusing to remove without --yes and --confirm-destructive.\\n');
    process.exit(5);
  }
  if (failRemoveSourceFile && existsSync(failRemoveSourceFile)) {
    const blocked = readFileSync(failRemoveSourceFile, 'utf8').trim();
    if (blocked === 'ALL' || blocked === id) {
      record({ action: 'sources_remove_failed_injected', source: id, yes, confirmDestructive });
      process.stderr.write('injected_sources_remove_failure\\n');
      process.exit(5);
    }
  }
  saveSources(sources.filter(s => s.id !== id));
  record({ action: 'sources_remove', source: id, yes, confirmDestructive });
  process.stdout.write(JSON.stringify({ removed: id }) + '\\n');
} else if (cmd === 'import') {
  const stageDir = args[1];
  const sourceIdx = args.indexOf('--source');
  const source = sourceIdx >= 0 ? args[sourceIdx + 1] : 'default';
  const sources = loadSources();
  const target = sources.find(s => s.id === source);
  if (!target) {
    process.stderr.write('unknown_source');
    process.exit(1);
  }
  const files = walkMarkdown(stageDir);
  target.pages = target.pages || {};
  let importedCount = 0;
  let errorCount = 0;
  const slugErrors = [];
  for (const file of files) {
    const slug = deriveSlug(file.relPath);
    if (slug.length > 255) {
      errorCount += 1;
      slugErrors.push('The page slug is ' + slug.length + ' characters; a slug can be at most 255, so the page was not written.');
      continue;
    }
    target.pages[slug] = { relPath: file.relPath, compiled_truth: readFileSync(file.fullPath, 'utf8') };
    importedCount += 1;
  }
  target.page_count = Object.keys(target.pages).length;
  saveSources(sources);
  record({ action: 'import', source, imported: importedCount, errors: errorCount, totalPages: target.page_count });
  process.stdout.write(JSON.stringify({
    status: errorCount > 0 ? 'error' : 'success',
    imported: importedCount,
    skipped: 0,
    errors: errorCount,
    ...(slugErrors.length > 0 ? { errorMessages: slugErrors } : {}),
  }) + '\\n');
} else if (cmd === 'call' && args[1] === 'list_pages') {
  const payload = JSON.parse(args[2]);
  const sourceId = payload.source_id || 'default';
  const target = loadSources().find(s => s.id === sourceId);
  const pages = Object.keys(target?.pages ?? {}).map(slug => ({ slug, source_id: sourceId }));
  record({ action: 'list_pages', sourceId, count: pages.length });
  process.stdout.write(JSON.stringify({ pages }) + '\\n');
} else if (cmd === 'call' && args[1] === 'get_page') {
  const payload = JSON.parse(args[2]);
  const sourceId = payload.source_id || 'default';
  const target = loadSources().find(s => s.id === sourceId);
  const page = target?.pages?.[payload.slug];
  if (!page) {
    process.stderr.write('Page "' + payload.slug + '" not found');
    process.exit(1);
  }
  process.stdout.write(JSON.stringify({ slug: payload.slug, source_id: sourceId, compiled_truth: page.compiled_truth }) + '\\n');
} else if (cmd === 'call' && args[1] === 'delete_page') {
  const payload = JSON.parse(args[2]);
  const sourceId = payload.source_id || 'default';
  const sources = loadSources();
  const target = sources.find(s => s.id === sourceId);
  if (!target?.pages?.[payload.slug]) {
    process.stderr.write('Page "' + payload.slug + '" not found');
    process.exit(1);
  }
  delete target.pages[payload.slug];
  target.page_count = Object.keys(target.pages).length;
  saveSources(sources);
  record({ action: 'delete_page', sourceId, slug: payload.slug });
  process.stdout.write(JSON.stringify({ deleted: true, slug: payload.slug }) + '\\n');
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

async function listAllFiles(rootDir, prefix = '') {
  if (!existsSync(rootDir)) return [];
  const entries = await readdir(rootDir, { withFileTypes: true });
  const out = [];
  for (const entry of entries) {
    const rel = prefix ? `${prefix}/${entry.name}` : entry.name;
    const full = join(rootDir, entry.name);
    if (entry.isDirectory()) out.push(...await listAllFiles(full, rel));
    else if (entry.isFile()) out.push(rel);
  }
  return out.sort();
}

async function snapshotDir(rootDir) {
  const files = await listAllFiles(rootDir);
  const map = {};
  for (const rel of files) {
    map[rel] = createHash('sha256').update(await readFile(join(rootDir, rel))).digest('hex');
  }
  return map;
}

async function readFakeSources(serviceRoot, dbUrl) {
  const storeKey = createHash('sha256').update(dbUrl).digest('hex').slice(0, 12);
  const p = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);
  return JSON.parse(await readFile(p, 'utf8'));
}

test('G2-B full scan, Docs/Sheets/Slides export, .md/.txt download, oversize/binary cold fallback, incremental delta, and post-index revision confirmation', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-sync-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const gdriveState = join(serviceRoot, 'gdrive-state');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_test';

  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'native-note.md'), '# Native Truth\nNever touch this.\n');
  const nativeBefore = await snapshotDir(driveRoot);

  const { binaryPath, pinPath } = await createFakeGbrain(work);

  const timeline = [];
  let brokerRevision = 11;
  let brokerTokenStatus = 200;
  let brokerCheckStatus = 200;
  let brokerCheckRevision = 11;
  const accessToken = 'ya29.in-memory-only-gdrive-token-987654321';

  const brokerServer = await startHttpMock((req, res, { jsonBody }) => {
    assert.equal(req.headers.authorization, `Bearer ${TEST_HOST_SECRET}`);
    assert.equal(req.headers['x-atum-runtime-credential'], TEST_RUNTIME_CRED);
    assert.equal(req.headers['x-atum-computer'], TEST_COMPUTER);
    assert.equal(req.headers['x-atum-incarnation'], TEST_INCARNATION);
    if (req.url === '/api/matrix/v1/cloud/host/google-drive-index/token') {
      timeline.push('broker:token');
      if (brokerTokenStatus !== 200) {
        res.writeHead(brokerTokenStatus, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ state: 'refused', reason: 'not_eligible' }));
        return;
      }
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        profile: 'atum.google-connection/1',
        state: 'active',
        accessToken,
        expiresAt: Date.now() + 1_800_000,
        connectionRevision: brokerRevision,
        scopes: ['https://www.googleapis.com/auth/drive.readonly'],
        modelPolicy: 'google_protected_only',
      }));
      return;
    }
    if (req.url === '/api/matrix/v1/cloud/host/google-drive-index/check') {
      timeline.push(`broker:check:${jsonBody.connectionRevision}`);
      if (brokerCheckStatus !== 200 || jsonBody.connectionRevision !== brokerCheckRevision) {
        res.writeHead(403, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ state: 'refused', reason: 'not_eligible' }));
        return;
      }
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        profile: 'atum.google-connection/1',
        state: 'active',
        connectionRevision: brokerCheckRevision,
        modelPolicy: 'google_protected_only',
      }));
      return;
    }
    res.writeHead(404);
    res.end();
  });

  const driveRequests = [];
  const binaryDownloadRequests = [];
  let docV1 = 'Initial Google Doc content for Q4 roadmap.';
  let changesPayload = {
    newStartPageToken: 'cursor-tok-2',
    changes: [],
  };

  const driveServer = await startHttpMock((req, res) => {
    assert.equal(req.headers.authorization, `Bearer ${accessToken}`);
    const url = new URL(req.url, 'http://127.0.0.1');
    driveRequests.push(`${url.pathname}${url.search}`);

    if (url.pathname === '/changes/startPageToken') {
      timeline.push('drive:startPageToken');
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ startPageToken: 'cursor-tok-1' }));
      return;
    }
    if (url.pathname === '/files') {
      timeline.push('drive:files.list');
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        files: [
          { id: 'folder-work', name: 'Projects', mimeType: 'application/vnd.google-apps.folder', parents: [] },
          { id: 'doc-1', name: 'Roadmap', mimeType: 'application/vnd.google-apps.document', modifiedTime: '2026-12-01T10:00:00Z', parents: ['folder-work'] },
          { id: 'sheet-1', name: 'Budget', mimeType: 'application/vnd.google-apps.spreadsheet', modifiedTime: '2026-12-01T11:00:00Z', parents: ['folder-work'] },
          { id: 'slides-1', name: 'Pitch', mimeType: 'application/vnd.google-apps.presentation', modifiedTime: '2026-12-01T12:00:00Z', parents: ['folder-work'] },
          { id: 'md-1', name: 'notes.md', mimeType: 'text/markdown', size: '120', modifiedTime: '2026-12-01T13:00:00Z', parents: ['folder-work'] },
          { id: 'txt-1', name: 'todo.txt', mimeType: 'text/plain', size: '64', modifiedTime: '2026-12-01T14:00:00Z', parents: ['folder-work'] },
          { id: 'pdf-1', name: 'contract.pdf', mimeType: 'application/pdf', size: '450000', modifiedTime: '2026-12-01T15:00:00Z', parents: ['folder-work'] },
          { id: 'big-md', name: 'giant-3mb.md', mimeType: 'text/markdown', size: String(3 * 1024 * 1024), modifiedTime: '2026-12-01T16:00:00Z', parents: ['folder-work'] },
          { id: 'big-export-doc', name: 'StreamOversizeDoc', mimeType: 'application/vnd.google-apps.document', modifiedTime: '2026-12-01T17:00:00Z', parents: ['folder-work'] },
        ],
      }));
      return;
    }
    if (url.pathname === '/changes') {
      timeline.push(`drive:changes.list:${url.searchParams.get('pageToken')}`);
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify(changesPayload));
      return;
    }
    if (url.pathname === '/files/doc-1/export') {
      assert.equal(url.searchParams.get('mimeType'), 'text/plain');
      res.writeHead(200, { 'content-type': 'text/plain; charset=utf-8' });
      res.end(docV1);
      return;
    }
    if (url.pathname === '/files/sheet-1/export') {
      assert.equal(url.searchParams.get('mimeType'), 'text/csv');
      res.writeHead(200, { 'content-type': 'text/csv; charset=utf-8' });
      res.end('quarter,usd\nQ4,12000\n');
      return;
    }
    if (url.pathname === '/files/slides-1/export') {
      assert.equal(url.searchParams.get('mimeType'), 'text/plain');
      res.writeHead(200, { 'content-type': 'text/plain; charset=utf-8' });
      res.end('Slide 1: Atum Platform\n');
      return;
    }
    if (url.pathname === '/files/big-export-doc/export') {
      // Stream > 2 MiB WITHOUT Content-Length header to prove streaming cap aborts before OOM.
      res.writeHead(200, { 'content-type': 'text/plain; charset=utf-8' });
      const chunk = 'A'.repeat(256 * 1024);
      for (let i = 0; i < 12; i += 1) {
        if (!res.writable) break;
        res.write(chunk);
      }
      res.end();
      return;
    }
    if (url.pathname === '/files/md-1') {
      assert.equal(url.searchParams.get('alt'), 'media');
      res.writeHead(200, { 'content-type': 'text/markdown; charset=utf-8' });
      res.end('---\nid: spoofed-id\nslug: spoofed/slug\ntags:\n  - work\n---\n# Meeting Notes\nHello Google Drive.\n');
      return;
    }
    if (url.pathname === '/files/txt-1') {
      assert.equal(url.searchParams.get('alt'), 'media');
      res.writeHead(200, { 'content-type': 'text/plain; charset=utf-8' });
      res.end('Buy milk\nShip G2-B\n');
      return;
    }
    if (url.pathname.startsWith('/files/pdf-1') || url.pathname.startsWith('/files/big-md')) {
      binaryDownloadRequests.push(url.pathname);
      res.writeHead(500);
      res.end('must never download binary or declared-oversize file');
      return;
    }
    res.writeHead(404);
    res.end();
  });

  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    pinPath,
    databaseUrl: dbUrl,
  });

  try {
    await brain.open();
    // Seed native Drive into `drive-brain` source to verify Google sync/purge never touches it.
    await brain.index();

    const observedStates = [];
    const broker = createShellGoogleDriveBroker({
      baseUrl: brokerServer.baseUrl,
      hostSecret: TEST_HOST_SECRET,
      computer: TEST_COMPUTER,
      incarnation: TEST_INCARNATION,
      runtimeCredential: TEST_RUNTIME_CRED,
      owner: TEST_OWNER,
      agent: TEST_AGENT,
      generation: 1,
      processCredentialId: TEST_PROCESS,
    });

    const indexer = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      gbrain: brain,
      driveApiBase: driveServer.baseUrl,
      statfsImpl: HEALTHY_STATFS,
      onStateChange: s => observedStates.push(s.state),
    });

    const first = await indexer.sync();
    assert.equal(first.state, 'ok');
    assert.equal(first.mode, 'full');
    assert.equal(first.connectionRevision, 11);
    assert.equal(first.pageToken, 'cursor-tok-1');
    assert.deepEqual(observedStates, ['loading', 'ok']);
    assert.equal(first.counts.hot, 5);
    assert.equal(first.counts.cold, 3); // pdf-1 + big-md + big-export-doc
    assert.equal(first.counts.skippedType, 1);
    assert.equal(first.counts.skippedOversize, 2);
    assert.equal(first.counts.cataloguePages, 1);
    assert.deepEqual(binaryDownloadRequests, [], 'binary and declared-oversize files must NEVER be downloaded');

    // Verify exact post-index confirmation ordering: /check ran AFTER files.list & import!
    assert.equal(timeline[0], 'broker:token');
    assert.equal(timeline[timeline.length - 1], 'broker:check:11');

    // Verify staged files & provenance headers.
    const stagedFiles = await listAllFiles(gdriveStage);
    assert.deepEqual(stagedFiles, [
      'GoogleDrive/Projects/Budget.md',
      'GoogleDrive/Projects/Pitch.md',
      'GoogleDrive/Projects/Roadmap.md',
      'GoogleDrive/Projects/_google-catalogue.md',
      'GoogleDrive/Projects/notes.md',
      'GoogleDrive/Projects/todo.txt.md',
    ]);
    assert.equal(existsSync(join(gdriveStage, 'GoogleDrive/Projects/contract.pdf')), false);
    assert.equal(existsSync(join(gdriveStage, 'GoogleDrive/Projects/giant-3mb.md')), false);
    assert.equal(existsSync(join(gdriveStage, 'GoogleDrive/Projects/StreamOversizeDoc.md')), false);

    const roadmapMd = await readFile(join(gdriveStage, 'GoogleDrive/Projects/Roadmap.md'), 'utf8');
    assert.match(roadmapMd, /^Source: Google Drive$/m);
    assert.match(roadmapMd, /^Path: GoogleDrive\/Projects\/Roadmap$/m);
    assert.match(roadmapMd, /https:\/\/drive\.google\.com\/file\/d\/doc-1\/view/);
    assert.match(roadmapMd, /^Modified: 2026-12-01T10:00:00Z$/m);
    assert.match(roadmapMd, new RegExp(`^Provenance: ${GOOGLE_PROVENANCE_TAG}$`, 'm'));
    assert.match(roadmapMd, /Initial Google Doc content for Q4 roadmap\./);

    const notesMd = await readFile(join(gdriveStage, 'GoogleDrive/Projects/notes.md'), 'utf8');
    assert.doesNotMatch(notesMd, /spoofed-id/);
    assert.doesNotMatch(notesMd, /spoofed\/slug/);
    assert.match(notesMd, /tags:/);

    const catalogueMd = await readFile(join(gdriveStage, 'GoogleDrive/Projects/_google-catalogue.md'), 'utf8');
    assert.match(catalogueMd, /contract\.pdf/);
    assert.match(catalogueMd, /giant-3mb\.md/);
    assert.match(catalogueMd, /StreamOversizeDoc/);
    assert.match(catalogueMd, /https:\/\/drive\.google\.com\/file\/d\/pdf-1\/view/);
    assert.match(catalogueMd, /https:\/\/drive\.google\.com\/file\/d\/big-md\/view/);
    assert.match(catalogueMd, /https:\/\/drive\.google\.com\/file\/d\/big-export-doc\/view/);

    // Verify ZERO tokens written to disk!
    const checkpointRaw = await readFile(join(gdriveState, 'gdrive-checkpoint.json'), 'utf8');
    const stateRaw = await readFile(join(gdriveState, 'gdrive-state.json'), 'utf8');
    assert.equal(checkpointRaw.includes(accessToken), false);
    assert.equal(stateRaw.includes(accessToken), false);
    assert.equal(checkpointRaw.includes(TEST_HOST_SECRET), false);
    assert.equal(checkpointRaw.includes(TEST_RUNTIME_CRED), false);

    // ── Incremental delta sync: update doc-1, trash txt-1, remove slides-1 ──
    docV1 = 'Updated Google Doc content after delta sync.';
    changesPayload = {
      newStartPageToken: 'cursor-tok-2',
      changes: [
        {
          fileId: 'doc-1',
          removed: false,
          file: {
            id: 'doc-1',
            name: 'Roadmap',
            mimeType: 'application/vnd.google-apps.document',
            modifiedTime: '2026-12-02T09:00:00Z',
            parents: ['folder-work'],
          },
        },
        {
          fileId: 'txt-1',
          removed: false,
          file: { id: 'txt-1', name: 'todo.txt', mimeType: 'text/plain', trashed: true, parents: ['folder-work'] },
        },
        {
          fileId: 'slides-1',
          removed: true,
        },
      ],
    };

    const filesListCountBefore = driveRequests.filter(r => r.startsWith('/files?')).length;
    const second = await indexer.sync();
    assert.equal(second.state, 'ok');
    assert.equal(second.mode, 'delta');
    assert.equal(second.pageToken, 'cursor-tok-2');
    assert.equal(second.counts.deleted, 2);
    assert.equal(driveRequests.filter(r => r.startsWith('/files?')).length, filesListCountBefore, 'delta sync must use changes.list, not files.list');

    const stagedAfterDelta = await listAllFiles(gdriveStage);
    assert.deepEqual(stagedAfterDelta, [
      'GoogleDrive/Projects/Budget.md',
      'GoogleDrive/Projects/Roadmap.md',
      'GoogleDrive/Projects/_google-catalogue.md',
      'GoogleDrive/Projects/notes.md',
    ]);
    const updatedRoadmap = await readFile(join(gdriveStage, 'GoogleDrive/Projects/Roadmap.md'), 'utf8');
    assert.match(updatedRoadmap, /Updated Google Doc content after delta sync\./);

    // Verify GBrain `gdrive` source has deleted txt-1 and slides-1 while keeping updated doc-1 and native `drive-brain` untouched.
    const sourcesAfterDelta = await readFakeSources(serviceRoot, dbUrl);
    const gdriveSrc = sourcesAfterDelta.find(s => s.id === 'gdrive');
    const nativeSrc = sourcesAfterDelta.find(s => s.id === 'drive-brain');
    assert.ok(gdriveSrc);
    assert.ok('googledrive/projects/roadmap' in gdriveSrc.pages);
    assert.equal('googledrive/projects/todo.txt' in gdriveSrc.pages, false, 'trashed txt-1 must be deleted from GBrain gdrive source');
    assert.equal('googledrive/projects/pitch' in gdriveSrc.pages, false, 'removed slides-1 must be deleted from GBrain gdrive source');
    assert.equal(nativeSrc.page_count, 1, 'native drive-brain source must remain untouched');

    // Verify native Drive directory tree was NEVER touched.
    assert.deepEqual(await snapshotDir(driveRoot), nativeBefore);
  } finally {
    await brain.close();
    await brokerServer.close();
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('G2-B Astra Amendment #4: post-index 403 / revision mismatch AND 403 /token fail closed and purge stage + gdrive + notes-g without touching native Drive', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-purge-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const gdriveState = join(serviceRoot, 'gdrive-state');
  const notesGStage = join(serviceRoot, 'notes-g-stage');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_purge_test';

  await mkdir(nativeBrainDir, { recursive: true });
  await mkdir(notesGStage, { recursive: true });
  await writeFile(join(nativeBrainDir, 'keep-native.md'), '# Native Only\nMust survive purge.\n');
  await writeFile(join(notesGStage, 'google-derived-note.md'), 'Source: Google Drive\nProvenance: google-derived.v1\n\n# Derived Note\n');
  const nativeBefore = await snapshotDir(driveRoot);

  const { binaryPath, pinPath } = await createFakeGbrain(work);

  let tokenMode = 'ok'; // 'ok' | 'denied'
  let checkMode = 'ok'; // 'ok' | 'stale'
  const brokerServer = await startHttpMock((req, res) => {
    if (req.url === '/api/matrix/v1/cloud/host/google-drive-index/token') {
      if (tokenMode === 'denied') {
        res.writeHead(403, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ state: 'refused', reason: 'not_eligible' }));
        return;
      }
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        accessToken: 'ya29.purge-test-token-1234567890',
        expiresAt: Date.now() + 1_800_000,
        connectionRevision: 3,
        scopes: ['https://www.googleapis.com/auth/drive.readonly'],
      }));
      return;
    }
    if (req.url === '/api/matrix/v1/cloud/host/google-drive-index/check') {
      if (checkMode === 'stale') {
        res.writeHead(403, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ state: 'refused', reason: 'not_eligible' }));
        return;
      }
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ state: 'active', connectionRevision: 3 }));
      return;
    }
    res.writeHead(404);
    res.end();
  });

  const driveServer = await startHttpMock((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (url.pathname === '/changes/startPageToken') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ startPageToken: 'tok-p1' }));
      return;
    }
    if (url.pathname === '/files') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        files: [
          { id: 'doc-p1', name: 'SecretDoc', mimeType: 'application/vnd.google-apps.document', modifiedTime: '2026-12-01T00:00:00Z', parents: [] },
        ],
      }));
      return;
    }
    if (url.pathname === '/files/doc-p1/export') {
      res.writeHead(200, { 'content-type': 'text/plain; charset=utf-8' });
      res.end('Confidential Google Drive doc that must vanish on disconnect.');
      return;
    }
    res.writeHead(404);
    res.end();
  });

  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    pinPath,
    databaseUrl: dbUrl,
  });

  try {
    await brain.open();
    await brain.index();

    // Seed a `notes-g` google-class source to verify BOTH `gdrive` and `notes-g` are purged on disconnect!
    await brain.importStagedGoogleSource({
      sourceId: 'notes-g',
      stageDir: notesGStage,
      activeEntries: [{ sourcePath: 'google-derived-note.md', stagedPath: 'google-derived-note.md', slug: 'google-derived-note' }],
    });

    const broker = createShellGoogleDriveBroker({
      baseUrl: brokerServer.baseUrl,
      hostSecret: TEST_HOST_SECRET,
      computer: TEST_COMPUTER,
      incarnation: TEST_INCARNATION,
      runtimeCredential: TEST_RUNTIME_CRED,
      owner: TEST_OWNER,
      agent: TEST_AGENT,
      generation: 1,
      processCredentialId: TEST_PROCESS,
    });
    const indexer = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      gbrain: brain,
      driveApiBase: driveServer.baseUrl,
      statfsImpl: HEALTHY_STATFS,
    });

    // Scenario A: post-index `/check` returns 403 (disconnected / revision changed mid-index).
    checkMode = 'stale';
    const postCheckDenied = await indexer.sync();
    assert.equal(postCheckDenied.state, 'denied');
    assert.equal(postCheckDenied.purged, true);
    assert.ok(postCheckDenied.purgedAt);
    assert.deepEqual(await listAllFiles(gdriveStage), [], 'private gdrive stage MUST be empty after post-index 403 purge');

    const cpAfterCheck = await indexer.readCheckpoint();
    assert.equal(cpAfterCheck.schema, GDRIVE_CHECKPOINT_SCHEMA);
    assert.equal(cpAfterCheck.state, 'denied');
    assert.equal(cpAfterCheck.pageToken, null);
    assert.equal(cpAfterCheck.connectionRevision, null);
    assert.ok(cpAfterCheck.purgedAt);

    const sourcesAfterCheck = await readFakeSources(serviceRoot, dbUrl);
    assert.equal(sourcesAfterCheck.find(s => s.id === 'gdrive'), undefined, 'gdrive source must be purged');
    assert.equal(sourcesAfterCheck.find(s => s.id === 'notes-g'), undefined, 'notes-g source must be purged');
    assert.equal(sourcesAfterCheck.find(s => s.id === 'drive-brain')?.page_count, 1, 'native drive-brain must remain intact');

    // Scenario B: re-index cleanly (M-B5: does NOT auto-provision notes-g), seed a legacy notes-g page,
    // then Shell `/token` returns 403 (disconnect) -> BOTH gdrive AND legacy notes-g MUST still purge!
    checkMode = 'ok';
    const reindexed = await indexer.sync();
    assert.equal(reindexed.state, 'ok');
    assert.equal(reindexed.notesGSource, undefined, 'M-B5: sync must not auto-provision new notes-g source');
    assert.equal((await listAllFiles(gdriveStage)).length, 1);

    await mkdir(notesGStage, { recursive: true });
    await writeFile(join(notesGStage, 'google-derived-note.md'), '# Derived\n\nLegacy Google-derived note.\n');
    await brain.importStagedGoogleSource({
      sourceId: 'notes-g',
      stageDir: notesGStage,
      activeEntries: [{ sourcePath: 'google-derived-note.md', stagedPath: 'google-derived-note.md', slug: 'google-derived-note' }],
    });

    tokenMode = 'denied';
    const tokenDenied = await indexer.sync();
    assert.equal(tokenDenied.state, 'denied');
    assert.equal(tokenDenied.purged, true);
    assert.deepEqual(await listAllFiles(gdriveStage), []);

    const sourcesAfterTokenDenied = await readFakeSources(serviceRoot, dbUrl);
    assert.equal(sourcesAfterTokenDenied.find(s => s.id === 'gdrive'), undefined);
    assert.equal(sourcesAfterTokenDenied.find(s => s.id === 'notes-g'), undefined);
    assert.equal(sourcesAfterTokenDenied.find(s => s.id === 'drive-brain')?.page_count, 1);
    assert.deepEqual(await snapshotDir(driveRoot), nativeBefore);
  } finally {
    await brain.close();
    await brokerServer.close();
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('G2-B quota (429), offline (500), empty, and partial (cap) states preserve last good stage & cursor without error-as-empty', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-states-')));
  const driveRoot = join(work, 'native-drive');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const gdriveState = join(serviceRoot, 'gdrive-state');

  await mkdir(driveRoot, { recursive: true });

  const broker = {
    mintToken: async () => ({
      ok: true,
      accessToken: 'ya29.state-matrix-token-1234567890',
      expiresAt: Date.now() + 1_800_000,
      connectionRevision: 4,
      scopes: ['https://www.googleapis.com/auth/drive.readonly'],
    }),
    checkRevision: async (rev) => ({ ok: true, connectionRevision: rev }),
  };

  let driveMode = 'empty'; // 'empty' | 'three-files' | 'quota' | 'offline'
  const driveServer = await startHttpMock((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (driveMode === 'quota') {
      res.writeHead(429, { 'content-type': 'application/json', 'retry-after': '7' });
      res.end(JSON.stringify({ error: { code: 429, message: 'Rate limit' } }));
      return;
    }
    if (driveMode === 'offline') {
      res.writeHead(500, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: { code: 500, message: 'Backend down' } }));
      return;
    }
    if (url.pathname === '/changes/startPageToken') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ startPageToken: 'tok-state-1' }));
      return;
    }
    if (url.pathname === '/files') {
      res.writeHead(200, { 'content-type': 'application/json' });
      if (driveMode === 'empty') {
        res.end(JSON.stringify({ files: [] }));
        return;
      }
      res.end(JSON.stringify({
        files: [
          { id: 'f1', name: 'a.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-01T00:00:00Z', parents: [] },
          { id: 'f2', name: 'b.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-01T00:00:00Z', parents: [] },
          { id: 'f3', name: 'c.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-01T00:00:00Z', parents: [] },
        ],
      }));
      return;
    }
    if (url.pathname === '/changes') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ newStartPageToken: 'tok-state-2', changes: [] }));
      return;
    }
    if (url.pathname.startsWith('/files/')) {
      res.writeHead(200, { 'content-type': 'text/markdown' });
      res.end('# Small doc\n');
      return;
    }
    res.writeHead(404);
    res.end();
  });

  try {
    assert.deepEqual([...GDRIVE_INDEX_STATES], ['loading', 'empty', 'ok', 'partial', 'denied', 'offline', 'quota', 'error']);

    // 1. Empty state (distinct from error/denied).
    const emptyIndexer = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      driveApiBase: driveServer.baseUrl,
      statfsImpl: HEALTHY_STATFS,
    });
    const emptyRes = await emptyIndexer.sync();
    assert.equal(emptyRes.state, 'empty');
    assert.equal((await emptyIndexer.readCheckpoint()).state, 'empty');

    // Reset checkpoint to test partial cap cleanly.
    await rm(join(gdriveState, 'gdrive-checkpoint.json'), { force: true });
    driveMode = 'three-files';
    const cappedIndexer = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      driveApiBase: driveServer.baseUrl,
      statfsImpl: HEALTHY_STATFS,
      maxFiles: 2,
    });
    const partialRes = await cappedIndexer.sync();
    assert.equal(partialRes.state, 'partial');
    assert.equal(partialRes.truncatedReason, 'max_files');
    assert.equal(partialRes.counts.hot, 2);
    assert.equal(partialRes.counts.remaining, 1);
    assert.equal(partialRes.counts.cold, 1);
    const stageBeforeErrors = await snapshotDir(gdriveStage);
    const checkpointBeforeErrors = await cappedIndexer.readCheckpoint();

    // 2. 429 quota preserves last good stage & cursor.
    driveMode = 'quota';
    const quotaRes = await cappedIndexer.sync();
    assert.equal(quotaRes.state, 'quota');
    assert.equal(quotaRes.retryAfterMs, 7000);
    assert.equal(quotaRes.preservedLastGood, true);
    assert.deepEqual(await snapshotDir(gdriveStage), stageBeforeErrors);
    assert.deepEqual(await cappedIndexer.readCheckpoint(), checkpointBeforeErrors);

    // 3. 500 offline preserves last good stage & cursor (never silently empty!).
    driveMode = 'offline';
    const offlineRes = await cappedIndexer.sync();
    assert.equal(offlineRes.state, 'offline');
    assert.equal(offlineRes.preservedLastGood, true);
    assert.deepEqual(await snapshotDir(gdriveStage), stageBeforeErrors);
    assert.deepEqual(await cappedIndexer.readCheckpoint(), checkpointBeforeErrors);
  } finally {
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('G2-B disk preflight (<10% or <1 GiB) and pathsOverlap / canonical Atum Drive isolation refuse before touching disk or broker', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-guards-')));
  const nativeDrive = join(work, 'owner-drive');
  const agentMount = join(work, 'agent-mount');
  const okStage = join(work, 'private-gdrive-stage');
  await mkdir(nativeDrive, { recursive: true });
  await mkdir(agentMount, { recursive: true });

  try {
    // Disk preflight: < 1 GiB free even with > 10% ratio -> refused.
    await assert.rejects(
      preflightGdriveDisk(okStage, {
        statfsImpl: async () => ({ bsize: 4096, blocks: 100_000, bavail: 50_000 }), // ~200 MiB free (50%)
      }),
      /insufficient_disk_space/,
    );

    // Disk preflight: >= 1 GiB free but < 10% free ratio -> refused.
    await assert.rejects(
      preflightGdriveDisk(okStage, {
        statfsImpl: async () => ({ bsize: 4096, blocks: 10_000_000, bavail: 500_000 }), // ~2 GiB free (5%)
      }),
      /insufficient_disk_space/,
    );

    // Overlap with native Drive root, child, parent, agent mount, or canonical /srv/atum/<owner>/drive -> refused.
    await assert.rejects(assertGdriveStageIsolation(nativeDrive, { nativeDriveRoot: nativeDrive }), /provenance_boundary_violation/);
    await assert.rejects(assertGdriveStageIsolation(join(nativeDrive, 'sub'), { nativeDriveRoot: nativeDrive }), /provenance_boundary_violation/);
    await assert.rejects(assertGdriveStageIsolation(join(agentMount, 'gdrive'), { protectedPaths: [agentMount] }), /provenance_boundary_violation/);
    await assert.rejects(assertGdriveStageIsolation('/srv/atum/owner-1/drive/gdrive'), /provenance_boundary_violation/);

    // Verify path/symlink isolation fails closed BEFORE calling broker, while low disk checks
    // broker authorization first (so disconnects still purge under low disk) and refuses staging bytes.
    let brokerCalls = 0;
    const countingBroker = {
      mintToken: async () => { brokerCalls += 1; return { ok: true, accessToken: 'x', connectionRevision: 1 }; },
      checkRevision: async () => { brokerCalls += 1; return { ok: true, connectionRevision: 1 }; },
    };

    const overlapIndexer = new GdriveIndexer({
      stageRoot: join(nativeDrive, 'leak'),
      nativeDriveRoot: nativeDrive,
      broker: countingBroker,
      statfsImpl: HEALTHY_STATFS,
    });
    await assert.rejects(overlapIndexer.sync(), /provenance_boundary_violation/);

    // Symlink stage pointing into native Drive -> refused before touching disk or broker.
    const symlinkStage = join(work, 'symlink-to-native');
    await symlink(nativeDrive, symlinkStage);
    const symlinkIndexer = new GdriveIndexer({
      stageRoot: symlinkStage,
      nativeDriveRoot: nativeDrive,
      broker: countingBroker,
      statfsImpl: HEALTHY_STATFS,
    });
    await assert.rejects(symlinkIndexer.sync(), /provenance_boundary_violation/);
    assert.equal(brokerCalls, 0, 'broker must never be called when path/symlink isolation fails');
    assert.equal(existsSync(join(nativeDrive, 'leak')), false);

    // Low disk: checks broker authorization (so disconnect/opt-out can purge) then refuses staging new bytes.
    const lowDiskIndexer = new GdriveIndexer({
      stageRoot: okStage,
      nativeDriveRoot: nativeDrive,
      broker: countingBroker,
      statfsImpl: async () => ({ bsize: 4096, blocks: 10_000_000, bavail: 100_000 }),
      fetchImpl: async () => { throw Error('drive_api_must_not_be_called_on_low_disk'); },
    });
    await assert.rejects(lowDiskIndexer.sync(), /insufficient_disk_space/);
    assert.equal(existsSync(okStage), false, 'low disk preflight must not create stage directory');
  } finally {
    await rm(work, { recursive: true, force: true });
  }
});

test('G2-B rootFolderId scoping and 403 exportSizeLimitExceeded / rateLimitExceeded classification', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-scope-')));
  const driveRoot = join(work, 'native-drive');
  const gdriveStage = join(work, 'service/gdrive-stage');
  const gdriveState = join(work, 'service/gdrive-state');
  await mkdir(driveRoot, { recursive: true });

  const broker = {
    mintToken: async () => ({
      ok: true,
      accessToken: 'ya29.scope-test-token-1234567890',
      expiresAt: Date.now() + 1_800_000,
      connectionRevision: 1,
      scopes: ['https://www.googleapis.com/auth/drive.readonly'],
    }),
    checkRevision: async (rev) => ({ ok: true, connectionRevision: rev }),
  };

  let triggerRateLimit = false;
  const driveServer = await startHttpMock((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (triggerRateLimit) {
      res.writeHead(403, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: { code: 403, errors: [{ reason: 'userRateLimitExceeded' }] } }));
      return;
    }
    if (url.pathname === '/changes/startPageToken') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ startPageToken: 'scope-tok-1' }));
      return;
    }
    if (url.pathname === '/files') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        files: [
          { id: 'pinned-root', name: 'PinnedRoot', mimeType: 'application/vnd.google-apps.folder', parents: [] },
          { id: 'in-sub', name: 'Specs', mimeType: 'application/vnd.google-apps.folder', parents: ['pinned-root'] },
          { id: 'outside-folder', name: 'Personal', mimeType: 'application/vnd.google-apps.folder', parents: [] },
          { id: 'in-doc', name: 'Included', mimeType: 'application/vnd.google-apps.document', modifiedTime: '2026-12-01T00:00:00Z', parents: ['in-sub'] },
          { id: 'too-big-export', name: 'GiantExport', mimeType: 'application/vnd.google-apps.document', modifiedTime: '2026-12-01T00:00:00Z', parents: ['in-sub'] },
          { id: 'out-doc', name: 'Excluded', mimeType: 'application/vnd.google-apps.document', modifiedTime: '2026-12-01T00:00:00Z', parents: ['outside-folder'] },
        ],
      }));
      return;
    }
    if (url.pathname === '/files/in-doc/export') {
      res.writeHead(200, { 'content-type': 'text/plain' });
      res.end('Inside pinned root folder.');
      return;
    }
    if (url.pathname === '/files/too-big-export/export') {
      res.writeHead(403, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: { code: 403, errors: [{ reason: 'exportSizeLimitExceeded' }] } }));
      return;
    }
    if (url.pathname === '/files/out-doc/export') {
      res.writeHead(500);
      res.end('must never export files outside rootFolderId');
      return;
    }
    res.writeHead(404);
    res.end();
  });

  try {
    const indexer = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      rootFolderId: 'pinned-root',
      broker,
      driveApiBase: driveServer.baseUrl,
      statfsImpl: HEALTHY_STATFS,
    });

    const first = await indexer.sync();
    assert.equal(first.state, 'ok');
    assert.equal(first.counts.hot, 1);
    assert.equal(first.counts.cold, 1);
    assert.equal(first.counts.skippedOversize, 1);
    assert.deepEqual(await listAllFiles(gdriveStage), [
      'GoogleDrive/Specs/Included.md',
      'GoogleDrive/Specs/_google-catalogue.md',
    ]);
    const cat = await readFile(join(gdriveStage, 'GoogleDrive/Specs/_google-catalogue.md'), 'utf8');
    assert.match(cat, /GiantExport/);
    assert.doesNotMatch(cat, /Excluded/);

    // 403 userRateLimitExceeded maps to quota state and preserves stage.
    triggerRateLimit = true;
    const quota = await indexer.sync();
    assert.equal(quota.state, 'quota');
    assert.equal(quota.preservedLastGood, true);
    assert.equal((await listAllFiles(gdriveStage)).length, 2);
  } finally {
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('G2-B CLI subcommands (gdrive-sync and gdrive-purge) work cleanly without altering default serve args', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-cli-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_cli_test';
  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'home.md'), '# Home\n');

  const { binaryPath, pinPath } = await createFakeGbrain(work);

  assert.equal(parseCliArgs(['/tmp/cfg.json']).command, 'serve');
  assert.equal(parseCliArgs(['gdrive-sync', '/tmp/cfg.json']).command, 'gdrive-sync');
  assert.equal(parseCliArgs(['gdrive-purge', '/tmp/cfg.json']).command, 'gdrive-purge');

  const driveServer = await startHttpMock((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (url.pathname === '/changes/startPageToken') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ startPageToken: 'cli-tok-1' }));
      return;
    }
    if (url.pathname === '/files') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        files: [{ id: 'cli-doc-1', name: 'hello.md', mimeType: 'text/markdown', size: '14', modifiedTime: '2026-12-01T00:00:00Z', parents: [] }],
      }));
      return;
    }
    if (url.pathname === '/files/cli-doc-1') {
      res.writeHead(200, { 'content-type': 'text/markdown' });
      res.end('# Hello CLI\n');
      return;
    }
    res.writeHead(404);
    res.end();
  });

  const broker = {
    mintToken: async () => ({
      ok: true,
      accessToken: 'ya29.cli-token-1234567890',
      expiresAt: Date.now() + 1_800_000,
      connectionRevision: 2,
      scopes: ['https://www.googleapis.com/auth/drive.readonly'],
    }),
    checkRevision: async (rev) => ({ ok: true, connectionRevision: rev }),
  };

  const config = {
    root: serviceRoot,
    brain: nativeBrainDir,
    driveRoot,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    databaseUrl: dbUrl,
    gdrive: {
      driveApiBase: driveServer.baseUrl,
    },
  };

  try {
    const outputs = [];
    const syncRes = await runGdriveCliCommand('gdrive-sync', config, {
      pinPath,
      broker,
      statfsImpl: HEALTHY_STATFS,
      writeOut: line => outputs.push(line),
    });
    assert.equal(syncRes.state, 'ok');
    assert.equal(syncRes.counts.hot, 1);
    assert.equal(outputs.join('').includes('ya29.'), false, 'CLI output must never log access tokens');

    const purgeRes = await runGdriveCliCommand('gdrive-purge', config, {
      pinPath,
      broker,
      statfsImpl: HEALTHY_STATFS,
      writeOut: line => outputs.push(line),
    });
    assert.equal(purgeRes.state, 'denied');
    assert.equal(purgeRes.purged, true);
    assert.deepEqual(await listAllFiles(join(serviceRoot, 'gdrive-stage')), []);
  } finally {
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('Sol R1 P1#1: sources remove enforces --yes --confirm-destructive and fails CLOSED without erasing reconciliation/provenance metadata on failure', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-p1-1-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const gdriveState = join(serviceRoot, 'gdrive-state');
  const failRemoveFile = join(work, 'fail-remove.txt');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_p1_1';
  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'native.md'), '# Native\n');

  const { binaryPath, pinPath, logPath } = await createFakeGbrain(work, { failRemoveSourceFile: failRemoveFile });

  const driveServer = await startHttpMock((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (url.pathname === '/changes/startPageToken') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ startPageToken: 'p1-1-tok' }));
      return;
    }
    if (url.pathname === '/files') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        files: [{ id: 'doc-1', name: 'memo.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-01T00:00:00Z', parents: [] }],
      }));
      return;
    }
    if (url.pathname === '/files/doc-1') {
      res.writeHead(200, { 'content-type': 'text/markdown' });
      res.end('# Memo\n');
      return;
    }
    res.writeHead(404);
    res.end();
  });

  let denyToken = false;
  const broker = {
    mintToken: async () => denyToken
      ? { ok: false, denied: true, status: 403, reason: 'not_eligible' }
      : { ok: true, accessToken: 'ya29.p1-1-token-1234567890', expiresAt: Date.now() + 1_800_000, connectionRevision: 1, scopes: ['https://www.googleapis.com/auth/drive.readonly'] },
    checkRevision: async (rev) => ({ ok: true, connectionRevision: rev }),
  };

  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    pinPath,
    databaseUrl: dbUrl,
  });

  try {
    await brain.open();
    const indexer = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      gbrain: brain,
      driveApiBase: driveServer.baseUrl,
      statfsImpl: HEALTHY_STATFS,
    });

    assert.equal((await indexer.sync()).state, 'ok');
    const manifestPath = join(serviceRoot, 'sources/gdrive/reconciliation-manifest.json');
    const provenancePath = join(serviceRoot, 'source-provenance.json');
    const statePath = join(gdriveState, 'gdrive-state.json');
    assert.equal(existsSync(manifestPath), true);
    assert.equal(existsSync(provenancePath), true);
    assert.equal(existsSync(statePath), true);

    // Inject sources remove failure -> sync() on 403 MUST fail closed (purged: false), keeping metadata intact!
    await writeFile(failRemoveFile, 'gdrive');
    denyToken = true;
    const failedPurge = await indexer.sync();
    assert.equal(failedPurge.state, 'error');
    assert.equal(failedPurge.purged, false);
    assert.equal(failedPurge.purgeFailed, true);
    assert.equal(failedPurge.reason, 'google_source_purge_failed');
    assert.equal(existsSync(manifestPath), true, 'reconciliation manifest MUST NOT be erased when sources remove fails');
    assert.equal(existsSync(provenancePath), true, 'provenance registry MUST NOT be erased when sources remove fails');
    assert.equal(existsSync(statePath), true, 'gdrive-state MUST NOT be erased when sources remove fails');
    assert.notEqual((await indexer.readCheckpoint()).state, 'denied', 'checkpoint MUST NOT claim denied/purged when GBrain still holds source');

    // Clear injected failure -> purge succeeds using --yes --confirm-destructive!
    await rm(failRemoveFile);
    const okPurge = await indexer.sync();
    assert.equal(okPurge.state, 'denied');
    assert.equal(okPurge.purged, true);
    const events = (await readFile(logPath, 'utf8')).trim().split('\n').map(l => JSON.parse(l));
    const removeEvents = events.filter(e => e.action === 'sources_remove' && e.source === 'gdrive');
    assert.equal(removeEvents.length, 1);
    assert.equal(removeEvents[0].yes, true);
    assert.equal(removeEvents[0].confirmDestructive, true);
  } finally {
    await brain.close();
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('Sol R1 P1#2 & P1#3: provenance verification refuses unbound/mismatched engine sources, persisted native roots block CLI stage overlap, and symlinked source hierarchy refuses prune', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-p1-23-')));
  const driveRoot = join(work, 'native-drive');
  const oldNativeRoot = join(work, 'retired-native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const outsideTarget = join(work, 'outside-target');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_p1_23';

  await mkdir(nativeBrainDir, { recursive: true });
  await mkdir(oldNativeRoot, { recursive: true });
  await mkdir(gdriveStage, { recursive: true });
  await mkdir(outsideTarget, { recursive: true });
  await writeFile(join(nativeBrainDir, 'native.md'), '# Native\n');
  await writeFile(join(outsideTarget, 'precious.md'), '# Must Never Be Pruned\n');

  const { binaryPath, pinPath } = await createFakeGbrain(work);
  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    pinPath,
    databaseUrl: dbUrl,
  });

  try {
    await brain.open();
    // Pre-seed an UNBOUND engine source `gdrive` (no Google provenanceClass and no prior trusted Google binding).
    const storeKey = createHash('sha256').update(dbUrl).digest('hex').slice(0, 12);
    const sourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);
    await writeFile(sourcesFile, JSON.stringify([
      { id: 'default', name: 'default', page_count: 0, pages: {} },
      { id: 'gdrive', name: 'gdrive', local_path: '/some/foreign/path', page_count: 1, pages: { 'secret-page': { compiled_truth: 'x' } } },
    ]));

    // P1#2: Both importStagedGoogleSource and purgeGoogleSources MUST refuse adopting/purging unbound source!
    await assert.rejects(
      brain.importStagedGoogleSource({ sourceId: 'gdrive', stageDir: gdriveStage, activeEntries: [] }),
      /provenance_boundary_violation/,
    );
    await assert.rejects(
      brain.purgeGoogleSources(['gdrive'], { stageDir: gdriveStage }),
      /provenance_boundary_violation/,
    );
    const afterRefusal = JSON.parse(await readFile(sourcesFile, 'utf8'));
    assert.equal(afterRefusal.find(s => s.id === 'gdrive')?.page_count, 1, 'unbound engine source must remain untouched');

    // P1#2: Display-name collision (different id with name='gdrive') MUST also be refused!
    await writeFile(sourcesFile, JSON.stringify([
      { id: 'default', name: 'default', page_count: 0, pages: {} },
      { id: 'foreign-native-id', name: 'gdrive', provenanceClass: 'google', local_path: gdriveStage, page_count: 1, pages: {} },
    ]));
    await assert.rejects(
      brain.importStagedGoogleSource({ sourceId: 'gdrive', stageDir: gdriveStage, activeEntries: [] }),
      /provenance_boundary_violation/,
    );
    await assert.rejects(
      brain.purgeGoogleSources(['gdrive'], { stageDir: gdriveStage }),
      /provenance_boundary_violation/,
    );

    // P1#3: Symlinked <serviceRoot>/sources directory MUST refuse prune BEFORE deleting outsideTarget!
    await writeFile(sourcesFile, JSON.stringify([{ id: 'default', name: 'default', page_count: 0, pages: {} }]));
    await symlink(outsideTarget, join(serviceRoot, 'sources'));
    await assert.rejects(
      brain.purgeGoogleSources(['gdrive']),
      /stage_path_escape_rejected/,
    );
    assert.equal(existsSync(join(outsideTarget, 'precious.md')), true, 'symlink target must never be pruned');
    await rm(join(serviceRoot, 'sources'));

    // P1#3: Persisted nativeDriveRoots in source-provenance.json MUST block CLI stageRoot overlap!
    await writeFile(join(serviceRoot, 'source-provenance.json'), JSON.stringify({
      schema: 'atum.drive-brain.provenance/1',
      updatedAt: new Date().toISOString(),
      sources: {},
      nativeDriveRoots: [oldNativeRoot],
    }));
  } finally {
    await brain.close();
  }

  // Run CLI with gdrive.stageRoot inside the persisted oldNativeRoot -> MUST refuse before touching anything!
  await assert.rejects(
    runGdriveCliCommand('gdrive-purge', {
      root: serviceRoot,
      brain: nativeBrainDir,
      driveRoot,
      driveBase: 'https://drive.atum.test/files',
      binary: binaryPath,
      databaseUrl: dbUrl,
      gdrive: { stageRoot: join(oldNativeRoot, 'gdrive-stage') },
    }, { pinPath, broker: { mintToken: async () => ({ ok: false }), checkRevision: async () => ({ ok: false }) }, statfsImpl: HEALTHY_STATFS }),
    /provenance_boundary_violation/,
  );

  await rm(work, { recursive: true, force: true });
});

test('Sol R1 P1#4: connectionRevision mismatch purges prior gdrive + notes-g BEFORE replacement scan (both failed and successful replacement)', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-p1-4-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const gdriveState = join(serviceRoot, 'gdrive-state');
  const notesGStage = join(serviceRoot, 'notes-g-stage');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_p1_4';

  await mkdir(nativeBrainDir, { recursive: true });
  await mkdir(notesGStage, { recursive: true });
  await writeFile(join(nativeBrainDir, 'native.md'), '# Native\n');
  await writeFile(join(notesGStage, 'old-derived.md'), 'Source: Google Drive\nProvenance: google-derived.v1\n\n# Old Note\n');

  const { binaryPath, pinPath } = await createFakeGbrain(work);

  let currentRev = 10;
  let driveDown = false;
  let currentFile = { id: 'doc-rev10', name: 'OldRevDoc.md', content: '# From Rev 10\n' };

  const driveServer = await startHttpMock((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (driveDown) {
      res.writeHead(500);
      res.end('drive outage during replacement scan');
      return;
    }
    if (url.pathname === '/changes/startPageToken') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ startPageToken: `tok-rev-${currentRev}` }));
      return;
    }
    if (url.pathname === '/files') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        files: [{ id: currentFile.id, name: currentFile.name, mimeType: 'text/markdown', size: '30', modifiedTime: '2026-12-01T00:00:00Z', parents: [] }],
      }));
      return;
    }
    if (url.pathname === `/files/${currentFile.id}`) {
      res.writeHead(200, { 'content-type': 'text/markdown' });
      res.end(currentFile.content);
      return;
    }
    res.writeHead(404);
    res.end();
  });

  const broker = {
    mintToken: async () => ({
      ok: true,
      accessToken: 'ya29.p1-4-token-1234567890',
      expiresAt: Date.now() + 1_800_000,
      connectionRevision: currentRev,
      scopes: ['https://www.googleapis.com/auth/drive.readonly'],
    }),
    checkRevision: async (rev) => rev === currentRev
      ? { ok: true, connectionRevision: rev }
      : { ok: false, denied: true, status: 403, reason: 'not_eligible' },
  };

  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    pinPath,
    databaseUrl: dbUrl,
  });

  try {
    await brain.open();
    await brain.index();
    const indexer = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      gbrain: brain,
      driveApiBase: driveServer.baseUrl,
      statfsImpl: HEALTHY_STATFS,
    });

    // Sync rev 10 (M-B5: does NOT auto-provision notes-g) + seed a legacy page in notes-g to prove purge.
    const rev10Sync = await indexer.sync();
    assert.equal(rev10Sync.state, 'ok');
    assert.equal(rev10Sync.notesGSource, undefined, 'M-B5: sync must not auto-provision notes-g');
    await mkdir(notesGStage, { recursive: true });
    await writeFile(join(notesGStage, 'old-derived.md'), '# Old derived\n\nRev 10 legacy derived note.\n');
    await brain.importStagedGoogleSource({
      sourceId: 'notes-g',
      stageDir: notesGStage,
      activeEntries: [{ sourcePath: 'old-derived.md', stagedPath: 'old-derived.md', slug: 'old-derived' }],
    });

    // Case A: Rotate to rev 11 while Drive is DOWN -> old rev 10 gdrive + legacy notes-g MUST ALREADY be purged!
    currentRev = 11;
    driveDown = true;
    const failedReplacement = await indexer.sync();
    assert.equal(failedReplacement.state, 'offline');
    assert.equal(failedReplacement.preservedLastGood, false);
    assert.deepEqual(await listAllFiles(gdriveStage), [], 'old rev 10 stage MUST be purged even if rev 11 scan fails');
    const sourcesAfterFailed = await readFakeSources(serviceRoot, dbUrl);
    assert.equal(sourcesAfterFailed.find(s => s.id === 'gdrive'), undefined, 'old gdrive MUST be purged before failed rev 11 scan');
    assert.equal(sourcesAfterFailed.find(s => s.id === 'notes-g'), undefined, 'legacy notes-g MUST be purged before failed rev 11 scan');
    assert.equal(sourcesAfterFailed.find(s => s.id === 'drive-brain')?.page_count, 1);

    // Case B: Bring Drive back up with rev 11 doc, seed legacy notes-g page, rotate to rev 12 and succeed ->
    // old gdrive + legacy notes-g are purged and notes-g is NOT re-provisioned!
    driveDown = false;
    currentFile = { id: 'doc-rev11', name: 'Rev11Doc.md', content: '# From Rev 11\n' };
    const rev11Sync = await indexer.sync();
    assert.equal(rev11Sync.state, 'ok');
    assert.equal(rev11Sync.notesGSource, undefined);
    await mkdir(notesGStage, { recursive: true });
    await writeFile(join(notesGStage, 'old-derived.md'), '# Old derived\n\nRev 11 legacy derived note.\n');
    await brain.importStagedGoogleSource({
      sourceId: 'notes-g',
      stageDir: notesGStage,
      activeEntries: [{ sourcePath: 'old-derived.md', stagedPath: 'old-derived.md', slug: 'old-derived' }],
    });

    currentRev = 12;
    currentFile = { id: 'doc-rev12', name: 'Rev12Doc.md', content: '# From Rev 12\n' };
    const replaced = await indexer.sync();
    assert.equal(replaced.state, 'ok');
    assert.equal(replaced.connectionRevision, 12);
    assert.deepEqual(await listAllFiles(gdriveStage), ['GoogleDrive/Rev12Doc.md']);
    const sourcesAfterSuccess = await readFakeSources(serviceRoot, dbUrl);
    assert.equal(replaced.notesGSource, undefined);
    assert.equal(sourcesAfterSuccess.find(s => s.id === 'notes-g'), undefined, 'legacy notes-g MUST remain purged and not re-provisioned');
    assert.deepEqual(Object.keys(sourcesAfterSuccess.find(s => s.id === 'gdrive').pages), ['googledrive/rev12doc']);
  } finally {
    await brain.close();
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('Sol R1 P1#5: isolated candidate staging keeps live stage byte-identical on mid-download 429/500 and post-import 403/500 never claims preservedLastGood: true', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-p1-5-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const gdriveState = join(serviceRoot, 'gdrive-state');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_p1_5';
  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'native.md'), '# Native\n');

  const { binaryPath, pinPath } = await createFakeGbrain(work);

  let mode = 'initial'; // 'initial' | 'mid-429' | 'mid-500' | 'ok-delta'
  let checkSeq = [];
  const driveServer = await startHttpMock((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (url.pathname === '/changes/startPageToken') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ startPageToken: 'p1-5-tok-1' }));
      return;
    }
    if (url.pathname === '/files') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        files: [
          { id: 'f1', name: 'a.md', mimeType: 'text/markdown', size: '16', modifiedTime: '2026-12-01T00:00:00Z', parents: [] },
          { id: 'f2', name: 'b.md', mimeType: 'text/markdown', size: '16', modifiedTime: '2026-12-01T00:00:00Z', parents: [] },
        ],
      }));
      return;
    }
    if (url.pathname === '/changes') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        newStartPageToken: 'p1-5-tok-2',
        changes: [
          { fileId: 'f1', removed: false, file: { id: 'f1', name: 'a.md', mimeType: 'text/markdown', size: '24', modifiedTime: '2026-12-02T00:00:00Z', parents: [] } },
          { fileId: 'f2', removed: false, file: { id: 'f2', name: 'b.md', mimeType: 'text/markdown', size: '24', modifiedTime: '2026-12-02T00:00:00Z', parents: [] } },
        ],
      }));
      return;
    }
    if (url.pathname === '/files/f1') {
      res.writeHead(200, { 'content-type': 'text/markdown' });
      res.end(mode === 'initial' ? '# A v1\n' : '# A v2 UPDATED\n');
      return;
    }
    if (url.pathname === '/files/f2') {
      if (mode === 'mid-429') {
        res.writeHead(429, { 'retry-after': '3' });
        res.end('rate limited mid-download');
        return;
      }
      if (mode === 'mid-500') {
        res.writeHead(500);
        res.end('server error mid-download');
        return;
      }
      res.writeHead(200, { 'content-type': 'text/markdown' });
      res.end(mode === 'initial' ? '# B v1\n' : '# B v2 UPDATED\n');
      return;
    }
    res.writeHead(404);
    res.end();
  });

  const broker = {
    mintToken: async () => ({
      ok: true,
      accessToken: 'ya29.p1-5-token-1234567890',
      expiresAt: Date.now() + 1_800_000,
      connectionRevision: 5,
      scopes: ['https://www.googleapis.com/auth/drive.readonly'],
    }),
    checkRevision: async (rev) => {
      const next = checkSeq.length > 0 ? checkSeq.shift() : 'ok';
      if (next === 'denied') return { ok: false, denied: true, status: 403, reason: 'not_eligible' };
      if (next === 'offline') return { ok: false, offline: true, status: 500, reason: 'broker_unavailable' };
      return { ok: true, connectionRevision: rev };
    },
  };

  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    pinPath,
    databaseUrl: dbUrl,
  });

  try {
    await brain.open();
    const indexer = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      gbrain: brain,
      driveApiBase: driveServer.baseUrl,
      statfsImpl: HEALTHY_STATFS,
    });

    assert.equal((await indexer.sync()).state, 'ok');
    const stageSnapshotV1 = await snapshotDir(gdriveStage);

    // Mid-download 429 on f2 (AFTER f1 downloaded v2): live stage MUST remain byte-identical to v1!
    mode = 'mid-429';
    const q = await indexer.sync();
    assert.equal(q.state, 'quota');
    assert.equal(q.preservedLastGood, true);
    assert.deepEqual(await snapshotDir(gdriveStage), stageSnapshotV1, 'live stage MUST NOT be mutated when f2 hits 429');

    // Mid-download 500 on f2: live stage MUST remain byte-identical to v1!
    mode = 'mid-500';
    const o = await indexer.sync();
    assert.equal(o.state, 'offline');
    assert.equal(o.preservedLastGood, true);
    assert.deepEqual(await snapshotDir(gdriveStage), stageSnapshotV1, 'live stage MUST NOT be mutated when f2 hits 500');

    // Pre-commit check=200, import mutates GBrain, then post-import check=500 -> MUST report preservedLastGood: false!
    mode = 'ok-delta';
    checkSeq = ['ok', 'offline'];
    const postOffline = await indexer.sync();
    assert.equal(postOffline.state, 'offline');
    assert.equal(postOffline.preservedLastGood, false, 'MUST NOT claim preservedLastGood: true after mutating live stage & GBrain');

    // Pre-commit check=200, import runs, then post-import check=403 -> MUST purge cleanly with preservedLastGood: false!
    checkSeq = ['ok', 'denied'];
    const postDenied = await indexer.sync();
    assert.equal(postDenied.state, 'denied');
    assert.equal(postDenied.purged, true);
    assert.equal(postDenied.preservedLastGood, false);
    assert.deepEqual(await listAllFiles(gdriveStage), []);
    assert.equal((await readFakeSources(serviceRoot, dbUrl)).find(s => s.id === 'gdrive'), undefined);

    // Verify no leaked .candidate-* dirs in gdriveState.
    const stateEntries = await readdir(gdriveState);
    assert.equal(stateEntries.some(n => n.startsWith('.candidate-')), false);
  } finally {
    await brain.close();
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('Sol R1 P1#6 & P1#7: partial cutoff retains unchanged previously staged pages in stage & GBrain, and real _google-catalogue.md coexists with cold catalogue page without overwrite', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-p1-67-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const gdriveState = join(serviceRoot, 'gdrive-state');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_p1_67';
  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'native.md'), '# Native\n');

  const { binaryPath, pinPath } = await createFakeGbrain(work);

  const driveServer = await startHttpMock((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (url.pathname === '/changes/startPageToken') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ startPageToken: 'p1-67-tok-1' }));
      return;
    }
    if (url.pathname === '/files') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        files: [
          { id: 'folder-p', name: 'Projects', mimeType: 'application/vnd.google-apps.folder', parents: [] },
          { id: 'real-cat-id', name: '_google-catalogue.md', mimeType: 'text/markdown', size: '48', modifiedTime: '2026-12-01T00:00:00Z', parents: ['folder-p'] },
          { id: 'a-id', name: 'alpha.md', mimeType: 'text/markdown', size: '24', modifiedTime: '2026-12-01T00:00:00Z', parents: ['folder-p'] },
          { id: 'z-id', name: 'zeta.md', mimeType: 'text/markdown', size: '24', modifiedTime: '2026-12-01T00:00:00Z', parents: ['folder-p'] },
          { id: 'bin-id', name: 'demo.mp4', mimeType: 'video/mp4', size: '9999999', modifiedTime: '2026-12-01T00:00:00Z', parents: ['folder-p'] },
        ],
      }));
      return;
    }
    if (url.pathname === '/changes') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        newStartPageToken: 'p1-67-tok-2',
        changes: [
          { fileId: 'a-id', removed: false, file: { id: 'a-id', name: 'alpha.md', mimeType: 'text/markdown', size: '28', modifiedTime: '2026-12-02T00:00:00Z', parents: ['folder-p'] } },
        ],
      }));
      return;
    }
    if (url.pathname === '/files/real-cat-id') {
      res.writeHead(200, { 'content-type': 'text/markdown' });
      res.end('# User Authored Catalogue File\nREAL_HOT_CATALOGUE_BODY_TOKEN\n');
      return;
    }
    if (url.pathname === '/files/a-id') {
      res.writeHead(200, { 'content-type': 'text/markdown' });
      res.end('# Alpha Doc\n');
      return;
    }
    if (url.pathname === '/files/z-id') {
      res.writeHead(200, { 'content-type': 'text/markdown' });
      res.end('# Zeta Doc\n');
      return;
    }
    res.writeHead(404);
    res.end();
  });

  const broker = {
    mintToken: async () => ({
      ok: true,
      accessToken: 'ya29.p1-67-token-1234567890',
      expiresAt: Date.now() + 1_800_000,
      connectionRevision: 8,
      scopes: ['https://www.googleapis.com/auth/drive.readonly'],
    }),
    checkRevision: async (rev) => ({ ok: true, connectionRevision: rev }),
  };

  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    pinPath,
    databaseUrl: dbUrl,
  });

  try {
    await brain.open();
    const indexer = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      gbrain: brain,
      driveApiBase: driveServer.baseUrl,
      statfsImpl: HEALTHY_STATFS,
    });

    // P1#7: real hot `_google-catalogue.md` + cold `demo.mp4` in the SAME folder MUST NOT overwrite each other!
    const initial = await indexer.sync();
    assert.equal(initial.state, 'ok');
    assert.equal(initial.counts.hot, 3);
    assert.equal(initial.counts.cold, 1);
    assert.equal(initial.counts.cataloguePages, 1);

    const stagedInitial = await listAllFiles(gdriveStage);
    assert.deepEqual(stagedInitial, [
      'GoogleDrive/Projects/_google-catalogue--real-cat.md',
      'GoogleDrive/Projects/_google-catalogue.md',
      'GoogleDrive/Projects/alpha.md',
      'GoogleDrive/Projects/zeta.md',
    ]);
    const realHotBody = await readFile(join(gdriveStage, 'GoogleDrive/Projects/_google-catalogue--real-cat.md'), 'utf8');
    assert.match(realHotBody, /REAL_HOT_CATALOGUE_BODY_TOKEN/);
    assert.match(realHotBody, /https:\/\/drive\.google\.com\/file\/d\/real-cat-id\/view/);

    const generatedCat = await readFile(join(gdriveStage, 'GoogleDrive/Projects/_google-catalogue.md'), 'utf8');
    assert.match(generatedCat, /demo\.mp4/);
    assert.match(generatedCat, /https:\/\/drive\.google\.com\/file\/d\/bin-id\/view/);

    // P1#6: Delta sync with tight `maxElapsedMs` cutoff after processing first item -> MUST retain zeta.md & real-cat in stage AND GBrain!
    let clock = 1_000_000;
    let clockCalls = 0;
    const budgetIndexer = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      gbrain: brain,
      driveApiBase: driveServer.baseUrl,
      statfsImpl: HEALTHY_STATFS,
      maxElapsedMs: 100,
      now: () => {
        clockCalls += 1;
        // Advance past maxElapsedMs right after enumeration + first hot item so zeta.md is unprocessed!
        if (clockCalls >= 5) clock += 200;
        return clock;
      },
    });
    const partialRes = await budgetIndexer.sync();
    assert.equal(partialRes.state, 'partial');
    assert.equal(partialRes.truncatedReason, 'max_elapsed_ms');

    // ALL 4 previously staged files MUST still exist in stage AND in GBrain `gdrive`!
    assert.deepEqual(await listAllFiles(gdriveStage), stagedInitial);
    const gdriveSrc = (await readFakeSources(serviceRoot, dbUrl)).find(s => s.id === 'gdrive');
    assert.ok('googledrive/projects/zeta' in gdriveSrc.pages, 'unchanged zeta.md MUST NOT be deleted on partial cutoff');
    assert.ok('googledrive/projects/_google-catalogue-real-cat' in gdriveSrc.pages, 'real _google-catalogue.md MUST NOT be deleted on partial cutoff');
    assert.ok('googledrive/projects/_google-catalogue' in gdriveSrc.pages, 'generated catalogue page MUST remain in GBrain');
  } finally {
    await brain.close();
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('Sol R2 P1#2: import refuses existing engine source with missing local_path and purge refuses persisted Google source with mismatched or missing local_path', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-r2-p1-2-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const foreignStage = join(work, 'foreign-stage');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_r2_p1_2';

  await mkdir(nativeBrainDir, { recursive: true });
  await mkdir(gdriveStage, { recursive: true });
  await mkdir(foreignStage, { recursive: true });
  await writeFile(join(nativeBrainDir, 'native.md'), '# Native\n');

  const { binaryPath, pinPath } = await createFakeGbrain(work);
  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    pinPath,
    databaseUrl: dbUrl,
  });

  try {
    await brain.open();
    const storeKey = createHash('sha256').update(dbUrl).digest('hex').slice(0, 12);
    const sourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);

    // Persist a trusted Google binding for `gdrive` pointing to `gdriveStage`.
    await writeFile(join(serviceRoot, 'source-provenance.json'), JSON.stringify({
      schema: 'atum.drive-brain.provenance/1',
      updatedAt: new Date().toISOString(),
      sources: { gdrive: { provenanceClass: 'google', stagePath: gdriveStage } },
      nativeDriveRoots: [driveRoot],
    }));

    // (a) Engine source carries google class/binding but MISSING local_path -> import AND purge MUST refuse!
    await writeFile(sourcesFile, JSON.stringify([
      { id: 'default', name: 'default', page_count: 0, pages: {} },
      { id: 'gdrive', name: 'gdrive', provenanceClass: 'google', page_count: 1, pages: { keep: { compiled_truth: 'x' } } },
    ]));
    await assert.rejects(
      brain.importStagedGoogleSource({ sourceId: 'gdrive', stageDir: gdriveStage, activeEntries: [] }),
      /provenance_boundary_violation/,
    );
    await assert.rejects(
      brain.purgeGoogleSources(['gdrive'], { stageDir: gdriveStage }),
      /provenance_boundary_violation/,
    );
    assert.equal(JSON.parse(await readFile(sourcesFile, 'utf8')).find(s => s.id === 'gdrive')?.page_count, 1);

    // (b) Engine source carries persisted Google class but MISMATCHED local_path -> purge MUST refuse without deleting!
    await writeFile(sourcesFile, JSON.stringify([
      { id: 'default', name: 'default', page_count: 0, pages: {} },
      { id: 'gdrive', name: 'gdrive', provenanceClass: 'google', local_path: foreignStage, page_count: 1, pages: { keep: { compiled_truth: 'x' } } },
    ]));
    await assert.rejects(
      brain.purgeGoogleSources(['gdrive'], { stageDir: gdriveStage }),
      /provenance_boundary_violation/,
    );
    assert.equal(JSON.parse(await readFile(sourcesFile, 'utf8')).find(s => s.id === 'gdrive')?.page_count, 1, 'mismatched local_path source must NEVER be hard-deleted');

    // (c) Fallback alias fields (path/dir/source_path) without exact local_path MUST NOT authorize import or purge!
    await writeFile(sourcesFile, JSON.stringify([
      { id: 'default', name: 'default', page_count: 0, pages: {} },
      { id: 'gdrive', name: 'gdrive', provenanceClass: 'google', path: gdriveStage, dir: gdriveStage, source_path: gdriveStage, page_count: 1, pages: { keep: { compiled_truth: 'x' } } },
    ]));
    await assert.rejects(
      brain.importStagedGoogleSource({ sourceId: 'gdrive', stageDir: gdriveStage, activeEntries: [] }),
      /provenance_boundary_violation/,
    );
    await assert.rejects(
      brain.purgeGoogleSources(['gdrive'], { stageDir: gdriveStage }),
      /provenance_boundary_violation/,
    );
    assert.equal(JSON.parse(await readFile(sourcesFile, 'utf8')).find(s => s.id === 'gdrive')?.page_count, 1, 'fallback path alias without local_path must NEVER authorize purge');
  } finally {
    await brain.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('Sol R2 P1#3: partial cleanup verifies every parent directory under stageRoot and refuses unlink through symlinked parent dir', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-r2-p1-3-')));
  const driveRoot = join(work, 'native-drive');
  const gdriveStage = join(work, 'service/gdrive-stage');
  const gdriveState = join(work, 'service/gdrive-state');
  const outsideVictimDir = join(work, 'outside-victim');
  await mkdir(driveRoot, { recursive: true });
  await mkdir(outsideVictimDir, { recursive: true });
  await writeFile(join(outsideVictimDir, 'remove-me.md'), '# Victim File Outside Stage\n');

  let deltaPhase = false;
  const driveServer = await startHttpMock((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (url.pathname === '/changes/startPageToken') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ startPageToken: 'p3-tok-1' }));
      return;
    }
    if (url.pathname === '/files') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        files: [
          { id: 'sub-dir', name: 'Sub', mimeType: 'application/vnd.google-apps.folder', parents: [] },
          { id: 'keep-1', name: 'a-keep.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-01T00:00:00Z', parents: ['sub-dir'] },
          { id: 'keep-2', name: 'b-keep.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-01T00:00:00Z', parents: ['sub-dir'] },
          { id: 'rm-1', name: 'remove-me.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-01T00:00:00Z', parents: ['sub-dir'] },
        ],
      }));
      return;
    }
    if (url.pathname === '/changes') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        newStartPageToken: 'p3-tok-2',
        changes: deltaPhase ? [{ fileId: 'rm-1', removed: true }] : [],
      }));
      return;
    }
    if (url.pathname.startsWith('/files/')) {
      res.writeHead(200, { 'content-type': 'text/markdown' });
      res.end('# Content\n');
      return;
    }
    res.writeHead(404);
    res.end();
  });

  const broker = {
    mintToken: async () => ({
      ok: true,
      accessToken: 'ya29.r2-p1-3-token-1234567890',
      expiresAt: Date.now() + 1_800_000,
      connectionRevision: 1,
      scopes: ['https://www.googleapis.com/auth/drive.readonly'],
    }),
    checkRevision: async (rev) => ({ ok: true, connectionRevision: rev }),
  };

  try {
    const initial = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      driveApiBase: driveServer.baseUrl,
      statfsImpl: HEALTHY_STATFS,
    });
    assert.equal((await initial.sync()).state, 'ok');

    // Replace GoogleDrive/Sub with a symlink pointing to outsideVictimDir, then trigger a partial
    // delta sync (maxFiles: 1) where `rm-1` (`GoogleDrive/Sub/remove-me.md`) is explicitly removed!
    await rm(join(gdriveStage, 'GoogleDrive/Sub'), { recursive: true, force: true });
    await symlink(outsideVictimDir, join(gdriveStage, 'GoogleDrive/Sub'));
    deltaPhase = true;

    const partialDelta = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      driveApiBase: driveServer.baseUrl,
      statfsImpl: HEALTHY_STATFS,
      maxFiles: 1,
    });
    await assert.rejects(partialDelta.sync(), /stage_path_escape_rejected/);
    assert.equal(existsSync(join(outsideVictimDir, 'remove-me.md')), true, 'file outside stage MUST NEVER be unlinked through symlinked parent dir');
  } finally {
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('Sol R2 P1#4/#5: initial rev-1 import whose post-import /check returns 500 still persists stagedRevision so rev-2 offline scan purges rev-1 first', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-r2-p1-45-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const gdriveState = join(serviceRoot, 'gdrive-state');
  const notesGStage = join(serviceRoot, 'notes-g-stage');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_r2_p1_45';

  await mkdir(nativeBrainDir, { recursive: true });
  await mkdir(notesGStage, { recursive: true });
  await writeFile(join(nativeBrainDir, 'native.md'), '# Native\n');
  await writeFile(join(notesGStage, 'rev1-note.md'), 'Source: Google Drive\nProvenance: google-derived.v1\n\n# Rev1 Note\n');

  const { binaryPath, pinPath } = await createFakeGbrain(work);

  let currentRev = 1;
  let driveDown = false;
  let checkSeq = ['ok', 'offline']; // pre-commit=200, post-import=500 on rev-1!

  const driveServer = await startHttpMock((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (driveDown) {
      res.writeHead(500);
      res.end('rev-2 drive outage');
      return;
    }
    if (url.pathname === '/changes/startPageToken') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ startPageToken: 'r2-p45-tok-1' }));
      return;
    }
    if (url.pathname === '/files') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        files: [{ id: 'rev1-doc', name: 'Rev1Secret.md', mimeType: 'text/markdown', size: '24', modifiedTime: '2026-12-01T00:00:00Z', parents: [] }],
      }));
      return;
    }
    if (url.pathname === '/files/rev1-doc') {
      res.writeHead(200, { 'content-type': 'text/markdown' });
      res.end('# Rev 1 Promoted Secret\n');
      return;
    }
    res.writeHead(404);
    res.end();
  });

  const broker = {
    mintToken: async () => ({
      ok: true,
      accessToken: 'ya29.r2-p1-45-token-1234567890',
      expiresAt: Date.now() + 1_800_000,
      connectionRevision: currentRev,
      scopes: ['https://www.googleapis.com/auth/drive.readonly'],
    }),
    checkRevision: async (rev) => {
      const next = checkSeq.length > 0 ? checkSeq.shift() : 'ok';
      if (next === 'offline') return { ok: false, offline: true, status: 500, reason: 'post_import_500' };
      return { ok: true, connectionRevision: rev };
    },
  };

  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    pinPath,
    databaseUrl: dbUrl,
  });

  try {
    await brain.open();
    await brain.index();
    await brain.importStagedGoogleSource({
      sourceId: 'notes-g',
      stageDir: notesGStage,
      activeEntries: [{ sourcePath: 'rev1-note.md', stagedPath: 'rev1-note.md', slug: 'rev1-note' }],
    });

    const indexer = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      gbrain: brain,
      driveApiBase: driveServer.baseUrl,
      statfsImpl: HEALTHY_STATFS,
    });

    // Step 1: Initial rev-1 scan promotes files to live stage + GBrain, then post-import /check returns 500.
    const rev1Res = await indexer.sync();
    assert.equal(rev1Res.state, 'offline');
    assert.equal(rev1Res.preservedLastGood, false);
    assert.equal(await indexer.readCheckpoint(), null, 'checkpoint must NOT be committed when post-import /check fails');
    assert.deepEqual(await listAllFiles(gdriveStage), ['GoogleDrive/Rev1Secret.md']);
    assert.ok((await readFakeSources(serviceRoot, dbUrl)).find(s => s.id === 'gdrive'));

    // Step 2: Subsequent rev-2 scan runs while Drive is offline (500) -> MUST purge promoted rev-1 FIRST!
    currentRev = 2;
    driveDown = true;
    const rev2Res = await indexer.sync();
    assert.equal(rev2Res.state, 'offline');
    assert.equal(rev2Res.preservedLastGood, false);
    assert.deepEqual(await listAllFiles(gdriveStage), [], 'promoted rev-1 stage MUST be purged on rev-2 scan even when rev-2 fails');
    const sourcesAfterRev2 = await readFakeSources(serviceRoot, dbUrl);
    assert.equal(sourcesAfterRev2.find(s => s.id === 'gdrive'), undefined, 'promoted rev-1 gdrive MUST be purged on rev-2');
    assert.equal(sourcesAfterRev2.find(s => s.id === 'notes-g'), undefined, 'notes-g MUST be purged on rev-2');
    assert.equal(sourcesAfterRev2.find(s => s.id === 'drive-brain')?.page_count, 1);
  } finally {
    await brain.close();
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('Sol R2 P1#6: maxFiles:1 partial run with two Drive files sharing the same name disambiguates new file and keeps retained file & GBrain slug untouched', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-r2-p1-6-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const gdriveState = join(serviceRoot, 'gdrive-state');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_r2_p1_6';

  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'native.md'), '# Native\n');

  const { binaryPath, pinPath } = await createFakeGbrain(work);

  const driveServer = await startHttpMock((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (url.pathname === '/changes/startPageToken') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ startPageToken: 'r2-p6-tok-1' }));
      return;
    }
    if (url.pathname === '/files') {
      res.writeHead(200, { 'content-type': 'application/json' });
      // Initial sync has `id-z` named `dup.md` -> staged at `GoogleDrive/dup.md`.
      res.end(JSON.stringify({
        files: [
          { id: 'id-z', name: 'dup.md', mimeType: 'text/markdown', size: '30', modifiedTime: '2026-12-01T00:00:00Z', parents: [] },
        ],
      }));
      return;
    }
    if (url.pathname === '/changes') {
      res.writeHead(200, { 'content-type': 'application/json' });
      // Delta adds a second file `id-a` ALSO named `dup.md` (which sorts BEFORE `id-z`!).
      res.end(JSON.stringify({
        newStartPageToken: 'r2-p6-tok-2',
        changes: [
          {
            fileId: 'id-a',
            removed: false,
            file: { id: 'id-a', name: 'dup.md', mimeType: 'text/markdown', size: '30', modifiedTime: '2026-12-02T00:00:00Z', parents: [] },
          },
        ],
      }));
      return;
    }
    if (url.pathname === '/files/id-z') {
      res.writeHead(200, { 'content-type': 'text/markdown' });
      res.end('# Retained Original File Z\nRETAINED_Z_BODY_CANARY\n');
      return;
    }
    if (url.pathname === '/files/id-a') {
      res.writeHead(200, { 'content-type': 'text/markdown' });
      res.end('# Newly Added File A\nNEW_A_BODY_CANARY\n');
      return;
    }
    res.writeHead(404);
    res.end();
  });

  const broker = {
    mintToken: async () => ({
      ok: true,
      accessToken: 'ya29.r2-p1-6-token-1234567890',
      expiresAt: Date.now() + 1_800_000,
      connectionRevision: 1,
      scopes: ['https://www.googleapis.com/auth/drive.readonly'],
    }),
    checkRevision: async (rev) => ({ ok: true, connectionRevision: rev }),
  };

  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    pinPath,
    databaseUrl: dbUrl,
  });

  try {
    await brain.open();
    const initial = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      gbrain: brain,
      driveApiBase: driveServer.baseUrl,
      statfsImpl: HEALTHY_STATFS,
    });
    assert.equal((await initial.sync()).state, 'ok');
    assert.deepEqual(await listAllFiles(gdriveStage), ['GoogleDrive/dup.md']);

    // Run delta with maxFiles: 1 — `id-a` (new `dup.md`) is processed first and hits maxFiles=1
    // before `id-z` (retained `dup.md`) is processed! `id-a` MUST disambiguate instead of
    // overwriting `GoogleDrive/dup.md`!
    const partialDelta = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      gbrain: brain,
      driveApiBase: driveServer.baseUrl,
      statfsImpl: HEALTHY_STATFS,
      maxFiles: 1,
    });
    const res = await partialDelta.sync();
    assert.equal(res.state, 'partial');
    assert.equal(res.truncatedReason, 'max_files');

    assert.deepEqual(await listAllFiles(gdriveStage), [
      'GoogleDrive/dup--id-a.md',
      'GoogleDrive/dup.md',
    ]);
    const retainedBody = await readFile(join(gdriveStage, 'GoogleDrive/dup.md'), 'utf8');
    const newBody = await readFile(join(gdriveStage, 'GoogleDrive/dup--id-a.md'), 'utf8');
    assert.match(retainedBody, /RETAINED_Z_BODY_CANARY/, 'retained file Z MUST NOT be overwritten by newly added file A');
    assert.match(newBody, /NEW_A_BODY_CANARY/, 'newly added file A must be staged under its disambiguated path');

    const gdriveSrc = (await readFakeSources(serviceRoot, dbUrl)).find(s => s.id === 'gdrive');
    assert.ok('googledrive/dup' in gdriveSrc.pages, 'retained file Z slug must remain intact in GBrain');
    assert.ok('googledrive/dup-id-a' in gdriveSrc.pages, 'new file A slug must be distinct in GBrain');
    assert.match(gdriveSrc.pages['googledrive/dup'].compiled_truth, /RETAINED_Z_BODY_CANARY/);
    assert.match(gdriveSrc.pages['googledrive/dup-id-a'].compiled_truth, /NEW_A_BODY_CANARY/);
  } finally {
    await brain.close();
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('G2-B slug-bound unit invariants: short paths unchanged, 280+ char & >200-byte UTF-8 paths bounded with zero collisions and valid surrogate boundaries', async () => {
  // 1. Short paths remain 100% unchanged.
  const shortHot = 'GoogleDrive/2. Projects/Atum/Roadmap.md';
  assert.equal(boundStagedPath(shortHot), shortHot);
  assert.equal(boundStagedPath('GoogleDrive/2. Projects/Atum/notes.txt.md'), 'GoogleDrive/2. Projects/Atum/notes.txt.md');
  const shortCat = 'GoogleDrive/2. Projects/Atum/_google-catalogue.md';
  assert.equal(boundStagedPath(shortCat, { isCatalogue: true }), shortCat);

  // 2. Two distinct 280+ char paths with identical 230-char prefixes produce distinct bounded paths & slugs.
  const sharedPrefix = [
    'GoogleDrive',
    '2. Projects',
    'Atum Platform Engineering and Product Architecture 2026',
    'Notion Workspace Export Full Backup Archive September',
    'Customer Discovery Interviews and Technical Design Reviews',
    'Subproject Alpha Detailed Meeting Notes Section',
  ].join('/');
  assert.ok(sharedPrefix.length >= 230, `expected >=230 prefix, got ${sharedPrefix.length}`);
  const longA = `${sharedPrefix}/Quarterly Planning Synthesis Part One Final Version.md`;
  const longB = `${sharedPrefix}/Quarterly Planning Synthesis Part Two Final Version.md`;
  const longCase = `${sharedPrefix}/quarterly planning synthesis part one final version.md`;
  assert.ok(deriveSlug(longA).length > MAX_GBRAIN_SLUG_LENGTH);
  assert.ok(deriveSlug(longB).length > MAX_GBRAIN_SLUG_LENGTH);

  const boundedA = boundStagedPath(longA);
  const boundedB = boundStagedPath(longB);
  const boundedCase = boundStagedPath(longCase);
  assert.equal(boundedA, boundStagedPath(longA), 'bounded path must be deterministic');
  assert.notEqual(boundedA, boundedB);
  assert.notEqual(boundedA.toLowerCase(), boundedB.toLowerCase());
  assert.notEqual(boundedA.toLowerCase(), boundedCase.toLowerCase());
  assert.notEqual(deriveSlug(boundedA), deriveSlug(boundedB));
  assert.notEqual(deriveSlug(boundedA), deriveSlug(boundedCase));

  for (const p of [boundedA, boundedB, boundedCase]) {
    assert.equal(validateRelativePath(p), true);
    assert.ok(p.startsWith('GoogleDrive/_long/'));
    assert.ok(deriveSlug(p).length <= MAX_BOUNDED_SLUG_LENGTH);
    assert.ok(deriveSlug(p).length <= MAX_GBRAIN_SLUG_LENGTH);
    assert.equal(parseGoogleCataloguePagePath(p), null);
    for (const seg of p.split('/')) {
      assert.ok(Buffer.byteLength(seg, 'utf8') <= MAX_STAGED_SEGMENT_BYTES);
    }
  }

  // 3. Multi-byte UTF-8 (Vietnamese + CJK + emoji surrogate pairs) >200 bytes even when slug < 240 chars.
  const multibyteSegment = `${'Tiếng Việt kế hoạch dự án 🚀 '.repeat(10)}end`;
  const multibytePath = `GoogleDrive/Notes/${multibyteSegment}.md`;
  assert.ok(Buffer.byteLength(`${multibyteSegment}.md`, 'utf8') > MAX_STAGED_SEGMENT_BYTES);
  const boundedUtf8 = boundStagedPath(multibytePath);
  assert.equal(validateRelativePath(boundedUtf8), true);
  assert.ok(deriveSlug(boundedUtf8).length <= MAX_BOUNDED_SLUG_LENGTH);
  assert.equal(boundedUtf8.isWellFormed(), true, 'clamping must never split UTF-16 surrogate pairs');
  for (const seg of boundedUtf8.split('/')) {
    assert.ok(Buffer.byteLength(seg, 'utf8') <= MAX_STAGED_SEGMENT_BYTES);
  }

  // 3b. Disambiguation on a borderline 238-char path still stays strictly <= 240 slug chars.
  const borderlineDir = `GoogleDrive/${'segment-'.repeat(27)}edge`;
  const borderlinePath = `${borderlineDir}/note.md`;
  assert.ok(deriveSlug(borderlinePath).length <= MAX_BOUNDED_SLUG_LENGTH && deriveSlug(borderlinePath).length >= 230);
  const borderlineBoundedDisambig = boundStagedPath(borderlinePath, {
    originalPath: borderlinePath,
    disambiguator: 'fileid99',
    forceBound: true,
  });
  assert.equal(validateRelativePath(borderlineBoundedDisambig), true);
  assert.ok(deriveSlug(borderlineBoundedDisambig).length <= MAX_BOUNDED_SLUG_LENGTH);
  for (const seg of borderlineBoundedDisambig.split('/')) {
    assert.ok(Buffer.byteLength(seg, 'utf8') <= MAX_STAGED_SEGMENT_BYTES);
  }

  // 4. Cold catalogue pages under a 260+ char nested folder stay bounded, preserve full folder in frontmatter,
  //    and remain recognized by parseGoogleCataloguePagePath.
  const deepColdFolder = `${sharedPrefix}/Design Assets Videos and Binaries`;
  assert.ok(deepColdFolder.length >= 260);
  const catPages = buildGoogleCataloguePages([
    { sourcePath: `${deepColdFolder}/deck-1.pdf`, root: 'GoogleDrive', folder: deepColdFolder, name: 'deck-1.pdf', fileId: 'cold-1', sizeBytes: 5_000_000, reason: 'unsupported_type' },
    { sourcePath: `${deepColdFolder}/deck-2.pdf`, root: 'GoogleDrive', folder: deepColdFolder, name: 'deck-2.pdf', fileId: 'cold-2', sizeBytes: 6_000_000, reason: 'unsupported_type' },
  ], { maxRowsPerPage: 1 });
  assert.equal(catPages.length, 2);
  for (let i = 0; i < catPages.length; i += 1) {
    const page = catPages[i];
    assert.equal(validateRelativePath(page.stagedPath), true);
    assert.ok(page.stagedPath.startsWith('GoogleDrive/_long/'));
    assert.equal(page.slug, deriveSlug(page.stagedPath));
    assert.ok(page.slug.length <= MAX_BOUNDED_SLUG_LENGTH);
    assert.ok(page.slug.length <= MAX_GBRAIN_SLUG_LENGTH);
    const parsedCat = parseGoogleCataloguePagePath(page.stagedPath);
    assert.ok(parsedCat !== null, 'bounded catalogue stagedPath must still be recognized by parseGoogleCataloguePagePath');
    assert.equal(parsedCat.partNum, i + 1);
    assert.ok(page.catalogueContent.includes(`folder: "${deepColdFolder}"`), 'full original folder preserved in frontmatter');
    assert.ok(page.catalogueContent.includes(`# Google Drive Catalogue — ${deepColdFolder}`), 'full original folder preserved in heading');
  }

  // 5. Only Google projections change. Native policy 1C retains its original identity.
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-scan-long-slug-')));
  try {
    const brainDir = join(work, 'Brain');
    const nestedRel = [
      '2. Projects',
      'Atum Platform Deep Nested Folder Alpha 0123456789',
      'Notion Export Subtree Beta 01234567890123456789',
      'Architecture Notes Gamma 0123456789012345678901',
      'Implementation Details Delta 012345678901234567',
      'Deep Design Memo Epsilon 0123456789012345678901',
    ];
    await mkdir(join(brainDir, ...nestedRel), { recursive: true });
    await writeFile(join(brainDir, ...nestedRel, 'Very Long Local Design Document Name.md'), '# Deep Local Note\n');
    const scanAs = provenanceClass => scanDriveEntries([{ name: 'Brain', path: brainDir, optional: false }], 'https://drive.example', {
      provenanceClass,
      driveLinkFn: (base, rel) => `${base}/${encodeURIComponent(rel)}`,
    });
    const native = await scanAs('native');
    assert.equal(native.entries[0].stagedPath, native.entries[0].source);
    assert.equal(native.entries[0].slug, deriveSlug(native.entries[0].source));
    const scan = await scanAs('google');
    assert.equal(scan.entries.length, 1);
    const entry = scan.entries[0];
    assert.ok(entry.source.includes('Very Long Local Design Document Name.md'));
    assert.ok(deriveSlug(entry.stagedPath).length <= MAX_BOUNDED_SLUG_LENGTH);
    assert.equal(entry.slug, deriveSlug(entry.stagedPath));
  } finally {
    await rm(work, { recursive: true, force: true });
  }
});

test('G2-B production regression: 280+ char nested Notion paths (hot Docs/md/txt, prefix collisions, case/duplicate collisions, and 260+ char cold catalogues) import cleanly with zero churn and clean delete/demote purge', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-long-slug-')));
  const driveRoot = join(work, 'native-drive');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const gdriveState = join(serviceRoot, 'gdrive-state');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_long_slug';
  await mkdir(join(driveRoot, 'Brain'), { recursive: true });
  const { binaryPath, pinPath } = await createFakeGbrain(work);

  const folderChain = [
    { id: 'f1', name: '2. Projects', parents: [] },
    { id: 'f2', name: 'Atum Platform Engineering and Knowledge Architecture', parents: ['f1'] },
    { id: 'f3', name: 'Notion Workspace Export Complete Snapshot 2026-12', parents: ['f2'] },
    { id: 'f4', name: 'Product Specifications Customer Research and Launch Playbooks', parents: ['f3'] },
    { id: 'f5', name: 'Deeply Nested Workstream Milestones and Design Reviews', parents: ['f4'] },
    { id: 'f6', name: 'Substream Artifacts and Retrospective Notes Archive', parents: ['f5'] },
  ];
  const deepFolderOriginal = ['GoogleDrive', ...folderChain.map(f => f.name)].join('/');
  assert.ok(deepFolderOriginal.length >= 260, `deep folder must be >= 260 chars, got ${deepFolderOriginal.length}`);

  const initialFiles = [
    ...folderChain.map(f => ({ ...f, mimeType: 'application/vnd.google-apps.folder' })),
    // Normal short path -> must stay 100% unchanged!
    { id: 'short-1', name: 'Short Note.md', mimeType: 'text/markdown', size: '32', modifiedTime: '2026-12-01T00:00:00Z', parents: ['f1'] },
    // Two distinct 280+ char paths with identical 230+ char prefix (Doc export + .md media)
    { id: 'long-a', name: 'Quarterly Architecture Review Synthesis Alpha Document', mimeType: 'application/vnd.google-apps.document', modifiedTime: '2026-12-01T00:00:00Z', parents: ['f6'] },
    { id: 'long-b', name: 'Quarterly Architecture Review Synthesis Beta Document.md', mimeType: 'text/markdown', size: '80', modifiedTime: '2026-12-01T00:00:00Z', parents: ['f6'] },
    // Case-only difference on a 280+ char path + .txt media
    { id: 'long-case', name: 'quarterly architecture review synthesis beta document.md', mimeType: 'text/markdown', size: '80', modifiedTime: '2026-12-01T00:00:00Z', parents: ['f6'] },
    { id: 'long-txt', name: 'Quarterly Architecture Review Raw Transcript Log.txt', mimeType: 'text/plain', size: '64', modifiedTime: '2026-12-01T00:00:00Z', parents: ['f6'] },
    // Exact duplicate Drive filename in the same 260+ char folder (two distinct fileIds!)
    { id: 'long-dup-1', name: 'Duplicate Deep Spec.md', mimeType: 'text/markdown', size: '48', modifiedTime: '2026-12-01T00:00:00Z', parents: ['f6'] },
    { id: 'long-dup-2', name: 'Duplicate Deep Spec.md', mimeType: 'text/markdown', size: '48', modifiedTime: '2026-12-01T00:00:00Z', parents: ['f6'] },
    // Real hot file literally named `_google-catalogue.md` inside the 260+ char folder!
    { id: 'long-real-cat', name: '_google-catalogue.md', mimeType: 'text/markdown', size: '60', modifiedTime: '2026-12-01T00:00:00Z', parents: ['f6'] },
    // Two cold binary files in the 260+ char folder -> with catalogueMaxRows: 1 generates part 1 & part 2!
    { id: 'cold-1', name: 'Architecture Walkthrough Video 1.mp4', mimeType: 'video/mp4', size: '25000000', modifiedTime: '2026-12-01T00:00:00Z', parents: ['f6'] },
    { id: 'cold-2', name: 'Architecture Walkthrough Video 2.mp4', mimeType: 'video/mp4', size: '30000000', modifiedTime: '2026-12-01T00:00:00Z', parents: ['f6'] },
  ];

  const bodiesById = {
    'short-1': '# Short Note\nSHORT_CANARY\n',
    'long-a': 'LONG_DOC_ALPHA_EXPORT_CANARY',
    'long-b': '---\ntitle: Beta Spec\nslug: evil/should-be-stripped\n---\n# Beta Spec\nLONG_MD_BETA_CANARY\n',
    'long-case': '# Lowercase Beta Spec\nLONG_CASE_CANARY\n',
    'long-txt': 'LONG_TXT_TRANSCRIPT_CANARY\n',
    'long-dup-1': '# Dup One\nLONG_DUP_ONE_CANARY\n',
    'long-dup-2': '# Dup Two\nLONG_DUP_TWO_CANARY\n',
    'long-real-cat': '# Real User Catalogue File\nLONG_REAL_CAT_CANARY\n',
  };

  let downloadCalls = [];
  let changesPayload = { newStartPageToken: 'tok-2', changes: [] };

  const driveServer = await startHttpMock((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (url.pathname === '/changes/startPageToken') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ startPageToken: 'tok-1' }));
      return;
    }
    if (url.pathname === '/files') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ files: initialFiles }));
      return;
    }
    if (url.pathname === '/changes') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify(changesPayload));
      return;
    }
    const exportMatch = url.pathname.match(/^\/files\/([^/]+)\/export$/);
    if (exportMatch) {
      const id = decodeURIComponent(exportMatch[1]);
      downloadCalls.push(`export:${id}`);
      res.writeHead(200, { 'content-type': 'text/plain; charset=utf-8' });
      res.end(bodiesById[id] ?? '');
      return;
    }
    const mediaMatch = url.pathname.match(/^\/files\/([^/]+)$/);
    if (mediaMatch) {
      const id = decodeURIComponent(mediaMatch[1]);
      downloadCalls.push(`media:${id}`);
      res.writeHead(200, { 'content-type': 'text/markdown; charset=utf-8' });
      res.end(bodiesById[id] ?? '');
      return;
    }
    res.writeHead(404);
    res.end();
  });

  const broker = {
    async mintToken() { return { ok: true, accessToken: 'tok-long-slug', connectionRevision: 7, scopes: [] }; },
    async checkRevision(rev) { return { ok: true, connectionRevision: rev }; },
  };

  let brain = null;
  try {
    brain = new DriveBrain({
      brain: join(driveRoot, 'Brain'),
      root: serviceRoot,
      driveBase: 'https://drive.atum.test/files',
      binary: binaryPath,
      pinPath,
      databaseUrl: dbUrl,
    });
    await brain.open();
    const indexer = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      gbrain: brain,
      driveApiBase: driveServer.baseUrl,
      statfsImpl: HEALTHY_STATFS,
      catalogueMaxRows: 1,
      maxFileBytes: 1024,
    });

    // 1. Initial full sync MUST succeed (fake GBrain rejects any slug > 255!).
    const r1 = await indexer.sync();
    assert.equal(r1.state, 'ok');
    assert.equal(r1.counts.hot, 8);
    assert.equal(r1.counts.cold, 2);
    assert.equal(r1.counts.cataloguePages, 2);
    assert.equal(r1.importResult.imported, 10);

    const stagedFiles1 = await listAllFiles(gdriveStage);
    assert.equal(stagedFiles1.length, 10);

    // Short path MUST remain 100% unchanged!
    assert.ok(stagedFiles1.includes('GoogleDrive/2. Projects/Short Note.md'), 'short path must remain unchanged');

    // Every staged file MUST satisfy <= 240 slug chars (strictly <= 255) and <= 200 UTF-8 bytes per segment.
    const slugs1 = new Set();
    for (const rel of stagedFiles1) {
      assert.equal(validateRelativePath(rel), true);
      const slug = deriveSlug(rel);
      assert.ok(slug.length <= MAX_BOUNDED_SLUG_LENGTH, `slug too long (${slug.length}): ${slug}`);
      assert.ok(slug.length <= MAX_GBRAIN_SLUG_LENGTH);
      assert.equal(slugs1.has(slug), false, `duplicate slug detected: ${slug}`);
      slugs1.add(slug);
      for (const seg of rel.split('/')) {
        assert.ok(Buffer.byteLength(seg, 'utf8') <= MAX_STAGED_SEGMENT_BYTES, `segment too long: ${seg}`);
      }
    }

    const state1 = JSON.parse(await readFile(join(gdriveState, 'gdrive-state.json'), 'utf8'));
    const byFileId = new Map();
    const catalogueEntries = [];
    for (const [stagedPath, meta] of Object.entries(state1.stagedByPath)) {
      if (meta.isCatalogue) catalogueEntries.push({ stagedPath, ...meta });
      else byFileId.set(meta.fileId, { stagedPath, ...meta });
    }

    // Verify full original paths are preserved inside staged markdown content for every long hot file.
    for (const [fid, expectedCanary] of [
      ['long-a', 'LONG_DOC_ALPHA_EXPORT_CANARY'],
      ['long-b', 'LONG_MD_BETA_CANARY'],
      ['long-case', 'LONG_CASE_CANARY'],
      ['long-txt', 'LONG_TXT_TRANSCRIPT_CANARY'],
      ['long-dup-1', 'LONG_DUP_ONE_CANARY'],
      ['long-dup-2', 'LONG_DUP_TWO_CANARY'],
      ['long-real-cat', 'LONG_REAL_CAT_CANARY'],
    ]) {
      const entry = byFileId.get(fid);
      assert.ok(entry, `missing staged entry for ${fid}`);
      assert.ok(entry.stagedPath.startsWith('GoogleDrive/_long/'), `expected bounded path for ${fid}, got ${entry.stagedPath}`);
      assert.equal(parseGoogleCataloguePagePath(entry.stagedPath), null, `hot file ${fid} must never match catalogue path regex`);
      const content = await readFile(join(gdriveStage, entry.stagedPath), 'utf8');
      assert.ok(content.includes(`Path: ${entry.originalPath}`), `full original path missing in ${fid}`);
      assert.ok(content.includes(expectedCanary), `body canary missing in ${fid}`);
      assert.doesNotMatch(content, /evil\/should-be-stripped/);
    }
    assert.notEqual(byFileId.get('long-a').stagedPath, byFileId.get('long-b').stagedPath);
    assert.notEqual(byFileId.get('long-b').stagedPath.toLowerCase(), byFileId.get('long-case').stagedPath.toLowerCase());
    assert.notEqual(byFileId.get('long-dup-1').stagedPath.toLowerCase(), byFileId.get('long-dup-2').stagedPath.toLowerCase());

    // Verify both bounded cold catalogue pages are recognized as catalogue pages & preserve full folder.
    assert.equal(catalogueEntries.length, 2);
    const catParts = catalogueEntries.map(e => parseGoogleCataloguePagePath(e.stagedPath)?.partNum).sort();
    assert.deepEqual(catParts, [1, 2]);
    for (const cat of catalogueEntries) {
      assert.ok(cat.stagedPath.startsWith('GoogleDrive/_long/'));
      const catContent = await readFile(join(gdriveStage, cat.stagedPath), 'utf8');
      assert.ok(catContent.includes(`folder: "${deepFolderOriginal}"`));
      assert.ok(catContent.includes(`# Google Drive Catalogue — ${deepFolderOriginal}`));
    }

    // 2. Re-sync with zero changes: deterministic staged paths & slugs, zero re-download churn!
    downloadCalls = [];
    const r2 = await indexer.sync();
    assert.equal(r2.state, 'ok');
    assert.equal(r2.mode, 'delta');
    assert.deepEqual(downloadCalls, [], 'unchanged long files MUST NOT be re-downloaded on incremental sync');
    assert.deepEqual(await listAllFiles(gdriveStage), stagedFiles1, 'staged paths must be identical across re-sync');

    // 3. Delete one long hot file (`long-a`), demote another (`long-b` -> oversize > 1024 bytes),
    //    and remove one cold video (`cold-2` -> drops catalogue from 2 parts to 1 part!).
    const deletedMeta = byFileId.get('long-a');
    const demotedMeta = byFileId.get('long-b');
    const catPart2Meta = catalogueEntries.find(e => parseGoogleCataloguePagePath(e.stagedPath)?.partNum === 2);
    changesPayload = {
      newStartPageToken: 'tok-3',
      changes: [
        { fileId: 'long-a', removed: true },
        {
          fileId: 'long-b',
          removed: false,
          file: {
            id: 'long-b',
            name: 'Quarterly Architecture Review Synthesis Beta Document.md',
            mimeType: 'text/markdown',
            size: '999999', // exceeds maxFileBytes (1024) -> demoted to cold!
            modifiedTime: '2026-12-02T00:00:00Z',
            parents: ['f6'],
          },
        },
        { fileId: 'cold-2', removed: true },
      ],
    };

    const r3 = await indexer.sync();
    assert.equal(r3.state, 'ok');
    assert.equal(r3.counts.hot, 6);
    assert.equal(r3.counts.cold, 2); // cold-1 + demoted long-b -> still 2 cold rows (2 catalogue parts)

    const stagedFiles3 = await listAllFiles(gdriveStage);
    assert.equal(stagedFiles3.includes(deletedMeta.stagedPath), false, 'deleted long hot file must be pruned from stage');
    assert.equal(stagedFiles3.includes(demotedMeta.stagedPath), false, 'demoted long hot file must be pruned from stage');

    const state3 = JSON.parse(await readFile(join(gdriveState, 'gdrive-state.json'), 'utf8'));
    assert.equal(deletedMeta.stagedPath in state3.stagedByPath, false);
    assert.equal(demotedMeta.stagedPath in state3.stagedByPath, false);

    const gdriveSrc3 = (await readFakeSources(serviceRoot, dbUrl)).find(s => s.id === 'gdrive');
    assert.equal(deletedMeta.slug in gdriveSrc3.pages, false, 'deleted long file slug must be removed from GBrain');
    assert.equal(demotedMeta.slug in gdriveSrc3.pages, false, 'demoted long file slug must be removed from GBrain');
    assert.ok(byFileId.get('long-case').slug in gdriveSrc3.pages, 'remaining sibling long file must stay in GBrain');

    // 4. Now delete the remaining cold files (`cold-1` and demoted `long-b`) -> BOTH bounded cold catalogue pages
    //    must be cleanly pruned from disk & removed from GBrain!
    changesPayload = {
      newStartPageToken: 'tok-4',
      changes: [
        { fileId: 'cold-1', removed: true },
        { fileId: 'long-b', removed: true },
      ],
    };
    const r4 = await indexer.sync();
    assert.equal(r4.state, 'ok');
    assert.equal(r4.counts.cold, 0);
    assert.equal(r4.counts.cataloguePages, 0);

    const stagedFiles4 = await listAllFiles(gdriveStage);
    assert.equal(stagedFiles4.includes(catPart2Meta.stagedPath), false, 'removed cold catalogue page must be pruned');
    assert.equal(stagedFiles4.some(p => parseGoogleCataloguePagePath(p) !== null), false, 'zero cold catalogue pages should remain');
    const gdriveSrc4 = (await readFakeSources(serviceRoot, dbUrl)).find(s => s.id === 'gdrive');
    for (const cat of catalogueEntries) {
      assert.equal(cat.slug in gdriveSrc4.pages, false, `removed catalogue slug ${cat.slug} must be deleted from GBrain`);
    }
  } finally {
    if (brain) await brain.close();
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

async function recoveryFixture(t, files) {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-recovery-')));
  const root = join(work, 'service');
  const stageRoot = join(root, 'gdrive-stage');
  const stateDir = join(root, 'gdrive-state');
  const nativeDriveRoot = join(work, 'native');
  const brainDir = join(nativeDriveRoot, 'Brain');
  await mkdir(brainDir, { recursive: true });
  await mkdir(stageRoot, { recursive: true });
  await mkdir(stateDir);
  const { binaryPath, pinPath } = await createFakeGbrain(work);
  const databaseUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_gdrive_recovery';
  const gbrain = new DriveBrain({
    root, brain: brainDir, driveBase: 'https://drive.atum.test/files', binary: binaryPath, pinPath, databaseUrl,
  });
  t.after(async () => {
    await gbrain.close();
    await rm(work, { recursive: true, force: true });
  });
  await gbrain.open();
  const changes = [];
  const options = {
    stageRoot, stateDir, nativeDriveRoot, gbrain, statfsImpl: HEALTHY_STATFS,
    broker: {
      mintToken: async () => ({ ok: true, accessToken: 'test', connectionRevision: 7 }),
      checkRevision: async () => ({ ok: true, connectionRevision: 7 }),
    },
    driveApiBase: 'https://drive.test',
    fetchImpl: async url => {
      const { pathname } = new URL(url);
      if (pathname === '/changes/startPageToken') return Response.json({ startPageToken: 'first' });
      if (pathname === '/files') return Response.json({ files });
      if (pathname === '/changes') return Response.json({ changes, newStartPageToken: 'next' });
      return new Response('# ' + pathname);
    },
  };
  return {
    ...options, changes, statePath: join(stateDir, 'gdrive-state.json'),
    sync: overrides => new GdriveIndexer({ ...options, ...overrides }).sync(),
    pages: async () => (await readFakeSources(root, databaseUrl)).find(s => s.id === 'gdrive').pages,
  };
}

test('G2-B recovers a failed 444/534 import with empty stagedByPath during capped and complete retries', async t => {
  const files = [];
  const fx = await recoveryFixture(t, files);
  const folders = ['a'.repeat(135), 'b'.repeat(135)];
  const deep = ['GoogleDrive', ...folders].join('/');
  await mkdir(join(fx.stageRoot, deep), { recursive: true });
  folders.forEach((name, i) => files.push({
    id: 'folder' + i, name, parents: i ? ['folder0'] : [], mimeType: 'application/vnd.google-apps.folder',
  }));
  for (let i = 0; i < 534; i++) {
    const name = 'note-' + i + '.md';
    const tooLong = i >= 444;
    files.push({ id: String(i), name, parents: tooLong ? ['folder1'] : [], mimeType: 'text/markdown' });
    await writeFile(join(fx.stageRoot, tooLong ? deep : 'GoogleDrive', name), '# previous ' + i);
  }
  await writeFile(fx.statePath, JSON.stringify({
    schema: GDRIVE_STATE_SCHEMA, stagedRevision: 7, connectionRevision: 7, stagedByPath: {}, files: {}, folders: {},
  }));
  await assert.rejects(fx.gbrain.importStagedGoogleSource({ stageDir: fx.stageRoot }), /native_import_incomplete/);
  assert.equal(Object.keys(await fx.pages()).length, 444);
  const capped = { maxFiles: 1 };
  const offline = await fx.sync({ ...capped, broker: { ...fx.broker, checkRevision: async () => ({ offline: true }) } });
  assert.equal(offline.state, 'offline');
  assert.equal((await listAllFiles(fx.stageRoot)).length, 534);
  const partial = await fx.sync(capped);
  assert.equal(partial.state, 'partial', partial.reason);
  assert.equal(partial.importResult.native.errors, 0);
  assert.equal((await listAllFiles(join(fx.stageRoot, deep))).length, 0);
  assert.equal(await readFile(join(fx.stageRoot, 'GoogleDrive/note-0.md'), 'utf8'), '# previous 0');
  assert.equal((await fx.pages())['googledrive/note-0'].compiled_truth, '# previous 0');
  const full = await fx.sync();
  assert.equal(full.state, 'ok', full.reason);
  assert.equal(full.importResult.imported, 534);
  assert.equal(Object.keys(await fx.pages()).length, 534);
  assert.equal((await listAllFiles(fx.stageRoot)).length, 534);
  assert.equal(Object.keys(JSON.parse(await readFile(fx.statePath)).stagedByPath).length, 534);
});

test('G2-B full recovery removes superseded 241–255 character pages and refuses symlinked stage parents', async t => {
  const parts = ['x'.repeat(116), 'y'.repeat(116)];
  const folder = ['GoogleDrive', ...parts].join('/');
  const old = folder + '/A.md';
  assert.ok(deriveSlug(old).length > 240 && deriveSlug(old).length <= 255);
  const fx = await recoveryFixture(t, [
    { id: 'x', name: parts[0], mimeType: 'application/vnd.google-apps.folder' },
    { id: 'y', name: parts[1], parents: ['x'], mimeType: 'application/vnd.google-apps.folder' },
    { id: 'a', name: 'A.md', parents: ['y'], mimeType: 'text/markdown' },
  ]);
  await mkdir(join(fx.stageRoot, folder), { recursive: true });
  await writeFile(join(fx.stageRoot, old), '# old');
  await writeFile(join(fx.stageRoot, folder, 'long-notion-export.md'), '# rejected');
  await assert.rejects(fx.gbrain.importStagedGoogleSource({ stageDir: fx.stageRoot }), /native_import_incomplete/);
  assert.ok((await fx.pages())[deriveSlug(old)]);
  const link = join(fx.stageRoot, 'GoogleDrive', 'redirect');
  await symlink(fx.nativeDriveRoot, link);
  await assert.rejects(fx.sync(), /stage_path_escape_rejected/);
  assert.equal(await readFile(join(fx.stageRoot, old), 'utf8'), '# old');
  await rm(link);
  const result = await fx.sync();
  assert.equal(result.state, 'ok', result.reason);
  assert.deepEqual(result.importResult.deletedSlugs, [deriveSlug(old)]);
  assert.deepEqual(await listAllFiles(fx.stageRoot), [boundStagedPath(old)]);
  assert.deepEqual(Object.keys(await fx.pages()), [deriveSlug(boundStagedPath(old))]);
});

test('G2-B real _long folders, catalogue retries and duplicate hot retries retain distinct page owners', async t => {
  const folder = (id, name, ...parents) => ({ id, name, parents, mimeType: 'application/vnd.google-apps.folder' });
  const hot = (id, name, ...parents) => ({ id, name, parents, mimeType: 'text/markdown' });
  const cold = (id, parent) => ({ id, name: id + '.pdf', parents: [parent], mimeType: 'application/pdf' });
  const deep = '2'.repeat(260); // sorts before the real _long folder
  const original = 'GoogleDrive/' + deep + '/Spec.md';
  const bounded = boundStagedPath(original);
  const [, , hash, basename] = bounded.split('/');
  const files = [
    folder('deep', deep), folder('real', '_long'), folder('hex', hash, 'real'),
    hot('user', basename, 'hex'), hot('user-cat', '_google-catalogue--cat1.md', 'hex'),
    hot('slug-alias', '_google-catalogue!.md', 'hex'),
    hot('same-id-1', 'Spec.md', 'deep'), hot('same-id-2', 'Spec.md', 'deep'),
    hot('same-id-3', 'Spec.md', 'deep'),
    cold('deep-cold', 'deep'), cold('user-cold', 'hex'),
    hot('accents', 'Kế hoạch! 🚀.md'), hot('plain', 'Ke hoach.md'),
    hot('symbols', '☀️.md'), hot('more-symbols', '🚀.md'),
  ];
  const fx = await recoveryFixture(t, files);
  const initial = await fx.sync();
  assert.equal(initial.state, 'ok', initial.reason);
  const entries = Object.entries(JSON.parse(await readFile(fx.statePath)).stagedByPath);
  const pages = await fx.pages();
  assert.equal(entries.length, 12);
  assert.equal(Object.keys(pages).length, entries.length);
  for (const [path, meta] of entries) {
    assert.ok(validateRelativePath(path) && path.split('/').every(s => Buffer.byteLength(s) <= 200));
    assert.equal(Boolean(parseGoogleCataloguePagePath(path)), meta.isCatalogue);
    assert.equal(meta.slug, deriveSlug(path));
    assert.ok(meta.slug && meta.slug.length <= 240);
    assert.equal(pages[meta.slug].relPath, path);
  }
  assert.equal(entries.find(([, m]) => m.fileId === 'user')[0], bounded);
  const [retry] = entries.find(([, m]) => m.isCatalogue && !m.originalPath.includes(deep));
  assert.match(retry, /--cat1\/_google-catalogue\.md$/);
  assert.equal(parseGoogleCataloguePagePath(retry).partNum, 1);
  const userPages = entries.filter(([, m]) => m.originalPath.startsWith('GoogleDrive/_long/'));
  assert.equal(userPages.length, 4);
  fx.changes.push(
    { fileId: 'same-id-1', removed: true },
    { fileId: 'same-id-3', removed: true },
    { fileId: 'same-id-2', file: { ...hot('same-id-2', 'Spec.md', 'deep'), size: '9999999' } },
    { fileId: 'deep-cold', removed: true },
  );
  const delta = await fx.sync();
  assert.equal(delta.state, 'ok', delta.reason);
  const remaining = await fx.pages();
  for (const [path, meta] of userPages) {
    assert.deepEqual(remaining[meta.slug], pages[meta.slug]);
    assert.equal(await readFile(join(fx.stageRoot, path), 'utf8'), pages[meta.slug].compiled_truth);
  }
  for (const [path, meta] of entries.filter(([, m]) => m.fileId?.startsWith('same-id-'))) {
    assert.equal(existsSync(join(fx.stageRoot, path)), false);
    assert.equal(remaining[meta.slug], undefined);
  }
});

test('G2-B slug grammar preserves dots, underscores and CJK, drops selectors, and bounds empty or dot slugs', () => {
  assert.equal(deriveSlug('GoogleDrive/ --Kế  hoạch-- /__東京..v2---Q4_!☀️.MD'), 'googledrive/ke-hoach/__東京..v2-q4_');
  assert.equal(deriveSlug('GoogleDrive/Đề án/文.件...md'.normalize('NFD')), 'googledrive/đe-an/文.件..');
  for (const raw of ['😀/!!!.md', 'GoogleDrive/!!!...md', 'GoogleDrive/!!!../a.md']) {
    const path = boundStagedPath(raw);
    assert.ok(validateRelativePath(path) && validateRelativePath(deriveSlug(path)));
  }
});

test('P1-GB8: bounded jittered retry recovers transient 429 (Retry-After), 5xx, and network errors on GET list/export/download calls', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-retry-ok-')));
  const driveRoot = join(work, 'native-drive');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const gdriveState = join(serviceRoot, 'gdrive-state');
  await mkdir(driveRoot, { recursive: true });

  const broker = {
    mintToken: async () => ({
      ok: true,
      accessToken: 'ya29.retry-success-token-123456',
      expiresAt: Date.now() + 1_800_000,
      connectionRevision: 1,
      scopes: ['https://www.googleapis.com/auth/drive.readonly'],
    }),
    checkRevision: async (rev) => ({ ok: true, connectionRevision: rev }),
  };

  const counts = { startToken: 0, list: 0, docExport: 0, mdDownload: 0 };
  const sleeps = [];
  const fetchImpl = async (urlStr, init) => {
    assert.equal(init.method, 'GET', 'only idempotent GET requests may hit Drive fetch');
    const url = new URL(urlStr);
    if (url.pathname === '/changes/startPageToken') {
      counts.startToken += 1;
      if (counts.startToken === 1) throw Object.assign(new Error('socket reset'), { code: 'ECONNRESET' });
      return new Response(JSON.stringify({ startPageToken: 'tok-retry-1' }), {
        status: 200,
        headers: { 'content-type': 'application/json' },
      });
    }
    if (url.pathname === '/files') {
      counts.list += 1;
      if (counts.list === 1) {
        return new Response(JSON.stringify({ error: { code: 429 } }), {
          status: 429,
          headers: { 'content-type': 'application/json', 'retry-after': '2' },
        });
      }
      if (counts.list === 2) {
        return new Response('transient 503', { status: 503 });
      }
      return new Response(JSON.stringify({
        files: [
          { id: 'doc-1', name: 'Roadmap', mimeType: 'application/vnd.google-apps.document', modifiedTime: '2026-12-21T00:00:00Z', parents: [] },
          { id: 'md-1', name: 'Notes.md', mimeType: 'text/markdown', size: '18', modifiedTime: '2026-12-21T00:00:00Z', parents: [] },
        ],
      }), {
        status: 200,
        headers: { 'content-type': 'application/json' },
      });
    }
    if (url.pathname === '/files/doc-1/export') {
      counts.docExport += 1;
      if (counts.docExport === 1) return new Response('bad gateway', { status: 502 });
      if (counts.docExport === 2) return new Response('gateway timeout', { status: 504 });
      return new Response('Exported Google Doc text\n', { status: 200, headers: { 'content-type': 'text/plain' } });
    }
    if (url.pathname === '/files/md-1') {
      counts.mdDownload += 1;
      if (counts.mdDownload === 1) return new Response('internal error', { status: 500 });
      return new Response('# Recovered note\n', { status: 200, headers: { 'content-type': 'text/markdown' } });
    }
    return new Response('not found', { status: 404 });
  };

  try {
    const indexer = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      driveApiBase: 'https://drive.test.local',
      fetchImpl,
      statfsImpl: HEALTHY_STATFS,
      maxRetryAttempts: 3,
      retryBaseDelayMs: 200,
      retryMaxDelayMs: 30_000,
      random: () => 0.5, // multiplier = 1 + 0.5 * 0.25 = 1.125
      sleepImpl: async (ms) => { sleeps.push(ms); },
    });

    const result = await indexer.sync();
    assert.equal(result.state, 'ok');
    assert.equal(result.counts.hot, 2);
    assert.deepEqual(counts, { startToken: 2, list: 3, docExport: 3, mdDownload: 2 });
    // Expected sleeps (resolvedItems sorts alphabetically: Notes.md before Roadmap):
    // - startToken network retry #1 (attempt 0): 200 * 1 * 1.125 = 225
    // - list 429 Retry-After: 2 -> 2000
    // - list 503 retry #2 (attempt 1): 200 * 2 * 1.125 = 450
    // - mdDownload 500 (attempt 0): 225
    // - docExport 502 (attempt 0): 225, 504 (attempt 1): 450
    assert.deepEqual(sleeps, [225, 2000, 450, 225, 225, 450]);
    assert.deepEqual(await listAllFiles(gdriveStage), [
      'GoogleDrive/Notes.md',
      'GoogleDrive/Roadmap.md',
    ]);
  } finally {
    await rm(work, { recursive: true, force: true });
  }
});

test('P1-GB8: never retries 400/401/403/404 or POST broker calls, caps/fails-fast on oversize Retry-After, and honors AbortSignal during retry sleep', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-retry-guards-')));
  const driveRoot = join(work, 'native-drive');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const gdriveState = join(serviceRoot, 'gdrive-state');
  await mkdir(driveRoot, { recursive: true });

  const broker = {
    mintToken: async () => ({
      ok: true,
      accessToken: 'ya29.retry-guard-token-123456',
      expiresAt: Date.now() + 1_800_000,
      connectionRevision: 2,
      scopes: ['https://www.googleapis.com/auth/drive.readonly'],
    }),
    checkRevision: async (rev) => ({ ok: true, connectionRevision: rev }),
  };

  try {
    // 1. Non-retryable 400, 401, 403 (including 403 quota), and 404 MUST execute exactly 1 attempt with 0 sleeps.
    for (const testCase of [
      { status: 400, body: '{}', expectedState: 'error' },
      { status: 401, body: '{}', expectedState: 'error' },
      { status: 403, body: JSON.stringify({ error: { errors: [{ reason: 'userRateLimitExceeded' }] } }), expectedState: 'quota' },
      { status: 403, body: JSON.stringify({ error: { errors: [{ reason: 'forbidden' }] } }), expectedState: 'error' },
      { status: 404, body: '{}', expectedState: 'error' },
    ]) {
      let attempts = 0;
      const sleeps = [];
      const indexer = new GdriveIndexer({
        stageRoot: gdriveStage,
        stateDir: gdriveState,
        nativeDriveRoot: driveRoot,
        broker,
        driveApiBase: 'https://drive.test.local',
        fetchImpl: async () => {
          attempts += 1;
          return new Response(testCase.body, {
            status: testCase.status,
            headers: { 'content-type': 'application/json' },
          });
        },
        statfsImpl: HEALTHY_STATFS,
        sleepImpl: async (ms) => { sleeps.push(ms); },
      });
      const res = await indexer.sync();
      assert.equal(res.state, testCase.expectedState, `status ${testCase.status}`);
      assert.equal(attempts, 1, `HTTP ${testCase.status} MUST NOT be retried`);
      assert.deepEqual(sleeps, [], `HTTP ${testCase.status} MUST NOT sleep`);
    }

    // 2. Retry-After exceeding retryMaxDelayMs (120s > 30s cap) fails fast in 1 attempt without hammering early.
    let capAttempts = 0;
    const capSleeps = [];
    const capIndexer = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      driveApiBase: 'https://drive.test.local',
      fetchImpl: async () => {
        capAttempts += 1;
        return new Response('{}', {
          status: 429,
          headers: { 'content-type': 'application/json', 'retry-after': '120' },
        });
      },
      statfsImpl: HEALTHY_STATFS,
      retryMaxDelayMs: 30_000,
      sleepImpl: async (ms) => { capSleeps.push(ms); },
    });
    const capRes = await capIndexer.sync();
    assert.equal(capRes.state, 'quota');
    assert.equal(capRes.retryAfterMs, 120_000);
    assert.equal(capAttempts, 1, 'oversize Retry-After MUST fail fast instead of waiting 120s or hammering early');
    assert.deepEqual(capSleeps, []);

    // 3. POST broker calls (/token, /check) MUST NEVER be retried on 429 or 500.
    let brokerTokenCalls = 0;
    const shellBroker = createShellGoogleDriveBroker({
      baseUrl: 'https://shell.test.local',
      hostSecret: TEST_HOST_SECRET,
      computer: TEST_COMPUTER,
      incarnation: TEST_INCARNATION,
      runtimeCredential: TEST_RUNTIME_CRED,
      owner: TEST_OWNER,
      agent: TEST_AGENT,
      generation: 1,
      processCredentialId: TEST_PROCESS,
      fetchImpl: async (_url, init) => {
        assert.equal(init.method, 'POST');
        brokerTokenCalls += 1;
        return new Response('{}', { status: 503 });
      },
    });
    const brokerRes = await shellBroker.mintToken();
    assert.equal(brokerRes.ok, false);
    assert.equal(brokerRes.offline, true);
    assert.equal(brokerTokenCalls, 1, 'mutating/POST broker call MUST NOT be retried');

    // 4. Exhausting 3 attempts on persistent 503 returns offline after exactly 3 attempts & 2 sleeps.
    let exhaustAttempts = 0;
    const exhaustSleeps = [];
    const exhaustIndexer = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      driveApiBase: 'https://drive.test.local',
      fetchImpl: async () => {
        exhaustAttempts += 1;
        return new Response('unavailable', { status: 503 });
      },
      statfsImpl: HEALTHY_STATFS,
      maxRetryAttempts: 3,
      retryBaseDelayMs: 100,
      random: () => 0,
      sleepImpl: async (ms) => { exhaustSleeps.push(ms); },
    });
    const exhaustRes = await exhaustIndexer.sync();
    assert.equal(exhaustRes.state, 'offline');
    assert.equal(exhaustAttempts, 3);
    assert.deepEqual(exhaustSleeps, [100, 200]);

    // 5. AbortSignal during retry sleep throws gdrive_sync_aborted immediately.
    const ac = new AbortController();
    const abortIndexer = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      driveApiBase: 'https://drive.test.local',
      fetchImpl: async () => new Response('retry me', { status: 503 }),
      statfsImpl: HEALTHY_STATFS,
      retryBaseDelayMs: 10_000,
    });
    setTimeout(() => ac.abort(), 50);
    await assert.rejects(abortIndexer.sync({ signal: ac.signal }), /gdrive_sync_aborted/);

    // An event-loop delay can exhaust the remaining budget even when the requested sleep fits.
    for (const [header, status, expectedSleeps] of [
      ['1', 429, [1000]],
      ['2', 429, []],
      ['-1', 503, [250]],
      ['9'.repeat(400), 429, []],
      ['Mon, 21 Dec 2026 05:03:01 GMT', 502, [1000]],
    ]) {
      let clock = Date.parse('2026-12-21T05:03:00Z');
      let calls = 0;
      const waits = [];
      const bounded = new GdriveIndexer({
        stageRoot: gdriveStage, stateDir: gdriveState, nativeDriveRoot: driveRoot,
        broker, statfsImpl: HEALTHY_STATFS, now: () => clock, maxElapsedMs: 2000, random: () => 0,
        fetchImpl: async () => {
          calls += 1;
          return new Response('busy', { status, headers: { 'retry-after': header } });
        },
        sleepImpl: async ms => { waits.push(ms); clock += 2001; },
      });
      assert.equal((await bounded.sync()).state, status === 429 ? 'quota' : 'offline');
      assert.deepEqual(waits, expectedSleeps, header);
      assert.equal(calls, 1, 'no retry at or after the deadline');
    }

    // A response producer can fail or stall in cancel(). Neither may strand the sync.
    let cancels = 0;
    const cleanup = new GdriveIndexer({
      stageRoot: gdriveStage, stateDir: gdriveState, nativeDriveRoot: driveRoot,
      broker, statfsImpl: HEALTHY_STATFS, retryBaseDelayMs: 0,
      fetchImpl: async () => new Response(new ReadableStream({
        cancel() {
          cancels += 1;
          if (cancels === 1) return new Promise(() => {});
          throw Error('cleanup failed');
        },
      }), { status: 503 }),
    });
    assert.equal((await cleanup.sync()).state, 'offline');
    assert.equal(cancels, 3);
  } finally {
    await rm(work, { recursive: true, force: true });
  }
});

test('Batch 5B: bounded-concurrency Google Drive download/export preserves deterministic accounting and aborts sibling fetches immediately on 401/quota', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-batch5b-')));
  const driveRoot = join(work, 'native-drive');
  const gdriveStage = join(work, 'gdrive-stage');
  const gdriveState = join(work, 'gdrive-state');
  await mkdir(driveRoot, { recursive: true });

  try {
    const broker = {
      mintToken: async () => ({ ok: true, accessToken: 'ya29.batch5b', expiresAt: Date.now() + 60_000, connectionRevision: 7, scopes: [] }),
      checkRevision: async (rev) => ({ ok: true, connectionRevision: rev }),
    };

    // 1. 10 dirty hot files download with concurrency <= 4 and deterministic accounting.
    const files10 = Array.from({ length: 10 }, (_, i) => ({
      id: `doc-${String(i).padStart(2, '0')}`,
      name: `note-${String(i).padStart(2, '0')}.md`,
      mimeType: 'text/markdown',
      size: '20',
      modifiedTime: '2026-12-20T00:00:00Z',
      parents: [],
    }));
    let active = 0;
    let peak = 0;
    const okIndexer = new GdriveIndexer({
      stageRoot: gdriveStage,
      stateDir: gdriveState,
      nativeDriveRoot: driveRoot,
      broker,
      driveApiBase: 'https://drive.test.local',
      statfsImpl: HEALTHY_STATFS,
      maxRetryAttempts: 1,
      fetchImpl: async (url) => {
        const u = new URL(String(url));
        if (u.pathname === '/changes/startPageToken') return Response.json({ startPageToken: 'tok-1' });
        if (u.pathname === '/files') return Response.json({ files: files10 });
        active += 1;
        peak = Math.max(peak, active);
        const num = Number(/doc-(\d+)/.exec(u.pathname)?.[1] ?? 0);
        // Reverse delay so later files complete earlier; final staging must remain deterministic.
        await new Promise(resolve => setTimeout(resolve, (10 - num) * 4));
        active -= 1;
        return new Response(`body-${String(num).padStart(2, '0')}xxxxxxxxxxxxx`, { status: 200 });
      },
    });

    const okRes = await okIndexer.sync();
    assert.equal(okRes.state, 'ok');
    assert.equal(okRes.counts.hot, 10);
    assert.equal(okRes.counts.totalHotBytes, 200);
    assert.equal(peak, 4, `expected bounded concurrency 4, got ${peak}`);

    // 2. Deterministic maxTotalBytes & maxFiles accounting across exported Google Docs (unknown declaredSize).
    const gdriveStageCap = join(work, 'gdrive-stage-cap');
    const gdriveStateCap = join(work, 'gdrive-state-cap');
    const docs6 = Array.from({ length: 6 }, (_, i) => ({
      id: `gdoc-${i}`,
      name: `Doc${i}`,
      mimeType: 'application/vnd.google-apps.document',
      modifiedTime: '2026-12-20T00:00:00Z',
      parents: [],
    }));
    const capIndexer = new GdriveIndexer({
      stageRoot: gdriveStageCap,
      stateDir: gdriveStateCap,
      nativeDriveRoot: driveRoot,
      broker,
      driveApiBase: 'https://drive.test.local',
      statfsImpl: HEALTHY_STATFS,
      maxFiles: 10,
      maxTotalBytes: 25, // Each doc exports 10 bytes -> Doc0 (10) + Doc1 (10) fit, Doc2..Doc5 hit cap_exceeded!
      maxRetryAttempts: 1,
      fetchImpl: async (url) => {
        const u = new URL(String(url));
        if (u.pathname === '/changes/startPageToken') return Response.json({ startPageToken: 'tok-cap' });
        if (u.pathname === '/files') return Response.json({ files: docs6 });
        const num = Number(/gdoc-(\d+)/.exec(u.pathname)?.[1] ?? 0);
        await new Promise(resolve => setTimeout(resolve, (6 - num) * 4));
        return new Response(`012345678${num}`, { status: 200 });
      },
    });

    const capRes = await capIndexer.sync();
    assert.equal(capRes.state, 'partial');
    assert.equal(capRes.truncatedReason, 'max_total_bytes');
    assert.equal(capRes.counts.hot, 2);
    assert.equal(capRes.counts.totalHotBytes, 20);
    assert.equal(capRes.counts.remaining, 4);
    assert.equal(capRes.counts.cold, 4);
    const stagedCapFiles = await listAllFiles(gdriveStageCap);
    assert.ok(stagedCapFiles.includes('GoogleDrive/Doc0.md'));
    assert.ok(stagedCapFiles.includes('GoogleDrive/Doc1.md'));
    assert.ok(!stagedCapFiles.includes('GoogleDrive/Doc2.md'));

    // An unknown-size new export before already staged files must leave the
    // excess staged files intact, without charging them to the hot budget.
    const mixed = new GdriveIndexer({
      stageRoot: gdriveStage, stateDir: gdriveState, nativeDriveRoot: driveRoot,
      broker, driveApiBase: 'https://drive.test.local', statfsImpl: HEALTHY_STATFS,
      maxTotalBytes: 25,
      fetchImpl: async url => {
        if (new URL(url).pathname === '/changes') return Response.json({
          changes: [{ fileId: docs6[0].id, file: docs6[0] }], newStartPageToken: 'mixed',
        });
        return new Response('0123456789');
      },
    });
    const delta = await mixed.sync();
    assert.equal(delta.mode, 'delta');
    assert.equal(delta.state, 'partial');
    assert.equal(delta.truncatedReason, 'max_total_bytes');
    assert.equal(delta.counts.hot, 1);
    assert.equal(delta.counts.totalHotBytes, 10);
    assert.equal(delta.counts.remaining, 10);
    assert.equal((await listAllFiles(gdriveStage)).length, 11);

    // A deadline crossed as the first GET starts must not discard its result
    // or promote the cursor past the three unstarted siblings.
    let clock = 1000, gets = 0;
    const timed = new GdriveIndexer({
      stageRoot: join(work, 'timed-stage'), stateDir: join(work, 'timed-state'),
      nativeDriveRoot: driveRoot, broker, driveApiBase: 'https://drive.test.local',
      statfsImpl: HEALTHY_STATFS, now: () => clock, maxElapsedMs: 100,
      fetchImpl: async url => {
        const { pathname } = new URL(url);
        if (pathname === '/changes/startPageToken') return Response.json({ startPageToken: 'timed' });
        if (pathname === '/files') return Response.json({ files: files10.slice(0, 4) });
        gets++;
        clock += 101;
        return new Response('started');
      },
    });
    const cutoff = await timed.sync();
    assert.equal(gets, 1);
    assert.equal(cutoff.state, 'partial');
    assert.equal(cutoff.truncatedReason, 'max_elapsed_ms');
    assert.equal(cutoff.counts.hot, 1);
    assert.equal(cutoff.counts.remaining, 3);
    assert.equal(cutoff.pageToken, null);

    // 3. Immediate abort of sibling in-flight fetches on auth or quota failure.
    for (const [mode, failStatus, expectedState] of [
      ['unauthorized', 401, 'denied'],
      ['forbidden', 403, 'denied'],
      ['quota', 429, 'quota'],
    ]) {
      const stageDir = join(work, `gdrive-stage-${mode}`);
      const stateDir = join(work, `gdrive-state-${mode}`);
      let abortedSiblings = 0;
      const failBroker = {
        mintToken: async () => ({ ok: true, accessToken: 'ya29.fail', expiresAt: Date.now() + 60_000, connectionRevision: 9, scopes: [] }),
        checkRevision: async () => mode !== 'quota'
          ? { ok: false, denied: true, status: 403, reason: 'revoked' }
          : { ok: true, connectionRevision: 9 },
      };
      const abortIndexer = new GdriveIndexer({
        stageRoot: stageDir,
        stateDir,
        nativeDriveRoot: driveRoot,
        broker: failBroker,
        driveApiBase: 'https://drive.test.local',
        statfsImpl: HEALTHY_STATFS,
        maxRetryAttempts: 1,
        fetchImpl: async (url, init) => {
          const u = new URL(String(url));
          if (u.pathname === '/changes/startPageToken') return Response.json({ startPageToken: 'tok-abort' });
          if (u.pathname === '/files') return Response.json({ files: files10.slice(0, 4) });
          if (u.pathname.includes('doc-00')) {
            return new Response('nope', { status: failStatus, headers: failStatus === 429 ? { 'retry-after': '30' } : {} });
          }
          // Sibling items hang until aborted by the batch controller.
          await new Promise((_, reject) => {
            if (init?.signal?.aborted) {
              abortedSiblings += 1;
              reject(new Error('aborted'));
              return;
            }
            init?.signal?.addEventListener('abort', () => {
              abortedSiblings += 1;
              reject(new Error('aborted'));
            }, { once: true });
          });
          return new Response('unreachable', { status: 200 });
        },
      });
      const res = await abortIndexer.sync();
      assert.equal(res.state, expectedState, `${mode} must yield ${expectedState}`);
      assert.ok(abortedSiblings >= 1, `${mode} must abort sibling in-flight downloads immediately`);
    }
  } finally {
    await rm(work, { recursive: true, force: true });
  }
});

test('REQ-S2-WORK-BRAIN-GOOGLE-UNRELIABLE-01: deadline abort mid-files.list, mid-changes.list, and mid-download/body yields partial max_elapsed_ms (never drive_unreachable) while genuine network failures stay offline/drive_unreachable', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-deadline-')));
  const driveRoot = join(work, 'native-drive');
  await mkdir(driveRoot, { recursive: true });

  const broker = {
    mintToken: async () => ({
      ok: true,
      accessToken: 'ya29.deadline-test-token-123456',
      expiresAt: Date.now() + 1_800_000,
      connectionRevision: 3,
      scopes: ['https://www.googleapis.com/auth/drive.readonly'],
    }),
    checkRevision: async (rev) => ({ ok: true, connectionRevision: rev }),
  };

  const hangUntilAbort = (signal) => new Promise((_, reject) => {
    if (signal?.aborted) {
      reject(signal.reason ?? Object.assign(new Error('aborted'), { name: 'TimeoutError' }));
      return;
    }
    signal?.addEventListener('abort', () => {
      reject(signal.reason ?? Object.assign(new Error('aborted'), { name: 'TimeoutError' }));
    }, { once: true });
  });

  try {
    // 1a. Genuine network failure (ECONNREFUSED) well before deadlineMs -> offline / drive_unreachable.
    {
      const stage = join(work, 'net-fail-stage');
      const state = join(work, 'net-fail-state');
      let attempts = 0;
      const indexer = new GdriveIndexer({
        stageRoot: stage,
        stateDir: state,
        nativeDriveRoot: driveRoot,
        broker,
        driveApiBase: 'https://drive.test.local',
        statfsImpl: HEALTHY_STATFS,
        maxElapsedMs: 60_000,
        requestTimeoutMs: 5_000,
        maxRetryAttempts: 2,
        retryBaseDelayMs: 0,
        fetchImpl: async () => {
          attempts += 1;
          throw Object.assign(new Error('connect ECONNREFUSED'), { code: 'ECONNREFUSED' });
        },
      });
      const res = await indexer.sync();
      assert.equal(res.state, 'offline');
      assert.equal(res.reason, 'drive_unreachable');
      assert.equal(attempts, 2);
    }

    // 1b. Genuine per-request timeout when plenty of job deadline remains -> offline / drive_unreachable (retried).
    {
      const stage = join(work, 'req-timeout-stage');
      const state = join(work, 'req-timeout-state');
      let attempts = 0;
      const indexer = new GdriveIndexer({
        stageRoot: stage,
        stateDir: state,
        nativeDriveRoot: driveRoot,
        broker,
        driveApiBase: 'https://drive.test.local',
        statfsImpl: HEALTHY_STATFS,
        maxElapsedMs: 60_000,
        requestTimeoutMs: 30,
        maxRetryAttempts: 2,
        retryBaseDelayMs: 0,
        fetchImpl: async (_url, init) => {
          attempts += 1;
          await hangUntilAbort(init?.signal);
          return Response.json({});
        },
      });
      const res = await indexer.sync();
      assert.equal(res.state, 'offline');
      assert.equal(res.reason, 'drive_unreachable');
      assert.equal(attempts, 2);
    }

    // 1c. Deadline abort mid-files.list (page 2 hangs until maxElapsedMs expires) -> partial / max_elapsed_ms + checkpoint!
    {
      const stage = join(work, 'list-deadline-stage');
      const state = join(work, 'list-deadline-state');
      let page2Attempts = 0;
      const indexer = new GdriveIndexer({
        stageRoot: stage,
        stateDir: state,
        nativeDriveRoot: driveRoot,
        broker,
        driveApiBase: 'https://drive.test.local',
        statfsImpl: HEALTHY_STATFS,
        maxElapsedMs: 60,
        requestTimeoutMs: 30_000,
        maxRetryAttempts: 3,
        fetchImpl: async (url, init) => {
          const u = new URL(String(url));
          if (u.pathname === '/changes/startPageToken') return Response.json({ startPageToken: 'tok-list-1' });
          if (u.pathname === '/files') {
            if (!u.searchParams.get('pageToken')) {
              return Response.json({
                nextPageToken: 'list-page-2',
                files: [
                  { id: 'f1', name: 'a.md', mimeType: 'text/markdown', size: '10', modifiedTime: '2026-12-20T00:00:00Z', parents: [] },
                ],
              });
            }
            page2Attempts += 1;
            await hangUntilAbort(init?.signal);
          }
          return new Response('unexpected', { status: 404 });
        },
      });
      const res = await indexer.sync();
      assert.equal(res.state, 'partial', `expected partial, got ${res.state} (${res.reason})`);
      assert.equal(res.truncatedReason, 'max_elapsed_ms');
      assert.equal(res.pageToken, null);
      assert.equal(res.counts.remaining, 1);
      assert.equal(page2Attempts, 1, 'deadline abort must not retry');
      const cp = await indexer.readCheckpoint();
      assert.equal(cp.state, 'partial');
      assert.equal(cp.truncatedReason, 'max_elapsed_ms');
      assert.equal(cp.pageToken, null);
      const st = JSON.parse(await readFile(join(state, 'gdrive-state.json'), 'utf8'));
      assert.deepEqual(st.initialScan, {
        pendingStartPageToken: 'tok-list-1',
        listCursor: 'list-page-2',
        enumerationComplete: false,
      });
    }

    // 1d. Deadline abort mid-downloadOrExportFile (both during fetch headers AND mid-body stream) -> partial / max_elapsed_ms!
    for (const hangMode of ['headers', 'body']) {
      const stage = join(work, `dl-deadline-${hangMode}-stage`);
      const state = join(work, `dl-deadline-${hangMode}-state`);
      const indexer = new GdriveIndexer({
        stageRoot: stage,
        stateDir: state,
        nativeDriveRoot: driveRoot,
        broker,
        driveApiBase: 'https://drive.test.local',
        statfsImpl: HEALTHY_STATFS,
        maxElapsedMs: 60,
        requestTimeoutMs: 30_000,
        maxRetryAttempts: 3,
        fetchImpl: async (url, init) => {
          const u = new URL(String(url));
          if (u.pathname === '/changes/startPageToken') return Response.json({ startPageToken: 'tok-dl-1' });
          if (u.pathname === '/files') {
            return Response.json({
              files: [
                { id: 'f1', name: 'a.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-20T00:00:00Z', parents: [] },
                { id: 'f2', name: 'b.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-20T00:00:00Z', parents: [] },
              ],
            });
          }
          if (u.pathname === '/files/f1') {
            return new Response('# File A\n', { status: 200 });
          }
          if (u.pathname === '/files/f2') {
            if (hangMode === 'headers') {
              await hangUntilAbort(init?.signal);
            }
            const stream = new ReadableStream({
              start(controller) {
                controller.enqueue(new TextEncoder().encode('# Partial '));
                init?.signal?.addEventListener('abort', () => {
                  controller.error(init.signal.reason ?? Object.assign(new Error('timeout'), { name: 'TimeoutError' }));
                }, { once: true });
              },
            });
            return new Response(stream, { status: 200 });
          }
          return new Response('unexpected', { status: 404 });
        },
      });
      const res = await indexer.sync();
      assert.equal(res.state, 'partial', `hangMode=${hangMode}: got ${res.state} (${res.reason})`);
      assert.equal(res.truncatedReason, 'max_elapsed_ms');
      assert.equal(res.pageToken, null);
      assert.equal(res.counts.hot, 1);
      assert.equal(res.counts.remaining, 1);
      assert.deepEqual(await listAllFiles(stage), ['GoogleDrive/a.md']);
      const cp = await indexer.readCheckpoint();
      assert.equal(cp.state, 'partial');
      assert.equal(cp.truncatedReason, 'max_elapsed_ms');
    }

    // 1e. Deadline abort mid-changes.list (canDelta = true) -> partial / max_elapsed_ms, preserves prevCheckpoint.pageToken & staged files!
    {
      const stage = join(work, 'changes-deadline-stage');
      const state = join(work, 'changes-deadline-state');
      let phase = 'init';
      let imports = 0;
      const indexer = new GdriveIndexer({
        gbrain: { importStagedGoogleSource: async () => { imports += 1; } },
        stageRoot: stage,
        stateDir: state,
        nativeDriveRoot: driveRoot,
        broker,
        driveApiBase: 'https://drive.test.local',
        statfsImpl: HEALTHY_STATFS,
        maxElapsedMs: 60,
        requestTimeoutMs: 30_000,
        maxRetryAttempts: 3,
        fetchImpl: async (url, init) => {
          const u = new URL(String(url));
          if (phase === 'init') {
            if (u.pathname === '/changes/startPageToken') return Response.json({ startPageToken: 'tok-chg-1' });
            if (u.pathname === '/files') {
              return Response.json({
                files: [
                  { id: 'f1', name: 'a.md', mimeType: 'text/markdown', size: '10', modifiedTime: '2026-12-20T00:00:00Z', parents: [] },
                ],
              });
            }
            if (u.pathname === '/files/f1') return new Response('# Initial A\n', { status: 200 });
          } else {
            if (u.pathname === '/changes') {
              if (u.searchParams.get('pageToken') === 'tok-chg-1') {
                return Response.json({
                  nextPageToken: 'tok-chg-page-2',
                  changes: [
                    { fileId: 'f1', removed: true },
                    {
                      fileId: 'f2',
                      removed: false,
                      file: { id: 'f2', name: 'b.md', mimeType: 'text/markdown', size: '10', modifiedTime: '2026-12-21T00:00:00Z', parents: [] },
                    },
                  ],
                });
              }
              await hangUntilAbort(init?.signal);
            }
          }
          return new Response('unexpected', { status: 404 });
        },
      });
      const initRes = await indexer.sync();
      assert.equal(initRes.state, 'ok');
      assert.equal(initRes.pageToken, 'tok-chg-1');
      const before = await readFile(indexer.statePath, 'utf8');

      phase = 'delta';
      const deltaRes = await indexer.sync();
      assert.equal(deltaRes.state, 'partial', `expected partial, got ${deltaRes.state} (${deltaRes.reason})`);
      assert.equal(deltaRes.mode, 'delta');
      assert.equal(deltaRes.truncatedReason, 'max_elapsed_ms');
      assert.equal(deltaRes.pageToken, 'tok-chg-1', 'must preserve prior pageToken on mid-changes deadline abort');
      assert.equal(deltaRes.preservedLastGood, true);
      assert.equal(imports, 1);
      assert.equal(await readFile(indexer.statePath, 'utf8'), before);
      assert.deepEqual(await listAllFiles(stage), ['GoogleDrive/a.md']);
      const cp = await indexer.readCheckpoint();
      assert.equal(cp.state, 'partial');
      assert.equal(cp.truncatedReason, 'max_elapsed_ms');
      assert.equal(cp.pageToken, 'tok-chg-1');
    }
  } finally {
    await rm(work, { recursive: true, force: true });
  }
});

test('REQ-S2-WORK-BRAIN-GOOGLE-UNRELIABLE-01: multi-run partial initial scan reuses unchanged staged files, advances monotonically, handles expired listCursor 400 + legacy state + missing disk files, and transitions to delta sync', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-resume-')));
  const driveRoot = join(work, 'native-drive');
  await mkdir(driveRoot, { recursive: true });

  const broker = {
    mintToken: async () => ({
      ok: true,
      accessToken: 'ya29.resume-test-token-123456',
      expiresAt: Date.now() + 1_800_000,
      connectionRevision: 5,
      scopes: ['https://www.googleapis.com/auth/drive.readonly'],
    }),
    checkRevision: async (rev) => ({ ok: true, connectionRevision: rev }),
  };

  try {
    // 2a. Multi-run partial initial scan (mid-enumeration + multi-slice downloads -> delta sync).
    {
      const stage = join(work, 'multi-stage');
      const state = join(work, 'multi-state');
      const page1 = [
        { id: 'dir-1', name: 'Work', mimeType: 'application/vnd.google-apps.folder', parents: [] },
        { id: 'f1', name: '01-a.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-20T00:00:00Z', md5Checksum: 'm1', parents: ['dir-1'] },
        { id: 'f2', name: '02-b.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-20T00:00:00Z', md5Checksum: 'm2', parents: ['dir-1'] },
        { id: 'f3', name: '03-c.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-20T00:00:00Z', md5Checksum: 'm3', parents: ['dir-1'] },
      ];
      const page2 = [
        { id: 'f4', name: '04-d.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-20T00:00:00Z', md5Checksum: 'm4', parents: ['dir-1'] },
        { id: 'f5', name: '05-e.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-20T00:00:00Z', md5Checksum: 'm5', parents: ['dir-1'] },
        { id: 'f6', name: '06-f.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-20T00:00:00Z', md5Checksum: 'm6', parents: ['dir-1'] },
        { id: 'pdf-1', name: '07-deck.pdf', mimeType: 'application/pdf', size: '5000', modifiedTime: '2026-12-20T00:00:00Z', parents: ['dir-1'] },
      ];

      const listCalls = [];
      const downloadCounts = { f1: 0, f2: 0, f3: 0, f4: 0, f5: 0, f6: 0 };
      const changesCalls = [];
      let clock = 1_000_000;
      let runLimitDownloads = Infinity;
      let runDownloadsSoFar = 0;
      let expireOnPage2 = false;

      const makeIndexer = () => new GdriveIndexer({
        stageRoot: stage,
        stateDir: state,
        nativeDriveRoot: driveRoot,
        broker,
        driveApiBase: 'https://drive.test.local',
        statfsImpl: HEALTHY_STATFS,
        now: () => clock,
        maxElapsedMs: 1_000,
        requestTimeoutMs: 30_000,
        maxRetryAttempts: 1,
        fetchImpl: async (url) => {
          const u = new URL(String(url));
          if (u.pathname === '/changes/startPageToken') return Response.json({ startPageToken: 'tok-multi-1' });
          if (u.pathname === '/files') {
            const cursor = u.searchParams.get('pageToken') ?? null;
            listCalls.push(cursor);
            if (!cursor) {
              if (expireOnPage2) clock += 1_500; // exceed budget right after page 1 returns!
              return Response.json({ nextPageToken: 'cursor-p2', files: page1 });
            }
            if (cursor === 'cursor-p2') {
              return Response.json({ files: page2 });
            }
          }
          if (u.pathname === '/changes') {
            changesCalls.push(u.searchParams.get('pageToken'));
            return Response.json({ newStartPageToken: 'tok-multi-2', changes: [] });
          }
          const m = /^\/files\/(f\d)$/.exec(u.pathname);
          if (m) {
            const id = m[1];
            downloadCounts[id] += 1;
            runDownloadsSoFar += 1;
            if (runDownloadsSoFar >= runLimitDownloads) {
              clock += 1_500;
            }
            return new Response(`# Body for ${id}\n`, { status: 200 });
          }
          return new Response('unexpected', { status: 404 });
        },
      });

      // Run 1: Enumerates page 1, hits max_elapsed_ms before page 2.
      expireOnPage2 = true;
      const r1 = await makeIndexer().sync();
      assert.equal(r1.state, 'partial');
      assert.equal(r1.truncatedReason, 'max_elapsed_ms');
      assert.equal(r1.pageToken, null);
      assert.deepEqual(listCalls, [null]);
      assert.deepEqual(downloadCounts, { f1: 0, f2: 0, f3: 0, f4: 0, f5: 0, f6: 0 });

      // Run 2: Resumes directly at cursor-p2 (does NOT re-fetch page 1!), downloads f1 & f2, then hits max_elapsed_ms.
      expireOnPage2 = false;
      clock = 2_000_000;
      runLimitDownloads = 2;
      runDownloadsSoFar = 0;
      const r2 = await makeIndexer().sync();
      assert.equal(r2.state, 'partial');
      assert.equal(r2.truncatedReason, 'max_elapsed_ms');
      assert.equal(r2.pageToken, null);
      assert.equal(r2.counts.hot, 2);
      assert.equal(r2.counts.remaining, 5); // f3, f4, f5, f6, pdf-1
      assert.deepEqual(listCalls, [null, 'cursor-p2']);
      assert.deepEqual(downloadCounts, { f1: 1, f2: 1, f3: 0, f4: 0, f5: 0, f6: 0 });

      // Run 3: Resumes with ZERO /files calls and ZERO re-downloads of f1/f2! Downloads f3 & f4!
      clock = 3_000_000;
      runLimitDownloads = 2;
      runDownloadsSoFar = 0;
      const r3 = await makeIndexer().sync();
      assert.equal(r3.state, 'partial');
      assert.equal(r3.truncatedReason, 'max_elapsed_ms');
      assert.equal(r3.pageToken, null);
      assert.equal(r3.counts.hot, 4);
      assert.equal(r3.counts.remaining, 3); // f5, f6, pdf-1
      assert.deepEqual(listCalls, [null, 'cursor-p2'], 'must not re-enumerate /files once initial enumeration completed');
      assert.deepEqual(downloadCounts, { f1: 1, f2: 1, f3: 1, f4: 1, f5: 0, f6: 0 });

      // Run 4: Resumes with ZERO /files calls and ZERO re-downloads of f1..f4! Downloads f5 & f6 + stages cold catalogue -> completes!
      clock = 4_000_000;
      runLimitDownloads = Infinity;
      runDownloadsSoFar = 0;
      const r4 = await makeIndexer().sync();
      assert.equal(r4.state, 'ok');
      assert.equal(r4.pageToken, 'tok-multi-1');
      assert.equal(r4.counts.hot, 6);
      assert.equal(r4.counts.cold, 1);
      assert.equal(r4.counts.cataloguePages, 1);
      assert.equal(r4.counts.remaining, 0);
      assert.deepEqual(listCalls, [null, 'cursor-p2']);
      assert.deepEqual(downloadCounts, { f1: 1, f2: 1, f3: 1, f4: 1, f5: 1, f6: 1 });
      const stateAfter4 = JSON.parse(await readFile(join(state, 'gdrive-state.json'), 'utf8'));
      assert.equal(stateAfter4.initialScan, undefined, 'initialScan must be cleared once initial scan completes');

      // Run 5: Seamlessly transitions to delta sync (canDelta = true)!
      clock = 5_000_000;
      const r5 = await makeIndexer().sync();
      assert.equal(r5.state, 'ok');
      assert.equal(r5.mode, 'delta');
      assert.equal(r5.pageToken, 'tok-multi-2');
      assert.deepEqual(changesCalls, ['tok-multi-1']);
      assert.deepEqual(downloadCounts, { f1: 1, f2: 1, f3: 1, f4: 1, f5: 1, f6: 1 });
    }

    // 2b. Legacy partial state WITHOUT initialScan (upgrade path): reuses unchanged a.md, re-downloads modified b.md,
    //     re-downloads disk-missing c.md, and downloads new d.md!
    {
      const stage = join(work, 'legacy-stage');
      const state = join(work, 'legacy-state');
      let driveFiles = [
        { id: 'a', name: 'a.md', mimeType: 'text/markdown', size: '10', modifiedTime: '2026-12-20T00:00:00Z', md5Checksum: 'ha', parents: [] },
        { id: 'b', name: 'b.md', mimeType: 'text/markdown', size: '10', modifiedTime: '2026-12-20T00:00:00Z', md5Checksum: 'hb1', parents: [] },
        { id: 'c', name: 'c.md', mimeType: 'text/markdown', size: '10', modifiedTime: '2026-12-20T00:00:00Z', md5Checksum: 'hc', parents: [] },
      ];
      const downloaded = [];
      const indexer = new GdriveIndexer({
        stageRoot: stage,
        stateDir: state,
        nativeDriveRoot: driveRoot,
        broker,
        driveApiBase: 'https://drive.test.local',
        statfsImpl: HEALTHY_STATFS,
        fetchImpl: async (url) => {
          const u = new URL(String(url));
          if (u.pathname === '/changes/startPageToken') return Response.json({ startPageToken: 'tok-leg-1' });
          if (u.pathname === '/files') return Response.json({ files: driveFiles });
          const m = /^\/files\/([^/]+)$/.exec(u.pathname);
          if (m) {
            downloaded.push(m[1]);
            return new Response(`# Content ${m[1]} v${downloaded.length}\n`, { status: 200 });
          }
          return new Response('unexpected', { status: 404 });
        },
      });
      assert.equal((await indexer.sync()).state, 'ok');
      assert.deepEqual(downloaded, ['a', 'b', 'c']);

      // Simulate legacy partial checkpoint (pageToken: null, no initialScan in state).
      const cpPath = join(state, 'gdrive-checkpoint.json');
      const cp = JSON.parse(await readFile(cpPath, 'utf8'));
      cp.state = 'partial';
      cp.pageToken = null;
      cp.truncatedReason = 'max_elapsed_ms';
      await writeFile(cpPath, JSON.stringify(cp, null, 2));

      // Edit b.md metadata on Drive, delete c.md from disk, add d.md, leave a.md untouched!
      await rm(join(stage, 'GoogleDrive/c.md'));
      driveFiles = [
        { id: 'a', name: 'a.md', mimeType: 'text/markdown', size: '10', modifiedTime: '2026-12-20T00:00:00Z', md5Checksum: 'ha', parents: [] },
        { id: 'b', name: 'b.md', mimeType: 'text/markdown', size: '14', modifiedTime: '2026-12-21T00:00:00Z', md5Checksum: 'hb2', parents: [] },
        { id: 'c', name: 'c.md', mimeType: 'text/markdown', size: '10', modifiedTime: '2026-12-20T00:00:00Z', md5Checksum: 'hc', parents: [] },
        { id: 'd', name: 'd.md', mimeType: 'text/markdown', size: '10', modifiedTime: '2026-12-21T00:00:00Z', md5Checksum: 'hd', parents: [] },
      ];
      downloaded.length = 0;
      const resumed = await indexer.sync();
      assert.equal(resumed.state, 'ok');
      assert.equal(resumed.mode, 'full');
      assert.equal(resumed.counts.hot, 4);
      assert.deepEqual(downloaded, ['b', 'c', 'd'], 'a.md MUST be reused without re-download while b/c/d are fetched');
    }

    // 2c. Expired saved listCursor (HTTP 400) resets cleanly to fresh enumeration while STILL reusing unchanged staged files!
    {
      const stage = join(work, 'expired-cursor-stage');
      const state = join(work, 'expired-cursor-state');
      const allFiles = [
        { id: 'a', name: 'a.md', mimeType: 'text/markdown', size: '10', modifiedTime: '2026-12-20T00:00:00Z', md5Checksum: 'ha', parents: [] },
        { id: 'b', name: 'b.md', mimeType: 'text/markdown', size: '10', modifiedTime: '2026-12-20T00:00:00Z', md5Checksum: 'hb', parents: [] },
        { id: 'c', name: 'c.md', mimeType: 'text/markdown', size: '10', modifiedTime: '2026-12-20T00:00:00Z', md5Checksum: 'hc', parents: [] },
      ];
      const downloaded = [];
      let startTokenSeq = 0;
      let listPhase = 'seed';
      const indexer = new GdriveIndexer({
        stageRoot: stage,
        stateDir: state,
        nativeDriveRoot: driveRoot,
        broker,
        driveApiBase: 'https://drive.test.local',
        statfsImpl: HEALTHY_STATFS,
        fetchImpl: async (url) => {
          const u = new URL(String(url));
          if (u.pathname === '/changes/startPageToken') {
            startTokenSeq += 1;
            return Response.json({ startPageToken: `tok-exp-${startTokenSeq}` });
          }
          if (u.pathname === '/files') {
            const cursor = u.searchParams.get('pageToken');
            if (listPhase === 'seed') {
              return Response.json({ files: allFiles.slice(0, 2) });
            }
            if (cursor === 'expired-cursor-400') {
              return new Response(JSON.stringify({ error: { code: 400, message: 'Invalid pageToken' } }), { status: 400 });
            }
            return Response.json({ files: allFiles });
          }
          const m = /^\/files\/([^/]+)$/.exec(u.pathname);
          if (m) {
            downloaded.push(m[1]);
            return new Response(`# Body ${m[1]}\n`, { status: 200 });
          }
          return new Response('unexpected', { status: 404 });
        },
      });
      assert.equal((await indexer.sync()).state, 'ok');
      assert.deepEqual(downloaded, ['a', 'b']);

      // Inject an expired saved initialScan cursor on top of the staged state for a & b.
      const cpPath = join(state, 'gdrive-checkpoint.json');
      const stPath = join(state, 'gdrive-state.json');
      const cp = JSON.parse(await readFile(cpPath, 'utf8'));
      cp.state = 'partial';
      cp.pageToken = null;
      cp.truncatedReason = 'max_elapsed_ms';
      await writeFile(cpPath, JSON.stringify(cp, null, 2));
      const st = JSON.parse(await readFile(stPath, 'utf8'));
      st.initialScan = {
        pendingStartPageToken: 'tok-exp-1',
        listCursor: 'expired-cursor-400',
        enumerationComplete: false,
      };
      await writeFile(stPath, JSON.stringify(st, null, 2));

      listPhase = 'recover';
      downloaded.length = 0;
      const recovered = await indexer.sync();
      assert.equal(recovered.state, 'ok', recovered.reason);
      assert.equal(recovered.pageToken, 'tok-exp-2', 'fresh enumeration after 400 cursor reset must commit the fresh startPageToken');
      assert.equal(recovered.counts.hot, 3);
      assert.deepEqual(downloaded, ['c'], 'expired cursor reset MUST still reuse unchanged a & b without re-downloading');
    }
  } finally {
    await rm(work, { recursive: true, force: true });
  }
});

test('REQ-S2-WORK-BRAIN-GOOGLE-UNRELIABLE-01: connectionRevision change purges partial initialScan and never reuses stale prior-revision state; rootFolderId change never reuses prior-scope state', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-rev-reset-')));
  const driveRoot = join(work, 'native-drive');
  await mkdir(driveRoot, { recursive: true });

  let currentRev = 1;
  const broker = {
    mintToken: async () => ({
      ok: true,
      accessToken: `ya29.rev-${currentRev}-token-123456`,
      expiresAt: Date.now() + 1_800_000,
      connectionRevision: currentRev,
      scopes: ['https://www.googleapis.com/auth/drive.readonly'],
    }),
    checkRevision: async (rev) => rev === currentRev
      ? { ok: true, connectionRevision: rev }
      : { ok: false, denied: true, status: 403, reason: 'revision_mismatch' },
  };

  try {
    const stage = join(work, 'rev-stage');
    const state = join(work, 'rev-state');
    const downloaded = [];
    let clock = 1_000_000;
    let cutoffAfterFirst = true;

    const files = [
      { id: 'root-a', name: 'RootA', mimeType: 'application/vnd.google-apps.folder', parents: [] },
      { id: 'root-b', name: 'RootB', mimeType: 'application/vnd.google-apps.folder', parents: [] },
      { id: 'doc-1', name: '01-shared-name.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-20T00:00:00Z', md5Checksum: 'same-md5', parents: ['root-a'] },
      { id: 'doc-2', name: '02-second.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-20T00:00:00Z', md5Checksum: 'same-md5-2', parents: ['root-a'] },
      { id: 'doc-b', name: 'other-root.md', mimeType: 'text/markdown', size: '12', modifiedTime: '2026-12-20T00:00:00Z', md5Checksum: 'md5-b', parents: ['root-b'] },
    ];

    const purges = [];
    const runSync = (rootFolderId = 'root-a', maxElapsedMs = 1_000) => new GdriveIndexer({
      gbrain: { purgeGoogleSources: async ids => { purges.push(ids); } },
      stageRoot: stage,
      stateDir: state,
      nativeDriveRoot: driveRoot,
      rootFolderId,
      broker,
      driveApiBase: 'https://drive.test.local',
      statfsImpl: HEALTHY_STATFS,
      now: () => clock,
      maxElapsedMs,
      fetchImpl: async (url) => {
        const u = new URL(String(url));
        if (u.pathname === '/changes/startPageToken') return Response.json({ startPageToken: `tok-rev-${currentRev}` });
        if (u.pathname === '/files') return Response.json({ files });
        const m = /^\/files\/([^/]+)$/.exec(u.pathname);
        if (m) {
          downloaded.push(`rev${currentRev}:${m[1]}`);
          if (cutoffAfterFirst) clock += 1_500;
          return new Response(`# Rev ${currentRev} ${m[1]}\n`, { status: 200 });
        }
        return new Response('unexpected', { status: 404 });
      },
    }).sync();

    // 1. Rev 1 partial initial scan stages doc-1 and saves initialScan.
    const r1 = await runSync('root-a');
    assert.equal(r1.state, 'partial');
    assert.equal(r1.truncatedReason, 'max_elapsed_ms');
    assert.equal(r1.counts.hot, 1);
    assert.deepEqual(downloaded, ['rev1:doc-1']);

    // 2. Rotate to Rev 2: MUST purge rev 1 and re-download doc-1 (NEVER reuse rev 1 file or initialScan!).
    currentRev = 2;
    clock = 2_000_000;
    cutoffAfterFirst = true;
    downloaded.length = 0;
    const r2 = await runSync('root-a');
    assert.equal(r2.state, 'partial');
    assert.equal(r2.connectionRevision, 2);
    assert.deepEqual(downloaded, ['rev2:doc-1'], 'rev 2 MUST NOT reuse rev 1 staged file even with identical id/md5/modifiedTime');
    const stagedDoc1 = await readFile(join(stage, 'GoogleDrive/01-shared-name.md'), 'utf8');
    assert.match(stagedDoc1, /# Rev 2 doc-1/);

    // 3. Same Rev 2, switch rootFolderId from root-a -> root-b: MUST NOT reuse root-a initialScan or files!
    clock = 3_000_000;
    cutoffAfterFirst = false;
    downloaded.length = 0;
    const interrupted = await runSync('root-b', 0);
    assert.equal(interrupted.state, 'partial');
    assert.equal(interrupted.preservedLastGood, false);
    assert.deepEqual(purges, [['gdrive', 'notes-g'], ['gdrive']]);
    assert.deepEqual(await listAllFiles(stage), []);
    assert.equal(existsSync(join(state, 'gdrive-state.json')), false);
    const r3 = await runSync('root-b');
    assert.equal(r3.state, 'ok');
    assert.equal(r3.counts.hot, 1);
    assert.deepEqual(downloaded, ['rev2:doc-b']);
    assert.deepEqual(await listAllFiles(stage), ['GoogleDrive/other-root.md']);
  } finally {
    await rm(work, { recursive: true, force: true });
  }
});

// Lightweight, disk-backed resume fixture. Each invocation recreates the
// indexer so only durable state can influence the next run.
async function resumeFixture(t, files) {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-slices-')));
  t.after(() => rm(work, { recursive: true, force: true }));
  const stageRoot = join(work, 'stage');
  const stateDir = join(work, 'state');
  const calls = [];
  const broker = {
    mintToken: async () => ({ ok: true, accessToken: 'test', connectionRevision: 11 }),
    checkRevision: async () => ({ ok: true, connectionRevision: 11 }),
  };
  let clock = 100_000;
  const expire = () => { clock += 10_000; };
  const sync = (fetchPage, options) => new GdriveIndexer({
    stageRoot, stateDir, broker, statfsImpl: HEALTHY_STATFS, driveApiBase: 'https://drive.test',
    now: () => clock, maxElapsedMs: 10_000, maxRetryAttempts: 1,
    fetchImpl: async (url, init) => {
      const { pathname, searchParams } = new URL(url);
      calls.push(pathname);
      const override = await fetchPage?.(pathname, searchParams, init.signal);
      if (override) return override;
      if (pathname === '/changes/startPageToken') return Response.json({ startPageToken: 'before-list' });
      if (pathname === '/files') return Response.json({ files });
      if (pathname === '/changes') return Response.json({ changes: [], newStartPageToken: 'next' });
      return new Response('content');
    },
    ...options,
  }).sync();
  const statePath = join(stateDir, 'gdrive-state.json');
  return {
    sync, calls, expire, stageRoot, statePath, checkpointPath: join(stateDir, 'gdrive-checkpoint.json'),
    state: async () => JSON.parse(await readFile(statePath)),
  };
}

const resumeFile = id => ({
  id, name: id + '.md', mimeType: 'text/markdown', modifiedTime: '2026-12-20T00:00:00Z',
});

test('Drive transport errors racing a deadline stay offline for headers, JSON and media', async t => {
  const fx = await resumeFixture(t, [resumeFile('a')]);
  for (const [path, code] of [
    ['/changes/startPageToken', 'ECONNREFUSED'], ['/files', 'ENOTFOUND'], ['/files/a', 'ERR_TLS_CERT_ALTNAME_INVALID'],
  ]) {
    const result = await fx.sync((pathname, params, signal) => {
      if (pathname !== path) return;
      const error = new TypeError('fetch failed', { cause: Object.assign(new Error('network'), { code }) });
      if (path === '/changes/startPageToken') {
        return new Promise((_, reject) => signal.addEventListener('abort', () => reject(error), { once: true }));
      }
      return new Response(new ReadableStream({
        start(controller) {
          signal.addEventListener('abort', () => controller.error(error), { once: true });
        },
      }));
    }, { maxElapsedMs: 25 });
    assert.equal(result.state, 'offline', code);
    assert.equal(result.reason, 'drive_unreachable');
  }
  // The request-local timer fires first. Even a delayed rejection after the
  // global cutoff must retain its original classification.
  const stalled = await fx.sync((path, params, signal) => {
    if (path !== '/files/a') return;
    return new Response(new ReadableStream({
      start(controller) {
        signal.addEventListener('abort', () => {
          fx.expire();
          controller.error(signal.reason);
        }, { once: true });
      },
    }));
  }, { requestTimeoutMs: 25 });
  assert.equal(stalled.state, 'offline');
  assert.equal(stalled.reason, 'drive_unreachable');
});

test('Drive legacy scan preserves state on start-token timeout, bounds carry-forward and resets a cursor only once', async t => {
  const files = ['a', 'b', 'c'].map(resumeFile);
  const fx = await resumeFixture(t, files);
  const seeded = await fx.sync();
  await writeFile(fx.checkpointPath, JSON.stringify({ ...seeded.checkpoint, state: 'partial', pageToken: null }));
  const before = await readFile(fx.statePath, 'utf8');
  const timed = await fx.sync((path, params, signal) => new Response(new ReadableStream({
    start(controller) {
      signal.addEventListener('abort', () => controller.error(signal.reason), { once: true });
    },
  })), { maxElapsedMs: 25 });
  assert.equal(timed.state, 'partial');
  assert.equal(timed.truncatedReason, 'max_elapsed_ms');
  assert.equal(timed.preservedLastGood, true);
  assert.equal(await readFile(fx.statePath, 'utf8'), before);
  fx.calls.length = 0;
  const partial = await fx.sync(path => {
    if (path !== '/files') return;
    fx.expire();
    return Response.json({ files: files.slice(0, 1), nextPageToken: 'old' });
  });
  assert.equal(partial.pageToken, null);
  assert.deepEqual(fx.calls, ['/changes/startPageToken', '/files']);
  const state = await fx.state();
  assert.deepEqual(Object.keys(state.files), ['a']);
  assert.deepEqual(Object.keys(state.initialScan.priorStagedFiles), ['b', 'c']);
  fx.calls.length = 0;
  const rejected = await fx.sync(path => path === '/files' ? new Response('', { status: 400 }) : null);
  assert.equal(rejected.reason, 'drive_http_400');
  assert.deepEqual(fx.calls, ['/files', '/changes/startPageToken', '/files']);
  fx.calls.length = 0;
  const complete = await fx.sync((path, params) => {
    if (path === '/files' && params.get('pageToken') === 'old') return Response.json({ files: files.slice(1) });
  });
  assert.equal(complete.counts.hot, 3);
  assert.deepEqual(fx.calls, ['/files']);
  assert.equal((await fx.state()).initialScan, undefined);
});

test('Drive rejects in-stage parent symlinks and repairs changed staged bytes on resume', async t => {
  const fx = await resumeFixture(t, ['a', 'b'].map(resumeFile));
  const partial = await fx.sync(path => { if (path === '/files/a') fx.expire(); });
  assert.equal(partial.counts.hot, 1);
  const root = join(fx.stageRoot, 'GoogleDrive');
  const other = join(fx.stageRoot, 'other');
  await mkdir(other);
  await writeFile(join(other, 'a.md'), 'wrong document');
  await rm(root, { recursive: true });
  await symlink(other, root);
  await assert.rejects(fx.sync(), /stage_path_escape_rejected/);
  await rm(root);
  await mkdir(root);
  await writeFile(join(root, 'a.md'), 'wrong document');
  fx.calls.length = 0;
  assert.equal((await fx.sync()).state, 'ok');
  assert.deepEqual(fx.calls, ['/files/a', '/files/b']);
  assert.match(await readFile(join(root, 'a.md'), 'utf8'), /content/);
});

test('Drive file cap commits a completed listing and opt-out clears even an unfinished replacement', async t => {
  const files = ['a', 'b'].map(resumeFile);
  const fx = await resumeFixture(t, files);
  const partial = await fx.sync(path => { if (path === '/files/a') fx.expire(); });
  assert.equal(partial.pageToken, null);
  fx.calls.length = 0;
  const capped = await fx.sync(null, { maxFiles: 1 });
  assert.equal(capped.truncatedReason, 'max_files');
  assert.equal(capped.pageToken, 'before-list');
  assert.equal((await fx.state()).initialScan, undefined);
  assert.deepEqual(fx.calls, []);
  const delta = await fx.sync(null, { maxFiles: 1 });
  assert.equal(delta.mode, 'delta');
  assert.deepEqual(fx.calls, ['/changes']);

  await writeFile(fx.checkpointPath, JSON.stringify({ ...delta.checkpoint, pageToken: null }));
  await fx.sync(path => {
    if (path !== '/files') return;
    fx.expire();
    return Response.json({ files: files.slice(1), nextPageToken: 'page-2' });
  });
  assert.deepEqual(Object.keys((await fx.state()).initialScan.priorStagedFiles), ['a']);
  const denied = await fx.sync(null, {
    broker: {
      mintToken: async () => ({ ok: false, denied: true, reason: 'opted_out' }),
      checkRevision: async () => assert.fail('must not check a denied token'),
    },
  });
  assert.equal(denied.purged, true);
  assert.equal(denied.checkpoint.pageToken, null);
  assert.equal(existsSync(fx.statePath), false);
  assert.deepEqual(await listAllFiles(fx.stageRoot), []);
});

test('Drive advances past cold exports and unknown-size cap hits, then uses delta for edits during the scan', async t => {
  const files = ['a', 'b', 'c', 'd'].map(id => ({ ...resumeFile(id), mimeType: 'application/vnd.google-apps.document' }));
  const fx = await resumeFixture(t, files);
  const options = { maxTotalBytes: 7 };
  const first = await fx.sync(path => {
    if (path === '/files/a/export') return new Response('binary\0');
    if (path === '/files/c/export') fx.expire();
  }, options);
  assert.equal(first.truncatedReason, 'max_elapsed_ms');
  assert.equal(first.pageToken, null);
  assert.equal(first.counts.hot, 1);
  assert.deepEqual(fx.calls.slice(0, 2), ['/changes/startPageToken', '/files']);
  fx.calls.length = 0;
  const capped = await fx.sync(null, options);
  assert.equal(capped.truncatedReason, 'max_total_bytes');
  assert.equal(capped.pageToken, 'before-list');
  assert.equal((await fx.state()).initialScan, undefined);
  assert.deepEqual(fx.calls, ['/files/d/export']);
  fx.calls.length = 0;
  const delta = await fx.sync((path, params) => {
    if (path === '/changes') return Response.json({
      newStartPageToken: 'after-' + params.get('pageToken'),
      changes: [{ fileId: 'b', file: { ...files[1], modifiedTime: '2026-12-21T00:00:00Z' } }],
    });
    if (path === '/files/a/export') return new Response('binary\0');
    if (path === '/files/b/export') return new Response('updated');
  }, options);
  assert.equal(delta.mode, 'delta');
  assert.equal(delta.pageToken, 'after-before-list');
  assert.deepEqual(fx.calls, ['/changes', '/files/a/export', '/files/b/export']);
  assert.match(await readFile(join(fx.stageRoot, 'GoogleDrive/b.md'), 'utf8'), /updated/);
});

test('REQ-S2-WORK-BRAIN-GOOGLE-UNRELIABLE-01 Track 1B: already-staged broken YAML frontmatter in gdrive-stage auto-heals on delta and partial runs so gbrain import succeeds with 0 errors', async t => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-yaml-heal-')));
  t.after(() => rm(work, { recursive: true, force: true }));
  const stageRoot = join(work, 'stage');
  const stateDir = join(work, 'state');

  const wishlistRaw = [
    '---',
    'type: idea',
    "    created: '2024-05-22'",
    "    updated: '2024-05-22'",
    '    tags: []',
    '---',
    '# Wishlist',
    '',
    'Ergonomic desk lamp and travel backpack.',
    '',
  ].join('\n');

  const goodNoteRaw = [
    '---',
    'title: Clean Note',
    'tags:',
    '  - work',
    '---',
    '# Clean Note',
    '',
    'Valid YAML stays intact.',
    '',
  ].join('\n');

  // Simulate exact live atum-executor state: Wishlist.md ALREADY sits on disk in gdrive-stage
  // with legacy broken leading `---` frontmatter (above `Source: Google Drive`), AND its old
  // contentHash is recorded in gdrive-state.json + gdrive-checkpoint.json with unchanged metadata.
  const relWishlist = 'GoogleDrive/4. Ideas & Insights/Others/Lifestyle/Wishlist.md';
  const relGood = 'GoogleDrive/0. Clean.md';
  const legacyBrokenStagedWishlist = [
    '---',
    'type: idea',
    "    created: '2024-05-22'",
    "    updated: '2024-05-22'",
    '    tags: []',
    '---',
    '',
    'Source: Google Drive',
    `Path: ${relWishlist}`,
    'Link: [Open in Google Drive](https://drive.google.com/file/d/wishlist-1/view)',
    'Modified: 2024-05-22T00:00:00Z',
    `Provenance: ${GOOGLE_PROVENANCE_TAG}`,
    '',
    '# Wishlist',
    '',
    'Ergonomic desk lamp and travel backpack.',
    '',
  ].join('\n');
  const validStagedGood = [
    '---',
    'title: Clean Note',
    'tags:',
    '  - work',
    '---',
    '',
    'Source: Google Drive',
    `Path: ${relGood}`,
    'Link: [Open in Google Drive](https://drive.google.com/file/d/good-1/view)',
    'Modified: 2026-12-20T00:00:00Z',
    `Provenance: ${GOOGLE_PROVENANCE_TAG}`,
    '',
    '# Clean Note',
    '',
    'Valid YAML stays intact.',
    '',
  ].join('\n');

  await mkdir(join(stageRoot, 'GoogleDrive/4. Ideas & Insights/Others/Lifestyle'), { recursive: true });
  await mkdir(stateDir, { recursive: true });
  await writeFile(join(stageRoot, relWishlist), legacyBrokenStagedWishlist, 'utf8');
  await writeFile(join(stageRoot, relGood), validStagedGood, 'utf8');

  const sha256 = text => createHash('sha256').update(text).digest('hex');
  const folders = {
    'f-ideas': { id: 'f-ideas', name: '4. Ideas & Insights', parents: [] },
    'f-others': { id: 'f-others', name: 'Others', parents: ['f-ideas'] },
    'f-life': { id: 'f-life', name: 'Lifestyle', parents: ['f-others'] },
  };
  const files = {
    'good-1': {
      id: 'good-1',
      name: '0. Clean.md',
      mimeType: 'text/markdown',
      size: Buffer.byteLength(goodNoteRaw),
      modifiedTime: '2026-12-20T00:00:00Z',
      parents: [],
      md5Checksum: 'md5-good',
      stagedPath: relGood,
      contentHash: sha256(validStagedGood),
      stagedBytes: Buffer.byteLength(goodNoteRaw),
      coldReason: null,
    },
    'wishlist-1': {
      id: 'wishlist-1',
      name: 'Wishlist.md',
      mimeType: 'text/markdown',
      size: Buffer.byteLength(wishlistRaw),
      modifiedTime: '2024-05-22T00:00:00Z',
      parents: ['f-life'],
      md5Checksum: 'md5-wishlist',
      stagedPath: relWishlist,
      contentHash: sha256(legacyBrokenStagedWishlist),
      stagedBytes: Buffer.byteLength(wishlistRaw),
      coldReason: null,
    },
  };
  await writeFile(join(stateDir, 'gdrive-state.json'), JSON.stringify({
    schema: GDRIVE_STATE_SCHEMA,
    connectionRevision: 7,
    stagedRevision: 7,
    rootFolderId: null,
    updatedAt: '2026-12-21T00:00:00Z',
    stageReconciled: true,
    folders,
    files,
    stagedByPath: {
      [relGood]: { fileId: 'good-1', originalPath: relGood, slug: deriveSlug(relGood), isCatalogue: false },
      [relWishlist]: { fileId: 'wishlist-1', originalPath: relWishlist, slug: deriveSlug(relWishlist), isCatalogue: false },
    },
  }));
  await writeFile(join(stateDir, 'gdrive-checkpoint.json'), JSON.stringify({
    schema: GDRIVE_CHECKPOINT_SCHEMA,
    state: 'ok',
    connectionRevision: 7,
    rootFolderId: null,
    pageToken: 'tok-2026-12-21',
    counts: { hot: 2, cold: 0, cataloguePages: 0, skippedOversize: 0, skippedType: 0, remaining: 0, deleted: 0, totalHotBytes: 100 },
    updatedAt: '2026-12-21T00:00:00Z',
  }));

  // Strict fake GBrain importer: scans EVERY file in stageDir and fails with `native_import_incomplete`
  // if ANY file has invalid leading YAML frontmatter (matching live js-yaml RC=1 behavior).
  const importReports = [];
  const strictGbrain = {
    async importStagedGoogleSource({ stageDir }) {
      const stagedFiles = await listAllFiles(stageDir);
      let errors = 0;
      for (const rel of stagedFiles) {
        const text = await readFile(join(stageDir, rel), 'utf8');
        if (!hasValidStagedLeadingFrontmatter(text)) {
          errors += 1;
        }
      }
      importReports.push({ files: stagedFiles.length, errors });
      if (errors > 0) throw Error('native_import_incomplete');
      return { status: 'success', imported: stagedFiles.length, errors: 0 };
    },
  };

  const calls = [];
  const broker = {
    mintToken: async () => ({ ok: true, accessToken: 'tok', connectionRevision: 7 }),
    checkRevision: async () => ({ ok: true, connectionRevision: 7 }),
  };

  // Part 1: Delta sync with ZERO upstream Drive changes!
  // Good file MUST be reused without re-download; broken Wishlist.md MUST be refused reuse,
  // re-downloaded from Drive, re-projected with `Source: Google Drive` on line 1, and imported cleanly.
  const deltaRes = await new GdriveIndexer({
    stageRoot,
    stateDir,
    broker,
    gbrain: strictGbrain,
    statfsImpl: HEALTHY_STATFS,
    driveApiBase: 'https://drive.test',
    maxRetryAttempts: 1,
    fetchImpl: async url => {
      const { pathname } = new URL(url);
      calls.push(pathname);
      if (pathname === '/changes') {
        return Response.json({ changes: [], newStartPageToken: 'tok-2026-12-27' });
      }
      if (pathname === '/files/wishlist-1') return new Response(wishlistRaw);
      if (pathname === '/files/good-1') return new Response(goodNoteRaw);
      throw Error(`unexpected_url:${pathname}`);
    },
  }).sync();

  assert.equal(deltaRes.state, 'ok');
  assert.equal(deltaRes.mode, 'delta');
  assert.equal(deltaRes.pageToken, 'tok-2026-12-27');
  assert.equal(deltaRes.counts.hot, 2);
  assert.deepEqual(calls, ['/changes', '/files/wishlist-1'], 'only broken Wishlist.md is re-fetched; clean file is reused');
  assert.deepEqual(importReports, [{ files: 2, errors: 0 }]);

  const healedWishlist = await readFile(join(stageRoot, relWishlist), 'utf8');
  assert.ok(healedWishlist.startsWith(`Source: Google Drive\nPath: ${relWishlist}\n`), 'repaired file must start with Source header, not broken ---');
  assert.ok(healedWishlist.includes(wishlistRaw), 'repaired file must preserve 100% of raw user frontmatter and body');
  assert.equal(hasValidStagedLeadingFrontmatter(healedWishlist), true);

  // Part 2: Partial time-budgeted run (`max_elapsed_ms`) where a broken pre-existing staged file
  // sits later in sort order and is NOT reached before the deadline expires.
  // Step 6 MUST evict the poison file from stageRoot so the partial slice imports cleanly (0 errors)
  // instead of deadlocking, and the next slice re-downloads and heals it cleanly!
  await writeFile(join(stageRoot, relWishlist), legacyBrokenStagedWishlist, 'utf8');
  const stateBeforePartial = JSON.parse(await readFile(join(stateDir, 'gdrive-state.json'), 'utf8'));
  stateBeforePartial.files['wishlist-1'].contentHash = sha256(legacyBrokenStagedWishlist);
  await writeFile(join(stateDir, 'gdrive-state.json'), JSON.stringify(stateBeforePartial));

  let clock = 500_000;
  calls.length = 0;
  importReports.length = 0;
  const partialRes = await new GdriveIndexer({
    stageRoot,
    stateDir,
    broker,
    gbrain: strictGbrain,
    statfsImpl: HEALTHY_STATFS,
    driveApiBase: 'https://drive.test',
    now: () => clock,
    maxElapsedMs: 10_000,
    maxRetryAttempts: 1,
    fetchImpl: async url => {
      const { pathname } = new URL(url);
      calls.push(pathname);
      if (pathname === '/changes') {
        return Response.json({
          changes: [{ fileId: 'good-1', file: { ...files['good-1'], modifiedTime: '2026-12-27T01:00:00Z' } }],
          newStartPageToken: 'tok-partial-next',
        });
      }
      if (pathname === '/files/good-1') {
        // Expire deadline immediately after downloading good-1 so wishlist-1 is NOT reached in Step 4!
        clock += 10_000;
        return new Response(goodNoteRaw);
      }
      throw Error(`unexpected_url:${pathname}`);
    },
  }).sync();

  assert.equal(partialRes.state, 'partial');
  assert.equal(partialRes.truncatedReason, 'max_elapsed_ms');
  assert.deepEqual(importReports, [{ files: 1, errors: 0 }], 'broken unreached staged file must be evicted before gbrain import');
  assert.equal(existsSync(join(stageRoot, relWishlist)), false, 'broken staged file must not remain poisoning stageRoot');

  // Next run completes cleanly and restores Wishlist.md in healed format.
  calls.length = 0;
  importReports.length = 0;
  const followUpRes = await new GdriveIndexer({
    stageRoot,
    stateDir,
    broker,
    gbrain: strictGbrain,
    statfsImpl: HEALTHY_STATFS,
    driveApiBase: 'https://drive.test',
    maxRetryAttempts: 1,
    fetchImpl: async url => {
      const { pathname } = new URL(url);
      calls.push(pathname);
      if (pathname === '/changes') {
        return Response.json({ changes: [], newStartPageToken: 'tok-healed-final' });
      }
      if (pathname === '/files/wishlist-1') return new Response(wishlistRaw);
      if (pathname === '/files/good-1') return new Response(goodNoteRaw);
      throw Error(`unexpected_url:${pathname}`);
    },
  }).sync();

  assert.equal(followUpRes.state, 'ok');
  assert.equal(followUpRes.pageToken, 'tok-healed-final');
  assert.deepEqual(importReports, [{ files: 2, errors: 0 }]);
  const finalWishlist = await readFile(join(stageRoot, relWishlist), 'utf8');
  assert.ok(finalWishlist.startsWith(`Source: Google Drive\nPath: ${relWishlist}\n`));
  assert.ok(finalWishlist.includes(wishlistRaw));
});

test('Initial scan evicts broken staged and orphan pages, then restores the deferred file without a Drive edit', async t => {
  const fx = await resumeFixture(t, ['a', 'b'].map(resumeFile));
  assert.equal((await fx.sync()).state, 'ok');
  const state = await fx.state();
  const path = join(fx.stageRoot, state.files.b.stagedPath);
  const orphan = join(fx.stageRoot, 'orphan.md');
  const bad = '---\nitems: {<<: x}\n---\nBody';
  await writeFile(path, bad);
  await writeFile(orphan, '\n---yaml\nbad: [\n---\n');
  state.files.b.contentHash = createHash('sha256').update(bad).digest('hex');
  state.initialScan = { enumerationComplete: true, pendingStartPageToken: 'before-list', listCursor: null };
  await writeFile(fx.statePath, JSON.stringify(state));
  const checkpoint = JSON.parse(await readFile(fx.checkpointPath));
  await writeFile(fx.checkpointPath, JSON.stringify({ ...checkpoint, state: 'partial', pageToken: null }));
  const imports = [];
  const gbrain = {
    async importStagedGoogleSource({ stageDir, removedEntries }) {
      imports.push(await listAllFiles(stageDir));
      assert.deepEqual(removedEntries, []);
      return { errors: 0 };
    },
  };
  fx.calls.length = 0;
  const partial = await fx.sync(undefined, { maxFiles: 1, gbrain });
  assert.equal(partial.state, 'partial');
  assert.equal(partial.mode, 'full');
  assert.equal(partial.pageToken, 'before-list');
  assert.equal(existsSync(path), false);
  assert.equal(existsSync(orphan), false);
  const evicted = (await fx.state()).files.b;
  assert.equal(evicted.stagedPath, null);
  assert.equal(evicted.contentHash, null);
  assert.equal(evicted.stagedBytes, 0);
  assert.deepEqual(fx.calls, []);
  assert.ok(imports[0].every(name => !name.endsWith('b.md') && !name.endsWith('orphan.md')));
  const next = await fx.sync(p => p === '/files/b' ? new Response(bad) : undefined);
  assert.equal(next.mode, 'delta');
  assert.equal(next.state, 'ok');
  assert.deepEqual(fx.calls, ['/changes', '/files/b']);
  const document = await readFile(path, 'utf8');
  assert.ok(document.startsWith('Source: Google Drive\n') && document.endsWith(bad));
});

test('Drive deletion after a partial eviction still removes the previously indexed slug', async t => {
  const fx = await resumeFixture(t, ['a', 'b'].map(resumeFile));
  await fx.sync();
  const before = await fx.state();
  const path = before.files.b.stagedPath;
  await writeFile(join(fx.stageRoot, path), '---\na: 1\n<<: bad\n---\n');
  const removed = [];
  const gbrain = {
    async importStagedGoogleSource({ removedEntries }) {
      removed.push(...removedEntries.map(entry => entry.slug));
      return { errors: 0 };
    },
  };
  const partial = await fx.sync(undefined, { maxFiles: 1, gbrain });
  assert.equal(partial.state, 'partial');
  assert.equal(existsSync(join(fx.stageRoot, path)), false);
  assert.deepEqual(removed, []);
  const next = await fx.sync(p => p === '/changes' ? Response.json({
    changes: [{ fileId: 'b', removed: true }], newStartPageToken: 'deleted',
  }) : undefined, { gbrain });
  assert.equal(next.state, 'ok');
  assert.deepEqual(removed.sort(), [deriveSlug('GoogleDrive/_google-catalogue.md'), before.stagedByPath[path].slug].sort());
});
