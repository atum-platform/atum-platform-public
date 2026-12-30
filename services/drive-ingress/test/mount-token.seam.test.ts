import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer, type Server } from 'node:http';
import { once } from 'node:events';
import { createHash } from 'node:crypto';
import { createDriveIngress, type DriveIngressConfig } from '../src/ingress.ts';

async function listen(server: Server) {
  server.listen(0, '127.0.0.1'); await once(server, 'listening');
  const address = server.address();
  assert.ok(address && typeof address !== 'string');
  return `http://127.0.0.1:${address.port}/`;
}
async function close(server: Server) { server.closeAllConnections(); server.close(); await once(server, 'close'); }

test('mount bearer reaches exactly its personal DAV space with private user custody', async t => {
  const token = 'atd1_' + 'a'.repeat(64);
  const logs: string[] = [], calls: string[] = [];
  let active = true, checks = 0;
  const privateSession = 'header.' + Buffer.from(JSON.stringify({ exp: Math.floor(Date.now()/1000)+600 })).toString('base64url') + '.signature';
  let sessions = 0;
  const cloud = createServer(async (req, res) => {
    assert.equal(req.headers.authorization, undefined);
    assert.equal(req.headers['x-access-token'], privateSession);
    for await (const _ of req) { /* Drain uploads. */ }
    calls.push(req.method!); res.writeHead(req.method === 'PROPFIND' ? 207 : 200); res.end('bytes');
  });
  const origin = await listen(cloud);
  const publicCloud = createServer((_req,res) => { res.writeHead(500); res.end(); });
  const publicOrigin = await listen(publicCloud);
  const sql = createServer(async (req, res) => {
    let body = ''; for await (const part of req) body += part;
    assert.equal(req.url, '/rest/v1/rpc/drive_mount_token_verify');
    assert.deepEqual(JSON.parse(body), { p_digest: createHash('sha256').update(token).digest('hex') });
    checks++;
    res.setHeader('content-type', 'application/json');
    res.end(JSON.stringify(active ? { subject: '01HZZZZZZZZZZZZZZZZZZZZZZA', userId: 'person-a', spaceId: 'storage$personal-a' } : null));
  });
  const sqlOrigin = await listen(sql);
  const config: DriveIngressConfig = { issuer: 'https://issuer.invalid/', companionClientId: 'client',
    introspectionClientId: 'reader', introspectionClientSecret: 'secret', openCloudOrigin: publicOrigin,
    openCloudTransferOrigin: origin, publicOrigin: 'https://drive.atumplatform.com/',
    supabaseUrl: sqlOrigin, supabaseApiKey: 'public', authorityToken: 'ingress', allowInsecureTransport: true };
  const ingress = createDriveIngress(config, { mountUserToken: async id => {
    assert.equal(id, 'person-a'); sessions++; return privateSession;
  }, introspect: async () => { throw Error('mount token sent to MAS'); }, log: line => logs.push(line) });
  const base = await listen(ingress);
  t.after(async () => { await Promise.all([close(ingress), close(cloud), close(sql), close(publicCloud)]); });
  const send = (path: string, method = 'GET', headers = {}) => fetch(new URL(path, base), {
    method, headers: { Authorization: `Bearer ${token}`, ...headers },
    ...(method === 'PUT' ? { body: 'file contents' } : {}),
  });
  for (const method of ['GET', 'PROPFIND', 'PUT', 'MKCOL', 'DELETE', 'MOVE', 'COPY']) {
    const res = await send('dav/spaces/storage$personal-a/file', method,
      ['MOVE', 'COPY'].includes(method) ? { Destination: 'https://drive.atumplatform.com/dav/spaces/storage$personal-a/next' } : {});
    assert.equal(res.status, method === 'PROPFIND' ? 207 : 200); await res.text();
  }
  assert.equal((await send('dav/spaces/storage$personal-a/50%25.docx')).status, 200);
  assert.equal(sessions, 1, 'private session cached within its lifetime');
  const admitted = calls.length;
  for (const path of ['dav/spaces/storage$personal-b/file', 'dav/spaces/company/file', 'dav/spaces/team/file',
    'dav/files/person-a/file', 'webdav/file', 'graph/v1.0/me', 'auth-app/tokens', 's/public', 'dav/spaces/storage$personal-a/%252fescape', 'dav/spaces/storage$personal-a/%252e%252e/secret']) {
    assert.equal((await send(path)).status, 403, path);
  }
  assert.equal((await send('dav/spaces/storage$personal-a/a%2fb')).status, 400);
  for (const destination of ['https://other.invalid/dav/spaces/storage$personal-a/f',
    'https://drive.atumplatform.com/dav/spaces/company/f',
    'https://drive.atumplatform.com/dav/files/01HZZZZZZZZZZZZZZZZZZZZZZA/f',
    'https://drive.atumplatform.com/dav/spaces/trash-bin/f',
    'https://drive.atumplatform.com/dav/meta/f', 'https://drive.atumplatform.com/webdav/f']) {
    assert.equal((await send('dav/spaces/storage$personal-a/f', 'MOVE', { Destination: destination })).status, 403);
  }
  assert.equal((await send('dav/spaces/storage$personal-a/f', 'REPORT')).status, 403);
  assert.equal((await send('dav/spaces/storage$personal-a/f', 'PROPFIND', { Depth: 'infinity' })).status, 403);
  assert.equal((await send('dav/spaces/storage$personal-a/f?q=1')).status, 403);
  assert.equal((await send('dav/spaces/storage$personal-a/', 'DELETE')).status, 403);
  assert.equal((await send('dav/spaces/storage$personal-a/', 'MOVE', { Destination: 'https://drive.atumplatform.com/dav/spaces/storage$personal-a/next' })).status, 403);
  config.allowedSubjects = new Set(['other']);
  assert.equal((await send('dav/spaces/storage$personal-a/f')).status, 403);
  config.allowedSubjects = undefined;
  assert.equal(calls.length, admitted);
  assert.equal((await send('dav/spaces/storage$personal-a', 'PROPFIND', { Authorization: 'Basic dXNlcjp0b2tlbg==' })).status, 401);
  active = false; // SQL uses the same null result for expired and revoked credentials.
  assert.equal((await send('dav/spaces/storage$personal-a/f')).status, 401);
  assert.equal((await send('dav/spaces/storage$personal-a/f', 'PUT')).status, 401);
  assert.ok(checks > admitted);
  assert.equal(sessions, 1, 'cached session cannot bypass SQL revocation');
  assert.ok(logs.every(line => !line.includes(token) && !line.includes('private-user-session')));
});


test('private session cache expires at session expiry and at the platform TTL', async t => {
  let now = Date.now(), sessions = 0;
  t.mock.method(Date, 'now', () => now);
  const cloud = createServer((_req,res) => res.end('ok'));
  const origin = await listen(cloud);
  const config: DriveIngressConfig = { issuer: 'https://issuer.invalid/', companionClientId: 'client',
    introspectionClientId: 'reader', introspectionClientSecret: 'secret', openCloudOrigin: origin,
    openCloudTransferOrigin: origin, publicOrigin: 'https://drive.atumplatform.com/',
    supabaseUrl: origin, supabaseApiKey: 'public', authorityToken: 'ingress', allowInsecureTransport: true };
  let lifetime = 60;
  const ingress = createDriveIngress(config, {
    mountCheck: async () => ({ subject: 'owner', userId: 'person-a', spaceId: 'storage$personal-a' }),
    mountUserToken: async () => { sessions++; return 'header.' + Buffer.from(JSON.stringify({ exp: now/1000+lifetime })).toString('base64url') + '.sig'; },
  });
  const base = await listen(ingress);
  t.after(async () => { await Promise.all([close(ingress), close(cloud)]); });
  const read = async () => { const res = await fetch(base+'dav/spaces/storage$personal-a/f', { headers: { Authorization: 'Bearer atd1_'+'a'.repeat(64) } }); assert.equal(res.status, 200); await res.text(); };
  await read(); await read(); assert.equal(sessions, 1);
  now += 60_001; lifetime = 7200;
  await read(); assert.equal(sessions, 2);
  now += 3600_001;
  await read(); assert.equal(sessions, 3);
});

test('company mount bearer reaches only its read-only folder and uses separate authority', async t => {
  const token = 'atd2_' + 'b'.repeat(64);
  const channel = '00000000-0000-4000-8000-000000000061';
  const file = `dav/spaces/storage$company-a/Channels/${channel}/notes.md`;
  const calls: string[] = [];
  let active = true;
  const cloud = createServer((req, res) => {
    calls.push(req.method!);
    assert.equal(req.headers.authorization, undefined);
    assert.equal(req.headers['x-access-token'], 'private-company-session');
    if (req.method === 'PROPFIND') assert.equal(req.headers.depth, '0');
    res.end('scoped');
  });
  const origin = await listen(cloud);
  const sql = createServer(async (req, res) => {
    let body = ''; for await (const part of req) body += part;
    assert.equal(req.url, '/rest/v1/rpc/company_drive_mount_token_verify');
    assert.deepEqual(JSON.parse(body), { p_digest: createHash('sha256').update(token).digest('hex') });
    res.setHeader('content-type', 'application/json');
    res.end(JSON.stringify(active ? { subject: channel, userId: 'company-service', spaceId: 'storage$company-a',
      folder: `Channels/${channel}` } : null));
  });
  const sqlOrigin = await listen(sql);
  const config: DriveIngressConfig = { issuer: 'https://issuer.invalid/', companionClientId: 'client',
    introspectionClientId: 'reader', introspectionClientSecret: 'secret', openCloudOrigin: origin,
    openCloudTransferOrigin: origin, publicOrigin: 'https://drive.atumplatform.com/',
    supabaseUrl: sqlOrigin, supabaseApiKey: 'public', authorityToken: 'ingress', allowInsecureTransport: true,
    allowedSubjects: new Set(['human-only']) };
  const ingress = createDriveIngress(config, {
    mountUserToken: async user => {
      assert.equal(user, 'company-service');
      return 'private-company-session';
    },
    introspect: async () => { throw new Error('unexpected introspection'); },
  });
  const base = await listen(ingress);
  t.after(async () => { await Promise.all([close(ingress), close(cloud), close(sql)]); });
  const send = (path: string, method = 'GET', headers = {}) => fetch(new URL(path, base), {
    method, headers: { Authorization: `Bearer ${token}`, ...headers },
  });
  assert.equal(await (await send(file)).text(), 'scoped');
  assert.equal(await (await send(file, 'PROPFIND')).text(), 'scoped');
  for (const p of ['dav/spaces/storage$company-a/', 'dav/spaces/storage$company-a/Shared/notes.md',
    'dav/spaces/storage$personal/Channels/' + channel + '/notes.md',
    'dav/spaces/storage$company-a/Channels/' + channel + '-other/notes.md', file + '?redirect=1']) {
    assert.equal((await send(p)).status, 403, p);
  }
  assert.equal((await send(file, 'PUT')).status, 403);
  assert.equal((await send(file, 'PROPFIND', { Depth: 'infinity' })).status, 403);
  active = false;
  assert.equal((await send(file)).status, 401);
  assert.deepEqual(calls, ['GET', 'PROPFIND']);
});

test('personal listings share only a future check, never an in-flight or completed decision', { timeout: 10000 }, async t => {
  const token = 'atd1_' + '5'.repeat(64);
  const digest = createHash('sha256').update(token).digest('hex');
  const forwarded: string[] = [];
  const cloud = createServer((req, res) => {
    forwarded.push(req.url!);
    res.writeHead(207).end();
  });
  const origin = await listen(cloud);
  let checks = 0;
  let active = true;
  let release!: () => void;
  let started!: () => void;
  const barrier = new Promise<void>(resolve => { release = resolve; });
  const dispatched = new Promise<void>(resolve => { started = resolve; });
  const config: DriveIngressConfig = { issuer: 'https://issuer.invalid/', companionClientId: 'client',
    introspectionClientId: 'reader', introspectionClientSecret: 'secret', openCloudOrigin: origin,
    openCloudTransferOrigin: origin, publicOrigin: 'https://drive.atumplatform.com/',
    supabaseUrl: origin, supabaseApiKey: 'public', authorityToken: 'ingress', allowInsecureTransport: true };
  const ingress = createDriveIngress(config, {
    mountCheck: async key => {
      if (key !== digest) return null;
      const allowed = active;
      if (++checks === 1) { started(); await barrier; }
      return allowed ? { subject: 'owner', userId: 'person-a', spaceId: 'personal' } : null;
    },
    // A wide window keeps concurrent arrivals in one group on a loaded runner.
    mountUserToken: async () => 'private', log: () => {}, listingWindowMs: 400,
  });
  const base = await listen(ingress);
  t.after(async () => { release(); await Promise.all([close(ingress), close(cloud)]); });
  const send = async (path: string, method = 'PROPFIND', bearer = token) => {
    const res = await fetch(base+'dav/spaces/'+path, { method, headers: { Authorization: 'Bearer '+bearer } });
    await res.text();
    return res.status;
  };
  const first = Promise.all([send('personal/a'), send('personal/b'), send('other/c'),
    send('personal/d', 'PROPFIND', 'atd1_' + '6'.repeat(64))]);
  await dispatched;
  active = false;
  assert.equal(await send('personal/late'), 401);
  release();
  assert.deepEqual(await first, [207, 207, 403, 401]);
  assert.equal(checks, 2);
  assert.deepEqual(forwarded.sort(), ['/dav/spaces/personal/a', '/dav/spaces/personal/b']);
  assert.deepEqual(await Promise.all([send('personal/e'), send('personal/f'), send('personal/g','PUT'), send('personal/h','GET')]), [401,401,401,401]);
  assert.equal(checks, 5);
  active = true;
  assert.equal(await send('personal/i'), 207);
  assert.equal(checks, 6);
});
