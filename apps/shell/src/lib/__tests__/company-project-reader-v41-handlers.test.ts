import assert from 'node:assert/strict';
import { test, vi } from 'vitest';

vi.mock('server-only', () => ({}));

import { credentialDigest } from '../cloud-execution-authority.ts';
import { MatrixAuthorityError, type MasAuthority } from '../matrix-authority.ts';
import { matrixCompanyProjectReaderController } from '../matrix-company-project-reader-controller.ts';
import type { ProjectSourceCheckpointRead } from '../company-project-source-checkpoint.ts';

const issuer = 'https://reader-v41.test/';
const controller = '76000000-0000-4000-8000-000000000001';
const executor = '76000000-0000-4000-8000-000000000002';
const readerPrincipal = '76000000-0000-4000-8000-000000000003';
const company = '76000000-0000-4000-8000-000000000004';
const project = '76000000-0000-4000-8000-000000000005';
const channel = '76000000-0000-4000-8000-000000000006';
const source = '76000000-0000-4000-8000-000000000007';
const holder = '76000000-0000-4000-8000-000000000008';
const card = '76000000-0000-4000-8000-000000000010';
const fileId = '76000000-0000-4000-8000-000000000011';
const grantId = '76000000-0000-4000-8000-000000000012';
const relative = '76000000-0000-4000-8000-000000000013';
const readerUserId = '@reader:reader-v41.test';
const roomId = '!reader:reader-v41.test';
const leaseToken = 'l'.repeat(64);
const bearer = 'd'.repeat(43);
const sha = 'a'.repeat(64);
const workItem = {
  companyId: company, projectId: project, authorityGeneration: 4, sourceGeneration: 2,
  publicationGeneration: 3, boardRevision: 5, projectionRevision: 2, assignmentEpoch: 1, executorId: executor,
  sources: [
    { kind: 'channel', sourceId: source, channelId: channel, sourceEpoch: 2, publicationGeneration: 3 },
    {
      kind: 'company_file', sourceId: relative, channelId: channel, sourceEpoch: 2, publicationGeneration: 3,
      file: {
        v: 2, company_id: company,
        audience: { kind: 'channel', channel_id: channel, visibility: 'private' },
        file_id: fileId, revision: 1, name: 'brief.md', content_type: 'text/markdown', size: 12, sha256: sha,
      },
    },
  ],
};
const task = {
  cardId: card, cardRevision: 3, title: 'Send launch draft', status: 'blocked', accepted: true,
  primaryOwner: 'A'.repeat(43), due: null, sourceThreadEventId: null,
};
const assignment = {
  schemaVersion: 2, executorId: executor, readerPrincipal, readerUserId, deviceId: 'ATUM_PROJECT_READER_DEVICE',
  assignmentEpoch: 1, storeGeneration: 1, custodyGeneration: 1, sessionState: 'active', trustState: 'active',
  role: 'shared_project_source_reader', capabilityProfile: 'team_space_project_sources_only',
};
const binding = {
  schemaVersion: 2, reader: assignment, companyId: company, projectId: project,
  _issuer: issuer, _masUser: 'READERV41', _sessionId: 'READERSESSION',
};

function request(path: string, body: unknown, headers: Record<string, string> = {}) {
  return new Request(`https://api.test/company-project-readers/${path}`, {
    method: 'POST',
    headers: {
      authorization: `Bearer ${bearer}`, 'x-atum-controller': controller,
      'content-type': 'application/json', ...headers,
    },
    body: JSON.stringify(body),
  });
}
function getRequest(path: string, headers: Record<string, string> = {}) {
  return new Request(`https://api.test/company-project-readers/${path}`, {
    method: 'GET',
    headers: { authorization: `Bearer ${bearer}`, 'x-atum-controller': controller, ...headers },
  });
}

function fixture(options: {
  snapshot?: (input: Record<string, unknown>) => unknown;
  checkpointRead?: (input: Record<string, unknown>) => unknown;
  checkpointReader?: (input: { roomId: string; readerUserId: string }) => Promise<ProjectSourceCheckpointRead>;
  grantEpochSeconds?: number;
} = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const mas: MasAuthority = {
    introspect: async () => null,
    agentUser: async () => ({ id: '', matrixUser: '' }),
    userStatus: async () => 'active',
    userMatrixId: async () => readerUserId,
    session: async () => { throw Error('matrix session must not be used'); },
  };
  const rpc = async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    assert.equal(args.p_controller, controller);
    assert.equal(args.p_credential_digest, credentialDigest(bearer));
    if (name === 'company_project_reader_controller') {
      assert.deepEqual(args.p_input, { operation: 'plan' });
      return binding;
    }
    if (name === 'company_project_reader_work_v4') {
      return { schemaVersion: 4, items: [workItem], nextCursor: null };
    }
    if (name === 'company_project_reader_receipt_commit_v4') {
      const input = args.p_input as Record<string, unknown>;
      return { schemaVersion: 4, recorded: true, sourceId: input.sourceId, sourceEpoch: input.sourceEpoch,
        publicationGeneration: input.publicationGeneration, observedAt: input.observedAt };
    }
    if (name === 'company_project_summary_commit_v4') {
      const input = args.p_input as Record<string, unknown>;
      return { schemaVersion: 4, accepted: true, briefVersion: 1,
        boardRevision: input.boardRevision, projectionRevision: input.projectionRevision,
        cardRevisionDigest: input.cardRevisionDigest, evidenceDigest: input.evidenceDigest,
        asOf: '2026-10-27T06:10:00.000000Z' };
    }
    if (name === 'company_project_reader_file_grant_v4') {
      return { schemaVersion: 4, sourceId: relative, file: workItem.sources[1]!.file,
        downloadGrantId: grantId, expiresAt: options.grantEpochSeconds ?? Math.floor(Date.now() / 1000) + 60 };
    }
    if (name === 'company_project_reader_snapshot_v41') {
      const input = args.p_input as Record<string, unknown>;
      if (options.snapshot) return options.snapshot(input);
      return {
        schemaVersion: 4, companyId: company, projectId: project, displayName: 'Launch',
        boardRevision: 5, projectionRevision: 2, boardAsOf: '2026-10-27T06:10:00.000000Z',
        overdueAcceptedCount: 0, cardRevisionDigest: sha, acceptedTasks: [task], suggestedTasks: [],
      };
    }
    if (name === 'company_project_reader_checkpoint_read_v41') {
      const input = args.p_input as Record<string, unknown>;
      if (options.checkpointRead) return options.checkpointRead(input);
      return { schemaVersion: 4, state: 'caught_up', companyId: company, projectId: project, sourceId: source,
        sourceEpoch: 2, publicationGeneration: 3, observedStreamPosition: 100, factsStreamPosition: 100,
        checkpointValidUntil: new Date(Date.now() + 4 * 60_000).toISOString(),
        observedAt: new Date().toISOString() };
    }
    if (name === 'company_project_reader_checkpoint_source_v41') {
      return { schemaVersion: 4, companyId: company, projectId: project, sourceId: source,
        sourceEpoch: 2, publicationGeneration: 3, roomId };
    }
    if (name === 'company_project_reader_checkpoint_record_v41') {
      const input = args.p_input as Record<string, unknown>;
      return { schemaVersion: 4, state: 'caught_up', companyId: company, projectId: project, sourceId: source,
        sourceEpoch: input.sourceEpoch, publicationGeneration: input.publicationGeneration,
        observedStreamPosition: input.observedStreamPosition, factsStreamPosition: input.factsStreamPosition,
        checkpointValidUntil: input.checkpointValidUntil, observedAt: input.observedAt };
    }
    throw Error(`unexpected rpc ${name}`);
  };
  return {
    calls,
    handle: matrixCompanyProjectReaderController({ issuer }, mas, rpc, {
      enabled: () => true, briefEnabled: () => true,
      driveServerUrl: () => 'https://drive.reader-v41.test/',
      homeserverUrl: () => 'https://matrix.reader-v41.test',
      ...(options.checkpointReader ? { checkpointReader: options.checkpointReader } : {}),
    }),
  };
}

const checkpoint = {
  schemaVersion: 4, companyId: company, projectId: project, sourceId: source, authorityGeneration: 4,
  sourceGeneration: 2, publicationGeneration: 3, assignmentEpoch: 1, executorId: executor, sourceEpoch: 2,
};
const receipt = {
  schemaVersion: 4, operation: 'commit_receipt', companyId: company, projectId: project, sourceId: source,
  kind: 'channel', authorityGeneration: 4, sourceGeneration: 2, publicationGeneration: 3, sourceEpoch: 2,
  assignmentEpoch: 1, holderId: holder, leaseToken, observedAt: '2026-10-27T06:10:00.000000Z',
  checkpointValidUntil: '2026-10-27T06:15:00.000000Z', observedStreamPosition: 100,
  factsStreamPosition: 100, roomId, throughEventId: '$through:reader-v41.test', policyWitness: sha,
};

test('negotiates v4 work only with the exact header', async () => {
  const f = fixture();
  const ok = await f.handle(getRequest('work', { 'x-atum-company-project-brain': '4' }), ['work']);
  assert.equal(ok.status, 200);
  assert.equal((await ok.json()).items[0].executorId, executor);
  assert.equal(f.calls[0]!.name, 'company_project_reader_work_v4');
  const bad = await f.handle(getRequest('work', { 'x-atum-company-project-brain': '5' }), ['work']);
  assert.equal(bad.status, 400);
});

test('serves v4 receipt, summary and the exact ms file grant', async () => {
  const grantEpochSeconds = Math.floor(Date.now() / 1000) + 120;
  const f = fixture({ grantEpochSeconds });
  const receiptResponse = await f.handle(request(`${executor}/receipt`, receipt,
    { 'x-atum-company-project-brain': '4' }), [executor, 'receipt']);
  assert.equal(receiptResponse.status, 200);
  assert.deepEqual((await receiptResponse.json()).sourceId, source);

  const summary = {
    schemaVersion: 4, operation: 'commit_summary', companyId: company, projectId: project,
    authorityGeneration: 4, sourceGeneration: 2, publicationGeneration: 3, boardRevision: 5,
    projectionRevision: 2, assignmentEpoch: 1, holderId: holder, leaseToken, cardRevisionDigest: sha,
    evidenceDigest: sha, observedAt: '2026-10-27T06:10:00.000000Z',
    goal: { displayName: 'Launch', text: null, citation: null },
    acceptedTasks: [task], suggestedTasks: [], decisions: [], openQuestions: [], fileNotes: [], gaps: [],
  };
  const summaryResponse = await f.handle(request(`${executor}/brief`, summary,
    { 'x-atum-company-project-brain': '4' }), [executor, 'brief']);
  assert.equal(summaryResponse.status, 200);

  const grantRequest = {
    schemaVersion: 4, companyId: company, projectId: project, sourceId: relative,
    authorityGeneration: 4, sourceGeneration: 2, publicationGeneration: 3, sourceEpoch: 2,
    assignmentEpoch: 1, holderId: holder, leaseToken, file: workItem.sources[1]!.file,
  };
  const grantResponse = await f.handle(request(`${executor}/file-grant`, grantRequest,
    { 'x-atum-company-project-brain': '4' }), [executor, 'file-grant']);
  assert.equal(grantResponse.status, 200);
  const grant = await grantResponse.json();
  assert.equal(grant.serverUrl, 'https://drive.reader-v41.test');
  assert.equal(grant.downloadGrant.token, grantId);
  assert.equal(grant.downloadGrant.expiresAtMs, grantEpochSeconds * 1000);
});

test('4.1 project snapshot returns the current board vector and exact digest', async () => {
  const f = fixture();
  const response = await f.handle(request(`${executor}/project-snapshot`, {
    schemaVersion: 4, companyId: company, projectId: project, authorityGeneration: 4, sourceGeneration: 2,
    publicationGeneration: 3, assignmentEpoch: 1, executorId: executor,
  }, { 'x-atum-company-project-brain': '4.1' }), [executor, 'project-snapshot']);
  assert.equal(response.status, 200);
  const body = await response.json();
  assert.equal(body.displayName, 'Launch');
  assert.equal(body.cardRevisionDigest, sha);
  assert.equal(body.acceptedTasks[0].cardRevision, 3);
});

test('4.1 endpoints are not served to a bare v4 caller', async () => {
  const f = fixture();
  const response = await f.handle(request(`${executor}/project-snapshot`, {
    schemaVersion: 4, companyId: company, projectId: project, authorityGeneration: 4, sourceGeneration: 2,
    publicationGeneration: 3, assignmentEpoch: 1, executorId: executor,
  }, { 'x-atum-company-project-brain': '4' }), [executor, 'project-snapshot']);
  assert.equal(response.status, 400);
  assert.equal(f.calls.length, 0);
});

test('serves a fresh stored checkpoint without a Matrix sync', async () => {
  const f = fixture();
  const response = await f.handle(request(`${executor}/source-checkpoint`, checkpoint,
    { 'x-atum-company-project-brain': '4.1' }), [executor, 'source-checkpoint']);
  assert.equal(response.status, 200);
  const body = await response.json();
  assert.equal(body.observedStreamPosition, 100);
  assert.equal(body.state, 'caught_up');
  assert.deepEqual(f.calls.map(call => call.name), ['company_project_reader_checkpoint_read_v41']);
});

test('refresh records a read-only sync position and never returns the sync token', async () => {
  const f = fixture({
    checkpointRead: () => ({ schemaVersion: 4, state: 'unavailable', companyId: company, projectId: project,
      sourceId: source, sourceEpoch: 2, publicationGeneration: 3, observedStreamPosition: null,
      factsStreamPosition: null, checkpointValidUntil: null, observedAt: null, reason: 'checkpoint_expired' }),
    checkpointReader: async input => {
      assert.equal(input.roomId, roomId);
      assert.equal(input.readerUserId, readerUserId);
      return {
        observedStreamPosition: 321, factsStreamPosition: 321,
        observedAt: new Date().toISOString(),
        checkpointValidUntil: new Date(Date.now() + 4 * 60_000).toISOString(),
        syncTokenDigest: sha,
      };
    },
  });
  const response = await f.handle(request(`${executor}/source-checkpoint`, checkpoint,
    { 'x-atum-company-project-brain': '4.1' }), [executor, 'source-checkpoint']);
  assert.equal(response.status, 200, await response.clone().text());
  const body = await response.json();
  assert.equal(body.observedStreamPosition, 321);
  assert.equal(JSON.stringify(body).includes('syncTokenDigest'), false);
  const record = f.calls.find(call => call.name === 'company_project_reader_checkpoint_record_v41');
  assert.equal((record?.args.p_input as Record<string, unknown>).provenance, 'matrix_sync');
});

test('near-miss executor and another company are refused without board metadata', async () => {
  const f = fixture({ snapshot: () => { throw new MatrixAuthorityError(403); } });
  const wrongExecutor = await f.handle(request(`${executor}/project-snapshot`, {
    schemaVersion: 4, companyId: company, projectId: project, authorityGeneration: 4, sourceGeneration: 2,
    publicationGeneration: 3, assignmentEpoch: 1, executorId: relative,
  }, { 'x-atum-company-project-brain': '4.1' }), [executor, 'project-snapshot']);
  assert.equal(wrongExecutor.status, 400);

  const response = await f.handle(request(`${executor}/project-snapshot`, {
    schemaVersion: 4, companyId: relative, projectId: project, authorityGeneration: 4, sourceGeneration: 2,
    publicationGeneration: 3, assignmentEpoch: 1, executorId: executor,
  }, { 'x-atum-company-project-brain': '4.1' }), [executor, 'project-snapshot']);
  assert.equal(response.status, 403);
  const body = await response.text();
  assert.equal(body.includes('Launch'), false);
  assert.equal(body.includes(card), false);
});
