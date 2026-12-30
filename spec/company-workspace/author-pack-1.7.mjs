// Deterministic author/checker for atum.company-workspace/1.7.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const targetDir = join(here, 'v1.7')
const baseDir = join(here, 'v1.6')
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
const integer = (min, max) => ({ type: 'integer', min, max })
const object = required => ({ type: 'object', required })

const basePin = readFileSync(join(baseDir, 'PINNED-SHA256'), 'utf8').trim()
const base = JSON.parse(readFileSync(join(baseDir, 'contract.json'), 'utf8'))
if (base.version !== '1.6' || basePin !== digest(base.pack_files.map(file => [file, readFileSync(join(baseDir, file))])))
  throw new Error('company-workspace/1.6 base is not pinned')

const types = {
  uuid: { type: 'string', min: 36, max: 36, pattern: '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}' },
  generation: integer(1, 9007199254740991),
  avatar_uri: { type: 'string', min: 9, max: 518, pattern: 'mxc://[A-Za-z0-9._-]{1,255}/[A-Za-z0-9_-]{1,255}' },
  set_avatar_request: object({ requestId: ref('uuid'), operation: constant('set_avatar'), avatarUri: ref('avatar_uri') }),
  set_avatar_response: object({ schemaVersion: constant(8), operation: constant('set_avatar'), companyId: ref('uuid'),
    avatarUri: ref('avatar_uri'), avatarRevision: ref('generation'), replayed: { type: 'boolean' } }),
}
const directions = {
  native_to_platform_v1_7: { from: 'authenticated native client', to: 'Atum platform',
    forbidden_fields: ['actor', '*principal*', 'userId', 'roomId', 'manager*', 'credential', 'bytes', 'http*', '*Revision'] },
  platform_to_native_v1_7: { from: 'Atum platform', to: 'authenticated native client',
    forbidden_fields: ['actor', '*principal*', 'userId', 'roomId', 'manager*', 'credential', 'audit*'] },
}
const messages = {
  'set-avatar.request': { direction: 'native_to_platform_v1_7', schema: ref('set_avatar_request') },
  'set-avatar.response': { direction: 'platform_to_native_v1_7', schema: ref('set_avatar_response') },
}
const id = suffix => `17000000-0000-4000-8000-${suffix.toString(16).padStart(12, '0')}`
const requestId = id(2), companyId = id(1), avatarUri = 'mxc://matrix.atum.app/company-logo'
const request = { requestId, operation: 'set_avatar', avatarUri }
const response = { schemaVersion: 8, operation: 'set_avatar', companyId, avatarUri, avatarRevision: 2, replayed: false }
const fixture = (message, expect, value, violation) => ({ message, expect, value, ...(violation ? { violation } : {}) })
const fixtures = {
  'fixtures/set-avatar.request.json': fixture('set-avatar.request', 'accept', request),
  'fixtures/set-avatar.response.json': fixture('set-avatar.response', 'accept', response),
  'fixtures/set-avatar-replay.response.json': fixture('set-avatar.response', 'accept', { ...response, replayed: true }),
  'fixtures/set-avatar-http.request.json': fixture('set-avatar.request', 'reject', { ...request, avatarUri: 'https://cdn.atum.app/logo.png' }, 'pattern'),
  'fixtures/set-avatar-actor.request.json': fixture('set-avatar.request', 'reject', { ...request, actor: id(3) }, 'forbidden_field'),
  'fixtures/set-avatar-bytes.request.json': fixture('set-avatar.request', 'reject', { ...request, bytes: 'iVBORw0KGgo=' }, 'forbidden_field'),
  'fixtures/set-avatar-zero-revision.response.json': fixture('set-avatar.response', 'reject', { ...response, avatarRevision: 0 }, 'bound'),
  'fixtures/set-avatar-room-leak.response.json': fixture('set-avatar.response', 'reject', { ...response, roomId: '!default:matrix.atum.app' }, 'forbidden_field'),
}

function pack() {
  const entries = Object.entries(fixtures).map(([file, item]) => ({ file, message: item.message, expect: item.expect,
    ...(item.violation ? { violation: item.violation } : {}) })).sort((a, b) => cmp(a.file, b.file))
  const contract = {
    contract_id: 'atum.company-workspace', version: '1.7', status: 'frozen',
    pack_files: ['README.md', 'contract.json', ...entries.map(entry => entry.file)].sort(cmp),
    row: 'owner/admin idempotent company avatar mutation', providers: ['Atum platform company authority'],
    consumers: ['desktop', 'phone'],
    base: { contract: 'atum.company-workspace/1.6', path: 'spec/company-workspace/v1.6', kind: 'pack', sha256: basePin,
      rule: 'additive minor; only set_avatar uses schemaVersion 8' },
    selection: { header: 'Atum-Company-Wire', value: '1.7', previous: ['1', '1.1', '1.2', '1.3', '1.4', '1.5', '1.6'],
      response_marker: { field: 'schemaVersion', v1_7: 8, scope: 'set_avatar only' } },
    mutation: { operation: 'set_avatar', route: 'POST /api/matrix/v1/companies/{companyId}/set-avatar',
      authorization: ['owner', 'admin'], input: 'user-session uploaded MXC URI', replay: 'exact actor/request/input result',
      same_uri: 'no revision advance; request and audit receipts remain durable' },
    manager: { source: 'durable company avatar URI and revision', target: 'company channel m.room.avatar state',
      minimum: 'protected default channel (#chung in Vietnamese)', conversations: 'do not inherit company identity',
      matrix_space: 'not present in the current architecture; no m.space lifecycle is created by this contract' },
    security: { actor: 'resolved authenticated caller; never client input',
      rpc: 'SECURITY DEFINER, search_path pg_catalog and pg_temp, service-role Shell only', cache: 'no-store' },
    types, directions, messages, fixtures: entries,
  }
  const readme = readFileSync(join(here, 'readme-1.7.md'), 'utf8').replaceAll('{{BASE_PIN}}', basePin)
  const files = new Map([['README.md', Buffer.from(readme)], ['contract.json', Buffer.from(json(contract))]])
  for (const [file, item] of Object.entries(fixtures)) files.set(file, Buffer.from(json(item.value)))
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
else console.log(`${check ? 'checked' : 'wrote'} atum.company-workspace/1.7 sha256=${expected.get('PINNED-SHA256').toString().trim()}`)
