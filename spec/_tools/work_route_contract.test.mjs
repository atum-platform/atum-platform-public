import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

// Focused relations for spec/work-route/v1 that the generic pack checker cannot express: the reference
// decision rules the vectors pin, the constants' relations, and agreement between the tables and the schemas.
const root = 'spec/work-route/v1'
const read = file => JSON.parse(readFileSync(`${root}/${file}`, 'utf8'))
const contract = read('contract.json')
const fixture = name => read(`fixtures/${name}.json`)
const accepted = message => contract.fixtures.filter(entry => entry.message === message && entry.expect === 'accept').map(entry => ({ file: entry.file, body: read(entry.file) }))
const p = contract.parameters
const sha = value => createHash('sha256').update(value).digest('hex')

test('the pack is exactly what its authoring script writes', () => {
  const out = execFileSync('node', ['spec/work-route/author-pack.mjs', '--check'], { encoding: 'utf8' })
  assert.match(out, /^OK work-route pack matches/u)
})

test('decision D20: one edge token, the grant tells agents apart, nothing per agent at the edge', () => {
  const facts = contract.types.enrollment_facts
  assert.equal(facts.required.accessClientIds.max, 2, 'one token, or two during a rotation')
  assert.equal(facts.required.accessClientIds.min, 1)
  const names = Object.keys(contract.types).concat(Object.keys(facts.required), Object.keys(facts.optional ?? {}))
  assert.ok(!names.some(name => /tokenToAgent|agentTokens|tokenMap/iu.test(name)), 'no token-to-agent map')
  const agentToGate = new Set(contract.directions.agent_to_gate.forbidden_fields)
  for (const field of ['agent', 'agentPrincipal', 'accountId', 'deviceServiceId', 'roomId', 'grant', 'provider', 'modelSelection']) {
    assert.ok(agentToGate.has(field), `agent_to_gate forbids ${field}`)
  }
  assert.ok(contract.admission_errors.find(entry => entry.type === 'agent_mismatch').reserved)
  assert.ok(!contract.admission_order.some(entry => entry.type === 'agent_mismatch'), 'agent_mismatch is not produced under D20')
  assert.match(contract.decisions.D20, /option 2/u)
})

test('the six tools are the tools of the call union, and the deferred ones are absent', () => {
  const union = contract.types.tools_call_request.required.params.anyOf.map(option => option.required.name.const)
  assert.deepEqual([...union].sort(), [...p.tools].sort())
  assert.equal(p.tools.length, 6)
  for (const tool of p.deferred_tools) assert.ok(!union.includes(tool), `${tool} is not callable`)
})

test('constants keep their relations and the provisional ones are named', () => {
  for (const name of p.provisional) assert.ok(name in p, `${name} is declared`)
  assert.ok(p.entitlement_sync_interval_seconds * 2 <= p.entitlement_freshness_bound_seconds, 'at least two sync tries fit in the bound')
  assert.ok(p.owner_event_max_age_seconds >= p.launch_deadline_seconds, 'the owner message outlives the launch deadline')
  assert.ok(p.clock_skew_tolerance_seconds < p.launch_deadline_seconds)
  assert.ok(p.wait_max_milliseconds / 1000 * 2 <= p.edge_idle_limit_seconds, 'a wait is split well inside the edge idle limit')
  assert.ok(p.wait_answer_max_milliseconds > p.wait_max_milliseconds)
  assert.ok(p.socket_path_max_bytes < 104, 'below the macOS sun_path size')
  assert.equal(Math.ceil((p.grant_random_bytes * 4) / 3), 43, 'a 32-byte grant is 43 base64url characters')
  assert.equal(contract.types.grant_bearer.min, 43)
  assert.equal(p.request_body_max_bytes, 65536)
  const readme = readFileSync(`${root}/README.md`, 'utf8')
  for (const name of p.provisional) assert.ok(readme.includes(`\`${name}\``), `README lists ${name}`)
  assert.match(readme, /\*\*provisional\*\*/u)
  // the invariant offsets restate the lifetime
  for (const rule of contract.invariants.filter(rule => rule.id.endsWith('_expiry_bounded'))) {
    assert.equal(rule.offset, p.grant_lifetime_seconds * 1000)
  }
})

test('the admission table is complete, ordered, and the vectors follow its order', () => {
  const statusByType = new Map(contract.admission_errors.map(entry => [entry.type, entry.status]))
  assert.equal(statusByType.size, contract.admission_errors.length, 'one status per code')
  for (const entry of contract.admission_order) assert.equal(entry.status, statusByType.get(entry.type))
  const used = new Set(contract.admission_order.map(entry => entry.type))
  for (const entry of contract.admission_errors) {
    if (entry.reserved || entry.type === 'internal') continue
    assert.ok(used.has(entry.type), `${entry.type} has a place in the order`)
  }
  const typeOf = new Map(contract.admission_order.map(entry => [entry.check, entry]))
  const rank = new Map(contract.admission_order.map((entry, index) => [entry.check, index]))
  const covered = new Set()
  for (const { file, body } of accepted('work.vector.admission')) {
    if (body.failing.length === 0) { assert.equal(body.expect, 'admitted', file); continue }
    const first = [...body.failing].sort((a, b) => rank.get(a) - rank.get(b))[0]
    const want = typeOf.get(first)
    assert.deepEqual(body.expect, { status: want.status, type: want.type }, file)
    covered.add(want.type)
  }
  for (const type of used) assert.ok(covered.has(type), `a vector pins ${type}`)
  // revoked is more specific than stale, and both come before the body is read
  assert.ok(rank.get('counters') < rank.get('entitlements_fresh'))
  assert.ok(rank.get('entitlements_fresh') < rank.get('body_size'))
  assert.ok(rank.get('assertion_valid') < rank.get('grant_present'))
})

test('the launch checks follow their order and only two answers are not receipts', () => {
  const order = contract.launch_order
  const rank = new Map(order.map((entry, index) => [entry.check, index]))
  const covered = new Set()
  for (const { file, body } of accepted('work.vector.launch')) {
    if (body.rowExists) { assert.equal(body.expect, 'answer_from_row', file); continue }
    if (body.failing.length === 0) { assert.equal(body.expect, 'admitted', file); continue }
    const first = order[Math.min(...body.failing.map(name => rank.get(name)))]
    assert.equal(body.expect.class, first.class, file)
    if (first.reason && !first.reason.endsWith('*')) assert.equal(body.expect.reason, first.reason, file)
    covered.add(first.check)
  }
  for (const entry of order) assert.ok(covered.has(entry.check), `a vector pins ${entry.check}`)
  const notReceipts = order.filter(entry => entry.class === 'unavailable' || entry.class === 'revocation_pending').map(entry => entry.check)
  assert.deepEqual(notReceipts, ['no_stop_owed', 'provider_ready', 'owner_event_verifiable'])
  // the homeserver being unreachable is not a refusal of the owner's message
  assert.ok(rank.get('owner_event_verifiable') < rank.get('owner_event_valid'))
})

test('freshness, owner-message age and deadline vectors follow the reference rules', () => {
  for (const { file, body } of accepted('work.vector.freshness')) {
    const fresh = !body.headRegressed && body.ageSeconds <= body.boundSeconds
    assert.equal(body.expect, fresh ? 'fresh' : 'stale', file)
    assert.equal(body.boundSeconds, p.entitlement_freshness_bound_seconds, file)
  }
  for (const { file, body } of accepted('work.vector.owner_event_age')) {
    const want = body.ageSeconds < -body.skewSeconds ? 'owner_event_future' : body.ageSeconds > body.maxAgeSeconds ? 'owner_event_too_old' : 'ok'
    assert.equal(body.expect, want, file)
    assert.equal(body.maxAgeSeconds, p.owner_event_max_age_seconds, file)
    assert.equal(body.skewSeconds, p.clock_skew_tolerance_seconds, file)
  }
  for (const { file, body } of accepted('work.vector.deadline')) {
    const want = body.notAfterMinusNowSeconds < 0 ? 'expired'
      : body.notAfterMinusNowSeconds > body.launchDeadlineSeconds + body.skewSeconds ? 'deadline_too_long' : 'ok'
    assert.equal(body.expect, want, file)
    assert.equal(body.launchDeadlineSeconds, p.launch_deadline_seconds, file)
  }
  for (const reason of ['expired', 'deadline_too_long', 'owner_event_too_old', 'owner_event_future']) {
    assert.ok(contract.types.refusal_reason.enum.includes(reason), `${reason} is a refusal reason`)
  }
})

test('every revocation event moves the narrowest counter that covers it', () => {
  const table = new Map(contract.revocation_scopes.map(entry => [entry.event, entry]))
  for (const entry of contract.revocation_scopes) {
    assert.equal(entry.counter, entry.scope === 'route' ? 'routeEpoch' : 'agentGeneration', entry.event)
  }
  for (const { file, body } of accepted('work.vector.revocation_scope')) {
    const entry = table.get(body.event)
    assert.deepEqual({ madeOn: body.madeOn, scope: body.scope, counter: body.counter }, { madeOn: entry.made_on, scope: entry.scope, counter: entry.counter }, file)
  }
  // an agent removed never moves the route epoch (Luna's removal must not invalidate Nova's grant)
  assert.ok(contract.revocation_scopes.filter(entry => entry.event.startsWith('agent_removed')).every(entry => entry.counter === 'agentGeneration'))
  // the platform can ask for a route or an agent change, but a sync change carries no counter
  assert.ok(contract.directions.platform_to_mac.forbidden_fields.includes('routeEpoch'))
  assert.ok(contract.directions.platform_to_mac.forbidden_fields.includes('agentGeneration'))
})

test('the id formulas of the plan hold on the vectors', () => {
  for (const { file, body } of accepted('work.vector.thread_id')) {
    assert.equal(body.threadId, `${p.thread_id_prefix}${sha(JSON.stringify([`client:${body.t3SessionId}`, body.requestId]))}`, file)
  }
  for (const { file, body } of accepted('work.vector.params_hash')) {
    assert.equal(body.paramsHash, sha(JSON.stringify([body.projectId, body.task, body.ownerEvent])), file)
  }
})

test('every answer variant is in the outcome map, and the map has no unreachable row', () => {
  const pairs = new Set(contract.outcome_map.map(entry => `${entry.receipt}/${entry.class}`))
  const seen = new Set()
  const variant = name => contract.types[`answer_${name}`].required
  for (const name of ['none', 'pending', 'accepted', 'refused', 'rejected', 'void', 'ambiguous', 'revoked', 'unavailable', 'revocation_pending']) {
    const fields = variant(name)
    const pair = `${fields.receipt.const}/${fields.class.const}`
    assert.ok(pairs.has(pair), `${name} (${pair}) is in the map`)
    seen.add(pair)
  }
  for (const pair of pairs) assert.ok(seen.has(pair), `${pair} is produced by a variant`)
  // revoked and ambiguous never carry the thread; accepted always does
  assert.ok(!('threadId' in variant('revoked')))
  assert.ok(!('threadId' in variant('ambiguous')))
  assert.ok('threadId' in variant('accepted'))
  // the T3-refusal receipt reasons are T3's; the gate's refusal reasons are not
  assert.ok(contract.types.rejection_reason.enum.every(reason => reason.startsWith('t3_')))
  assert.ok(contract.types.refusal_reason.enum.every(reason => !reason.startsWith('t3_')))
})

test('isError is true exactly when the class is not ok, accepted, none or pending', () => {
  const messages = ['work.launch.result', 'work.request.result', 'work.interrupt.result', 'work.read.result', 'work.wait.result', 'work.list.result']
  let checked = 0
  for (const message of messages) {
    for (const { file, body } of accepted(message)) {
      const cls = body.structuredContent.class
      assert.equal(body.isError, !['ok', 'accepted', 'none', 'pending'].includes(cls), file)
      checked += 1
    }
  }
  assert.ok(checked >= 20)
})

test('what the gate sends to T3 is its own, and what it answers never leaks', () => {
  const never = ['scratch', 'attachments', 'delegatedFrom', 'environmentId', 'runtimeMode']
  for (const field of never) {
    assert.ok(contract.directions.gate_to_t3.forbidden_fields.includes(field), `gate_to_t3 forbids ${field}`)
    assert.ok(contract.directions.agent_to_gate.forbidden_fields.includes(field), `agent_to_gate forbids ${field}`)
  }
  assert.deepEqual(Object.keys(contract.types.t3_launch_call.required).sort(), ['clientRequestId', 'message', 'modelSelection', 'projectId', 'title', 'workspaceStrategy'])
  assert.deepEqual(contract.types.t3_launch_call.required.workspaceStrategy.required.type, { const: 'root' })
  assert.equal(contract.types.t3_launch_call.required.title.max, p.derived_title_max_code_points)
  const toAgent = new Set(contract.directions.gate_to_agent.forbidden_fields)
  for (const field of ['grant', 'ownerEvent', 't3SessionId', 'ownerSession', 'bearer', 'socketPath', 'paramsHash']) assert.ok(toAgent.has(field), `gate_to_agent forbids ${field}`)
  const toPlatform = new Set(contract.directions.mac_to_platform.forbidden_fields)
  for (const field of ['grant', 'task', 'prompt', 'threadId', 'requestId', 'ownerEvent']) assert.ok(toPlatform.has(field), `mac_to_platform forbids ${field}`)
  // the one message that carries the bearer to the platform says nothing else about the work
  assert.ok(!contract.directions.mac_to_platform_grant.forbidden_fields.includes('grant'))
})

test('the receipt machine moves forward only and ends where the plan says', () => {
  const machine = contract.state_machines.receipt
  assert.deepEqual(machine.terminal.sort(), ['refused', 'rejected', 'settled_never_sent', 'settled_nothing_started', 'stopped', 'void'].sort())
  for (const [from, , event] of machine.transitions) assert.ok(!machine.terminal.includes(from), `${event} leaves a terminal state`)
  // a retired request id is never dispatched again
  const record = contract.state_machines.request_record
  const retired = ['not_sent', 'refused', 'void', 'revoked']
  for (const [from, to] of record.transitions) {
    assert.ok(!(retired.includes(from) && to === 'dispatching'), `${from} is never dispatched again`)
  }
  assert.ok(record.transitions.some(([from, to]) => from === 'unknown' && to === 'launched'), 'a late receipt can still finish an unknown request')
  assert.deepEqual(contract.state_machines.revocation.transitions.map(([from]) => from),
    ['cutoff', 'silenced', 'drained', 'stopped', 'settled'])
})

test('the sync fixtures apply in order without a gap', () => {
  for (const { file, body } of accepted('work.sync.page')) {
    const seqs = body.changes.map(change => change.seq)
    assert.deepEqual(seqs, [...seqs].sort((a, b) => a - b), `${file} is in order`)
    if (seqs.length) {
      assert.equal(seqs[0], body.fromSeq + 1, `${file} starts right after the applied sequence`)
      assert.ok(seqs.every((seq, index) => index === 0 || seq === seqs[index - 1] + 1), `${file} has no gap`)
    }
    if (!body.hasMore) assert.equal(seqs.at(-1) ?? body.fromSeq, body.headSeq, `${file} reaches the head`)
  }
})

test('the wire fixture set is the same one the protocol mirror reads', () => {
  const names = new Set(contract.fixtures.map(entry => entry.file))
  for (const name of ['fixtures/call-launch.accept.json', 'fixtures/result-launch-accepted.accept.json', 'fixtures/vector-thread-id.accept.json']) {
    assert.ok(names.has(name))
  }
  assert.equal(fixture('vector-thread-id.accept').threadId.startsWith(p.thread_id_prefix), true)
})
