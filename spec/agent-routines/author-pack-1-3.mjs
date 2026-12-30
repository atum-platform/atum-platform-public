#!/usr/bin/env node
// Deterministically author the additive atum.agent-routines/1.3 pack.
//
//   node spec/agent-routines/author-pack-1-3.mjs
//   node spec/agent-routines/author-pack-1-3.mjs --check
//
// 1.3 is derived from the frozen 1.2 pack: every 1.2 file is carried byte-for-byte except README.md and
// contract.json (re-authored for 1.3). It adds the executor command `import` (the one-time, receipted move of
// a home's old scheduled jobs into the routines list). Data-only; the authority is migration 0252.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = dirname(fileURLToPath(import.meta.url))
const baseDir = join(root, 'v1.2')
const targetDir = join(root, 'v1.3')
const check = process.argv.includes('--check')
const json = value => `${JSON.stringify(value, null, 2)}\n`
const readJson = path => JSON.parse(readFileSync(path, 'utf8'))
const request = suffix => `22800000-0000-4000-8000-0000000000${suffix}`
const ref = name => ({ ref: name })
const object = required => ({ type: 'object', required })
const command = (fields = {}) => ({ profile: 'atum.agent-routine-command/1', operation: 'import', ...fields })
const result = (fields = {}) => ({ profile: 'atum.agent-routine-command-result/1', operation: 'import', ...fields })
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

const MAX_JOBS = 16
const zone = 'Asia/Ho_Chi_Minh'
const supported = (homeJobId, title, schedule, extra = {}) => ({
  homeJobId, title, instruction: `${title}: do what the old job did.`, schedule, timezone: zone, notifications: true, enableOnClear: false, ...extra,
})
const morning = supported('job_morning', 'Morning brief', { kind: 'daily', hour: 8, minute: 0 })
const weekly = supported('job_weekly', 'Weekly review', { kind: 'weekly', hour: 9, minute: 30, weekdays: [1, 3, 5] })
const unsupportedJob = {
  homeJobId: 'job_every30', title: 'Poll the queue',
  unsupportedReason: "Atum's cloud does not run a schedule more often than once an hour. Choose an hourly or slower cadence.",
}
const receipt = '22800000-0000-4000-8000-000000000061'
const routineA = '22800000-0000-4000-8000-000000000071'
const routineB = '22800000-0000-4000-8000-000000000072'
const goodRequest = command({ requestId: request('60'), generation: 7, jobs: [morning, weekly, unsupportedJob] })
const goodResult = result({
  receiptId: receipt, generation: 7,
  imported: [{ homeJobId: 'job_morning', routineId: routineA }, { homeJobId: 'job_weekly', routineId: routineB }],
  skipped: [{ homeJobId: 'job_every30', reason: 'unsupported', note: unsupportedJob.unsupportedReason }],
})
const manyJobs = Array.from({ length: MAX_JOBS + 1 }, (_, index) => supported(`job_${index}`, `Job ${index}`, { kind: 'daily', hour: 8, minute: 0 }))

function pack() {
  const base = readJson(join(baseDir, 'contract.json'))
  const basePin = readFileSync(join(baseDir, 'PINNED-SHA256'), 'utf8').trim()
  const contract = structuredClone(base)
  contract.version = '1.3'
  contract.row = 'Contract 3: agent routines interval, executor commands, unsupported schedule refusal and old-job import'
  contract.base = {
    contract: 'atum.agent-routines/1.2', path: 'spec/agent-routines/v1.2', sha256: basePin,
    rule: 'additive: every 1.2 fixture is carried byte for byte; 1.3 adds the executor command import and its closed results',
  }
  contract.amendments = [
    ...(base.amendments ?? []),
    'A2: the executor command route gains operation import: a home\'s old scheduled jobs become paused routines in one atomic call with a durable receipt; jobs the cloud cannot represent are recorded as skipped with a reason, never dropped',
  ]
  contract.types.home_job_id = { type: 'string', min: 1, max: 64, pattern: '[A-Za-z0-9_-]+' }
  contract.types.import_note = { type: 'string', min: 1, max: 400 }
  contract.types.import_draft = {
    anyOf: [
      object({ homeJobId: ref('home_job_id'), title: ref('title'), instruction: ref('instruction'), schedule: ref('schedule'),
        timezone: ref('timezone'), notifications: { type: 'boolean' }, enableOnClear: { type: 'boolean' } }),
      object({ homeJobId: ref('home_job_id'), title: ref('title'), unsupportedReason: ref('import_note') }),
    ],
  }
  contract.types.import_imported = object({ homeJobId: ref('home_job_id'), routineId: ref('uuid') })
  contract.types.import_skipped = object({ homeJobId: ref('home_job_id'), reason: { enum: ['unsupported', 'invalid', 'quota'] }, note: ref('import_note') })
  // New forms are appended so a 1.2 consumer's view of every earlier form is unchanged.
  contract.types.agent_routine_command.anyOf.push(object({
    profile: { const: 'atum.agent-routine-command/1' }, operation: { const: 'import' }, requestId: ref('uuid'), generation: ref('millis'),
    jobs: { type: 'array', min: 1, max: MAX_JOBS, items: ref('import_draft') },
  }))
  const resultTypes = contract.types.agent_routine_command_result.anyOf
  resultTypes.push(
    object({ profile: { const: 'atum.agent-routine-command-result/1' }, operation: { const: 'import' }, receiptId: ref('uuid'), generation: ref('millis'),
      imported: { type: 'array', min: 0, max: MAX_JOBS, unique: true, items: ref('import_imported') },
      skipped: { type: 'array', min: 0, max: MAX_JOBS, unique: true, items: ref('import_skipped') } }),
    object({ profile: { const: 'atum.agent-routine-command-result/1' }, operation: { const: 'import' }, outcome: { const: 'refused' },
      reason: { enum: ['request_conflict', 'stale_generation'] } }),
    object({ profile: { const: 'atum.agent-routine-command-result/1' }, operation: { const: 'import' }, outcome: { const: 'error' },
      reason: { enum: ['invalid', 'unavailable'] } }),
  )
  contract.semantics.executor_command.import = {
    purpose: 'one_time_receipted_move_of_a_homes_old_scheduled_jobs_into_the_routines_list',
    paused: 'every_imported_routine_is_created_enabled_false_whatever_the_home_job_state_was; the_owner_turns_on_the_ones_they_want',
    legacy_gate: 'import_inserts_only_disabled_rows_so_it_is_allowed_while_legacyState_is_present',
    atomic: 'one_call_inserts_every_row_and_the_receipt_or_none',
    idempotent: 'each_homeJobId_is_imported_at_most_once_per_agent; a_repeat_returns_the_first_routineId_and_creates_nothing; same_requestId_replays_the_same_result',
    skipped: 'unsupported_and_invalid_are_final_and_recorded_with_a_note; quota_is_not_recorded_and_may_be_imported_later',
    enableOnClear: 'a_true_flag_enables_that_routine_when_the_home_inventory_next_reports_clear_only_if_it_is_still_disabled_and_unedited; the_flag_is_then_spent',
    stale_generation: 'refused_when_the_home_generation_is_older_than_the_latest_inventory_report',
    bounds: { jobs: { min: 1, max: MAX_JOBS } },
    consumer_rule: 'disable_the_home_jobs_named_in_imported_or_final_skipped_only_after_the_result; leave_quota_skipped_jobs_live',
  }
  const additions = {
    'fixtures/agent-command-import.request.json': ['agent-routine.command', 'accept', goodRequest],
    'fixtures/agent-command-import.response.json': ['agent-routine.command-result', 'accept', goodResult],
    'fixtures/agent-command-import-all-skipped.response.json': ['agent-routine.command-result', 'accept', result({
      receiptId: receipt, generation: 7, imported: [],
      skipped: [{ homeJobId: 'job_every30', reason: 'unsupported', note: unsupportedJob.unsupportedReason }, { homeJobId: 'job_late', reason: 'quota', note: 'The schedule list is full (64 tasks).' }] })],
    'fixtures/agent-command-import-stale-generation.response.json': ['agent-routine.command-result', 'accept', result({ outcome: 'refused', reason: 'stale_generation' })],
    'fixtures/agent-command-import-request-conflict.response.json': ['agent-routine.command-result', 'accept', result({ outcome: 'refused', reason: 'request_conflict' })],
    'fixtures/agent-command-import-unavailable.response.json': ['agent-routine.command-result', 'accept', result({ outcome: 'error', reason: 'unavailable' })],
    'fixtures/agent-command-import-unknown-field.request.json': ['agent-routine.command', 'reject', { ...goodRequest, cursor: 'opaque' }, 'variant'],
    'fixtures/agent-command-import-identity-injection.request.json': ['agent-routine.command', 'reject', { ...goodRequest, agentPrincipal: '22800000-0000-4000-8000-000000000002' }, 'forbidden_field'],
    'fixtures/agent-command-import-raw-cron.request.json': ['agent-routine.command', 'reject', command({ requestId: request('62'), generation: 7, jobs: [{ ...morning, cron: '0 8 * * *' }] }), 'forbidden_field'],
    'fixtures/agent-command-import-draft-both-forms.request.json': ['agent-routine.command', 'reject', command({ requestId: request('63'), generation: 7, jobs: [{ ...morning, unsupportedReason: 'both' }] }), 'variant'],
    'fixtures/agent-command-import-empty.request.json': ['agent-routine.command', 'reject', command({ requestId: request('64'), generation: 7, jobs: [] }), 'variant'],
    'fixtures/agent-command-import-too-many.request.json': ['agent-routine.command', 'reject', command({ requestId: request('65'), generation: 7, jobs: manyJobs }), 'variant'],
    'fixtures/agent-command-import-bad-job-id.request.json': ['agent-routine.command', 'reject', command({ requestId: request('66'), generation: 7, jobs: [{ ...morning, homeJobId: 'job/../x' }] }), 'variant'],
    'fixtures/agent-command-import-result-extra-field.response.json': ['agent-routine.command-result', 'reject', { ...goodResult, state: 'done' }, 'variant'],
    'fixtures/agent-command-import-result-bad-reason.response.json': ['agent-routine.command-result', 'reject', result({
      receiptId: receipt, generation: 7, imported: [], skipped: [{ homeJobId: 'job_every30', reason: 'weird', note: 'x' }] }), 'variant'],
  }
  contract.fixtures = [...base.fixtures, ...Object.entries(additions).map(([file, [message, expect, , violation]]) => ({ file, message, expect, ...(violation ? { violation } : {}) }))].sort((left, right) => compareText(left.file, right.file))
  contract.pack_files = ['README.md', 'contract.json', ...contract.fixtures.map(entry => entry.file)].sort(compareText)
  const readme = [
    '# `atum.agent-routines/1.3`: import of old scheduled jobs', '',
    'This frozen additive pack carries every `atum.agent-routines/1.2` fixture byte-for-byte. It adds one operation, `import`, to the controller executor command route (`POST /cloud/controller/executors/{id}/routines/commands`); the authority is migration 0252.', '',
    '## Base and verification', '',
    'The exact `/1.2` digest is pinned in `contract.json.base.sha256`. Rebuild or compare this pack with `node spec/agent-routines/author-pack-1-3.mjs --check`; the contract verifier runs both independent standard-library validators.', '',
    '## `import`', '',
    'A home that predates the routines list may still hold scheduled jobs. The cloud controller reads them from the home and sends them as drafts in one call (1 to 16 per call; `generation` is the home generation they were read from). Each draft is either a routine (`homeJobId`, `title`, `instruction`, a structured `schedule`, `timezone`, `notifications`, `enableOnClear`) or an unsupported job (`homeJobId`, `title`, `unsupportedReason`: the words for why the cloud cannot represent it). No cron string crosses the boundary.', '',
    'The authority inserts every supported draft as a **disabled** routine and writes a durable receipt, in one transaction. The owner turns on the ones they want from the schedule list. The result names the routine created for each `homeJobId` (`imported`) and every job that was not turned into a routine (`skipped`, with `unsupported`, `invalid` or `quota` and a note); every draft appears exactly once, so nothing is dropped silently.', '',
    'Import is idempotent per agent and `homeJobId`: a repeat (a new `requestId` after a crash, or a second controller) returns the first `routineId` and creates nothing; the same `requestId` with the same bytes replays the same result. `unsupported` and `invalid` are final and recorded; `quota` is not recorded, so a later call may import that job. The call is allowed while `legacyState` is `present` because it only adds disabled rows.', '',
    'After the result the controller disables the named home jobs (`imported` and the final skips) so nothing runs twice; the next inventory report is then `clear`. A draft with `enableOnClear: true` is enabled at that moment, only while its routine is still disabled and unedited; the flag is then spent. `stale_generation` refuses a call whose `generation` is older than the latest inventory report: read the home again.', '',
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
else console.log(`${check ? 'checked' : 'wrote'} atum.agent-routines/1.3 sha256=${expected.get('PINNED-SHA256').toString('utf8').trim()}`)
