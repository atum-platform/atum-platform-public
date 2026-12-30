import assert from 'node:assert/strict';
import { test } from 'vitest';

import { readProjectSourceCheckpoint } from '../company-project-source-checkpoint.ts';
import type { MatrixHttp } from '../chat-view.ts';

const roomId = '!reader:checkpoint.test';
const reader = '@reader:checkpoint.test';

function http(overrides: { sync?: unknown; syncStatus?: number; state?: unknown; stateStatus?: number } = {}): MatrixHttp {
  return async (method, path) => {
    if (path === '/_matrix/client/v3/sync') {
      return { status: overrides.syncStatus ?? 200,
        json: overrides.sync ?? { next_batch: 's12345_67890',
          rooms: { join: { [roomId]: { timeline: { limited: false } } } } } };
    }
    if (path === `/_matrix/client/v3/rooms/${encodeURIComponent(roomId)}/state`) {
      return { status: overrides.stateStatus ?? 200,
        json: overrides.state ?? [{ type: 'm.room.member', state_key: reader, event_id: '$join:x',
          content: { membership: 'join' } }] };
    }
    throw Error(`unexpected ${method} ${path}`);
  };
}

test('reads the numeric next_batch position after proving current room membership', async () => {
  const fixed = Date.parse('2026-10-27T06:10:00.000Z');
  const result = await readProjectSourceCheckpoint({ http: http(), roomId, readerUserId: reader, now: () => fixed });
  assert.equal(result.observedStreamPosition, 12345);
  assert.equal(result.factsStreamPosition, 12345);
  assert.equal(result.observedAt, '2026-10-27T06:10:00.000Z');
  assert.equal(Date.parse(result.checkpointValidUntil) - fixed, 299_000);
  assert.match(result.syncTokenDigest, /^[0-9a-f]{64}$/u);
});

test('refuses when the reader is not joined or the position is not numeric', async () => {
  await assert.rejects(readProjectSourceCheckpoint({
    http: http({ state: [{ type: 'm.room.member', state_key: reader, event_id: '$leave:x',
      content: { membership: 'leave' } }] }), roomId, readerUserId: reader,
  }), /source_checkpoint_room_not_joined/);
  await assert.rejects(readProjectSourceCheckpoint({
    http: http({ sync: { next_batch: 'topological' } }), roomId, readerUserId: reader,
  }), /source_checkpoint_position_invalid/);
  await assert.rejects(readProjectSourceCheckpoint({
    http: http({ syncStatus: 403 }), roomId, readerUserId: reader,
  }), /source_checkpoint_sync_unavailable/);
  await assert.rejects(readProjectSourceCheckpoint({
    http: http({ sync: { next_batch: 's12345_1', rooms: { join: { [roomId]: { timeline: { limited: true } } } } } }),
    roomId, readerUserId: reader,
  }), /source_checkpoint_sync_gap/);
  await assert.rejects(readProjectSourceCheckpoint({
    http: http({ sync: { next_batch: 's12345_1', rooms: { join: {} } } }), roomId, readerUserId: reader,
  }), /source_checkpoint_room_not_joined/);
});
