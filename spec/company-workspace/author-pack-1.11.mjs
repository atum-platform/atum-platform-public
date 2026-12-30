// Deterministic author/checker for atum.company-workspace/1.11.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const targetDir = join(here, 'v1.11')
const baseDir = join(here, 'v1.10')
const check = process.argv.includes('--check')
const json = value => `${JSON.stringify(value, null, 2)}\n`
const cmp = (a, b) => a < b ? -1 : a > b ? 1 : 0
const digest = files => {
  const hash = createHash('sha256')
  for (const [name, body] of files) {
    const path = Buffer.from(name), pathLength = Buffer.alloc(4), bodyLength = Buffer.alloc(8)
    pathLength.writeUInt32BE(path.length); bodyLength.writeBigUInt64BE(BigInt(body.length))
    hash.update(pathLength).update(path).update(bodyLength).update(body)
  }
  return hash.digest('hex')
}
const ref = name => ({ ref: name })
const constant = value => ({ const: value })
const object = required => ({ type: 'object', required })

const basePin = readFileSync(join(baseDir, 'PINNED-SHA256'), 'utf8').trim()
const base = JSON.parse(readFileSync(join(baseDir, 'contract.json'), 'utf8'))
if (base.version !== '1.10' || basePin !== digest(base.pack_files.map(file => [file, readFileSync(join(baseDir, file))])))
  throw new Error('company-workspace/1.10 base is not pinned')

const types = {
  error_plain: object({ error: { enum: ['matrix_400', 'matrix_401', 'matrix_403', 'matrix_404', 'matrix_409', 'matrix_429', 'matrix_503'] } }),
  leave_refusal_reason: { enum: ['last_admin', 'company_wallet_not_empty'] },
  error_named: object({ error: constant('matrix_409'), details: object({ reason: ref('leave_refusal_reason') }) }),
  leave_error: { anyOf: [ref('error_plain'), ref('error_named')] },
}
const directions = {
  platform_to_native_v1_11: {
    from: 'Atum platform',
    to: 'authenticated native client',
    forbidden_fields: ['*principal*', '*token*', '*balance*', '*hold*', '*amount*'],
  },
}
const messages = {
  'leave.error.response': { direction: 'platform_to_native_v1_11', schema: ref('leave_error') },
}
const fixtures = {
  'fixtures/error-wallet-not-empty.response.json': ['leave.error.response', 'accept', {
    error: 'matrix_409', details: { reason: 'company_wallet_not_empty' },
  }],
  'fixtures/error-last-admin.response.json': ['leave.error.response', 'accept', {
    error: 'matrix_409', details: { reason: 'last_admin' },
  }],
  'fixtures/error-plain-conflict.response.json': ['leave.error.response', 'accept', { error: 'matrix_409' }],
  'fixtures/error-unknown-reason.response.json': ['leave.error.response', 'reject', {
    error: 'matrix_409', details: { reason: 'wallet_not_empty' },
  }, 'variant'],
  'fixtures/error-wrong-status.response.json': ['leave.error.response', 'reject', {
    error: 'matrix_403', details: { reason: 'company_wallet_not_empty' },
  }, 'variant'],
}

function pack() {
  const entries = Object.entries(fixtures).map(([file, [message, expect, , violation]]) => ({
    file, message, expect, ...(violation ? { violation } : {}),
  })).sort((a, b) => cmp(a.file, b.file))
  const contract = {
    contract_id: 'atum.company-workspace', version: '1.11', status: 'frozen',
    pack_files: ['README.md', 'contract.json', ...entries.map(entry => entry.file)].sort(cmp),
    row: 'name the funded-wallet refusal on the company leave route',
    providers: ['Atum platform company authority'], consumers: ['desktop', 'phone'],
    base: { contract: 'atum.company-workspace/1.10', path: 'spec/company-workspace/v1.10', kind: 'pack', sha256: basePin,
      rule: 'additive minor; only the leave error family is reselected; successful leave bytes stay on schemaVersion 2' },
    selection: { header: 'Atum-Company-Wire', value: '1.11', route: 'POST /api/matrix/v1/companies/{companyId}/leave',
      previous: ['1', '1.1', '1.2', '1.3', '1.4', '1.5', '1.6', '1.7', '1.8', '1.9', '1.10'],
      success: 'unchanged atum.company-workspace/1.1 leave.response (schemaVersion 2)' },
    compatibility: { predecessor_1_1: 'plain matrix_409', named_existing: 'last_admin unchanged',
      other_refusals: 'unchanged', non_leave_routes: '1.11 refused before RPC' },
    types, directions, messages, fixtures: entries,
  }
  const readme = readFileSync(join(here, 'readme-1.11.md'), 'utf8').replaceAll('{{BASE_PIN}}', basePin)
  const files = new Map([['README.md', Buffer.from(readme)], ['contract.json', Buffer.from(json(contract))]])
  for (const [file, [, , value]] of Object.entries(fixtures)) files.set(file, Buffer.from(json(value)))
  return files
}

function walk(dir) {
  if (!existsSync(dir)) return []
  return readdirSync(dir, { withFileTypes: true }).flatMap(entry => {
    const path = join(dir, entry.name)
    return entry.isDirectory() ? walk(path) : [relative(targetDir, path).split('\\').join('/')]
  })
}

const files = pack(), ordered = [...files.entries()].sort(([a], [b]) => cmp(a, b))
const expected = new Map([...ordered, ['PINNED-SHA256', Buffer.from(`${digest(ordered)}\n`)]])
let failed = false
for (const [file, body] of expected) {
  const path = join(targetDir, file)
  if (check) {
    if (!existsSync(path) || !readFileSync(path).equals(body)) { console.error(`drift: ${file}`); failed = true }
  } else { mkdirSync(dirname(path), { recursive: true }); writeFileSync(path, body) }
}
for (const file of walk(targetDir)) if (!expected.has(file)) { console.error(`unexpected file: ${file}`); failed = true }
if (failed) process.exitCode = 1
else console.log(`${check ? 'checked' : 'wrote'} atum.company-workspace/1.11 sha256=${expected.get('PINNED-SHA256').toString().trim()}`)
