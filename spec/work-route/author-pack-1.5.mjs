#!/usr/bin/env node
// Author (or --check) atum.work-route/1.5, the Mac-choice amendment. Build @atum/protocol first (the schemas come from its dist).
// 1.4 and every inherited fixture stay immutable; this pack adds the optional deviceServiceId and the ranked `machines` read only.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { createRequire } from 'node:module';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import * as relay from '../../packages/protocol/dist/esm/work-relay.js';
const require = createRequire(new URL('../../packages/protocol/package.json', import.meta.url));
const { z } = require('zod');
const root = new URL('./', import.meta.url), base = new URL('v1.4/', root), target = new URL('v1.5/', root);
const read = (dir, name) => readFileSync(new URL(name, dir));
const json = v => Buffer.from(JSON.stringify(v, null, 2) + '\n');
const old = JSON.parse(read(base, 'contract.json'));
const basePin = read(base, 'PINNED-SHA256').toString().trim();
const contract = structuredClone(old);
contract.version = '1.5';
contract.base = { contract: 'atum.work-route/1.4', path: 'spec/work-route/v1.4', sha256: basePin, rule: 'additive; inherited fixtures byte-identical' };
contract.row = old.row + '. Amendment 1.5: choose a Mac (the optional deviceServiceId on the selection, the ranked machines read, the keep-awake fact)';
contract.decisions.M1 = 'Owner 2026-12-03 ("go with your judgement on all"): the agent\'s Mac icon shows the Mac that served the turn; Automatic prefers the always-on Mac; the owner may choose a Mac per assistant (one conversation each) from the desktop and iPhone model pickers. A Mac the owner named is never silently replaced by another Mac: if it is asleep the turn is answered by the managed fallback with an honest line.';

const uuid = { ref: 'uuid' };
contract.types.relay_selection.optional = { effort: { enum: ['low', 'medium', 'high'] }, deviceServiceId: uuid };
contract.types.relay_selection_write_body = { type: 'object',
  required: { provider: { enum: ['atum-work'] }, plan: { ref: 'relay_plan' }, model: { type: 'string', min: 1, max: 200 } },
  optional: { effort: { enum: ['low', 'medium', 'high'] }, deviceServiceId: { anyOf: [uuid, { type: 'null' }] } } };
contract.types.relay_selection_write = { type: 'object',
  required: { agentPrincipal: uuid, expectedRevision: { type: 'integer', min: 0, max: 9007199254740991 }, selection: { ref: 'relay_selection_write_body' } } };
contract.types.plan_machines = { type: 'object', required: { plans: { type: 'array', min: 3, max: 3, items: { type: 'object',
  required: { plan: { ref: 'relay_plan' }, machines: { type: 'array', items: uuid, min: 0, max: 16, unique: true } } } } } };
// The selection write names the plan and the model by design, which owner_to_platform forbids for the consent record; every other forbidden key stays.
contract.directions.owner_selection_write = { ...old.directions.owner_to_platform,
  forbidden_fields: old.directions.owner_to_platform.forbidden_fields.filter(field => field !== 'plan') };
contract.messages['work.relay.selection_set'] = { direction: 'owner_selection_write', schema: { ref: 'relay_selection_write' } };
contract.messages['work.plan_machines'] = { direction: 'platform_to_owner', schema: { ref: 'plan_machines' } };
contract.semantic_rules = [...contract.semantic_rules,
  { id: 'mac_choice_header', rule: 'The selection key deviceServiceId and the plan machines list travel only on a request that carries x-atum-work-selection-device: 1. Without it the Shell removes the key from every reply and refuses a write that names it. The agent reads the stored selection with its own runtime credential and always sees the key.' },
  { id: 'mac_choice_absent_null', rule: 'On work_selection_set, selection.deviceServiceId absent keeps the stored Mac (while the Mac can still serve the plan named), null clears it, a UUID names it. JSON null is never stored.' },
  { id: 'mac_choice_validity', rule: 'A named Mac must be the owner\'s own active device service and covered by the plan consent for the assistant; it need not be online. The platform clears a stored choice, with a revision bump, when the Mac is removed, the plan consent is revoked or narrowed, or the assistant is excluded on it.' },
  { id: 'mac_choice_never_other_mac', rule: 'A named Mac is never silently replaced by another Mac. When it cannot serve a turn the managed fallback answers with an honest line.' },
  { id: 'automatic_ranking', rule: 'Automatic: ascending (tier, newest report hour bucket, registration order). Tier 0 desktop-class keep-awake not reported off; tier 1 desktop-class keep-awake off or laptop keep-awake on; tier 2 laptop keep-awake off or unreported. The agent server order and the machines read come from the same SQL function.' },
];

const A = '00000000-0000-4000-8000-0000000000a1', D1 = '00000000-0000-4000-8000-0000000000d1', D2 = '00000000-0000-4000-8000-0000000000d2';
const sel = { provider: 'atum-work', plan: 'codex', model: 'gpt-6.2-sol' };
const write = selection => ({ agentPrincipal: A, expectedRevision: 3, selection });
const machines = [D1, D2];
const fixtures = {
  'fixtures/relay/selection-device.json': ['work.relay.selection', { ...sel, revision: 4, effort: 'high', deviceServiceId: D1 }, 'accept'],
  'fixtures/relay/selection-device-null.reject.json': ['work.relay.selection', { ...sel, revision: 4, deviceServiceId: null }, 'reject', 'type'],
  'fixtures/relay/selection-device-name.reject.json': ['work.relay.selection', { ...sel, revision: 4, deviceName: 'Mac mini' }, 'reject', 'unknown_field'],
  'fixtures/relay/selection-device-bad-uuid.reject.json': ['work.relay.selection', { ...sel, revision: 4, deviceServiceId: 'mac-mini' }, 'reject', 'bound'],
  'fixtures/relay/selection-set-named.accept.json': ['work.relay.selection_set', write({ ...sel, deviceServiceId: D2 }), 'accept'],
  'fixtures/relay/selection-set-automatic.accept.json': ['work.relay.selection_set', write({ ...sel, deviceServiceId: null }), 'accept'],
  'fixtures/relay/selection-set-absent.accept.json': ['work.relay.selection_set', write({ ...sel, effort: 'low' }), 'accept'],
  'fixtures/relay/selection-set-unknown-key.reject.json': ['work.relay.selection_set', write({ ...sel, deviceName: 'Mac mini' }), 'reject', 'unknown_field'],
  'fixtures/relay/selection-set-bad-uuid.reject.json': ['work.relay.selection_set', write({ ...sel, deviceServiceId: 'nope' }), 'reject', 'variant'],
  'fixtures/relay/selection-set-revision-key.reject.json': ['work.relay.selection_set', write({ ...sel, revision: 4 }), 'reject', 'unknown_field'],
  'fixtures/plan-machines.accept.json': ['work.plan_machines', { plans: [{ plan: 'codex', machines }, { plan: 'claude', machines: [] }, { plan: 'antigravity', machines: [D1] }] }, 'accept'],
  'fixtures/plan-machines-duplicate.reject.json': ['work.plan_machines', { plans: [{ plan: 'codex', machines: [D1, D1] }, { plan: 'claude', machines: [] }, { plan: 'antigravity', machines: [] }] }, 'reject', 'unique'],
  'fixtures/plan-machines-too-many.reject.json': ['work.plan_machines', { plans: [{ plan: 'codex', machines: Array.from({ length: 17 }, (_, i) => `00000000-0000-4000-8000-${String(100 + i).padStart(12, '0')}`) }, { plan: 'claude', machines: [] }, { plan: 'antigravity', machines: [] }] }, 'reject', 'bound'],
  'fixtures/plan-machines-name.reject.json': ['work.plan_machines', { plans: [{ plan: 'codex', machines: [D1], names: ['MacBook'] }, { plan: 'claude', machines: [] }, { plan: 'antigravity', machines: [] }] }, 'reject', 'unknown_field'],
  'fixtures/plan-machines-short.reject.json': ['work.plan_machines', { plans: [{ plan: 'codex', machines: [] }] }, 'reject', 'bound'],
};

const outputs = new Map();
for (const file of old.pack_files) if (!['contract.json', 'README.md', 'schemas.json'].includes(file)) outputs.set(file, read(base, file));
for (const [file, [message, value, expect, violation]] of Object.entries(fixtures)) {
  outputs.set(file, json(value));
  contract.fixtures.push({ file, message, expect, ...(violation ? { violation } : {}) });
}
contract.fixtures.sort((a, b) => (a.file < b.file ? -1 : a.file > b.file ? 1 : 0));
outputs.set('README.md', Buffer.from(readFileSync(new URL('readme-1.5.md', root), 'utf8').replace('{{BASE_PIN}}', basePin)));
const schemas = {};
for (const [key, value] of Object.entries(relay)) if (key.endsWith('Schema')) schemas[key] = z.toJSONSchema(value);
outputs.set('schemas.json', json(schemas));
contract.pack_files = [...new Set(['contract.json', ...outputs.keys()])].sort();
outputs.set('contract.json', json(contract));
const h = createHash('sha256');
for (const name of contract.pack_files) {
  const b = outputs.get(name), n = Buffer.from(name), a = Buffer.alloc(4), s = Buffer.alloc(8);
  a.writeUInt32BE(n.length); s.writeBigUInt64BE(BigInt(b.length)); h.update(a).update(n).update(s).update(b);
}
outputs.set('PINNED-SHA256', Buffer.from(h.digest('hex') + '\n'));
if (!process.argv.includes('--check')) mkdirSync(new URL('fixtures/relay/', target), { recursive: true });
for (const [name, body] of outputs) {
  if (process.argv.includes('--check')) assert.deepEqual(read(target, name), body, name);
  else writeFileSync(new URL(name, target), body);
}
console.log('OK work-route 1.5 pack ' + (process.argv.includes('--check') ? 'matches' : 'written'));
