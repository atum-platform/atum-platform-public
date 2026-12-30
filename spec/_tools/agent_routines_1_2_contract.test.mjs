import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const read = path => JSON.parse(readFileSync(path, 'utf8'))
const baseRoot = 'spec/agent-routines/v1.1'
const packRoot = 'spec/agent-routines/v1.2'
const base = read(`${baseRoot}/contract.json`)
const contract = read(`${packRoot}/contract.json`)

test('agent-routines 1.2 carries its frozen 1.1 fixtures byte-for-byte and pins its exact base', () => {
  assert.equal(contract.base.contract, 'atum.agent-routines/1.1')
  assert.equal(contract.base.path, baseRoot)
  assert.equal(contract.base.sha256, readFileSync(`${baseRoot}/PINNED-SHA256`, 'utf8').trim())
  for (const file of base.pack_files.filter(file => file.startsWith('fixtures/'))) {
    assert.deepEqual(readFileSync(`${packRoot}/${file}`), readFileSync(`${baseRoot}/${file}`), file)
  }
})

test('agent-routines 1.2 adds exactly one closed refusal reason and changes nothing else in the types', () => {
  const baseTypes = structuredClone(base.types)
  const nextTypes = structuredClone(contract.types)
  const added = nextTypes.agent_routine_command_result.anyOf.pop()
  assert.deepEqual(added, {
    type: 'object',
    required: {
      profile: { const: 'atum.agent-routine-command-result/1' },
      operation: { enum: ['create', 'update'] },
      outcome: { const: 'refused' },
      reason: { const: 'unsupported_schedule' },
    },
  })
  assert.deepEqual(nextTypes, baseTypes)
  assert.deepEqual(contract.routes, base.routes)
  assert.deepEqual(contract.directions, base.directions)
  assert.match(contract.semantics.executor_command.unsupported_schedule, /never_dropped/u)
})

test('agent-routines 1.2 fixtures show supported kinds and refuse unsupported_schedule outside create and update', () => {
  assert.equal(read(`${packRoot}/fixtures/agent-command-create-daily.request.json`).schedule.kind, 'daily')
  assert.equal(read(`${packRoot}/fixtures/agent-command-create-daily.response.json`).routine.schedule.kind, 'daily')
  assert.equal(read(`${packRoot}/fixtures/agent-command-update-pause-daily.request.json`).enabled, false)
  assert.equal(read(`${packRoot}/fixtures/agent-command-update-pause-daily.response.json`).routine.revision, 2)
  const refusals = contract.fixtures.filter(entry => entry.file.includes('unsupported-schedule'))
  assert.deepEqual(refusals.map(entry => [entry.file.split('/').pop(), entry.expect]).sort(), [
    ['agent-command-unsupported-schedule-extra-field.response.json', 'reject'],
    ['agent-command-unsupported-schedule-on-run.response.json', 'reject'],
    ['agent-command-unsupported-schedule-on-update.response.json', 'accept'],
    ['agent-command-unsupported-schedule.response.json', 'accept'],
  ])
})

test('agent-routines 1.2 authoring generator has no drift', () => {
  assert.doesNotMatch(readFileSync('spec/agent-routines/author-pack-1-2.mjs', 'utf8'), /localeCompare/u)
  execFileSync(process.execPath, ['spec/agent-routines/author-pack-1-2.mjs', '--check'], { stdio: 'pipe' })
})
