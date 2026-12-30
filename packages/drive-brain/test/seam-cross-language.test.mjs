import assert from 'node:assert/strict';
import test from 'node:test';
import { execFile } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdtemp, mkdir, readFile, realpath, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const run = promisify(execFile);
const repoRoot = join(dirname(fileURLToPath(import.meta.url)), '../../..');
const accountCli = join(repoRoot, 'packages/drive-brain/src/account-cli.mjs');

test('cross-language seam: Node account-cli non-secret metadata + strict v0.60.789.0 source check -> Python brain_clients enforces read-only registration', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-seam-')));
  const owner = '00000000-0000-4000-8000-000000000042';
  const bootstrapToken = 'd'.repeat(64);
  const dsnSecret = 'seam-pw-never-persisted';
  const dsn = `postgresql://gb_seam:${dsnSecret}@127.0.0.1:5432/gbrain_acct_seam?sslmode=disable`;
  const dsnFile = join(root, 'database-url');
  await writeFile(dsnFile, dsn + '\n', { mode: 0o600 });

  // Strict v0.60.789.0 fixture: reject /admin/api/register-client unless source and federatedRead exist.
  const registeredSources = new Set(['default']);
  const received = { rejected: [], registrations: [] };

  const server = createServer((req, res) => {
    const chunks = [];
    req.on('data', chunk => chunks.push(chunk));
    req.on('end', () => {
      const body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
      if (req.method === 'POST' && req.url === '/admin/login') {
        if (body.token !== bootstrapToken) {
          res.writeHead(401, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error: 'unauthorized' }));
          return;
        }
        res.writeHead(200, {
          'Content-Type': 'application/json',
          'Set-Cookie': 'gbrain_session=node-seam-cookie; HttpOnly; Secure; Path=/',
        });
        res.end(JSON.stringify({ ok: true }));
        return;
      }
      if (req.method === 'POST' && req.url === '/admin/api/register-client') {
        if (req.headers.cookie !== 'gbrain_session=node-seam-cookie') {
          res.writeHead(401, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error: 'cookie_required' }));
          return;
        }
        const needed = [body.source, ...(Array.isArray(body.federatedRead) ? body.federatedRead : [])];
        const missing = needed.filter(src => !registeredSources.has(src));
        if (missing.length > 0) {
          received.rejected.push({ missing, body });
          res.writeHead(400, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error: 'unknown_source', missing }));
          return;
        }
        received.registrations.push(body);
        const isWrite = body.scope === 'write';
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({
          clientId: isWrite ? 'gb_node_seam_write_client' : 'gb_node_seam_client',
          clientSecret: isWrite ? 'gb_node_seam_write_secret' : 'gb_node_seam_secret',
        }));
        return;
      }
      res.writeHead(404);
      res.end();
    });
  });

  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();

  try {
    const registryDir = join(root, 'registry');
    const { stdout: allocatedRaw } = await run(process.execPath, [
      accountCli, 'allocate', registryDir, 'brain.example', owner,
      '--mode', 'postgres', '--database-url-file', dsnFile,
    ], { env: { ...process.env, GBRAIN_DATABASE_URL: dsn } });
    assert.equal(allocatedRaw.includes(dsnSecret), false, 'allocator stdout must never leak DB password');
    const allocated = JSON.parse(allocatedRaw);
    assert.equal(allocated.owner, owner);
    assert.equal(allocated.mode, 'postgres');
    assert.equal(allocated.databaseUrlFile, dsnFile);
    assert.equal('databaseUrl' in allocated, false);
    assert.equal(allocated.endpoint, `https://${owner}.brain.example/mcp`);

    const registryDisk = await readFile(join(registryDir, `${owner}.json`), 'utf8');
    assert.equal(registryDisk.includes(dsnSecret), false, 'registry file must never persist DB password');

    // Stage the services record using real serialized bytes from Node allocator + loopback port.
    const servicesDir = join(root, 'services');
    await mkdir(servicesDir, { recursive: true, mode: 0o700 });
    await writeFile(join(servicesDir, `${owner}.json`), JSON.stringify({ ...allocated, port }) + '\n', { mode: 0o600 });
    await writeFile(join(servicesDir, `${owner}.bootstrap`), bootstrapToken + '\n', { mode: 0o600 });

    const pythonProbe = `
import json, sys, urllib.error
from pathlib import Path
from types import SimpleNamespace
import brain_clients
import owner_storage

def _private(path, *args):
    Path(path).mkdir(parents=True, exist_ok=True)
    return Path(path)
def _write_once(path, data, mode=0o600, **kwargs):
    path.write_bytes(data)
    path.chmod(mode)
owner_storage.private_directory = _private
owner_storage.write_once = _write_once

services, owner, expect_error = sys.argv[1], sys.argv[2], sys.argv[3] == '1'
clients = brain_clients.BrainClients(services)
binding = SimpleNamespace(owner=owner, scope=SimpleNamespace(agent='agent-1', audience_type='owner', audience_id=owner))
if expect_error:
    try:
        clients(binding)
        raise AssertionError('unregistered source must fail')
    except urllib.error.HTTPError as exc:
        assert exc.code == 400
    print(json.dumps({'rejected': True}))
else:
    creds = clients(binding)
    company = SimpleNamespace(owner=owner, scope=SimpleNamespace(agent='agent-2', audience_type='company', audience_id='co-1'))
    try:
        clients(company)
        raise AssertionError('company must be denied')
    except ValueError as exc:
        assert str(exc) == 'personal_brain_only'
    print(json.dumps(creds))
`;
    const pyEnv = {
      ...process.env,
      PYTHONPATH: [join(repoRoot, 'client/packages/cloud-sandbox/host'), process.env.PYTHONPATH].filter(Boolean).join(':'),
    };

    // 1. Before 'drive-brain' and 'notes' sources are registered, strict v0.60.789.0 admin rejects registration.
    const { stdout: rejectedOut } = await run('python3', ['-c', pythonProbe, servicesDir, owner, '1'], { env: pyEnv });
    assert.deepEqual(JSON.parse(rejectedOut), { rejected: true });
    assert.equal(received.rejected.length, 1);
    assert.deepEqual(received.rejected[0].missing, ['drive-brain', 'drive-brain', 'notes']);

    // 2. Once DriveBrain registers 'drive-brain' and 'notes', registration succeeds cleanly with all 15 read verbs.
    registeredSources.add('drive-brain');
    registeredSources.add('notes');
    const { stdout: pyOut } = await run('python3', ['-c', pythonProbe, servicesDir, owner, '0'], { env: pyEnv });
    const creds = JSON.parse(pyOut);
    assert.deepEqual(creds, {
      ATUM_BRAIN_CLIENT_ID: 'gb_node_seam_client',
      ATUM_BRAIN_CLIENT_SECRET: 'gb_node_seam_secret',
    });
    const readReg = received.registrations.find(reg => reg.scope === 'read');
    assert.ok(readReg, 'expected container read client registration');
    assert.deepEqual(readReg, {
      name: readReg.name,
      scope: 'read',
      source: 'drive-brain',
      federatedRead: ['drive-brain', 'default', 'notes'],
      read_shared: false,
      surface: 'full',
      allowedOperations: [
        'search', 'query', 'get_page', 'search_exact', 'find_pages', 'list_pages',
        'get_links', 'get_backlinks', 'traverse_graph', 'rank_entities', 'wanted_pages',
        'entity', 'context_pack', 'recall', 'delta',
      ],
      grantTypes: ['client_credentials'],
      tokenEndpointAuthMethod: 'client_secret_post',
    });
    assert.match(readReg.name, /^agent-[0-9a-f]{64}$/);
    const writeReg = received.registrations.find(reg => reg.scope === 'write');
    assert.ok(writeReg, 'expected host-only notes write client registration once notes source exists');
    assert.equal(writeReg.source, 'notes');
    assert.match(writeReg.name, /^notes-write-agent-[0-9a-f]{64}$/);
    const persisted = JSON.parse(await readFile(join(servicesDir, 'clients', owner, readReg.name.slice(6) + '.client.json'), 'utf8'));
    assert.equal(persisted.ATUM_BRAIN_CLIENT_ID, creds.ATUM_BRAIN_CLIENT_ID);
    assert.equal(persisted.ATUM_BRAIN_CLIENT_SECRET, creds.ATUM_BRAIN_CLIENT_SECRET);
    assert.match(persisted.policy_digest, /^[0-9a-f]{64}$/);
  } finally {
    await new Promise(resolve => server.close(resolve));
    await rm(root, { recursive: true, force: true });
  }
});
