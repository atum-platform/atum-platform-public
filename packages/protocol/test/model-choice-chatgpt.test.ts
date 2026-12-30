import { readFileSync } from 'node:fs';
import { expect, it } from 'vitest';
import { ModelDestinationChoiceWriteSchema, ModelDestinationSnapshotSchema } from '../src/model-choice.js';

const root = new URL('../../../spec/model-choice/v1.5/fixtures/', import.meta.url);
const fixture = (name: string) => JSON.parse(readFileSync(new URL(name, root), 'utf8'));

it('admits the frozen relay choice and snapshot used by the cloud picker', () => {
  expect(ModelDestinationChoiceWriteSchema.safeParse(fixture('destination-cloud-chatgpt-relay.request.json')).success).toBe(true);
  expect(ModelDestinationSnapshotSchema.safeParse(fixture('destination-chatgpt-relay.snapshot.json')).success).toBe(true);
});

it.each(['atum.model-choice/1.3', 'atum.model-choice/1.4'])('keeps cloud ChatGPT out of predecessor %s', profile => {
  expect(ModelDestinationChoiceWriteSchema.safeParse({ ...fixture('destination-cloud-chatgpt-relay.request.json'), profile }).success).toBe(false);
  expect(ModelDestinationSnapshotSchema.safeParse({ ...fixture('destination-chatgpt-relay.snapshot.json'), profile }).success).toBe(false);
});

it('keeps relay selection bounded to advertised effort and secret-free metadata', () => {
  const input = fixture('destination-cloud-chatgpt-relay.request.json');
  expect(ModelDestinationChoiceWriteSchema.safeParse({ ...input, choice: { ...input.choice, effort: 'max' } }).success).toBe(false);
  expect(ModelDestinationChoiceWriteSchema.safeParse({ ...input, refreshToken: 'synthetic' }).success).toBe(false);
});
