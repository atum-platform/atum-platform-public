// Bounded Matrix event -> atum.awareness/1 adapter. The caller owns Matrix
// authentication, full event pagination and eligibility. This module owns no
// credential, sync loop, scheduler or secondary page/import projection.

import { createHash } from 'node:crypto';
import { canonical, violations } from '../../local-brain/src/contract.mjs';
import { sourceKey, uuidFromHash } from '../../local-brain/src/keys.mjs';

export const ROOM_KINDS = Object.freeze({
  agent: 'assistant_chat',
  app: 'app_exchange',
  group: 'human_group',
  person: 'human_dm',
});
const AUTHORS = new Set(['owner', 'human', 'agent', 'app']);
const VISIBILITY = new Set(['joined', 'invited', 'shared', 'world_readable', 'not_applicable']);
const SKIP_REASONS = new Set(['control_event', 'google_derived', 'not_owner_visible', 'opted_out', 'unsupported_event', 'unresolved_author']);
export const SUPPRESSIONS = Object.freeze({
  encrypted: { reason: 'exclude', epoch: true },
  opted_out: { reason: 'exclude', epoch: true },
  left: { reason: 'left_room', epoch: true },
  revoked: { reason: 'revoked', epoch: true },
  tombstoned: { reason: 'delete', epoch: false },
});

export const MATRIX_INGEST_LIMITS = Object.freeze({ pageSize: 100, maxPageSize: 500, maxPages: 100 });

export class MatrixIngestError extends Error {
  constructor(code) {
    super(code);
    this.code = code;
  }
}

const own = (value, key) => Object.prototype.hasOwnProperty.call(value, key);
const object = (value) => value !== null && typeof value === 'object' && !Array.isArray(value);
const integer = (value) => Number.isSafeInteger(value) && value >= 0;
const positiveInteger = (value) => Number.isSafeInteger(value) && value > 0;
const text = (value) => typeof value === 'string' && value.length > 0;
const fail = (code) => { throw new MatrixIngestError(code); };
const same = (left, right) => canonical(left) === canonical(right);
const sha256 = (value) => createHash('sha256').update(value).digest('hex');

function sourceFor(decision) {
  const kind = ROOM_KINDS[decision.roomKind];
  if (!kind || !text(decision.roomId)) fail('invalid_eligibility');
  const source = { kind, id: decision.roomId };
  if (kind === 'assistant_chat') {
    if (!text(decision.agentPrincipal)) fail('invalid_eligibility');
    source.agentPrincipal = decision.agentPrincipal;
  } else if (own(decision, 'agentPrincipal')) {
    fail('invalid_eligibility');
  }
  return source;
}

function eventShape(record, decision) {
  const event = record?.event;
  if (!object(event) || !text(event.event_id) || !text(event.sender) || !integer(event.origin_server_ts)
    || !positiveInteger(decision.revision) || !integer(decision.observedTime)) fail('invalid_matrix_event');
  if (!AUTHORS.has(decision.authorKind) || !VISIBILITY.has(decision.visibility)
    || !positiveInteger(decision.policyEpoch) || typeof decision.accountFence !== 'boolean'
    || decision.googleDerived !== false) fail('invalid_eligibility');

  if (event.type === 'm.room.redaction') {
    const replaces = event.redacts ?? event.content?.redacts;
    if (!text(replaces)) fail('invalid_matrix_event');
    return { object: { kind: 'redaction', id: event.event_id, revision: decision.revision, replaces }, text: '', attachments: [] };
  }
  if (event.type !== 'm.room.message' || !object(event.content)) fail('unsupported_matrix_event');
  const relation = event.content['m.relates_to'];
  if (relation?.rel_type === 'm.replace') {
    const replaces = relation.event_id;
    const value = decision.text ?? event.content['m.new_content']?.body;
    if (!text(replaces) || typeof value !== 'string') fail('invalid_matrix_event');
    return {
      object: { kind: 'edit', id: event.event_id, revision: decision.revision, replaces },
      text: value,
      attachments: decision.attachments ?? [],
    };
  }
  const value = decision.text ?? event.content.body;
  if (typeof value !== 'string') fail('invalid_matrix_event');
  return {
    object: { kind: 'message', id: event.event_id, revision: decision.revision },
    text: value,
    attachments: decision.attachments ?? [],
  };
}

export function matrixEnvelope(accountPrincipal, record, decision) {
  if (!text(accountPrincipal) || decision?.action !== 'ingest') fail('invalid_eligibility');
  const source = sourceFor(decision);
  const shaped = eventShape(record, decision);
  const event = record.event;
  const envelope = {
    contract: 'atum.awareness/1',
    operationId: uuidFromHash(`matrix-ingest\u0000${accountPrincipal}\u0000${sourceKey(source)}\u0000${event.event_id}\u0000${decision.revision}`),
    source,
    object: shaped.object,
    author: { kind: decision.authorKind, id: event.sender },
    eventTime: event.origin_server_ts,
    observedTime: decision.observedTime,
    policy: {
      epoch: decision.policyEpoch,
      visibility: decision.visibility,
      googleDerived: false,
      accountFence: decision.accountFence,
    },
    content: { text: shaped.text, attachments: shaped.attachments },
    digest: sha256(shaped.text),
  };
  if (violations('envelope.managed', envelope).length > 0) fail('invalid_envelope');
  return envelope;
}

export function matrixWithdrawal(accountPrincipal, decision) {
  if (!text(accountPrincipal) || decision?.action !== 'suppress' || !integer(decision.occurredAt)) fail('invalid_eligibility');
  const source = sourceFor(decision);
  const rule = SUPPRESSIONS[decision.cause];
  if (!rule || (rule.epoch && !positiveInteger(decision.policyEpoch))) fail('invalid_eligibility');
  const identity = `${accountPrincipal}\u0000${sourceKey(source)}\u0000${decision.cause}\u0000${rule.epoch ? decision.policyEpoch : ''}\u0000${decision.occurredAt}`;
  const withdrawal = {
    operationId: uuidFromHash(`matrix-withdraw-operation\u0000${identity}`),
    withdrawalId: uuidFromHash(`matrix-withdrawal\u0000${identity}`),
    scope: { kind: 'source', source },
    reason: rule.reason,
    requestedAt: decision.occurredAt,
    ...(rule.epoch ? { policyEpoch: decision.policyEpoch } : {}),
  };
  if (violations('withdrawal', withdrawal).length > 0) fail('invalid_withdrawal');
  return withdrawal;
}

export const matrixSuppression = matrixWithdrawal;

function acknowledgedIngest(envelope, receipt) {
  const objectRef = { kind: envelope.object.kind, id: envelope.object.id, revision: envelope.object.revision };
  if (violations('ingestion.receipt', receipt).length > 0 || receipt.operationId !== envelope.operationId
    || !same(receipt.source, envelope.source) || !same(receipt.object, objectRef)) fail('invalid_ingestion_receipt');
  if (receipt.state === 'refused') fail(`ingest_refused:${receipt.reason}`);
}

function acknowledgedWithdrawal(withdrawal, receipt) {
  if (violations('withdrawal.receipt', receipt).length > 0 || receipt.withdrawalId !== withdrawal.withdrawalId) {
    fail('invalid_withdrawal_receipt');
  }
}

function pageShape(page, cursor, limit) {
  if (!object(page) || !Array.isArray(page.records) || page.records.length > limit || typeof page.done !== 'boolean') fail('invalid_matrix_page');
  if (own(page, 'sinceMs')) fail('since_ms_is_not_event_cursor');
  const progressed = page.records.length > 0 || page.done === false;
  if (progressed && (!text(page.nextCursor) || page.nextCursor === cursor)) fail('invalid_matrix_cursor');
  if (!progressed && page.nextCursor !== null && page.nextCursor !== undefined && page.nextCursor !== cursor) fail('invalid_matrix_cursor');
}

/**
 * Collect a bounded sequence of owner-visible Matrix changes.
 *
 * `transport.readPage({cursor, limit})` owns the uncapped Matrix event cursor. It
 * must not translate `sinceMs` (a room-list timestamp filter) into pagination.
 * `eligibility(record)` owns authoritative room/author/source classification and
 * returns `ingest`, `suppress`, or an explicit `skip`. The checkpoint is advanced
 * only after every memory-changing record in the page returns a valid service
 * receipt. A crash after service acknowledgement therefore retries the same stable
 * operation and relies on the brain service's duplicate receipt.
 */
export async function collectMatrixEvents({
  transport,
  eligibility,
  checkpoint,
  handle,
  readerContext,
  ownerContext,
  pageSize = MATRIX_INGEST_LIMITS.pageSize,
  maxPages = MATRIX_INGEST_LIMITS.maxPages,
  signal,
}) {
  if (typeof transport?.readPage !== 'function' || typeof eligibility !== 'function'
    || typeof checkpoint?.load !== 'function' || typeof checkpoint?.commit !== 'function' || typeof handle !== 'function') fail('invalid_port');
  if (!text(readerContext?.principal) || readerContext.kind !== 'reader' || !text(ownerContext?.principal)
    || ownerContext.kind !== 'owner' || readerContext.principal !== ownerContext.principal) fail('invalid_context');
  if (!positiveInteger(pageSize) || pageSize > MATRIX_INGEST_LIMITS.maxPageSize
    || !positiveInteger(maxPages) || maxPages > MATRIX_INGEST_LIMITS.maxPages) fail('invalid_bound');
  const abort = () => { if (signal?.aborted) fail('aborted'); };
  abort();

  let cursor = await checkpoint.load();
  if (cursor !== null && cursor !== undefined && !text(cursor)) fail('invalid_checkpoint');
  const counts = { pages: 0, records: 0, accepted: 0, duplicate: 0, superseded: 0, withdrawn: 0, skipped: 0 };

  while (counts.pages < maxPages) {
    abort();
    const page = await transport.readPage({ cursor: cursor ?? null, limit: pageSize, ...(signal ? { signal } : {}) });
    abort();
    pageShape(page, cursor ?? null, pageSize);
    for (const record of page.records) {
      abort();
      const decision = await eligibility(structuredClone(record));
      abort();
      if (decision?.action === 'skip') {
        if (!SKIP_REASONS.has(decision.reason)) fail('invalid_eligibility');
        counts.skipped += 1;
      } else if (decision?.action === 'ingest') {
        const envelope = matrixEnvelope(readerContext.principal, record, decision);
        const receipt = await handle(readerContext, 'ingest', envelope);
        abort();
        acknowledgedIngest(envelope, receipt);
        counts[receipt.state] += 1;
      } else if (decision?.action === 'suppress') {
        const withdrawal = matrixWithdrawal(ownerContext.principal, decision);
        const receipt = await handle(ownerContext, 'withdraw', withdrawal);
        abort();
        acknowledgedWithdrawal(withdrawal, receipt);
        counts.withdrawn += 1;
      } else {
        fail('invalid_eligibility');
      }
      counts.records += 1;
    }

    if (page.nextCursor !== null && page.nextCursor !== undefined && page.nextCursor !== cursor) {
      abort();
      await checkpoint.commit({ expectedCursor: cursor ?? null, nextCursor: page.nextCursor });
      abort();
      cursor = page.nextCursor;
    }
    counts.pages += 1;
    if (page.done) return { complete: true, cursor: cursor ?? null, ...counts };
  }
  return { complete: false, cursor: cursor ?? null, ...counts };
}
