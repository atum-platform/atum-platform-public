import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { fakeOpenCloud, SERVICE_ACCOUNT } from '../../services/drive-ingress/test/fake-opencloud.ts';
import { api } from './http.mjs';
import { checkpoint, Pending, queueMetrics, runRequest, systems } from './operator.mjs';
import { matrixEffect } from './matrix.mjs';
import { computeDriveErasureDigest, computeDriveWritePurgeDigest, createHostErasureVerifier, createHostUploadPurger, driveEffect,
  openCloudDeletionClients, parseDriveErasureReceipt, parseDriveUploadPurgeReceipt } from './drive.mjs';
import { storageEffect } from './storage.mjs';
import { telemetryEffect } from './telemetry.mjs';
import { brainWriterUnits, knowledgeEffect } from './brain.mjs';
import { service as runService } from './run.mjs';
import { acquireFileLock } from '../../packages/drive-brain/src/file-lock.mjs';

const requestId = '00000000-0000-4000-8000-000000000001';
const principal = '00000000-0000-4000-8000-000000000010';
const person = '00000000-0000-4000-8000-000000000020';
const subject = '01J0000000000000000000000A';

test('Python storage receipts bind the exact Node deletion scope, including replay', t => {
  const data = mkdtempSync(join(tmpdir(), 'drive-readback-'));
  t.after(() => rmSync(data, { recursive: true, force: true }));
  mkdirSync(join(data, 'storage/users/users/peer'), { recursive: true });
  const checker = fileURLToPath(new URL('../../deploy/drive/production/verify_erasure.py', import.meta.url));
  for (const replayGeneration of ['initial', principal]) {
    const output = execFileSync('python3', ['-I', checker, '--receipt', data, requestId, replayGeneration, person]);
    assert.deepEqual(parseDriveErasureReceipt(output), {
      schemaVersion: 1, homeAbsent: true, peerHomes: 1,
      scopeDigest: computeDriveErasureDigest({ requestId, replayGeneration, userId: person }),
    });
  }
});
const queueRow = () => ({ request: requestId, principal, state: 'in_progress', mas_lock_confirmed: true,
  steps: Object.fromEntries(systems.map((system, i) => [system, i < 2 ? 'done' : 'pending'])) });

// Documented vendor response shapes plus generated fixtures. No captured
// production payloads, user data, secrets or paid endpoints.
function fakeApi(handle, code = 'test', headers = {}) {
  return api({ origin: 'http://127.0.0.1:3000/', code, headers, fetcher: async (url, { method, body, ...options }) => {
    const response = await handle(url.pathname, method, body && JSON.parse(body), url.searchParams, options);
    const { status = 200, data, headers } = response;
    return new Response([202, 204].includes(status) && data === undefined ? null : JSON.stringify(data ?? {}), { status, headers });
  } });
}

function worktreeTemp(t) {
  const directory = mkdtempSync(join(dirname(fileURLToPath(import.meta.url)), '.test-'));
  t.after(() => rmSync(directory, { recursive: true }));
  return directory;
}

test('reloads a durable request after effect and before attestation, then completes only after all predecessors', async t => {
  const directory = worktreeTemp(t);
  const row = queueRow();
  const events = [];
  const queue = { exclusive: async (id, callback) => { assert.equal(id, requestId); return callback(); }, read: async () => row,
    scope: async (id, system) => ({ requestId: id, principal, system }),
    transition: async (id, system, event, note) => {
      assert.equal(id, requestId);
      events.push([system, event, note]);
      row.steps[system] = { start: 'running', verified: 'done' }[event];
      if (system === 'principal' && event === 'verified') row.state = 'completed';
      return row.steps[system];
    } };
  let writes = 0;
  const run = { queue, requestId, system: 'drive', openJournal: () => checkpoint(directory, requestId),
    effects: { drive: async ({ saved, save }) => {
      if (!saved.captured) { saved.captured = true; save(); }
      assert.ok(saved.captured);
      if (!writes) writes++;
      return writes === 1;
    } } };
  await assert.rejects(runRequest({ ...run, afterEffect: async () => { throw new Error('interrupted'); } }), /interrupted/u);
  assert.equal(row.steps.drive, 'running');
  assert.equal(JSON.parse(readFileSync(join(directory, `${requestId}.json`))).systems.drive.captured, true);
  assert.equal(await runRequest(run), 'done');
  assert.equal(writes, 1);
  assert.deepEqual(readdirSync(directory), [`${requestId}.json`]);
  assert.deepEqual(events, [['drive', 'start', null], ['drive', 'verified', 'external_readback']]);
  await assert.rejects(runRequest({ ...run, system: 'principal' }), /predecessor_pending/u);
  systems.slice(0, -1).forEach(system => { row.steps[system] = 'done'; });
  assert.equal(await runRequest({ ...run, system: 'principal' }), 'completed');
  assert.deepEqual(readdirSync(directory), [`${requestId}.json`]);
});

test('unknown result is blocked, provider pending remains running and metrics contain aggregates only', async () => {
  const row = queueRow();
  const events = [];
  const queue = { exclusive: async (_, next) => next(), read: async () => row,
    scope: async (id, system) => ({ requestId: id, principal, system }),
    transition: async (_id, system, event, note) => {
      events.push([event, note]);
      row.steps[system] = event === 'needs_operator' ? 'blocked' : 'running';
      return row.steps[system];
    } };
  const run = { queue, requestId, system: 'drive', openJournal: () => ({ read: () => ({}) }) };
  await assert.rejects(runRequest({ ...run, effects: { drive: async () => { throw new Pending('provider_waiting'); } } }), /provider_waiting/u);
  assert.equal(row.steps.drive, 'running');
  await assert.rejects(runRequest({ ...run, effects: { drive: async () => { throw new Error('secret upstream response'); } } }));
  assert.deepEqual(events, [['start', null], ['needs_operator', 'effect_unverified']]);
  const now = Date.parse('2026-11-30T00:00:00Z');
  const metrics = queueMetrics([{ ...row, requested_at: '2026-10-30', completes_by: '2026-11-29',
    details: [{ system: 'drive', state: 'blocked', updated_at: '2026-11-30' }] }], now);
  assert.deepEqual([metrics.open, metrics.targetExceeded, metrics.deadlineExceeded, metrics.stalled.drive], [1, 1, 1, 1]);
  assert.ok(!JSON.stringify(metrics).includes(requestId));
});

test('Storage waits out reservations and deletes skill, pet and avatar bytes and versions', async () => {
  const names = new Map([['assistant-skills', [
    { name: `${principal}/a`, version: 'v1' }, { name: `${principal}/a`, version: 'v2', is_delete_marker: true },
  ]], ['account-pets', [{ name: `p/${principal}/b` }]], ['atum-avatars-v1', [
    { name: `assistants/principals/${principal}/assistant/avatar.png`, version: 'avatar-v1' },
  ]]]);
  const deleted = [];
  let wrongScope = false;
  const client = fakeApi((path, method, body) => {
    const bucket = path.split('/').at(-1);
    if (method === 'POST') {
      assert.equal(body.noncurrentVersions, 'include');
      assert.equal(body.deleteMarkers, 'include');
      const objects = wrongScope && bucket === 'assistant-skills'
        ? [{ name: `${person}/peer`, version: 'v9' }] : names.get(bucket).filter(item => item.name.startsWith(body.prefix));
      return { data: { folders: [], objects, hasNext: false } };
    }
    deleted.push(...body.prefixes);
    names.set(bucket, []);
    return { data: [] };
  });
  const apply = storageEffect(client);
  const scope = { writesFenced: true, uploadsSettled: true, legacyAuthId: null, prefixes: [
    { bucket: 'assistant-skills', prefix: `p/${principal}/`, versioning: 'versioned' },
    { bucket: 'assistant-skills', prefix: `${principal}/`, versioning: 'versioned' },
    { bucket: 'account-pets', prefix: `${principal}/`, versioning: 'disabled' },
    { bucket: 'account-pets', prefix: `p/${principal}/`, versioning: 'disabled' },
    { bucket: 'atum-avatars-v1', prefix: `assistants/principals/${principal}/`, versioning: 'versioned' },
  ] };
  await assert.rejects(apply({ principal, scope: { ...scope, uploadsSettled: false } }), /storage_uploads_unsettled/u);
  assert.equal(deleted.length, 0);
  assert.equal(await apply({ principal, scope }), true);
  assert.equal(await apply({ principal, scope }), true);
  assert.deepEqual(deleted, [{ path: `${principal}/a`, versionId: 'v1' }, { path: `${principal}/a`, versionId: 'v2' },
    `p/${principal}/b`, { path: `assistants/principals/${principal}/assistant/avatar.png`, versionId: 'avatar-v1' }]);
  wrongScope = true;
  await assert.rejects(apply({ principal, scope }), /storage_object_scope_mismatch/u);
  assert.equal(deleted.length, 4);
});

test('PostHog waits for event deletion and Sentry deletes only matched replays', async () => {
  const distinct = principal;
  let posthogPresent = true;
  let providerVerified = false;
  let posthogDeletes = 0;
  let replayPresent = true;
  const replayId = 'a'.repeat(32);
  const posthog = fakeApi((path, method, _body, query) => {
    const record = { id: person, distinct_ids: [distinct] };
    if (path.endsWith('/deletion_status')) return { data: { next: null, results: [{ person_uuid: person,
      status: providerVerified ? 'completed' : 'pending', delete_verified_at: providerVerified ? '2026-12-01' : null }] } };
    if (method === 'DELETE') {
      assert.equal(query.get('delete_recordings'), 'true');
      assert.equal(query.get('delete_events'), 'true');
      posthogDeletes++;
      posthogPresent = false;
      return { status: 202 };
    }
    if (path.endsWith('/persons/')) return { data: { next: null, results: posthogPresent ? [record] : [] } };
    return posthogPresent ? { data: record } : { status: 404 };
  });
  const sentry = fakeApi((path, method, _body, query) => {
    if (method === 'DELETE') {
      assert.ok(path.endsWith(`/${replayId}/`));
      replayPresent = false;
      return { status: 204 };
    }
    assert.equal(query.get('query'), `user.id:"${principal}"`);
    return { data: { data: replayPresent ? [{ id: replayId, project_id: '5', user: { id: principal } }] : [] } };
  });
  const apply = telemetryEffect({ posthog, sentry });
  const request = { scope: { ingressFenced: true, retentionPolicy: 'account_deletion_2026_11', inventoryComplete: true,
    posthog: [{ projectId: '7', distinctIds: [distinct] }],
    sentry: [{ organization: 'test', project: 'app', projectId: '5', userId: principal }] }, saved: {}, save() {} };
  await assert.rejects(apply(request), /posthog_erasure_pending/u);
  assert.equal(replayPresent, true);
  providerVerified = true;
  assert.equal(await apply(request), true);
  assert.equal(posthogDeletes, 1);
  assert.equal(replayPresent, false);
});

const absentHome = async target => ({ schemaVersion: 1, homeAbsent: true, peerHomes: 1,
  scopeDigest: computeDriveErasureDigest(target) });

test('Drive sends Reva credentials to private Graph and keeps the proxy probe anonymous', async t => {
  const cloud = await fakeOpenCloud();
  t.after(cloud.close);
  const graphOrigin = 'http://127.0.0.1:9120/';
  const proxyOrigin = 'http://127.0.0.1:9200/';
  const calls = [];
  const config = { ...cloud.config, serviceAccountId: SERVICE_ACCOUNT.id, serviceAccountSecret: SERVICE_ACCOUNT.secret };
  const clients = await openCloudDeletionClients({ config, graphOrigin, proxyOrigin,
    fetcher: async (url, { headers }) => {
      calls.push([url.href, headers['x-access-token'], headers.authorization]);
      return new Response('{}');
    } });
  await clients.graph('/graph/v1.0/users/owner');
  const owner = await clients.ownerClient(cloud.userId);
  await owner('/graph/v1beta1/me/drive/sharedByMe');
  await clients.anonymous('/dav/public-files/old-link');
  assert.deepEqual(cloud.state.calls, ['Authenticate', 'Authenticate']);
  assert.deepEqual(calls, [
    [`${graphOrigin}graph/v1.0/users/owner`, 'private-machine-token', undefined],
    [`${graphOrigin}graph/v1beta1/me/drive/sharedByMe`, 'private-machine-token', undefined],
    [`${proxyOrigin}dav/public-files/old-link`, undefined, undefined],
  ]);
  await assert.rejects(openCloudDeletionClients({ config, graphOrigin: proxyOrigin, proxyOrigin }), /drive_graph_origin_unverified/u);
});

test('Drive revokes root and item permissions, hard-deletes and resumes without a second delete', async () => {
  const spaceId = 'storage$space';
  const rootId = `${spaceId}!space`;
  const itemId = `${spaceId}!file`;
  const drivePath = '/graph/v1beta1/drives/storage%24space';
  const root = `${drivePath}/items/${encodeURIComponent(rootId)}/permissions`;
  const item = `/graph/v1beta1/drives/storage%24space/items/${encodeURIComponent(itemId)}/permissions`;
  let present = true;
  let enabled = true;
  const shares = new Map([[root, ['root-link']], [item, ['person', 'link']]]);
  let deletes = 0;
  let anonymousReads = 0;
  let finishes = 0;
  const graph = fakeApi((path, method, _body, _query, { headers }) => {
    if (method === 'DELETE') {
      deletes++;
      if (headers.prefer) present = false;
      else enabled = false;
      return { status: 204 };
    }
    if (!present) return { status: 404, data: { error: { code: 'itemNotFound' } } };
    if (path.endsWith('/drive')) return { data: { id: spaceId, driveType: 'personal', root: { id: spaceId }, owner: { user: { id: 'user' } } } };
    return { data: { id: 'user', onPremisesSamAccountName: subject, accountEnabled: enabled } };
  });
  const owner = fakeApi((path, method) => {
    if (method === 'DELETE') {
      const slash = path.lastIndexOf('/');
      const resource = path.slice(0, slash);
      assert.ok(shares.has(resource), 'the provider supports only the item permission DELETE route for personal roots');
      shares.set(resource, shares.get(resource).filter(id => id !== path.slice(slash + 1)));
      return { status: 204 };
    }
    if (path.endsWith('sharedByMe')) {
      const value = [];
      if (shares.get(root).length) value.push({ id: rootId, root: {} });
      if (shares.get(item).length) value.push({ id: itemId, parentReference: { driveId: spaceId } });
      return { data: { value } };
    }
    if (!shares.has(path)) return { status: 400, data: { error: { code: 'invalidRequest', message: 'invalid itemID' } } };
    const value = shares.get(path).map(id => ({ id,
      ...(id.endsWith('link') && { link: { webUrl: `https://drive.invalid/s/${id}` } }),
    }));
    return { data: value.length ? { value } : { '@libre.graph.permissions.actions.allowedValues': [] } };
  });
  const probe = fakeApi((path, method, _body, _query, { headers }) => {
    assert.match(path, /\/public-files\/(link|root-link)$/u);
    assert.equal(method, 'PROPFIND');
    assert.equal(headers.authorization, undefined);
    anonymousReads++;
    return { status: [...shares.values()].flat().includes(path.split('/').at(-1)) ? 207 : 404 };
  }, 'drive_probe', { authorization: 'must-not-be-sent' });
  let spaceClear = false;
  const apply = driveEffect({ graph, ownerClient: async () => owner, anonymous: probe, ingress: probe, linkOrigin: 'https://drive.invalid/',
    purgeUploads: async target => ({ schemaVersion: 1, purgedCount: 0, remainingForScope: 0,
      remainingForSpace: spaceClear ? 0 : 1, scopeDigest: computeDriveWritePurgeDigest(target) }), verifyErasure: absentHome });
  const request = { requestId, scope: { drive: { state: 'deleting', userId: 'user', username: subject, spaceId,
    mountsRevoked: true, grantsRevoked: true, ingressFenced: true } }, saved: {
    identity: [subject, 'user', spaceId], sharesRevoked: false,
    shares: [`${drivePath}/root/permissions`, `${drivePath}/items/storage%24space/permissions`]
      .map(path => ({ path, id: 'root-link', link: 'root-link' })),
  }, save() {},
    queue: {
      driveWriteScope: async () => ({ requestId, spaceId, sessionIds: [], replayGeneration: 'initial',
        latestFinalizeDeadlineMs: null, readyForPurge: true }),
      driveWriteAttest: async (_, receipt) => ({ verified: true, remainingUnverified: 0,
        replayGeneration: 'initial', scopeDigest: receipt.scopeDigest }),
      finishDrive: async id => { assert.equal(id, requestId); finishes++; return { state: 'deleted', projectionsEmpty: true, mountsRevoked: true }; } } };
  await assert.rejects(apply(request), Pending);
  assert.deepEqual([deletes, finishes], [0, 0]);
  spaceClear = true;
  assert.equal(await apply(request), true);
  assert.equal(await apply(request), true);
  assert.deepEqual([...shares.values()], [[], []]);
  assert.deepEqual([deletes, finishes, anonymousReads], [2, 2, 24]);
});

test('Matrix captures previously left rooms, rejects reported redaction failure, and keeps peer events', async () => {
  const userId = '@synthetic:matrix.test';
  const room = '!left:matrix.test';
  const target = { sender: userId, type: 'm.room.message', event_id: '$target', content: { body: 'target fixture' } };
  const survivor = { sender: '@survivor:matrix.test', type: 'm.room.message', event_id: '$survivor', content: { body: 'peer fixture' } };
  let status = 'scheduled';
  const synapse = fakeApi((path, method, body) => {
    if (path.includes('/suspend/')) return { data: { [`user_${userId}_suspended`]: true } };
    if (path.endsWith('/memberships')) return { data: { memberships: { [room]: 'leave' } } };
    if (path.endsWith('/messages')) return { data: { chunk: [target, survivor] } };
    if (path.endsWith('/state')) return { data: { state: [] } };
    if (path.includes('/redact_status/')) return { data: { status, failed_redactions: status === 'complete' ? { $target: 'private reason' } : {} } };
    if (path.endsWith('/redact')) {
      assert.equal(method, 'POST');
      assert.deepEqual(body, { rooms: [room], limit: 1, use_admin: false });
      return { data: { redact_id: 'task' } };
    }
    if (path.includes('/users/')) return { data: { name: userId, suspended: true, deactivated: false } };
    return { data: { public: false } };
  });
  const mas = fakeApi((path, method) => {
    assert.equal(method, 'GET', 'deactivation must follow room verification');
    assert.equal(path, `/api/admin/v1/users/${subject}`);
    return { data: { data: { id: subject, attributes: { username: 'synthetic' } } } };
  });
  const apply = matrixEffect({ synapse, serverName: 'matrix.test', mas });
  const request = { requestId, scope: { accounts: [{ subject, userId }] }, saved: {}, save() {} };
  await assert.rejects(apply(request), /matrix_redaction_pending/u);
  assert.deepEqual(request.saved.rooms.map(entry => [entry.room, entry.events.map(event => event.id)]), [[room, ['$target']]]);
  assert.ok(!JSON.stringify(request.saved).includes('target fixture'));
  status = 'complete';
  await assert.rejects(apply(request), /matrix_redaction_failed/u);
  assert.equal(survivor.content.body, 'peer fixture');
});

test('Matrix validates every MAS subject and Synapse MXID before any mutation', async () => {
  let mutations = 0;
  const other = subject.replace(/A$/u, 'B');
  const mas = fakeApi((path, method) => {
    mutations += Number(method !== 'GET');
    const id = path.split('/').at(-1);
    return { data: { data: { id, attributes: { username: id === subject ? 'owner' : 'unrelated' } } } };
  });
  const synapse = fakeApi((path, method) => {
    mutations += Number(method !== 'GET');
    return { data: { name: decodeURIComponent(path.split('/').at(-1)), deactivated: false } };
  });
  const run = matrixEffect({ mas, synapse, serverName: 'matrix.test' });
  await assert.rejects(run({ requestId, scope: { accounts: [
    { subject, userId: '@owner:matrix.test' }, { subject: other, userId: '@owned-agent:matrix.test' },
  ] }, saved: {}, save() {} }), /mas_user_mismatch/u);
  assert.equal(mutations, 0);
});

test('Matrix starts a private purge only after a verified absent or settled delete job', async () => {
  const userId = '@owner:matrix.test';
  const room = '!private:matrix.test';
  const state = [
    { event_id: '$create', type: 'm.room.create', state_key: '', content: { 'm.federate': false } },
    { event_id: '$join', type: 'm.room.join_rules', state_key: '', content: { join_rule: 'invite' } },
    { event_id: '$history', type: 'm.room.history_visibility', state_key: '', content: { history_visibility: 'joined' } },
  ].map(event => ({ ...event, sender: userId }));
  let errcode = 'M_UNKNOWN';
  let deletes = 0;
  const synapse = fakeApi((path, method, body) => {
    if (path.endsWith('/memberships')) return { data: { memberships: { [room]: 'join' } } };
    if (path.endsWith('/messages')) return { data: { chunk: state } };
    if (path.endsWith('/state')) return { data: { state } };
    if (path.endsWith('/delete_status')) return deletes
      ? { data: { results: [{ status: 'active' }] } }
      : { status: 404, data: { errcode } };
    if (path.includes('/users/')) return { data: { name: userId, suspended: true, deactivated: false } };
    if (method === 'DELETE') {
      assert.deepEqual(body, { block: true, purge: true });
      deletes++;
      return { data: { delete_id: 'task' } };
    }
    return { data: { public: false } };
  });
  const mas = fakeApi(() => ({ data: { data: { id: subject, attributes: { username: 'owner' } } } }));
  const run = matrixEffect({ mas, synapse, serverName: 'matrix.test' });
  const request = { requestId, scope: { accounts: [{ subject, userId }] }, saved: {}, save() {} };
  await assert.rejects(run(request), /matrix_purge_status_unverified/u);
  assert.equal(deletes, 0);
  errcode = 'M_NOT_FOUND';
  await assert.rejects(run(request), /matrix_purge_pending/u);
  await assert.rejects(run(request), /matrix_purge_pending/u);
  assert.equal(deletes, 1);
});

test('Matrix handover uses exact redaction and blocks if preserved current state becomes historical', async () => {
  const userId = '@owner:matrix.test';
  const peer = '@peer:matrix.test';
  const room = '!handover:matrix.test';
  const ownedState = (type, id, content) => ({ type, event_id: id, sender: userId, state_key: '', content });
  const name = ownedState('m.room.name', '$name', { name: 'Keep' });
  const state = [
    name,
    ownedState('m.room.create', '$create', { 'm.federate': false }),
    ownedState('m.room.join_rules', '$joinRules', { join_rule: 'invite' }),
    ownedState('m.room.history_visibility', '$history', { history_visibility: 'joined' }),
    { type: 'm.room.member', event_id: '$peer', sender: peer, state_key: peer, content: { membership: 'join' } },
    { type: 'm.room.power_levels', event_id: '$power', sender: peer, state_key: '', content: { users: { [peer]: 100 } } },
  ];
  const message = { type: 'm.room.message', event_id: '$message', sender: userId, content: { body: 'Erase' } };
  const history = [...state, message];
  let redactions = 0;
  const synapse = fakeApi((path, method) => {
    if (path.endsWith('/state')) return { data: { state } };
    if (path.endsWith('/messages')) return { data: { chunk: history } };
    if (path.endsWith('/memberships')) return { data: { memberships: { [room]: 'leave' } } };
    if (path.endsWith('/users/%40owner%3Amatrix.test')) return { data: { name: userId, deactivated: false, suspended: true } };
    if (method === 'PUT') {
      assert.match(path, /^\/_matrix\/client\/v3\/rooms\/.*\/redact\/%24message\//u);
      redactions++;
      return { data: {} };
    }
    assert.equal(method, 'GET', 'the surviving member rules out a room purge or bulk redaction');
    return { data: { public: false } };
  });
  const mas = fakeApi((_, method) => {
    assert.equal(method, 'GET', 'loss of current state blocks deactivation');
    return { data: { data: { id: subject, attributes: { username: 'owner' } } } };
  });
  const run = matrixEffect({ mas, synapse, serverName: 'matrix.test' });
  const accounts = [{ subject, userId }];
  const request = { requestId, scope: { accounts, sharedState: { [room]: 'preserve' } }, saved: {}, save() {} };
  await assert.rejects(run({ ...request, scope: { accounts } }), /matrix_shared_state_disposition_missing/u);
  await assert.rejects(run(request), /matrix_redaction_readback_pending/u);
  assert.deepEqual(request.saved.rooms[0].preserved, ['$name', '$power']);
  state.shift(); // The old event is still in history and must never be redacted.
  await assert.rejects(run(request), /matrix_preserved_state_changed/u);
  assert.equal(redactions, 1);
});

test('Matrix replay checks newer erasure and retires older Synapse state while preserving handover state', async () => {
  const userId = '@owner:matrix.test';
  const room = '!handover:matrix.test';
  const peer = '@continuing:matrix.test';
  const name = { type: 'm.room.name', state_key: '', sender: userId, event_id: '$name', content: { name: 'Kept name' } };
  const topic = { type: 'm.room.topic', state_key: '', sender: userId, event_id: '$topic', content: { topic: 'Kept topic' } };
  const accounts = [{ subject, userId }];
  let masMissing = false;
  let masSessionsRemaining = false;
  let accountDataRemaining = false;
  let erased = true;
  let suspended = false;
  let deactivations = 0;
  let scans = 0;
  const mas = fakeApi((path, method) => {
    assert.equal(method, 'GET');
    if (path.endsWith(subject)) return masMissing
      ? { status: 404, data: { errors: [{ title: `User ID ${subject} not found` }] } }
      : { data: { data: { id: subject, attributes: { username: 'owner', deactivated_at: '2026-11-30' } } } };
    const data = masSessionsRemaining && path.endsWith('/personal-sessions') ? [{ id: 'pending-session' }] : [];
    return { data: { data, links: {} } };
  });
  const synapse = fakeApi((path, method) => {
    if (path.includes('/suspend/')) {
      assert.equal(erased, false);
      suspended = true;
      return { data: { [`user_${userId}_suspended`]: true } };
    }
    if (path.includes('/deactivate/')) {
      assert.equal(method, 'POST');
      deactivations++;
      erased = true;
      return { data: {} };
    }
    if (path.includes('/redact')) assert.fail('shared state was sent for redaction');
    if (path.endsWith('/state')) return { data: { state: [name, topic] } };
    if (path.endsWith('/messages')) {
      scans++;
      return { data: { chunk: [name, topic, { sender: peer, type: 'm.room.message', content: { body: 'peer' } }] } };
    }
    if (path.endsWith('/memberships')) return { data: { memberships: { [room]: erased ? 'leave' : 'join' } } };
    if (path.endsWith('/devices')) return { data: { devices: [] } };
    if (path.endsWith('/pushers')) return { data: { pushers: [] } };
    if (path.endsWith('/accountdata')) return { data: { account_data: { global: accountDataRemaining ? { fixture: {} } : {}, rooms: {} } } };
    if (path.endsWith('/media')) return { data: { media: [], total: 0 } };
    if (path.includes('/users/')) return { data: { name: userId, deactivated: erased, erased, suspended,
      displayname: null, avatar_url: null, threepids: [], external_ids: [] } };
    return { data: { public: false } };
  });
  const run = matrixEffect({ mas, synapse, serverName: 'matrix.test' });
  const request = { requestId, scope: { accounts, sharedState: { [room]: 'preserve' } }, saved: {}, save() {}, replay: true };
  await assert.rejects(run({ ...request, scope: { accounts } }), /matrix_shared_state_disposition_missing/u);
  assert.equal(await run(request), true, 'already-erased accounts are verified without another deactivation');
  assert.equal(deactivations, 0);
  const readsOnErasedSnapshot = scans;
  erased = false;
  masSessionsRemaining = true;
  await assert.rejects(run(request), error => error instanceof Pending && error.message === 'mas_sessions_or_email_remaining');
  assert.equal(deactivations, 0, 'allow MAS to settle before falling back to Synapse deactivation');
  masSessionsRemaining = false;
  masMissing = true;
  accountDataRemaining = true;
  await assert.rejects(run(request), error => error instanceof Pending && error.message === 'matrix_account_data_remaining');
  assert.equal(deactivations, 1);
  accountDataRemaining = false;
  assert.equal(await run(request), true);
  assert.ok(scans > readsOnErasedSnapshot);
  assert.equal(deactivations, 1);
  assert.equal(name.content.name, 'Kept name');
  assert.equal(topic.content.topic, 'Kept topic');
});

test('brain verifies dedicated database binding and terminal withdrawal after a lost drop response', async t => {
  const root = worktreeTemp(t);
  let present = true;
  let forgotten = false;
  let drops = 0;
  const adminUrl = 'postgres://maintenance@localhost/postgres';
  const accountUrl = 'postgres://brain@localhost/only_this_brain';
  const connect = url => {
    const sql = async (template) => {
      if (typeof template === 'string') return { identifier: template };
      const query = template.join('?');
      if (query.startsWith('drop database')) {
        assert.equal(url, adminUrl);
        drops++;
        present = false;
        throw new Error('lost connection after effect');
      }
      if (!present) return [];
      return url === adminUrl ? [{ oid: '874', datistemplate: false }] : [{ principal, oid: '874' }];
    };
    sql.end = async () => {};
    return sql;
  };
  const runtimeModule = async () => ({ readRuntimeConfig: async () => ({ root, accounts: { [principal]: { databaseUrl: accountUrl } } }),
    createConfiguredRuntime: async () => ({ close: async () => {},
      control: { read: async () => forgotten && { state: 'forgotten', withdrawalId: requestId } },
      pool: { setMemory: async (id, action) => {
        assert.equal(id, principal);
        assert.equal(action, 'forget');
        forgotten = true;
        return { state: 'forgotten', withdrawalId: requestId, cleanup: { journal: 'withdrawn' } };
      } } }) });
  const apply = knowledgeEffect({ maintenanceUrl: adminUrl, connect, runtimeModule });
  const request = { principal, scope: { binding: 'bound', writesFenced: true, fencedUnits: brainWriterUnits(principal) }, saved: {}, save() {} };
  await assert.rejects(apply(request), /lost connection/u);
  assert.equal(await apply(request), true);
  assert.equal(drops, 1);
});

test('brain never-bound deletion verifies absent binding, null control, and no leftover files', async t => {
  const root = worktreeTemp(t);
  chmodSync(root, 0o700);
  const configPath = join(root, 'brain-config.json');
  writeFileSync(configPath, JSON.stringify({
    version: 1,
    root,
    controlDatabaseUrl: 'postgres://control@localhost/control_db',
    accounts: {},
  }), { mode: 0o600 });
  chmodSync(configPath, 0o600);
  let controlRow = null;
  const { readRuntimeConfig, createConfiguredRuntime } = await import('../../packages/drive-brain/src/knowledge-erasure.mjs');
  const runtimeModule = async () => ({
    readRuntimeConfig,
    createConfiguredRuntime: (path) => createConfiguredRuntime(path, {
      controlFactory: () => ({
        async open() {},
        async read(id) { assert.equal(id, principal); return controlRow; },
        async set() { assert.fail('never_bound must not mutate control'); },
        async close() {},
      }),
    }),
  });
  const apply = knowledgeEffect({ configPath, connect: () => assert.fail('never_bound must not connect to DB'), runtimeModule });
  const request = { principal, scope: { binding: 'never_bound', writesFenced: true, fencedUnits: brainWriterUnits(principal) }, saved: {}, save() {} };
  assert.equal(await apply(request), true);

  controlRow = { owner: principal, state: 'on', revision: 1 };
  await assert.rejects(apply(request), /brain_binding_unverified/u);
  controlRow = null;

  mkdirSync(join(root, principal), { mode: 0o700 });
  await assert.rejects(apply(request), error => error instanceof Pending && error.message === 'brain_files_remaining');
});

test('brain bound deletion uses relocated knowledge-erasure runtime for journal withdrawal, file removal, drop, and interrupted replay', async t => {
  const dir = worktreeTemp(t);
  const root = join(dir, 'brains');
  mkdirSync(root, { mode: 0o700 });
  chmodSync(root, 0o700);
  const accountDir = join(root, principal);
  mkdirSync(accountDir, { mode: 0o700 });
  writeFileSync(join(accountDir, 'account.json'), JSON.stringify({ principal }), { mode: 0o600 });
  const adminUrl = 'postgres://maintenance@localhost/postgres';
  const accountUrl = 'postgres://brain@localhost/only_this_brain';
  const configPath = join(dir, 'brain-config.json');
  writeFileSync(configPath, JSON.stringify({
    version: 1,
    root,
    controlDatabaseUrl: 'postgres://control@localhost/control_db',
    accounts: { [principal]: { databaseUrl: accountUrl } },
  }), { mode: 0o600 });
  chmodSync(configPath, 0o600);

  const journalRecords = [];
  let controlState = { owner: principal, state: 'on', revision: 1 };
  let present = true;
  let drops = 0;
  let failNextDrop = true;
  const connect = url => {
    const sql = async (template) => {
      if (typeof template === 'string') return { identifier: template };
      const query = template.join('?');
      if (query.startsWith('drop database')) {
        assert.equal(url, adminUrl);
        drops++;
        if (failNextDrop) {
          failNextDrop = false;
          throw new Error('interrupted during drop');
        }
        present = false;
        return [];
      }
      if (!present) return [];
      return url === adminUrl ? [{ oid: '912', datistemplate: false }] : [{ principal, oid: '912' }];
    };
    sql.end = async () => {};
    return sql;
  };
  const { readRuntimeConfig, createConfiguredRuntime } = await import('../../packages/drive-brain/src/knowledge-erasure.mjs');
  const runtimeModule = async () => ({
    readRuntimeConfig,
    createConfiguredRuntime: (path) => createConfiguredRuntime(path, {
      controlFactory: () => ({
        async open() {},
        async read() { return controlState; },
        async set(owner, action) {
          assert.equal(owner, principal);
          assert.equal(action, 'forget');
          controlState = {
            owner: principal,
            state: 'forgotten',
            revision: 2,
            withdrawalId: requestId,
            forgottenAt: 1_792_483_200_000,
            cleanup: { journal: 'withdrawn' },
          };
          return controlState;
        },
        async close() {},
      }),
      journalFactory: () => ({
        async open() { return structuredClone(journalRecords); },
        async append(records) { journalRecords.push(...structuredClone(records)); },
        async close() {},
      }),
    }),
  });
  const apply = knowledgeEffect({ configPath, maintenanceUrl: adminUrl, connect, runtimeModule });
  const saved = {};
  let saves = 0;
  const req = { principal, scope: { binding: 'bound', writesFenced: true, fencedUnits: brainWriterUnits(principal) }, saved, save() { saves++; } };
  await assert.rejects(apply(req), /interrupted during drop/u);
  assert.equal(saves, 1);
  assert.equal(saved.database.name, 'only_this_brain');
  assert.equal(journalRecords.length, 1);
  assert.equal(journalRecords[0].type, 'withdraw');
  assert.equal(journalRecords[0].scope.kind, 'account');
  assert.deepEqual(readdirSync(root), [], 'account directory removed during forget');

  assert.equal(await apply(req), true);
  assert.equal(drops, 2);
  assert.equal(journalRecords.length, 1, 'interrupted resume does not duplicate journal withdrawal');

  // Replay after full drop and empty checkpoint still verifies terminal withdrawal and absent files.
  assert.equal(await apply({ principal, scope: { binding: 'bound', writesFenced: true, fencedUnits: brainWriterUnits(principal) }, saved: {}, save() {}, replay: true }), true);
});

test('brain S10 erasure fences atum-gdrive-index@ timer/service and blocks DROP while gdrive.lock is held', async t => {
  const dir = worktreeTemp(t);
  const root = join(dir, 'brains');
  mkdirSync(root, { mode: 0o700 });
  chmodSync(root, 0o700);
  const accountDir = join(root, principal);
  mkdirSync(accountDir, { mode: 0o700 });
  writeFileSync(join(accountDir, 'account.json'), JSON.stringify({ principal }), { mode: 0o600 });
  const adminUrl = 'postgres://maintenance@localhost/postgres';
  const accountUrl = 'postgres://brain@localhost/only_this_brain';
  const configPath = join(dir, 'brain-config.json');
  writeFileSync(configPath, JSON.stringify({
    version: 1,
    root,
    controlDatabaseUrl: 'postgres://control@localhost/control_db',
    accounts: { [principal]: { databaseUrl: accountUrl } },
  }), { mode: 0o600 });
  chmodSync(configPath, 0o600);

  let present = true;
  let drops = 0;
  let controlState = { owner: principal, state: 'on', revision: 1 };
  const connect = url => {
    const sql = async (template) => {
      if (typeof template === 'string') return { identifier: template };
      const query = template.join('?');
      if (query.startsWith('drop database')) {
        drops += 1;
        present = false;
        return [];
      }
      if (!present) return [];
      return url === adminUrl ? [{ oid: '915', datistemplate: false }] : [{ principal, oid: '915' }];
    };
    sql.end = async () => {};
    return sql;
  };
  const { readRuntimeConfig, createConfiguredRuntime } = await import('../../packages/drive-brain/src/knowledge-erasure.mjs');
  const runtimeModule = async () => ({
    readRuntimeConfig,
    createConfiguredRuntime: path => createConfiguredRuntime(path, {
      controlFactory: () => ({
        async open() {},
        async read() { return controlState; },
        async set() {
          controlState = {
            owner: principal,
            state: 'forgotten',
            revision: 2,
            withdrawalId: requestId,
            forgottenAt: 1_792_483_200_000,
            cleanup: { journal: 'withdrawn' },
          };
          return controlState;
        },
        async close() {},
      }),
      journalFactory: () => ({
        async open() { return []; },
        async append() {},
        async close() {},
      }),
    }),
  });

  const systemctlCalls = [];
  let gdriveServiceActive = false;
  const systemctl = async (args) => {
    systemctlCalls.push(args);
    if (args[0] === 'is-active' && args[1] === `atum-gdrive-index@${principal}.service` && gdriveServiceActive) {
      return { ok: true, stdout: 'active\n' };
    }
    return { ok: true, stdout: 'inactive\n' };
  };

  const apply = knowledgeEffect({
    configPath,
    maintenanceUrl: adminUrl,
    connect,
    runtimeModule,
    systemctl,
    drainTimeoutMs: 120,
  });

  // 1. scope.fencedUnits missing atum-gdrive-index@ units must fail closed.
  await assert.rejects(
    apply({
      principal,
      scope: {
        binding: 'bound',
        writesFenced: true,
        fencedUnits: [`atum-drive-brain@${principal}.service`, `atum-drive-sync@${principal}.timer`],
      },
      saved: {},
      save() {},
    }),
    /brain_scope_unverified/u,
  );

  // 2. Active atum-gdrive-index@ service must defer with Pending('brain_writer_unit_active') before DB drop.
  gdriveServiceActive = true;
  await assert.rejects(
    apply({ principal, scope: { binding: 'bound', writesFenced: true, fencedUnits: brainWriterUnits(principal) }, saved: {}, save() {} }),
    error => error instanceof Pending && error.message === 'brain_writer_unit_active',
  );
  assert.equal(drops, 0);
  gdriveServiceActive = false;

  // 3. Live gdrive.lock held by a concurrent gdrive-sync must block erasure with Pending('brain_gdrive_writer_active')!
  const gdriveLock = await acquireFileLock(join(accountDir, 'gdrive.lock'), { heldErrorCode: 'gdrive_lock_held' });
  try {
    await assert.rejects(
      apply({ principal, scope: { binding: 'bound', writesFenced: true, fencedUnits: brainWriterUnits(principal) }, saved: {}, save() {} }),
      error => error instanceof Pending && error.message === 'brain_gdrive_writer_active',
    );
    assert.equal(drops, 0, 'database must not be dropped while gdrive.lock is held');
  } finally {
    await gdriveLock.release();
  }

  // 4. Once gdrive.lock drains, erasure fences all required units (incl. atum-gdrive-index@.timer & .service) and completes.
  assert.equal(
    await apply({ principal, scope: { binding: 'bound', writesFenced: true, fencedUnits: brainWriterUnits(principal) }, saved: {}, save() {} }),
    true,
  );
  assert.equal(drops, 1);
  const disabledUnits = systemctlCalls.filter(a => a[0] === 'disable').map(a => a[2]);
  for (const required of brainWriterUnits(principal)) {
    assert.ok(disabledUnits.includes(required), `expected systemctl disable --now ${required}`);
  }
});

test('Sol R2 P1 #1: omitting both systemctl and fencedUnits fails closed before DROP, and run.mjs service() wires systemctl writer fence', async t => {
  const dir = worktreeTemp(t);
  const root = join(dir, 'brains');
  mkdirSync(root, { mode: 0o700 });
  chmodSync(root, 0o700);
  const accountDir = join(root, principal);
  mkdirSync(accountDir, { mode: 0o700 });
  writeFileSync(join(accountDir, 'account.json'), JSON.stringify({ principal }), { mode: 0o600 });
  const adminUrl = 'postgres://maintenance@localhost/postgres';
  const accountUrl = 'postgres://brain@localhost/only_this_brain';
  const configPath = join(dir, 'brain-config.json');
  writeFileSync(configPath, JSON.stringify({
    version: 1,
    root,
    controlDatabaseUrl: 'postgres://control@localhost/control_db',
    accounts: { [principal]: { databaseUrl: accountUrl } },
  }), { mode: 0o600 });
  chmodSync(configPath, 0o600);

  let present = true;
  let drops = 0;
  let controlState = { owner: principal, state: 'on', revision: 1 };
  const events = [];
  const connect = url => {
    const sql = async (template) => {
      if (typeof template === 'string') return { identifier: template };
      const query = template.join('?');
      if (query.startsWith('drop database')) {
        events.push('drop_database');
        drops += 1;
        present = false;
        return [];
      }
      if (!present) return [];
      return url === adminUrl ? [{ oid: '916', datistemplate: false }] : [{ principal, oid: '916' }];
    };
    sql.end = async () => {};
    return sql;
  };
  const { readRuntimeConfig, createConfiguredRuntime } = await import('../../packages/drive-brain/src/knowledge-erasure.mjs');
  const runtimeModule = async () => ({
    readRuntimeConfig,
    createConfiguredRuntime: path => createConfiguredRuntime(path, {
      controlFactory: () => ({
        async open() {},
        async read() { return controlState; },
        async set() {
          controlState = {
            owner: principal,
            state: 'forgotten',
            revision: 2,
            withdrawalId: requestId,
            forgottenAt: 1_792_483_200_000,
            cleanup: { journal: 'withdrawn' },
          };
          return controlState;
        },
        async close() {},
      }),
      journalFactory: () => ({
        async open() { return []; },
        async append() {},
        async close() {},
      }),
    }),
  });

  // (a) Omitting BOTH systemctl and scope.fencedUnits (even with writesFenced: true) MUST fail closed before DROP.
  const unfencedApply = knowledgeEffect({ configPath, maintenanceUrl: adminUrl, connect, runtimeModule });
  await assert.rejects(
    unfencedApply({ principal, scope: { binding: 'bound', writesFenced: true }, saved: {}, save() {} }),
    error => error instanceof Pending && error.message === 'brain_writers_not_fenced',
  );
  assert.equal(drops, 0, 'DROP DATABASE must never run when neither systemctl nor fencedUnits is supplied');

  // (b) run.mjs's real service('knowledge', ...) wiring runs systemctl writer fence BEFORE DROP DATABASE.
  const prevConfig = process.env.ATUM_DELETION_BRAIN_CONFIG;
  const prevMaint = process.env.ATUM_DELETION_BRAIN_MAINTENANCE_URL;
  process.env.ATUM_DELETION_BRAIN_CONFIG = configPath;
  process.env.ATUM_DELETION_BRAIN_MAINTENANCE_URL = adminUrl;
  try {
    const fenced = [];
    const wiredApply = await runService('knowledge', connect, async () => {}, {
      runtimeModule,
      systemctl: async (args) => {
        events.push(`systemctl:${args[0]}:${args.at(-1)}`);
        if (args[0] === 'disable') fenced.push(args.at(-1));
        return { ok: true, code: 0, stdout: 'inactive\n', stderr: '' };
      },
    });
    assert.equal(
      await wiredApply({ principal, scope: { binding: 'bound', writesFenced: true }, saved: {}, save() {} }),
      true,
    );
    assert.equal(drops, 1);
    for (const unit of brainWriterUnits(principal)) {
      assert.ok(fenced.includes(unit), `run.mjs service() must disable ${unit}`);
    }
    const dropIdx = events.indexOf('drop_database');
    const lastFenceIdx = events.findLastIndex(e => e.startsWith('systemctl:'));
    assert.ok(dropIdx > 0 && lastFenceIdx < dropIdx, 'systemctl writer fence must execute before DROP DATABASE');
  } finally {
    if (prevConfig === undefined) delete process.env.ATUM_DELETION_BRAIN_CONFIG;
    else process.env.ATUM_DELETION_BRAIN_CONFIG = prevConfig;
    if (prevMaint === undefined) delete process.env.ATUM_DELETION_BRAIN_MAINTENANCE_URL;
    else process.env.ATUM_DELETION_BRAIN_MAINTENANCE_URL = prevMaint;
  }
});

test('RD-9 §6 & Binding Amendment E: Drive staged-upload purge gates user/space erasure and enforces scoped canonical digest', async () => {
  const spaceId = '1284d238-aa92-42ce-bdc4-0b0000009157$aaaaaaaa-0644-4000-8000-00000000000a';
  const userPath = '/graph/v1.0/users/user-rd9';
  let userDeletes = 0;
  let finishes = 0;
  let nowMs = 1_700_000_000_000;

  const makeGraph = () => {
    let state = 'enabled';
    return fakeApi((path, method, _body, _query, { headers }) => {
      if (path === userPath && method === 'GET') {
        if (state === 'purged') return { status: 404, data: { error: { code: 'resourceNotFound' } } };
        return { data: { id: 'user-rd9', onPremisesSamAccountName: subject, accountEnabled: state === 'enabled' } };
      }
      if (path === `${userPath}/drive`) {
        return { data: { id: spaceId, driveType: 'personal', owner: { user: { id: 'user-rd9' } }, root: { id: spaceId } } };
      }
      if (path === userPath && method === 'DELETE') {
        userDeletes++;
        state = headers.prefer === 'purge' ? 'purged' : 'disabled';
        return { status: 204 };
      }
      if (path.startsWith('/graph/v1.0/drives/')) {
        return { status: 404, data: { error: { code: 'itemNotFound' } } };
      }
      return { status: 404 };
    });
  };
  const owner = fakeApi(path => path.endsWith('sharedByMe') ? { data: { value: [] } } : { data: { '@libre.graph.permissions.actions.allowedValues': [] } });
  const probe = fakeApi(() => ({ status: 404 }));

  const sessions = ['sess-z', 'sess-a'];
  let latestFinalizeDeadlineMs = nowMs + 60_000;
  let attestedDigest = null;

  const baseQueue = () => ({
    driveWriteScope: async id => {
      assert.equal(id, requestId);
      return {
        requestId,
        replayGeneration: 'initial',
        spaceId,
        sessionIds: ['sess-a', 'sess-z'],
        unverifiedRowCount: 2,
        latestFinalizeDeadlineMs,
        readyForPurge: nowMs > latestFinalizeDeadlineMs + 10_000,
      };
    },
    driveWriteAttest: async (id, receipt) => {
      assert.equal(id, requestId);
      const expected = computeDriveWritePurgeDigest({ requestId, replayGeneration: 'initial', spaceId, sessionIds: sessions });
      if (receipt.scopeDigest !== expected || receipt.remainingForScope !== 0 || receipt.remainingForSpace !== 0) {
        throw new Error('account_deletion_drive_write_digest_mismatch');
      }
      attestedDigest = receipt.scopeDigest;
      return { verified: true, purgedCount: 2, remainingUnverified: 0, replayGeneration: 'initial', scopeDigest: expected };
    },
    finishDrive: async id => {
      assert.equal(id, requestId);
      finishes++;
      return { state: 'deleted', projectionsEmpty: true, mountsRevoked: true };
    },
  });

  const makeReq = (queue = baseQueue()) => ({
    requestId,
    scope: {
      drive: {
        state: 'deleting', userId: 'user-rd9', username: subject, spaceId,
        mountsRevoked: true, grantsRevoked: true, ingressFenced: true,
      },
    },
    saved: {},
    save() {},
    queue,
  });

  // 1. Active finalizer deadline -> Pending (zero user deletes, zero tombstones)
  const applyPendingFin = driveEffect({
    graph: makeGraph(), ownerClient: async () => owner, anonymous: probe, ingress: probe,
    linkOrigin: 'https://drive.invalid/', now: () => nowMs,
    purgeUploads: async () => { throw new Error('must_not_run_before_deadline'); }, verifyErasure: absentHome,
  });
  await assert.rejects(
    applyPendingFin(makeReq()),
    err => err instanceof Pending && err.message === 'drive_write_finalizer_pending',
  );
  assert.deepEqual([userDeletes, finishes], [0, 0]);

  // Move clock past finalize deadline + 10s margin
  nowMs = latestFinalizeDeadlineMs + 15_000;

  // 2. Host purge skipped (lock held) or failed (OpenCloud stopped / command error / session remaining) -> Pending!
  for (const label of ['lock_held', 'opencloud_stopped', 'clean_failed', 'session_remaining']) {
    const purger = createHostUploadPurger({
      opsScript: '/fake/ops.sh',
      execFile: async () => {
        if (label === 'session_remaining') {
          return { stdout: 'DRIVE_UPLOAD_PURGE_RECEIPT {"schemaVersion":1,"purgedCount":2,"remainingForScope":1,"remainingForSpace":1,"scopeDigest":"' + '0'.repeat(64) + '"}\n' };
        }
        throw new Error(`host_failed_${label}`);
      },
    });
    const apply = driveEffect({
      graph: makeGraph(), ownerClient: async () => owner, anonymous: probe, ingress: probe,
      linkOrigin: 'https://drive.invalid/', now: () => nowMs, purgeUploads: purger, verifyErasure: absentHome,
    });
    await assert.rejects(
      apply(makeReq()),
      err => err instanceof Pending && err.message === 'drive_write_purge_pending',
      label,
    );
    assert.deepEqual([userDeletes, finishes], [0, 0], `must not erase user/space on ${label}`);
  }

  // 3. A wrong-scope receipt or SQL attestation failure must remain retryable.
  const wrongDigest = computeDriveWritePurgeDigest({
    requestId: '00000000-0000-4000-8000-999999999999',
    replayGeneration: 'initial',
    spaceId,
    sessionIds: sessions,
  });
  const badScopePurger = createHostUploadPurger({
    opsScript: '/fake/ops.sh',
    execFile: async () => ({
      stdout: `DRIVE_UPLOAD_PURGE_RECEIPT ${JSON.stringify({
        schemaVersion: 1, purgedCount: 2, remainingForScope: 0, remainingForSpace: 0, scopeDigest: wrongDigest,
      })}\n`,
    }),
  });
  const applyBadScope = driveEffect({
    graph: makeGraph(), ownerClient: async () => owner, anonymous: probe, ingress: probe,
    linkOrigin: 'https://drive.invalid/', now: () => nowMs, purgeUploads: badScopePurger, verifyErasure: absentHome,
  });
  await assert.rejects(applyBadScope(makeReq()), Pending);
  assert.deepEqual([userDeletes, finishes], [0, 0]);

  // 4. Parser rejects extra raw IDs/names in receipt
  assert.equal(
    parseDriveUploadPurgeReceipt(`DRIVE_UPLOAD_PURGE_RECEIPT ${JSON.stringify({
      schemaVersion: 1, purgedCount: 2, remainingForScope: 0, remainingForSpace: 0, scopeDigest: wrongDigest, sessionIds: ['sess-a'],
    })}\n`),
    null,
  );

  // 5. Successful host purge with exact scoped canonical SHA-256 digest -> attests, then completes Drive erasure!
  const goodDigest = computeDriveWritePurgeDigest({ requestId, replayGeneration: 'initial', spaceId, sessionIds: sessions });
  const goodPurger = createHostUploadPurger({
    opsScript: '/fake/ops.sh',
    execFile: async (_cmd, _args, opts) => {
      assert.equal(opts.env.ATUM_PURGE_REQUEST_ID, requestId);
      assert.equal(opts.env.ATUM_PURGE_REPLAY_GENERATION, 'initial');
      assert.equal(opts.env.ATUM_PURGE_SPACE_ID, spaceId);
      assert.equal(opts.env.ATUM_PURGE_SESSION_IDS, 'sess-a,sess-z');
      return {
        stdout: `DRIVE_UPLOAD_PURGE_RECEIPT ${JSON.stringify({
          schemaVersion: 1, purgedCount: 2, remainingForScope: 0, remainingForSpace: 0, scopeDigest: goodDigest,
        })}\n`,
      };
    },
  });
  const req = makeReq();
  const applyOk = driveEffect({
    graph: makeGraph(), ownerClient: async () => owner, anonymous: probe, ingress: probe,
    linkOrigin: 'https://drive.invalid/', now: () => nowMs, purgeUploads: goodPurger, verifyErasure: absentHome,
  });
  await assert.rejects(applyOk(makeReq({ ...baseQueue(), driveWriteAttest: async () => {
    throw new Error('account_deletion_drive_write_digest_mismatch');
  } })), Pending);
  assert.deepEqual([userDeletes, finishes], [0, 0]);
  assert.equal(await applyOk(req), true);
  assert.equal(attestedDigest, goodDigest);
  assert.equal(req.saved.driveWritePurge.attested, true);
  assert.equal(req.saved.driveWritePurge.scopeDigest, goodDigest);
  assert.deepEqual([userDeletes, finishes], [2, 1]);
});

test('Drive tombstone waits for physical home absence after Graph reads missing, without repeating a delete', async () => {
  const spaceId = '1284d238-aa92-42ce-bdc4-0b0000009157$aaaaaaaa-0000-4000-8000-00000000000a';
  const userId = 'aaaaaaaa-0000-4000-8000-00000000000a';
  const userPath = `/graph/v1.0/users/${userId}`;
  let state = 'enabled';
  const deletes = [];
  const graph = fakeApi((path, method, _body, _query, { headers }) => {
    if (method === 'DELETE') { deletes.push(headers.prefer ?? 'disable'); state = headers.prefer ? 'purged' : 'disabled'; return { status: 204 }; }
    if (state === 'purged') return { status: 404, data: { error: { code: 'itemNotFound' } } };
    if (path === `${userPath}/drive`) return { data: { id: spaceId, driveType: 'personal', root: { id: spaceId }, owner: { user: { id: userId } } } };
    if (path.startsWith('/graph/v1.0/drives/')) return { data: { id: spaceId } };
    return { data: { id: userId, onPremisesSamAccountName: subject, accountEnabled: state === 'enabled' } };
  });
  const owner = fakeApi(path => path.endsWith('sharedByMe') ? { data: { value: [] } } : { data: { '@libre.graph.permissions.actions.allowedValues': [] } });
  const probe = fakeApi(() => ({ status: 404 }));
  let finishes = 0;
  const host = { stdout: '', fail: false, calls: [] };
  const verifyErasure = createHostErasureVerifier({ opsScript: '/fake/ops.sh', execFile: async (cmd, args, { env }) => {
    host.calls.push([cmd, ...args, env.ATUM_ERASURE_REQUEST_ID, env.ATUM_ERASURE_REPLAY_GENERATION, env.ATUM_ERASURE_USER_ID]);
    if (host.fail) throw new Error('DRIVE_HOST_FAILED mode=verify-erasure personal home residue');
    return { stdout: host.stdout };
  } });
  const purgeUploads = async target => ({ schemaVersion: 1, purgedCount: 0, remainingForScope: 0, remainingForSpace: 0,
    scopeDigest: computeDriveWritePurgeDigest(target) });
  const deps = { graph, ownerClient: async () => owner, anonymous: probe, ingress: probe, linkOrigin: 'https://drive.invalid/', purgeUploads };
  const request = { requestId, saved: {}, save() {}, scope: { drive: { state: 'deleting', userId, username: subject, spaceId,
    mountsRevoked: true, grantsRevoked: true, ingressFenced: true } }, queue: {
    driveWriteScope: async () => ({ requestId, spaceId, sessionIds: [], replayGeneration: 'initial', latestFinalizeDeadlineMs: null, readyForPurge: true }),
    driveWriteAttest: async (_, receipt) => ({ verified: true, remainingUnverified: 0, replayGeneration: 'initial', scopeDigest: receipt.scopeDigest }),
    finishDrive: async () => { finishes++; return { state: 'deleted', projectionsEmpty: true, mountsRevoked: true }; } } };
  const pending = err => err instanceof Pending && err.message === 'drive_storage_residue_pending';

  // No verifier wired: fail closed before any Graph mutation.
  await assert.rejects(driveEffect(deps)(request), err => err instanceof Pending && err.message === 'drive_storage_readback_unavailable');
  assert.deepEqual([deletes.length, finishes], [0, 0]);

  const apply = driveEffect({ ...deps, verifyErasure });
  const good = computeDriveErasureDigest({ requestId, replayGeneration: 'initial', userId });
  const line = body => `D3 personal home absent after 0.000s\nDRIVE_ERASURE_READBACK ${JSON.stringify(body)}\n`;
  // Host refusal (residue, missing mount, unsafe ID, unreadable volume, no peer) exits nonzero.
  host.fail = true;
  await assert.rejects(apply(request), pending);
  assert.deepEqual(deletes, ['disable', 'purge'], 'Graph deletion ran once; Graph now reads missing');
  assert.equal(finishes, 0, 'no tombstone while the home may remain');
  host.fail = false;
  // Malformed, wrong-scope, replay-generation, raw-ID-bearing or peerless receipts never tombstone.
  const wrongGeneration = computeDriveErasureDigest({ requestId, replayGeneration: '11111111-2222-4333-8444-555555555555', userId });
  for (const stdout of ['', 'DRIVE_ERASURE_READBACK {', line({ schemaVersion: 1, homeAbsent: false, peerHomes: 1, scopeDigest: good }),
    line({ schemaVersion: 1, homeAbsent: true, peerHomes: 0, scopeDigest: good }),
    line({ schemaVersion: 1, homeAbsent: true, peerHomes: 1, scopeDigest: '0'.repeat(64) }),
    line({ schemaVersion: 1, homeAbsent: true, peerHomes: 1, scopeDigest: wrongGeneration }),
    line({ schemaVersion: 1, homeAbsent: true, peerHomes: 1, scopeDigest: good, userId })]) {
    host.stdout = stdout;
    await assert.rejects(apply(request), pending, stdout);
  }
  assert.equal(parseDriveErasureReceipt(line({ schemaVersion: 1, homeAbsent: true, peerHomes: 1, scopeDigest: good, userId })), null);
  assert.deepEqual([deletes.length, finishes], [2, 0], 'every resumed readback repeats no Graph DELETE');
  // Physical absence for exactly this scope: tombstone once.
  host.stdout = line({ schemaVersion: 1, homeAbsent: true, peerHomes: 3, scopeDigest: good });
  assert.equal(await apply(request), true);
  assert.deepEqual([deletes.length, finishes], [2, 1]);
  assert.deepEqual(host.calls.at(-1), ['bash', '/fake/ops.sh', 'verify-erasure', requestId, 'initial', userId]);
  // Replay of a deleted mapping still reads the volume before re-attesting.
  host.fail = true;
  await assert.rejects(apply({ ...request, replay: true, scope: { drive: { ...request.scope.drive, state: 'deleted' } } }), pending);
  assert.deepEqual([deletes.length, finishes], [2, 1]);
});
