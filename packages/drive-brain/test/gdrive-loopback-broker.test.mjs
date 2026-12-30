import assert from 'node:assert/strict';
import test from 'node:test';
import { createHash } from 'node:crypto';
import { chmod, mkdir, mkdtemp, readdir, readFile, realpath, rm, symlink, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  GDRIVE_LOOPBACK_CHECK_PATH,
  GDRIVE_LOOPBACK_TOKEN_PATH,
  HOST_BRIDGE_HEADER,
  HOST_BRIDGE_VERSION,
  createLoopbackGoogleDriveBroker,
  validateLoopbackBrokerBaseUrl,
} from '../src/gdrive-index.mjs';
import { PIN_PATH, readDriveBrainPin } from '../src/index.mjs';
import { normalizeRoots } from '../src/projection.mjs';
import { runGdriveCliCommand } from '../src/cli.mjs';
import { platformKey } from '../../local-brain/src/pin.mjs';
import {
  expectedOwnerServiceUser,
  validateGdriveIndexProvisioning,
} from '../../../deploy/drive-brain/provision-gdrive-index.mjs';

const REPO_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '../../..');
const OWNER_A = '5fef881c-ceb5-46bd-b93b-fda7150de381';
const OWNER_B = '4a041f95-4f9c-4664-a542-724a9f48ecce';
const TOKEN_A = 'a'.repeat(48);

const HEALTHY_STATFS = async () => ({
  bsize: 4096,
  blocks: 25_000_000,
  bavail: 10_000_000,
});

async function startHttpServer(handler) {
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

async function createFakeGbrain(dir) {
  const binaryPath = join(dir, 'gbrain-loopback-fake.mjs');
  const logPath = join(dir, 'gbrain-events.jsonl');
  const script = `#!${process.execPath}
import { appendFileSync, existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const logPath = ${JSON.stringify(logPath)};
const args = process.argv.slice(2);
const cmd = args[0];
const home = process.env.GBRAIN_HOME || process.cwd();
const cfgDir = join(home, '.gbrain');
const sourcesPath = join(cfgDir, 'sources.json');
appendFileSync(logPath, JSON.stringify({ cmd, args, envKeys: Object.keys(process.env).filter(k => /API_KEY|OPENAI|GEMINI/.test(k)) }) + '\\n');

function loadSources() {
  return existsSync(sourcesPath) ? JSON.parse(readFileSync(sourcesPath, 'utf8')) : [{ id: 'default', pages: {} }];
}
function saveSources(sources) {
  mkdirSync(cfgDir, { recursive: true });
  writeFileSync(sourcesPath, JSON.stringify(sources));
}
function walkMd(rootDir, parts = []) {
  const found = [];
  if (!existsSync(rootDir)) return found;
  for (const entry of readdirSync(rootDir, { withFileTypes: true })) {
    const rel = [...parts, entry.name];
    const full = join(rootDir, entry.name);
    if (entry.isDirectory()) found.push(...walkMd(full, rel));
    else if (entry.isFile() && /\\.mdx?$/.test(entry.name)) found.push({ relPath: rel.join('/'), fullPath: full });
  }
  return found;
}

if (cmd === 'init') {
  mkdirSync(cfgDir, { recursive: true });
  writeFileSync(join(cfgDir, 'config.json'), JSON.stringify({ engine: 'postgres' }));
  process.stdout.write(JSON.stringify({ status: 'ok' }) + '\\n');
} else if (cmd === 'config' && args[1] === 'set') {
  process.stdout.write('ok\\n');
} else if (cmd === 'sources' && args[1] === 'list') {
  process.stdout.write(JSON.stringify({ sources: loadSources() }) + '\\n');
} else if (cmd === 'sources' && args[1] === 'add') {
  const sources = loadSources();
  const id = args[2];
  const pathIdx = args.indexOf('--path');
  const stagePath = pathIdx >= 0 ? args[pathIdx + 1] : null;
  if (!sources.some(s => s.id === id)) {
    sources.push({ id, name: id, local_path: stagePath, path: stagePath, page_count: 0, pages: {} });
    saveSources(sources);
  }
  process.stdout.write(JSON.stringify({ added: id }) + '\\n');
} else if (cmd === 'sources' && args[1] === 'remove') {
  const id = args[2];
  const yes = args.includes('--yes');
  const confirmDestructive = args.includes('--confirm-destructive');
  const sources = loadSources();
  if (!sources.some(s => s.id === id)) {
    process.stderr.write('Source "' + id + '" not found.\\n');
    process.exit(4);
  }
  if (!yes || !confirmDestructive) {
    process.stderr.write('Refusing to remove without --yes and --confirm-destructive.\\n');
    process.exit(5);
  }
  saveSources(sources.filter(s => s.id !== id));
  process.stdout.write(JSON.stringify({ removed: id }) + '\\n');
} else if (cmd === 'import') {
  const stageDir = args[1];
  const source = args[args.indexOf('--source') + 1] || 'default';
  const files = walkMd(stageDir);
  const sources = loadSources();
  const target = sources.find(s => s.id === source);
  if (!target) process.exit(1);
  for (const f of files) target.pages[f.relPath] = readFileSync(f.fullPath, 'utf8');
  saveSources(sources);
  process.stdout.write(JSON.stringify({ status: 'success', imported: files.length, skipped: 0, errors: 0 }) + '\\n');
} else if (cmd === 'call' && args[1] === 'list_pages') {
  const payload = JSON.parse(args[2]);
  const sourceId = payload.source_id || 'default';
  const target = loadSources().find(s => s.id === sourceId);
  process.stdout.write(JSON.stringify({ pages: Object.keys(target?.pages ?? {}).map(slug => ({ slug, source_id: sourceId })) }) + '\\n');
} else if (cmd === 'call' && args[1] === 'get_page') {
  const payload = JSON.parse(args[2]);
  const sourceId = payload.source_id || 'default';
  const target = loadSources().find(s => s.id === sourceId);
  const page = target?.pages?.[payload.slug];
  if (page === undefined) {
    process.stderr.write('Page "' + payload.slug + '" not found');
    process.exit(1);
  }
  process.stdout.write(JSON.stringify({ slug: payload.slug, source_id: sourceId, compiled_truth: page }) + '\\n');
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
  process.stdout.write(JSON.stringify({ deleted: true, slug: payload.slug }) + '\\n');
} else {
  process.stderr.write('unsupported:' + args.join(' '));
  process.exit(1);
}
`;
  await writeFile(binaryPath, script, { mode: 0o755 });
  await chmod(binaryPath, 0o755);
  const buf = await readFile(binaryPath);
  const sha = createHash('sha256').update(buf).digest('hex');
  const pin = structuredClone(await readDriveBrainPin(PIN_PATH));
  pin.gbrain.assets[platformKey()].sha256 = sha;
  pin.gbrain.assets[platformKey()].size = buf.byteLength;
  const pinPath = join(dir, 'pin.json');
  await writeFile(pinPath, JSON.stringify(pin, null, 2));
  return { binaryPath, pinPath, logPath };
}

test('validateLoopbackBrokerBaseUrl accepts IPv4 127.0.0.1 HTTP only and rejects IPv6/localhost/remote/HTTPS/userinfo URLs', () => {
  assert.equal(validateLoopbackBrokerBaseUrl('http://127.0.0.1:18443'), 'http://127.0.0.1:18443');
  assert.equal(validateLoopbackBrokerBaseUrl('http://127.0.0.1:18443/'), 'http://127.0.0.1:18443');

  for (const bad of [
    'http://[::1]:18443',
    'http://localhost:18443',
    'https://api.atumplatform.com',
    'http://10.0.0.1:18443',
    'http://172.17.0.1:18443',
    'http://user:pass@127.0.0.1:18443',
    'http://127.0.0.1:18443/v1/extra',
    'http://127.0.0.1:18443/?q=1',
    'not-a-url',
  ]) {
    assert.throws(() => validateLoopbackBrokerBaseUrl(bad), /gdrive_broker_loopback_required/, bad);
  }
});

test('gdrive-sync end-to-end via owner-scoped loopback broker proxy with 0600 token file and $0 embeddings', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-loopback-e2e-')));
  const driveRoot = join(work, 'native-drive');
  const brainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const tokenFile = join(work, `${OWNER_A}.gdrive-broker.token`);
  await mkdir(brainDir, { recursive: true });
  await writeFile(join(brainDir, 'native.md'), '# Native\n');
  await writeFile(tokenFile, `${TOKEN_A}\n`, { mode: 0o600 });
  await chmod(tokenFile, 0o600);

  const proxyRequests = [];
  let proxyMode = 'ok';
  const proxyServer = await startHttpServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(Buffer.from(chunk));
    const body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
    proxyRequests.push({
      url: req.url,
      contract: req.headers[HOST_BRIDGE_HEADER.toLowerCase()],
      auth: req.headers.authorization,
      ownerHeader: req.headers['x-atum-owner'],
      body,
    });
    if (req.headers[HOST_BRIDGE_HEADER.toLowerCase()] !== HOST_BRIDGE_VERSION) {
      res.writeHead(403, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: 'contract_version_refused' }));
      return;
    }
    if (req.headers.authorization !== `Bearer ${TOKEN_A}` || body.owner !== OWNER_A) {
      res.writeHead(401, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: 'gdrive_broker_token_refused' }));
      return;
    }
    if (proxyMode === 'host_auth_401') {
      res.writeHead(401, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: 'gdrive_broker_host_auth_failed', reason: 'gdrive_broker_host_auth_failed' }));
      return;
    }
    if (proxyMode === 'ambiguous_bare_403') {
      res.writeHead(403, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ state: 'refused' }));
      return;
    }
    if (proxyMode === 'google_disconnected_403') {
      res.writeHead(403, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ state: 'refused', reason: 'google_connection_refused' }));
      return;
    }
    if (req.url === GDRIVE_LOOPBACK_TOKEN_PATH) {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        accessToken: 'ya29.loopback-e2e-token',
        expiresAt: Date.now() + 1_800_000,
        connectionRevision: 11,
        scopes: ['https://www.googleapis.com/auth/drive.readonly'],
      }));
      return;
    }
    if (req.url === GDRIVE_LOOPBACK_CHECK_PATH && body.connectionRevision === 11) {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ state: 'active', connectionRevision: 11 }));
      return;
    }
    res.writeHead(403, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ state: 'refused', reason: 'google_revision_mismatch' }));
  });

  const driveServer = await startHttpServer(async (req, res) => {
    assert.equal(req.headers.authorization, 'Bearer ya29.loopback-e2e-token');
    const url = new URL(req.url, 'http://127.0.0.1');
    if (url.pathname === '/changes/startPageToken') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ startPageToken: 'tok-loopback-1' }));
      return;
    }
    if (url.pathname === '/files') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        files: [
          {
            id: 'gdoc-1',
            name: 'Roadmap.md',
            mimeType: 'text/markdown',
            size: '24',
            modifiedTime: '2026-12-13T00:00:00Z',
            parents: [],
          },
        ],
      }));
      return;
    }
    if (url.pathname === '/files/gdoc-1') {
      res.writeHead(200, { 'content-type': 'text/markdown' });
      res.end('# Roadmap via loopback proxy\n');
      return;
    }
    res.writeHead(404);
    res.end();
  });

  const { binaryPath, pinPath, logPath } = await createFakeGbrain(work);
  try {
    const config = {
      root: serviceRoot,
      brain: brainDir,
      driveRoot,
      driveBase: 'https://drive.atum.test/dav/spaces/owner',
      binary: binaryPath,
      databaseUrl: 'postgresql://gb:pw@127.0.0.1:5432/atum_loopback_e2e',
      gdrive: {
        owner: OWNER_A,
        brokerProxyUrl: proxyServer.baseUrl,
        brokerTokenFile: tokenFile,
        stageRoot: join(serviceRoot, 'gdrive-stage'),
        stateDir: join(serviceRoot, 'gdrive-state'),
        driveApiBase: driveServer.baseUrl,
      },
    };

    const result = await runGdriveCliCommand('gdrive-sync', config, {
      pinPath,
      statfsImpl: HEALTHY_STATFS,
      writeOut: () => {},
    });
    assert.equal(result.state, 'ok');
    assert.equal(result.connectionRevision, 11);
    assert.equal(result.counts.hot, 1);

    // Verify ONLY the two loopback proxy routes were called with per-owner token (never hostSecret/runtimeCredential).
    assert.ok(proxyRequests.length >= 2);
    assert.equal(proxyRequests[0].url, GDRIVE_LOOPBACK_TOKEN_PATH);
    assert.ok(proxyRequests.slice(1).every(r => r.url === GDRIVE_LOOPBACK_CHECK_PATH));
    for (const req of proxyRequests) {
      assert.equal(req.contract, HOST_BRIDGE_VERSION);
      assert.equal(req.auth, `Bearer ${TOKEN_A}`);
      assert.equal(req.ownerHeader, OWNER_A);
      assert.equal(req.body.owner, OWNER_A);
      assert.equal('hostSecret' in req.body, false);
      assert.equal('runtimeCredential' in req.body, false);
    }

    // Verify $0 embedding guarantee: --no-embed passed and embedding_disabled=true set.
    const events = (await readFile(logPath, 'utf8')).trim().split('\n').map(l => JSON.parse(l));
    const importEvent = events.find(e => e.cmd === 'import');
    assert.ok(importEvent, 'expected gbrain import call');
    assert.ok(importEvent.args.includes('--no-embed'), 'must keep --no-embed ($0 guarantee)');

    // Non-0600 or symlink brokerTokenFile MUST fail closed.
    await chmod(tokenFile, 0o644);
    await assert.rejects(
      runGdriveCliCommand('gdrive-sync', config, { pinPath, statfsImpl: HEALTHY_STATFS, writeOut: () => {} }),
      /gdrive_broker_token_file_unsafe/,
    );
    await chmod(tokenFile, 0o600);
    const linkPath = join(work, 'sym.token');
    await symlink(tokenFile, linkPath);
    await assert.rejects(
      runGdriveCliCommand('gdrive-sync', { ...config, gdrive: { ...config.gdrive, brokerTokenFile: linkPath } }, {
        pinPath, statfsImpl: HEALTHY_STATFS, writeOut: () => {},
      }),
      /gdrive_broker_token_file_unsafe/,
    );

    // Cross-owner / stale local broker token gets 401 authFailed (NOT denied!) and NEVER purges staged files!
    const crossBroker = createLoopbackGoogleDriveBroker({
      baseUrl: proxyServer.baseUrl,
      owner: OWNER_B,
      token: TOKEN_A,
    });
    const crossRes = await crossBroker.mintToken();
    assert.equal(crossRes.ok, false);
    assert.equal(crossRes.authFailed, true);
    assert.equal(crossRes.denied, false);
    assert.equal(crossRes.status, 401);

    // P1-2 regression: stale/wrong local broker token MUST emit error with purged:false and preserve staged files!
    const stageBefore = await readdir(join(serviceRoot, 'gdrive-stage'), { recursive: true });
    assert.ok(stageBefore.length > 0, 'expected staged files after initial sync');
    const wrongTokenFile = join(work, 'wrong.token');
    await writeFile(wrongTokenFile, `${'z'.repeat(48)}\n`, { mode: 0o600 });
    await chmod(wrongTokenFile, 0o600);
    const staleTokenRes = await runGdriveCliCommand('gdrive-sync', {
      ...config,
      gdrive: { ...config.gdrive, brokerTokenFile: wrongTokenFile },
    }, { pinPath, statfsImpl: HEALTHY_STATFS, writeOut: () => {} });
    assert.equal(staleTokenRes.state, 'error');
    assert.equal(staleTokenRes.purged, false);
    assert.equal(staleTokenRes.preservedLastGood, true);
    assert.deepEqual(
      await readdir(join(serviceRoot, 'gdrive-stage'), { recursive: true }),
      stageBefore,
      'stale/wrong local broker token MUST NOT purge staged Google Drive files',
    );

    // P1-2 Round 2: Shell unrecognized host-enrollment 403 (mapped to 401 gdrive_broker_host_auth_failed)
    // AND bare/ambiguous 403 {state:"refused"} MUST NOT purge staged files!
    proxyMode = 'host_auth_401';
    const hostAuthRes = await runGdriveCliCommand('gdrive-sync', config, {
      pinPath, statfsImpl: HEALTHY_STATFS, writeOut: () => {},
    });
    assert.equal(hostAuthRes.state, 'error');
    assert.equal(hostAuthRes.purged, false);
    assert.equal(hostAuthRes.preservedLastGood, true);
    assert.deepEqual(
      await readdir(join(serviceRoot, 'gdrive-stage'), { recursive: true }),
      stageBefore,
      'unrecognized host-enrollment refusal MUST NOT purge staged Google Drive files',
    );

    proxyMode = 'ambiguous_bare_403';
    const bare403Res = await runGdriveCliCommand('gdrive-sync', config, {
      pinPath, statfsImpl: HEALTHY_STATFS, writeOut: () => {},
    });
    assert.equal(bare403Res.state, 'error');
    assert.equal(bare403Res.purged, false);
    assert.equal(bare403Res.preservedLastGood, true);
    assert.deepEqual(
      await readdir(join(serviceRoot, 'gdrive-stage'), { recursive: true }),
      stageBefore,
      'ambiguous bare 403 without explicit Google denial reason MUST NOT purge staged files',
    );

    // Explicit authoritative Google disconnect/revocation 403 MUST purge staged files!
    proxyMode = 'google_disconnected_403';
    const disconnectedRes = await runGdriveCliCommand('gdrive-sync', config, {
      pinPath, statfsImpl: HEALTHY_STATFS, writeOut: () => {},
    });
    assert.equal(disconnectedRes.state, 'denied');
    assert.equal(disconnectedRes.purged, true);
    const stageAfterPurge = await readdir(join(serviceRoot, 'gdrive-stage'), { recursive: true }).catch(() => []);
    assert.equal(stageAfterPurge.length, 0, 'explicit Google disconnect MUST purge staged files');
    proxyMode = 'ok';

    // P1-6 regression: projection.mjs rejects non-boolean string "optional": "true".
    assert.throws(
      () => normalizeRoots({ roots: [{ name: 'Brain', path: brainDir, optional: 'true' }] }),
      /invalid_brain_roots/,
    );
  } finally {
    await proxyServer.close();
    await driveServer.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('provision-gdrive-index.mjs accepts owner-scoped loopback proxy mode and enforces UID, parent dir, and 0600 custody', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gdrive-provision-proxy-')));
  const testUid = typeof process.getuid === 'function' ? process.getuid() : 0;
  const expectedUser = expectedOwnerServiceUser(OWNER_A);
  const dbUrlFile = join(work, `${OWNER_A}.dburl`);
  const tokenDir = join(work, 'tokens');
  const tokenFile = join(tokenDir, `${OWNER_A}.gdrive-broker.token`);
  const configPath = join(work, `${OWNER_A}.json`);
  const dropInDir = join(work, `atum-gdrive-index@${OWNER_A}.service.d`);
  const brainDropInDir = join(work, `atum-drive-brain@${OWNER_A}.service.d`);

  try {
    await mkdir(tokenDir, { recursive: true, mode: 0o755 });
    await chmod(tokenDir, 0o755);
    await writeFile(dbUrlFile, 'postgresql://gb:pw@127.0.0.1:5432/gbrain\n', { mode: 0o600 });
    await chmod(dbUrlFile, 0o600);
    await writeFile(tokenFile, `${TOKEN_A}\n`, { mode: 0o600 });
    await chmod(tokenFile, 0o600);
    await mkdir(brainDropInDir, { recursive: true });
    await writeFile(join(brainDropInDir, '10-owner.conf'), `[Service]\nUser=${expectedUser}\nGroup=${expectedUser}\n`);

    await writeFile(configPath, JSON.stringify({
      root: `/var/lib/atum/brain/${OWNER_A}`,
      databaseUrlFile: dbUrlFile,
      gdrive: {
        owner: OWNER_A,
        brokerProxyUrl: 'http://127.0.0.1:18443',
        brokerTokenFile: tokenFile,
      },
    }));

    const ok = await validateGdriveIndexProvisioning({
      owner: OWNER_A,
      configPath,
      dropInDir,
      brainDropInDir,
      writeDropIn: true,
      resolveOwnerUid: () => testUid,
      expectedTokenDirUid: testUid,
    });
    assert.equal(ok.ok, true);
    assert.equal(ok.user, expectedUser);

    // P1-4: Wrong token file UID, unknown gb-<hash> user, wrong parent dir UID, non-0600 mode, and symlink MUST fail closed!
    await assert.rejects(
      validateGdriveIndexProvisioning({
        owner: OWNER_A, configPath, dropInDir, brainDropInDir, writeDropIn: false,
        resolveOwnerUid: () => testUid + 1, expectedTokenDirUid: testUid,
      }),
      /gdrive_broker_token_file_unsafe/,
    );
    await assert.rejects(
      validateGdriveIndexProvisioning({
        owner: OWNER_A, configPath, dropInDir, brainDropInDir, writeDropIn: false,
        resolveOwnerUid: () => null, expectedTokenDirUid: testUid,
      }),
      /gdrive_broker_token_file_unsafe/,
    );
    await assert.rejects(
      validateGdriveIndexProvisioning({
        owner: OWNER_A, configPath, dropInDir, brainDropInDir, writeDropIn: false,
        resolveOwnerUid: () => testUid, expectedTokenDirUid: testUid + 1,
      }),
      /gdrive_broker_token_file_unsafe/,
    );
    await chmod(tokenFile, 0o644);
    await assert.rejects(
      validateGdriveIndexProvisioning({
        owner: OWNER_A, configPath, dropInDir, brainDropInDir, writeDropIn: false,
        resolveOwnerUid: () => testUid, expectedTokenDirUid: testUid,
      }),
      /gdrive_broker_token_file_unsafe/,
    );
    await chmod(tokenFile, 0o600);
    const symToken = join(tokenDir, 'sym.token');
    await symlink(tokenFile, symToken);
    await writeFile(configPath, JSON.stringify({
      root: `/var/lib/atum/brain/${OWNER_A}`,
      databaseUrlFile: dbUrlFile,
      gdrive: { owner: OWNER_A, brokerProxyUrl: 'http://127.0.0.1:18443', brokerTokenFile: symToken },
    }));
    await assert.rejects(
      validateGdriveIndexProvisioning({
        owner: OWNER_A, configPath, dropInDir, brainDropInDir, writeDropIn: false,
        resolveOwnerUid: () => testUid, expectedTokenDirUid: testUid,
      }),
      /gdrive_broker_token_file_unsafe/,
    );

    // Reject mixing hostSecretFile into loopback-proxy mode.
    await writeFile(configPath, JSON.stringify({
      root: `/var/lib/atum/brain/${OWNER_A}`,
      databaseUrlFile: dbUrlFile,
      gdrive: {
        owner: OWNER_A,
        brokerProxyUrl: 'http://127.0.0.1:18443',
        brokerTokenFile: tokenFile,
        hostSecretFile: '/etc/atum-host/host.credential',
      },
    }));
    await assert.rejects(
      validateGdriveIndexProvisioning({
        owner: OWNER_A, configPath, dropInDir, brainDropInDir, writeDropIn: false,
        resolveOwnerUid: () => testUid, expectedTokenDirUid: testUid,
      }),
      /gdrive_unsafe_host_credentials/,
    );

    // Reject non-loopback brokerProxyUrl.
    await writeFile(configPath, JSON.stringify({
      root: `/var/lib/atum/brain/${OWNER_A}`,
      databaseUrlFile: dbUrlFile,
      gdrive: {
        owner: OWNER_A,
        brokerProxyUrl: 'https://api.atumplatform.com',
        brokerTokenFile: tokenFile,
      },
    }));
    await assert.rejects(
      validateGdriveIndexProvisioning({
        owner: OWNER_A, configPath, dropInDir, brainDropInDir, writeDropIn: false,
        resolveOwnerUid: () => testUid, expectedTokenDirUid: testUid,
      }),
      /gdrive_broker_loopback_required/,
    );
  } finally {
    await rm(work, { recursive: true, force: true });
  }
});
