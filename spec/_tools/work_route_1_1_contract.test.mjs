import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'
import { additiveProblems } from './s1/additivity.mjs'

// Focused relations for spec/work-route/v1.1 (the settlement amendment) that the generic pack checker cannot express.
const read = file => JSON.parse(readFileSync(file, 'utf8'))
const v1 = read('spec/work-route/v1/contract.json')
const v11 = read('spec/work-route/v1.1/contract.json')
const p = v11.parameters

test('the pack is exactly what its authoring script writes', () => {
  const out = execFileSync('node', ['spec/work-route/author-pack-1.1.mjs', '--check'], { encoding: 'utf8' })
  assert.match(out, /^OK work-route 1\.1 pack matches/u)
})

test('1.1 is an additive minor of v1: v1 is pinned, untouched, and every inherited fixture is byte for byte', () => {
  // The shared checker compares array-valued parameters by reference; the files are parsed separately, so share the unchanged ones.
  const shared = { ...v11, parameters: { ...v11.parameters } }
  for (const [key, value] of Object.entries(v1.parameters)) {
    assert.deepEqual(v11.parameters[key], value, `${key} is unchanged`)
    shared.parameters[key] = value
  }
  assert.deepEqual(additiveProblems(v1, shared), [])
  assert.equal(v11.contract_id, v1.contract_id)
  assert.equal(v11.version, '1.1')
  assert.equal(v11.base.sha256, readFileSync('spec/work-route/v1/PINNED-SHA256', 'utf8').trim())
  for (const file of v1.pack_files.filter(name => name.startsWith('fixtures/'))) {
    assert.ok(v11.pack_files.includes(file), `${file} is inherited`)
    assert.deepEqual(readFileSync(`spec/work-route/v1.1/${file}`), readFileSync(`spec/work-route/v1/${file}`), file)
  }
  const added = Object.keys(v11.messages).filter(name => !(name in v1.messages)).sort()
  assert.deepEqual(added, ['work.agent.settlements', 'work.mac.settlements', 'work.mac.settlements.reply'])
})

test('a settlement report is content-free: no thread, text, owner event, call or secret, and the platform still never gets a thread id', () => {
  const report = v11.types.stop_report
  const keys = Object.keys(report.required)
  assert.deepEqual(keys.sort(), ['agentGenerationAtAdmit', 'agentPrincipal', 'outcome', 'requestId', 'revocationId', 'routeEpochAtAdmit', 'scope', 'settledAt'])
  assert.ok(!report.optional, 'no optional field: nothing can ride along')
  const forbidden = new Set(v11.directions.mac_to_platform_settlement.forbidden_fields)
  for (const name of ['threadId', 'task', 'prompt', 'message', 'content', 'body', 'ownerEvent', 'call', 'grant', 't3SessionId']) {
    assert.ok(forbidden.has(name), `${name} stays forbidden in a settlement report`)
  }
  assert.ok(!forbidden.has('requestId'), 'the request id is the one correlation the platform learns')
  // every other Mac->platform message keeps forbidding the request id (the v1 rule stands)
  assert.ok(v11.directions.mac_to_platform.forbidden_fields.includes('requestId'))
  assert.deepEqual(v11.directions.mac_to_platform, v1.directions.mac_to_platform)
  const settlement = Object.keys(v11.types.settlement.required)
  assert.ok(!settlement.includes('revocationId') && !settlement.some(name => /thread|task|text/iu.test(name)), 'the agent read carries no Mac-local id and no content')
})

test('the agent read names nothing, like the enrollment read: the agent and the owner are the credential\'s', () => {
  assert.ok(!('work.settlements.read' in v11.messages), 'no read request message exists: there is nothing for the caller to name')
  assert.ok(!('agent_to_platform' in v11.directions))
  assert.deepEqual(Object.keys(v11.types.settlement.required).sort(),
    ['agentGenerationAtAdmit', 'deviceServiceId', 'outcome', 'requestId', 'routeEpochAtAdmit', 'scope', 'settledAt'])
})

test('the constants match the schemas and keep their relations', () => {
  assert.equal(v11.types.settlements_report.required.reports.max, p.settlement_reports_max)
  assert.equal(v11.types.settlements_report.required.reports.min, 1)
  assert.equal(v11.types.agent_settlements.required.settlements.max, p.settlement_reports_max)
  assert.equal(v11.types.settlements_reply.required.accepted.max, p.settlement_reports_max)
  assert.equal(v11.types.settlements_reply.required.ignored.max, p.settlement_reports_max)
  assert.ok(p.settlement_retention_days * 86400 >= p.grant_lifetime_seconds, 'a report outlives the longest grant, so a late helper still reads it')
  const readme = readFileSync('spec/work-route/v1.1/README.md', 'utf8')
  for (const name of ['settlement_reports_max', 'settlement_retention_days']) assert.ok(readme.includes(`\`${name}\``), `README lists ${name}`)
  for (const name of ['work.mac.settlements', 'work.agent.settlements']) assert.ok(readme.includes(name), `README names ${name}`)
})

test('every v1 constant is unchanged and the request_record machine is the one the helper refines', () => {
  for (const [key, value] of Object.entries(v1.parameters)) assert.deepEqual(p[key], value, key)
  assert.deepEqual(v11.state_machines.request_record, v1.state_machines.request_record)
  const transitions = v11.state_machines.request_record.transitions.map(([from, to, why]) => `${from}>${to}:${why}`)
  assert.ok(transitions.includes('unknown>revoked:late_revoked_answer'), 'unknown to revoked exists: a settlement refines it, no new state')
  const rules = new Map(v11.semantic_rules.map(rule => [rule.id, rule.rule]))
  assert.match(rules.get('settlement_report'), /idempotent on \(device, agentPrincipal, requestId\)/u)
  assert.match(rules.get('settlement_read'), /absence is not proof/iu)
})
