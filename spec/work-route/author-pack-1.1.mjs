#!/usr/bin/env node
// Deterministically author the atum.work-route/1.1 pack: the settlement amendment (self-work slice A, owner
// 2026-11-21). An ADDITIVE successor of v1: v1 and every inherited fixture stay byte-for-byte as they are.
//
//   node spec/work-route/author-pack-1.1.mjs
//   node spec/work-route/author-pack-1.1.mjs --check
//
// What it adds (README section "Amendment 1.1: settlement reports"): the Mac's content-free, request-correlated
// stop reports reach the platform (`work.mac.settlements`, idempotent by request id) and the agent reads its own
// recent reports with its runtime credential (`work.agent.settlements`, like `work.agent.enrollment`: the read
// names nothing). It resolves open point 3 of the v1 README. Data only: no route, token, migration.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'
import assert from 'node:assert/strict'
import { additiveProblems } from '../_tools/s1/additivity.mjs'

const root = dirname(fileURLToPath(import.meta.url))
const baseDir = join(root, 'v1')
const targetDir = join(root, 'v1.1')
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
// Shallow copies: the additivity check compares parameter arrays by reference, and nothing inherited is edited in place.
const contract = { ...base, parameters: { ...base.parameters }, directions: { ...base.directions }, types: { ...base.types }, messages: { ...base.messages } }
const outputs = new Map()
for (const file of base.pack_files) {
  if (file !== 'contract.json' && file !== 'README.md') outputs.set(file, readFileSync(join(baseDir, file)))
}

contract.version = '1.1'
contract.base = {
  contract: 'atum.work-route/1', path: 'spec/work-route/v1',
  sha256: readFileSync(join(baseDir, 'PINNED-SHA256'), 'utf8').trim(),
  rule: 'additive; inherited fixtures preserved byte for byte',
}
contract.row = `${base.row}. Amendment 1.1: settlement reports (the Mac's request-correlated stop results reach the platform and the cloud helper)`
contract.decisions = {
  ...base.decisions,
  A1: 'Owner, 2026-11-21 (slice A of the self-work plan): after a revocation the Mac queues a content-free settlement report per settled request; the platform receives it (work.mac.settlements) and the agent reads its own recent reports (work.agent.settlements), so a cloud helper moves from revoked/unknown to the settled outcome. Sol review round 4, R4-1; lane G/I/C reports.',
}

// ----- parameters (new keys only; every v1 key is unchanged)
contract.parameters.settlement_reports_max = 64
contract.parameters.settlement_retention_days = 30

// ----- directions (new): the Mac may now name request ids to the platform, and only in a settlement report
contract.directions.mac_to_platform_settlement = {
  forbidden_fields: base.directions.mac_to_platform.forbidden_fields.filter(field => field !== 'requestId'),
}
assert.ok(contract.directions.mac_to_platform_settlement.forbidden_fields.includes('threadId'))
assert.ok(!contract.directions.mac_to_platform_settlement.forbidden_fields.includes('requestId'))

// ----- types
const int = (min, max) => ({ type: 'integer', min, max })
const MAX = 9007199254740991
contract.types.settlement_scope = { enum: ['route', 'agent'] }
contract.types.settlement_outcome = { enum: ['stopped', 'never_sent', 'nothing_started'] }
contract.types.stop_report = {
  type: 'object',
  required: {
    agentPrincipal: { ref: 'uuid' },
    requestId: { ref: 'request_id' },
    routeEpochAtAdmit: { ref: 'positive_integer' },
    agentGenerationAtAdmit: { ref: 'positive_integer' },
    scope: { ref: 'settlement_scope' },
    outcome: { ref: 'settlement_outcome' },
    revocationId: { ref: 'positive_integer' },
    settledAt: { ref: 'millis' },
  },
}
contract.types.settlements_report = {
  type: 'object',
  required: {
    deviceServiceId: { ref: 'uuid' },
    accountId: { ref: 'uuid' },
    routeEpoch: { ref: 'positive_integer' },
    reports: { type: 'array', items: { ref: 'stop_report' }, min: 1, max: 64 },
  },
}
contract.types.settlements_reply = {
  type: 'object',
  required: {
    deviceServiceId: { ref: 'uuid' },
    accepted: int(0, 64),
    ignored: int(0, 64),
  },
}
contract.types.settlement = {
  type: 'object',
  required: {
    deviceServiceId: { ref: 'uuid' },
    requestId: { ref: 'request_id' },
    scope: { ref: 'settlement_scope' },
    outcome: { ref: 'settlement_outcome' },
    routeEpochAtAdmit: { ref: 'positive_integer' },
    agentGenerationAtAdmit: { ref: 'positive_integer' },
    settledAt: { ref: 'millis' },
  },
}
contract.types.agent_settlements = {
  type: 'object',
  required: { settlements: { type: 'array', items: { ref: 'settlement' }, min: 0, max: 64 } },
}
void MAX

// ----- messages
contract.messages['work.mac.settlements'] = { direction: 'mac_to_platform_settlement', schema: { ref: 'settlements_report' } }
contract.messages['work.mac.settlements.reply'] = { direction: 'platform_to_mac', schema: { ref: 'settlements_reply' } }
contract.messages['work.agent.settlements'] = { direction: 'platform_to_agent', schema: { ref: 'agent_settlements' } }

// ----- fixtures
const DEVICE = '67000000-0000-4000-8000-0000000000d1'
const ACCOUNT = '67000000-0000-4000-8000-0000000000a1'
const AGENT = '67000000-0000-4000-8000-000000000001'
const AGENT2 = '67000000-0000-4000-8000-000000000002'
const REQ1 = 'wdXerh_MNHDw2Y71qqqc08'
const REQ2 = 'Qm3Vt9bRk0LzXc1Ae7NpUa'
const REQ3 = 'Jh8Ds2FgKw5YnT4rBo6ZiC'
const AT = 1795000000000
const report = (overrides = {}) => ({
  agentPrincipal: AGENT, requestId: REQ1, routeEpochAtAdmit: 3, agentGenerationAtAdmit: 2,
  scope: 'agent', outcome: 'stopped', revocationId: 7, settledAt: AT, ...overrides,
})
const message = (reports, overrides = {}) => ({ deviceServiceId: DEVICE, accountId: ACCOUNT, routeEpoch: 4, reports, ...overrides })
const settlement = (overrides = {}) => ({
  deviceServiceId: DEVICE, requestId: REQ1, scope: 'agent', outcome: 'stopped', routeEpochAtAdmit: 3,
  agentGenerationAtAdmit: 2, settledAt: AT, ...overrides,
})
const added = []
const fx = (name, messageName, expect, body, violation) => {
  const file = `fixtures/${name}.json`
  assert.ok(!outputs.has(file), `${file} already exists in v1`)
  outputs.set(file, Buffer.from(json(body), 'utf8'))
  added.push({ file, message: messageName, expect, ...(expect === 'reject' ? { violation } : {}) })
}

fx('settlements-agent.accept', 'work.mac.settlements', 'accept', message([report()]))
fx('settlements-batch.accept', 'work.mac.settlements', 'accept', message([
  report(),
  report({ requestId: REQ2, scope: 'route', outcome: 'never_sent', agentPrincipal: AGENT2, revocationId: 8 }),
  report({ requestId: REQ3, scope: 'route', outcome: 'nothing_started', revocationId: 8 }),
]))
fx('settlements-reply.accept', 'work.mac.settlements.reply', 'accept', { deviceServiceId: DEVICE, accepted: 2, ignored: 1 })
fx('agent-settlements-one.accept', 'work.agent.settlements', 'accept', { settlements: [settlement()] })
fx('agent-settlements-empty.accept', 'work.agent.settlements', 'accept', { settlements: [] })
fx('agent-settlements-route.accept', 'work.agent.settlements', 'accept', {
  settlements: [settlement({ scope: 'route', outcome: 'never_sent', requestId: REQ2 })],
})

fx('settlements-thread-id.reject', 'work.mac.settlements', 'reject',
  message([{ ...report(), threadId: 'mcp:launch:98f33080c60eb98f11b20552ecba57d07b0da97bc6a907734222770c6f01ddec' }]), 'forbidden_field')
fx('settlements-task.reject', 'work.mac.settlements', 'reject', message([{ ...report(), task: 'do the thing' }]), 'forbidden_field')
fx('settlements-owner-event.reject', 'work.mac.settlements', 'reject', message([{ ...report(), ownerEvent: '$abc' }]), 'forbidden_field')
fx('settlements-grant.reject', 'work.mac.settlements', 'reject', message([{ ...report(), grant: 'G'.repeat(43) }]), 'forbidden_field')
fx('settlements-unknown-field.reject', 'work.mac.settlements', 'reject', message([{ ...report(), note: 'x' }]), 'unknown_field')
fx('settlements-empty.reject', 'work.mac.settlements', 'reject', message([]), 'bound')
fx('settlements-too-many.reject', 'work.mac.settlements', 'reject',
  message(Array.from({ length: 65 }, (_, index) => report({ requestId: `${REQ1.slice(0, 19)}${String(index).padStart(3, '0')}` }))), 'bound')
fx('settlements-bad-outcome.reject', 'work.mac.settlements', 'reject', message([report({ outcome: 'completed' })]), 'enum')
fx('settlements-bad-scope.reject', 'work.mac.settlements', 'reject', message([report({ scope: 'mac' })]), 'enum')
fx('settlements-short-request-id.reject', 'work.mac.settlements', 'reject', message([report({ requestId: 'short' })]), 'pattern')
fx('settlements-epoch-zero.reject', 'work.mac.settlements', 'reject', message([report({ routeEpochAtAdmit: 0 })]), 'bound')
fx('settlements-no-account.reject', 'work.mac.settlements', 'reject', { deviceServiceId: DEVICE, routeEpoch: 4, reports: [report()] }, 'missing')
fx('settlements-reply-too-many.reject', 'work.mac.settlements.reply', 'reject', { deviceServiceId: DEVICE, accepted: 65, ignored: 0 }, 'bound')
fx('agent-settlements-too-many.reject', 'work.agent.settlements', 'reject',
  { settlements: Array.from({ length: 65 }, (_, index) => settlement({ requestId: `${REQ1.slice(0, 19)}${String(index).padStart(3, '0')}` })) }, 'bound')
fx('agent-settlements-thread.reject', 'work.agent.settlements', 'reject', { settlements: [{ ...settlement(), threadId: 'mcp:launch:x' }] }, 'unknown_field')
fx('agent-settlements-bad-outcome.reject', 'work.agent.settlements', 'reject', { settlements: [settlement({ outcome: 'unknown' })] }, 'enum')

contract.fixtures = [...base.fixtures, ...added]

// ----- semantic rules (appended)
contract.semantic_rules = [
  ...base.semantic_rules,
  {
    id: 'settlement_report',
    rule: 'Amendment 1.1. When a revocation settles a request (stopped, never_sent or nothing_started) the Mac queues one content-free report: agentPrincipal, requestId, the route epoch and agent generation the request was admitted under, the revocation scope, the outcome, the Mac\'s revocation id and the time. No thread id, no text, no owner event, no call. The Mac delivers them in work.mac.settlements (at most settlement_reports_max per call, in the order queued) and clears each only when the platform answers 2xx. The platform is idempotent on (device, agentPrincipal, requestId): a repeat is accepted and changes nothing, a report for an agent the platform has never named to that Mac is ignored (counted, not stored), and a message that does not match the contract is refused whole. The message names the Mac\'s current routeEpoch: behind the platform\'s record it is refused stale_epoch (the same rule as every Work operation) and no report may carry a routeEpochAtAdmit above it. A revoked device may still report (a stop is the report that matters most). Retention: settlement_retention_days.',
  },
  {
    id: 'settlement_read',
    rule: 'Amendment 1.1. An agent learns the settled outcome of its own requests through the platform, with the live runtime credential it already holds for the enrollment read, exactly as it reads work.agent.enrollment: the read names nothing (the agent and the owner are the credential\'s, never the caller\'s). The platform answers work.agent.settlements with only that agent\'s reports on that owner\'s Macs, newest first, at most settlement_reports_max, none older than settlement_retention_days. The host that stages the agent\'s credentials reads it and stages it beside the enrollments; the helper, which knows its own request ids, filters. An id with no report is simply absent: absence is not proof that nothing was stopped, and a list that omits it (it may be cut at the bound) never rewrites a record. The helper accepts a settlement only when its requestId, device and agent generation match the enrollment it pinned for that request and its routeEpochAtAdmit is not behind the pinned gate id\'s; otherwise it ignores it. A matching settlement moves a request_record that is unknown or revoked to its settled outcome (stopped, never_sent, nothing_started); a record already at another terminal state is not rewritten. The request_record machine is unchanged: revoked and unknown are the states this information refines.',
  },
]

// ----- README: the v1 README, plus the amendment
const baseReadme = readFileSync(join(baseDir, 'README.md'), 'utf8')
const amendment = `
## Amendment 1.1: settlement reports (owner, 2026-11-21)

\`atum.work-route/1.1\` is an additive minor over \`atum.work-route/1\` (\`base\` in \`contract.json\` pins it; v1 and every inherited
fixture stay byte for byte). It closes open point 3 above: after a revocation the Mac queues a content-free settlement report per
settled request, and the platform now receives it and lets the cloud helper read it.

| Message | Direction | Rule |
|---|---|---|
| \`work.mac.settlements\` | Mac to platform | \`{deviceServiceId, accountId, routeEpoch, reports}\`, 1 to 64 reports, each \`stop_report\`: agent, request id, the epoch and generation admitted under, scope, outcome, the Mac's revocation id, time |
| \`work.mac.settlements.reply\` | platform to Mac | \`{deviceServiceId, accepted, ignored}\`. A 2xx clears the batch on the Mac |
| \`work.agent.settlements\` | platform to agent | \`{settlements}\`: the agent's own recent reports, newest first, at most 64, none older than 30 days. The read names nothing, like \`work.agent.enrollment\` |

- **Content-free.** A report carries no thread id, no text, no owner event and no call (\`mac_to_platform_settlement\` still forbids all of
  them); a request id is the one correlation the platform learns. It is an opaque random id the platform's own agent chose.
- **Idempotent, scoped.** Keyed by (Mac, agent, request id). A repeat changes nothing and is acknowledged. A report for an agent never named to
  that Mac is ignored. The Mac's current \`routeEpoch\` is stale-checked like every Work operation; no report may carry a higher epoch at admit.
- **A revoked Mac may report.** The device-revoked case is exactly when stops are reported.
- **The agent read** returns only that agent's reports on its owner's Macs, with the runtime credential the enrollment read uses; the stager that stages the
  agent's credentials reads it and stages it beside the enrollments. The helper filters by its own request ids, checks request id, device and agent generation against the
  enrollment it pinned, and then moves a request record that was \`unknown\` or \`revoked\` to \`stopped\`, \`never_sent\` or \`nothing_started\`.
  The request_record machine is unchanged. Absence is never proof of a stop.
- **Constants** (new, provisional like the rest): \`settlement_reports_max\` 64, \`settlement_retention_days\` 30.
- device-service 1.7 is unchanged: the Work operations are \`operation\` values of the same route and are not enumerated there.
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
    console.error(`work-route 1.1 pack is not what author-pack-1.1.mjs writes:\n${problems.slice(0, 20).join('\n')}`)
    process.exit(1)
  }
  console.log(`OK work-route 1.1 pack matches author-pack-1.1.mjs (${expected.length} files)`)
} else {
  rmSync(targetDir, { recursive: true, force: true })
  for (const [name, body] of outputs) {
    const path = join(targetDir, name)
    mkdirSync(dirname(path), { recursive: true })
    writeFileSync(path, body)
  }
  console.log(`wrote ${outputs.size} files to ${relative(process.cwd(), targetDir)}`)
}
