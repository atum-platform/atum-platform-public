// atum.company-workspace/1.2: relations the data-pack checkers cannot express.
//   node --test spec/_tools/company_workspace_1_2_contract.test.mjs
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const root = 'spec/company-workspace/v1.2'
const read = file => JSON.parse(readFileSync(`${root}/${file}`, 'utf8'))
const contract = read('contract.json')
const accepted = message => contract.fixtures.filter(f => f.message === message && f.expect === 'accept').map(f => ({ file: f.file, body: read(f.file) }))
const keysDeep = (value, out = []) => {
  if (Array.isArray(value)) value.forEach(item => keysDeep(item, out))
  else if (value && typeof value === 'object') for (const [key, child] of Object.entries(value)) { out.push(key); keysDeep(child, out) }
  return out
}
const ANSWERS = ['invite-link.list.response', 'invite-link.revoke.response', 'invite-link.preview.response', 'invite-link.redeem.response', 'invite-link.error.response']

test('the base is the 1.1 pack and its pin, and the 1.1 bytes are still what the pin says', () => {
  const pin = readFileSync('spec/company-workspace/v1.1/PINNED-SHA256', 'utf8').trim()
  assert.equal(contract.base.contract, 'atum.company-workspace/1.1')
  assert.equal(contract.base.sha256, pin)
  const base = JSON.parse(readFileSync('spec/company-workspace/v1.1/contract.json', 'utf8'))
  const digest = createHash('sha256')
  for (const file of base.pack_files) {
    const path = Buffer.from(file, 'utf8')
    const body = readFileSync(`spec/company-workspace/v1.1/${file}`)
    const pathLength = Buffer.alloc(4)
    const bodyLength = Buffer.alloc(8)
    pathLength.writeUInt32BE(path.length)
    bodyLength.writeBigUInt64BE(BigInt(body.length))
    digest.update(pathLength).update(path).update(bodyLength).update(body)
  }
  assert.equal(digest.digest('hex'), pin)
})

test('only the first create answer projects a link, a replay is metadata only, and no other answer carries a principal, token or email key', () => {
  const create = contract.messages['invite-link.create.response']
  assert.equal(create.direction, 'platform_to_native_v1_2_create')
  const creates = accepted('invite-link.create.response')
  assert.ok(creates.length >= 3)
  for (const { file, body } of creates) {
    if (body.replayed) {
      assert.equal(keysDeep(body).filter(key => key === 'url').length, 0, file)
      assert.equal(Object.hasOwn(body.link, 'companyId'), false, file)
    } else {
      assert.match(body.link.url, /^https:\/\/[a-z0-9][a-z0-9.-]{0,252}\/j\/[A-Za-z0-9_-]{43,128}$/u, file)
      assert.equal(keysDeep(body).filter(key => key === 'url').length, 1, file)
    }
  }
  for (const message of ANSWERS) {
    const list = accepted(message)
    assert.ok(list.length > 0, message)
    for (const { file, body } of list) {
      for (const key of keysDeep(body)) {
        assert.ok(!/principal|token|email|credential|url/iu.test(key), `${file}: ${key}`)
        assert.ok(!['userId', 'mxid', 'matrixId'].includes(key), `${file}: ${key}`)
      }
    }
  }
  assert.deepEqual(contract.limits.roles, ['member'])
})

test('a link token is at least 32 bytes, is hashed at rest, and the canonical url carries it only once', () => {
  assert.equal(contract.limits.token_bytes_min, 32)
  assert.deepEqual(contract.limits.token_chars, [43, 128])
  assert.match(contract.token.at_rest, /keyed hash/iu)
  assert.match(contract.token.at_rest, /pepper/iu)
  assert.match(contract.token.at_rest, /constant time/iu)
  assert.match(contract.token.at_rest, /never stored|not stored/iu)
  assert.match(contract.token.replay, /no url/iu)
  for (const { file, body } of accepted('invite-link.create.response')) {
    if (body.replayed) { assert.equal(Object.hasOwn(body.link, 'url'), false, file); continue }
    const token = body.link.url.split('/j/')[1]
    assert.ok(Buffer.from(token, 'base64url').length >= 32, file)
    assert.equal(contract.token.form, 'https://atumplatform.com/j/<token>')
  }
  for (const { file, body } of accepted('invite-link.preview.request')) {
    assert.ok(Buffer.from(body.token, 'base64url').length >= 32, file)
  }
})

test('the fixed S5 parameters are the ones the plan requires, plus the decided link caps', () => {
  assert.equal(contract.limits.default_expiry_seconds, 604800)
  assert.deepEqual(contract.limits.expiry_seconds, [3600, 2592000])
  assert.equal(contract.limits.default_max_uses, 10)
  assert.deepEqual(contract.limits.max_uses, [1, 100])
  assert.equal(contract.limits.links_per_list, 100)
  assert.equal(contract.limits.live_links_per_company, 20)
  assert.equal(contract.limits.creations_per_admin_per_hour, 10)
  assert.equal(contract.limits.companies_per_person, 10)
  assert.match(contract.creation.live_links, /invite_link_limit_reached/u)
  assert.match(contract.creation.rate, /invite_link_rate_limited/u)
  assert.match(contract.creation.authorization, /403/u)
  assert.match(contract.creation.authorization, /every call/u)
  assert.match(contract.creation.replay, /\(actor, requestId\)/u)
  assert.match(contract.creation.replay, /expiry or maxUses/u)
  assert.match(contract.creation.replay, /role other than member/u)
  assert.equal(contract.messages['invite-link.redeem.response'].direction, 'platform_to_native_v1_2')
  assert.equal(contract.selection.value, '1.2')
  assert.deepEqual(contract.selection.response_marker, { field: 'schemaVersion', v1: 1, v1_1: 2, v1_2: 3, scope: 'the invite-link messages of this pack' })
})

test('replay is actor-scoped, owner has admin authority, and quota locks cover cross-company races', () => {
  assert.match(contract.redemption.replay, /\(actor, requestId\)/u)
  assert.match(contract.redemption.replay, /different actor/u)
  assert.match(contract.redemption.replay, /409/u)
  assert.match(contract.revocation.actor, /effective admin/u)
  assert.match(contract.revocation.actor, /owner introduced by 1\.3/u)
  assert.match(contract.revocation.actor, /403/u)
  assert.match(contract.redemption.removed, /cannot rejoin|sticky/u)
  assert.match(contract.redemption.removed, /never previewed or redeemed/u)
  assert.match(contract.redemption.removed, /no company name/iu)
  assert.match(contract.redemption.removed, /handle invitation/u)
  assert.match(contract.creation.authorization, /owner introduced by 1\.3/u)
  assert.match(contract.creation.resend, /revoke plus create/u)
  assert.match(contract.creation.resend, /new requestId, link id, token, expiry and use counter/u)
  assert.match(contract.redemption.caps, /target-person quota lock/u)
  assert.match(contract.redemption.caps, /joining different companies/u)
  assert.match(contract.redemption.caps, /target-person quota, company, invite-link order/u)
  assert.match(contract.redemption.atomicity, /target-person quota, company, invite-link/u)
  assert.match(contract.creation.live_links, /authorization is checked before/iu)
  assert.match(contract.creation.rate, /authorization is checked before/iu)
  assert.match(contract.errors.changed_input, /400/u)
  assert.match(contract.link_projection.state, /company is retired/u)
  assert.ok(contract.link_projection.state.indexOf('revoked') < contract.link_projection.state.indexOf('expired'))
  assert.ok(contract.link_projection.state.indexOf('expired') < contract.link_projection.state.indexOf('exhausted'))
  assert.ok(contract.link_projection.state.indexOf('exhausted') < contract.link_projection.state.indexOf('active'))
})

test('every new answer is marked 3 and every 1.1/v1 route stays absent', () => {
  for (const message of ['invite-link.create.response', 'invite-link.list.response', 'invite-link.revoke.response',
    'invite-link.preview.response', 'invite-link.redeem.response'])
    for (const { file, body } of accepted(message)) assert.equal(body.schemaVersion, 3, file)
  for (const [route, entry] of Object.entries(contract.routes)) {
    if (entry.action === 'create-invite-link' || entry.action === 'list-invite-links' || entry.action === 'revoke-invite-link'
      || entry.action === 'preview-invite-link' || entry.action === 'redeem-invite-link') {
      assert.deepEqual(Object.keys(entry.response), ['1.2'], route)
      assert.equal(entry['1.1'], '404 before authentication', route)
    }
  }
  const messages = new Set(Object.keys(contract.messages))
  for (const entry of Object.values(contract.routes))
    for (const wire of [entry.request, entry.response])
      if (wire && typeof wire === 'object') for (const name of Object.values(wire)) assert.ok(messages.has(name), name)
})

test('the list is metadata only and every row obeys its own counter', () => {
  for (const { file, body } of accepted('invite-link.list.response')) {
    for (const link of body.links) {
      assert.ok(link.uses <= link.maxUses, `${file}: ${link.id}`)
      assert.ok(link.createdAt <= link.expiresAt, `${file}: ${link.id}`)
      assert.deepEqual(Object.keys(link).sort(), ['createdAt', 'expiresAt', 'id', 'maxUses', 'role', 'state', 'uses'])
    }
    assert.equal(new Set(body.links.map(link => link.id)).size, body.links.length, file)
  }
  const full = accepted('invite-link.list.response').find(f => f.body.links.length > 0)
  assert.deepEqual(new Set(full.body.links.map(link => link.state)), new Set(['active', 'exhausted', 'expired', 'revoked']))
})

test('every refusal is one closed body and the two create caps have their own reasons', () => {
  const body = read('fixtures/error-invite-link-unavailable.response.json')
  assert.deepEqual(body, { error: 'matrix_404', details: { reason: 'invite_link_unavailable' } })
  assert.deepEqual(read('fixtures/error-invite-link-limit.response.json'),
    { error: 'matrix_409', details: { reason: 'invite_link_limit_reached' } })
  assert.deepEqual(read('fixtures/error-invite-link-rate.response.json'),
    { error: 'matrix_429', details: { reason: 'invite_link_rate_limited' } })
  const reasons = accepted('invite-link.error.response').map(f => f.body.details?.reason).filter(Boolean)
  assert.deepEqual(reasons.sort(), ['invite_link_limit_reached', 'invite_link_rate_limited', 'invite_link_unavailable'])
  assert.deepEqual(Object.keys(contract.errors).filter(key => key !== 'statuses'),
    ['invite_link_unavailable', 'invite_link_limit_reached', 'invite_link_rate_limited', 'changed_input'])
  assert.ok(contract.errors.invite_link_unavailable.includes('revoking'))
  assert.ok(contract.errors.invite_link_unavailable.includes('removed'))
})

test('the link lifecycle has one terminal state and reaches it only through revoke', () => {
  const machine = contract.state_machines.invite_link
  assert.deepEqual([...machine.states].sort(), ['active', 'exhausted', 'expired', 'revoked'])
  assert.deepEqual(machine.initial, ['active'])
  assert.deepEqual(machine.terminal, ['revoked'])
  assert.deepEqual(machine.transitions.filter(([, to]) => to === 'revoked').map(([, , event]) => event), ['revoke', 'revoke', 'revoke'])
  for (const state of machine.states) {
    const outgoing = machine.transitions.filter(([from]) => from === state)
    if (machine.terminal.includes(state)) assert.equal(outgoing.length, 0, `${state} is terminal`)
    else assert.ok(outgoing.length > 0, `${state} has a way out`)
  }
  for (const state of machine.states) assert.ok(machine.initial.includes(state) || machine.transitions.some(([, to]) => to === state), `${state} is reachable`)
})

test('the redaction contract names logs, referrers, the landing page, the API and clients', () => {
  assert.deepEqual(Object.keys(contract.redaction).sort(), ['api', 'clients', 'landing_page', 'response_headers', 'server_logs'])
  assert.match(contract.redaction.response_headers, /no-referrer/u)
  assert.match(contract.redaction.landing_page, /history\.replaceState/u)
  assert.match(contract.redaction.api, /JSON body/u)
  assert.match(contract.redaction.clients, /never in a journal/u)
  assert.equal(contract.token.projection,
    'only the first create answer (replayed false) carries it, inside link.url; a create replay, list, preview, redeem and revoke answer never does')
})

// ---- the reference interpreter ---------------------------------------------------------------
// The rules above, as the smallest program that can replay a trace. A provider's own test
// replays the same traces against the real transaction.
const linkState = (state, now) => state.revokedAt !== null ? 'revoked'
  : now >= state.expiresInSeconds ? 'expired'
    : state.uses >= state.maxUses ? 'exhausted' : 'active'

// Replay scope is (actor, requestId) for the three request-carrying operations.
const actorKey = (actor, request) => `${actor}\u0000${request}`
const ownerOf = (set, request) => {
  const suffix = `\u0000${request}`
  for (const key of set.keys()) if (key.endsWith(suffix)) return key
  return null
}
const isActiveAdmin = (state, person) => {
  const membership = state.members.get(person)
  if (membership === 'invited' || membership === 'revoking' || membership === 'removed') return false
  if (state.roles.get(person) === 'member' || state.demoted.has(person)) return false
  return true
}

const start = trace => ({
  maxUses: trace.link.maxUses,
  expiresInSeconds: trace.link.expiresInSeconds,
  uses: 0,
  revokedAt: null,
  now: 0,
  members: new Map(),
  requests: new Map(),
  creates: new Map(),
  revokes: new Set(),
  demoted: new Set(),
  roles: new Map(),
  liveLinks: null,
})
const copy = state => ({
  ...state,
  members: new Map(state.members),
  requests: new Map(state.requests),
  creates: new Map(state.creates),
  revokes: new Set(state.revokes),
  demoted: new Set(state.demoted),
  roles: new Map(state.roles),
})
const remaining = state => state.maxUses - state.uses

function runPreview(state, step) {
  const membership = state.members.get(step.person)
  if (membership === 'revoking' || membership === 'removed') return { result: 'unavailable' }
  if (linkState(state, state.now) !== 'active') return { result: 'unavailable' }
  return { result: 'preview' }
}

function runRedeem(state, step) {
  const membership = state.members.get(step.person)
  if (membership === 'revoking' || membership === 'removed') return { result: 'unavailable' }
  const key = actorKey(step.person, step.request)
  const other = ownerOf(state.requests, step.request)
  if (other !== null && other !== key) return { result: 'conflict' }
  if (state.requests.has(key)) {
    if (step.linkLabel !== undefined && state.requests.get(key) !== step.linkLabel) return { result: 'conflict' }
    return { result: 'replayed', usesRemaining: remaining(state), consumedNow: false }
  }
  if (linkState(state, state.now) !== 'active') return { result: 'unavailable' }
  if (membership === 'active') return { result: 'already_member', usesRemaining: remaining(state), consumedNow: false }
  if (membership === 'invited') {
    state.members.set(step.person, 'active')
    state.requests.set(key, step.linkLabel)
    return { result: 'joined', usesRemaining: remaining(state), consumedNow: false }
  }
  state.uses += 1
  state.members.set(step.person, 'active')
  state.requests.set(key, step.linkLabel)
  return { result: 'joined', usesRemaining: remaining(state), consumedNow: true }
}

const createInput = step => `${step.maxUses ?? contract.limits.default_max_uses}:${step.expiresInSeconds ?? contract.limits.default_expiry_seconds}`

function runCreate(state, step) {
  if (!isActiveAdmin(state, step.admin)) return { result: 'denied' }
  const key = actorKey(step.admin, step.request)
  const other = ownerOf(state.creates, step.request)
  if (other !== null && other !== key) return { result: 'conflict' }
  const input = createInput(step)
  if (state.creates.has(key)) return { result: state.creates.get(key) === input ? 'replayed' : 'conflict' }
  if (state.liveLinks !== null && state.liveLinks >= contract.limits.live_links_per_company) return { result: 'limited' }
  state.creates.set(key, input)
  return { result: 'created' }
}

function runRevoke(state, step) {
  if (!isActiveAdmin(state, step.admin)) return { result: 'denied' }
  const key = actorKey(step.admin, step.request)
  const other = ownerOf(state.revokes, step.request)
  if (other !== null && other !== key) return { result: 'conflict' }
  state.revokes.add(key)
  if (state.revokedAt === null) state.revokedAt = state.now
  return { result: 'revoked' }
}

const runOperation = (state, operation) => operation.do === 'redeem' ? runRedeem(state, operation) : runRevoke(state, operation)

function replay(trace) {
  const state = start(trace)
  const results = []
  for (const step of trace.steps) {
    if (step.do === 'advance') { state.now += step.seconds; continue }
    if (step.do === 'membership') { state.members.set(step.person, step.state); continue }
    if (step.do === 'demote') { state.demoted.add(step.person); continue }
    if (step.do === 'role') { state.roles.set(step.person, step.role); continue }
    if (step.do === 'live_links') { state.liveLinks = step.count; continue }
    if (step.do === 'preview') { results.push(runPreview(state, step)); continue }
    if (step.do === 'redeem') { results.push(runRedeem(state, step)); continue }
    if (step.do === 'create') { results.push(runCreate(state, step)); continue }
    if (step.do === 'revoke') { results.push(runRevoke(state, step)); continue }
    if (step.do === 'race') {
      const branches = step.serializations.map(serialization => {
        const branch = copy(state)
        const branchResults = new Array(step.operations.length)
        for (const index of serialization.order) branchResults[index] = runOperation(branch, step.operations[index])
        return { order: serialization.order, results: branchResults }
      })
      results.push({ race: branches })
      continue
    }
    throw new Error(`unknown trace step ${step.do}`)
  }
  return results
}

const expectedResults = trace => trace.steps.flatMap(step => {
  if (step.do === 'race') return [{ race: step.serializations.map(serialization => ({ order: serialization.order, results: serialization.results })) }]
  if (step.do === 'advance' || step.do === 'membership' || step.do === 'demote' || step.do === 'role' || step.do === 'live_links') return []
  return [step.expect]
})

test('every link trace is what the stated rules produce, including both orders of every race', () => {
  const traces = accepted('invite-link.trace')
  assert.equal(traces.length, 15)
  for (const { file, body } of traces) assert.deepEqual(replay(body), expectedResults(body), file)
})

test('the interpreter would notice a provider that leaks a removed preview, consumes a replay, ignores a revocation or reuses a requestId', () => {
  const replayTrace = accepted('invite-link.trace').find(f => f.file.includes('replay.trace')).body
  const consuming = structuredClone(replayTrace)
  consuming.steps[2].expect = { result: 'replayed', usesRemaining: 3, consumedNow: true }
  assert.notDeepEqual(replay(consuming), expectedResults(consuming))

  const revokeTrace = accepted('invite-link.trace').find(f => f.file.includes('replay-after-revoke')).body
  const blind = structuredClone(revokeTrace)
  blind.steps.splice(1, 1)
  assert.notDeepEqual(replay(blind), expectedResults(blind))

  const pending = accepted('invite-link.trace').find(f => f.file.includes('pending-removal')).body
  const bypass = structuredClone(pending)
  bypass.steps.splice(1, 1)
  assert.notDeepEqual(replay(bypass), expectedResults(bypass))

  const race = accepted('invite-link.trace').find(f => f.file.includes('revoke-race')).body
  const swapped = structuredClone(race)
  swapped.steps[0].serializations[1].results = [{ result: 'joined', usesRemaining: 4, consumedNow: true }, { result: 'revoked' }]
  assert.notDeepEqual(replay(swapped), expectedResults(swapped))

  const cross = accepted('invite-link.trace').find(f => f.file.includes('cross-actor')).body
  const leaking = structuredClone(cross)
  leaking.steps[1].expect = { result: 'replayed', usesRemaining: 4, consumedNow: false }
  assert.notDeepEqual(replay(leaking), expectedResults(leaking))

  const authority = accepted('invite-link.trace').find(f => f.file.includes('admin-authority')).body
  const demotedReplay = structuredClone(authority)
  demotedReplay.steps[6].expect = { result: 'replayed' }
  assert.notDeepEqual(replay(demotedReplay), expectedResults(demotedReplay))
  const revokedCrossActor = structuredClone(authority)
  revokedCrossActor.steps[4].expect = { result: 'revoked' }
  assert.notDeepEqual(replay(revokedCrossActor), expectedResults(revokedCrossActor))
  const revokingAdmin = structuredClone(authority)
  revokingAdmin.steps[12].expect = { result: 'revoked' }
  assert.notDeepEqual(replay(revokingAdmin), expectedResults(revokingAdmin))

  const removed = accepted('invite-link.trace').find(f => f.file.includes('removed-refused')).body
  const removedPreview = structuredClone(removed)
  removedPreview.steps[2].expect = { result: 'preview' }
  assert.notDeepEqual(replay(removedPreview), expectedResults(removedPreview))
  const rejoin = structuredClone(removed)
  rejoin.steps[3].expect = { result: 'joined', usesRemaining: 3, consumedNow: true }
  assert.notDeepEqual(replay(rejoin), expectedResults(rejoin))

  const replayAfterRemoval = accepted('invite-link.trace').find(f => f.file.includes('replay-after-removal')).body
  assert.deepEqual(replay(replayAfterRemoval).at(-1), { result: 'unavailable' })
  const leakingReceipt = structuredClone(replayAfterRemoval)
  leakingReceipt.steps[2].expect = { result: 'replayed', usesRemaining: 4, consumedNow: false }
  assert.notDeepEqual(replay(leakingReceipt), expectedResults(leakingReceipt))

  const capAuthority = accepted('invite-link.trace').find(f => f.file.includes('cap-authority')).body
  const capLeak = structuredClone(capAuthority)
  capLeak.steps[2].expect = { result: 'limited' }
  assert.notDeepEqual(replay(capLeak), expectedResults(capLeak))
  const capIgnored = structuredClone(capAuthority)
  capIgnored.steps[3].expect = { result: 'created' }
  assert.notDeepEqual(replay(capIgnored), expectedResults(capIgnored))

  const changed = accepted('invite-link.trace').find(f => f.file.includes('changed-input')).body
  const changedCreate = structuredClone(changed)
  changedCreate.steps[1].expect = { result: 'replayed' }
  assert.notDeepEqual(replay(changedCreate), expectedResults(changedCreate))
  const changedExpiry = structuredClone(changed)
  changedExpiry.steps[2].expect = { result: 'replayed' }
  assert.notDeepEqual(replay(changedExpiry), expectedResults(changedExpiry))
  const changedToken = structuredClone(changed)
  changedToken.steps[4].expect = { result: 'replayed', usesRemaining: 4, consumedNow: false }
  assert.notDeepEqual(replay(changedToken), expectedResults(changedToken))
})

test('the last use admits exactly one person and never over-counts', () => {
  const exhaustion = accepted('invite-link.trace').find(f => f.file.includes('exhaustion-race')).body
  for (const branch of replay(exhaustion)[0].race) {
    assert.equal(branch.results.filter(result => result.result === 'joined').length, 1)
    assert.equal(branch.results.find(result => result.result === 'joined').usesRemaining, 0)
    assert.equal(branch.results.filter(result => result.result === 'joined' && result.consumedNow).length, 1)
  }
  const revoke = accepted('invite-link.trace').find(f => f.file.includes('revoke-race')).body
  const branches = replay(revoke)[0].race
  assert.deepEqual(branches[0].results[0], { result: 'joined', usesRemaining: 4, consumedNow: true })
  assert.deepEqual(branches[1].results[0], { result: 'unavailable' })
  for (const branch of branches) assert.deepEqual(branch.results[1], { result: 'revoked' })
})
