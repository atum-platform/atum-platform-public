#!/usr/bin/env node
// Deterministically author the additive atum.agent-routines/1.2 pack.
//
//   node spec/agent-routines/author-pack-1-2.mjs
//   node spec/agent-routines/author-pack-1-2.mjs --check
//
// 1.2 is derived from the frozen 1.1 pack: every 1.1 file is carried byte-for-byte except
// README.md and contract.json (re-authored for 1.2). Data-only; no runtime or migration.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = dirname(fileURLToPath(import.meta.url))
const baseDir = join(root, 'v1.1')
const targetDir = join(root, 'v1.2')
const check = process.argv.includes('--check')
const json = value => `${JSON.stringify(value, null, 2)}\n`
const readJson = path => JSON.parse(readFileSync(path, 'utf8'))
const id = '22800000-0000-4000-8000-000000000003'
const request = suffix => `22800000-0000-4000-8000-0000000000${suffix}`
const ref = name => ({ ref: name })
const object = required => ({ type: 'object', required })
const command = (operation, fields = {}) => ({ profile: 'atum.agent-routine-command/1', operation, ...fields })
const result = (operation, fields = {}) => ({ profile: 'atum.agent-routine-command-result/1', operation, ...fields })
const compareText = (left, right) => left < right ? -1 : left > right ? 1 : 0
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
const daily = { kind: 'daily', hour: 8, minute: 0 }
const routine = ({ revision = 1, ...fields } = {}) => ({
  id, title: 'Morning brief', instruction: 'Summarize my priorities.',
  schedule: daily, timezone: 'Asia/Ho_Chi_Minh',
  enabled: true, notifications: true, revision, nextRunAt: 1800061200000, lastRun: null, ...fields,
})

function pack() {
  const base = readJson(join(baseDir, 'contract.json'))
  const basePin = readFileSync(join(baseDir, 'PINNED-SHA256'), 'utf8').trim()
  const contract = structuredClone(base)
  contract.version = '1.2'
  contract.row = 'Contract 3: agent routines interval, executor commands and unsupported schedule refusal'
  contract.base = {
    contract: 'atum.agent-routines/1.1', path: 'spec/agent-routines/v1.1', sha256: basePin,
    rule: 'additive: every 1.1 fixture is carried byte for byte; 1.2 adds one closed refusal reason, unsupported_schedule, to the executor command result',
  }
  contract.amendments = [
    'A1: a structurally valid schedule kind the authority does not yet accept on the command route is refused with unsupported_schedule, never dropped, rewritten or reported as invalid',
  ]
  // The new refused form: create/update only, closed single reason.
  contract.types.agent_routine_command_result.anyOf.push(
    object({ profile: { const: 'atum.agent-routine-command-result/1' }, operation: { enum: ['create', 'update'] }, outcome: { const: 'refused' }, reason: { const: 'unsupported_schedule' } }))
  contract.semantics.executor_command.unsupported_schedule =
    'create_or_update_whose_schedule_matches_the_schedule_type_but_whose_kind_the_authority_has_not_activated_on_this_route; today_interval_until_LA9_activation; refused_with_the_reason_never_dropped_or_reported_as_invalid; the_consumer_tells_the_owner_and_chooses_a_supported_kind'
  const additions = {
    'fixtures/agent-command-create-daily.request.json': ['agent-routine.command', 'accept', command('create', { requestId: request('41'), title: 'Morning brief', instruction: 'Summarize my priorities.', schedule: daily, timezone: 'Asia/Ho_Chi_Minh', enabled: true, notifications: true })],
    'fixtures/agent-command-create-daily.response.json': ['agent-routine.command-result', 'accept', result('create', { routine: routine() })],
    'fixtures/agent-command-update-pause-daily.request.json': ['agent-routine.command', 'accept', command('update', { requestId: request('42'), routineId: id, expectedRevision: 1, title: 'Morning brief', instruction: 'Summarize my priorities.', schedule: daily, timezone: 'Asia/Ho_Chi_Minh', enabled: false, notifications: true })],
    'fixtures/agent-command-update-pause-daily.response.json': ['agent-routine.command-result', 'accept', result('update', { routine: routine({ revision: 2, enabled: false }) })],
    'fixtures/agent-command-unsupported-schedule.response.json': ['agent-routine.command-result', 'accept', result('create', { outcome: 'refused', reason: 'unsupported_schedule' })],
    'fixtures/agent-command-unsupported-schedule-on-update.response.json': ['agent-routine.command-result', 'accept', result('update', { outcome: 'refused', reason: 'unsupported_schedule' })],
    'fixtures/agent-command-unsupported-schedule-on-run.response.json': ['agent-routine.command-result', 'reject', result('run', { outcome: 'refused', reason: 'unsupported_schedule' }), 'variant'],
    'fixtures/agent-command-unsupported-schedule-extra-field.response.json': ['agent-routine.command-result', 'reject', result('create', { outcome: 'refused', reason: 'unsupported_schedule', kind: 'interval' }), 'variant'],
  }
  contract.fixtures = [...base.fixtures, ...Object.entries(additions).map(([file, [message, expect, , violation]]) => ({ file, message, expect, ...(violation ? { violation } : {}) }))].sort((left, right) => compareText(left.file, right.file))
  contract.pack_files = ['README.md', 'contract.json', ...contract.fixtures.map(entry => entry.file)].sort(compareText)
  const readme = [
    '# `atum.agent-routines/1.2`: unsupported schedule refusal', '',
    'This frozen additive pack carries every `atum.agent-routines/1.1` fixture byte-for-byte. It adds one closed refusal reason to the controller executor command result; it does not allocate a migration, alter a runtime, or create a scheduler.', '',
    '## Base and verification', '',
    'The exact `/1.1` digest is pinned in `contract.json.base.sha256`. Rebuild or compare this pack with `node spec/agent-routines/author-pack-1-2.mjs --check`; the contract verifier runs both independent standard-library validators.', '',
    '## `unsupported_schedule`', '',
    'The `/1.1` schedule type admits `interval`, but the authority activates schedule kinds on the command route one at a time (`semantics.interval_schedule.owner_route_activation`: interval waits for LA9 plus LB8 and LC7 consumer compatibility). A create or update whose schedule is structurally valid but whose kind the authority has not activated is refused as `{outcome: "refused", reason: "unsupported_schedule"}` for operation `create` or `update` only. It is not `invalid` (the request matches the contract), it is never silently dropped or rewritten into another kind, and the stored routines are untouched. The consumer reports the reason to the owner and picks a supported kind. A schedule that does not match the schedule type at all remains `error`/`invalid`.', '',
    'Every other command and result form, the identity-free request rules, replay, revision fencing and the legacy gate are exactly `/1.1`. Added fixtures also give the supported-kind (`daily`) create and pause examples that the authority implements today.', '',
  ].join('\n')
  const files = new Map([['README.md', Buffer.from(readme, 'utf8')], ['contract.json', Buffer.from(json(contract), 'utf8')]])
  for (const entry of base.fixtures) files.set(entry.file, readFileSync(join(baseDir, entry.file)))
  for (const [file, [, , value]] of Object.entries(additions)) files.set(file, Buffer.from(json(value), 'utf8'))
  return files
}

function walk(dir) {
  if (!existsSync(dir)) return []
  return readdirSync(dir, { withFileTypes: true }).flatMap(entry => {
    const path = join(dir, entry.name)
    return entry.isDirectory() ? walk(path) : [relative(targetDir, path).replaceAll('\\\\', '/')]
  })
}

const files = pack()
const ordered = [...files.entries()].sort(([left], [right]) => compareText(left, right))
const expected = new Map([...ordered, ['PINNED-SHA256', Buffer.from(`${digest(ordered)}\n`, 'utf8')]])
let failed = false
for (const [file, body] of expected) {
  const path = join(targetDir, file)
  if (check) {
    if (!existsSync(path) || !readFileSync(path).equals(body)) { console.error(`drift: ${file}`); failed = true }
  } else { mkdirSync(dirname(path), { recursive: true }); writeFileSync(path, body) }
}
for (const file of walk(targetDir)) if (!expected.has(file)) { console.error(`unexpected file: ${file}`); failed = true }
if (failed) process.exitCode = 1
else console.log(`${check ? 'checked' : 'wrote'} atum.agent-routines/1.2 sha256=${expected.get('PINNED-SHA256').toString('utf8').trim()}`)
