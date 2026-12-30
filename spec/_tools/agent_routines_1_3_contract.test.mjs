import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const read = path => JSON.parse(readFileSync(path, 'utf8'))
const baseRoot = 'spec/agent-routines/v1.2'
const packRoot = 'spec/agent-routines/v1.3'
const base = read(`${baseRoot}/contract.json`)
const contract = read(`${packRoot}/contract.json`)

test('agent-routines 1.3 carries its frozen 1.2 fixtures byte-for-byte and pins its exact base', () => {
  assert.equal(contract.base.contract, 'atum.agent-routines/1.2')
  assert.equal(contract.base.path, baseRoot)
  assert.equal(contract.base.sha256, readFileSync(`${baseRoot}/PINNED-SHA256`, 'utf8').trim())
  for (const file of base.pack_files.filter(file => file.startsWith('fixtures/'))) {
    assert.deepEqual(readFileSync(`${packRoot}/${file}`), readFileSync(`${baseRoot}/${file}`), file)
  }
})

test('agent-routines 1.3 only appends command and result forms; every 1.2 form is unchanged', () => {
  const command = structuredClone(contract.types.agent_routine_command.anyOf)
  const results = structuredClone(contract.types.agent_routine_command_result.anyOf)
  const added = [command.splice(base.types.agent_routine_command.anyOf.length), results.splice(base.types.agent_routine_command_result.anyOf.length)]
  assert.deepEqual(command, base.types.agent_routine_command.anyOf)
  assert.deepEqual(results, base.types.agent_routine_command_result.anyOf)
  assert.equal(added[0].length, 1)
  assert.equal(added[0][0].required.operation.const, 'import')
  assert.equal(added[1].length, 3)
  assert.ok(added[1].every(form => form.required.operation.const === 'import'))
  const types = structuredClone(contract.types)
  for (const name of ['home_job_id', 'import_note', 'import_draft', 'import_imported', 'import_skipped']) delete types[name]
  types.agent_routine_command.anyOf.pop()
  types.agent_routine_command_result.anyOf.splice(base.types.agent_routine_command_result.anyOf.length)
  assert.deepEqual(types, base.types)
  assert.deepEqual(contract.routes, base.routes)
  assert.deepEqual(contract.directions, base.directions)
})

test('agent-routines 1.3 import is bounded and every draft is exactly one of two closed forms', () => {
  const draft = contract.types.import_draft.anyOf
  assert.equal(draft.length, 2)
  assert.deepEqual(Object.keys(draft[0].required).sort(), ['enableOnClear', 'homeJobId', 'instruction', 'notifications', 'schedule', 'timezone', 'title'])
  assert.deepEqual(Object.keys(draft[1].required).sort(), ['homeJobId', 'title', 'unsupportedReason'])
  const jobs = contract.types.agent_routine_command.anyOf.at(-1).required.jobs
  assert.deepEqual([jobs.min, jobs.max], [1, 16])
  assert.deepEqual(contract.types.import_skipped.required.reason.enum, ['unsupported', 'invalid', 'quota'])
})

test('agent-routines 1.3 fixtures: a mixed import, a result that accounts for every draft, and closed rejections', () => {
  const request = read(`${packRoot}/fixtures/agent-command-import.request.json`)
  const response = read(`${packRoot}/fixtures/agent-command-import.response.json`)
  const sent = request.jobs.map(job => job.homeJobId).sort()
  const answered = [...response.imported, ...response.skipped].map(job => job.homeJobId).sort()
  assert.deepEqual(answered, sent)
  assert.ok(request.jobs.some(job => 'unsupportedReason' in job) && request.jobs.some(job => 'schedule' in job))
  const rejected = contract.fixtures.filter(entry => entry.file.includes('agent-command-import') && entry.expect === 'reject')
  assert.equal(rejected.length, 9)
})

test('agent-routines 1.3 authoring generator has no drift', () => {
  assert.doesNotMatch(readFileSync('spec/agent-routines/author-pack-1-3.mjs', 'utf8'), /localeCompare/u)
  execFileSync(process.execPath, ['spec/agent-routines/author-pack-1-3.mjs', '--check'], { stdio: 'pipe' })
})
