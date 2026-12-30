// Deterministic author/checker for atum.company-workspace/1.12.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const targetDir = join(here, 'v1.12')
const baseDir = join(here, 'v1.11')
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
const object = (required, optional = {}) => ({ type: 'object', required, optional })
const nullable = inner => ({ anyOf: [inner, { type: 'null' }] })

const basePin = readFileSync(join(baseDir, 'PINNED-SHA256'), 'utf8').trim()
const base = JSON.parse(readFileSync(join(baseDir, 'contract.json'), 'utf8'))
if (base.version !== '1.11' || basePin !== digest(base.pack_files.map(file => [file, readFileSync(join(baseDir, file))])))
  throw new Error('company-workspace/1.11 base is not pinned')

const uuid = { type: 'string', pattern: '^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$' }
const mxc = { type: 'string', max: 1024, pattern: '^mxc://[A-Za-z0-9._-]{1,253}(?::[0-9]{1,5})?/[A-Za-z0-9_-]{1,255}$' }
const botHandle = { type: 'string', min: 5, max: 32, pattern: '^[a-z][a-z0-9_]{0,27}_bot$' }
const botHandleInput = { type: 'string', min: 5, max: 33, pattern: '^@?[A-Za-z][A-Za-z0-9_]{0,27}_[Bb][Oo][Tt]$' }

const types = {
  uuid,
  mxc,
  bot_handle: botHandle,
  bot_handle_input: botHandleInput,
  bot_create_input: object({}, {
    displayName: { type: 'string', min: 1, max: 40 },
    handle: ref('bot_handle_input'),
    avatarMxc: nullable(ref('mxc')),
  }),
  create_request: object({
    requestId: ref('uuid'),
    displayName: { type: 'string', min: 1, max: 120 },
  }, {
    bot: ref('bot_create_input'),
  }),
  company_summary: object({
    id: ref('uuid'),
    displayName: { type: 'string', min: 1, max: 120 },
    role: { enum: ['admin', 'member'] },
    authorityGeneration: { type: 'integer', min: 1, max: 9007199254740991 },
  }),
  member_11: object({
    memberRef: { type: 'string', min: 1, max: 128 },
    role: { enum: ['admin', 'member'] },
    state: { enum: ['invited', 'active', 'revoking'] },
    self: { type: 'boolean' },
    handle: nullable({ type: 'string', min: 1, max: 32 }),
    displayName: nullable({ type: 'string', min: 1, max: 120 }),
  }, {
    avatarUri: ref('mxc'),
  }),
  project_11: object({
    id: ref('uuid'),
    displayName: { type: 'string', min: 1, max: 120 },
    memberRefs: { type: 'array', max: 100, items: { type: 'string', min: 1, max: 128 } },
    collaboration: constant('not_provisioned'),
  }),
  bot_create_result: object({
    displayName: { type: 'string', min: 1, max: 128 },
    isNamed: { type: 'boolean' },
    handle: nullable(ref('bot_handle')),
    handleStatus: { enum: ['pending', 'unavailable', 'unset'] },
    avatarMxc: nullable(ref('mxc')),
    profileRevision: { type: 'integer', min: 1, max: 9007199254740991 },
  }),
  create_response: object({
    schemaVersion: constant(2),
    company: ref('company_summary'),
    members: { type: 'array', min: 1, max: 100, items: ref('member_11') },
    projects: { type: 'array', max: 100, items: ref('project_11') },
    defaultChannelId: nullable(ref('uuid')),
    bot: ref('bot_create_result'),
  }),
}

const directions = {
  native_to_platform_v1_12: {
    from: 'authenticated native client',
    to: 'Atum platform company authority',
    forbidden_fields: ['actor', 'ownerPrincipal', 'companyPrincipal'],
  },
  platform_to_native_v1_12: {
    from: 'Atum platform company authority',
    to: 'authenticated native client',
    forbidden_fields: ['*principal*', '*token*', '*secret*'],
  },
}

const messages = {
  'create.request': { direction: 'native_to_platform_v1_12', schema: ref('create_request') },
  'create.response': { direction: 'platform_to_native_v1_12', schema: ref('create_response') },
}

const COMPANY = 'd6e07954-be2e-42d0-bcda-7b9efe7e02ce'
const REQ = '11111111-1111-4111-8111-111111111111'
const CHANNEL = '33333333-3333-4333-8333-333333333333'
const MEMBER_REF = 'A'.repeat(43)

const baseResponse = {
  schemaVersion: 2,
  company: { id: COMPANY, displayName: 'SKINEXA', role: 'admin', authorityGeneration: 1 },
  members: [{ memberRef: MEMBER_REF, role: 'admin', state: 'active', self: true, handle: 'minh', displayName: 'Minh' }],
  projects: [],
  defaultChannelId: CHANNEL,
}

const fixtures = {
  'fixtures/create-with-bot.request.json': ['create.request', 'accept', {
    requestId: REQ,
    displayName: 'SKINEXA',
    bot: {
      displayName: 'Evelyn',
      handle: '@evelyn_bot',
      avatarMxc: 'mxc://atumplatform.com/EvelynPortrait01',
    },
  }],
  'fixtures/create-without-bot.request.json': ['create.request', 'accept', {
    requestId: REQ,
    displayName: 'SKINEXA',
  }],
  'fixtures/create-https-avatar.reject.json': ['create.request', 'reject', {
    requestId: REQ,
    displayName: 'SKINEXA',
    bot: { avatarMxc: 'https://evil.test/bot.png' },
  }, 'variant'],
  'fixtures/create-bad-handle.reject.json': ['create.request', 'reject', {
    requestId: REQ,
    displayName: 'SKINEXA',
    bot: { handle: 'evelyn' },
  }, 'pattern'],
  'fixtures/create-with-bot.response.json': ['create.response', 'accept', {
    ...baseResponse,
    bot: {
      displayName: 'Evelyn',
      isNamed: true,
      handle: 'evelyn_bot',
      handleStatus: 'pending',
      avatarMxc: 'mxc://atumplatform.com/EvelynPortrait01',
      profileRevision: 1,
    },
  }],
  'fixtures/create-handle-unavailable.response.json': ['create.response', 'accept', {
    ...baseResponse,
    bot: {
      displayName: 'Evelyn',
      isNamed: true,
      handle: null,
      handleStatus: 'unavailable',
      avatarMxc: null,
      profileRevision: 1,
    },
  }],
  'fixtures/create-default-bot.response.json': ['create.response', 'accept', {
    ...baseResponse,
    bot: {
      displayName: 'SKINEXA Assistant',
      isNamed: false,
      handle: null,
      handleStatus: 'unset',
      avatarMxc: null,
      profileRevision: 1,
    },
  }],
  'fixtures/create-invalid-handle-status.reject.json': ['create.response', 'reject', {
    ...baseResponse,
    bot: {
      displayName: 'Evelyn',
      isNamed: true,
      handle: null,
      handleStatus: 'reserved',
      avatarMxc: null,
      profileRevision: 1,
    },
  }, 'enum'],
}

function pack() {
  const entries = Object.entries(fixtures).map(([file, [message, expect, , violation]]) => ({
    file, message, expect, ...(violation ? { violation } : {}),
  })).sort((a, b) => cmp(a.file, b.file))
  const contract = {
    contract_id: 'atum.company-workspace',
    version: '1.12',
    status: 'frozen',
    pack_files: ['README.md', 'contract.json', ...entries.map(entry => entry.file)].sort(cmp),
    row: 'create company workspace with optional canonical bot identity',
    providers: ['Atum platform company authority'],
    consumers: ['desktop', 'phone'],
    base: {
      contract: 'atum.company-workspace/1.11',
      path: 'spec/company-workspace/v1.11',
      kind: 'pack',
      sha256: basePin,
      rule: 'additive minor; extends POST /api/matrix/v1/companies create request/response with optional bot identity',
    },
    selection: {
      header: 'Atum-Company-Wire',
      value: '1.12',
      route: 'POST /api/matrix/v1/companies',
      previous: ['1', '1.1', '1.2', '1.3', '1.4', '1.5', '1.6', '1.7', '1.8', '1.9', '1.10', '1.11'],
    },
    compatibility: {
      predecessor_1_1: 'unchanged create request and response bytes',
      non_create_routes: '1.12 refused before RPC',
    },
    types,
    directions,
    messages,
    fixtures: entries,
  }
  const readme = readFileSync(join(here, 'readme-1.12.md'), 'utf8').replaceAll('{{BASE_PIN}}', basePin)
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
else console.log(`${check ? 'checked' : 'wrote'} atum.company-workspace/1.12 sha256=${expected.get('PINNED-SHA256').toString().trim()}`)
