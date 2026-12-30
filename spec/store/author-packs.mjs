// ST-0 authoring only. After merge the pinned packs are immutable; amend by version.
// node spec/store/author-packs.mjs [--check]
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../../', import.meta.url));
const checkOnly = process.argv.includes('--check');
const json = value => `${JSON.stringify(value, null, 2)}\n`;
const clone = value => structuredClone(value);
const ref = name => ({ ref: name });
const str = (min, max, pattern) => ({ type: 'string', min, max, ...(pattern ? { pattern } : {}) });
const int = (min = 0, max = Number.MAX_SAFE_INTEGER) => ({ type: 'integer', min, max });
const obj = (required, optional = {}, additional = false) => ({ type: 'object', required, optional, additional });
const arr = (items, max = 1000, extra = {}) => ({ type: 'array', items, max, ...extra });
const one = (...anyOf) => ({ anyOf });
const en = (...values) => ({ enum: values });
const c = value => ({ const: value });
const nil = { type: 'null' };
const bool = { type: 'boolean' };
const nullable = schema => one(schema, nil);
const text = max => str(1, max, '[^\\u0000-\\u0008\\u000b\\u000c\\u000e-\\u001f]+');

function digest(files) {
  const hash = createHash('sha256');
  for (const [name, body] of [...files].sort(([a], [b]) => Buffer.compare(Buffer.from(a), Buffer.from(b)))) {
    const path = Buffer.from(name), bytes = Buffer.from(body);
    const pathLength = Buffer.alloc(4), bodyLength = Buffer.alloc(8);
    pathLength.writeUInt32BE(path.length); bodyLength.writeBigUInt64BE(BigInt(bytes.length));
    hash.update(pathLength).update(path).update(bodyLength).update(bytes);
  }
  return hash.digest('hex');
}

const built = new Map();
function baseAt(path) {
  if (built.has(path)) return built.get(path);
  const directory = join(root, path);
  const contract = JSON.parse(readFileSync(join(directory, 'contract.json'), 'utf8'));
  const files = new Map(contract.pack_files.map(name => [name, readFileSync(join(directory, name), 'utf8')]));
  const sha256 = digest(files);
  assert.equal(sha256, readFileSync(join(directory, 'PINNED-SHA256'), 'utf8').trim(), `base drift: ${path}`);
  return { contract, files, sha256 };
}

function pack(path, contract, readme, values) {
  const files = new Map([['README.md', readme.endsWith('\n') ? readme : `${readme}\n`]]);
  for (const [name, value] of Object.entries(values)) files.set(name, json(value));
  contract.pack_files = [...files.keys(), 'contract.json'].sort();
  files.set('contract.json', json(contract));
  const sha256 = digest(files);
  built.set(path, { contract, files, sha256 });
  for (const [name, body] of [...files, ['PINNED-SHA256', `${sha256}\n`]]) {
    const full = join(root, path, name);
    if (checkOnly) {
      assert.ok(existsSync(full), `missing: ${full}`);
      assert.equal(readFileSync(full, 'utf8'), body, `drift: ${full}`);
    } else {
      mkdirSync(dirname(full), { recursive: true });
      writeFileSync(full, body);
    }
  }
  console.log(`${checkOnly ? 'OK' : 'WROTE'} ${path} ${sha256}`);
}

const ID = {
  entitlement: '10000000-0000-4000-8000-000000000001',
  purchase: '10000000-0000-4000-8000-000000000002',
  offer: '10000000-0000-4000-8000-000000000003',
  request: '10000000-0000-4000-8000-000000000004',
  assistant: '10000000-0000-4000-8000-000000000005',
  principal: '10000000-0000-4000-8000-000000000006',
  otherAssistant: '10000000-0000-4000-8000-000000000007',
};
const AT = '2026-10-06T00:00:00.000Z';
const UNTIL = '2026-10-13T00:00:00.000Z';
const offer = { id: ID.offer, version: 1, priceMicroProtons: 90000000000, scope: 'account', billingInterval: 'one_time', delivery: 'bundled' };
const item = {
  itemId: 'pet/gigi', kind: 'pet', title: { vi: 'Gigi', en: 'Gigi' },
  summary: { vi: 'Một người bạn', en: 'A companion' },
  description: { vi: 'Một người bạn vui tươi', en: 'A cheerful companion' },
  tryPrompt: { vi: 'Chọn người bạn này.', en: 'Choose this companion.' },
  needs: ['Atum'], glyph: '🐾', accent: '#f3c969', featured: true, sortOrder: 100, offer,
};
const entitlement = { id: ID.entitlement, itemId: item.itemId, kind: 'pet', state: 'active', assistantId: null, delivery: 'bundled', grantedAt: AT, subscription: null };
const purchase = { id: ID.purchase, state: 'completed', itemId: item.itemId, offerId: ID.offer, offerVersion: 1, idempotencyKey: ID.request, assistantId: null, amountMicroProtons: offer.priceMicroProtons, createdAt: AT };
const intent = { offerId: ID.offer, offerVersion: 1 };
const subscription = { state: 'active', renewAt: UNTIL, priceMicroProtons: 1000000000, offerVersion: 1 };
const agentEntitlement = { ...entitlement, itemId: 'agent/research', kind: 'agent', assistantId: ID.assistant, delivery: 'cloud', subscription };
const skillEntitlement = { ...entitlement, itemId: 'skill/research', kind: 'skill', assistantId: ID.assistant, delivery: 'cloud' };

const types = {
  uuid: str(36, 36, '[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}'),
  count: int(), version: int(1),
  timestamp: str(1, 40, '[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])T[0-2][0-9]:[0-5][0-9]:[0-5][0-9]([.][0-9]{1,6})?(Z|[+-][0-2][0-9]:[0-5][0-9])'),
  // Dynamic locale keys, UTF-16 bounds and actual date parsing are exercised by the real
  // consumers. These checkers describe canonical wire records, not a replacement parser.
  localized_copy: obj({ vi: text(12000) }, {}, true),
};
const offerFields = { id: ref('uuid'), version: ref('version'), priceMicroProtons: ref('count'), scope: en('account', 'agent'), delivery: en('cloud', 'bundled') };
types.offer = one(
  obj({ ...offerFields, billingInterval: c('one_time') }),
  obj({ ...offerFields, billingInterval: c('month'), renewalPriceMicroProtons: ref('count') }),
);
const itemFields = {
  title: ref('localized_copy'), summary: ref('localized_copy'), description: ref('localized_copy'), tryPrompt: ref('localized_copy'),
  needs: arr(text(128), 20), glyph: text(8), accent: str(7, 7, '#[a-fA-F0-9]{6}'),
  featured: bool, sortOrder: ref('count'), offer: nullable(ref('offer')),
};
types.catalog_item = one(...['pet', 'skill', 'agent'].map(kind => obj({
  ...itemFields, kind: c(kind), itemId: str(1, 128, `${kind}/[a-z0-9][a-z0-9_/-]{0,119}`),
}, {}, true)));
types.subscription = obj({ state: en('active', 'cancelled', 'lapsed'), renewAt: ref('timestamp'), priceMicroProtons: ref('count'), offerVersion: ref('version') }, {}, true);
const entitlementFields = { id: ref('uuid'), state: en('active', 'revoked'), delivery: en('cloud', 'bundled'), grantedAt: ref('timestamp') };
types.entitlement = one(...['pet', 'skill', 'agent'].map(kind => obj({
  ...entitlementFields, kind: c(kind), itemId: str(1, 128, `${kind}/[a-z0-9][a-z0-9_/-]{0,119}`),
  assistantId: kind === 'pet' ? nil : ref('uuid'), subscription: kind === 'agent' ? ref('subscription') : nil,
}, {}, true)));
const purchaseFields = { id: ref('uuid'), itemId: text(128), offerId: ref('uuid'), offerVersion: ref('version'), idempotencyKey: ref('uuid'), assistantId: nullable(ref('uuid')), amountMicroProtons: ref('count'), createdAt: ref('timestamp') };
types.purchase = obj({ ...purchaseFields, state: en('delivery_pending', 'granted', 'completed', 'reversed') }, {}, true);
types.purchase_intent = obj({ offerId: ref('uuid'), offerVersion: ref('version') }, { assistantId: ref('uuid'), consentRenewal: c(true) });
types.purchase_result = one(
  obj({ outcome: c('purchased'), purchase: obj({ ...purchaseFields, state: en('granted', 'completed') }, {}, true), entitlement: ref('entitlement') }, {}, true),
  obj({ outcome: c('purchased'), purchase: obj({ ...purchaseFields, state: en('delivery_pending', 'reversed') }, {}, true), entitlement: nullable(ref('entitlement')) }, {}, true),
  obj({ outcome: c('already_owned'), purchase: nil, entitlement: ref('entitlement') }, {}, true),
  obj({ outcome: c('offer_changed'), offer: ref('offer') }, {}, true),
  obj({ outcome: c('refused'), code: en('insufficient_protons', 'offer_unavailable', 'feature_unavailable', 'pet_credit_reserved', 'forbidden') }, {}, true),
);
const directions = {
  client_to_shell: { from: 'client', to: 'Shell', forbidden_fields: ['principal', 'payer', 'price', 'priceMicroProtons', 'amountMicroProtons', 'source', 'ownership'] },
  shell_to_client: { from: 'Shell', to: 'client', forbidden_fields: ['apiKey', 'privateKey', 'protectedBody', 'serviceKey', 'receipt'] },
};
const message = (schema, direction = 'shell_to_client') => ({ direction, schema });
const messages = {
  'catalog.response': message(obj({ items: arr(ref('catalog_item')) }, {}, true)),
  'entitlements.response': message(obj({ entitlements: arr(ref('entitlement')) }, {}, true)),
  'purchases.response': message(obj({ purchases: arr(ref('purchase')) }, {}, true)),
  'purchase.request': message(ref('purchase_intent'), 'client_to_shell'),
  'purchase.result': message(ref('purchase_result')),
  'cancel.result': message(ref('entitlement')),
};
const invariants = ['itemId', 'assistantId'].map(key => ({
  id: `purchase_entitlement_${key}`, message: 'purchase.result', op: 'same', left: `purchase.${key}`, right: `entitlement.${key}`, when: { path: 'outcome', equals: 'purchased' },
}));
const machines = {
  purchase: { states: ['delivery_pending', 'granted', 'completed', 'reversed'], initial: ['delivery_pending'], terminal: ['reversed'], transitions: [
    ['delivery_pending', 'granted', 'delivery_granted'], ['granted', 'completed', 'settled'],
    ['delivery_pending', 'reversed', 'delivery_failed'], ['granted', 'reversed', 'settlement_failed'],
    ['completed', 'reversed', 'operator_refund'],
  ] },
  subscription: { states: ['active', 'cancelled', 'lapsed'], initial: ['active'], terminal: ['lapsed'], transitions: [
    ['active', 'active', 'renewed'], ['active', 'cancelled', 'cancelled'], ['active', 'lapsed', 'renewal_refused'], ['cancelled', 'lapsed', 'period_ended'],
  ] },
};
const fixtures = [], values = {};
function fixture(name, message, value, expect = 'accept', violation, extra = {}) {
  const file = `fixtures/${name}.json`;
  fixtures.push({ file, message, expect, ...(violation ? { violation } : {}), ...extra });
  values[file] = value;
}
function sequence(name, machine, steps, expect = 'accept') {
  const file = `fixtures/${name}.json`;
  fixtures.push({ file, machine, expect, ...(expect === 'reject' ? { violation: 'transition' } : {}) });
  values[file] = { steps: steps.map(([from, to, event]) => ({ from, to, event })) };
}
fixture('catalog-pet', 'catalog.response', { items: [item] });
fixture('catalog-empty', 'catalog.response', { items: [] });
fixture('catalog-null-offer', 'catalog.response', { items: [{ ...item, offer: null }] });
fixture('catalog-monthly-agent', 'catalog.response', { items: [{ ...item, itemId: agentEntitlement.itemId, kind: 'agent', offer: { ...offer, scope: 'agent', delivery: 'cloud', billingInterval: 'month', renewalPriceMicroProtons: 1000000000 } }] });
fixture('catalog-hub-delivery-rejected', 'catalog.response', { items: [{ ...item, offer: { ...offer, delivery: 'hub' } }] }, 'reject', 'variant');
fixture('catalog-one-bad-row', 'catalog.response', { items: [item, { ...item, accent: 'red' }] }, 'reject', 'variant');
fixture('entitlements-pet', 'entitlements.response', { entitlements: [entitlement] });
fixture('entitlements-skill', 'entitlements.response', { entitlements: [skillEntitlement] });
fixture('entitlements-agent', 'entitlements.response', { entitlements: [agentEntitlement] });
fixture('entitlements-gift-stopgap', 'entitlements.response', { entitlements: [{ ...entitlement, source: 'gift' }] });
fixture('entitlements-empty', 'entitlements.response', { entitlements: [] });
fixture('entitlements-pet-assistant-rejected', 'entitlements.response', { entitlements: [{ ...entitlement, assistantId: ID.assistant }] }, 'reject', 'variant');
fixture('entitlements-hub-delivery-rejected', 'entitlements.response', { entitlements: [{ ...entitlement, delivery: 'hub' }] }, 'reject', 'variant');
fixture('entitlements-one-bad-row', 'entitlements.response', { entitlements: [entitlement, { ...entitlement, id: 'invalid' }] }, 'reject', 'variant');
fixture('entitlements-skill-without-assistant', 'entitlements.response', { entitlements: [{ ...skillEntitlement, assistantId: null }] }, 'reject', 'variant');
fixture('entitlements-agent-without-subscription', 'entitlements.response', { entitlements: [{ ...agentEntitlement, subscription: null }] }, 'reject', 'variant');
fixture('purchases-completed', 'purchases.response', { purchases: [purchase] });
fixture('purchases-empty', 'purchases.response', { purchases: [] });
fixture('purchases-negative-amount', 'purchases.response', { purchases: [{ ...purchase, amountMicroProtons: -1 }] }, 'reject', 'bound');
fixture('purchase-pet', 'purchase.request', intent);
fixture('purchase-agent', 'purchase.request', { ...intent, assistantId: ID.assistant, consentRenewal: true });
for (const field of ['principal', 'payer', 'priceMicroProtons']) fixture(`purchase-client-names-${field}`, 'purchase.request', { ...intent, [field]: field === 'priceMicroProtons' ? 1 : ID.principal }, 'reject', 'forbidden_field');
fixture('purchase-version-zero', 'purchase.request', { ...intent, offerVersion: 0 }, 'reject', 'bound');
fixture('purchase-consent-false', 'purchase.request', { ...intent, consentRenewal: false }, 'reject', 'const');
fixture('result-completed', 'purchase.result', { outcome: 'purchased', purchase, entitlement });
fixture('result-pending', 'purchase.result', { outcome: 'purchased', purchase: { ...purchase, state: 'delivery_pending' }, entitlement: null });
fixture('result-reversed', 'purchase.result', { outcome: 'purchased', purchase: { ...purchase, state: 'reversed' }, entitlement: null });
fixture('result-already-owned', 'purchase.result', { outcome: 'already_owned', purchase: null, entitlement });
fixture('result-offer-changed', 'purchase.result', { outcome: 'offer_changed', offer: { ...offer, version: 2 } });
for (const code of types.purchase_result.anyOf.at(-1).required.code.enum) fixture(`result-refused-${code}`, 'purchase.result', { outcome: 'refused', code });
fixture('result-unknown-refusal', 'purchase.result', { outcome: 'refused', code: 'retry_charge' }, 'reject', 'variant');
fixture('result-completed-no-entitlement', 'purchase.result', { outcome: 'purchased', purchase, entitlement: null }, 'reject', 'variant');
fixture('result-wrong-item', 'purchase.result', { outcome: 'purchased', purchase, entitlement: { ...entitlement, itemId: 'pet/cookie' } }, 'reject', 'invariant');
fixture('result-wrong-assistant', 'purchase.result', { outcome: 'purchased', purchase: { ...purchase, assistantId: ID.assistant }, entitlement }, 'reject', 'invariant');
fixture('cancel-agent', 'cancel.result', { ...agentEntitlement, subscription: { ...subscription, state: 'cancelled' } });
sequence('purchase-settled', 'purchase', machines.purchase.transitions.slice(0, 2));
sequence('purchase-delivery-failed', 'purchase', [machines.purchase.transitions[2]]);
sequence('purchase-refunded', 'purchase', [...machines.purchase.transitions.slice(0, 2), machines.purchase.transitions[4]]);
sequence('purchase-completed-reopened', 'purchase', [...machines.purchase.transitions.slice(0, 2), ['completed', 'delivery_pending', 'retry']], 'reject');
sequence('subscription-cancelled-lapsed', 'subscription', [machines.subscription.transitions[1], machines.subscription.transitions[3]]);
sequence('subscription-renewed', 'subscription', [machines.subscription.transitions[0]]);
sequence('subscription-lapsed-renewed', 'subscription', [machines.subscription.transitions[2], ['lapsed', 'active', 'renewed']], 'reject');

const baseContract = { contract_id: 'atum.store', version: 1, status: 'frozen', pack_files: [], directions, types, messages, invariants, state_machines: machines, fixtures,
  routes: { public_base: '/api/matrix/v1/store', operations: {
    'GET /catalog': [null, 'catalog.response'], 'GET /entitlements': [null, 'entitlements.response'], 'GET /purchases': [null, 'purchases.response'],
    'POST /purchases': ['purchase.request', 'purchase.result'], 'POST /entitlements/{id}/cancel': ['{}', 'cancel.result'],
  } },
};
pack('spec/store/v1', baseContract, `# atum.store/1 — installed Store wire baseline

Plan2 ST-0, owner-authorized 2026-10-06. Frozen after merge; amend by version.
Authority is Marketplace for catalog/purchases/entitlements, Shell for the account and
assistant binding, and the existing Proton ledger for money. Every amount is an exact
nonnegative safe-integer micro-Proton amount. Requests never name principal, payer or price.
Idempotency-Key is a UUID transport header; a retry reuses it and the identical intent.
Purchase-list pagination is not introduced. A cancellation request body is exactly {}.

This records the unchanged v0.18.2 validator (atum-app tag at ac37ee98370a32e552d46b13d418f750adfb95bf).
The test-only verbatim donor is packages/store-contract/test/installed-v0182-validator.ts,
SHA-256 b98d75679fe2ce5f5157914fb1695b116323cdaec3007e13a6685a606e91ef40.
Run both independent checkers and the actual platform and installed consumer imports:

    pnpm verify:store-contracts
    pnpm --filter @atum/store-contract test

Known consumer behavior: unknown response keys are stripped; request keys are strict.
delivery is cloud|bundled only; offer may already be null; pets have a null assistant
and subscription, skills have an assistant but no subscription, hires have both.
One invalid row rejects the entire list, so no partial list is returned. A granted or
completed result requires its entitlement and matching item/assistant identities.
Refusals are durable and happen before any hold: the frozen codes are in purchase_result.
already_owned has purchase:null and does not create a charge. Cancel stops renewal,
retains access until renewAt, and transitions to lapsed at period end. It never refunds.
The purchase machine starts when a facade purchase exists, after pre-hold refusals.
Completed cannot reopen delivery but can become reversed through an operator refund,
as the existing Marketplace reversePurchase path allows; reversed is terminal.

The data checkers describe canonical records and relations. They are not replacements
for the real parsers: dynamic locale keys and values, UTF-16 text bounds and calendar
parsing are proved by executable consumer tests. Unknown offer keys can be ignored by
installed parsers; offers in this canonical pack use only the published fields.
State loading/empty/error/partial/denied: empty is a valid successful list, unreadable
or invalid is an error, one bad row rejects all, and refused is a named result. Never
report an unavailable read as an empty list. The synthetic source:gift 0.18.3 stopgap
is accepted and stripped by installed parsers; it does not imply a grant ledger exists.
`, values);

const base = baseAt('spec/store/v1');
const next = clone(base.contract);
next.version = '1.1';
next.base = { contract: 'atum.store/1', path: 'spec/store/v1', sha256: base.sha256, rule: 'additive minor; unchanged base fixtures carried byte for byte' };
next.types.source = en('purchase', 'gift', 'compensation', 'promo');
next.types.ownership = one(
  obj({ state: c('owned'), source: ref('source'), assistantIds: arr(ref('uuid'), 1000, { unique: true }), until: nullable(ref('timestamp')) }),
  obj({ state: c('visiting'), source: c('visit'), assistantIds: arr(ref('uuid'), 0), until: ref('timestamp') }),
  obj({ state: c('available'), source: nil, assistantIds: arr(ref('uuid'), 0), until: nil }),
);
next.types.install = obj({ source: c('hermes_hub'), id: str(1, 200, 'official/[a-z0-9_-]+/[a-z0-9_-]+') });
next.types.capability_token = str(3, 256, '[a-z][a-z0-9-]*([.][a-z0-9-]+)*[.][0-9]{1,3}');
next.types.capabilities = arr(ref('capability_token'), 16, { min: 1, unique: true });
next.capability_catalogue = ['store.ownership.1', 'skills.prefix.1', 'agents.schedules.1', 'skills.hub.1', 'pets.art.2'];
next.reserved_capabilities = ['agents.schedules.cloud.1', 'pets.package.1'];
for (const schema of next.types.catalog_item.anyOf) schema.optional = { ownership: ref('ownership'), deliverable: bool, ...(schema.required.kind.const === 'skill' ? { install: ref('install') } : {}) };
for (const schema of next.types.entitlement.anyOf) schema.optional = { source: ref('source') };
next.types.purchase.optional = { source: c('purchase') };
next.directions.shell_to_client.forbidden_fields.push('requires');
next.directions.shell_to_marketplace = { from: 'Shell', to: 'Marketplace', forbidden_fields: ['privateKey', 'serviceKey'] };
next.directions.marketplace_to_shell = { from: 'Marketplace', to: 'Shell', forbidden_fields: ['protectedBody', 'privateKey', 'serviceKey'] };
next.directions.gateway_to_marketplace = { from: 'gateway', to: 'Marketplace', forbidden_fields: ['apiKey', 'serviceKey', 'protectedBody'] };
next.directions.conformance = { from: 'fixture evidence', to: 'consumer test', forbidden_fields: [] };
const claims = { audience: c('atum-marketplace-store-v1'), principal: ref('uuid'), assistantId: nullable(ref('uuid')), method: en('GET', 'POST'), path: str(1, 256, '/atum-store/[a-zA-Z0-9/_-]+'), digest: str(64, 64, '[a-f0-9]{64}'), issuedAt: int(), expiresAt: int() };
next.messages['assertion.claims'] = message(obj(claims, { caps: ref('capabilities') }), 'shell_to_marketplace');
next.invariants.push({ id: 'assertion_lifetime', message: 'assertion.claims', op: 'eq', left: 'expiresAt', right: ['issuedAt'], offset: 30, required: true });
const internalItem = clone(next.types.catalog_item);
for (const schema of internalItem.anyOf) schema.optional.requires = arr(ref('capability_token'), 16, { unique: true });
next.types.internal_catalog_item = internalItem;
next.messages['marketplace.catalog.response'] = message(obj({ items: arr(ref('internal_catalog_item')) }), 'marketplace_to_shell');
next.messages['readiness.response'] = message(obj({ body: obj({ mode: en('on', 'off'), at: int() }), signature: str(64, 64, '[a-f0-9]{64}') }), 'gateway_to_marketplace');
next.messages['capabilities.case'] = message(obj({ header: nullable(str(0, 1024)), effective: arr(ref('capability_token'), 16, { unique: true }) }), 'conformance');
next.messages['ownership.case'] = message(obj({ item: ref('catalog_item'), entitlements: arr(ref('entitlement')), petAccess: nullable(obj({ state: en('owned', 'visiting', 'available'), until: nullable(ref('timestamp')) })), expected: ref('ownership') }), 'conformance');
const nextValues = Object.fromEntries([...base.files].filter(([name]) => name.startsWith('fixtures/')).map(([name, body]) => [name, JSON.parse(body)]));
function extra(name, message, value, expect = 'accept', violation, legacyExpect) {
  const file = `fixtures/${name}.json`;
  next.fixtures.push({ file, message, expect, ...(violation ? { violation } : {}), ...(legacyExpect ? { legacy_expect: legacyExpect } : {}) });
  nextValues[file] = value;
}
const owned = { state: 'owned', source: 'gift', assistantIds: [], until: null };
extra('v11-catalog-gift-owned', 'catalog.response', { items: [{ ...item, ownership: owned, deliverable: true }] });
extra('v11-catalog-visiting', 'catalog.response', { items: [{ ...item, ownership: { state: 'visiting', source: 'visit', assistantIds: [], until: UNTIL }, deliverable: true }] });
extra('v11-catalog-unavailable', 'catalog.response', { items: [{ ...item, ownership: { state: 'available', source: null, assistantIds: [], until: null }, deliverable: false }] });
const hubItem = { ...item, itemId: 'skill/official/productivity/example', kind: 'skill', offer: null, install: { source: 'hermes_hub', id: 'official/productivity/example' } };
extra('v11-catalog-hub-skill', 'catalog.response', { items: [hubItem] });
for (const source of next.types.source.enum) extra(`v11-entitlement-${source}`, 'entitlements.response', { entitlements: [{ ...entitlement, source }] });
extra('v11-result-gift-owned', 'purchase.result', { outcome: 'already_owned', purchase: null, entitlement: { ...entitlement, source: 'gift' } });
extra('v11-cancel-source-purchase', 'cancel.result', { ...agentEntitlement, source: 'purchase', subscription: { ...subscription, state: 'cancelled' } });
extra('v11-source-unknown', 'entitlements.response', { entitlements: [{ ...entitlement, source: 'redeem_code' }] }, 'reject', 'variant', 'accept');
extra('v11-ownership-visit-as-owned', 'catalog.response', { items: [{ ...item, ownership: { ...owned, source: 'visit' } }] }, 'reject', 'variant', 'accept');
extra('v11-requires-public-leak', 'catalog.response', { items: [{ ...item, requires: ['store.ownership.1'] }] }, 'reject', 'forbidden_field', 'accept');
const claimValue = { audience: 'atum-marketplace-store-v1', principal: ID.principal, assistantId: null, method: 'GET', path: '/atum-store/catalog', digest: createHash('sha256').update('').digest('hex'), issuedAt: 1791244800, expiresAt: 1791244830 };
extra('assertion-eight-claims', 'assertion.claims', claimValue);
extra('assertion-nine-claims', 'assertion.claims', { ...claimValue, caps: ['skills.hub.1', 'store.ownership.1'] });
extra('assertion-empty-caps', 'assertion.claims', { ...claimValue, caps: [] }, 'reject', 'bound');
extra('assertion-extra-claim', 'assertion.claims', { ...claimValue, arbitrary: true }, 'reject', 'unknown_field');
extra('assertion-expiry-too-long', 'assertion.claims', { ...claimValue, expiresAt: claimValue.expiresAt + 1 }, 'reject', 'invariant');
extra('marketplace-requires-hub', 'marketplace.catalog.response', { items: [{ ...hubItem, requires: ['skills.hub.1'] }] });
extra('gateway-readiness-on', 'readiness.response', { body: { mode: 'on', at: claimValue.issuedAt }, signature: '0'.repeat(64) });
extra('gateway-readiness-off', 'readiness.response', { body: { mode: 'off', at: claimValue.issuedAt }, signature: '0'.repeat(64) });
extra('gateway-readiness-unsigned', 'readiness.response', { body: { mode: 'on', at: claimValue.issuedAt } }, 'reject', 'missing');
for (const [name, header, effective] of [
  ['absent', null, []], ['empty', '', []], ['valid', 'store.ownership.1, skills.hub.1', ['skills.hub.1', 'store.ownership.1']],
  ['duplicate', 'skills.hub.1, skills.hub.1', ['skills.hub.1']], ['unknown', 'future.feature.1', []],
  ['malformed', 'skills.hub.1, INVALID', []], ['too-many', Array.from({ length: 17 }, () => 'skills.hub.1').join(','), []],
  ['too-long', 'a'.repeat(257), []],
]) extra(`capabilities-${name}`, 'capabilities.case', { header, effective });
for (const [name, chosenItem, entitlements, petAccess, expected] of [
  ['gift', item, [{ ...entitlement, source: 'gift' }], null, owned],
  ['purchased', item, [{ ...entitlement, source: 'purchase' }], null, { ...owned, source: 'purchase' }],
  ['visiting', item, [], { state: 'visiting', until: UNTIL }, { state: 'visiting', source: 'visit', assistantIds: [], until: UNTIL }],
  ['available', item, [], null, { state: 'available', source: null, assistantIds: [], until: null }],
  ['skill-assistant', { ...item, itemId: skillEntitlement.itemId, kind: 'skill' }, [{ ...skillEntitlement, source: 'purchase' }], null, { state: 'owned', source: 'purchase', assistantIds: [ID.assistant], until: null }],
  ['owned-over-visit', item, [{ ...entitlement, source: 'gift' }], { state: 'visiting', until: UNTIL }, owned],
]) extra(`ownership-${name}`, 'ownership.case', { item: chosenItem, entitlements, petAccess, expected });

pack('spec/store/v1.1', next, `# atum.store/1.1 — capability-gated additive Store contract

Plan2 ST-0. Base: atum.store/1, digest ${base.sha256}. All base schemas and
fixtures are retained; new public keys are optional. The conformance test proves accepted
public wire fixtures still parse with the verbatim installed v0.18.2 validator and that
stripping ownership/source/deliverable/install yields the same valid baseline projection.
Internal assertion/readiness and ownership/header test cases are separate messages, not
desktop API responses. Rejected new metadata may be stripped by an old parser; it is
the capability-aware provider's responsibility to reject it. Runtime code lands in ST-1+.

## Capabilities and projection

Atum-Store-Capabilities applies to every /api/matrix/v1/store/* request. Tokens match
^[a-z][a-z0-9-]*([.][a-z0-9-]+)*[.][0-9]{1,3}$, maximum16 tokens and256 UTF-8 bytes.
Trim surrounding token whitespace; drop unknown tokens, deduplicate and sort. A malformed,
over-length or over-count header is absent, never a client error. Count tokens before
deduplication. An effective empty set uses the no-capability baseline, not declared delivery.
Known tokens: ${next.capability_catalogue.join(', ')}.
Reserved only, not accepted yet: ${next.reserved_capabilities.join(', ')}.
No-capability clients receive the unchanged v1 projection: no install/Hub items, ownership,
deliverable/source additions or requires-gated items; pets still have assistantId:null.
The existing 0.18.3 compiled delivery constant is their default. Narrow that default only
after <2% requests for14 days and two weeks of0.18.4 as the auto-update target (owner D-3).

An internal item requires array never reaches a public response. Shell hides items missing
any requirement; Marketplace refuses purchase offer_unavailable durably before any hold.
Capabilities widen understanding only, never delivery readiness, ownership, review or price.
store.ownership.1 admits ownership/source/deliverable. skills.hub.1 admits install:hermes_hub
on free skill items with offer:null; this does not add a delivery enum. Skills Hub performs
its existing scan and confirmation; no entitlement/grant/order is written for installation.
skills.prefix.1 and agents.schedules.1 denote actual Mac delivery; iOS never claims a Mac
schedule capability. No-capability clients never see these newly gated listings.

## Ownership and grants

Marketplace already_owned is authoritative and prevents holds; projection is display only.
Pets are account-owned (assistantIds:[]); skills and hires are per-assistant. Permanent
grant sources are gift (rollout_gift), compensation and promo; purchased is source:purchase.
Grant policy permits pets only, never pet/hatch*; no grant HTTP route or redeemable code.
Visits stay in Supabase and are never entitlements; visiting Gigi remains purchasable.
An active entitlement takes precedence over a visit. Failed pet display reads omit visiting
while preserving the catalog; purchase ownership checks fail closed. Old Shell absence of
ownership invokes the client's current entitlement fallback. ST-3/ST-4 backfill and verify
exact existing gifts before deleting synthetic gifts; no rollout expansion is permitted.
ownership.case fixtures are future projectOwnership conformance vectors, not a new runtime
implementation. Invalid reads are errors, never empty ownership; grants are not expires-at
rows and expiry is not an index predicate. Every gifted pet must remain owned across art
revisions; relisting preserves SKU, uses a new immutable offer version and needs owner go.

## Signed assertion and readiness

Shell emits the existing eight claims when effective caps are empty; otherwise emits a
ninth caps claim containing sorted unique valid known tokens. HMAC covers caps as part of
the unchanged base64url JSON payload, lifetime30s, no extra claims accepted. Deploy an
8-or-9-claim Marketplace verifier before Shell starts sending caps. This pack's claim data
does not itself implement verification; ST-1 proves signature tamper/expiry and mirror parity.
Shell logs only store_request caps=none|declared; no principal/header values or content.

Gateway GET /store/ready returns {body:{mode:"on"|"off",at:epoch_seconds},signature:hex}.
HMAC-SHA256 uses the existing Store service key over UTF-8
"atum.store-ready/1\\0" followed by JSON.stringify({mode,at}) in that key order.
At most5s future skew; expired at at+120s. Cache for60s and never reuse an on sample
past signed expiry. Unreachable, unsigned, bad signature, expired or off fails closed:
paid skill/agent purchase refuses offer_unavailable before any hold/order. Pets unaffected.
ST-2 confirms network reachability or uses the same signed push envelope if necessary,
adds the failure alarm and exercises the real refusal and cache paths.
Readiness fixtures carry synthetic signature bytes for shape validation only; they are
not valid HMAC samples. ST-2 must generate and verify signatures with a test-only key.

## Paid execution binding — cloud join

ATUM_STORE_CLOUD_DELIVERY defaults off. An assistant with active paid skill/agent content
stays mac_only while off. Turning it on is insufficient without live store/tasks binding
evidence scoped to the principal, assistant and invocation. Cloud executor obtains the
protected revision through the broker and passes X-Atum-Store-* binding on every model call:
one hold per call, no unprotected fallback. A-PLAT owns DA admission and SQL binding,
A-APP owns controller/broker wiring; ST-11 supplies the helper/fake-controller test.
Prove an entitled cloud turn on H2 before owner flag flip and before cloud C0. Future
agents.schedules.cloud.1 remains reserved until C-MIG proves its conversion path.

## iOS and rollout

mobile-purchases/1.1 governs Store acquisition; mobile-native-api/1.1 admits the five Store
operations and keeps topups/tasks excluded. Protons are bought by StoreKit consumables
only on iOS; no PayOS/VietQR/top-up affordance, no redeemable grant code. No purchase CTA
before d1 validation; hires default off until legal P5. This frozen contract does not
authorize production deployment, migration apply, publication, grant, relist or price.
`, nextValues);

const mobile = baseAt('spec/mobile-purchases/v1');
pack('spec/mobile-purchases/v1.1', {
  contract_id: mobile.contract.contract_id, version: '1.1', status: 'frozen', pack_files: [],
  base: { contract: 'atum.mobile-purchases/1', path: 'spec/mobile-purchases/v1', sha256: mobile.sha256, rule: 'text amendment; base wire unchanged' },
  amendments: [
    { id: 'store-acquisition', sections: ['§1', '§9'], change: 'Store items use Protons per atum.store/1.1; on iOS Protons are sold only through StoreKit consumables. No PayOS, VietQR or top-up affordance.' },
    { id: 'grants', sections: ['§1'], change: 'Server-policy grants are not redeemable codes (Apple3.1.1). Items acquired elsewhere remain accessible on iOS under3.1.3(b), with Protons sold by IAP.' },
    { id: 'purchase-gates', sections: ['§1', '§9'], change: 'No purchase call to action before d1 validation is enabled; iOS hires default off until legal P5. Direct item IAP is later and requires an additive apple_iap source amendment.' },
  ], types: {}, directions: {}, messages: {}, invariants: [], state_machines: {}, fixtures: [],
}, `# atum.mobile-purchases/1.1 — Store acquisition text amendment

Frozen text amendment to atum.mobile-purchases/1 (${mobile.sha256}); all base wire
types, messages, invariants and fixtures remain unchanged. It clarifies the base's
existing Proton-based Store acquisition for the five operations in mobile-native-api/1.1.
Direct item IAP stays outside the base's scope; the native admission amendment lifts
only mobile-native-api/1's blanket Store-route exclusion.
Store items are acquired with Protons per atum.store/1.1. On iOS Protons are sold only
through StoreKit consumables; no top-up, PayOS or VietQR affordance. Server-policy grants
are never redeemable codes (Apple3.1.1); items acquired elsewhere show on iOS because
Protons are sold by IAP (3.1.3(b)). These are the approved plan's policy requirements,
not a claim of App Review approval. No purchase CTA before d1 validation is enabled;
hires default off until the owner's legal P5 check. Future direct item IAP adds source
apple_iap in another additive Store amendment before serving it. No current schema
accepts that reserved future source. No payment validator, StoreKit client or legal
switch is implemented or enabled by this amendment. Packs are checked by
pnpm verify:store-contracts; no frozen base file was edited.
`, {});

const native = baseAt('spec/mobile-native-api/v1');
const nativeNext = clone(native.contract);
nativeNext.version = '1.1';
nativeNext.base = { contract: 'atum.mobile-native-api/1', path: 'spec/mobile-native-api/v1', sha256: native.sha256, rule: 'additive admission amendment; base wire and fixtures retained' };
Object.assign(nativeNext.routes.operations, Object.fromEntries(Object.entries(baseContract.routes.operations).map(([route, [input, output]]) => [route.replace(' /', ' /store/'), [input === null || input === '{}' ? input : `atum.store/1.1 ${input}`, `atum.store/1.1 ${output}`]])));
nativeNext.store_excluded_operations = ['POST /store/topups', 'GET /store/topups/{id}', 'POST /store/tasks', 'POST /store/tasks/resolve'];
nativeNext.amendments = [{ id: 'store-admission', sections: ['§7'], change: 'Admit only the five Store operations listed here under existing native domain-grant authentication; supersedes the blanket /store/* exclusion. Topups/tasks stay excluded; mobile-purchases/1.1 supplies IAP gates.' }];
const nativeValues = Object.fromEntries([...native.files].filter(([name]) => name.startsWith('fixtures/')).map(([name, body]) => [name, JSON.parse(body)]));
pack('spec/mobile-native-api/v1.1', nativeNext, `# atum.mobile-native-api/1.1 — additive Store admission

Frozen additive amendment to atum.mobile-native-api/1 (${native.sha256}).
Every base type/message/direction/invariant/machine/route is retained and every fixture
is carried byte for byte. This supersedes only the base README§7 blanket /store/*
exclusion. It does not deploy routes or broaden authentication, scopes or custody.

Under the existing native domain grant (bearer, no cookie/Origin) admit:

| Operation | Request | Response |
|---|---|---|
| GET /store/catalog | none | atum.store/1.1 catalog.response |
| GET /store/entitlements | none | atum.store/1.1 entitlements.response |
| GET /store/purchases | none | atum.store/1.1 purchases.response |
| POST /store/purchases | atum.store/1.1 purchase.request, UUID Idempotency-Key header | atum.store/1.1 purchase.result |
| POST /store/entitlements/{id}/cancel | {} | atum.store/1.1 cancel.result |

Routes share /api/matrix/v1 base and the account derived by the existing authority;
the client never supplies principal/payer/price. The Store capability header describes
only what the phone actually delivers. Never declare agents.schedules.1 on iOS.
Excluded: all /store/topups and /store/tasks operations (tasks are desktop execution
bindings). The separately frozen mobile-purchases/1 Apple validation routes retain
their own admission and are unaffected by those exclusions. No PayOS/VietQR UI on iOS.
The acquisition amendment mobile-purchases/1.1 keeps purchase CTA off until d1 validation
and hires off until legal P5. This is the mobile handoff contract, not runtime admission
or purchase enablement. Vendors pin this directory and Store1.1 by digest and run the
same fixtures through real consumers. Check with pnpm verify:store-contracts.
`, nativeValues);
