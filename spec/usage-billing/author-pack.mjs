#!/usr/bin/env node
// Deterministically author the atum.usage-billing/1 pack (COST-PT slice C0).
//
//   node spec/usage-billing/author-pack.mjs
//   node spec/usage-billing/author-pack.mjs --check
//
// The pack is data only. Migration 0393 is its first provider; meters, wallet
// history, standing and purge are activated by later slices (P3-P8).
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = dirname(fileURLToPath(import.meta.url))
const targetDir = join(root, 'v1')
const check = process.argv.includes('--check')
const json = value => `${JSON.stringify(value, null, 2)}\n`
const compare = (left, right) => left < right ? -1 : left > right ? 1 : 0
const ref = name => ({ ref: name })
const object = (required, optional) => ({ type: 'object', required, ...(optional ? { optional } : {}) })
const nullable = schema => ({ anyOf: [schema, { type: 'null' }] })
const digest = files => {
  const hash = createHash('sha256')
  for (const [name, body] of files) {
    const path = Buffer.from(name, 'utf8')
    const pathLength = Buffer.alloc(4)
    const bodyLength = Buffer.alloc(8)
    pathLength.writeUInt32BE(path.length)
    bodyLength.writeBigUInt64BE(BigInt(body.length))
    hash.update(pathLength).update(path).update(bodyLength).update(body)
  }
  return hash.digest('hex')
}

const MAX = 9007199254740991
const GIB = 1073741824
const MONTH_HOURS = 730
const GIB_MONTH_BYTE_HOURS = GIB * MONTH_HOURS
const USD_VND = 27000
const AT_COST = 10000

// Category -> unit. cloud_computer is reserved: it has no unit, so no variant.
const UNITS = {
  cloud_compute: 'slot_second',
  agent_home_storage: 'byte_hour',
  drive_storage: 'byte_hour',
  embeddings: 'token',
  invite_email: 'message',
}
const CATEGORIES = [...Object.keys(UNITS), 'cloud_computer']
const variants = fields => ({
  anyOf: Object.entries(UNITS).map(([category, unit]) =>
    object({ ...fields.required, category: { const: category }, unit: { const: unit } }, fields.optional)),
})

const price = (quantity, rate) => Number((BigInt(quantity) * BigInt(rate.supplierMicroUsd) * BigInt(rate.usdVndRate)
  * BigInt(rate.markupBps)) / (BigInt(rate.perUnits) * 10000n))

const rates = {
  agent_home_storage: { v: 1, revision: 'agent_home_storage@20261102.1', category: 'agent_home_storage', unit: 'byte_hour',
    supplierMicroUsd: 25000, perUnits: GIB_MONTH_BYTE_HOURS, usdVndRate: USD_VND, markupBps: AT_COST,
    effectiveFrom: '2026-11-01T17:00:00Z' },
  drive_storage: { v: 1, revision: 'drive_storage@20261102.1', category: 'drive_storage', unit: 'byte_hour',
    supplierMicroUsd: 176000, perUnits: GIB_MONTH_BYTE_HOURS, usdVndRate: USD_VND, markupBps: AT_COST,
    effectiveFrom: '2026-11-01T17:00:00Z' },
  invite_email: { v: 1, revision: 'invite_email@20261102.1', category: 'invite_email', unit: 'message',
    supplierMicroUsd: 100, perUnits: 1, usdVndRate: USD_VND, markupBps: AT_COST,
    effectiveFrom: '2026-11-01T17:00:00Z' },
  // Illustrative: P3 publishes the compute rate only after reading the deployed taskSlots.
  cloud_compute: { v: 1, revision: 'cloud_compute@20261102.1', category: 'cloud_compute', unit: 'slot_second',
    supplierMicroUsd: 128800, perUnits: 3600, usdVndRate: USD_VND, markupBps: AT_COST,
    effectiveFrom: '2026-11-01T17:00:00Z' },
  embeddings: { v: 1, revision: 'embeddings@20261102.1', category: 'embeddings', unit: 'token',
    supplierMicroUsd: 10000, perUnits: 1000000, usdVndRate: USD_VND, markupBps: AT_COST,
    effectiveFrom: '2026-11-01T17:00:00Z' },
}

const person = '39300000-0000-4000-8000-000000000001'
const company = '39300000-0000-4000-8000-000000000002'
const agent = '39300000-0000-4000-8000-000000000003'
const op = n => `39300000-0000-4000-8000-0000000001${String(n).padStart(2, '0')}`
const line = n => `39300000-0000-4000-8000-0000000002${String(n).padStart(2, '0')}`
const day = { usageStart: '2026-11-01T17:00:00Z', usageEnd: '2026-11-02T17:00:00Z' }
const halfGibDay = (GIB / 2) * 24

const record = (payerKind, payer, category, quantity, sourceReference, window = day) => ({
  v: 1, idempotencyKey: `usage:${category}:${payer}:2026-11-02`, payerKind, payer,
  category, unit: UNITS[category], quantity, ...window, sourceReference,
})
const usageLine = (n, request, { funding = 'wallet', available, promo = 0, earned = 0, operation }) => {
  const cost = price(request.quantity, rates[request.category])
  const charged = funding === 'wallet' ? Math.min(cost, available) : 0
  const covered = funding === 'wallet' ? 0 : cost
  const shortfall = cost - charged - covered
  const p = Math.min(charged, promo)
  const e = Math.min(charged - p, earned)
  const state = funding !== 'wallet' ? 'covered' : shortfall === 0 ? 'charged' : charged === 0 ? 'unfunded' : 'partial'
  return {
    v: 1, lineId: line(n), ...request, rateRevision: rates[request.category].revision, funding, state,
    costMicroProtons: cost, chargedMicroProtons: charged, coveredMicroProtons: covered,
    shortfallMicroProtons: shortfall, split: { promo: p, earned: e, paid: charged - p - e },
    operation: charged > 0 ? op(operation ?? n) : null, reversal: null, recordedAt: '2026-11-02T17:05:00.000000Z',
  }
}

const homeRecord = record('personal', person, 'agent_home_storage', halfGibDay, `agent_home:${agent}`)
const drivePersonal = record('personal', person, 'drive_storage', GIB * 24, 'drive:personal')
const companyDrive = record('company', company, 'drive_storage', 2 * GIB * 24, 'drive:company')
const companyEmail = record('company', company, 'invite_email', 3, 'company_invite:2026-11-02')
const turnWindow = { usageStart: '2026-11-02T03:00:00Z', usageEnd: '2026-11-02T03:00:46Z' }
const turn = (payerKind, payer, key) => ({ ...record(payerKind, payer, 'cloud_compute', 46, `cloud_turn:${key}`, turnWindow),
  idempotencyKey: `usage:cloud_compute:${key}` })

const lines = {
  'line.personal-home-storage.charged': usageLine(1, homeRecord, { available: 50000000, promo: 5000000 }),
  'line.company-invite-email.charged': usageLine(2, companyEmail, { available: 20000000000, promo: 20000000000 }),
  'line.personal-drive-storage.partial': usageLine(3, drivePersonal, { available: 100000000, promo: 60000000 }),
  'line.company-drive-storage.unfunded': usageLine(4, companyDrive, { available: 0 }),
  'line.personal-turn-compute.charged': usageLine(5, turn('personal', person, '39300000-0000-4000-8000-000000000301'),
    { available: 80000000, promo: 10000000, earned: 20000000 }),
  'line.company-turn-compute.charged': usageLine(6, turn('company', company, '39300000-0000-4000-8000-000000000302'),
    { available: 90000000000 }),
  'line.trial-turn-compute.covered': usageLine(7, turn('personal', person, '39300000-0000-4000-8000-000000000303'),
    { funding: 'trial' }),
  'line.paid-access-turn-compute.covered': usageLine(8, turn('personal', person, '39300000-0000-4000-8000-000000000304'),
    { funding: 'included' }),
}

const fixtures = []
const files = {}
const add = (name, message, body, expect = 'accept', violation) => {
  const file = `fixtures/${name}.json`
  files[file] = json(body)
  fixtures.push({ file, message, expect, ...(violation ? { violation } : {}) })
}
const addMachine = (name, machine, steps, expect = 'accept', violation) => {
  const file = `fixtures/${name}.sequence.json`
  files[file] = json({ steps })
  fixtures.push({ file, machine, expect, ...(violation ? { violation } : {}) })
}

for (const category of ['agent_home_storage', 'drive_storage', 'invite_email', 'cloud_compute', 'embeddings'])
  add(`rate.${category.replaceAll('_', '-')}`, 'usage.rate', rates[category])
add('rate-marked-up.reject', 'usage.rate', { ...rates.drive_storage, markupBps: 15000 }, 'reject', 'variant')
add('rate-unit-mismatch.reject', 'usage.rate', { ...rates.drive_storage, unit: 'message' }, 'reject', 'variant')
add('rate-cloud-computer-reserved.reject', 'usage.rate',
  { ...rates.drive_storage, revision: 'cloud_computer@20261102.1', category: 'cloud_computer' }, 'reject', 'variant')

add('record.personal-home-storage.request', 'usage.record.request', homeRecord)
add('record.company-drive-storage.request', 'usage.record.request', companyDrive)
add('record.company-invite-email.request', 'usage.record.request', companyEmail)
add('record-priced-by-meter.reject', 'usage.record.request',
  { ...homeRecord, costMicroProtons: lines['line.personal-home-storage.charged'].costMicroProtons }, 'reject', 'forbidden_field')
add('record-names-rate.reject', 'usage.record.request', { ...homeRecord, rateRevision: rates.agent_home_storage.revision },
  'reject', 'forbidden_field')
add('record-zero-quantity.reject', 'usage.record.request', { ...homeRecord, quantity: 0 }, 'reject', 'variant')

const charged = lines['line.personal-home-storage.charged']
// A mistaken charge is reversed with ledger.reverse; the line stays and names the reversal.
lines['line.personal-home-storage.reversed'] = { ...charged, lineId: line(9),
  idempotencyKey: `${charged.idempotencyKey}:reversed`, operation: op(9), reversal: op(19) }
for (const [name, body] of Object.entries(lines)) add(name, 'usage.line', body)
add('line-split-mismatch.reject', 'usage.line', { ...charged, split: { ...charged.split, paid: charged.split.paid + 1 } },
  'reject', 'invariant')
add('line-unaccounted-cost.reject', 'usage.line', { ...charged, costMicroProtons: charged.costMicroProtons + 1 },
  'reject', 'invariant')
const partial = lines['line.personal-drive-storage.partial']
add('line-charged-with-shortfall.reject', 'usage.line', { ...partial, state: 'charged' }, 'reject', 'invariant')
const trial = lines['line.trial-turn-compute.covered']
add('line-trial-charged.reject', 'usage.line', {
  ...trial, chargedMicroProtons: trial.costMicroProtons, coveredMicroProtons: 0,
  split: { promo: trial.costMicroProtons, earned: 0, paid: 0 }, operation: op(7),
}, 'reject', 'invariant')

add('result.recorded', 'usage.record.result', { v: 1, state: 'recorded', line: charged })
add('result.nothing-due', 'usage.record.result', { v: 1, state: 'nothing_due', line: null })
add('result-recorded-without-line.reject', 'usage.record.result', { v: 1, state: 'recorded', line: null },
  'reject', 'variant')
add('result-recorded-bad-split.reject', 'usage.record.result',
  { v: 1, state: 'recorded', line: { ...charged, split: { ...charged.split, promo: charged.split.promo + 1 } } },
  'reject', 'invariant')

const entry = (l, at) => ({ v: 1, id: l.lineId, at, category: l.category, unit: l.unit, quantity: l.quantity,
  state: l.state, chargedMicroProtons: l.chargedMicroProtons, promoMicroProtons: l.split.promo,
  rateRevision: l.rateRevision, reversed: l.reversal !== null })
const storageEntry = entry(charged, '2026-11-02T17:05:00Z')
add('wallet.storage-day', 'wallet.usage.entry', storageEntry)
add('wallet.storage-day-reversed', 'wallet.usage.entry',
  entry(lines['line.personal-home-storage.reversed'], '2026-11-02T17:05:00Z'))
add('wallet.cloud-time', 'wallet.usage.entry', entry(lines['line.personal-turn-compute.charged'], '2026-11-02T03:00:46Z'))
add('wallet-leaks-payer.reject', 'wallet.usage.entry', { ...storageEntry, payer: person }, 'reject', 'forbidden_field')
add('wallet-leaks-balance.reject', 'wallet.usage.entry', { ...storageEntry, balanceMicroProtons: 1 }, 'reject',
  'forbidden_field')
add('wallet-promo-exceeds-charge.reject', 'wallet.usage.entry',
  { ...storageEntry, promoMicroProtons: storageEntry.chargedMicroProtons + 1 }, 'reject', 'invariant')

const purgeDueAt = '2026-12-02T17:05:00Z'
add('notice.low-balance', 'standing.notice', { v: 1, kind: 'low_balance', payerKind: 'personal' })
add('notice.suspended', 'standing.notice', { v: 1, kind: 'suspended', payerKind: 'company', purgeDueAt })
add('notice.purge-in-7-days', 'standing.notice', { v: 1, kind: 'purge_in_7_days', payerKind: 'personal', purgeDueAt })
add('notice.purge-in-1-day', 'standing.notice', { v: 1, kind: 'purge_in_1_day', payerKind: 'personal', purgeDueAt })
add('notice-with-amount.reject', 'standing.notice',
  { v: 1, kind: 'low_balance', payerKind: 'personal', availableProtons: 4000 }, 'reject', 'forbidden_field')
add('notice-suspended-without-due.reject', 'standing.notice', { v: 1, kind: 'suspended', payerKind: 'personal' },
  'reject', 'variant')

addMachine('standing.low-suspend-reinstate', 'payer_standing', [
  { from: 'active', to: 'low', event: 'below_low_threshold' },
  { from: 'low', to: 'suspended', event: 'unfunded' },
  { from: 'suspended', to: 'active', event: 'topped_up' },
])
addMachine('standing.purge', 'payer_standing', [
  { from: 'active', to: 'suspended', event: 'unfunded' },
  { from: 'suspended', to: 'purging', event: 'retention_elapsed' },
  { from: 'purging', to: 'purged', event: 'erase_receipts_complete' },
])
addMachine('standing.purged-revived.reject', 'payer_standing', [
  { from: 'active', to: 'suspended', event: 'unfunded' },
  { from: 'suspended', to: 'purging', event: 'retention_elapsed' },
  { from: 'purging', to: 'purged', event: 'erase_receipts_complete' },
  { from: 'purged', to: 'active', event: 'topped_up' },
], 'reject', 'transition')
addMachine('standing.suspended-skips-purge-wait.reject', 'payer_standing', [
  { from: 'active', to: 'purging', event: 'retention_elapsed' },
], 'reject', 'transition')

const micro = { type: 'integer', min: 0, max: MAX }
const lineFields = {
  required: {
    v: { const: 1 }, lineId: ref('uuid'), idempotencyKey: ref('idempotency_key'), payerKind: ref('payer_kind'),
    payer: ref('uuid'), quantity: ref('quantity'), usageStart: ref('timestamp'), usageEnd: ref('timestamp'),
    sourceReference: ref('source_reference'), rateRevision: ref('rate_revision'), funding: ref('funding'),
    state: ref('line_state'), costMicroProtons: { type: 'integer', min: 1, max: MAX }, chargedMicroProtons: micro,
    coveredMicroProtons: micro, shortfallMicroProtons: micro,
    split: object({ promo: micro, earned: micro, paid: micro }), operation: nullable(ref('uuid')),
    reversal: nullable(ref('uuid')),
    recordedAt: ref('timestamp'),
  },
}
const lineRules = prefix => {
  const p = path => `${prefix}${path}`
  const message = prefix ? 'usage.record.result' : 'usage.line'
  const when = (path, equals) => ({ when: { path: p(path), equals } })
  const id = name => prefix ? `result_${name}` : name
  const rules = [
    { id: id('cost_is_accounted'), message, op: 'eq', left: p('costMicroProtons'),
      right: [p('chargedMicroProtons'), p('coveredMicroProtons'), p('shortfallMicroProtons')] },
    { id: id('split_is_the_charge'), message, op: 'eq', left: p('chargedMicroProtons'),
      right: [p('split.promo'), p('split.earned'), p('split.paid')] },
    { id: id('charged_has_no_shortfall'), message, op: 'le', left: p('shortfallMicroProtons'), right: [],
      ...when('state', 'charged') },
    { id: id('unfunded_charges_nothing'), message, op: 'le', left: p('chargedMicroProtons'), right: [],
      ...when('state', 'unfunded') },
    { id: id('covered_charges_nothing'), message, op: 'le', left: p('chargedMicroProtons'), right: [],
      ...when('state', 'covered') },
    { id: id('covered_has_no_shortfall'), message, op: 'le', left: p('shortfallMicroProtons'), right: [],
      ...when('state', 'covered') },
    { id: id('wallet_covers_nothing'), message, op: 'le', left: p('coveredMicroProtons'), right: [],
      ...when('funding', 'wallet') },
  ]
  return rules
}

const contract = {
  contract_id: 'atum.usage-billing',
  version: 1,
  status: 'frozen',
  pack_files: [],
  row: 'COST-PT slice C0. Owner rulings 2026-11-01/02: pass through only costs a user directly uses, at cost (markup 10,000 bps); inference keeps 1.5x; never overdraw; low warning, suspension at zero, data kept one month.',
  providers: ['platform migration 0393: ledger.usage_rates, ledger.usage_lines, ledger.charge_usage'],
  consumers: ['P3 compute settle', 'P4 daily storage/email meter', 'P5 promotion reserve report', 'P6 standing', 'P8 wallet history'],
  parameters: {
    micro_protons_per_proton: 1000000,
    at_cost_markup_bps: AT_COST,
    usd_vnd_rate: USD_VND,
    gib_bytes: GIB,
    month_hours: MONTH_HOURS,
    gib_month_byte_hours: GIB_MONTH_BYTE_HOURS,
    category_units: UNITS,
    reserved_categories: ['cloud_computer'],
    direct_charge_kinds: { agent_home_storage: 'usage_storage', drive_storage: 'usage_storage', invite_email: 'usage_email' },
    spend_order: ['promo', 'earned', 'paid'],
  },
  types: {
    uuid: { type: 'string', min: 36, max: 36, pattern: '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' },
    timestamp: { type: 'string', min: 20, max: 27,
      pattern: '[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{1,6})?Z' },
    idempotency_key: { type: 'string', min: 1, max: 160, pattern: '[A-Za-z0-9][A-Za-z0-9._:-]*' },
    source_reference: { type: 'string', min: 3, max: 200, pattern: '[a-z_]+:[A-Za-z0-9._:-]+' },
    rate_revision: { type: 'string', min: 12, max: 60, pattern: '[a-z_]+@[0-9]{8}[.][0-9]{1,3}' },
    payer_kind: { enum: ['personal', 'company'] },
    category: { enum: CATEGORIES },
    funding: { enum: ['wallet', 'trial', 'included'] },
    line_state: { enum: ['charged', 'partial', 'unfunded', 'covered'] },
    quantity: { type: 'integer', min: 1, max: MAX },
    usage_line: variants(lineFields),
  },
  directions: {
    operator_to_ledger: { forbidden_fields: [] },
    meter_to_ledger: { forbidden_fields: ['rateRevision', 'markupBps', 'usdVndRate', 'supplierMicroUsd', 'perUnits',
      'split', 'operation', 'funding', '*microprotons*', '*micro_protons*', 'balance*', 'available*'] },
    ledger_to_platform: { forbidden_fields: ['balance*', 'available*'] },
    platform_to_owner: { forbidden_fields: ['payer', 'payerKind', 'idempotencyKey', 'sourceReference', 'operation',
      'supplierMicroUsd', 'perUnits', 'usdVndRate', 'balance*', 'available*', 'remaining*'] },
    standing_to_owner: { forbidden_fields: ['*proton*', 'balance*', 'available*', 'remaining*'] },
  },
  messages: {
    'usage.rate': { direction: 'operator_to_ledger', schema: variants({ required: {
      v: { const: 1 }, revision: ref('rate_revision'), supplierMicroUsd: { type: 'integer', min: 1, max: MAX },
      perUnits: { type: 'integer', min: 1, max: MAX }, usdVndRate: { type: 'integer', min: 1, max: 1000000 },
      markupBps: { const: AT_COST }, effectiveFrom: ref('timestamp'),
    } }) },
    'usage.record.request': { direction: 'meter_to_ledger', schema: variants({ required: {
      v: { const: 1 }, idempotencyKey: ref('idempotency_key'), payerKind: ref('payer_kind'), payer: ref('uuid'),
      quantity: ref('quantity'), usageStart: ref('timestamp'), usageEnd: ref('timestamp'),
      sourceReference: ref('source_reference'),
    } }) },
    'usage.line': { direction: 'ledger_to_platform', schema: ref('usage_line') },
    'usage.record.result': { direction: 'ledger_to_platform', schema: { anyOf: [
      object({ v: { const: 1 }, state: { const: 'recorded' }, line: ref('usage_line') }),
      object({ v: { const: 1 }, state: { const: 'nothing_due' }, line: { type: 'null' } }),
    ] } },
    'wallet.usage.entry': { direction: 'platform_to_owner', schema: variants({ required: {
      v: { const: 1 }, id: ref('uuid'), at: ref('timestamp'), quantity: ref('quantity'), state: ref('line_state'),
      chargedMicroProtons: micro, promoMicroProtons: micro, rateRevision: ref('rate_revision'),
      reversed: { type: 'boolean' },
    } }) },
    'standing.notice': { direction: 'standing_to_owner', schema: { anyOf: [
      object({ v: { const: 1 }, kind: { const: 'low_balance' }, payerKind: ref('payer_kind') }),
      ...['suspended', 'purge_in_7_days', 'purge_in_1_day'].map(kind =>
        object({ v: { const: 1 }, kind: { const: kind }, payerKind: ref('payer_kind'), purgeDueAt: ref('timestamp') })),
    ] } },
  },
  invariants: [
    ...lineRules(''),
    ...lineRules('line.'),
    { id: 'promo_within_charge', message: 'wallet.usage.entry', op: 'le', left: 'promoMicroProtons',
      right: ['chargedMicroProtons'] },
  ],
  state_machines: {
    payer_standing: {
      states: ['active', 'low', 'suspended', 'purging', 'purged'],
      initial: ['active'],
      terminal: ['purged'],
      transitions: [
        ['active', 'low', 'below_low_threshold'],
        ['low', 'active', 'topped_up'],
        ['active', 'suspended', 'unfunded'],
        ['low', 'suspended', 'unfunded'],
        ['suspended', 'active', 'topped_up'],
        ['suspended', 'purging', 'retention_elapsed'],
        ['purging', 'active', 'topped_up'],
        ['purging', 'purged', 'erase_receipts_complete'],
      ],
    },
  },
  fixtures: [],
}

// The operation/charge pairing (null exactly when nothing was charged) is a relation the data
// checker cannot state; the TypeScript schema and 0393's table constraint enforce it.
contract.fixtures = fixtures.sort((a, b) => compare(a.file, b.file))
files['README.md'] = readFileSync(join(root, 'readme-1.md'), 'utf8')
contract.pack_files = ['README.md', 'contract.json', ...Object.keys(files).filter(name => name.startsWith('fixtures/'))]
  .sort(compare)
files['contract.json'] = json(contract)
const ordered = contract.pack_files.map(name => [name, Buffer.from(files[name], 'utf8')])
files['PINNED-SHA256'] = `${digest(ordered)}\n`

const expected = new Set(Object.keys(files))
if (check) {
  const actual = existsSync(join(targetDir, 'fixtures'))
    ? readdirSync(join(targetDir, 'fixtures')).map(name => `fixtures/${name}`)
    : []
  const problems = []
  for (const [name, body] of Object.entries(files)) {
    const path = join(targetDir, name)
    if (!existsSync(path) || readFileSync(path, 'utf8') !== body) problems.push(`stale ${name}`)
  }
  for (const name of actual) if (!expected.has(name)) problems.push(`unexpected ${name}`)
  if (problems.length) { console.error(problems.join('\n')); process.exit(1) }
  console.log(`USAGE_BILLING_PACK_OK files=${expected.size} pin=${files['PINNED-SHA256'].trim()}`)
} else {
  mkdirSync(join(targetDir, 'fixtures'), { recursive: true })
  for (const [name, body] of Object.entries(files)) writeFileSync(join(targetDir, name), body)
  console.log(`wrote ${relative(process.cwd(), targetDir)} pin=${files['PINNED-SHA256'].trim()}`)
}
