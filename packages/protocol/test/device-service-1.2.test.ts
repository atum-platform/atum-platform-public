import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import { ExecuteSchema, HelloSchema, ReadySchema, MacSourceArgsSchema, MacSourceResultSchema } from '../src/device-service.js';
const root = new URL('../../../spec/device-service/v1.2/', import.meta.url);
const pack = JSON.parse(readFileSync(new URL('contract.json', root), 'utf8'));
describe('device-service/1.2 mirror', () => {
  for (const f of pack.fixtures.filter((f: { file: string }) => f.file.includes('/source-'))) {
    it(f.file, () => {
      const frame = JSON.parse(readFileSync(new URL(f.file, root), 'utf8'));
      const schema = frame.type === 'Hello' ? HelloSchema : frame.type === 'Execute' ? ExecuteSchema : undefined;
      if (schema) expect(schema.safeParse(frame.body).success).toBe(f.expect === 'accept');
    });
  }
  it('keeps legacy Hello and Ready valid and bounds encoded source data', () => {
    const hello = JSON.parse(readFileSync(new URL('fixtures/hello.frame.json', root), 'utf8'));
    expect(HelloSchema.safeParse(hello.body).success).toBe(true);
    const ready = JSON.parse(readFileSync(new URL('fixtures/ready.frame.json', root), 'utf8'));
    expect(ReadySchema.safeParse({ ...ready.body, sourceProtocol: 1 }).success).toBe(true);
    expect(MacSourceArgsSchema.safeParse({ mode: 'read', request: { text: 'é'.repeat(32_768) } }).success).toBe(false);
    expect(MacSourceResultSchema.safeParse({ text: 'a'.repeat(262_144) }).success).toBe(false);
    expect(MacSourceArgsSchema.safeParse({ mode: 'scan', operationRef: 'mac.run_shell' }).success).toBe(false);
  });
});
