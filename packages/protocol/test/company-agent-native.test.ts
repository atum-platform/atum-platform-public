import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import * as schemas from '../src/company-agent.js';
const packs = ['company-agent/v1', 'company-funding/v2.2', 'company-ai/v2', 'company-private-cos/v2'];
const root = new URL('../../../', import.meta.url);
interface Contract {
  messages: Record<string, {runtime_schema: string}>;
  fixtures: Array<{file: string; message: string; expect: string}>;
}
describe('native company contracts — shared real-byte vectors', () => {
  for (const pack of packs) it(pack, () => {
    const at = new URL(`spec/${pack}/`, root);
    const contract: Contract = JSON.parse(readFileSync(new URL('contract.json', at), 'utf8'));
    const frames = [];
    for (const fixture of contract.fixtures) {
      const raw = readFileSync(new URL(fixture.file, at), 'utf8');
      const payload: unknown = JSON.parse(raw);
      const key = contract.messages[fixture.message]!.runtime_schema;
      const schema = (schemas as unknown as Record<string, {safeParse(value: unknown): {success: boolean}} >)[key];
      expect(schema, key).toBeDefined();
      expect(schema!.safeParse(payload).success, fixture.file).toBe(fixture.expect === 'accept');
      // Preserve Unicode and exact JSON bytes through an independent Python process.
      frames.push({pack, message: fixture.message, raw, expect: fixture.expect});
    }
    const result = spawnSync('python3', ['scripts/verify-cos-wire.py'], {
      cwd: fileURLToPath(root), input: JSON.stringify(frames), encoding: 'utf8',
      env: {...process.env, PYTHONDONTWRITEBYTECODE: '1'},
    });
    expect(result.status, result.stderr).toBe(0);
    expect(JSON.parse(result.stdout)).toEqual(frames.map(f => ({raw: f.raw, expect: f.expect})));
  });
});
