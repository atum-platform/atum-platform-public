import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import { ParticipantRefSchema, ParticipantSnapshotSchema } from '../src/participants.js';

const fixtures = JSON.parse(readFileSync(new URL('../../../spec/participants/v1/fixtures.json', import.meta.url), 'utf8'));
describe('existing participant references', () => {
  it('parses the same contract bytes as desktop without minting identities', () => {
    for (const ref of fixtures.refs) expect(ParticipantRefSchema.parse(ref)).toEqual(ref);
    for (const ref of fixtures.invalid_refs) expect(ParticipantRefSchema.safeParse(ref).success).toBe(false);
    const ref = fixtures.refs[2];
    expect(ParticipantRefSchema.parse({ ...ref, app_installation_id: ref.app_installation_id.toUpperCase() })).toEqual(ref);
  });
  it('keeps flat attribution closed and requires ownership for apps and agents', () => {
    for (const snapshot of Object.values(fixtures.snapshots)) expect(ParticipantSnapshotSchema.parse(snapshot)).toEqual(snapshot);
    const { owner_user_id: _, ...missing } = fixtures.snapshots.aliceMoon;
    expect(ParticipantSnapshotSchema.safeParse(missing).success).toBe(false);
    expect(ParticipantSnapshotSchema.safeParse({ ...fixtures.snapshots.aliceMoon, app_installation_id: fixtures.refs[2].app_installation_id }).success).toBe(false);
    expect(ParticipantSnapshotSchema.safeParse({ ...fixtures.snapshots.aliceMoon, avatar_url: 'https://user:secret@host.test/a.png' }).success).toBe(false);
  });
});
