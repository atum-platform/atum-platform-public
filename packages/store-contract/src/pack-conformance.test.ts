import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { join } from 'node:path';
import test from 'node:test';
import * as current from './public-validators.ts';
import * as installed from '../test/installed-v0182-validator.ts';
import { signStoreAssertion, verifyStoreAssertion } from './service-assertion.ts';

const root = fileURLToPath(new URL('../../../', import.meta.url));
const read = (path: string) => readFileSync(join(root, path), 'utf8');
const data = (path: string) => JSON.parse(read(path));
const basePath = 'spec/store/v1';
const nextPath = 'spec/store/v1.1';
const base = data(`${basePath}/contract.json`);
const next = data(`${nextPath}/contract.json`);
const consumers = { platform: current, 'installed v0.18.2': installed };

function parse(consumer: typeof current, message: string, value: unknown): unknown {
  switch (message) {
    case 'catalog.response': return consumer.storeList(value, 'items', consumer.storeItem);
    case 'entitlements.response': return consumer.storeList(value, 'entitlements', consumer.storeEntitlement);
    case 'purchases.response': return consumer.storeList(value, 'purchases', consumer.storePurchase);
    case 'purchase.request': return consumer.storeIntent(value);
    case 'purchase.result': return consumer.storeResult(value);
    case 'cancel.result': return consumer.storeEntitlement(value);
    default: throw new Error(`no installed consumer for ${message}`);
  }
}

// These are contract data, not reads of implementation source. Internal messages,
// state sequences and future ownership projections are checked by both pack checkers;
// only the six installed public messages can be sent through the installed parser.
for (const [path, contract] of [[basePath, base], [nextPath, next]] as const) {
  for (const fixture of contract.fixtures) {
    if (!fixture.message || !Object.hasOwn(base.messages, fixture.message)) continue;
    for (const [name, consumer] of Object.entries(consumers)) {
      test(`${path} ${fixture.file} / ${name}`, () => {
        const value = data(`${path}/${fixture.file}`);
        // A malformed new field is a v1.1 rejection, while old parsers ignore it.
        const expectation = fixture.legacy_expect ?? fixture.expect;
        if (expectation === 'reject') {
          assert.throws(() => parse(consumer, fixture.message, value), /matrix_store_invalid/);
        } else {
          // A capability-aware parser may retain an additive v1.1 field. The installed parser
          // ignores it, so their shared v1 projection remains byte-for-byte equivalent.
          assert.deepEqual(stripAdditions(parse(consumer, fixture.message, value)), parse(installed, fixture.message, value));
          assert.deepEqual(parse(consumer, fixture.message, stripAdditions(value)), stripAdditions(parse(consumer, fixture.message, value)));
        }
      });
    }
  }
}

const additions = new Set(['ownership', 'source', 'deliverable', 'install']);
function stripAdditions(value: any): any {
  if (Array.isArray(value)) return value.map(stripAdditions);
  if (value && typeof value === 'object') {
    return Object.fromEntries(Object.entries(value)
      .filter(([key]) => !additions.has(key))
      .map(([key, child]) => [key, stripAdditions(child)]));
  }
  return value;
}

// The baseline constraints must survive an amendment. New object keys must be
// optional; all existing required/optional fields and constraints stay identical.
function retainsSchema(before: any, after: any, path: string): void {
  assert.notEqual(after, undefined, `removed ${path}`);
  if (!before || typeof before !== 'object') {
    assert.deepEqual(after, before, path);
    return;
  }
  if (Array.isArray(before)) {
    assert.equal(after.length, before.length, path);
    before.forEach((child, index) => retainsSchema(child, after[index], `${path}[${index}]`));
    return;
  }
  for (const [key, value] of Object.entries(before)) {
    if (key === 'optional') {
      for (const [field, schema] of Object.entries(value as object)) {
        retainsSchema(schema, after.optional?.[field], `${path}.optional.${field}`);
      }
    } else {
      retainsSchema(value, after[key], `${path}.${key}`);
    }
  }
  for (const key of Object.keys(after)) {
    assert.ok(Object.hasOwn(before, key) || key === 'optional', `new constraint ${path}.${key}`);
  }
}

function retainsPack(beforePath: string, afterPath: string): void {
  const before = data(`${beforePath}/contract.json`);
  const after = data(`${afterPath}/contract.json`);
  assert.equal(after.base.path, beforePath);
  assert.equal(after.base.sha256, read(`${beforePath}/PINNED-SHA256`).trim());
  for (const section of ['types', 'messages']) {
    for (const [name, value] of Object.entries(before[section])) {
      retainsSchema(value, after[section][name], `${section}.${name}`);
    }
  }
  for (const [name, direction] of Object.entries(before.directions) as [string, any][]) {
    assert.equal(after.directions[name].from, direction.from);
    assert.equal(after.directions[name].to, direction.to);
    for (const field of direction.forbidden_fields) assert.ok(after.directions[name].forbidden_fields.includes(field));
  }
  for (const [name, value] of Object.entries(before.state_machines)) {
    assert.deepEqual(after.state_machines[name], value);
  }
  for (const invariant of before.invariants) {
    assert.deepEqual(after.invariants.find((candidate: any) => candidate.id === invariant.id), invariant);
  }
  for (const [name, value] of Object.entries(before.routes.operations)) {
    assert.deepEqual(after.routes.operations[name], value);
  }
  for (const fixture of before.fixtures) {
    assert.deepEqual(after.fixtures.find((candidate: any) => candidate.file === fixture.file), fixture);
    assert.equal(read(`${afterPath}/${fixture.file}`), read(`${beforePath}/${fixture.file}`));
  }
}

test('Store and native amendments preserve every base constraint, route and fixture', () => {
  retainsPack(basePath, nextPath);
  retainsPack('spec/mobile-native-api/v1', 'spec/mobile-native-api/v1.1');
});

test('native admission adds exactly the public Store operations and keeps tasks/topups excluded', () => {
  const before = data('spec/mobile-native-api/v1/contract.json');
  const after = data('spec/mobile-native-api/v1.1/contract.json');
  const newRoutes = Object.keys(after.routes.operations).filter(route => !Object.hasOwn(before.routes.operations, route));
  assert.deepEqual(newRoutes.sort(), Object.keys(base.routes.operations).map(route => route.replace(' /', ' /store/')).sort());
  for (const [route, [input, output]] of Object.entries(base.routes.operations) as [string, [string | null, string]][]) {
    assert.deepEqual(after.routes.operations[route.replace(' /', ' /store/')], [
      input === null || input === '{}' ? input : `atum.store/1.1 ${input}`, `atum.store/1.1 ${output}`,
    ]);
  }
  for (const excluded of after.store_excluded_operations) assert.ok(!Object.hasOwn(after.routes.operations, excluded));
});

test('purchase amendment changes policy text without introducing a second payment wire', () => {
  const amendment = data('spec/mobile-purchases/v1.1/contract.json');
  assert.equal(amendment.base.sha256, read('spec/mobile-purchases/v1/PINNED-SHA256').trim());
  for (const section of ['types', 'directions', 'messages', 'state_machines']) assert.deepEqual(amendment[section], {});
  assert.deepEqual(amendment.fixtures, []);
});

test('the eight-claim fixture matches a real signed assertion and verifies its binding', () => {
  const fixture = data(`${nextPath}/fixtures/assertion-eight-claims.json`);
  const key = 'store-contract-synthetic-test-key-0000';
  const binding = { method: fixture.method, path: fixture.path, body: '' };
  const identity = { principal: fixture.principal, assistantId: fixture.assistantId };
  const now = fixture.issuedAt * 1000;
  const token = signStoreAssertion({ ...binding, ...identity }, key, { now });
  assert.deepEqual(JSON.parse(Buffer.from(token.split('.')[0], 'base64url').toString('utf8')), fixture);
  assert.deepEqual(verifyStoreAssertion(token, binding, key, { now }), identity);
  assert.throws(() => verifyStoreAssertion(token, { ...binding, path: '/atum-store/purchases' }, key, { now }), /store_service_denied/);
});

test('v1.1 additions preserve the installed projection across kinds, grants and ownership states', () => {
  const examples = next.fixtures.filter((fixture: any) => fixture.expect === 'accept' &&
    fixture.message && Object.hasOwn(base.messages, fixture.message));
  let seed = 0x18_02;
  const random = (max: number) => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return seed % max;
  };
  const sources = next.types.source.enum;
  const states = next.types.ownership.anyOf.map((variant: any) => variant.required.state.const);
  for (let iteration = 0; iteration < 300; iteration++) {
    const example = examples[random(examples.length)];
    const original = stripAdditions(data(`${nextPath}/${example.file}`));
    function extend(value: any): any {
      if (Array.isArray(value)) return value.map(extend);
      if (!value || typeof value !== 'object') return value;
      const result = Object.fromEntries(Object.entries(value).map(([key, child]) => [key, extend(child)]));
      if ('kind' in value && 'offer' in value) {
        const state = states[random(states.length)];
        result.ownership = { state, source: state === 'owned' ? sources[random(sources.length)] : state === 'visiting' ? 'visit' : null,
          assistantIds: state === 'owned' && value.kind !== 'pet' ? ['10000000-0000-4000-8000-000000000005'] : [],
          until: state === 'visiting' ? '2026-10-13T00:00:00.000Z' : null };
        result.deliverable = random(2) === 1;
        if (value.kind === 'skill') result.install = { source: 'hermes_hub', id: 'official/productivity/example' };
      } else if ('kind' in value && 'grantedAt' in value) result.source = sources[random(sources.length)];
      else if ('idempotencyKey' in value) result.source = 'purchase';
      return result;
    }
    const extended = extend(original);
    assert.deepEqual(stripAdditions(extended), original);
    for (const consumer of Object.values(consumers))
      assert.deepEqual(stripAdditions(parse(consumer, example.message, extended)), parse(consumer, example.message, original));
  }
});

test('real consumers enforce dynamic locales, UTF-16 bounds, dates and all-or-error lists', () => {
  const item = data(`${basePath}/fixtures/catalog-pet.json`).items[0];
  const entitlement = data(`${basePath}/fixtures/entitlements-pet.json`).entitlements[0];
  for (const consumer of Object.values(consumers)) {
    assert.doesNotThrow(() => consumer.storeItem({ ...item, title: { vi: 'Chào', 'en-US': 'Hello' }, glyph: '🐾'.repeat(4) }));
    for (const title of [{ vi: 'Chào', en: 42 }, { vi: 'Chào', invalid_locale: 'Hello' }, { en: 'Hello' }]) {
      assert.throws(() => consumer.storeItem({ ...item, title }), /matrix_store_invalid/);
    }
    assert.throws(() => consumer.storeItem({ ...item, glyph: '🐾'.repeat(5) }), /matrix_store_invalid/);
    assert.throws(() => consumer.storeEntitlement({ ...entitlement, grantedAt: '2026-99-99T00:00:00Z' }), /matrix_store_invalid/);
    assert.deepEqual(consumer.storeList({ items: [] }, 'items', consumer.storeItem), []);
    assert.throws(() => consumer.storeList({}, 'items', consumer.storeItem), /matrix_store_invalid/);
    assert.throws(() => consumer.storeList({ items: [item, { ...item, offer: { ...item.offer, delivery: 'hub' } }] }, 'items', consumer.storeItem), /matrix_store_invalid/);
  }
});
