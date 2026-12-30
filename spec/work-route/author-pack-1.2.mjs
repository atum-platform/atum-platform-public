#!/usr/bin/env node
// Deterministically author the atum.work-route/1.2 pack: the subscription amendment (self-work slice B, owner
// 2026-11-22 "let's do it"; plan docs/plans/2026-11-21-self-work.md §10.2 gate 4a, §10.3 gate 4b). An ADDITIVE
// successor of v1.1: v1, v1.1 and every inherited fixture stay byte-for-byte as they are.
//
//   node spec/work-route/author-pack-1.2.mjs
//   node spec/work-route/author-pack-1.2.mjs --check
//
// What it adds (README section "Amendment 1.2: subscriptions"):
//  * G9: a token-free fact per Mac and provider ("Codex (a ChatGPT plan) is connected on this Mac"), reported by the Mac and
//    read by the account. It never carries a token, a login, a plan name or an email address.
//  * 4b-2: one consent record per account and plan (Codex only): opt-in, default off, scoped to named assistants and named
//    Macs, with a flag for scheduled use, revocable, recorded with a time. The owner's app sets and revokes it; the Mac and
//    the cloud read it.
//  * Revocation propagation inside the existing account sync: the pull names the contract, the page carries a state snapshot of
//    this Mac's scope, the ack reports the revision applied. No new channel.
//  * 4b-3: the launch tool may name the plan (`plan: "codex"`), and the Mac's decision is pinned by a reference rule and vectors.
// Data only: no route, token, migration. Everything inherited is kept or widened.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'
import assert from 'node:assert/strict'
import { additiveProblems } from '../_tools/s1/additivity.mjs'

const root = dirname(fileURLToPath(import.meta.url))
const baseDir = join(root, 'v1.1')
const targetDir = join(root, 'v1.2')
const check = process.argv.includes('--check')
const json = value => `${JSON.stringify(value, null, 2)}\n`
const compare = (a, b) => (a < b ? -1 : a > b ? 1 : 0)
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

const base = JSON.parse(readFileSync(join(baseDir, 'contract.json'), 'utf8'))
const contract = { ...base, parameters: { ...base.parameters }, directions: { ...base.directions }, types: { ...base.types }, messages: { ...base.messages } }
const outputs = new Map()
for (const file of base.pack_files) {
  if (file !== 'contract.json' && file !== 'README.md') outputs.set(file, readFileSync(join(baseDir, file)))
}

contract.version = '1.2'
contract.base = {
  contract: 'atum.work-route/1.1', path: 'spec/work-route/v1.1',
  sha256: readFileSync(join(baseDir, 'PINNED-SHA256'), 'utf8').trim(),
  rule: 'additive; inherited fixtures preserved byte for byte',
}
contract.row = `${base.row}. Amendment 1.2: subscriptions (Codex plan fact, opt-in consent, revocation inside the account sync, plan launch)`
contract.decisions = {
  ...base.decisions,
  A2: 'Owner, 2026-11-22 (slice B of the self-work plan, "let\'s do it"): the account remembers a token-free fact that a plan is connected on a Mac (gate 4a, G9), and a default-off, revocable consent record scoped to named assistants and Macs (gate 4b-2) that the Mac reads with the owner\'s session and the cloud reads for its handoff decision; revocation reaches the Mac on its next pull. Codex only (4b-1).',
}

// ----- parameters (new keys only)
contract.parameters.subscription_providers = ['codex']
contract.parameters.subscription_fact_refresh_seconds = 3600
contract.parameters.subscription_fact_max_age_seconds = 86400
contract.parameters.consent_freshness_bound_seconds = 300
contract.parameters.consent_agents_max = 256
contract.parameters.consent_devices_max = 32
// `provisional` itself is a frozen v1 key (the additivity rule refuses to change it), so 1.2 lists its own provisional values beside it.
contract.parameters.provisional_1_2 = [
  'subscription_fact_refresh_seconds', 'subscription_fact_max_age_seconds', 'consent_freshness_bound_seconds', 'consent_agents_max', 'consent_devices_max',
]

// ----- directions (new)
const secretish = ['*secret*', '*token*', '*bearer*', '*authorization*', '*cookie*', '*assertion*', '*password*']
const contentFields = ['task', 'prompt', 'message', 'content', 'body', 'threadId', 'requestId', 'ownerEvent', 'call', 't3Session', 't3SessionId', 'ownerSession', 'sessionId']
contract.directions.owner_to_platform = { forbidden_fields: ['grant', 'agent', 'account', 'accountId', 'owner', 'ownerId', 'ownerPrincipal', 'email', 'plan', 'login', ...contentFields, 'bearer', ...secretish] }
contract.directions.platform_to_owner = { forbidden_fields: ['grant', 'grantHash', ...contentFields, 'bearer', ...secretish] }
contract.directions.mac_to_platform_subscription = { forbidden_fields: ['grant', 'email', 'login', 'accountEmail', 'plan', 'planName', 'organization', ...contentFields, 'bearer', ...secretish] }

// ----- types
const MAX = 9007199254740991
const caseId = { type: 'string', min: 1, max: 80, pattern: '[a-z][a-z0-9_-]*' }
contract.types.plan_provider = { enum: ['codex'] }
contract.types.subscription_report_state = { enum: ['connected', 'disconnected'] }
contract.types.subscription_status = { enum: ['connected', 'disconnected', 'stale'] }
contract.types.consent_state = { enum: ['on', 'off'] }
contract.types.plan_refusal_reason = { enum: ['plan_consent_stale', 'plan_consent_off', 'plan_switch_off', 'plan_not_scheduled'] }
contract.types.subscription_report = {
  type: 'object',
  required: {
    deviceServiceId: { ref: 'uuid' }, accountId: { ref: 'uuid' }, routeEpoch: { ref: 'positive_integer' },
    provider: { ref: 'plan_provider' }, state: { ref: 'subscription_report_state' }, observedAt: { ref: 'millis' },
  },
}
contract.types.subscription_report_reply = {
  type: 'object',
  required: {
    deviceServiceId: { ref: 'uuid' }, provider: { ref: 'plan_provider' }, state: { ref: 'subscription_report_state' },
    observedAt: { ref: 'millis' }, recordedAt: { ref: 'millis' },
  },
}
contract.types.consent_set = {
  type: 'object',
  required: {
    provider: { ref: 'plan_provider' },
    agents: { type: 'array', items: { ref: 'uuid' }, min: 1, max: 256, unique: true },
    devices: { type: 'array', items: { ref: 'uuid' }, min: 1, max: 32, unique: true },
    alsoWhenScheduled: { type: 'boolean' },
  },
}
contract.types.consent_revoke = { type: 'object', required: { provider: { ref: 'plan_provider' } } }
contract.types.consent_record = {
  type: 'object',
  required: {
    provider: { ref: 'plan_provider' }, state: { ref: 'consent_state' },
    agents: { type: 'array', items: { ref: 'uuid' }, min: 0, max: 256, unique: true },
    devices: { type: 'array', items: { ref: 'uuid' }, min: 0, max: 32, unique: true },
    alsoWhenScheduled: { type: 'boolean' }, revision: { ref: 'nonnegative_integer' },
  },
  optional: { grantedAt: { ref: 'millis' }, revokedAt: { ref: 'millis' } },
}
contract.types.subscription_fact = {
  type: 'object',
  required: { deviceServiceId: { ref: 'uuid' }, provider: { ref: 'plan_provider' }, status: { ref: 'subscription_status' } },
  // displayName: the owner's own name for the Mac, as the device-service registry already stores it (1 to 64 characters). A display
  // label only: never a credential, an identifier of a plan or a login.
  optional: { observedAt: { ref: 'millis' }, displayName: { type: 'string', min: 1, max: 64 } },
}
contract.types.subscription_state = {
  type: 'object',
  required: {
    issuedAt: { ref: 'millis' }, consent: { ref: 'consent_record' },
    facts: { type: 'array', items: { ref: 'subscription_fact' }, min: 0, max: 64 },
  },
}
// This Mac's slice of the consent record, carried by the sync page: the assistants named for THIS Mac only (empty when this Mac is
// not named, when consent is off, or when the assistants are no longer entitled).
contract.types.consent_snapshot = {
  type: 'object',
  required: {
    provider: { ref: 'plan_provider' }, state: { ref: 'consent_state' }, revision: { ref: 'nonnegative_integer' },
    agents: { type: 'array', items: { ref: 'uuid' }, min: 0, max: 256, unique: true },
    alsoWhenScheduled: { type: 'boolean' },
  },
  optional: { grantedAt: { ref: 'millis' } },
}
contract.types.agent_subscription = {
  type: 'object',
  required: {
    deviceServiceId: { ref: 'uuid' }, provider: { ref: 'plan_provider' },
    consented: { type: 'boolean' }, alsoWhenScheduled: { type: 'boolean' }, connected: { type: 'boolean' },
    consentRevision: { ref: 'nonnegative_integer' }, appliedRevision: { ref: 'nonnegative_integer' },
  },
}
contract.types.agent_subscriptions = {
  type: 'object',
  required: { subscriptions: { type: 'array', items: { ref: 'agent_subscription' }, min: 0, max: 32 } },
}
contract.types.plan_launch_vector = {
  type: 'object',
  required: {
    caseId, consent: { ref: 'consent_state' }, agentNamed: { type: 'boolean' }, macNamed: { type: 'boolean' },
    snapshotAgeSeconds: { ref: 'nonnegative_integer' }, boundSeconds: { ref: 'positive_integer' }, headRegressed: { type: 'boolean' },
    localSwitch: { type: 'boolean' }, scheduled: { type: 'boolean' }, alsoWhenScheduled: { type: 'boolean' },
    expect: { enum: ['allowed', 'plan_consent_stale', 'plan_consent_off', 'plan_switch_off', 'plan_not_scheduled'] },
  },
}
contract.types.cloud_plan_vector = {
  type: 'object',
  required: {
    caseId, consented: { type: 'boolean' }, connected: { type: 'boolean' },
    consentRevision: { ref: 'nonnegative_integer' }, appliedRevision: { ref: 'nonnegative_integer' },
    expect: { enum: ['ask', 'hold_consent', 'hold_connect', 'hold_applying'] },
  },
}

// ----- widened base types (an optional key, a new enum value: kept-or-widened only)
contract.types.sync_pull = { ...base.types.sync_pull, optional: { contract: { enum: ['1.2'] } } }
contract.types.sync_page = { ...base.types.sync_page, optional: { consent: { ref: 'consent_snapshot' } } }
contract.types.sync_ack = { ...base.types.sync_ack, optional: { consentRevision: { ref: 'nonnegative_integer' } } }
contract.types.launch_arguments = { ...base.types.launch_arguments, optional: { ...(base.types.launch_arguments.optional ?? {}), plan: { ref: 'plan_provider' } } }
contract.types.refusal_reason = { ...base.types.refusal_reason, enum: [...base.types.refusal_reason.enum, ...contract.types.plan_refusal_reason.enum] }
for (const name of ['sync_pull', 'sync_page', 'sync_ack', 'launch_arguments']) assert.ok(!base.types[name].optional || name === 'launch_arguments', `${name}: no base optional keys to lose`)
void MAX

// ----- messages
contract.messages['work.mac.subscription'] = { direction: 'mac_to_platform_subscription', schema: { ref: 'subscription_report' } }
contract.messages['work.mac.subscription.reply'] = { direction: 'platform_to_mac', schema: { ref: 'subscription_report_reply' } }
contract.messages['work.consent.set'] = { direction: 'owner_to_platform', schema: { ref: 'consent_set' } }
contract.messages['work.consent.revoke'] = { direction: 'owner_to_platform', schema: { ref: 'consent_revoke' } }
contract.messages['work.consent.record'] = { direction: 'platform_to_owner', schema: { ref: 'consent_record' } }
contract.messages['work.subscription.state'] = { direction: 'platform_to_owner', schema: { ref: 'subscription_state' } }
contract.messages['work.consent.snapshot'] = { direction: 'platform_to_mac', schema: { ref: 'consent_snapshot' } }
contract.messages['work.agent.subscriptions'] = { direction: 'platform_to_agent', schema: { ref: 'agent_subscriptions' } }
contract.messages['work.vector.plan_launch'] = { direction: 'test_vector', schema: { ref: 'plan_launch_vector' } }
contract.messages['work.vector.cloud_plan'] = { direction: 'test_vector', schema: { ref: 'cloud_plan_vector' } }

// ----- fixtures
const DEVICE = '67000000-0000-4000-8000-0000000000d1'
const DEVICE2 = '67000000-0000-4000-8000-0000000000d2'
const ACCOUNT = '67000000-0000-4000-8000-0000000000a1'
const AGENT = '67000000-0000-4000-8000-000000000001'
const AGENT2 = '67000000-0000-4000-8000-000000000002'
const AT = 1795000000000
const added = []
const fx = (name, messageName, expect, body, violation) => {
  const file = `fixtures/${name}.json`
  assert.ok(!outputs.has(file), `${file} already exists in v1.1`)
  outputs.set(file, Buffer.from(json(body), 'utf8'))
  added.push({ file, message: messageName, expect, ...(expect === 'reject' ? { violation } : {}) })
}
const report = (overrides = {}) => ({ deviceServiceId: DEVICE, accountId: ACCOUNT, routeEpoch: 3, provider: 'codex', state: 'connected', observedAt: AT, ...overrides })
const record = (overrides = {}) => ({
  provider: 'codex', state: 'on', agents: [AGENT], devices: [DEVICE], alsoWhenScheduled: false, revision: 4, grantedAt: AT, ...overrides,
})
const snapshot = (overrides = {}) => ({ provider: 'codex', state: 'on', revision: 4, agents: [AGENT], alsoWhenScheduled: false, grantedAt: AT, ...overrides })
const page = (overrides = {}) => ({
  deviceServiceId: DEVICE, accountId: ACCOUNT, issuedAt: AT, fromSeq: 4, headSeq: 4, entitled: [AGENT], changes: [], hasMore: false, ...overrides,
})
const sub = (overrides = {}) => ({
  deviceServiceId: DEVICE, provider: 'codex', consented: true, alsoWhenScheduled: false, connected: true, consentRevision: 4, appliedRevision: 4, ...overrides,
})

// G9: the fact
fx('subscription-connected.accept', 'work.mac.subscription', 'accept', report())
fx('subscription-disconnected.accept', 'work.mac.subscription', 'accept', report({ state: 'disconnected' }))
fx('subscription-reply.accept', 'work.mac.subscription.reply', 'accept', { deviceServiceId: DEVICE, provider: 'codex', state: 'connected', observedAt: AT, recordedAt: AT + 1000 })
fx('subscription-claude.reject', 'work.mac.subscription', 'reject', report({ provider: 'claude' }), 'enum')
fx('subscription-antigravity.reject', 'work.mac.subscription', 'reject', report({ provider: 'antigravity' }), 'enum')
fx('subscription-stale-state.reject', 'work.mac.subscription', 'reject', report({ state: 'stale' }), 'enum')
fx('subscription-with-token.reject', 'work.mac.subscription', 'reject', { ...report(), accessToken: 'x'.repeat(40) }, 'forbidden_field')
fx('subscription-with-email.reject', 'work.mac.subscription', 'reject', { ...report(), email: 'person@example.test' }, 'forbidden_field')
fx('subscription-with-plan-name.reject', 'work.mac.subscription', 'reject', { ...report(), planName: 'pro' }, 'forbidden_field')
fx('subscription-with-refresh.reject', 'work.mac.subscription', 'reject', { ...report(), refreshToken: 'x' }, 'forbidden_field')
fx('subscription-unknown-field.reject', 'work.mac.subscription', 'reject', { ...report(), note: 'x' }, 'unknown_field')
fx('subscription-no-observed.reject', 'work.mac.subscription', 'reject', (({ observedAt, ...rest }) => rest)(report()), 'missing')
fx('subscription-epoch-zero.reject', 'work.mac.subscription', 'reject', report({ routeEpoch: 0 }), 'bound')

// 4b-2: the consent record, set by the owner's app
fx('consent-set.accept', 'work.consent.set', 'accept', { provider: 'codex', agents: [AGENT, AGENT2], devices: [DEVICE], alsoWhenScheduled: false })
fx('consent-set-scheduled.accept', 'work.consent.set', 'accept', { provider: 'codex', agents: [AGENT], devices: [DEVICE, DEVICE2], alsoWhenScheduled: true })
fx('consent-revoke.accept', 'work.consent.revoke', 'accept', { provider: 'codex' })
fx('consent-set-no-agents.reject', 'work.consent.set', 'reject', { provider: 'codex', agents: [], devices: [DEVICE], alsoWhenScheduled: false }, 'bound')
fx('consent-set-no-devices.reject', 'work.consent.set', 'reject', { provider: 'codex', agents: [AGENT], devices: [], alsoWhenScheduled: false }, 'bound')
fx('consent-set-duplicate-agent.reject', 'work.consent.set', 'reject', { provider: 'codex', agents: [AGENT, AGENT], devices: [DEVICE], alsoWhenScheduled: false }, 'unique')
fx('consent-set-all-assistants.reject', 'work.consent.set', 'reject', { provider: 'codex', agents: '*', devices: [DEVICE], alsoWhenScheduled: false }, 'type')
fx('consent-set-claude.reject', 'work.consent.set', 'reject', { provider: 'claude', agents: [AGENT], devices: [DEVICE], alsoWhenScheduled: false }, 'enum')
fx('consent-set-account.reject', 'work.consent.set', 'reject', { provider: 'codex', agents: [AGENT], devices: [DEVICE], alsoWhenScheduled: false, accountId: ACCOUNT }, 'forbidden_field')
fx('consent-set-no-flag.reject', 'work.consent.set', 'reject', { provider: 'codex', agents: [AGENT], devices: [DEVICE] }, 'missing')
fx('consent-set-too-many-devices.reject', 'work.consent.set', 'reject',
  { provider: 'codex', agents: [AGENT], devices: Array.from({ length: 33 }, (_, index) => `67000000-0000-4000-8000-${String(index + 1).padStart(12, '0')}`), alsoWhenScheduled: false }, 'bound')
fx('consent-revoke-scope.reject', 'work.consent.revoke', 'reject', { provider: 'codex', agents: [AGENT] }, 'unknown_field')

fx('consent-record-on.accept', 'work.consent.record', 'accept', record())
fx('consent-record-off-default.accept', 'work.consent.record', 'accept', { provider: 'codex', state: 'off', agents: [], devices: [], alsoWhenScheduled: false, revision: 0 })
fx('consent-record-revoked.accept', 'work.consent.record', 'accept', record({ state: 'off', agents: [], devices: [], revokedAt: AT + 5000, revision: 5 }))
fx('consent-record-with-token.reject', 'work.consent.record', 'reject', { ...record(), accessToken: 'x' }, 'forbidden_field')
fx('consent-record-bad-state.reject', 'work.consent.record', 'reject', record({ state: 'maybe' }), 'enum')
fx('consent-record-negative-revision.reject', 'work.consent.record', 'reject', record({ revision: -1 }), 'bound')

fx('subscription-state.accept', 'work.subscription.state', 'accept', {
  issuedAt: AT, consent: record(),
  facts: [{ deviceServiceId: DEVICE, provider: 'codex', status: 'connected', observedAt: AT - 1000, displayName: 'Studio Mac' }, { deviceServiceId: DEVICE2, provider: 'codex', status: 'stale', observedAt: AT - 90000000, displayName: 'MacBook Pro' }],
})
fx('subscription-state-empty.accept', 'work.subscription.state', 'accept', {
  issuedAt: AT, consent: { provider: 'codex', state: 'off', agents: [], devices: [], alsoWhenScheduled: false, revision: 0 }, facts: [],
})
fx('subscription-state-bad-status.reject', 'work.subscription.state', 'reject', {
  issuedAt: AT, consent: record(), facts: [{ deviceServiceId: DEVICE, provider: 'codex', status: 'expired' }],
}, 'enum')
fx('subscription-state-empty-name.reject', 'work.subscription.state', 'reject', {
  issuedAt: AT, consent: record(), facts: [{ deviceServiceId: DEVICE, provider: 'codex', status: 'connected', displayName: '' }],
}, 'bound')
fx('subscription-state-long-name.reject', 'work.subscription.state', 'reject', {
  issuedAt: AT, consent: record(), facts: [{ deviceServiceId: DEVICE, provider: 'codex', status: 'connected', displayName: 'x'.repeat(65) }],
}, 'bound')
fx('subscription-state-with-plan.reject', 'work.subscription.state', 'reject', {
  issuedAt: AT, consent: record(), facts: [{ deviceServiceId: DEVICE, provider: 'codex', status: 'connected', refreshToken: 'x' }],
}, 'forbidden_field')

// revocation propagation inside the account sync
fx('consent-snapshot-on.accept', 'work.consent.snapshot', 'accept', snapshot())
fx('consent-snapshot-off.accept', 'work.consent.snapshot', 'accept', { provider: 'codex', state: 'off', revision: 5, agents: [], alsoWhenScheduled: false })
fx('consent-snapshot-this-mac-not-named.accept', 'work.consent.snapshot', 'accept', snapshot({ agents: [] }))
fx('consent-snapshot-with-device-list.reject', 'work.consent.snapshot', 'reject', { ...snapshot(), devices: [DEVICE, DEVICE2] }, 'unknown_field')
fx('sync-pull-1-2.accept', 'work.sync.pull', 'accept', { deviceServiceId: DEVICE, accountId: ACCOUNT, appliedSeq: 4, routeEpoch: 3, contract: '1.2' })
fx('sync-pull-future-contract.reject', 'work.sync.pull', 'reject', { deviceServiceId: DEVICE, accountId: ACCOUNT, appliedSeq: 4, routeEpoch: 3, contract: '1.3' }, 'enum')
fx('sync-page-with-consent.accept', 'work.sync.page', 'accept', page({ consent: snapshot() }))
fx('sync-page-with-revocation.accept', 'work.sync.page', 'accept', page({ consent: { provider: 'codex', state: 'off', revision: 5, agents: [], alsoWhenScheduled: false } }))
fx('sync-page-consent-unknown-field.reject', 'work.sync.page', 'reject', page({ consent: { ...snapshot(), note: 'x' } }), 'unknown_field')
fx('sync-ack-consent-revision.accept', 'work.sync.ack', 'accept', { deviceServiceId: DEVICE, accountId: ACCOUNT, appliedSeq: 4, settledSeq: 4, routeEpoch: 3, appliedAt: AT, consentRevision: 5 })
fx('sync-ack-consent-negative.reject', 'work.sync.ack', 'reject', { deviceServiceId: DEVICE, accountId: ACCOUNT, appliedSeq: 4, settledSeq: 4, routeEpoch: 3, appliedAt: AT, consentRevision: -1 }, 'bound')

// the cloud's read and the launch tool's plan argument
fx('agent-subscriptions.accept', 'work.agent.subscriptions', 'accept', { subscriptions: [sub(), sub({ deviceServiceId: DEVICE2, consented: false, connected: false, consentRevision: 0, appliedRevision: 0 })] })
fx('agent-subscriptions-empty.accept', 'work.agent.subscriptions', 'accept', { subscriptions: [] })
fx('agent-subscriptions-with-thread.reject', 'work.agent.subscriptions', 'reject', { subscriptions: [{ ...sub(), threadId: 'mcp:launch:x' }] }, 'unknown_field')
fx('agent-subscriptions-claude.reject', 'work.agent.subscriptions', 'reject', { subscriptions: [sub({ provider: 'claude' })] }, 'enum')
fx('agent-subscriptions-too-many.reject', 'work.agent.subscriptions', 'reject',
  { subscriptions: Array.from({ length: 33 }, (_, index) => sub({ deviceServiceId: `67000000-0000-4000-8000-${String(index + 1).padStart(12, '0')}` })) }, 'bound')

const launch = (args = {}) => ({
  jsonrpc: '2.0', id: 7, method: 'tools/call',
  params: { name: 'launch', arguments: { requestId: 'wdXerh_MNHDw2Y71qqqc08', projectId: 'project-1', task: 'Summarise the repo', ownerEvent: '$abcDEF123', notAfter: AT + 60000, ...args } },
})
fx('call-launch-plan.accept', 'work.tools_call.request', 'accept', launch({ plan: 'codex' }))
fx('call-launch-plan-claude.reject', 'work.tools_call.request', 'reject', launch({ plan: 'claude' }), 'variant')
fx('call-launch-plan-object.reject', 'work.tools_call.request', 'reject', launch({ plan: { provider: 'codex' } }), 'variant')
fx('call-launch-provider-with-plan.reject', 'work.tools_call.request', 'reject', launch({ plan: 'codex', provider: 'codex' }), 'forbidden_field')
const plan = (reason) => ({
  gateId: { deviceServiceId: DEVICE, accountId: ACCOUNT, routeEpoch: 3 }, requestId: 'wdXerh_MNHDw2Y71qqqc08', class: 'refused', receipt: 'refused', reason,
})
const result = (answer) => ({ content: [{ type: 'text', text: 'Not started: this assistant is not allowed to use your plan right now.' }], structuredContent: answer, isError: true })
fx('result-plan-consent-off.accept', 'work.launch.result', 'accept', result(plan('plan_consent_off')))
fx('result-plan-consent-stale.accept', 'work.launch.result', 'accept', result(plan('plan_consent_stale')))
fx('result-plan-switch-off.accept', 'work.launch.result', 'accept', result(plan('plan_switch_off')))
fx('result-plan-not-scheduled.accept', 'work.launch.result', 'accept', result(plan('plan_not_scheduled')))
fx('result-plan-unknown-reason.reject', 'work.launch.result', 'reject', result(plan('plan_unknown')), 'variant')

// vectors: the Mac's decision (gate 4b-3) and the cloud's (it asks only when it can succeed)
const mac = (id, input, expect) => fx(`vector-plan-${id}.accept`, 'work.vector.plan_launch', 'accept', {
  caseId: id, consent: 'on', agentNamed: true, macNamed: true, snapshotAgeSeconds: 30, boundSeconds: 300, headRegressed: false,
  localSwitch: true, scheduled: false, alsoWhenScheduled: false, ...input, expect,
})
mac('allowed', {}, 'allowed')
mac('allowed-at-bound', { snapshotAgeSeconds: 300 }, 'allowed')
mac('scheduled-allowed', { scheduled: true, alsoWhenScheduled: true }, 'allowed')
mac('stale', { snapshotAgeSeconds: 301 }, 'plan_consent_stale')
mac('head-regressed', { headRegressed: true }, 'plan_consent_stale')
mac('stale-beats-off', { snapshotAgeSeconds: 900, consent: 'off' }, 'plan_consent_stale')
mac('consent-off', { consent: 'off', agentNamed: false, macNamed: false }, 'plan_consent_off')
mac('agent-not-named', { agentNamed: false }, 'plan_consent_off')
mac('mac-not-named', { macNamed: false }, 'plan_consent_off')
mac('switch-off', { localSwitch: false }, 'plan_switch_off')
mac('scheduled-not-consented', { scheduled: true }, 'plan_not_scheduled')
mac('off-beats-switch', { consent: 'off', localSwitch: false }, 'plan_consent_off')
fx('vector-plan-bad-expect.reject', 'work.vector.plan_launch', 'reject', {
  caseId: 'bad', consent: 'on', agentNamed: true, macNamed: true, snapshotAgeSeconds: 0, boundSeconds: 300, headRegressed: false,
  localSwitch: true, scheduled: false, alsoWhenScheduled: false, expect: 'plan_not_connected',
}, 'enum')
const cloud = (id, input, expect) => fx(`vector-cloud-plan-${id}.accept`, 'work.vector.cloud_plan', 'accept', {
  caseId: id, consented: true, connected: true, consentRevision: 4, appliedRevision: 4, ...input, expect,
})
cloud('ask', {}, 'ask')
cloud('ask-applied-newer', { appliedRevision: 5 }, 'ask')
cloud('no-consent', { consented: false }, 'hold_consent')
cloud('not-connected', { connected: false }, 'hold_connect')
cloud('not-applied', { appliedRevision: 3 }, 'hold_applying')
cloud('consent-beats-connect', { consented: false, connected: false }, 'hold_consent')
fx('vector-cloud-plan-bad-expect.reject', 'work.vector.cloud_plan', 'reject', { caseId: 'bad', consented: true, connected: true, consentRevision: 1, appliedRevision: 1, expect: 'launch' }, 'enum')

contract.fixtures = [...base.fixtures, ...added]

// ----- semantic rules (appended)
contract.semantic_rules = [
  ...base.semantic_rules,
  {
    id: 'subscription_fact',
    rule: 'Amendment 1.2, gate 4a / G9. The Mac tells the account, with the owner\'s signed-in session, whether the plan provider (codex, the only value) is connected on it: work.mac.subscription, state connected or disconnected, observedAt on the Mac\'s clock. The fact is a boolean and a time. It carries no token, login, email, plan name, organisation or refresh material, and the platform never asks for one; the login stays on the Mac under the maker\'s own client. The Mac reports on every change (connect, disconnect, account switch, sign-out, refresh failure that ends the login) and at least every subscription_fact_refresh_seconds while the app runs. The platform keeps one row per (Mac, provider), moves it forward only by observedAt (an older report is acknowledged and changes nothing; one more than clock_skew_tolerance_seconds in the future is refused), stamps its own recordedAt, and refuses a report for a revoked Mac, a route epoch behind its record, or any provider but codex. A read (work.subscription.state, work.agent.subscriptions) shows a connected fact older than subscription_fact_max_age_seconds as stale, and stale is never connected. A Mac with no fact reads as absent, not as disconnected, and absence is never evidence of a login. A device revocation or a native key rotation withdraws the fact.',
  },
  {
    id: 'consent',
    rule: 'Amendment 1.2, gate 4b-1 and 4b-2. There is at most one consent record per account and plan; codex is the only plan (Claude and Antigravity cannot be named). It is OFF by default: with no record, or after a revocation, the answer to every question is no. The owner\'s signed-in app sets it (work.consent.set: the assistants and the Macs it names, and alsoWhenScheduled) and revokes it (work.consent.revoke); the account is the session\'s, never a field. A set replaces the whole scope, bumps the record\'s revision and records grantedAt on the platform\'s clock; a revoke turns it off, bumps the revision, records revokedAt and keeps nothing of the scope. A set may name only assistants that are the owner\'s active, entitled assistants and Macs that are the owner\'s active Macs with a Work route; it is refused otherwise. The effective scope is read live: an assistant that stops being entitled, or a Mac that is revoked, drops out of every read and snapshot without any change by the owner, and re-joining entitlement never revives a name the owner removed. alsoWhenScheduled is true only when the owner chose it; it is the single thing that lets a launch without a fresh owner message use the plan.',
  },
  {
    id: 'consent_delivery',
    rule: 'Amendment 1.2: revocation inside the existing account sync, not a new channel. A Mac that speaks 1.2 adds contract "1.2" to work.sync.pull. The platform then answers with the usual page and a consent snapshot (work.consent.snapshot): this Mac\'s slice of the record, state, revision, the assistants named for THIS Mac that are entitled now, alsoWhenScheduled, grantedAt; the snapshot is state, not a log, so it needs no gap rule and a repeated page changes nothing. A pull that does not say 1.2 gets today\'s page byte for byte (no key it does not know). The Mac applies the snapshot durably, in the same step as the page, and its next work.sync.ack carries consentRevision, the revision it applied; the platform keeps it per Mac and never lowers it. Revoking therefore reaches a Mac on its next pull (within entitlement_sync_interval_seconds while it runs) and the platform learns it landed from the next ack. When the snapshot says off, or no longer names an assistant, the Mac drops that assistant\'s plan permit and interrupts the plan threads that assistant started, the same way it handles a revoked agent, and settles them with the usual settlement report.',
  },
  {
    id: 'plan_launch',
    rule: 'Amendment 1.2, gate 4b-3: the Mac refuses a plan launch without a live consent record. The cloud asks for the plan with the launch tool\'s one optional argument plan: "codex"; it names no provider, model or instance (those stay the gate\'s) and an argument the gate does not know is refused unknown_field, so an older gate fails closed. The Mac decides in this order and the first failure answers (the plan_launch vector pins it): (1) the last good consent snapshot is older than consent_freshness_bound_seconds on the Mac\'s monotonic clock, or the page head regressed: plan_consent_stale, whatever the snapshot said; (2) the snapshot is off, or does not name this assistant (it names only this Mac\'s assistants): plan_consent_off; (3) the Mac\'s own local switch for plan use is off: plan_switch_off; (4) the launch is not backed by a fresh owner message (a scheduled or standing launch) and alsoWhenScheduled is false: plan_not_scheduled. A launch that passes starts one thread on the plan provider the gate sets, debits no Protons (the balance check does not apply to it) and answers like any launch. A plan provider that is not ready on the Mac answers unavailable/provider_not_ready, exactly as an Atum provider does. These checks run after the shape and deadline checks and before the owner-event checks; a refusal is a refused receipt (no thread, the event claim released like any pre-thread refusal). An Atum launch (no plan argument) never reads the consent record and is never affected by it. The gate also re-reads a thread\'s current provider before each send to it, as the plan\'s §10.3 requires.',
  },
  {
    id: 'cloud_plan_read',
    rule: 'Amendment 1.2: the cloud reads the consent for its handoff decision with the runtime credential it already holds for the enrollment read (work.agent.subscriptions): the read names nothing, and the platform returns only this agent\'s entries on its owner\'s Macs, one per Mac with a Work route: consented (the record is on and names this agent and this Mac now), alsoWhenScheduled, connected (a fresh connected fact), consentRevision and the Mac\'s appliedRevision. The helper asks for the plan only when consented and connected are true and appliedRevision is at least consentRevision (the cloud_plan vector pins it); otherwise it holds the request and says why (it never retries with another provider: a thread is never auto-switched). The read is advice that spares a doomed request: the Mac\'s own check is the enforcement, and a request the platform thought allowed can still be refused by the Mac. A revocation shows in the next read (consented false) before the Mac has applied it, so the cloud stops asking first.',
  },
]

// ----- README: the v1.1 README, plus the amendment
const baseReadme = readFileSync(join(baseDir, 'README.md'), 'utf8')
const amendment = `
## Amendment 1.2: subscriptions (owner, 2026-11-22)

\`atum.work-route/1.2\` is an additive minor over \`atum.work-route/1.1\` (\`base\` in \`contract.json\` pins it; v1, v1.1 and every
inherited fixture stay byte for byte). It carries gates 4a (the plan is connected on a Mac) and 4b (a cloud agent may use it) of the
self-work plan, §10.2 and §10.3. Codex (a ChatGPT plan) is the only plan; Claude and Antigravity cannot be named.

| Message | Direction | Rule |
|---|---|---|
| \`work.mac.subscription\` | Mac to platform | \`{deviceServiceId, accountId, routeEpoch, provider: "codex", state: connected \\| disconnected, observedAt}\`. A boolean and a time: never a token, login, email or plan name |
| \`work.mac.subscription.reply\` | platform to Mac | \`{deviceServiceId, provider, state, observedAt, recordedAt}\` as recorded (an older report is acknowledged and changes nothing) |
| \`work.consent.set\` / \`work.consent.revoke\` | owner's app to platform | The assistants and Macs named, and \`alsoWhenScheduled\`; or the provider alone. The account is the session's |
| \`work.consent.record\` | platform to owner's app | The record: state \`on\`/\`off\`, scope, revision, \`grantedAt\`, \`revokedAt\`. Default off, revision 0 |
| \`work.subscription.state\` | platform to owner's app | The record plus the plan fact of each Mac (\`connected\`, \`disconnected\`, \`stale\`) |
| \`work.consent.snapshot\` | platform to Mac | Inside \`work.sync.page\` (\`consent\`): this Mac's slice of the record, for a pull that says \`contract: "1.2"\` |
| \`work.agent.subscriptions\` | platform to agent | The agent's own entries: \`consented\`, \`connected\`, \`consentRevision\`, \`appliedRevision\` per Mac. Names nothing |

- **Default off, revocable, recorded.** No record means no. A revoke is immediate on the platform and reaches each Mac on its next pull.
- **Revocation fits the existing sync.** A 1.2 pull adds \`contract: "1.2"\`; the page adds a state snapshot (no sequence, no gap rule); the ack adds \`consentRevision\`.
  A pull that does not say 1.2 is answered as before.
- **The Mac fails closed.** A consent snapshot older than \`consent_freshness_bound_seconds\` (300) refuses plan launches; Atum launches are unaffected.
- **The launch names the plan, nothing else.** \`launch\` gains the optional \`plan: "codex"\`. The provider, model and instance stay the gate's. New refusal reasons:
  \`plan_consent_stale\`, \`plan_consent_off\`, \`plan_switch_off\`, \`plan_not_scheduled\`. The \`plan_launch\` vector pins the order.
- **Constants** (new, provisional like the rest): \`subscription_fact_refresh_seconds\` 3600, \`subscription_fact_max_age_seconds\` 86400,
  \`consent_freshness_bound_seconds\` 300, \`consent_agents_max\` 256, \`consent_devices_max\` 32.
- device-service 1.7 is unchanged: these are \`operation\` values of the same route.
`
outputs.set('README.md', Buffer.from(`${baseReadme.trimEnd()}\n${amendment}`, 'utf8'))

assert.deepEqual(additiveProblems(base, contract), [])
const packFiles = [...new Set(['README.md', 'contract.json', ...[...outputs.keys()].filter(name => name.startsWith('fixtures/'))])].sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)))
contract.pack_files = packFiles
outputs.set('contract.json', Buffer.from(json(contract), 'utf8'))
outputs.set('PINNED-SHA256', Buffer.from(`${digest(packFiles.map(file => [file, outputs.get(file)]))}\n`, 'utf8'))

const listFiles = dir => {
  if (!existsSync(dir)) return []
  const found = []
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name)
    if (entry.isDirectory()) found.push(...listFiles(full))
    else found.push(relative(targetDir, full).split('\\').join('/'))
  }
  return found.sort(compare)
}

if (check) {
  const expected = [...outputs.keys()].sort(compare)
  const problems = []
  for (const name of expected) {
    const path = join(targetDir, name)
    if (!existsSync(path)) problems.push(`missing ${name}`)
    else if (!readFileSync(path).equals(outputs.get(name))) problems.push(`differs ${name}`)
  }
  for (const name of listFiles(targetDir)) if (!outputs.has(name)) problems.push(`extra ${name}`)
  if (problems.length) {
    console.error(`work-route 1.2 pack is not what author-pack-1.2.mjs writes:\n${problems.slice(0, 20).join('\n')}`)
    process.exit(1)
  }
  console.log(`OK work-route 1.2 pack matches author-pack-1.2.mjs (${expected.length} files)`)
} else {
  rmSync(targetDir, { recursive: true, force: true })
  for (const [name, body] of outputs) {
    const path = join(targetDir, name)
    mkdirSync(dirname(path), { recursive: true })
    writeFileSync(path, body)
  }
  console.log(`wrote ${outputs.size} files to ${relative(process.cwd(), targetDir)}`)
}
