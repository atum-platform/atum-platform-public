import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { CONTRACT, CONTRACT_ID, machineViolations, violations } from '../src/contract.mjs';

const packageRoot = join(dirname(fileURLToPath(import.meta.url)), '..');
const repoSpec = join(packageRoot, '..', '..', 'spec', 'awareness', 'v1');

test('the contract is atum.awareness/1', () => {
  assert.equal(CONTRACT_ID, 'atum.awareness/1');
  assert.equal(CONTRACT.status, 'frozen');
});

test('the canonical spec/awareness/v1 pack verifies every declared byte against PINNED-SHA256', () => {
  assert.deepEqual(CONTRACT.pack_files, [...CONTRACT.pack_files].sort());
  const digest = createHash('sha256');
  for (const file of CONTRACT.pack_files) {
    assert.ok(existsSync(join(repoSpec, file)), `${file} is missing from spec/awareness/v1`);
    const encoded = Buffer.from(file, 'utf8');
    const body = readFileSync(join(repoSpec, file));
    const pathLength = Buffer.alloc(4);
    pathLength.writeUInt32BE(encoded.length);
    const bodyLength = Buffer.alloc(8);
    bodyLength.writeBigUInt64BE(BigInt(body.length));
    digest.update(pathLength).update(encoded).update(bodyLength).update(body);
  }
  assert.equal(readFileSync(join(repoSpec, 'PINNED-SHA256'), 'utf8').trim(), digest.digest('hex'));
});

test('the runtime checker gives every fixture the verdict the contract declares', () => {
  for (const entry of CONTRACT.fixtures) {
    const body = JSON.parse(readFileSync(join(repoSpec, entry.file), 'utf8'));
    const found = entry.message ? violations(entry.message, body) : machineViolations(entry.machine, body.steps);
    if (entry.expect === 'accept') {
      assert.deepEqual(found, [], `${entry.file} should be accepted`);
    } else {
      const categories = new Set(found.map(([category]) => category));
      assert.ok(categories.has(entry.violation), `${entry.file} should be rejected for ${entry.violation}, got ${JSON.stringify(found)}`);
    }
  }
});

test('forbidden fields are found at any depth', () => {
  const found = violations('recall.tool_args', { query: 'x', filters: { audience: 'private_owner' } });
  assert.ok(found.some(([category, path]) => category === 'forbidden_field' && path === '$.filters.audience'));
});
