// atum.company-workspace/1.1: relations the data-pack checkers cannot express.
//   node --test spec/_tools/company_workspace_contract.test.mjs
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const root = 'spec/company-workspace/v1.1'
const read = file => JSON.parse(readFileSync(`${root}/${file}`, 'utf8'))
const contract = read('contract.json')
const accepted = message => contract.fixtures.filter(f => f.message === message && f.expect === 'accept').map(f => ({ file: f.file, body: read(f.file) }))
const keysDeep = (value, out = []) => {
  if (Array.isArray(value)) value.forEach(item => keysDeep(item, out))
  else if (value && typeof value === 'object') for (const [key, child] of Object.entries(value)) { out.push(key); keysDeep(child, out) }
  return out
}
const RESPONSES_1_1 = ['list.response', 'snapshot.response', 'removal.response', 'leave.response', 'channel.snapshot', 'channel-directory.response', 'error.response']

test('the base is the unedited v1 README and the team-space pack pins the same bytes', () => {
  const v1 = createHash('sha256').update(readFileSync('spec/company-workspace/v1/README.md')).digest('hex')
  assert.equal(contract.base.sha256, v1)
  const teamSpace = JSON.parse(readFileSync('spec/team-space/v1/contract.json', 'utf8'))
  assert.equal(teamSpace.base_contracts.company_workspace.sha256, v1)
})

test('no 1.1 answer carries a principal, an email, a Matrix ID or a token, at any depth', () => {
  for (const message of RESPONSES_1_1) {
    const list = accepted(message)
    assert.ok(list.length > 0, message)
    for (const { file, body } of list) {
      for (const key of keysDeep(body)) {
        assert.ok(!/principal|token|email|credential/iu.test(key) && !['userId', 'mxid', 'matrixId'].includes(key), `${file}: ${key}`)
      }
    }
  }
})

test('the marker separates the wires: 1.1 answers say 2, restated v1 answers say 1', () => {
  for (const message of RESPONSES_1_1.filter(m => m !== 'error.response')) {
    for (const { file, body } of accepted(message)) assert.equal(body.schemaVersion, 2, file)
  }
  for (const message of ['v1.list.response', 'v1.snapshot.response', 'v1.removal.response']) {
    for (const { file, body } of accepted(message)) assert.equal(body.schemaVersion, 1, file)
  }
  assert.deepEqual(contract.selection.response_marker, { field: 'schemaVersion', v1: 1, v1_1: 2 })
  assert.equal(contract.selection.value, '1.1')
})

test('every route is served by the wires it lists, and leave exists on 1.1 only', () => {
  const messages = new Set(Object.keys(contract.messages))
  for (const [route, entry] of Object.entries(contract.routes)) {
    for (const wire of [entry.request, entry.response]) {
      if (wire && typeof wire === 'object') for (const name of Object.values(wire)) assert.ok(messages.has(name), `${route}: ${name}`)
    }
  }
  const leave = contract.routes['POST /api/matrix/v1/companies/{companyId}/leave']
  assert.deepEqual(Object.keys(leave.response), ['1.1'])
  assert.deepEqual(contract.selection.v1_1_only_actions, ['leave'])
})

test('a snapshot names each person once, shows the caller as self once, and rosters refer only to active people', () => {
  for (const { file, body } of accepted('snapshot.response')) {
    const refs = body.members.map(m => m.memberRef)
    assert.equal(new Set(refs).size, refs.length, file)
    assert.equal(body.members.filter(m => m.self).length, 1, `${file}: exactly one self row`)
    const active = new Set(body.members.filter(m => m.state === 'active').map(m => m.memberRef))
    for (const project of body.projects) for (const ref of project.memberRefs) assert.ok(active.has(ref), `${file}: ${ref}`)
    if (body.company.role === 'member') assert.ok(body.members.every(m => m.state === 'active'), `${file}: a member sees active rows only`)
    for (const m of body.members.filter(row => row.state === 'removed')) {
      assert.equal(m.handle, null); assert.equal(m.displayName, null); assert.equal('avatarUri' in m, false)
    }
  }
  const admin = accepted('snapshot.response').find(f => f.file.endsWith('snapshot-admin.response.json')).body
  assert.deepEqual(admin.members.map(m => m.state).sort(), ['active', 'active', 'invited', 'removed', 'revoking'])
})

test('a leaver, a removed person and a retired company follow the revocation core', () => {
  const states = new Set(contract.state_machines.membership.states)
  assert.deepEqual([...states].sort(), ['active', 'invited', 'removed', 'revoking'])
  const edges = contract.state_machines.membership.transitions
  // The only way into removed is revoking; the only way out of removed is a fresh invitation.
  assert.deepEqual(edges.filter(([, to]) => to === 'removed'), [['revoking', 'removed', 'bans_witnessed']])
  assert.deepEqual(edges.filter(([from]) => from === 'removed'), [['removed', 'invited', 'fresh_invitation']])
  // Every entry point reaches revoking and nothing else directly.
  for (const event of ['leave', 'remove', 'account_deletion']) assert.deepEqual(edges.filter(([, , e]) => e === event), [['active', 'revoking', event]])
  assert.deepEqual(contract.revocation.entries, ['leave', 'remove-member', 'account-deletion'])
  assert.equal(contract.revocation.blockers['account-deletion'], 'company_owner_with_members')
  const deletion = JSON.parse(readFileSync('spec/account-deletion/v1/contract.json', 'utf8'))
  assert.ok(JSON.stringify(deletion).includes('company_owner_with_members'))
  assert.deepEqual(contract.state_machines.company.terminal, ['retired'])
})

test('the invite refusal is one body, reachable by every cause, and no other reason says why', () => {
  const body = read('fixtures/error-invite-unavailable.response.json')
  assert.deepEqual(body, { error: 'matrix_404', details: { reason: 'invite_target_unavailable' } })
  const reasons = accepted('error.response').map(f => f.body.details?.reason).filter(Boolean).sort()
  assert.deepEqual(reasons, ['company_creation_closed', 'invite_lookup_limited', 'invite_target_unavailable', 'last_admin'])
  assert.deepEqual(Object.keys(contract.errors).filter(key => key !== 'statuses').sort(), reasons)
})

// ---- the invitation reference interpreter ------------------------------------------------------
// The rules in the README, as the smallest program that can replay a trace. A provider's own
// test replays the same traces against the real function.
const LIMIT = contract.limits.failed_handle_resolutions_per_admin[0].max
const normalize = handle => handle.replace(/^@/u, '').toLowerCase()

function replay(trace) {
  const directory = new Map(trace.directory.map(e => [e.handle, { ...e }]))
  const bound = new Map()
  const failures = new Map()
  const results = []
  for (const step of trace.steps) {
    if (step.do === 'rename') {
      const [old, entry] = [...directory].find(([, e]) => e.person === step.person)
      directory.delete(old); directory.set(step.to, entry)
    } else if (step.do === 'reassign') {
      directory.set(step.handle, { handle: step.handle, person: step.to, kind: 'human', inCompany: false })
    } else {
      const handle = normalize(step.handle)
      const key = `${step.admin}/${step.request}`
      const prior = bound.get(key)
      if (prior) { results.push(prior.handle === handle ? { result: 'replayed', person: prior.person } : { result: 'conflict' }); continue }
      if ((failures.get(step.admin) ?? 0) >= LIMIT) { results.push({ result: 'limited' }); continue }
      const entry = directory.get(handle)
      if (!entry || entry.kind !== 'human' || entry.inCompany) {
        failures.set(step.admin, (failures.get(step.admin) ?? 0) + 1)
        results.push({ result: 'unavailable' }); continue
      }
      entry.inCompany = true
      bound.set(key, { handle, person: entry.person })
      results.push({ result: 'invited', person: entry.person })
    }
  }
  return results
}

test('every invitation trace is what the stated rules produce', () => {
  const traces = accepted('invite.trace')
  assert.equal(traces.length, 3)
  for (const { file, body } of traces) {
    const expected = body.steps.filter(s => s.do === 'invite').map(s => s.expect)
    assert.deepEqual(replay(body), expected, file)
  }
})

test('the interpreter would notice a provider that re-resolves a replay, skips the budget or names its cause', () => {
  const rename = accepted('invite.trace').find(f => f.file.includes('replay-after-rename')).body
  const reresolving = structuredClone(rename)
  reresolving.steps.find(s => s.expect?.result === 'replayed').expect = { result: 'invited', person: 'other' }
  assert.notDeepEqual(replay(reresolving), reresolving.steps.filter(s => s.do === 'invite').map(s => s.expect))
  const budget = accepted('invite.trace').find(f => f.file.includes('failed-budget')).body
  assert.equal(budget.steps.filter(s => s.expect?.result === 'unavailable').length, LIMIT)
  const shortBudget = structuredClone(budget)
  shortBudget.steps.splice(0, 1)
  assert.notDeepEqual(replay(shortBudget), shortBudget.steps.filter(s => s.do === 'invite').map(s => s.expect))
  const normalized = accepted('invite.trace').find(f => f.file.includes('normalized-errors')).body
  const refusals = replay(normalized).filter(r => r.result === 'unavailable')
  assert.equal(refusals.length, 4)
  assert.equal(new Set(refusals.map(r => JSON.stringify(r))).size, 1)
})
