import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'
import { additiveProblems } from './s1/additivity.mjs'

// Focused relations for spec/work-route/v1.2 (the subscription amendment) that the generic pack checker cannot express.
const read = file => JSON.parse(readFileSync(file, 'utf8'))
const v11 = read('spec/work-route/v1.1/contract.json')
const v12 = read('spec/work-route/v1.2/contract.json')
const p = v12.parameters
const fixtures = message => v12.fixtures.filter(entry => entry.message === message && entry.expect === 'accept').map(entry => ({ file: entry.file, body: read(`spec/work-route/v1.2/${entry.file}`) }))

test('the pack is exactly what its authoring script writes', () => {
  const out = execFileSync('node', ['spec/work-route/author-pack-1.2.mjs', '--check'], { encoding: 'utf8' })
  assert.match(out, /^OK work-route 1\.2 pack matches/u)
})

test('1.2 is an additive minor of 1.1: pinned, untouched, every inherited fixture byte for byte', () => {
  const shared = { ...v12, parameters: { ...v12.parameters } }
  for (const [key, value] of Object.entries(v11.parameters)) {
    assert.deepEqual(v12.parameters[key], value, `${key} is unchanged`)
    shared.parameters[key] = value
  }
  assert.deepEqual(additiveProblems(v11, shared), [])
  assert.equal(v12.contract_id, v11.contract_id)
  assert.equal(v12.version, '1.2')
  assert.equal(v12.base.sha256, readFileSync('spec/work-route/v1.1/PINNED-SHA256', 'utf8').trim())
  for (const file of v11.pack_files.filter(name => name.startsWith('fixtures/'))) {
    assert.ok(v12.pack_files.includes(file), `${file} is inherited`)
    assert.deepEqual(readFileSync(`spec/work-route/v1.2/${file}`), readFileSync(`spec/work-route/v1.1/${file}`), file)
  }
  const added = Object.keys(v12.messages).filter(name => !(name in v11.messages)).sort()
  assert.deepEqual(added, [
    'work.agent.subscriptions', 'work.consent.record', 'work.consent.revoke', 'work.consent.set', 'work.consent.snapshot',
    'work.mac.subscription', 'work.mac.subscription.reply', 'work.subscription.state', 'work.vector.cloud_plan', 'work.vector.plan_launch',
  ])
})

test('only optional keys and enum values were added to inherited messages: a 1.1 reader is never sent a key it does not know', () => {
  for (const name of ['sync_pull', 'sync_page', 'sync_ack', 'launch_arguments']) {
    assert.deepEqual(v12.types[name].required, v11.types[name].required, `${name} keeps its required keys`)
  }
  assert.deepEqual(Object.keys(v12.types.sync_pull.optional), ['contract'])
  assert.deepEqual(Object.keys(v12.types.sync_page.optional), ['consent'])
  assert.deepEqual(Object.keys(v12.types.sync_ack.optional), ['consentRevision'])
  assert.deepEqual(Object.keys(v12.types.launch_arguments.optional), ['plan'])
  assert.deepEqual(v12.types.sync_pull.optional.contract, { enum: ['1.2'] }, 'the page carries a snapshot only for a pull that asks for 1.2')
  assert.deepEqual(v12.types.refusal_reason.enum.slice(0, v11.types.refusal_reason.enum.length), v11.types.refusal_reason.enum)
})

test('a subscription fact and a consent record carry no secret and no identity of the login', () => {
  const facts = new Set([...Object.keys(v12.types.subscription_report.required), ...Object.keys(v12.types.subscription_fact.required), ...Object.keys(v12.types.subscription_fact.optional)])
  for (const name of facts) assert.ok(!/token|secret|email|login|password|bearer|plan_?name/iu.test(name), `${name} is not a secret`)
  const forbidden = new Set(v12.directions.mac_to_platform_subscription.forbidden_fields)
  for (const name of ['email', 'login', 'accountEmail', 'planName', 'organization', 'grant', '*token*', '*secret*', 'threadId', 'requestId', 'ownerEvent']) assert.ok(forbidden.has(name), `${name} stays forbidden`)
  assert.deepEqual(v12.types.plan_provider.enum, ['codex'], 'Codex is the only plan (4b-1)')
  assert.ok(!('optional' in v12.types.consent_set), 'a consent has no field that is not named: nothing rides along')
  assert.ok(!Object.keys(v12.types.consent_set.required).some(name => /account|owner/iu.test(name)), 'the account is the session\'s, never a field')
  assert.ok(v12.directions.owner_to_platform.forbidden_fields.includes('accountId'))
})

test('consent is default off and scoped: the empty record is off at revision 0 and a set must name assistants and Macs', () => {
  const off = fixtures('work.consent.record').find(entry => entry.file.includes('off-default'))
  assert.deepEqual(off.body, { provider: 'codex', state: 'off', agents: [], devices: [], alsoWhenScheduled: false, revision: 0 })
  assert.equal(v12.types.consent_set.required.agents.min, 1)
  assert.equal(v12.types.consent_set.required.devices.min, 1)
  assert.equal(v12.types.consent_set.required.agents.max, p.consent_agents_max)
  assert.equal(v12.types.consent_set.required.devices.max, p.consent_devices_max)
  assert.ok(v12.types.consent_set.required.agents.unique && v12.types.consent_set.required.devices.unique)
})

test('the Mac\'s plan decision: first failure answers, stale beats everything, off beats the switch, the freshness bound is the contract\'s', () => {
  const order = ['plan_consent_stale', 'plan_consent_off', 'plan_switch_off', 'plan_not_scheduled']
  const decide = body => {
    if (body.headRegressed || body.snapshotAgeSeconds > body.boundSeconds) return order[0]
    if (body.consent !== 'on' || !body.agentNamed || !body.macNamed) return order[1]
    if (!body.localSwitch) return order[2]
    if (body.scheduled && !body.alsoWhenScheduled) return order[3]
    return 'allowed'
  }
  const seen = new Set()
  for (const { file, body } of fixtures('work.vector.plan_launch')) {
    assert.equal(body.expect, decide(body), file)
    assert.equal(body.boundSeconds, p.consent_freshness_bound_seconds, file)
    seen.add(body.expect)
  }
  for (const outcome of ['allowed', ...order]) assert.ok(seen.has(outcome), `a vector pins ${outcome}`)
  assert.deepEqual(v12.types.plan_refusal_reason.enum, order)
  assert.ok(p.consent_freshness_bound_seconds >= p.entitlement_sync_interval_seconds * 2, 'at least two pulls fit in the bound')
  assert.ok(p.subscription_fact_max_age_seconds > p.subscription_fact_refresh_seconds, 'a fact outlives its refresh')
})

test('the cloud holds, never switches provider: consent first, then connection, then the Mac having applied it', () => {
  const decide = body => !body.consented ? 'hold_consent' : !body.connected ? 'hold_connect' : body.appliedRevision >= body.consentRevision ? 'ask' : 'hold_applying'
  const seen = new Set()
  for (const { file, body } of fixtures('work.vector.cloud_plan')) { assert.equal(body.expect, decide(body), file); seen.add(body.expect) }
  for (const outcome of ['ask', 'hold_consent', 'hold_connect', 'hold_applying']) assert.ok(seen.has(outcome), `a vector pins ${outcome}`)
})

test('the semantic rules say what the lanes must do, and the README names every message and constant', () => {
  const rules = new Map(v12.semantic_rules.map(rule => [rule.id, rule.rule]))
  assert.match(rules.get('subscription_fact'), /never asks for one/u)
  assert.match(rules.get('consent'), /OFF by default/u)
  assert.match(rules.get('consent_delivery'), /not a new channel/u)
  assert.match(rules.get('plan_launch'), /fails closed|older gate fails closed/u)
  assert.match(rules.get('cloud_plan_read'), /never retries with another provider/u)
  const readme = readFileSync('spec/work-route/v1.2/README.md', 'utf8')
  for (const name of Object.keys(v12.messages).filter(name => !(name in v11.messages) && !name.startsWith('work.vector.'))) assert.ok(readme.includes(name), `README names ${name}`)
  for (const name of Object.keys(p).filter(name => !(name in v11.parameters) && name !== 'provisional_1_2' && name !== 'subscription_providers')) assert.ok(readme.includes(`\`${name}\``), `README lists ${name}`)
  for (const [key, value] of Object.entries(v11.parameters)) assert.deepEqual(p[key], value, key)
  assert.deepEqual(v12.state_machines, v11.state_machines)
})
