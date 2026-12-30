// The store's publish path (catalog-publish.mjs) against a local stand-in for PostgREST.
// Two findings of the 2026-09-11 implementation review (atum-app atum-main
// docs/reviews/2026-09-11-atum-store-implementation-review.md), kept fixed:
//   B8  the script called the store RPCs without Content-Profile: atum, so PostgREST
//       looked for them in `public`, answered 404, and nothing could ever be published;
//   "--dry-run --apply publishes to production": both flags must refuse, before any call.
// Run: node --test scripts/catalog-publish.test.mjs (pnpm test:catalog-publish).
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const script = fileURLToPath(new URL('./catalog-publish.mjs', import.meta.url));
const document = fileURLToPath(new URL('../catalog/store/legacy/atum-store.json', import.meta.url));
const head = { publication_id: '15200000-0000-4000-8000-0000000000aa', published_at: '2026-09-29T00:00:00Z',
  publisher: 'owner', reason: 'fixture', document_sha256: '0'.repeat(64), diff: {} };

// A stand-in that records every request and answers like PostgREST in the atum profile
// only: a call without the profile headers gets PostgREST's own 404.
async function fakeRest() {
  const requests = [];
  const server = createServer((request, response) => {
    let body = '';
    request.on('data', chunk => { body += chunk; });
    request.on('end', () => {
      requests.push({ method: request.method, url: request.url, headers: request.headers, body: body ? JSON.parse(body) : null });
      const inAtum = request.headers['accept-profile'] === 'atum' && request.headers['content-profile'] === 'atum';
      const send = (status, value) => { response.writeHead(status, { 'content-type': 'application/json' }); response.end(JSON.stringify(value)); };
      if (!inAtum) return send(404, { code: 'PGRST202', message: 'Could not find the function in the schema cache' });
      if (request.url === '/rest/v1/rpc/store_catalog_publication_state') return send(200, { head, items: [], offers: [] });
      if (request.url === '/rest/v1/rpc/publish_store_catalog') return send(200, { publication_id: '15200000-0000-4000-8000-0000000000bb', changed: {} });
      send(404, { message: 'unknown route' });
    });
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  return { url: `http://127.0.0.1:${server.address().port}`, requests, close: () => new Promise(resolve => server.close(resolve)) };
}

function run(args, env) {
  return new Promise(resolve => {
    const child = spawn(process.execPath, [script, '--file', document, ...args], {
      env: { PATH: process.env.PATH, ...env }, stdio: ['ignore', 'pipe', 'pipe'] });
    let stdout = '', stderr = '';
    child.stdout.on('data', chunk => { stdout += chunk; });
    child.stderr.on('data', chunk => { stderr += chunk; });
    child.on('close', code => resolve({ code, stdout, stderr }));
  });
}

test('--dry-run with --apply refuses before any call, whatever the environment', async () => {
  const rest = await fakeRest();
  try {
    const result = await run(['--dry-run', '--apply', '--reason', 'should never publish'],
      { SUPABASE_URL: rest.url, SUPABASE_SERVICE_ROLE_KEY: 'test-service-key' });
    assert.equal(result.code, 1);
    assert.match(result.stderr, /mutually exclusive/);
    assert.equal(rest.requests.length, 0, 'nothing reached the database');
  } finally { await rest.close(); }
});

test('a dry run reads the head in the atum profile and publishes nothing', async () => {
  const rest = await fakeRest();
  try {
    const result = await run([], { SUPABASE_URL: rest.url, SUPABASE_SERVICE_ROLE_KEY: 'test-service-key' });
    assert.equal(result.code, 0, result.stderr);
    assert.deepEqual(rest.requests.map(r => r.url), ['/rest/v1/rpc/store_catalog_publication_state']);
    assert.equal(rest.requests[0].headers['accept-profile'], 'atum');
    assert.equal(rest.requests[0].headers['content-profile'], 'atum');
    assert.match(result.stdout, /dry run/);
    assert.doesNotMatch(result.stdout + result.stderr, /test-service-key/, 'the service credential is never printed');
  } finally { await rest.close(); }
});

test('--apply publishes in the atum profile, fenced on the head it read', async () => {
  const rest = await fakeRest();
  try {
    const result = await run(['--apply', '--reason', 'regression test publish'],
      { SUPABASE_URL: rest.url, SUPABASE_SERVICE_ROLE_KEY: 'test-service-key' });
    assert.equal(result.code, 0, result.stderr);
    assert.deepEqual(rest.requests.map(r => r.url),
      ['/rest/v1/rpc/store_catalog_publication_state', '/rest/v1/rpc/publish_store_catalog']);
    const publish = rest.requests[1];
    assert.equal(publish.headers['content-profile'], 'atum', 'without it PostgREST looks in public and answers 404');
    assert.equal(publish.body.expected_publication_id, head.publication_id);
    assert.equal(publish.body.reason, 'regression test publish');
    assert.match(result.stdout, /applied — publication 15200000-0000-4000-8000-0000000000bb/);
  } finally { await rest.close(); }
});

test('--apply without a reason refuses before publishing', async () => {
  const rest = await fakeRest();
  try {
    const result = await run(['--apply'], { SUPABASE_URL: rest.url, SUPABASE_SERVICE_ROLE_KEY: 'test-service-key' });
    assert.equal(result.code, 1);
    assert.match(result.stderr, /--apply requires --reason/);
    assert.ok(rest.requests.every(r => r.url !== '/rest/v1/rpc/publish_store_catalog'), 'nothing published');
  } finally { await rest.close(); }
});
