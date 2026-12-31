import assert from 'node:assert/strict';
import test from 'node:test';
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { chmod, mkdtemp, mkdir, writeFile, readFile, rm, stat, symlink, realpath } from 'node:fs/promises';
import { createServer } from 'node:net';
import { dirname, join } from 'node:path';
import { tmpdir } from 'node:os';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import {
  DEFAULT_POSTGRES_SOURCE,
  DEFAULT_SOURCE,
  DriveBrain,
  PIN_PATH,
  RECONCILIATION_MANIFEST_SCHEMA,
  assertContainedPath,
  computeDatastoreId,
  deriveSlug,
  documents,
  driveLink,
  formatGoogleStagedDocument,
  formatProjectedDocument,
  hasValidStagedLeadingFrontmatter,
  legacyHashSlug,
  loadServiceConfig,
  parseYamlFrontmatter,
  postgresTlsEnvForDatabaseUrl,
  readDriveBrainPin,
  readReconciliationManifest,
  toStagedPath,
  validateRelativePath,
  writeStagedFileContained,
} from '../src/index.mjs';
import { runDriveBrainService, safeErrorCode } from '../src/cli.mjs';
import { runPurgeCli } from '../src/purge.mjs';
import { BrainAccounts } from '../src/accounts.mjs';
import { hasValidStagedFileFrontmatter, inspectStagedFileContained, linkStagedFileContained } from '../src/projection.mjs';
import { GbrainServer } from '../../local-brain/src/gbrain.mjs';
import { PIN_PATH as LOCAL_PIN_PATH, platformKey, readPin } from '../../local-brain/src/pin.mjs';
import { binary as localBinary, needBinary as needLocalBinary } from '../../local-brain/test/helpers.mjs';

const repoRoot = join(dirname(fileURLToPath(import.meta.url)), '../../..');

async function freePort() {
  const socket = createServer();
  await new Promise(resolve => socket.listen(0, '127.0.0.1', resolve));
  const { port } = socket.address();
  await new Promise(resolve => socket.close(resolve));
  return port;
}

async function startServiceWithHealth(config, options) {
  // Reserve the fake child's port until the kernel has bound a distinct health listener.
  const child = createServer();
  await new Promise((resolve, reject) => child.once('error', reject).listen(0, '127.0.0.1', resolve));
  const { port } = child.address();
  const { promise, resolve, reject } = Promise.withResolvers();
  let failure;
  const stopped = error => {
    failure = error;
    reject(error);
  };
  try {
    const servicePromise = runDriveBrainService(
      { healthPort: 0, ...config, port },
      { ...options, onHealthListening: resolve },
    );
    servicePromise.then(() => stopped(Error('service_exited_unexpectedly')), stopped);
    const { address, port: healthPort } = await promise;
    return {
      port, servicePromise,
      healthUrl: path => `http://${address}:${healthPort}${path}`,
      assertRunning() { if (failure) throw failure; },
    };
  } finally {
    child.close();
  }
}

async function createFakeGbrain(dir, stateFile, {
  healthStatusFile = null,
  importDelayFile = null,
  failGetPageFile = null,
} = {}) {
  const binaryPath = join(dir, 'gbrain-fake.mjs');
  const script = `#!${process.execPath}
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import { appendFileSync, existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';

const statePath = ${JSON.stringify(stateFile)};
const healthStatusFile = ${JSON.stringify(healthStatusFile)};
const importDelayFile = ${JSON.stringify(importDelayFile)};
const failGetPageFile = ${JSON.stringify(failGetPageFile)};
const args = process.argv.slice(2);
const cmd = args[0];

function record(entry) {
  appendFileSync(statePath, JSON.stringify({
    cmd,
    args,
    pid: process.pid,
    hasDbUrl: Boolean(process.env.GBRAIN_DATABASE_URL),
    hasOpenRouter: Boolean(process.env.OPENROUTER_API_KEY),
    hasOpenAi: Boolean(process.env.OPENAI_API_KEY),
    pgSslMode: process.env.PGSSLMODE || null,
    pgHost: process.env.PGHOST || null,
    dbUrlDigest: process.env.GBRAIN_DATABASE_URL
      ? createHash('sha256').update(process.env.GBRAIN_DATABASE_URL).digest('hex') : null,
    ...entry,
  }) + '\\n');
}

const home = process.env.GBRAIN_HOME || process.cwd();
const cfgDir = join(home, '.gbrain');
const cfgPath = join(cfgDir, 'config.json');
const storeKey = createHash('sha256').update(process.env.GBRAIN_DATABASE_URL || 'pglite').digest('hex').slice(0, 12);
const sourcesPath = join(cfgDir, 'sources-' + storeKey + '.json');

if (cmd === 'init') {
  mkdirSync(cfgDir, { recursive: true });
  if (args.includes('--pglite')) {
    const pathIdx = args.indexOf('--path');
    const dsPath = pathIdx >= 0 ? args[pathIdx + 1] : join(home, 'brain.pglite');
    mkdirSync(dsPath, { recursive: true });
    writeFileSync(cfgPath, JSON.stringify({
      database_path: dsPath,
      engine: 'pglite',
    }));
    record({ action: 'init', engine: 'pglite' });
  } else {
    writeFileSync(cfgPath, JSON.stringify({
      database_url: process.env.GBRAIN_DATABASE_URL || null,
      openrouter_api_key: 'should-be-stripped',
      engine: 'postgres',
    }));
    record({ action: 'init', engine: 'postgres' });
  }
  process.stdout.write(JSON.stringify({ status: 'ok' }) + '\\n');
} else if (cmd === 'config' && args[1] === 'set') {
  record({ action: 'config_set', key: args[2], value: args[3] });
  process.stdout.write('ok\\n');
} else if (cmd === 'sources' && args[1] === 'list') {
  const sources = existsSync(sourcesPath)
    ? JSON.parse(readFileSync(sourcesPath, 'utf8'))
    : [{ id: 'default', name: 'default', page_count: 0 }];
  record({ action: 'sources_list', count: sources.length, storeKey });
  process.stdout.write(JSON.stringify({ sources }) + '\\n');
} else if (cmd === 'sources' && args[1] === 'add') {
  const sources = existsSync(sourcesPath)
    ? JSON.parse(readFileSync(sourcesPath, 'utf8'))
    : [{ id: 'default', name: 'default', page_count: 0 }];
  sources.push({
    id: args[2],
    name: args[2],
    path: args[4] || null,
    federated: !args.includes('--no-federated'),
    force: args.includes('--force'),
    page_count: 0,
  });
  mkdirSync(dirname(sourcesPath), { recursive: true });
  writeFileSync(sourcesPath, JSON.stringify(sources));
  record({ action: 'sources_add', source: args[2], force: args.includes('--force'), storeKey });
  process.stdout.write(JSON.stringify({ added: args[2] }) + '\\n');
} else if (cmd === 'import') {
  const stageDir = args[1];
  const sourceIdx = args.indexOf('--source');
  const source = sourceIdx >= 0 ? args[sourceIdx + 1] : 'default';
  const noEmbed = args.includes('--no-embed');
  const sources = existsSync(sourcesPath)
    ? JSON.parse(readFileSync(sourcesPath, 'utf8'))
    : [{ id: 'default', name: 'default', page_count: 0, pages: {} }];
  const target = sources.find(item => item.id === source);
  if (!target) {
    process.stderr.write('unknown_source');
    process.exit(1);
  }
  const walkMarkdown = (dir, parts = []) => {
    const found = [];
    if (!existsSync(dir)) return found;
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const rel = [...parts, entry.name];
      const full = join(dir, entry.name);
      if (entry.isDirectory()) found.push(...walkMarkdown(full, rel));
      // Pinned GBrain c7a94f6e src/core/sync.ts:290 collects lowercase .md / .mdx ONLY.
      else if (entry.isFile() && /\\.(?:md|mdx)$/.test(entry.name)) {
        found.push({ relPath: rel.join('/'), fullPath: full });
      }
    }
    return found;
  };
  const deriveFakeSlug = (relPath) => {
    const wordChars = '\\\\p{Ll}\\\\p{Lm}\\\\p{Lo}\\\\p{M}\\\\p{N}';
    const keepRe = new RegExp('[^' + wordChars + '.\\\\s_\\\\-]', 'gu');
    const varSelRe = /[\\uFE00-\\uFE0F\\u{E0100}-\\u{E01EF}]/gu;
    return relPath
      .replace(/\\.mdx?$/i, '')
      .replace(/\\\\/g, '/')
      .replace(/^\\.?\\//, '')
      .split('/')
      .map(seg => seg
        .normalize('NFD')
        .replace(/[\\u0300-\\u036f]/g, '')
        .replace(/[\\u0591-\\u05c7]/g, '')
        .normalize('NFC')
        .replace(varSelRe, '')
        .toLowerCase()
        .replace(keepRe, '')
        .replace(/[\\s]+/g, '-')
        .replace(/-+/g, '-')
        .replace(/^-|-$/g, ''))
      .filter(Boolean)
      .join('/')
      .toLowerCase();
  };
  const stagedFiles = walkMarkdown(stageDir);
  const importedCount = stagedFiles.length;
  const delayMs = importDelayFile && existsSync(importDelayFile)
    ? Number(readFileSync(importDelayFile, 'utf8').trim()) || 0
    : 0;
  record({
    action: 'import_started',
    source,
    noEmbed,
    delayMs,
    storeKey,
    stageDir,
    stagedFiles: stagedFiles.map(f => f.relPath),
  });
  const finishImport = () => {
    if (!target.pages || typeof target.pages !== 'object') target.pages = {};
    let fmErrors = 0;
    for (const file of stagedFiles) {
      const slug = deriveFakeSlug(file.relPath);
      const body = readFileSync(file.fullPath, 'utf8');
      // Simulate pinned GBrain import-file.ts refusal on mismatched top-level frontmatter slug.
      const fmMatch = body.match(/^---\\r?\\n([\\s\\S]*?)\\r?\\n---(?:\\r?\\n|$)/);
      if (fmMatch) {
        const slugLine = fmMatch[1].match(/^(?:["']?slug["']?)[ \\t]*:[ \\t]*(.+)$/m);
        if (slugLine) {
          const fmSlug = slugLine[1].trim().replace(/^["']|["']$/g, '').toLowerCase();
          if (fmSlug && fmSlug !== slug) {
            fmErrors += 1;
            continue;
          }
        }
      }
      target.pages[slug] = { relPath: file.relPath, compiled_truth: body };
    }
    target.page_count = Object.keys(target.pages).length;
    mkdirSync(dirname(sourcesPath), { recursive: true });
    writeFileSync(sourcesPath, JSON.stringify(sources));
    record({
      action: 'import',
      source,
      noEmbed,
      imported: importedCount - fmErrors,
      errors: fmErrors,
      totalPages: target.page_count,
      stageDir,
      stagedFiles: stagedFiles.map(f => f.relPath),
      storeKey,
    });
    process.stdout.write(JSON.stringify({ imported: importedCount - fmErrors, skipped: 0, errors: fmErrors }) + '\\n');
  };
  if (delayMs > 0) {
    process.on('SIGTERM', () => {
      record({ action: 'import_sigterm', source, storeKey });
      process.exit(143);
    });
    setTimeout(finishImport, delayMs);
  } else {
    finishImport();
  }
} else if (cmd === 'call' && args[1] === 'get_page') {
  const payload = JSON.parse(args[2]);
  if (failGetPageFile && existsSync(failGetPageFile)) {
    const mode = readFileSync(failGetPageFile, 'utf8').trim();
    if (mode === '1' || (mode && mode === String(payload.slug || ''))) {
      record({ action: 'get_page_failed', payload });
      process.stderr.write('internal_db_error');
      process.exit(1);
    }
  }
  const sources = existsSync(sourcesPath)
    ? JSON.parse(readFileSync(sourcesPath, 'utf8'))
    : [{ id: 'default', name: 'default', page_count: 0, pages: {} }];
  const sourceId = payload.source_id || 'default';
  const target = sources.find(item => item.id === sourceId);
  const pages = target?.pages && typeof target.pages === 'object' ? target.pages : {};
  if (!(payload.slug in pages)) {
    record({ action: 'get_page_not_found', payload });
    process.stderr.write('page_not_found');
    process.exit(1);
  }
  const page = pages[payload.slug];
  record({ action: 'get_page', payload });
  process.stdout.write(JSON.stringify({ slug: payload.slug, source_id: sourceId, compiled_truth: page.compiled_truth ?? '' }) + '\\n');
} else if (cmd === 'call' && args[1] === 'delete_page') {
  const payload = JSON.parse(args[2]);
  const sources = existsSync(sourcesPath)
    ? JSON.parse(readFileSync(sourcesPath, 'utf8'))
    : [{ id: 'default', name: 'default', page_count: 0, pages: {} }];
  const sourceId = payload.source_id || 'default';
  const target = sources.find(item => item.id === sourceId);
  const pages = target?.pages && typeof target.pages === 'object' ? target.pages : {};
  if (!(payload.slug in pages)) {
    record({ action: 'delete_page_not_found', payload });
    process.stderr.write('page_not_found');
    process.exit(1);
  }
  delete pages[payload.slug];
  target.pages = pages;
  target.page_count = Object.keys(pages).length;
  writeFileSync(sourcesPath, JSON.stringify(sources));
  record({ action: 'delete_page', payload });
  process.stdout.write(JSON.stringify({ deleted: true, slug: payload.slug }) + '\\n');
} else if (cmd === 'serve' && args.includes('--http')) {
  const port = Number(args[args.indexOf('--port') + 1]);
  const publicUrl = args[args.indexOf('--public-url') + 1];
  const server = createServer((req, res) => {
    if (req.url === '/health') {
      const code = healthStatusFile && existsSync(healthStatusFile)
        ? Number(readFileSync(healthStatusFile, 'utf8').trim()) || 200
        : 200;
      res.writeHead(code, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ok: code === 200, database: code === 200 ? 'ok' : 'unavailable' }));
      return;
    }
    if (req.url === '/.well-known/oauth-authorization-server') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ issuer: publicUrl, token_endpoint: publicUrl + '/token' }));
      return;
    }
    res.writeHead(401, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: 'unauthorized' }));
  });
  server.listen(port, '127.0.0.1', () => {
    record({ action: 'serve_started', port });
  });
  const shutdown = () => {
    record({ action: 'serve_stopped' });
    server.close(() => process.exit(0));
  };
  process.on('SIGTERM', shutdown);
  process.on('SIGINT', shutdown);
} else {
  process.stderr.write('unexpected_fake_gbrain_args');
  process.exit(2);
}
`;
  await writeFile(binaryPath, script, { mode: 0o755 });
  await chmod(binaryPath, 0o755);
  const bytes = await readFile(binaryPath);
  const info = await stat(binaryPath);
  const sha = createHash('sha256').update(bytes).digest('hex');
  const pin = {
    schema: 'atum.local-brain.pin/1',
    gbrain: {
      upstream: 'https://github.com/garrytan/gbrain',
      licence: 'MIT',
      tag: 'v0.60.843.0',
      commit: 'dc6d6dab2a7ccd97541ad1d6acbb9e7fb59795b5',
      assets: {
        [platformKey()]: {
          name: 'gbrain-fake',
          url: 'https://github.com/garrytan/gbrain/releases/download/v0.60.843.0/gbrain-fake',
          size: info.size,
          sha256: sha,
        },
      },
    },
  };
  const pinFile = join(dir, 'pin.json');
  await writeFile(pinFile, JSON.stringify(pin, null, 2));
  return { binaryPath, pinFile };
}

test('drive-brain, local-brain, and executor host-ops.sh pins are unified on v0.60.843.0', async () => {
  const drivePin = await readDriveBrainPin();
  const localPin = await readPin(LOCAL_PIN_PATH);
  const hostOps = await readFile(join(repoRoot, 'deploy/executor/host-ops.sh'), 'utf8');

  assert.equal(drivePin.gbrain.tag, 'v0.60.843.0');
  assert.equal(drivePin.gbrain.commit, 'dc6d6dab2a7ccd97541ad1d6acbb9e7fb59795b5');
  assert.equal(drivePin.gbrain.releasedAt, '2026-12-13T03:04:24Z');
  assert.equal(drivePin.gbrain.assets['darwin-arm64'].size, 304591970);
  assert.equal(
    drivePin.gbrain.assets['darwin-arm64'].sha256,
    '26f978d7e8b89527a5e2671ec3547143d7fe8427dca1dc15f544b3011f2b0670',
  );
  assert.equal(drivePin.gbrain.assets['linux-x64'].size, 322865328);
  assert.equal(
    drivePin.gbrain.assets['linux-x64'].sha256,
    '09eaa317b4f633f16fed83ef6453db4af276de33a66c1363a3ccd5c594bef93f',
  );
  assert.equal(drivePin.pglite.version, '0.4.3');
  assert.deepEqual(localPin.gbrain, drivePin.gbrain);
  assert.equal(localPin.pglite.version, '0.4.3');

  // The synced private client vendor (atum-app apps/desktop/vendor/local-brain) is the revision
  // host-ops.sh builds against; it must name the same GBrain whenever the client tree is present.
  const clientPinPath = join(repoRoot, 'client/apps/desktop/vendor/local-brain/pin.json');
  if (existsSync(clientPinPath)) {
    assert.deepEqual((await readPin(clientPinPath)).gbrain, drivePin.gbrain);
  }

  const linuxAsset = drivePin.gbrain.assets['linux-x64'];
  assert.match(hostOps, new RegExp(`^gbrain_tag=${drivePin.gbrain.tag.replaceAll('.', '\\.')}$`, 'm'));
  assert.match(hostOps, new RegExp(`^gbrain_url=${linuxAsset.url.replaceAll('.', '\\.')}$`, 'm'));
  assert.match(hostOps, new RegExp(`^gbrain_bytes=${linuxAsset.size}$`, 'm'));
  assert.match(hostOps, new RegExp(`^gbrain_sha256=${linuxAsset.sha256}$`, 'm'));
});

test('postgresTlsEnvForDatabaseUrl pins PGSSLMODE=disable only for loopback URLs without explicit TLS params (gbrain #11042)', () => {
  assert.deepEqual(postgresTlsEnvForDatabaseUrl(null), {});
  assert.deepEqual(
    postgresTlsEnvForDatabaseUrl('postgresql://gb_user:pw@127.0.0.1:5432/gbrain_acct'),
    { PGSSLMODE: 'disable' },
  );
  assert.deepEqual(
    postgresTlsEnvForDatabaseUrl('postgresql://gb_user:pw@localhost:5432/gbrain_acct'),
    { PGSSLMODE: 'disable' },
  );
  assert.deepEqual(
    postgresTlsEnvForDatabaseUrl('postgresql://gb_user:pw@[::1]:5432/gbrain_acct'),
    { PGSSLMODE: 'disable' },
  );
  // Explicit URL TLS directives on loopback must never be overridden.
  assert.deepEqual(
    postgresTlsEnvForDatabaseUrl('postgresql://gb_user:pw@127.0.0.1:5432/gbrain_acct?sslmode=disable'),
    {},
  );
  assert.deepEqual(
    postgresTlsEnvForDatabaseUrl('postgresql://gb_user:pw@127.0.0.1:5432/gbrain_acct?sslmode=require'),
    {},
  );
  assert.deepEqual(
    postgresTlsEnvForDatabaseUrl('postgresql://gb_user:pw@127.0.0.1:5432/gbrain_acct?sslrootcert=/etc/ca.pem'),
    {},
  );
  // Remote hosts must NEVER receive PGSSLMODE=disable so v0.60.843.0 TLS 1.3 hardening stays active.
  assert.deepEqual(
    postgresTlsEnvForDatabaseUrl('postgresql://gb_user:pw@db.example.supabase.co:5432/postgres'),
    {},
  );
  assert.deepEqual(
    postgresTlsEnvForDatabaseUrl('postgresql://gb_user:pw@10.0.1.5:5432/gbrain_acct'),
    {},
  );
});

test('Postgres TLS follows the destination and respects explicit TLS options', () => {
  for (const host of ['LOCALHOST', '127.20.30.40', '[0:0:0:0:0:0:0:1]', '[::ffff:127.9.8.7]']) {
    assert.deepEqual(postgresTlsEnvForDatabaseUrl(`postgres://user:p%40ss%23%2F%3F@${host}/db`), { PGSSLMODE: 'disable' });
  }
  for (const host of ['localhost.example.org', '127.0.0.1.example.org', '[::2]', '[::ffff:10.0.0.1]', 'localhost,db.example']) {
    assert.deepEqual(postgresTlsEnvForDatabaseUrl(`postgres://user:localhost%40@${host}/db`), {});
  }
  for (const option of ['SSLMODE=require', 'sSlMoDe=verify-full', 'Ssl=true', 'SslRootCert=system',
    'ssl_min_protocol_version=TLSv1.3', 'host=db.example', 'HOSTADDR=10.1.1.1']) {
    assert.deepEqual(postgresTlsEnvForDatabaseUrl(`postgres://localhost/db?${option}`), {});
  }
  for (const dsn of ['bad', 'http://localhost/db', 'postgres://[::1/db', 'postgres://user:bad%zz@localhost/db',
    'postgres://localhost/db?sslmode=require&SSLMODE=disable',
    'postgres:///db', 'postgres:///db?host=db.example', 'postgres:///db?host=/tmp&host=db.example',
    'postgres:///db?host=/tmp&hostaddr=10.0.0.1']) {
    assert.throws(() => postgresTlsEnvForDatabaseUrl(dsn), { message: 'invalid_database_url' });
  }
});

test('Postgres Unix socket directories identify separate datastores', () => {
  const a = 'postgresql:///db?host=/var/run/postgresql';
  const b = 'postgresql:///db?host=%2Ftmp';
  for (const url of [a, b]) {
    assert.deepEqual(postgresTlsEnvForDatabaseUrl(url), { PGSSLMODE: 'disable' });
    assert.deepEqual(postgresTlsEnvForDatabaseUrl(url + '&SSLMODE=require'), {});
  }
  const id = databaseUrl => computeDatastoreId({ mode: 'postgres', databaseUrl });
  assert.notEqual(id(a), id(b));
  assert.equal(id(b), id('postgresql:///db?host=/tmp'));
});

test('DriveBrain child env pins PGSSLMODE=disable for loopback PG17 without sslmode and never leaks host PGSSLMODE or disables remote TLS', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-pg-tls-')));
  const priorPgSslMode = process.env.PGSSLMODE;
  process.env.PGSSLMODE = 'disable';
  try {
    const folder = join(root, 'Drive/Brain');
    await mkdir(folder, { recursive: true });
    await writeFile(join(folder, 'note.md'), '# Note\n\nLoopback TLS check.\n');

    const cases = [
      {
        name: 'loopback-no-sslmode',
        dsn: 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_tls_loopback',
        expectedPgSslMode: 'disable',
      },
      {
        name: 'loopback-explicit-require',
        dsn: 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_tls_explicit?sslmode=require',
        expectedPgSslMode: null,
      },
      {
        name: 'unix-socket',
        dsn: 'postgresql:///db?host=/tmp',
        childDsn: 'postgresql:///db',
        expectedPgHost: '/tmp',
        expectedPgSslMode: 'disable',
      },
      {
        name: 'mixed-case-require',
        dsn: 'postgresql://user:p%40ss%23%3F%2F@[::1]/db?SslMode=require',
        childDsn: 'postgresql://user:p%40ss%23%3F%2F@[::1]/db?sslmode=require',
        expectedPgSslMode: null,
      },
      {
        name: 'remote-no-sslmode',
        dsn: 'postgresql://gb_user:pw@db.example.supabase.co:5432/postgres',
        expectedPgSslMode: null,
      },
    ];

    for (const c of cases) {
      const caseRoot = join(root, c.name);
      await mkdir(caseRoot, { recursive: true });
      const stateFile = join(caseRoot, 'events.jsonl');
      const { binaryPath, pinFile } = await createFakeGbrain(caseRoot, stateFile);
      const db = new DriveBrain({
        root: join(caseRoot, 'private'),
        brain: folder,
        driveBase: 'https://drive.example/dav/spaces/fixture',
        binary: binaryPath,
        pinPath: pinFile,
        databaseUrl: c.dsn,
      });
      await db.open();
      await db.close();
      const events = (await readFile(stateFile, 'utf8')).trim().split('\n').map(line => JSON.parse(line));
      assert.ok(events.length > 0, `${c.name}: expected gbrain invocations`);
      for (const ev of events) {
        assert.equal(ev.pgSslMode, c.expectedPgSslMode, `${c.name} (${ev.cmd}): unexpected PGSSLMODE`);
        assert.equal(ev.pgHost, c.expectedPgHost ?? null, c.name);
        assert.equal(ev.dbUrlDigest, createHash('sha256').update(c.childDsn ?? c.dsn).digest('hex'), c.name);
      }
    }
  } finally {
    if (priorPgSslMode === undefined) delete process.env.PGSSLMODE;
    else process.env.PGSSLMODE = priorPgSslMode;
    await rm(root, { recursive: true, force: true });
  }
});

test('DriveBrain default pin validation rejects unpinned binaries and loadServiceConfig strips pinPath', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-pin-reject-')));
  try {
    const folder = join(root, 'Drive/Brain');
    await mkdir(folder, { recursive: true });
    const fakeBin = join(root, 'not-pinned');
    await writeFile(fakeBin, '#!/bin/sh\nexit 0\n', { mode: 0o755 });
    const db = new DriveBrain({
      root: join(root, 'private'),
      brain: folder,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: fakeBin,
    });
    await assert.rejects(db.open(), /pinned_binary_required/);

    const wrongVersionBin = join(root, 'stale-v0.59.20.0');
    await writeFile(wrongVersionBin, '#!/bin/sh\n# stale binary\nexit 0\n', { mode: 0o755 });
    const stale = new DriveBrain({
      root: join(root, 'private-stale'),
      brain: folder,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: wrongVersionBin,
    });
    await assert.rejects(stale.open(), /pinned_binary_required/);

    const dsnFile = join(root, 'db.url');
    await writeFile(dsnFile, 'postgresql://gb_user:supersecret@127.0.0.1:5432/gbrain_acct_1\n', { mode: 0o600 });
    await chmod(dsnFile, 0o600);
    const cfgFile = join(root, 'service.json');
    await writeFile(cfgFile, JSON.stringify({
      root: join(root, 'private'),
      brain: folder,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: fakeBin,
      pinPath: '/tmp/evil-pin.json',
      databaseUrlFile: dsnFile,
    }));
    const loaded = await loadServiceConfig(cfgFile);
    assert.equal('pinPath' in loaded, false);
    assert.equal(loaded.databaseUrl, 'postgresql://gb_user:supersecret@127.0.0.1:5432/gbrain_acct_1');

    // Plaintext databaseUrl inside service JSON must be refused.
    const badCfgFile = join(root, 'service-plaintext.json');
    await writeFile(badCfgFile, JSON.stringify({
      root: join(root, 'private'),
      brain: folder,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: fakeBin,
      databaseUrl: 'postgresql://gb_user:supersecret@127.0.0.1:5432/gbrain_acct_1',
    }));
    await assert.rejects(loadServiceConfig(badCfgFile), /database_url_file_or_env_required/);

    // Non-0600 databaseUrlFile modes (0640, 0644, 0400) and symlinks must be refused via descriptor-level check.
    for (const badMode of [0o640, 0o644, 0o400]) {
      await chmod(dsnFile, badMode);
      await assert.rejects(loadServiceConfig(cfgFile), /database_url_file_unsafe/, `mode 0${badMode.toString(8)} must be rejected`);
    }
    await chmod(dsnFile, 0o600);
    const dsnSymlink = join(root, 'db-link.url');
    await symlink(dsnFile, dsnSymlink);
    const symlinkCfgFile = join(root, 'service-symlink.json');
    await writeFile(symlinkCfgFile, JSON.stringify({
      root: join(root, 'private'),
      brain: folder,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: fakeBin,
      databaseUrlFile: dsnSymlink,
    }));
    await assert.rejects(loadServiceConfig(symlinkCfgFile), /database_url_file_unsafe/, 'symlink databaseUrlFile must be rejected');
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('selection excludes drafts, conflicts, secrets, unsupported files and symlinks; citations encode paths', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-select-')));
  try {
    for (const dir of ['2. Projects', '_synthesis', '2. Projects/logs', 'Custom']) await mkdir(join(root, dir), {recursive:true});
    for (const file of ['2. Projects/accepted.md', '2. Projects/a.conflict1.md', '2. Projects/credentials.md', '2. Projects/logs/run.md', '_synthesis/draft.md', '2. Projects/.private.md', '2. Projects/raw.pdf', 'root-note.md', 'Custom/custom.md']) await writeFile(join(root,file), '# Content');
    await symlink(join(root,'2. Projects/accepted.md'),join(root,'2. Projects/alias.md'));
    const rows = await documents(root, 'https://drive.example/dav/spaces/fixture');
    assert.equal(rows.length,3); assert.ok(rows.some(row=>row.path==='Brain/root-note.md')); assert.ok(rows.some(row=>row.path==='Brain/Custom/custom.md')); assert.equal(rows[0].path,'Brain/2. Projects/accepted.md');
    assert.match(rows[0].content,/\[Brain\/2\. Projects\/accepted.md\]\(https:\/\/drive.example\/dav\/spaces\/fixture\/Brain\/2.%20Projects\/accepted.md\)/);
    assert.throws(()=>driveLink('http://drive.example','Brain'),/https/);
    assert.throws(()=>new DriveBrain({root:root+'/private',brain:root,driveBase:'https://drive.example'}),/outside_drive/);
  } finally {await rm(root,{recursive:true,force:true});}
});

test('Postgres mode: zero-downtime concurrent re-import while serve --http stays up, /healthz readiness, --no-embed, and secret-free structured logs', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-pg-live-')));
  try {
    const folder = join(root, 'Drive/Brain');
    await mkdir(join(folder, '2. Projects'), { recursive: true });
    const note = join(folder, '2. Projects/launch.md');
    await writeFile(note, '# Launch\n\nInitial date is 24 November.\n');

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile);
    const bootstrapFile = join(root, 'bootstrap.token');
    const bootstrapToken = 'b'.repeat(64);
    await writeFile(bootstrapFile, bootstrapToken + '\n', { mode: 0o600 });

    const dsn = 'postgresql://gb_acct_test:never-leak-db-pw@127.0.0.1:5432/gbrain_acct_test?sslmode=disable';
    const logs = [];
    const abort = new AbortController();

    const { healthUrl, servicePromise, assertRunning } = await startServiceWithHealth({
      root: join(root, 'private'),
      brain: folder,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      publicUrl: 'https://00000000-0000-4000-8000-000000000001.brain.example',
      bootstrapTokenFile: bootstrapFile,
      pollIntervalMs: 100,
    }, {
      signal: abort.signal,
      pinPath: pinFile,
      logError: line => logs.push(line),
    });

    let serviceTestFailed = false;
    try {
      // Wait for /healthz to report healthy.
      let healthBody = null;
      for (let i = 0; i < 60; i += 1) {
        assertRunning();
        try {
          const res = await fetch(healthUrl('/healthz'), { signal: AbortSignal.timeout(500) });
          if (res.status === 200) {
            healthBody = await res.json();
            break;
          }
        } catch {
          // booting
        }
        await new Promise(r => setTimeout(r, 100));
      }
      assertRunning();
      assert.deepEqual(healthBody, { ok: true, mode: 'postgres', ready: true, indexed: true });
      const notFound = await fetch(healthUrl('/other'));
      assert.equal(notFound.status, 404);

      // Config file on disk must NEVER retain database_url or AI keys.
      const onDiskConfig = JSON.parse(await readFile(join(root, 'private/gbrain/.gbrain/config.json'), 'utf8'));
      assert.equal(onDiskConfig.engine, 'postgres');
      assert.equal(onDiskConfig.embedding_disabled, true);
      assert.equal('database_url' in onDiskConfig, false);
      assert.equal('openrouter_api_key' in onDiskConfig, false);

      const firstStatus = JSON.parse(await readFile(join(root, 'private/index-status.json'), 'utf8'));
      assert.equal(firstStatus.mode, 'postgres');
      assert.equal(firstStatus.storageMode, 'postgres');
      assert.equal(firstStatus.source, DEFAULT_POSTGRES_SOURCE);
      assert.equal(
        firstStatus.datastoreId,
        computeDatastoreId({ mode: 'postgres', databaseUrl: dsn }),
      );
      assert.equal(JSON.stringify(firstStatus).includes('never-leak-db-pw'), false);

      // Trigger a Drive edit while serve --http is running and wait for concurrent re-index.
      await writeFile(note, '# Launch\n\nUpdated date is 30 November.\n');
      let secondStatus = firstStatus;
      for (let i = 0; i < 60; i += 1) {
        await new Promise(r => setTimeout(r, 100));
        secondStatus = JSON.parse(await readFile(join(root, 'private/index-status.json'), 'utf8'));
        if (secondStatus.digest !== firstStatus.digest) break;
      }
      assert.notEqual(secondStatus.digest, firstStatus.digest, 'concurrent re-import must advance digest');
    } catch (error) {
      serviceTestFailed = true;
      throw error;
    } finally {
      abort.abort();
      if (serviceTestFailed) {
        await servicePromise.catch(() => {});
      } else {
        await servicePromise;
      }
    }

    const events = (await readFile(stateFile, 'utf8')).trim().split('\n').map(line => JSON.parse(line));
    const starts = events.filter(e => e.action === 'serve_started');
    const stops = events.filter(e => e.action === 'serve_stopped');
    const imports = events.filter(e => e.action === 'import');
    assert.equal(starts.length, 1, 'serve --http must start once and stay up with zero restarts');
    assert.equal(stops.length, 1, 'serve --http must stop only on service shutdown');
    assert.equal(imports.length, 2, 'both initial and concurrent re-imports must run');
    for (const imp of imports) {
      assert.equal(imp.source, 'drive-brain');
      assert.equal(imp.noEmbed, true);
      assert.equal(imp.hasDbUrl, true);
      assert.equal(imp.hasOpenRouter, false);
      assert.equal(imp.hasOpenAi, false);
    }
    assert.equal(events.filter(e => e.action === 'sources_add' && e.source === 'drive-brain').length, 1);
    assert.equal(events.filter(e => e.action === 'sources_add' && e.source === 'notes').length, 1, 'drive-brain startup must auto-provision native notes source');

    // Purge in Postgres mode also passes GBRAIN_DATABASE_URL and source_id='drive-brain'.
    const purgeBrain = new DriveBrain({
      root: join(root, 'private'),
      brain: folder,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
    });
    await purgeBrain.open();
    try {
      const purged = await purgeBrain.purge('Brain/2. Projects/launch.md');
      assert.equal(purged.deleted, true);
    } finally {
      await purgeBrain.close();
    }

    // Structured error logging never leaks secrets.
    assert.equal(safeErrorCode(Error('pinned_binary_required')), 'pinned_binary_required');
    assert.equal(safeErrorCode(Error('postgresql://user:secret@host/db exploded')), 'unexpected_error');
    assert.equal(logs.join('\n').includes('never-leak-db-pw'), false);
    assert.equal(logs.join('\n').includes(bootstrapToken), false);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('PGLite -> Postgres cutover reusing the same service root with unchanged Drive files re-registers drive-brain, re-imports, and gates /healthz until matching receipt', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-cutover-')));
  try {
    const folder = join(root, 'Drive/Brain');
    await mkdir(join(folder, '2. Projects'), { recursive: true });
    await writeFile(join(folder, '2. Projects/unchanged.md'), '# Unchanged\n\nSame bytes across cutover.\n');

    const serviceRoot = join(root, 'private');
    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile);
    const bootstrapFile = join(root, 'bootstrap.token');
    await writeFile(bootstrapFile, 'e'.repeat(64) + '\n', { mode: 0o600 });

    // 1. Run PGLite mode first: must register 'drive-brain' and bind receipt to pglite datastoreId.
    const pgliteBrain = new DriveBrain({
      root: serviceRoot,
      brain: folder,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      pinPath: pinFile,
    });
    assert.equal(pgliteBrain.mode, 'pglite');
    assert.equal(pgliteBrain.source, DEFAULT_SOURCE);
    await pgliteBrain.open();
    let snap;
    let pgliteReceipt;
    try {
      snap = await pgliteBrain.snapshot();
      assert.equal(await pgliteBrain.changed(snap), true);
      pgliteReceipt = await pgliteBrain.index(snap);
      assert.equal(pgliteReceipt.storageMode, 'pglite');
      assert.equal(pgliteReceipt.source, 'drive-brain');
      assert.equal(pgliteReceipt.datastoreId, pgliteBrain.datastoreId);
      assert.equal(await pgliteBrain.changed(snap), false);
      assert.equal(await pgliteBrain.hasMatchingReceipt(), true);
    } finally {
      await pgliteBrain.close();
    }

    // 2. Cut over to Postgres reusing the EXACT SAME serviceRoot and unchanged Drive files.
    const pgDsn1 = 'postgresql://gb_user:pw-one@127.0.0.1:5432/gbrain_acct_cutover?sslmode=disable';
    const pgDsn1RotatedPw = 'postgresql://gb_user:pw-two@127.0.0.1:5432/gbrain_acct_cutover?sslmode=disable';
    const pgDsn2Replacement = 'postgresql://gb_user:pw-one@127.0.0.1:5432/gbrain_acct_replacement?sslmode=disable';
    assert.equal(
      computeDatastoreId({ mode: 'postgres', databaseUrl: pgDsn1 }),
      computeDatastoreId({ mode: 'postgres', databaseUrl: pgDsn1RotatedPw }),
      'datastoreId must strip credentials and stay stable across password rotation',
    );
    assert.notEqual(
      computeDatastoreId({ mode: 'postgres', databaseUrl: pgDsn1 }),
      computeDatastoreId({ mode: 'postgres', databaseUrl: pgDsn2Replacement }),
      'replacement Postgres DB must produce a distinct datastoreId',
    );

    const probePg = new DriveBrain({
      root: serviceRoot,
      brain: folder,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: pgDsn1,
      pinPath: pinFile,
    });
    assert.equal(await probePg.hasMatchingReceipt(), false, 'stale PGLite receipt must not satisfy Postgres readiness');
    assert.equal(await probePg.changed(snap), true, 'unchanged Drive digest must still force Postgres import after cutover');

    // Run the full service against Postgres on the same root; /healthz must stay 503 until Postgres import finishes, then 200.
    const abort = new AbortController();
    const { healthUrl, servicePromise, assertRunning } = await startServiceWithHealth({
      root: serviceRoot,
      brain: folder,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: pgDsn1,
      publicUrl: 'https://00000000-0000-4000-8000-000000000001.brain.example',
      bootstrapTokenFile: bootstrapFile,
      pollIntervalMs: 100,
    }, { signal: abort.signal, pinPath: pinFile, logError: () => {} });

    let cutoverServiceFailed = false;
    try {
      let healthBody = null;
      for (let i = 0; i < 60; i += 1) {
        assertRunning();
        try {
          const res = await fetch(healthUrl('/healthz'), { signal: AbortSignal.timeout(500) });
          if (res.status === 200) {
            healthBody = await res.json();
            break;
          }
        } catch {
          // booting
        }
        await new Promise(r => setTimeout(r, 100));
      }
      assertRunning();
      assert.deepEqual(healthBody, { ok: true, mode: 'postgres', ready: true, indexed: true });
    } catch (error) {
      cutoverServiceFailed = true;
      throw error;
    } finally {
      abort.abort();
      if (cutoverServiceFailed) {
        await servicePromise.catch(() => {});
      } else {
        await servicePromise;
      }
    }

    const pgReceipt = JSON.parse(await readFile(join(serviceRoot, 'index-status.json'), 'utf8'));
    assert.equal(pgReceipt.storageMode, 'postgres');
    assert.equal(pgReceipt.datastoreId, probePg.datastoreId);
    assert.equal(pgReceipt.source, 'drive-brain');
    assert.equal(pgReceipt.digest, pgliteReceipt.digest);

    // 3. Replacement Postgres DB on same root with unchanged files must ALSO force re-import.
    const replacementPg = new DriveBrain({
      root: serviceRoot,
      brain: folder,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: pgDsn2Replacement,
      pinPath: pinFile,
    });
    assert.equal(await replacementPg.hasMatchingReceipt(), false);
    assert.equal(await replacementPg.changed(snap), true);

    const events = (await readFile(stateFile, 'utf8')).trim().split('\n').map(line => JSON.parse(line));
    const sourceAdds = events.filter(e => e.action === 'sources_add' && e.source === 'drive-brain');
    const notesAdds = events.filter(e => e.action === 'sources_add' && e.source === 'notes');
    const imports = events.filter(e => e.action === 'import');
    assert.equal(sourceAdds.length, 2, 'drive-brain source must be registered in BOTH PGLite and Postgres');
    assert.ok(sourceAdds.every(e => e.source === 'drive-brain' && e.force === true));
    assert.equal(notesAdds.length, 1, 'notes source must be auto-provisioned on Postgres service startup');
    assert.equal(imports.length, 2, 'import must execute in PGLite AND again after Postgres cutover');
    assert.ok(imports.every(e => e.source === 'drive-brain'));
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('wrapper /healthz probes child native DB-aware /health and returns 503 during Postgres outage even when OAuth discovery returns 200', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-health-')));
  try {
    const folder = join(root, 'Drive/Brain');
    await mkdir(folder, { recursive: true });
    await writeFile(join(folder, 'note.md'), '# Note\n\nHealth check fixture.\n');

    const stateFile = join(root, 'events.jsonl');
    const healthStatusFile = join(root, 'child-health-status.txt');
    await writeFile(healthStatusFile, '200\n');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile, { healthStatusFile });
    const bootstrapFile = join(root, 'bootstrap.token');
    await writeFile(bootstrapFile, 'f'.repeat(64) + '\n', { mode: 0o600 });

    const abort = new AbortController();
    const { healthUrl, servicePromise, assertRunning, port } = await startServiceWithHealth({
      root: join(root, 'private'),
      brain: folder,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_health_test',
      publicUrl: 'https://00000000-0000-4000-8000-000000000001.brain.example',
      bootstrapTokenFile: bootstrapFile,
      pollIntervalMs: 200,
    }, { signal: abort.signal, pinPath: pinFile, logError: () => {} });

    let healthTestFailed = false;
    try {
      // Wait for initial healthy 200.
      let healthy = false;
      for (let i = 0; i < 60; i += 1) {
        assertRunning();
        try {
          const res = await fetch(healthUrl('/healthz'), { signal: AbortSignal.timeout(500) });
          if (res.status === 200) {
            healthy = true;
            break;
          }
        } catch {
          // booting
        }
        await new Promise(r => setTimeout(r, 100));
      }
      assertRunning();
      assert.equal(healthy, true, 'wrapper /healthz must report 200 once child /health is 200 and indexed');

      // Simulate Postgres outage: child /health returns 503 while OAuth discovery still returns 200.
      await writeFile(healthStatusFile, '503\n');
      const oauthRes = await fetch(`http://127.0.0.1:${port}/.well-known/oauth-authorization-server`);
      assert.equal(oauthRes.status, 200, 'OAuth discovery still returns 200 during DB outage');
      const childHealthRes = await fetch(`http://127.0.0.1:${port}/health`);
      assert.equal(childHealthRes.status, 503, 'child /health returns 503 during DB outage');

      const wrapperRes = await fetch(healthUrl('/healthz'));
      assert.equal(wrapperRes.status, 503, 'wrapper /healthz MUST return 503 when child /health fails');
      const wrapperBody = await wrapperRes.json();
      assert.equal(wrapperBody.ok, false);
      assert.equal(wrapperBody.ready, false);

      // Recover child /health -> wrapper /healthz recovers to 200.
      await writeFile(healthStatusFile, '200\n');
      const recovered = await fetch(healthUrl('/healthz'));
      assert.equal(recovered.status, 200);
    } catch (error) {
      healthTestFailed = true;
      throw error;
    } finally {
      abort.abort();
      if (healthTestFailed) {
        await servicePromise.catch(() => {});
      } else {
        await servicePromise;
      }
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('service AbortSignal propagates immediately to in-flight gbrain import subprocess', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-abort-')));
  try {
    const folder = join(root, 'Drive/Brain');
    await mkdir(folder, { recursive: true });
    await writeFile(join(folder, 'slow.md'), '# Slow\n\nAbort test.\n');

    const stateFile = join(root, 'events.jsonl');
    const importDelayFile = join(root, 'import-delay-ms.txt');
    await writeFile(importDelayFile, '30000\n');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile, { importDelayFile });
    const bootstrapFile = join(root, 'bootstrap.token');
    await writeFile(bootstrapFile, 'g'.repeat(64) + '\n', { mode: 0o600 });

    // 1. Direct DriveBrain.index() abort propagation.
    const brain = new DriveBrain({
      root: join(root, 'private-direct'),
      brain: folder,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_abort_test',
      pinPath: pinFile,
    });
    await brain.open();
    const directAbort = new AbortController();
    const startedAt = Date.now();
    const indexPromise = brain.index(null, { signal: directAbort.signal });
    try {
      // Wait for fake gbrain import to enter its sleep.
      for (let i = 0; i < 60; i += 1) {
        if (existsSync(stateFile) && (await readFile(stateFile, 'utf8')).includes('"import_started"')) break;
        await new Promise(r => setTimeout(r, 50));
      }
      directAbort.abort();
      await assert.rejects(indexPromise, /native_import_aborted/);
      assert.ok(Date.now() - startedAt < 5_000, 'in-flight import must abort promptly, not wait for 30s delay');
      assert.equal(await brain.hasMatchingReceipt(), false, 'aborted import must not write a readiness receipt');
    } finally {
      directAbort.abort();
      await indexPromise.catch(() => {});
      await brain.close();
    }

    // 2. runDriveBrainService() abort propagation during in-flight import.
    const serviceAbort = new AbortController();
    const serviceStart = Date.now();
    const servicePromise = runDriveBrainService({
      root: join(root, 'private-service'),
      brain: folder,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_abort_test',
      port: await freePort(),
      publicUrl: 'https://00000000-0000-4000-8000-000000000001.brain.example',
      bootstrapTokenFile: bootstrapFile,
      pollIntervalMs: 200,
    }, { signal: serviceAbort.signal, pinPath: pinFile, logError: () => {} });

    let abortServiceFailed = false;
    try {
      for (let i = 0; i < 60; i += 1) {
        const lines = existsSync(stateFile) ? (await readFile(stateFile, 'utf8')).trim().split('\n') : [];
        if (lines.filter(l => l.includes('"import_started"')).length >= 2) break;
        await new Promise(r => setTimeout(r, 50));
      }
      serviceAbort.abort();
      await servicePromise;
      assert.ok(Date.now() - serviceStart < 5_000, 'service shutdown must abort in-flight import cleanly');
    } catch (error) {
      abortServiceFailed = true;
      throw error;
    } finally {
      serviceAbort.abort();
      if (abortServiceFailed) {
        await servicePromise.catch(() => {});
      }
      // Give any SIGTERM'd fake gbrain child a brief moment to close open files in root before rm.
      await new Promise(r => setTimeout(r, 100));
    }
  } finally {
    await rm(root, { recursive: true, force: true, maxRetries: 5, retryDelay: 50 });
  }
});

test('Postgres DB wiped/rebuilt at the exact same host:port/dbname with unchanged Drive files and pre-existing index-status.json re-registers, re-imports, and gates /healthz', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-same-dsn-wipe-')));
  try {
    const folder = join(root, 'Drive/Brain');
    await mkdir(join(folder, '2. Projects'), { recursive: true });
    await writeFile(join(folder, '2. Projects/persistent.md'), '# Persistent\n\nUnchanged Drive file across DB rebuild.\n');

    const serviceRoot = join(root, 'private');
    const stateFile = join(root, 'events.jsonl');
    const healthStatusFile = join(root, 'child-health-status.txt');
    const importDelayFile = join(root, 'import-delay-ms.txt');
    await writeFile(healthStatusFile, '200\n');
    await writeFile(importDelayFile, '0\n');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile, { healthStatusFile, importDelayFile });
    const bootstrapFile = join(root, 'bootstrap.token');
    await writeFile(bootstrapFile, 'h'.repeat(64) + '\n', { mode: 0o600 });

    const dsn = 'postgresql://gb_user:pw-same@127.0.0.1:5432/gbrain_same_addr?sslmode=disable';
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);
    const fakeSourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);
    const readEvents = async () => (await readFile(stateFile, 'utf8')).trim().split('\n').map(line => JSON.parse(line));

    const waitForHealthz = async ({ healthUrl, assertRunning }, expectedStatus) => {
      for (let i = 0; i < 80; i += 1) {
        assertRunning();
        try {
          const res = await fetch(healthUrl('/healthz'), { signal: AbortSignal.timeout(500) });
          if (res.status === expectedStatus) return await res.json();
        } catch {
          // booting
        }
        await new Promise(r => setTimeout(r, 50));
      }
      assertRunning();
      assert.fail(`timed out waiting for /healthz ${expectedStatus}`);
    };

    const baseConfig = {
      root: serviceRoot,
      brain: folder,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      publicUrl: 'https://00000000-0000-4000-8000-000000000001.brain.example',
      bootstrapTokenFile: bootstrapFile,
      pollIntervalMs: 100,
    };

    // 1. Initial service run: registers drive-brain, imports, writes index-status.json, reports /healthz 200.
    const abort1 = new AbortController();
    const svc1 = await startServiceWithHealth(baseConfig, { signal: abort1.signal, pinPath: pinFile, logError: () => {} });
    let svc1Failed = false;
    try {
      assert.deepEqual(await waitForHealthz(svc1, 200), { ok: true, mode: 'postgres', ready: true, indexed: true });
    } catch (error) {
      svc1Failed = true;
      throw error;
    } finally {
      abort1.abort();
      if (svc1Failed) await svc1.servicePromise.catch(() => {});
      else await svc1.servicePromise;
    }

    const originalReceipt = JSON.parse(await readFile(join(serviceRoot, 'index-status.json'), 'utf8'));
    assert.equal(originalReceipt.datastoreId, computeDatastoreId({ mode: 'postgres', databaseUrl: dsn }));
    assert.equal((await readEvents()).filter(e => e.action === 'import').length, 1);

    // 2. Restart on INTACT DB with unchanged files: verifies live datastore and skips redundant import.
    const abort2 = new AbortController();
    const svc2 = await startServiceWithHealth(baseConfig, { signal: abort2.signal, pinPath: pinFile, logError: () => {} });
    let svc2Failed = false;
    try {
      assert.deepEqual(await waitForHealthz(svc2, 200), { ok: true, mode: 'postgres', ready: true, indexed: true });
      await new Promise(r => setTimeout(r, 250));
    } catch (error) {
      svc2Failed = true;
      throw error;
    } finally {
      abort2.abort();
      if (svc2Failed) await svc2.servicePromise.catch(() => {});
      else await svc2.servicePromise;
    }
    const initCalls = (await readEvents()).filter(e => e.action === 'init');
    assert.deepEqual(initCalls.map(e => e.args), [
      ['init', '--non-interactive', '--no-embedding', '--db-only', '--json'],
      ['init', '--migrate-only', '--json'],
    ]);
    assert.equal((await readEvents()).filter(e => e.action === 'import').length, 1, 'intact DB restart must not run redundant import');

    // 3. Wipe/rebuild Postgres DB at the EXACT SAME host:port/dbname while index-status.json and Drive files remain unchanged.
    await rm(fakeSourcesFile, { force: true });
    await writeFile(importDelayFile, '450\n');
    const abort3 = new AbortController();
    const svc3 = await startServiceWithHealth(baseConfig, { signal: abort3.signal, pinPath: pinFile, logError: () => {} });
    let svc3Failed = false;
    try {
      // While re-import is in flight, /healthz MUST NOT return 200 prematurely despite pre-existing index-status.json.
      for (let i = 0; i < 60; i += 1) {
        svc3.assertRunning();
        if ((await readEvents()).filter(e => e.action === 'import_started').length >= 2) break;
        await new Promise(r => setTimeout(r, 25));
      }
      svc3.assertRunning();
      const midRebuildRes = await fetch(svc3.healthUrl('/healthz'), { signal: AbortSignal.timeout(500) });
      assert.equal(midRebuildRes.status, 503, '/healthz must NOT return 200 before wiped DB finishes re-import');
      const midRebuildBody = await midRebuildRes.json();
      assert.equal(midRebuildBody.ok, false);
      assert.equal(midRebuildBody.indexed, false);

      // Once re-registration + re-import finish, /healthz becomes 200.
      assert.deepEqual(await waitForHealthz(svc3, 200), { ok: true, mode: 'postgres', ready: true, indexed: true });
      const eventsAfterRestartRebuild = await readEvents();
      assert.equal(eventsAfterRestartRebuild.filter(e => e.action === 'sources_add' && e.source === 'drive-brain').length, 2, 'drive-brain must be re-registered on wiped DB');
      assert.equal(eventsAfterRestartRebuild.filter(e => e.action === 'sources_add' && e.source === 'notes').length, 2, 'notes must be re-provisioned on wiped DB restart');
      assert.equal(eventsAfterRestartRebuild.filter(e => e.action === 'import').length, 2, 'wiped DB at same address must force re-import');

      // 4. Runtime outage recovery (wasUnhealthy -> healthy) where DB was rebuilt with 0 indexed pages at the exact same address.
      await writeFile(healthStatusFile, '503\n');
      const outageRes = await fetch(svc3.healthUrl('/healthz'), { signal: AbortSignal.timeout(500) });
      assert.equal(outageRes.status, 503);

      // Simulate DB rebuilt at same address with drive-brain source present but 0 indexed pages while Drive has 1 file.
      await writeFile(fakeSourcesFile, JSON.stringify([
        { id: 'default', name: 'default', page_count: 0 },
        { id: 'drive-brain', name: 'drive-brain', page_count: 0 },
      ]));
      await writeFile(importDelayFile, '400\n');
      await writeFile(healthStatusFile, '200\n');

      // First /healthz after outage recovery MUST detect 0 pages and stay 503 (never 200 prematurely!).
      const postOutageRes = await fetch(svc3.healthUrl('/healthz'), { signal: AbortSignal.timeout(1_500) });
      assert.equal(postOutageRes.status, 503, 'outage recovery onto empty DB must NOT return 200 prematurely');
      const postOutageBody = await postOutageRes.json();
      assert.equal(postOutageBody.ok, false);
      assert.equal(postOutageBody.indexed, false);

      // Woken poll loop re-imports and only then /healthz returns 200.
      assert.deepEqual(await waitForHealthz(svc3, 200), { ok: true, mode: 'postgres', ready: true, indexed: true });
      assert.equal((await readEvents()).filter(e => e.action === 'import').length, 3, 'outage recovery onto 0-page DB must force re-import');

      // 5. Silent same-address DB replacement between probes (child /health stays 200 the whole time!).
      await rm(fakeSourcesFile, { force: true });
      await writeFile(importDelayFile, '400\n');
      const silentSwapRes = await fetch(svc3.healthUrl('/healthz'), { signal: AbortSignal.timeout(1_500) });
      assert.equal(silentSwapRes.status, 503, 'silent same-address DB swap must return 503 even when child /health stays 200');
      const silentSwapBody = await silentSwapRes.json();
      assert.equal(silentSwapBody.ok, false);
      assert.equal(silentSwapBody.indexed, false);

      // Woken poll loop re-registers drive-brain, re-imports, and only then /healthz returns 200.
      assert.deepEqual(await waitForHealthz(svc3, 200), { ok: true, mode: 'postgres', ready: true, indexed: true });
    } catch (error) {
      svc3Failed = true;
      throw error;
    } finally {
      abort3.abort();
      if (svc3Failed) await svc3.servicePromise.catch(() => {});
      else await svc3.servicePromise;
    }

    const finalEvents = await readEvents();
    assert.equal(finalEvents.filter(e => e.action === 'sources_add' && e.source === 'drive-brain').length, 3, 'silent swap must re-register drive-brain');
    assert.equal(finalEvents.filter(e => e.action === 'import').length, 4, 'silent swap without health outage must force re-import');
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('real pinned engine (legacy PGLite fixture): Drive fixture → native import → MCP ask with citation → edit → re-index → corrected cited evidence', {skip:needLocalBinary,timeout:240000}, async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(),'drive-brain-real-')));
  const folder=join(root,'Drive/Brain'); let server; let brain;
  try {
    await mkdir(join(folder,'2. Projects'),{recursive:true});
    const note=join(folder,'2. Projects/launch.md');
    await writeFile(note,'---\nid: user-controlled-id\n---\n# Launch\n\nZephyrlantern launch is 24 November.\n');
    brain=new DriveBrain({root:join(root,'private'),brain:folder,driveBase:'https://drive.example/dav/spaces/fixture',binary:localBinary,pinPath:LOCAL_PIN_PATH});
    await brain.open();
    const duplicate=new DriveBrain({root:join(root,'private'),brain:folder,driveBase:'https://drive.example/dav/spaces/fixture',binary:localBinary,pinPath:LOCAL_PIN_PATH});
    await assert.rejects(duplicate.open(),/another local brain/);
    const receipt=await brain.index(); assert.equal(receipt.files,1);
    assert.equal(await brain.changed(await brain.snapshot()), false);
    await writeFile(note, '# Launch\n\nZephyrlantern launch is 24 November.\n');
    assert.equal(await brain.changed(await brain.snapshot()), true);
    await brain.index();
    const ask=async()=>{
      server=new GbrainServer({binary:localBinary,paths:brain.paths}); await server.start();
      try {
        const hits=await server.call('search',{query:'Zephyrlantern'}); assert.equal(hits.length,1);
        const page=await server.call('get_page',{slug:hits[0].slug});
        assert.match(page.compiled_truth,/Source: \[Brain\/2. Projects\/launch.md\]\(https:\/\/drive.example\/dav\/spaces\/fixture\/Brain\/2.%20Projects\/launch.md\)/);
        return page;
      } finally {await server.stop(); server=null;}
    };
    const original=await ask(); assert.match(original.compiled_truth,/24 November/);
    await writeFile(note,'# Launch\n\nZephyrlantern launch is 30 November.\n');
    await brain.index(); const corrected=await ask();
    assert.equal(corrected.slug,original.slug); assert.match(corrected.compiled_truth,/30 November/); assert.doesNotMatch(corrected.compiled_truth,/24 November/);
    // Exercise the production native HTTP/OAuth MCP leg as well as stdio.
    const port = await freePort();
    const accounts = new BrainAccounts({directory:join(root,'registry'),domain:'brain.example',firstPort:port,lastPort:port});
    const owner='00000000-0000-4000-8000-000000000001';
    await accounts.allocate(owner);
    const account = await accounts.lookup(owner);
    assert.equal(account.port,port);
    const bootstrapToken = 'a'.repeat(64);
    brain.start({port, publicUrl:account.publicUrl, bootstrapToken});
    const base = `http://127.0.0.1:${port}`;
    assert.equal(await brain.waitForReady({ port, timeoutMs: 15_000 }), true, 'native HTTP server starts');
    const post = (path,body,headers={})=>fetch(base+path,{method:'POST',headers:{'Content-Type':'application/json',...headers},body:JSON.stringify(body),signal:AbortSignal.timeout(10000)});
    assert.equal((await post('/mcp',{})).status,401);
    const anonymous = await post('/register', {client_name:'untrusted',grant_types:['client_credentials']});
    assert.ok(anonymous.status >= 400, 'DCR must refuse public registration');
    const fakeToken = await fetch(base+'/token',{method:'POST',headers:{'Content-Type':'application/x-www-form-urlencoded'},body:new URLSearchParams({grant_type:'client_credentials',client_id:'unregistered',client_secret:'unregistered'})});
    assert.ok(fakeToken.status >= 400);
    const login = await post('/admin/login',{token:bootstrapToken}); assert.equal(login.status,200);
    const cookie = login.headers.get('set-cookie').split(';')[0];
    const registration = await post('/admin/api/register-client', {
      name: 'fixture-agent',
      scope: 'read',
      source: 'drive-brain',
      federatedRead: ['drive-brain', 'default'],
      read_shared: false,
      surface: 'full',
      allowedOperations: ['search', 'query', 'get_page'],
      grantTypes: ['client_credentials'],
      tokenEndpointAuthMethod: 'client_secret_post',
    }, { Cookie: cookie });
    const client = await registration.json(); assert.equal(registration.status,200,JSON.stringify(client));
    const tokenResponse = await fetch(base+'/token',{method:'POST',headers:{'Content-Type':'application/x-www-form-urlencoded'},body:new URLSearchParams({grant_type:'client_credentials',client_id:client.clientId,client_secret:client.clientSecret,resource:account.endpoint,scope:'read'})});
    const token = await tokenResponse.json(); assert.equal(tokenResponse.status,200,JSON.stringify(token));
    if (process.env.HERMES_PYTHON || process.env.LOCAL_BRAIN_REQUIRE_BINARY === '1') {
      assert.ok(process.env.HERMES_PYTHON, 'set HERMES_PYTHON for real native SDK renewal proof');
      const localRenewal = join(repoRoot, 'client/packages/cloud-computer/tests/fixtures/brain_renewal.py');
      const platRenewal = new URL('../../../../packages/cloud-computer/tests/fixtures/brain_renewal.py', import.meta.url).pathname;
      const renewalScript = existsSync(localRenewal) ? localRenewal : platRenewal;
      const probe = spawn(process.env.HERMES_PYTHON, [renewalScript],
        {env:{...process.env,PYTHONPATH:[join(repoRoot, 'client'), new URL('../../../../',import.meta.url).pathname,process.env.PYTHONPATH].filter(Boolean).join(':')},stdio:['pipe','pipe','pipe']});
      let output=''; probe.stdout.on('data',data=>{output+=data});
      let errors=''; probe.stderr.on('data',data=>{errors+=data});
      const finished=new Promise((resolve,reject)=>{probe.once('error',reject);probe.once('exit',resolve)});
      probe.stdin.end(JSON.stringify([base,client.clientId,client.clientSecret,account.publicUrl]));
      assert.equal(await finished,0,errors); assert.match(output,/renewed/);
    }
    const headers={Authorization:`Bearer ${token.access_token}`,Accept:'application/json, text/event-stream'};
    const rpc=async(id,method,params)=>{
      const response=await post('/mcp',{jsonrpc:'2.0',id,method,params},headers);
      assert.equal(response.status,200); const text=await response.text();
      const result=JSON.parse(text.startsWith('event:')||text.startsWith('data:')?text.split('\n').find(l=>l.startsWith('data:')).slice(5):text);
      assert.equal(result.error,undefined,JSON.stringify(result)); return result.result;
    };
    await rpc(1,'initialize',{protocolVersion:'2025-03-26',capabilities:{},clientInfo:{name:'fixture',version:'1'}});
    const hits=await rpc(2,'tools/call',{name:'search',arguments:{query:'Zephyrlantern'}});
    assert.match(JSON.stringify(hits),/30 November/); assert.match(JSON.stringify(hits),/Brain\/2/);
    const denied=await rpc(3,'tools/call',{name:'delete_page',arguments:{slug:corrected.slug}});
    assert.equal(denied.isError,true,'native read token cannot mutate');
    assert.equal((await post('/admin/api/revoke-client',{clientId:client.clientId},{Cookie:cookie})).status,200);
    const retired = await fetch(base+'/token',{method:'POST',headers:{'Content-Type':'application/x-www-form-urlencoded'},body:new URLSearchParams({grant_type:'client_credentials',client_id:client.clientId,client_secret:client.clientSecret,scope:'read'})});
    assert.ok(retired.status >= 400, 'retired client cannot mint another token');
    await brain.stop();
    await rm(note); await brain.index(); assert.match((await ask()).compiled_truth,/30 November/,'1C retains deleted pages explicitly');
    await brain.purge('Brain/2. Projects/launch.md');
    server=new GbrainServer({binary:localBinary,paths:brain.paths}); await server.start();
    assert.deepEqual(await server.call('search',{query:'Zephyrlantern'}), []);
    await server.stop(); server=null;
    const status=JSON.parse(await readFile(join(root,'private/index-status.json'))); assert.equal(status.deletionPolicy,'retain-1C'); assert.equal(status.files,0);
  } finally {await server?.stop(); await brain?.close(); await rm(root,{recursive:true,force:true});}
});


test('G1-A: real nested paths preserve YAML frontmatter at top, keep wikilinks/backlinks/titles/tags intact, and mark Archive status', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g1a-frontmatter-')));
  try {
    const brainDir = join(root, 'Drive/Brain');
    await mkdir(join(brainDir, '2. Projects'), { recursive: true });
    await mkdir(join(brainDir, 'Archive'), { recursive: true });
    await mkdir(join(brainDir, '9. Archive'), { recursive: true });

    await writeFile(
      join(brainDir, '2. Projects/alpha.md'),
      '\uFEFF---\r\ntitle: Project Alpha\r\ntags:\r\n  - roadmap\r\n  - q4\r\naliases: [Alpha, Proj-A]\r\n---\r\n# Project Alpha\r\n\r\nLinked to [[Project Beta]] and [[People/Minh]].\r\n',
    );
    await writeFile(
      join(brainDir, '2. Projects/horizontal-rule.md'),
      '---\n\nJust prose between horizontal rules, not YAML.\n\n---\nMore body.\n',
    );
    await writeFile(
      join(brainDir, 'Archive/old-spec.md'),
      '---\ntitle: Old Spec\n---\nSuperseded by [[2. Projects/alpha]].\n',
    );
    await writeFile(
      join(brainDir, '9. Archive/legacy.md'),
      '# Legacy\n\nArchived under numbered folder.\n',
    );

    const rows = await documents(brainDir, 'https://drive.example/dav/spaces/fixture');
    const byPath = new Map(rows.map(r => [r.path, r]));

    // Real nested staged paths (never flat sha256.md) with exact pinned GBrain c7a94f6e slugs.
    const alpha = byPath.get('Brain/2. Projects/alpha.md');
    assert.ok(alpha);
    assert.equal(alpha.file, 'Brain/2. Projects/alpha.md');
    assert.equal(alpha.slug, 'brain/2.-projects/alpha');
    assert.equal(alpha.legacySlug, legacyHashSlug('Brain/2. Projects/alpha.md'));
    assert.equal(alpha.status, 'current');
    // YAML frontmatter MUST stay at byte 0 (never pushed into body!).
    assert.ok(alpha.content.startsWith('---\ntitle: Project Alpha\ntags:\n  - roadmap\n  - q4\naliases: [Alpha, Proj-A]\n---\n\n'));
    assert.match(alpha.content, /Source: \[Brain\/2\. Projects\/alpha\.md\]\(https:\/\/drive\.example\/dav\/spaces\/fixture\/Brain\/2\.%20Projects\/alpha\.md\)\nStatus: current/);
    assert.match(alpha.content, /\[\[Project Beta\]\] and \[\[People\/Minh\]\]/);

    // Horizontal rule prose is NOT misparsed as YAML frontmatter; unindented YAML list items ARE valid.
    const hr = byPath.get('Brain/2. Projects/horizontal-rule.md');
    assert.ok(hr.content.startsWith('Source: [Brain/2. Projects/horizontal-rule.md]'));
    assert.equal(parseYamlFrontmatter('---\n\nJust prose.\n\n---\n').hasFrontmatter, false);
    assert.equal(parseYamlFrontmatter('---\ntitle: Unclosed\n# Body').hasFrontmatter, false);
    const unindentedListFm = parseYamlFrontmatter('---\ntitle: List Note\ntags:\n- alpha\n- beta\n---\nBody\n');
    assert.equal(unindentedListFm.hasFrontmatter, true);
    assert.equal(unindentedListFm.title, 'List Note');

    // Both Archive/ and 9. Archive/ are marked archived.
    assert.equal(byPath.get('Brain/Archive/old-spec.md').status, 'archived');
    assert.match(byPath.get('Brain/Archive/old-spec.md').content, /Status: archived/);
    assert.equal(byPath.get('Brain/9. Archive/legacy.md').status, 'archived');
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G1-A: collision-safe .txt -> .md projection and deterministic slug/frontmatter collision warnings without crashing', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g1a-txt-collisions-')));
  try {
    const brainDir = join(root, 'Drive/Brain');
    await mkdir(brainDir, { recursive: true });

    // Coexisting .md, .txt, and literal .txt.md plus normalized slug + frontmatter collisions.
    await writeFile(join(brainDir, 'note.md'), '---\nid: dup-id\nslug: dup-slug\n---\nMarkdown note.\n');
    await writeFile(join(brainDir, 'note.txt'), '---\nnot-yaml-in-txt: true\n---\nPlain text body with [[Wikilink]].\n');
    await writeFile(join(brainDir, 'note.txt.md'), '# Literal txt.md\n\nShould disambiguate cleanly.\n');
    await writeFile(join(brainDir, 'my note.md'), '---\nid: dup-id\nslug: dup-slug\n---\nSpace version.\n');
    await writeFile(join(brainDir, 'my-note.md'), '# Hyphen version\n');

    const report = {};
    const rows = await documents(brainDir, 'https://drive.example/dav/spaces/fixture', { report });
    assert.equal(rows.length, 5, 'all 5 files must succeed without crashing on collisions');

    const byPath = new Map(rows.map(r => [r.path, r]));
    const mdRow = byPath.get('Brain/note.md');
    const txtRow = byPath.get('Brain/note.txt');
    const txtMdRow = byPath.get('Brain/note.txt.md');

    assert.equal(mdRow.file, 'Brain/note.md');
    assert.equal(mdRow.slug, 'brain/note');
    // .txt projects to collision-safe .txt.md with exact pinned GBrain slug (preserving dot!) and original .txt citation!
    assert.equal(txtRow.file, 'Brain/note.txt.md');
    assert.equal(txtRow.slug, 'brain/note.txt');
    assert.equal(toStagedPath('Brain/note.txt'), 'Brain/note.txt.md');
    assert.equal(deriveSlug('Brain/note.txt.md'), 'brain/note.txt');
    assert.match(txtRow.content, /^Source: \[Brain\/note\.txt\]\(https:\/\/drive\.example\/dav\/spaces\/fixture\/Brain\/note\.txt\)/);
    assert.match(txtRow.content, /Plain text body with \[\[Wikilink\]\]/);
    // Reserved id/slug frontmatter keys are stripped from projected Markdown so GBrain never collides or aborts.
    assert.doesNotMatch(mdRow.content, /^id:/m);
    assert.doesNotMatch(mdRow.content, /^slug:/m);

    // Colliding literal note.txt.md is deterministically disambiguated so neither overwrites the other.
    assert.notEqual(txtMdRow.file, txtRow.file);
    assert.match(txtMdRow.file, /^Brain\/note\.txt\.[0-9a-f]{8}\.md$/);

    // Structured collision warnings recorded without crashing.
    const kinds = new Set(report.warnings.map(w => w.kind));
    assert.ok(kinds.has('staged_path_collision'), 'must detect staged_path_collision');
    assert.ok(kinds.has('normalized_slug_collision'), 'must detect normalized_slug_collision');
    assert.ok(kinds.has('frontmatter_id_collision'), 'must detect frontmatter_id_collision');
    assert.ok(kinds.has('frontmatter_slug_collision'), 'must detect frontmatter_slug_collision');
    assert.ok(report.metrics.collisions >= 4);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G1-A: containment, symlink escape, traversal, NUL and control-char rejection at both read and write time', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g1a-containment-')));
  try {
    const outsideDir = join(root, 'outside');
    const brainDir = join(root, 'Drive/Brain');
    const stageDir = join(root, 'stage');
    await mkdir(outsideDir, { recursive: true });
    await mkdir(brainDir, { recursive: true });
    await mkdir(stageDir, { recursive: true });

    const secretOutside = join(outsideDir, 'secret.md');
    await writeFile(secretOutside, '# Secret outside Drive\n');
    await writeFile(join(brainDir, 'good.md'), '# Good Note\n');

    // Read-time: symlinked file and symlinked subdirectory pointing outside allowed root.
    await symlink(secretOutside, join(brainDir, 'escape-file.md'));
    await symlink(outsideDir, join(brainDir, 'escape-dir'));

    // Read-time: symlinked brain root itself is rejected.
    const symlinkRoot = join(root, 'Drive/BrainLink');
    await symlink(brainDir, symlinkRoot);
    await assert.rejects(documents(symlinkRoot, 'https://drive.example/dav/spaces/fixture'), /real_brain_root_required/);

    const report = {};
    const rows = await documents(brainDir, 'https://drive.example/dav/spaces/fixture', { report });
    assert.deepEqual(rows.map(r => r.path), ['Brain/good.md']);
    assert.equal(report.metrics.skippedSymlink, 2);

    // Path validation helpers reject traversal, NUL, and control chars.
    assert.equal(validateRelativePath('../escape.md'), false);
    assert.equal(validateRelativePath('Brain/../escape.md'), false);
    assert.equal(validateRelativePath('Brain/bad\0name.md'), false);
    assert.equal(validateRelativePath('Brain/ctrl\x07.md'), false);
    assert.equal(validateRelativePath('Brain\\backslash.md'), false);
    assert.throws(() => assertContainedPath(stageDir, join(stageDir, '../escape.md')), /path_escape_rejected/);

    // Write-time containment rejects traversal, NUL, control chars, symlinked parent dirs, and symlinked targets.
    const stageReal = await realpath(stageDir);
    await assert.rejects(writeStagedFileContained(stageReal, '../escape.md', 'bad'), /stage_path_escape_rejected/);
    await assert.rejects(writeStagedFileContained(stageReal, 'Brain/nul\0.md', 'bad'), /stage_path_escape_rejected/);
    await assert.rejects(writeStagedFileContained(stageReal, 'Brain/bell\x07.md', 'bad'), /stage_path_escape_rejected/);

    await symlink(outsideDir, join(stageReal, 'SymlinkedRoot'));
    await assert.rejects(
      writeStagedFileContained(stageReal, 'SymlinkedRoot/nested/evil.md', 'pwn'),
      /stage_path_escape_rejected/,
    );
    assert.equal(existsSync(join(outsideDir, 'nested')), false, 'symlinked parent dir must NEVER create dirs outside stage');

    await mkdir(join(stageReal, 'Brain'), { recursive: true });
    await symlink(secretOutside, join(stageReal, 'Brain/target-link.md'));
    await assert.rejects(
      writeStagedFileContained(stageReal, 'Brain/target-link.md', 'overwrite'),
      /stage_path_escape_rejected/,
    );
    const batch = await mkdtemp(join(root, 'batch-'));
    await assert.rejects(linkStagedFileContained(batch, 'Brain/target-link.md', stageReal, 23));
    assert.equal(existsSync(join(batch, 'Brain/target-link.md')), false);
    await writeStagedFileContained(stageReal, 'Brain/item.md', 'first');
    const linked = await linkStagedFileContained(batch, 'Brain/item.md', stageReal, 5);
    await writeStagedFileContained(stageReal, 'Brain/item.md', 'updated');
    assert.equal(await readFile(linked, 'utf8'), 'first');
    assert.equal(await readFile(secretOutside, 'utf8'), '# Secret outside Drive\n', 'outside target must remain untouched');
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G1-A: skip-and-count oversize files (>2 MiB) and NUL-byte binaries without aborting valid sibling files', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g1a-oversize-')));
  try {
    const brainDir = join(root, 'Drive/Brain');
    await mkdir(brainDir, { recursive: true });

    await writeFile(join(brainDir, 'valid-a.md'), '# Valid A\n\nIndexed cleanly.\n');
    await writeFile(join(brainDir, 'valid-b.txt'), 'Plain text sibling.\n');
    // >2 MiB file (2 MiB + 64 bytes) — previously threw and aborted the entire batch!
    await writeFile(join(brainDir, 'huge.md'), Buffer.alloc(2 * 1024 * 1024 + 64, 0x61));
    // Binary file disguised as .txt with NUL bytes.
    await writeFile(join(brainDir, 'binary.txt'), Buffer.from([0x48, 0x65, 0x00, 0x6c, 0x6f]));

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile);
    const brain = new DriveBrain({
      root: join(root, 'private'),
      brain: brainDir,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_oversize_test',
      pinPath: pinFile,
    });
    await brain.open();
    try {
      const receipt = await brain.index();
      assert.equal(receipt.files, 2, 'valid sibling files must all index cleanly');
      assert.equal(receipt.complete, true);
      assert.equal(receipt.metrics.skippedOversize, 1);
      assert.ok(receipt.skipped.some(item => item.path === 'Brain/huge.md' && item.reason === 'oversize'));
      assert.ok(receipt.skipped.some(item => item.path === 'Brain/binary.txt' && item.reason === 'binary_nul'));
      assert.equal(existsSync(join(root, 'private/import/Brain/valid-a.md')), true);
      assert.equal(existsSync(join(root, 'private/import/Brain/valid-b.txt.md')), true);
      assert.equal(existsSync(join(root, 'private/import/Brain/huge.md')), false);
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G1-A: streaming bounded batches, memory-safe snapshot digest, independent caps, and partial/capped scans NEVER trigger deletion cleanup', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g1a-streaming-')));
  try {
    const brainDir = join(root, 'Drive/Brain');
    await mkdir(brainDir, { recursive: true });
    for (let i = 1; i <= 7; i += 1) {
      await writeFile(join(brainDir, `note-${i}.md`), `# Note ${i}\n\nBody payload ${'x'.repeat(200)} #${i}.\n`);
    }

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile);
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_streaming_test';
    const serviceRoot = join(root, 'private');

    // 1. Full run with batchSize: 2 -> streams 4 bounded batches (2, 2, 2, 1), never buffering bodies in snapshot.
    const brain = new DriveBrain({
      root: serviceRoot,
      brain: brainDir,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      batchSize: 2,
    });
    await brain.open();
    try {
      const snap = await brain.snapshot();
      assert.equal(snap.complete, true);
      assert.equal(snap.entries.length, 7);
      // Verify snapshot holds metadata only — zero document bodies in memory!
      for (const entry of snap.entries) {
        assert.equal('content' in entry, false, 'snapshot entries must never buffer file bodies in RAM');
        assert.match(entry.contentHash, /^[0-9a-f]{64}$/);
      }

      const fullReceipt = await brain.index(snap);
      assert.equal(fullReceipt.complete, true);
      assert.equal(fullReceipt.partial, false);
      assert.equal(fullReceipt.files, 7);
      assert.equal(fullReceipt.native.batches, 4, '7 files with batchSize=2 must execute 4 bounded batches');
      assert.equal(fullReceipt.native.imported, 7);

      const events = (await readFile(stateFile, 'utf8')).trim().split('\n').map(l => JSON.parse(l));
      const importEvents = events.filter(e => e.action === 'import');
      assert.deepEqual(importEvents.map(e => e.imported), [2, 2, 2, 1]);
      for (let i = 1; i <= 7; i += 1) {
        assert.equal(existsSync(join(serviceRoot, `import/Brain/note-${i}.md`)), true);
      }

      // 2. Cap-truncated run (maxFiles: 3): MUST NOT prune staged files 4..7 or mark them retained!
      const cappedReceipt = await brain.index(null, { limits: { maxFiles: 3, batchSize: 2 } });
      assert.equal(cappedReceipt.complete, false);
      assert.equal(cappedReceipt.partial, true);
      assert.equal(cappedReceipt.truncatedReason, 'max_files');
      assert.equal(cappedReceipt.files, 3);
      for (let i = 1; i <= 7; i += 1) {
        assert.equal(
          existsSync(join(serviceRoot, `import/Brain/note-${i}.md`)),
          true,
          `partial scan must NEVER delete previously staged file note-${i}.md`,
        );
      }
      const manifestAfterPartial = await brain.readManifest();
      for (let i = 1; i <= 7; i += 1) {
        assert.equal(
          manifestAfterPartial.entries[`Brain/note-${i}.md`]?.status,
          'active',
          `partial scan must preserve active status for unvisited note-${i}.md`,
        );
      }

      // 3. Independent maxTotalBytes and maxElapsedMs caps truncate cleanly without deleting staged files.
      const bytesSnap = await brain.snapshot({ limits: { maxTotalBytes: 450 } });
      assert.equal(bytesSnap.complete, false);
      assert.equal(bytesSnap.truncatedReason, 'max_total_bytes');
      assert.ok(bytesSnap.entries.length > 0 && bytesSnap.entries.length < 7);

      const { scanDriveEntries } = await import('../src/index.mjs');
      let ticks = 0;
      const elapsedSnap = await scanDriveEntries(
        [{ name: 'Brain', path: brainDir, optional: false, legacySingle: true }],
        'https://drive.example/dav/spaces/fixture',
        {
          driveLinkFn: driveLink,
          limits: { maxElapsedMs: 5 },
          now: () => (ticks += 3),
        },
      );
      assert.equal(elapsedSnap.complete, false);
      assert.equal(elapsedSnap.truncatedReason, 'max_elapsed_ms');
      assert.ok(elapsedSnap.entries.length < 7);
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G1-A: multi-root Drive indexing (Brain, Projects, Inbox, Agents, Workspaces) excludes Atum/, .atum/, dotfiles & binaries while staying backward-compatible', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g1a-multiroots-')));
  try {
    const driveDir = join(root, 'Drive');
    for (const rel of [
      'Brain/Notes',
      'Projects/Roadmap',
      'Inbox',
      'Agents/Luna',
      'Workspaces/ws1',
      'Atum/system',
      '.atum/agents/Luna',
      'Brain/.obsidian',
      'Brain/.git',
      'Brain/node_modules/pkg',
      'Projects/Atum',
    ]) {
      await mkdir(join(driveDir, rel), { recursive: true });
    }

    await writeFile(join(driveDir, 'Brain/Notes/ideas.md'), '# Ideas\n\nSee [[Projects/Roadmap/plan]].\n');
    await writeFile(join(driveDir, 'Projects/Roadmap/plan.mdx'), '---\ntitle: Plan\n---\n# Plan\n');
    await writeFile(join(driveDir, 'Inbox/voice.txt'), 'Quick capture from phone.\n');
    await writeFile(join(driveDir, 'Agents/Luna/memory.md'), '# Luna Notes\n');
    await writeFile(join(driveDir, 'Workspaces/ws1/brief.md'), '# Workspace Brief\n');

    // Excluded items across system folders, dotfiles, temps, drafts, and binaries.
    await writeFile(join(driveDir, 'Atum/system/plugin.md'), '# System Plugin\n');
    await writeFile(join(driveDir, '.atum/agents/Luna/hidden.md'), '# Hidden Agent\n');
    await writeFile(join(driveDir, 'Brain/.obsidian/workspace.md'), '# Obsidian\n');
    await writeFile(join(driveDir, 'Brain/.git/HEAD.md'), '# Git\n');
    await writeFile(join(driveDir, 'Brain/node_modules/pkg/README.md'), '# Pkg\n');
    await writeFile(join(driveDir, 'Projects/Atum/internal.md'), '# Nested Atum dir\n');
    await writeFile(join(driveDir, 'Inbox/temp.tmp'), 'temporary\n');
    await writeFile(join(driveDir, 'Inbox/wip.draft.md'), '# Draft\n');
    await writeFile(join(driveDir, 'Inbox/image.png'), Buffer.from([0x89, 0x50, 0x4e, 0x47]));

    const roots = [
      { name: 'Brain', path: join(driveDir, 'Brain') },
      { name: 'Projects', path: join(driveDir, 'Projects') },
      { name: 'Inbox', path: join(driveDir, 'Inbox') },
      { name: 'Agents', path: join(driveDir, 'Agents') },
      { name: 'Workspaces', path: join(driveDir, 'Workspaces') },
      { name: 'Atum', path: join(driveDir, 'Atum') },
      { name: '.atum', path: join(driveDir, '.atum') },
      { name: 'OptionalMissing', path: join(driveDir, 'OptionalMissing'), optional: true },
    ];

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile);

    // Index root inside Drive must be refused for multi-root config too.
    assert.throws(() => new DriveBrain({
      root: join(driveDir, 'private-inside'),
      roots,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      pinPath: pinFile,
    }), /index_must_be_outside_drive/);

    const brain = new DriveBrain({
      root: join(root, 'private'),
      roots,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_multiroots_test',
      pinPath: pinFile,
    });
    await brain.open();
    try {
      const receipt = await brain.index();
      assert.equal(receipt.files, 5);
      const manifest = await brain.readManifest();
      assert.deepEqual(Object.keys(manifest.entries).sort(), [
        'Agents/Luna/memory.md',
        'Brain/Notes/ideas.md',
        'Inbox/voice.txt',
        'Projects/Roadmap/plan.mdx',
        'Workspaces/ws1/brief.md',
      ]);
      assert.equal(
        manifest.entries['Inbox/voice.txt'].driveLink,
        'https://drive.example/dav/spaces/fixture/Inbox/voice.txt',
      );
      assert.equal(manifest.entries['Inbox/voice.txt'].stagedPath, 'Inbox/voice.txt.md');
      assert.equal(manifest.entries['Agents/Luna/memory.md'].slug, 'agents/luna/memory');
      assert.equal(manifest.entries['Projects/Roadmap/plan.mdx'].slug, 'projects/roadmap/plan');
      assert.equal(manifest.entries['Workspaces/ws1/brief.md'].slug, 'workspaces/ws1/brief');
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G1-A: reconciliation manifest preserves policy-1C retained pages and purge()/purge.mjs resolve both real slugs and legacy sha256 fallback across all roots', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g1a-reconcile-purge-')));
  try {
    const driveDir = join(root, 'Drive');
    await mkdir(join(driveDir, 'Brain'), { recursive: true });
    await mkdir(join(driveDir, 'Projects'), { recursive: true });
    await mkdir(join(driveDir, 'Inbox'), { recursive: true });

    await writeFile(join(driveDir, 'Brain/keep.md'), '# Keep\n');
    await writeFile(join(driveDir, 'Brain/will-remove.md'), '# Removed Later\n');
    await writeFile(join(driveDir, 'Projects/spec.mdx'), '# MDX Spec\n');
    await writeFile(join(driveDir, 'Inbox/capture.txt'), 'Voice transcript.\n');

    const roots = [
      { name: 'Brain', path: join(driveDir, 'Brain') },
      { name: 'Projects', path: join(driveDir, 'Projects') },
      { name: 'Inbox', path: join(driveDir, 'Inbox') },
    ];
    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile);
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_reconcile_test';
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);
    const fakeSourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);

    const brain = new DriveBrain({
      root: serviceRoot,
      roots,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
    });
    await brain.open();
    try {
      await brain.index();

      const firstManifest = await readReconciliationManifest(serviceRoot);
      assert.equal(firstManifest.schema, RECONCILIATION_MANIFEST_SCHEMA);
      assert.equal(firstManifest.entries['Brain/will-remove.md'].legacySlug, legacyHashSlug('Brain/will-remove.md'));
      assert.equal(firstManifest.entries['Brain/will-remove.md'].stagedPath, 'Brain/will-remove.md');
      assert.equal(firstManifest.entries['Brain/will-remove.md'].slug, 'brain/will-remove');
      assert.equal(firstManifest.entries['Brain/will-remove.md'].status, 'active');

      // Remove Brain/will-remove.md from Drive and re-index: manifest MUST preserve it as policy-1C 'retained'!
      await rm(join(driveDir, 'Brain/will-remove.md'));
      await brain.index();
      const afterRemoveManifest = await readReconciliationManifest(serviceRoot);
      assert.equal(afterRemoveManifest.entries['Brain/will-remove.md'].status, 'retained');
      assert.equal(afterRemoveManifest.entries['Brain/will-remove.md'].legacySlug, legacyHashSlug('Brain/will-remove.md'));
      assert.equal(afterRemoveManifest.entries['Brain/will-remove.md'].slug, 'brain/will-remove');
      assert.equal(afterRemoveManifest.entries['Brain/keep.md'].status, 'active');

      // Seed legacy sha256(source) pages into the fake datastore to simulate a pre-G1-A founder account:
      // 1) Brain/legacy-only.md exists ONLY under legacy sha256 hash.
      // 2) Brain/keep.md exists under BOTH new real slug AND legacy sha256 hash.
      const legacyOnlySource = 'Brain/legacy-only.md';
      const legacyOnlyHash = legacyHashSlug(legacyOnlySource);
      const keepLegacyHash = legacyHashSlug('Brain/keep.md');
      const sourcesState = JSON.parse(await readFile(fakeSourcesFile, 'utf8'));
      const driveSource = sourcesState.find(s => s.id === 'drive-brain');
      driveSource.pages[legacyOnlyHash] = {
        relPath: `${legacyOnlyHash}.md`,
        compiled_truth: `# ${legacyOnlySource}\n\nSource: [${legacyOnlySource}](https://drive.example/dav/spaces/fixture/Brain/legacy-only.md)\nStatus: current\n\nLegacy content.\n`,
      };
      driveSource.pages[keepLegacyHash] = {
        relPath: `${keepLegacyHash}.md`,
        compiled_truth: '# Brain/keep.md\n\nSource: [Brain/keep.md](https://drive.example/dav/spaces/fixture/Brain/keep.md)\nStatus: current\n\nLegacy keep.\n',
      };
      driveSource.page_count = Object.keys(driveSource.pages).length;
      await writeFile(fakeSourcesFile, JSON.stringify(sourcesState));

      // Purge legacy-only page via fallback hash resolution.
      const legacyPurge = await brain.purge(legacyOnlySource);
      assert.equal(legacyPurge.deleted, true);
      assert.deepEqual(legacyPurge.purgedSlugs, [legacyOnlyHash]);

      // Purge page that exists under BOTH real slug and legacy hash -> both deleted!
      const bothPurge = await brain.purge('Brain/keep.md');
      assert.equal(bothPurge.deleted, true);
      assert.deepEqual(bothPurge.purgedSlugs, ['brain/keep', keepLegacyHash]);
      assert.equal(existsSync(join(serviceRoot, 'import/Brain/keep.md')), false);
      assert.equal(existsSync(join(driveDir, 'Brain/keep.md')), true, 'purge must never touch Drive files');

      // Purge multi-root .mdx and .txt files via real slug.
      const mdxPurge = await brain.purge('Projects/spec.mdx');
      assert.equal(mdxPurge.deleted, true);
      assert.deepEqual(mdxPurge.purgedSlugs, ['projects/spec']);

      // Reject invalid / traversal / unconfigured-root / unsupported-extension purge paths.
      await assert.rejects(brain.purge('../etc/passwd.md'), /brain_source_path_required/);
      await assert.rejects(brain.purge('UnknownRoot/note.md'), /brain_source_path_required/);
      await assert.rejects(brain.purge('Brain/raw.pdf'), /brain_source_path_required/);
      await assert.rejects(brain.purge('Brain/bad\0.md'), /brain_source_path_required/);
    } finally {
      await brain.close();
    }

    // Exercise purge.mjs CLI entrypoint against Inbox/capture.txt!
    const dsnFile = join(root, 'db.url');
    await writeFile(dsnFile, dsn + '\n', { mode: 0o600 });
    await chmod(dsnFile, 0o600);
    const cfgFile = join(root, 'service.json');
    await writeFile(cfgFile, JSON.stringify({
      root: serviceRoot,
      roots,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrlFile: dsnFile,
    }));
    const stdoutLines = [];
    const stderrLines = [];
    const cliResult = await runPurgeCli(cfgFile, 'Inbox/capture.txt', {
      pinPath: pinFile,
      writeOut: line => stdoutLines.push(line),
      writeErr: line => stderrLines.push(line),
    });
    assert.equal(cliResult.deleted, true);
    assert.deepEqual(cliResult.purgedSlugs, ['inbox/capture.txt']);
    assert.equal(stderrLines.length, 0);
    const parsedOut = JSON.parse(stdoutLines.join(''));
    assert.equal(parsedOut.event, 'drive_brain_purged');
    assert.equal(parsedOut.sourcePath, 'Inbox/capture.txt');
    assert.deepEqual(parsedOut.purgedSlugs, ['inbox/capture.txt']);

    const finalManifest = await readReconciliationManifest(serviceRoot);
    assert.equal(finalManifest.entries['Inbox/capture.txt'].status, 'purged');
    assert.equal(finalManifest.entries['Brain/keep.md'].status, 'purged');
    assert.equal(finalManifest.entries['Brain/will-remove.md'].status, 'retained');
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});


test('G1-A Sol-P1#1: exact pinned GBrain c7a94f6e slug parity for .txt.md, numbered folders with &, dots in stem, and Vietnamese/accented NFD/NFC filenames', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-p1-slugs-')));
  try {
    // Direct unit checks matching pinned GBrain c7a94f6e src/core/sync.ts#slugifyPath verbatim.
    assert.equal(deriveSlug('Inbox/capture.txt.md'), 'inbox/capture.txt');
    assert.equal(deriveSlug('Brain/1. Overview & Current State/intro.md'), 'brain/1.-overview-current-state/intro');
    assert.equal(deriveSlug('Brain/2. Projects/v1.0.0.md'), 'brain/2.-projects/v1.0.0');
    assert.equal(deriveSlug('Brain/Kế hoạch Quý 4/Báo cáo.md'), 'brain/ke-hoach-quy-4/bao-cao');
    assert.equal(deriveSlug('Brain/Đề án.md'), 'brain/đe-an');
    // NFD (macOS) and NFC (Linux/Git) accented paths produce the exact same slug.
    assert.equal(
      deriveSlug('Brain/Kế hoạch.md'.normalize('NFD')),
      deriveSlug('Brain/Kế hoạch.md'.normalize('NFC')),
    );

    const driveDir = join(root, 'Drive');
    await mkdir(join(driveDir, 'Brain/1. Overview & Current State'), { recursive: true });
    await mkdir(join(driveDir, 'Brain/Kế hoạch Quý 4'), { recursive: true });
    await mkdir(join(driveDir, 'Inbox'), { recursive: true });

    await writeFile(join(driveDir, 'Brain/1. Overview & Current State/intro.md'), '# Intro\n');
    await writeFile(join(driveDir, 'Brain/Kế hoạch Quý 4/Báo cáo.md'), '# Báo cáo\n');
    await writeFile(join(driveDir, 'Inbox/capture.txt'), 'Voice note.\n');

    const roots = [
      { name: 'Brain', path: join(driveDir, 'Brain') },
      { name: 'Inbox', path: join(driveDir, 'Inbox') },
    ];
    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile);
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_p1_slugs_test';

    const brain = new DriveBrain({
      root: serviceRoot,
      roots,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
    });
    await brain.open();
    try {
      await brain.index();
      const manifest = await brain.readManifest();
      assert.equal(manifest.entries['Inbox/capture.txt'].slug, 'inbox/capture.txt');
      assert.equal(
        manifest.entries['Brain/1. Overview & Current State/intro.md'].slug,
        'brain/1.-overview-current-state/intro',
      );
      assert.equal(
        manifest.entries['Brain/Kế hoạch Quý 4/Báo cáo.md'].slug,
        'brain/ke-hoach-quy-4/bao-cao',
      );

      // End-to-end purge resolves exact pinned GBrain slugs for all three.
      assert.deepEqual((await brain.purge('Inbox/capture.txt')).purgedSlugs, ['inbox/capture.txt']);
      assert.deepEqual(
        (await brain.purge('Brain/1. Overview & Current State/intro.md')).purgedSlugs,
        ['brain/1.-overview-current-state/intro'],
      );
      assert.deepEqual(
        (await brain.purge('Brain/Kế hoạch Quý 4/Báo cáo.md')).purgedSlugs,
        ['brain/ke-hoach-quy-4/bao-cao'],
      );
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G1-A Sol-P1#2: purging one document NEVER deletes another page via untrusted frontmatter id/slug or normalized-slug collision', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-p1-purge-isolation-')));
  try {
    const brainDir = join(root, 'Drive/Brain');
    await mkdir(brainDir, { recursive: true });

    await writeFile(join(brainDir, 'victim.md'), '---\ntitle: Victim\n---\nImportant victim page.\n');
    await writeFile(
      join(brainDir, 'attacker.md'),
      '---\ntitle: Attacker\nslug: brain/victim\nid: brain/victim\n---\nTries to alias victim.\n',
    );
    // Two distinct files colliding on the same normalized slug `brain/my-note`.
    await writeFile(join(brainDir, 'my note.md'), '# Space Note\n');
    await writeFile(join(brainDir, 'my-note.md'), '# Hyphen Note\n');

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile);
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_p1_purge_iso';
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);
    const fakeSourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);

    const brain = new DriveBrain({
      root: serviceRoot,
      brain: brainDir,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
    });
    await brain.open();
    try {
      const receipt = await brain.index();
      assert.equal(receipt.files, 4);

      // 1. Manifest must NEVER persist untrusted frontmatter id/slug as purge targets.
      const manifest = await brain.readManifest();
      assert.equal('frontmatterId' in manifest.entries['Brain/attacker.md'], false);
      assert.equal('frontmatterSlug' in manifest.entries['Brain/attacker.md'], false);

      // 2. Purging attacker.md deletes ONLY brain/attacker and leaves brain/victim completely untouched!
      const attackPurge = await brain.purge('Brain/attacker.md');
      assert.equal(attackPurge.deleted, true);
      assert.deepEqual(attackPurge.purgedSlugs, ['brain/attacker']);
      const sourcesAfterAttack = JSON.parse(await readFile(fakeSourcesFile, 'utf8'));
      const driveSource = sourcesAfterAttack.find(s => s.id === 'drive-brain');
      assert.ok('brain/victim' in driveSource.pages, 'victim page MUST survive attacker purge');

      // 3. Normalized-slug collision: `Brain/my-note.md` currently owns `brain/my-note`.
      // Purging `Brain/my note.md` MUST inspect ownership and REFUSE to delete `Brain/my-note.md`'s page!
      const collisionPurge = await brain.purge('Brain/my note.md');
      assert.equal(collisionPurge.deleted, false);
      assert.equal(collisionPurge.results['brain/my-note'].ownerMismatch, true);
      assert.equal(collisionPurge.results['brain/my-note'].owner, 'Brain/my-note.md');
      const sourcesAfterCollision = JSON.parse(await readFile(fakeSourcesFile, 'utf8'));
      const driveSourceAfter = sourcesAfterCollision.find(s => s.id === 'drive-brain');
      assert.ok('brain/my-note' in driveSourceAfter.pages, 'colliding sibling page MUST NOT be deleted');
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G1-A Sol-P1#3: symlinked <root>/import staging root is rejected BEFORE chmod/writes in index() AND BEFORE realpath/unlink in purge()', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-p1-stage-symlink-')));
  try {
    const brainDir = join(root, 'Drive/Brain');
    const outsideDir = join(root, 'outside-stage');
    const serviceRoot = join(root, 'private');
    await mkdir(brainDir, { recursive: true });
    await mkdir(join(outsideDir, 'Brain'), { recursive: true });
    await mkdir(serviceRoot, { recursive: true });

    await writeFile(join(brainDir, 'note.md'), '# Note\n');
    const outsideTarget = join(outsideDir, 'Brain/note.md');
    await writeFile(outsideTarget, 'DO NOT DELETE OR OVERWRITE\n');
    await chmod(outsideDir, 0o755);

    // Pre-plant a symlink at <serviceRoot>/import pointing outside <serviceRoot>.
    await symlink(outsideDir, join(serviceRoot, 'import'));

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile);
    const brain = new DriveBrain({
      root: serviceRoot,
      brain: brainDir,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_p1_symlink_stage',
      pinPath: pinFile,
    });
    await brain.open();
    try {
      // 1. index() MUST reject symlinked import root BEFORE chmod or writing anything!
      await assert.rejects(brain.index(), /stage_path_escape_rejected/);
      assert.equal((await stat(outsideDir)).mode & 0o777, 0o755, 'index() must NOT chmod symlink target');
      assert.equal(await readFile(outsideTarget, 'utf8'), 'DO NOT DELETE OR OVERWRITE\n');

      // 2. purge() MUST reject symlinked import root BEFORE realpath or unlink!
      await assert.rejects(brain.purge('Brain/note.md'), /stage_path_escape_rejected/);
      assert.equal(existsSync(outsideTarget), true, 'purge() must NEVER unlink files through symlinked import root');
      assert.equal(await readFile(outsideTarget, 'utf8'), 'DO NOT DELETE OR OVERWRITE\n');
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G1-A Sol-P1#4: partial single-batch runs import ONLY the partial batch via ephemeral dir and NEVER advance completed receipt digest', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-p1-partial-batch-')));
  try {
    const brainDir = join(root, 'Drive/Brain');
    await mkdir(brainDir, { recursive: true });
    for (let i = 1; i <= 7; i += 1) {
      await writeFile(join(brainDir, `doc-${i}.md`), `# Doc ${i}\n\nPayload ${i}.\n`);
    }

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile);
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_p1_partial_batch';

    const brain = new DriveBrain({
      root: serviceRoot,
      brain: brainDir,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      batchSize: 100,
    });
    await brain.open();
    try {
      // 1. Full index puts all 7 files in <root>/import.
      const fullReceipt = await brain.index();
      assert.equal(fullReceipt.complete, true);
      assert.equal(fullReceipt.files, 7);
      assert.equal(typeof fullReceipt.digest, 'string');

      // 2. Partial single-batch run (maxFiles: 3, batchSize: 100) while 7 files sit in <root>/import:
      // MUST import ONLY 3 files via ephemeral batch dir (never full <root>/import!)
      // AND MUST NOT write completed digest so next poll resumes cleanly.
      const partialReceipt = await brain.index(null, { limits: { maxFiles: 3, batchSize: 100 } });
      assert.equal(partialReceipt.complete, false);
      assert.equal(partialReceipt.partial, true);
      assert.equal(partialReceipt.digest, null, 'partial run must NEVER write a completed digest');
      assert.equal(partialReceipt.lastCompleteDigest, fullReceipt.digest);
      assert.equal(partialReceipt.files, 3);

      const events = (await readFile(stateFile, 'utf8')).trim().split('\n').map(l => JSON.parse(l));
      const importEvents = events.filter(e => e.action === 'import');
      const partialImport = importEvents[importEvents.length - 1];
      assert.equal(partialImport.imported, 3, 'partial single-batch import MUST NOT exceed cap by importing full <root>/import');
      assert.notEqual(partialImport.stageDir, join(serviceRoot, 'import'), 'partial import MUST use ephemeral batch dir');

      // Next poll MUST see changed === true so unindexed tail is immediately resumed!
      const nextFullSnap = await brain.snapshot();
      assert.equal(await brain.changed(nextFullSnap), true, 'next poll after partial run MUST resume');

      // 3. Mid-index maxElapsedMs truncation on a FULL snapshot MUST NOT write the full snapshot digest!
      let clock = 0;
      const truncatedReceipt = await brain.index(nextFullSnap, {
        limits: { maxElapsedMs: 5, batchSize: 100 },
        now: () => (clock += 3),
      });
      assert.equal(truncatedReceipt.complete, false);
      assert.equal(truncatedReceipt.partial, true);
      assert.equal(truncatedReceipt.truncatedReason, 'max_elapsed_ms');
      assert.equal(truncatedReceipt.digest, null, 'mid-index truncation must NEVER commit full snapshot digest');
      assert.ok(truncatedReceipt.files < 7);
      assert.equal(await brain.changed(nextFullSnap), true, 'unindexed tail MUST be retried on next poll');

      // Recovery poll finishes remaining tail cleanly, clears resume cursor, and commits full corpus digest.
      const recoveredReceipt = await brain.index(nextFullSnap);
      assert.equal(recoveredReceipt.complete, true);
      assert.equal(recoveredReceipt.resumeAfterPath, null);
      assert.equal(recoveredReceipt.digest, fullReceipt.digest);
      const freshFullSnap = await brain.snapshot();
      assert.equal(freshFullSnap.digest, fullReceipt.digest);
      assert.equal(await brain.changed(freshFullSnap), false);
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G1-A Sol-P1#5: missing non-optional root and unreadable subdirectory force complete=false and NEVER trigger cleanup or retained transitions', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-p1-incomplete-roots-')));
  const lockedSubdir = join(root, 'Drive/Brain/Locked');
  try {
    const driveDir = join(root, 'Drive');
    const brainDir = join(driveDir, 'Brain');
    const projectsDir = join(driveDir, 'Projects');
    await mkdir(lockedSubdir, { recursive: true });
    await mkdir(projectsDir, { recursive: true });

    await writeFile(join(brainDir, 'open.md'), '# Open\n');
    await writeFile(join(lockedSubdir, 'locked-note.md'), '# Inside Locked\n');
    await writeFile(join(projectsDir, 'roadmap.md'), '# Roadmap\n');

    const roots = [
      { name: 'Brain', path: brainDir },
      { name: 'Projects', path: projectsDir },
    ];
    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile);
    const serviceRoot = join(root, 'private');

    const brain = new DriveBrain({
      root: serviceRoot,
      roots,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_p1_incomplete_roots',
      pinPath: pinFile,
    });
    await brain.open();
    try {
      // Initial complete index of all 3 files.
      const initial = await brain.index();
      assert.equal(initial.complete, true);
      assert.equal(initial.files, 3);

      // 1. Make Projects (non-optional root) disappear temporarily!
      await rm(projectsDir, { recursive: true, force: true });
      const missingRootReceipt = await brain.index();
      assert.equal(missingRootReceipt.complete, false, 'missing non-optional root MUST force complete=false');
      assert.equal(missingRootReceipt.truncatedReason, 'missing_root');
      assert.equal(missingRootReceipt.digest, null);
      assert.equal(
        existsSync(join(serviceRoot, 'import/Projects/roadmap.md')),
        true,
        'missing non-optional root MUST NOT prune staged files',
      );
      const manifestAfterMissing = await brain.readManifest();
      assert.equal(
        manifestAfterMissing.entries['Projects/roadmap.md'].status,
        'active',
        'missing non-optional root MUST NOT mark unvisited entries retained',
      );

      // Restore Projects root.
      await mkdir(projectsDir, { recursive: true });
      await writeFile(join(projectsDir, 'roadmap.md'), '# Roadmap\n');

      // 2. Make Brain/Locked unreadable (chmod 0o000) when not running as root.
      if (process.getuid?.() !== 0) {
        await chmod(lockedSubdir, 0o000);
        const unreadableReceipt = await brain.index();
        assert.equal(unreadableReceipt.complete, false, 'unreadable subdirectory MUST force complete=false');
        assert.equal(unreadableReceipt.truncatedReason, 'unreadable_entry');
        assert.equal(unreadableReceipt.digest, null);
        assert.equal(
          existsSync(join(serviceRoot, 'import/Brain/Locked/locked-note.md')),
          true,
          'unreadable subdirectory MUST NOT prune staged files',
        );
        const manifestAfterUnreadable = await brain.readManifest();
        assert.equal(
          manifestAfterUnreadable.entries['Brain/Locked/locked-note.md'].status,
          'active',
          'unreadable subdirectory MUST NOT mark unvisited entries retained',
        );
        await chmod(lockedSubdir, 0o700);
      }
    } finally {
      await chmod(lockedSubdir, 0o700).catch(() => {});
      await brain.close();
    }
  } finally {
    await chmod(lockedSubdir, 0o700).catch(() => {});
    await rm(root, { recursive: true, force: true });
  }
});

test('G1-A Sol-P1#6: quoted YAML frontmatter keys stay at byte 0 and mismatched frontmatter slug/id are stripped so startup import never aborts', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-p1-quoted-fm-')));
  try {
    const brainDir = join(root, 'Drive/Brain');
    await mkdir(brainDir, { recursive: true });

    const noteContent = [
      '---',
      '"title": "Quoted Launch Plan"',
      "'custom-key': preserved-value",
      '"slug": "completely/wrong/slug"',
      "'id': 'conflicting-id'",
      'tags:',
      '  - launch',
      '---',
      '# Quoted Launch Plan',
      '',
      'Links to [[Roadmap]].',
      '',
    ].join('\n');
    await writeFile(join(brainDir, 'launch.md'), noteContent);

    const parsed = parseYamlFrontmatter(noteContent);
    assert.equal(parsed.hasFrontmatter, true);
    assert.equal(parsed.title, 'Quoted Launch Plan');
    assert.equal(parsed.slug, 'completely/wrong/slug');
    assert.equal(parsed.id, 'conflicting-id');
    assert.deepEqual(parsed.strippedKeys, ['slug', 'id']);
    assert.match(parsed.sanitizedFrontmatter, /"title": "Quoted Launch Plan"/);
    assert.match(parsed.sanitizedFrontmatter, /'custom-key': preserved-value/);
    assert.doesNotMatch(parsed.sanitizedFrontmatter, /slug/);
    assert.doesNotMatch(parsed.sanitizedFrontmatter, /conflicting-id/);

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile);
    const serviceRoot = join(root, 'private');
    const brain = new DriveBrain({
      root: serviceRoot,
      brain: brainDir,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_p1_quoted_fm',
      pinPath: pinFile,
    });
    await brain.open();
    try {
      // Fake GBrain simulates pinned GBrain import-file.ts refusal on mismatched frontmatter slug.
      // Because projection strips reserved slug/id while preserving quoted keys, startup import succeeds!
      const receipt = await brain.index();
      assert.equal(receipt.complete, true);
      assert.equal(receipt.files, 1);
      assert.equal(receipt.native.errors, 0);

      const staged = await readFile(join(serviceRoot, 'import/Brain/launch.md'), 'utf8');
      assert.ok(staged.startsWith('---\n"title": "Quoted Launch Plan"\n\'custom-key\': preserved-value\ntags:\n  - launch\n---\n\n'));
      assert.doesNotMatch(staged, /completely\/wrong\/slug/);
      assert.doesNotMatch(staged, /conflicting-id/);
      assert.match(staged, /Source: \[Brain\/launch\.md\]/);
      assert.match(staged, /\[\[Roadmap\]\]/);
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});


test('G1-A Sol-R2-P1#1: purge parses parentheses/brackets in filenames and fails CLOSED on failed get_page or missing Source citation', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-r2-p1-purge-closed-')));
  try {
    const brainDir = join(root, 'Drive/Brain');
    await mkdir(brainDir, { recursive: true });
    await writeFile(join(brainDir, 'Budget (2026).md'), '# Budget (2026)\n\nQ4 figures.\n');
    await writeFile(join(brainDir, 'Spec [v2] (Final).md'), '# Spec [v2] (Final)\n\nApproved.\n');
    await writeFile(join(brainDir, 'no-citation.md'), '# No Citation\n');
    await writeFile(join(brainDir, 'db-error.md'), '# DB Error\n');

    const stateFile = join(root, 'events.jsonl');
    const failGetPageFile = join(root, 'fail-get-page.txt');
    await writeFile(failGetPageFile, '0\n');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile, { failGetPageFile });
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_r2_p1_purge_closed';
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);
    const fakeSourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);

    const brain = new DriveBrain({
      root: serviceRoot,
      brain: brainDir,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
    });
    await brain.open();
    try {
      await brain.index();

      // 1. Filenames with parentheses AND brackets parse ownership cleanly and purge succeeds!
      const budgetPurge = await brain.purge('Brain/Budget (2026).md');
      assert.equal(budgetPurge.deleted, true);
      assert.deepEqual(budgetPurge.purgedSlugs, ['brain/budget-2026']);

      const specPurge = await brain.purge('Brain/Spec [v2] (Final).md');
      assert.equal(specPurge.deleted, true);
      assert.deepEqual(specPurge.purgedSlugs, ['brain/spec-v2-final']);

      // 2. Tamper page in fake datastore to strip its Source: citation -> purge MUST fail CLOSED!
      const sourcesBefore = JSON.parse(await readFile(fakeSourcesFile, 'utf8'));
      const driveSrc = sourcesBefore.find(s => s.id === 'drive-brain');
      driveSrc.pages['brain/no-citation'].compiled_truth = '# Orphan Page Without Citation\n';
      await writeFile(fakeSourcesFile, JSON.stringify(sourcesBefore));

      const missingCitPurge = await brain.purge('Brain/no-citation.md');
      assert.equal(missingCitPurge.deleted, false);
      assert.equal(missingCitPurge.refused, true);
      assert.equal(missingCitPurge.results['brain/no-citation'].reason, 'missing_citation');
      assert.equal(existsSync(join(serviceRoot, 'import/Brain/no-citation.md')), true, 'refused purge must not unlink staged file');
      const sourcesAfterMissing = JSON.parse(await readFile(fakeSourcesFile, 'utf8'));
      assert.ok('brain/no-citation' in sourcesAfterMissing.find(s => s.id === 'drive-brain').pages, 'page without citation must NOT be deleted');

      // 3. Simulate get_page failing with DB error -> purge MUST fail CLOSED (throw native_purge_failed, NEVER call delete_page)!
      await writeFile(failGetPageFile, '1\n');
      await assert.rejects(brain.purge('Brain/db-error.md'), /native_purge_failed/);
      const events = (await readFile(stateFile, 'utf8')).trim().split('\n').map(l => JSON.parse(l));
      const deletedDbError = events.filter(e => e.action === 'delete_page' && e.payload?.slug === 'brain/db-error');
      assert.equal(deletedDbError.length, 0, 'delete_page MUST NEVER be called when get_page fails');
      const sourcesAfterErr = JSON.parse(await readFile(fakeSourcesFile, 'utf8'));
      assert.ok('brain/db-error' in sourcesAfterErr.find(s => s.id === 'drive-brain').pages, 'page must survive failed get_page');
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G1-A Sol-R2-P1#2: capped polls (maxFiles: 2) over 5 files advance via resumeAfterPath cursor and index all 5 files across 3 consecutive polls', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-r2-p1-resume-cursor-')));
  try {
    const brainDir = join(root, 'Drive/Brain');
    await mkdir(join(brainDir, 'a'), { recursive: true });
    // Include nested folder `a/1.md` alongside `a-b.md` to also prove segment-order cursor safety.
    const relFiles = ['a/1.md', 'a-b.md', 'doc-3.md', 'doc-4.md', 'doc-5.md'];
    for (const rel of relFiles) {
      await writeFile(join(brainDir, rel), `# ${rel}\n\nContent for ${rel}.\n`);
    }

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile);
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_r2_p1_cursor';
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);
    const fakeSourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);

    const brain = new DriveBrain({
      root: serviceRoot,
      brain: brainDir,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      maxFiles: 2,
    });
    await brain.open();
    try {
      // Poll 1: indexes first 2 files (`Brain/a/1.md`, `Brain/a-b.md`).
      const snap1 = await brain.snapshot();
      assert.equal(await brain.changed(snap1), true);
      const r1 = await brain.index(snap1);
      assert.equal(r1.complete, false);
      assert.equal(r1.digest, null);
      assert.equal(r1.files, 2);
      assert.equal(r1.resumeAfterPath, 'Brain/a-b.md');

      // Poll 2: advances past `Brain/a-b.md` and indexes next 2 files (`Brain/doc-3.md`, `Brain/doc-4.md`).
      const snap2 = await brain.snapshot();
      assert.equal(await brain.changed(snap2), true);
      assert.deepEqual(snap2.entries.map(e => e.source), ['Brain/doc-3.md', 'Brain/doc-4.md']);
      const r2 = await brain.index(snap2);
      assert.equal(r2.complete, false);
      assert.equal(r2.digest, null);
      assert.equal(r2.files, 2);
      assert.equal(r2.resumeAfterPath, 'Brain/doc-4.md');

      // Poll 3: advances past `Brain/doc-4.md`, indexes tail (`Brain/doc-5.md`), clears cursor, commits complete digest!
      const snap3 = await brain.snapshot();
      assert.equal(await brain.changed(snap3), true);
      assert.deepEqual(snap3.entries.map(e => e.source), ['Brain/doc-5.md']);
      const r3 = await brain.index(snap3);
      assert.equal(r3.complete, true);
      assert.equal(r3.partial, false);
      assert.equal(r3.resumeAfterPath, null);
      assert.equal(r3.files, 1);
      assert.equal(typeof r3.digest, 'string');

      // Verify ALL 5 files were indexed into GBrain, staged on disk, and active in the manifest!
      const manifest = await brain.readManifest();
      assert.deepEqual(Object.keys(manifest.entries).sort(), [
        'Brain/a-b.md',
        'Brain/a/1.md',
        'Brain/doc-3.md',
        'Brain/doc-4.md',
        'Brain/doc-5.md',
      ]);
      for (const entry of Object.values(manifest.entries)) {
        assert.equal(entry.status, 'active');
        assert.equal(existsSync(join(serviceRoot, 'import', entry.stagedPath)), true);
      }
      const sourcesState = JSON.parse(await readFile(fakeSourcesFile, 'utf8'));
      const driveSrc = sourcesState.find(s => s.id === 'drive-brain');
      assert.equal(driveSrc.page_count, 5, 'all 5 files must be indexed across 3 consecutive capped polls');

      // Uncapped full snapshot produces the exact same digest as completed Poll 3!
      const uncappedSnap = await brain.snapshot({ limits: { maxFiles: 100 }, resumeAfterPath: null });
      assert.equal(r3.digest, uncappedSnap.digest);
      assert.equal(await brain.changed(uncappedSnap), false);
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G1-A Sol-R2-P1#3: missing legacy single-root brain directory does NOT throw ENOENT or crash runDriveBrainService and does NOT prune staged files', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-r2-p1-legacy-enoent-')));
  try {
    const folder = join(root, 'Drive/Brain');
    await mkdir(folder, { recursive: true });
    await writeFile(join(folder, 'keep.md'), '# Keep\n\nMust survive temporary ENOENT.\n');

    const serviceRoot = join(root, 'private');
    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile);
    const bootstrapFile = join(root, 'bootstrap.token');
    await writeFile(bootstrapFile, 'z'.repeat(64) + '\n', { mode: 0o600 });

    const abort = new AbortController();
    const logs = [];

    const { healthUrl, servicePromise, assertRunning } = await startServiceWithHealth({
      root: serviceRoot,
      brain: folder,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_r2_p1_legacy_enoent',
      publicUrl: 'https://00000000-0000-4000-8000-000000000001.brain.example',
      bootstrapTokenFile: bootstrapFile,
      pollIntervalMs: 80,
    }, { signal: abort.signal, pinPath: pinFile, logError: line => logs.push(line) });

    let legacyServiceFailed = false;
    try {
      // Wait for initial healthy 200.
      let healthy = false;
      for (let i = 0; i < 60; i += 1) {
        assertRunning();
        try {
          const res = await fetch(healthUrl('/healthz'), { signal: AbortSignal.timeout(500) });
          if (res.status === 200) {
            healthy = true;
            break;
          }
        } catch {
          // booting
        }
        await new Promise(r => setTimeout(r, 80));
      }
      assertRunning();
      assert.equal(healthy, true);
      assert.equal(existsSync(join(serviceRoot, 'import/Brain/keep.md')), true);

      // Remove the legacy single-root Brain directory temporarily.
      await rm(folder, { recursive: true, force: true });

      // Wait through multiple polls: service MUST stay alive (no ENOENT crash!) and MUST NOT prune staged files.
      let sawMissingRootReceipt = false;
      for (let i = 0; i < 40; i += 1) {
        assertRunning();
        await new Promise(r => setTimeout(r, 80));
        const status = JSON.parse(await readFile(join(serviceRoot, 'index-status.json'), 'utf8'));
        if (status.complete === false && status.truncatedReason === 'missing_root') {
          sawMissingRootReceipt = true;
          break;
        }
      }
      assert.equal(sawMissingRootReceipt, true, 'poller must record incomplete missing_root receipt instead of crashing');
      assert.equal(existsSync(join(serviceRoot, 'import/Brain/keep.md')), true, 'missing legacy root must NEVER prune staged files');

      // Restore Brain directory with a new file -> poller automatically recovers to healthy 200!
      await mkdir(folder, { recursive: true });
      await writeFile(join(folder, 'keep.md'), '# Keep\n\nMust survive temporary ENOENT.\n');
      await writeFile(join(folder, 'back.md'), '# Back Online\n');

      let recovered = false;
      for (let i = 0; i < 60; i += 1) {
        assertRunning();
        await new Promise(r => setTimeout(r, 80));
        const res = await fetch(healthUrl('/healthz'), { signal: AbortSignal.timeout(500) });
        const status = JSON.parse(await readFile(join(serviceRoot, 'index-status.json'), 'utf8'));
        if (res.status === 200 && status.complete === true && status.files === 2) {
          recovered = true;
          break;
        }
      }
      assert.equal(recovered, true, 'poller must recover automatically once legacy Brain root returns');
      assert.equal(logs.filter(l => l.includes('drive_brain_service_failed')).length, 0);
    } catch (error) {
      legacyServiceFailed = true;
      throw error;
    } finally {
      abort.abort();
      if (legacyServiceFailed) {
        await servicePromise.catch(() => {});
      } else {
        await servicePromise;
      }
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G1-A Sol-R2-P1#4: uppercase .MD and .MDX stage with lowercase .md/.mdx while preserving exact original casing in Source citation', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-r2-p1-uppercase-ext-')));
  try {
    const brainDir = join(root, 'Drive/Brain');
    await mkdir(join(brainDir, 'Notes'), { recursive: true });
    await writeFile(join(brainDir, 'Notes/README.MD'), '---\ntitle: Readme\n---\n# Uppercase MD\n');
    await writeFile(join(brainDir, 'Notes/Guide.MDX'), '# Uppercase MDX\n');

    assert.equal(toStagedPath('Brain/Notes/README.MD'), 'Brain/Notes/README.md');
    assert.equal(toStagedPath('Brain/Notes/Guide.MDX'), 'Brain/Notes/Guide.mdx');
    assert.equal(toStagedPath('Brain/Notes/Log.TXT'), 'Brain/Notes/Log.TXT.md');

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile);
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_r2_p1_upper_ext';
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);
    const fakeSourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);

    const brain = new DriveBrain({
      root: serviceRoot,
      brain: brainDir,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
    });
    await brain.open();
    try {
      const receipt = await brain.index();
      assert.equal(receipt.complete, true);
      assert.equal(receipt.files, 2);

      // Strict lowercase fake GBrain MUST import both files (verifying staged extensions are lowercase .md/.mdx!).
      const sourcesState = JSON.parse(await readFile(fakeSourcesFile, 'utf8'));
      const driveSrc = sourcesState.find(s => s.id === 'drive-brain');
      assert.equal(driveSrc.page_count, 2);
      assert.ok('brain/notes/readme' in driveSrc.pages);
      assert.ok('brain/notes/guide' in driveSrc.pages);

      // Verify exact original uppercase casing is preserved in Source: citation and manifest!
      const stagedReadme = await readFile(join(serviceRoot, 'import/Brain/Notes/README.md'), 'utf8');
      assert.match(stagedReadme, /Source: \[Brain\/Notes\/README\.MD\]\(https:\/\/drive\.example\/dav\/spaces\/fixture\/Brain\/Notes\/README\.MD\)/);
      const stagedGuide = await readFile(join(serviceRoot, 'import/Brain/Notes/Guide.mdx'), 'utf8');
      assert.match(stagedGuide, /Source: \[Brain\/Notes\/Guide\.MDX\]\(https:\/\/drive\.example\/dav\/spaces\/fixture\/Brain\/Notes\/Guide\.MDX\)/);

      const manifest = await brain.readManifest();
      assert.equal(manifest.entries['Brain/Notes/README.MD'].stagedPath, 'Brain/Notes/README.md');
      assert.equal(manifest.entries['Brain/Notes/Guide.MDX'].stagedPath, 'Brain/Notes/Guide.mdx');

      // Purge works with original uppercase sourcePath!
      assert.deepEqual((await brain.purge('Brain/Notes/README.MD')).purgedSlugs, ['brain/notes/readme']);
      assert.deepEqual((await brain.purge('Brain/Notes/Guide.MDX')).purgedSlugs, ['brain/notes/guide']);
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G1-A Sol-R3-P1#1/#2/#3: capped polls disambiguate cross-poll collisions, keep /healthz ready after first complete cycle, and exclude removed files from completed digest', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-r3-capped-')));
  try {
    const brainDir = join(root, 'Drive/Brain');
    await mkdir(brainDir, { recursive: true });
    await writeFile(join(brainDir, 'Alpha.TXT'), 'Plain alpha text\n');
    await writeFile(join(brainDir, 'Alpha.TXT.MD'), '# Alpha Markdown\n');
    await writeFile(join(brainDir, 'Beta.md'), '# Beta\n');

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile);
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_r3_capped';
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);
    const fakeSourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);

    const brain = new DriveBrain({
      root: serviceRoot,
      brain: brainDir,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      maxFiles: 1,
      batchSize: 1,
    });
    await brain.open();
    try {
      // Cycle 1: 3 capped polls (maxFiles: 1) over Alpha.TXT, Alpha.TXT.MD, Beta.md.
      const p1 = await brain.index();
      assert.equal(p1.complete, false);
      assert.equal(await brain.hasMatchingReceipt(), false, 'initial partial poll must stay unready');

      const p2 = await brain.index();
      assert.equal(p2.complete, false);
      assert.equal(await brain.hasMatchingReceipt(), false, 'second initial partial poll must stay unready');

      const p3 = await brain.index();
      assert.equal(p3.complete, true);
      assert.equal(await brain.hasMatchingReceipt(), true, 'completed cycle must be ready');

      // P1#1: Alpha.TXT and Alpha.TXT.MD MUST NOT overwrite each other across polls!
      const manifest1 = await brain.readManifest();
      assert.notEqual(
        manifest1.entries['Brain/Alpha.TXT'].stagedPath.toLowerCase(),
        manifest1.entries['Brain/Alpha.TXT.MD'].stagedPath.toLowerCase(),
        'cross-poll colliding files must get distinct staged paths',
      );
      const sources1 = JSON.parse(await readFile(fakeSourcesFile, 'utf8')).find(s => s.id === 'drive-brain');
      assert.equal(sources1.page_count, 3, 'all 3 pages must exist in GBrain without overwrite');

      // P1#2: Next refresh poll on capped corpus keeps hasMatchingReceipt() === true (no /healthz 503 flap!).
      await rm(join(brainDir, 'Beta.md'));
      const r1 = await brain.index();
      assert.equal(r1.complete, false);
      assert.equal(await brain.hasMatchingReceipt(), true, 'readiness must NOT drop to 503 during subsequent capped refresh');

      const r2 = await brain.index();
      assert.equal(r2.complete, true);
      assert.equal(await brain.hasMatchingReceipt(), true);

      // P1#3: Beta.md removed between cycles -> marked retained (Policy 1C), pruned from import/, and excluded from completed digest!
      const manifest2 = await brain.readManifest();
      assert.equal(manifest2.entries['Brain/Beta.md'].status, 'retained');
      assert.equal(existsSync(join(serviceRoot, 'import/Brain/Beta.md')), false);

      // Completed resumed digest MUST match a fresh uncapped scan over the current 2-file Drive corpus.
      const freshUncapped = await brain.snapshot({ limits: { maxFiles: 100 }, resumeAfterPath: null });
      assert.equal(r2.digest, freshUncapped.digest, 'completed resumed cycle digest must match fresh uncapped scan');
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G1-A Sol-R3-P1#4: purge fails closed if ANY candidate slug ownership lookup errors even after another slug deletes', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-r3-purge-partial-err-')));
  try {
    const brainDir = join(root, 'Drive/Brain');
    await mkdir(brainDir, { recursive: true });
    await writeFile(join(brainDir, 'note.md'), '# Note\n\nBody.\n');

    const stateFile = join(root, 'events.jsonl');
    const failGetPageFile = join(root, 'fail-get-page.txt');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile, { failGetPageFile });
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_r3_purge_err';

    const brain = new DriveBrain({
      root: serviceRoot,
      brain: brainDir,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
    });
    await brain.open();
    try {
      await brain.index();
      const manifestBefore = await brain.readManifest();
      const legacySlug = manifestBefore.entries['Brain/note.md'].legacySlug;
      // Real slug 'brain/note' succeeds and deletes, while legacy hash slug get_page fails!
      await writeFile(failGetPageFile, legacySlug);
      await assert.rejects(brain.purge('Brain/note.md'), /native_purge_failed/);
      // Manifest MUST NOT be marked purged and staged copy MUST remain intact until full purge succeeds.
      const manifest = await brain.readManifest();
      assert.equal(manifest.entries['Brain/note.md'].status, 'active');
      assert.equal(existsSync(join(serviceRoot, 'import/Brain/note.md')), true);
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('Batch 4C S2: index sweeps crash-orphaned .import-batch-* directories without following symlinks', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-orphan-batch-')));
  try {
    const brainDir = join(root, 'Drive/Brain');
    const outsideDir = join(root, 'outside');
    await mkdir(brainDir, { recursive: true });
    await mkdir(outsideDir, { recursive: true });
    await writeFile(join(brainDir, 'note.md'), '# Note\n\nBody.\n');
    await writeFile(join(outsideDir, 'keep.txt'), 'do not delete');

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createFakeGbrain(root, stateFile);
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_orphan_batch';

    const orphanBatch = join(serviceRoot, '.import-batch-999999-0');
    await mkdir(orphanBatch, { recursive: true });
    await writeFile(join(orphanBatch, 'stale.md'), 'orphan');
    const symlinkBatch = join(serviceRoot, '.import-batch-999999-link');
    await symlink(outsideDir, symlinkBatch);

    const brain = new DriveBrain({
      root: serviceRoot,
      brain: brainDir,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
    });
    await brain.open();
    try {
      const receipt = await brain.index();
      assert.equal(receipt.complete, true);
      assert.equal(existsSync(orphanBatch), false, 'crash-orphaned .import-batch-* directory must be removed');
      assert.equal(existsSync(join(outsideDir, 'keep.txt')), true, 'symlinked .import-batch-* target must never be traversed or deleted');
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('REQ-S2-WORK-BRAIN-GOOGLE-UNRELIABLE-01 Track 1B: parseYamlFrontmatter strictly rejects malformed YAML (including live Wishlist.md reproducer) and preserves 100% of content below citationHeader', () => {
  // Exact live production failure from atum-executor (Wishlist.md / Anka studio for corporate idea.md):
  // indented mapping entries after a non-empty inline scalar (`type: idea`).
  const wishlistRaw = [
    '---',
    'type: idea',
    "    created: '2024-05-22'",
    "    updated: '2024-05-22'",
    '    tags: []',
    '---',
    '# Wishlist',
    '',
    '- Buy ergonomic chair',
    '',
  ].join('\n');

  const wishlistFm = parseYamlFrontmatter(wishlistRaw);
  assert.equal(wishlistFm.hasFrontmatter, false, 'indented mapping entry after non-empty scalar MUST be rejected');
  assert.equal(wishlistFm.body, wishlistRaw);

  const projectedNative = formatProjectedDocument({
    source: 'GoogleDrive/4. Ideas & Insights/Others/Lifestyle/Wishlist.md',
    link: 'https://drive.google.com/file/d/wishlist123/view',
    status: 'current',
    rawContent: wishlistRaw,
    provenanceClass: 'google',
  });
  assert.ok(projectedNative.content.startsWith('Source: [GoogleDrive/4. Ideas & Insights/Others/Lifestyle/Wishlist.md]'));
  assert.ok(projectedNative.content.includes(wishlistRaw), '100% of raw user frontmatter + body must be preserved intact');
  assert.equal(hasValidStagedLeadingFrontmatter(projectedNative.content), true);

  const projectedGoogle = formatGoogleStagedDocument({
    originalPath: 'GoogleDrive/4. Ideas & Insights/Others/Lifestyle/Wishlist.md',
    fileId: 'wishlist123',
    modifiedTime: '2024-05-22T00:00:00Z',
    rawContent: wishlistRaw,
  });
  assert.ok(projectedGoogle.startsWith('Source: Google Drive\nPath: GoogleDrive/4. Ideas & Insights/Others/Lifestyle/Wishlist.md\n'));
  assert.ok(projectedGoogle.includes(wishlistRaw), 'formatGoogleStagedDocument must preserve 100% of raw user content');
  assert.equal(hasValidStagedLeadingFrontmatter(projectedGoogle), true);

  // Comprehensive invalid YAML matrix that js-yaml rejects:
  const invalidCases = [
    ['indented mapping after scalar', '---\ntype: idea\n    created: \'2024-05-22\'\n---\nBody\n'],
    ['indented sequence after scalar', '---\ntype: idea\n  - item1\n---\nBody\n'],
    ['indented line after quoted scalar', '---\ntitle: "Quoted"\n  extra text\n---\nBody\n'],
    ['indented line after flow sequence', '---\ntags: [a, b]\n  extra text\n---\nBody\n'],
    ['indented line after inline comment', '---\ntitle: Hello # comment\n  continued\n---\nBody\n'],
    ['unquoted colon-space in scalar', '---\ntitle: Meeting: Q4 Planning\n---\nBody\n'],
    ['trailing colon in unquoted scalar', '---\ntitle: Notes:\n---\nBody\n'],
    ['unquoted key without space after colon', '---\nfoo:bar\n---\nBody\n'],
    ['duplicate top-level keys', '---\ntitle: First\ntitle: Second\n---\nBody\n'],
    ['duplicate nested block keys', '---\nmeta:\n  a: 1\n  a: 2\n---\nBody\n'],
    ['duplicate flow mapping keys', '---\nmeta: {a: 1, a: 2}\n---\nBody\n'],
    ['duplicate compact sequence mapping keys', '---\nitems:\n  - name: Alice\n    name: Bob\n---\nBody\n'],
    ['bad nested mapping over-indent', '---\nmeta:\n  a: 1\n   b: 2\n---\nBody\n'],
    ['bad nested mapping under-indent', '---\nmeta:\n    a: 1\n  b: 2\n---\nBody\n'],
    ['bad compact sequence mapping under-indent', '---\nitems:\n  - name: Alice\n   role: Eng\n---\nBody\n'],
    ['bad compact sequence mapping same-indent as dash', '---\nitems:\n  - name: Alice\n  role: Eng\n---\nBody\n'],
    ['bad sequence mixed indent', '---\ntags:\n  - alpha\n   - beta\n---\nBody\n'],
    ['unterminated double quote', '---\ntitle: "unclosed\n---\nBody\n'],
    ['unterminated single quote', "---\ntitle: 'unclosed\n---\nBody\n"],
    ['unescaped apostrophe in single quote', "---\ntitle: 'don't'\n---\nBody\n"],
    ['trailing garbage after double quote', '---\ntitle: "foo" bar\n---\nBody\n'],
    ['trailing garbage after single quote', "---\ntitle: 'foo' bar\n---\nBody\n"],
    ['comment without space after quote', '---\ntitle: "foo"#comment\n---\nBody\n'],
    ['invalid escape in double quote', '---\npath: "C:\\data\\file"\n---\nBody\n'],
    ['invalid unicode escape in double quote', '---\npath: "C:\\Users\\name"\n---\nBody\n'],
    ['leading alias star in plain scalar', '---\ntitle: *important*\n---\nBody\n'],
    ['leading anchor ampersand in plain scalar', '---\ntitle: &anchor value\n---\nBody\n'],
    ['leading reserved at-sign in plain scalar', '---\ntags: @foo\n---\nBody\n'],
    ['leading backtick in plain scalar', '---\ntitle: `code`\n---\nBody\n'],
    ['leading tag exclamation in plain scalar', '---\ntitle: !important\n---\nBody\n'],
    ['leading percent directive in plain scalar', '---\ntitle: %50\n---\nBody\n'],
    ['leading sequence dash in plain scalar', '---\ntitle: - item\n---\nBody\n'],
    ['unclosed flow sequence', '---\ntags: [a, b\n---\nBody\n'],
    ['unbalanced nested flow sequence', '---\ntags: [a, [b]\n---\nBody\n'],
    ['trailing garbage after flow sequence', '---\ntags: [a, b] extra\n---\nBody\n'],
    ['multiple wikilinks comma-separated in flow', '---\nrelated: [[Note A]], [[Note B]]\n---\nBody\n'],
    ['empty slot in flow sequence', '---\ntags: [a, , b]\n---\nBody\n'],
    ['unclosed flow mapping', '---\nmeta: {a: 1\n---\nBody\n'],
    ['colon-space inside flow sequence plain scalar', '---\ntags: [a: b: c]\n---\nBody\n'],
    ['tab in top-level indent', '---\n\ttitle: tabbed\n---\nBody\n'],
    ['tab in nested sequence indent', '---\ntags:\n\t- a\n---\nBody\n'],
    ['tab immediately after sequence dash', '---\ntags:\n-\ta\n---\nBody\n'],
    ['directive inside frontmatter', '---\n%YAML 1.2\ntitle: Foo\n---\nBody\n'],
    ['complex mapping key indicator', '---\n? complex\n: value\n---\nBody\n'],
    ['invalid block scalar header', '---\ndesc: |0\n  text\n---\nBody\n'],
    ['invalid block scalar trailing text', '---\ndesc: | invalid\n  text\n---\nBody\n'],
    ['block scalar leading blank line wider than content', '---\ndesc: |\n      \n  text\n---\nBody\n'],
    ['empty frontmatter block', '---\n---\nBody\n'],
    ['comment-only frontmatter block', '---\n# just a comment\n---\nBody\n'],
    ['embedded bare CR inside line', '---\ntitle: foo\rbar\n---\nBody\n'],
    ['unicode line separator inside line', '---\ntitle: foo\u2028bar\n---\nBody\n'],
  ];

  for (const [label, sample] of invalidCases) {
    const fm = parseYamlFrontmatter(sample);
    assert.equal(fm.hasFrontmatter, false, `expected invalid YAML to fail safe (${label})`);
    assert.equal(fm.body, sample, `raw content must be preserved verbatim on failure (${label})`);
    assert.equal(hasValidStagedLeadingFrontmatter(sample), false, `staged validator must flag invalid leading frontmatter (${label})`);
  }
});

test('REQ-S2-WORK-BRAIN-GOOGLE-UNRELIABLE-01 Track 1B: parseYamlFrontmatter preserves valid nested mappings, lists, flow collections, block scalars, quoted strings, and strips multi-line id/slug', () => {
  const validComplex = [
    '---',
    '# Leading header comment',
    'title: "Meeting: Q4 Planning & \\"Roadmap\\""',
    "subtitle: 'Owner''s Notes'",
    'captured_at: 2026-12-01T14:32:05+07:00',
    'url: https://example.com/docs/v1#intro',
    'summary: Multi-line plain scalar',
    '  continued safely without colons',
    'tags:',
    '  - roadmap',
    '  - q4',
    'unindented_list:',
    '- alpha',
    '- beta',
    'aliases: [Alpha, Proj-A, "Quoted: Item"]',
    'wikilink_list: [[Project Beta]]',
    'empty_list: []',
    'empty_map: {}',
    'flow_map: {owner: Alice, count: 3, nested: [1, 2]}',
    'multiline_flow: [',
    '  one,',
    '  two, # trailing comment',
    ']',
    'meta:',
    '  author: Alice',
    "  created: '2024-05-22'",
    '  empty_field:',
    '  nested:',
    '    priority: high',
    'people:',
    '  - name: Alice',
    '    role: Engineer',
    '  - name: Bob',
    '    role: PM',
    'notes: |-',
    '  Colons: are totally fine inside block scalars!',
    '  @mentions *stars* &anything [unclosed',
    'folded: >2',
    '  Folded text line 1',
    '  Folded text line 2',
    'id:',
    '  - nested-reserved-id',
    'slug: "spoofed/slug"',
    '---',
    '# Body Heading',
    '',
    'Body paragraph.',
    '',
  ].join('\n');

  const fm = parseYamlFrontmatter(validComplex);
  assert.equal(fm.hasFrontmatter, true, 'valid complex YAML frontmatter must be accepted');
  assert.equal(fm.title, 'Meeting: Q4 Planning & "Roadmap"');
  assert.equal(fm.slug, 'spoofed/slug');
  assert.deepEqual(fm.strippedKeys, ['id', 'slug']);
  assert.ok(fm.sanitizedFrontmatter);
  assert.doesNotMatch(fm.sanitizedFrontmatter, /^id:/m);
  assert.doesNotMatch(fm.sanitizedFrontmatter, /nested-reserved-id/);
  assert.doesNotMatch(fm.sanitizedFrontmatter, /^slug:/m);
  assert.match(fm.sanitizedFrontmatter, /title: "Meeting: Q4 Planning & \\"Roadmap\\""/);
  assert.match(fm.sanitizedFrontmatter, /Colons: are totally fine inside block scalars!/);
  assert.equal(hasValidStagedLeadingFrontmatter(`${fm.sanitizedFrontmatter}\n\nSource: Google Drive\n`), true);
  assert.equal(hasValidStagedLeadingFrontmatter(validComplex), false, 'unstripped id/slug in staged file must fail staged check');

  // Frontmatter with only comments + reserved key produces sanitizedFrontmatter = null (no empty comment-only YAML block).
  const onlyReservedWithComment = '---\n# comment\nid: strip-me\n---\n# Body\n';
  const fmOnlyReserved = parseYamlFrontmatter(onlyReservedWithComment);
  assert.equal(fmOnlyReserved.hasFrontmatter, true);
  assert.equal(fmOnlyReserved.sanitizedFrontmatter, null);
  assert.deepEqual(fmOnlyReserved.strippedKeys, ['id']);
});

test('Drive promotes only unambiguous mappings and removes entire multiline identity fields', () => {
  // Differential regressions against GBrain's js-yaml. Plain keys can be
  // implicitly typed, and a flow comment cannot join two unrelated tokens.
  for (const yaml of [
    '<<: value', 'meta: {<<: value}', 'items:\n  - <<: bad',
    '0: a\n00: b', 'map: {true: a, True: b}', 'nested:\n  null: x\n  ~: y',
    'title: one\n--- other: two', 'title: one\n... other: two',
    'title: x\u0081', 'title: x\uffff', 'title: \ufffe', '\ufeff*alias: x',
    'aliases: [one # missing comma\n  two]', 'meta: {first\n  second: test}',
    'items:\n- -\n- x', '"s\\0lug": injected', '"x"\u00a0: hello',
    'tags: ' + '['.repeat(5000) + ']'.repeat(5000),
    'title: "' + '\n  abc'.repeat(10000),
    'tags: [\n' + '  one,\n'.repeat(9000),
    'title: x' + ' '.repeat(64000) + 'y: z',
    'key' + ' '.repeat(64000) + 'x',
    'title: ' + 'ở'.repeat(24000),
  ]) {
    const raw = '\ufeff---\n' + yaml + '\n---\nBody';
    assert.equal(parseYamlFrontmatter(raw).hasFrontmatter, false, yaml.slice(0, 80));
    const result = formatGoogleStagedDocument({ fileId: 'doc', originalPath: 'doc.md', rawContent: raw });
    assert.ok(result.startsWith('Source: Google Drive\n') && result.endsWith(raw));
    assert.equal(hasValidStagedLeadingFrontmatter(raw), false);
  }
  const raw = [
    '\ufeff---', 'title: "A 🍃', '  second line"', 'aliases: [', '  a, # first', '  {name: "B"}', ']',
    'id: |-', '  first', '  ---', '  last', '"sl\\u0075g":', '- one', '- two',
    'tags: [x, y]', '...', 'body', '---', 'other: body',
  ].join('\r\n');
  const fm = parseYamlFrontmatter(raw);
  assert.deepEqual(fm.strippedKeys, ['id', 'slug']);
  assert.equal(fm.body, 'body\n---\nother: body');
  assert.equal(fm.sanitizedFrontmatter, '---\ntitle: "A 🍃\n  second line"\naliases: [\n  a, # first\n  {name: "B"}\n]\ntags: [x, y]\n---');
  assert.equal(hasValidStagedLeadingFrontmatter(fm.sanitizedFrontmatter), true);
  assert.equal(hasValidStagedLeadingFrontmatter('---\ntitle: hello\n...\nBody'), false);
  assert.equal(hasValidStagedLeadingFrontmatter('\n---yaml\nbad: [\n---\n'), false);
  assert.equal(parseYamlFrontmatter('---\n# comment\nid: |\n  a\nslug:\n- b\n# end\n---').sanitizedFrontmatter, null);
});

test('Staged inspection bounds unterminated headers, hashes the whole file, and rejects symlink escapes', async t => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-header-')));
  t.after(() => rm(root, { recursive: true, force: true }));
  const stage = join(root, 'stage');
  await mkdir(stage);
  const path = join(stage, 'note.md');
  const cap = 2 * 1024 * 1024;
  const body = 'x'.repeat(cap - 100);
  for (const [text, valid] of [['Source: note\n' + body, true], ['---\ntitle: ' + body, false],
    ['---\ntitle: ' + body + '\n---\n', false], ['---\ntitle: OK\n---\n' + body, true]]) {
    await writeFile(path, text);
    const result = await inspectStagedFileContained(path, stage, cap);
    assert.equal(result.frontmatterValid, valid);
    assert.equal(result.contentHash, createHash('sha256').update(text).digest('hex'));
    assert.equal(await hasValidStagedFileFrontmatter(path, stage, cap), valid);
    assert.equal((await inspectStagedFileContained(path, stage, 100)).reason, 'oversize');
  }
  await writeFile(join(root, 'outside.md'), 'private');
  await symlink(join(root, 'outside.md'), join(stage, 'link.md'));
  await symlink(root, join(stage, 'alias'));
  for (const name of ['link.md', 'alias/outside.md']) {
    await assert.rejects(inspectStagedFileContained(join(stage, name), stage, cap), /path_escape_rejected/);
    await assert.rejects(hasValidStagedFileFrontmatter(join(stage, name), stage, cap), /path_escape_rejected/);
  }
});

test('Native digest/4 receipts trigger a fresh projection and leave the source intact', async t => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-digest-')));
  t.after(() => rm(root, { recursive: true, force: true }));
  const folder = join(root, 'Drive/Brain');
  const service = join(root, 'service');
  const raw = '---\ntype: idea\n    created: yesterday\n---\nBody';
  await mkdir(folder, { recursive: true });
  await writeFile(join(folder, 'idea.md'), raw);
  const { binaryPath, pinFile } = await createFakeGbrain(root, join(root, 'events.jsonl'));
  const brain = new DriveBrain({
    root: service, brain: folder, driveBase: 'https://drive.example/dav/spaces/fixture',
    binary: binaryPath, pinPath: pinFile, databaseUrl: 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_digest',
  });
  await brain.open();
  t.after(() => brain.close());
  const snap = await brain.snapshot();
  const receipt = await brain.index(snap);
  const e = snap.entries[0];
  const legacy = createHash('sha256').update('atum.drive-brain.digest/4\n')
    .update([e.source, e.stagedPath, e.slug, e.size, e.contentHash, e.link].join('\0') + '\n').digest('hex');
  const staged = join(service, 'import', e.stagedPath);
  await writeFile(staged, raw);
  const { digestSchema, ...oldReceipt } = receipt;
  assert.equal(digestSchema, 'atum.drive-brain.digest/5');
  await writeFile(join(service, 'index-status.json'), JSON.stringify({ ...oldReceipt, digest: legacy }));
  assert.equal(await brain.changed(await brain.snapshot()), true);
  // An interrupted old cycle may have already passed the poisoned file.
  await writeFile(join(service, 'index-status.json'), JSON.stringify({
    ...oldReceipt, digest: null, partial: true, complete: false, partialDigest: legacy,
    resumeCursor: { kind: 'regular', path: e.source }, cycleSeenPaths: [e.source],
  }));
  assert.equal((await brain.snapshot()).resumed, false);
  assert.equal((await brain.index()).complete, true);
  assert.equal(await brain.changed(await brain.snapshot()), false);
  const healed = await readFile(staged, 'utf8');
  assert.ok(healed.startsWith('Source: ') && healed.endsWith(raw));
  assert.equal(await readFile(join(folder, 'idea.md'), 'utf8'), raw);
});
