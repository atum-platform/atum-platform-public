// Deterministic author/checker for atum.company-bot-profile/1.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const targetDir = join(here, 'v1')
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

const uuid = { type: 'string', pattern: '^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$' }
const revision = { type: 'integer', min: 1, max: 9007199254740991 }
const mxc = { type: 'string', max: 1024, pattern: '^mxc://[A-Za-z0-9._-]{1,253}(?::[0-9]{1,5})?/[A-Za-z0-9_-]{1,255}$' }
const botHandle = { type: 'string', min: 5, max: 32, pattern: '^[a-z][a-z0-9_]{0,27}_bot$' }
const botHandleInput = { type: 'string', min: 5, max: 33, pattern: '^@?[A-Za-z][A-Za-z0-9_]{0,27}_[Bb][Oo][Tt]$' }

const types = {
  uuid,
  revision,
  mxc,
  bot_handle: botHandle,
  bot_handle_input: botHandleInput,
  skill_ref: object({
    name: { type: 'string', min: 1, max: 200 },
    sha256: { type: 'string', pattern: '^[0-9a-f]{64}$' },
  }),
  reasoning_disabled: object({ enabled: constant(false), effort: { type: 'null' } }),
  reasoning_enabled: object({
    enabled: constant(true),
    effort: { enum: ['minimal', 'low', 'medium', 'high', 'xhigh', 'max'] },
  }),
  assistant_definition: object({
    schema_version: constant(1),
    soul: { type: 'string', max: 65536 },
    model_alias: { enum: ['openai/gpt-6-luna', 'binh-minh', 'nguyet-thuc', 'nhat-thuc'] },
    reasoning: { anyOf: [{ type: 'null' }, ref('reasoning_disabled'), ref('reasoning_enabled')] },
    skills: { type: 'array', max: 512, items: ref('skill_ref') },
  }),
  profile_view_owner: object({
    schemaVersion: constant(1),
    companyId: ref('uuid'),
    displayName: { type: 'string', min: 1, max: 128 },
    customDisplayName: nullable({ type: 'string', min: 1, max: 128 }),
    isNamed: { type: 'boolean' },
    handle: nullable(ref('bot_handle')),
    handleState: { enum: ['assigned', 'pending', 'unset'] },
    avatarMxc: nullable(ref('mxc')),
    modelAlias: { type: 'string', min: 1, max: 128 },
    profileRevision: ref('revision'),
    definitionRevision: ref('revision'),
    canEdit: constant(true),
    enabled: { type: 'boolean' },
    agentState: { enum: ['not_provisioned', 'preparing', 'ready', 'paused', 'attention'] },
    agentUserId: nullable({ type: 'string', min: 4, max: 512 }),
    definition: ref('assistant_definition'),
  }),
  profile_view_member: object({
    schemaVersion: constant(1),
    companyId: ref('uuid'),
    displayName: { type: 'string', min: 1, max: 128 },
    customDisplayName: nullable({ type: 'string', min: 1, max: 128 }),
    isNamed: { type: 'boolean' },
    handle: nullable(ref('bot_handle')),
    handleState: { enum: ['assigned', 'pending', 'unset'] },
    avatarMxc: nullable(ref('mxc')),
    modelAlias: { type: 'string', min: 1, max: 128 },
    profileRevision: ref('revision'),
    definitionRevision: ref('revision'),
    canEdit: constant(false),
    enabled: { type: 'boolean' },
    agentState: { enum: ['not_provisioned', 'preparing', 'ready', 'paused', 'attention'] },
    agentUserId: nullable({ type: 'string', min: 4, max: 512 }),
  }),
  profile_view: { anyOf: [ref('profile_view_owner'), ref('profile_view_member')] },
  profile_write_request: object({
    schemaVersion: constant(1),
    requestId: ref('uuid'),
    expectedProfileRevision: ref('revision'),
  }, {
    expectedDefinitionRevision: ref('revision'),
    displayName: { type: 'string', min: 1, max: 40 },
    avatarMxc: nullable(ref('mxc')),
    definition: ref('assistant_definition'),
  }),
  handle_write_request: object({
    schemaVersion: constant(1),
    requestId: ref('uuid'),
    handle: ref('bot_handle_input'),
  }),
  handle_write_response: object({
    schemaVersion: constant(1),
    handle: ref('bot_handle'),
    state: { enum: ['assigned', 'held_unassigned'] },
    principal: nullable(ref('uuid')),
    generation: { type: 'integer', min: 0, max: 9007199254740991 },
    previous: nullable(ref('bot_handle')),
    profileRevision: ref('revision'),
    replayed: { type: 'boolean' },
  }),
  handle_check_response: object({
    schemaVersion: constant(1),
    handle: nullable({ type: 'string', min: 1, max: 32 }),
    available: { type: 'boolean' },
    code: nullable({ enum: ['alias_invalid', 'alias_bot_suffix_required', 'alias_reserved', 'alias_unavailable'] }),
  }),
  definition_read_request: object({
    schemaVersion: constant(1),
  }, {
    includeBody: { type: 'boolean' },
  }),
  definition_head_response: object({
    schemaVersion: constant(1),
    companyId: ref('uuid'),
    companyName: { type: 'string', min: 1, max: 120 },
    displayName: { type: 'string', min: 1, max: 128 },
    profileRevision: ref('revision'),
    definitionRevision: ref('revision'),
    enabled: { type: 'boolean' },
  }),
  definition_body_response: object({
    schemaVersion: constant(1),
    companyId: ref('uuid'),
    companyName: { type: 'string', min: 1, max: 120 },
    displayName: { type: 'string', min: 1, max: 128 },
    profileRevision: ref('revision'),
    definitionRevision: ref('revision'),
    enabled: { type: 'boolean' },
    definition: ref('assistant_definition'),
  }),
  definition_read_response: { anyOf: [ref('definition_head_response'), ref('definition_body_response')] },
  reconcile_request: object({
    schemaVersion: constant(1),
    companyId: ref('uuid'),
  }),
  reconcile_response: object({
    schemaVersion: constant(1),
    companyId: ref('uuid'),
    profileRevision: ref('revision'),
    reconciledProfileRevision: { type: 'integer', min: 0, max: 9007199254740991 },
    applied: { type: 'boolean' },
    targetsUpdated: { type: 'integer', min: 0, max: 10000 },
    handle: nullable(ref('bot_handle')),
  }),
  error_response: object({
    schemaVersion: constant(1),
    error: object({
      code: {
        enum: [
          'invalid', 'denied', 'not_found', 'conflict', 'revision_conflict',
          'name_reserved', 'unavailable', 'handle_unavailable', 'handle_reserved',
          'rename_too_soon',
        ],
      },
    }, {
      retryAfterSeconds: { type: 'integer', min: 1, max: 2678400 },
    }),
  }),
}

const directions = {
  native_to_platform: {
    from: 'authenticated native client',
    to: 'Atum platform company bot profile authority',
    forbidden_fields: ['actor', 'ownerPrincipal', 'companyPrincipal', 'masUser', 'accessToken'],
  },
  platform_to_native: {
    from: 'Atum platform company bot profile authority',
    to: 'authenticated native client',
    forbidden_fields: ['*token*', '*secret*', '*credential*', 'masUser'],
  },
  controller_to_platform: {
    from: 'authenticated cloud controller',
    to: 'Atum platform company bot profile authority',
    forbidden_fields: ['actor', 'masUser', 'accessToken'],
  },
  platform_to_controller: {
    from: 'Atum platform company bot profile authority',
    to: 'authenticated cloud controller',
    forbidden_fields: ['*token*', '*secret*', '*credential*'],
  },
}

const messages = {
  'profile.view.response': { direction: 'platform_to_native', schema: ref('profile_view') },
  'profile.write.request': { direction: 'native_to_platform', schema: ref('profile_write_request') },
  'handle.write.request': { direction: 'native_to_platform', schema: ref('handle_write_request') },
  'handle.write.response': { direction: 'platform_to_native', schema: ref('handle_write_response') },
  'handle.check.response': { direction: 'platform_to_native', schema: ref('handle_check_response') },
  'definition.read.request': { direction: 'controller_to_platform', schema: ref('definition_read_request') },
  'definition.read.response': { direction: 'platform_to_controller', schema: ref('definition_read_response') },
  'reconcile.request': { direction: 'controller_to_platform', schema: ref('reconcile_request') },
  'reconcile.response': { direction: 'platform_to_controller', schema: ref('reconcile_response') },
  'error.response': { direction: 'platform_to_native', schema: ref('error_response') },
}

const COMPANY = 'd6e07954-be2e-42d0-bcda-7b9efe7e02ce'
const REQ = '11111111-1111-4111-8111-111111111111'
const AGENT = '22222222-2222-4222-8222-222222222222'
const DEF = {
  schema_version: 1,
  soul: 'Speak concisely in Vietnamese and prioritize Skinexa operations.',
  model_alias: 'openai/gpt-6-luna',
  reasoning: null,
  skills: [],
}

const fixtures = {
  'fixtures/profile-view-owner.response.json': ['profile.view.response', 'accept', {
    schemaVersion: 1,
    companyId: COMPANY,
    displayName: 'Evelyn',
    customDisplayName: 'Evelyn',
    isNamed: true,
    handle: 'evelyn_bot',
    handleState: 'assigned',
    avatarMxc: 'mxc://atumplatform.com/EvelynPortrait01',
    modelAlias: 'openai/gpt-6-luna',
    profileRevision: 3,
    definitionRevision: 2,
    canEdit: true,
    enabled: true,
    agentState: 'ready',
    agentUserId: '@agent-0123456789abcdef0123:atumplatform.com',
    definition: DEF,
  }],
  'fixtures/profile-view-member.response.json': ['profile.view.response', 'accept', {
    schemaVersion: 1,
    companyId: COMPANY,
    displayName: 'Trợ lý SKINEXA',
    customDisplayName: null,
    isNamed: false,
    handle: null,
    handleState: 'unset',
    avatarMxc: null,
    modelAlias: 'openai/gpt-6-luna',
    profileRevision: 1,
    definitionRevision: 1,
    canEdit: false,
    enabled: true,
    agentState: 'not_provisioned',
    agentUserId: null,
  }],
  'fixtures/profile-view-member-leaks-definition.reject.json': ['profile.view.response', 'reject', {
    schemaVersion: 1,
    companyId: COMPANY,
    displayName: 'Evelyn',
    customDisplayName: 'Evelyn',
    isNamed: true,
    handle: 'evelyn_bot',
    handleState: 'assigned',
    avatarMxc: null,
    modelAlias: 'openai/gpt-6-luna',
    profileRevision: 2,
    definitionRevision: 2,
    canEdit: false,
    enabled: true,
    agentState: 'ready',
    agentUserId: '@agent-0123456789abcdef0123:atumplatform.com',
    definition: DEF,
  }, 'variant'],
  'fixtures/profile-write.request.json': ['profile.write.request', 'accept', {
    schemaVersion: 1,
    requestId: REQ,
    expectedProfileRevision: 1,
    displayName: 'Evelyn',
    avatarMxc: 'mxc://atumplatform.com/EvelynPortrait01',
    definition: DEF,
  }],
  'fixtures/profile-write-https-avatar.reject.json': ['profile.write.request', 'reject', {
    schemaVersion: 1,
    requestId: REQ,
    expectedProfileRevision: 1,
    avatarMxc: 'https://storage.example/avatar.png',
  }, 'variant'],
  'fixtures/profile-write-actor-spoof.reject.json': ['profile.write.request', 'reject', {
    schemaVersion: 1,
    requestId: REQ,
    expectedProfileRevision: 1,
    displayName: 'Evelyn',
    actor: AGENT,
  }, 'forbidden_field'],
  'fixtures/handle-write.request.json': ['handle.write.request', 'accept', {
    schemaVersion: 1,
    requestId: REQ,
    handle: '@evelyn_bot',
  }],
  'fixtures/handle-write-missing-bot-suffix.reject.json': ['handle.write.request', 'reject', {
    schemaVersion: 1,
    requestId: REQ,
    handle: 'evelyn',
  }, 'pattern'],
  'fixtures/handle-write-assigned.response.json': ['handle.write.response', 'accept', {
    schemaVersion: 1,
    handle: 'evelyn_bot',
    state: 'assigned',
    principal: AGENT,
    generation: 1,
    previous: null,
    profileRevision: 2,
    replayed: false,
  }],
  'fixtures/handle-write-pending.response.json': ['handle.write.response', 'accept', {
    schemaVersion: 1,
    handle: 'evelyn_bot',
    state: 'held_unassigned',
    principal: null,
    generation: 0,
    previous: null,
    profileRevision: 2,
    replayed: false,
  }],
  'fixtures/handle-check.response.json': ['handle.check.response', 'accept', {
    schemaVersion: 1,
    handle: 'evelyn_bot',
    available: true,
    code: null,
  }],
  'fixtures/definition-read-head.request.json': ['definition.read.request', 'accept', {
    schemaVersion: 1,
    includeBody: false,
  }],
  'fixtures/definition-read-head.response.json': ['definition.read.response', 'accept', {
    schemaVersion: 1,
    companyId: COMPANY,
    companyName: 'SKINEXA',
    displayName: 'Evelyn',
    profileRevision: 3,
    definitionRevision: 2,
    enabled: true,
  }],
  'fixtures/definition-read-body.response.json': ['definition.read.response', 'accept', {
    schemaVersion: 1,
    companyId: COMPANY,
    companyName: 'SKINEXA',
    displayName: 'Evelyn',
    profileRevision: 3,
    definitionRevision: 2,
    enabled: true,
    definition: DEF,
  }],
  'fixtures/reconcile.request.json': ['reconcile.request', 'accept', {
    schemaVersion: 1,
    companyId: COMPANY,
  }],
  'fixtures/reconcile.response.json': ['reconcile.response', 'accept', {
    schemaVersion: 1,
    companyId: COMPANY,
    profileRevision: 3,
    reconciledProfileRevision: 3,
    applied: true,
    targetsUpdated: 3,
    handle: 'evelyn_bot',
  }],
  'fixtures/error-rename-too-soon.response.json': ['error.response', 'accept', {
    schemaVersion: 1,
    error: { code: 'rename_too_soon', retryAfterSeconds: 2592000 },
  }],
}

function pack() {
  const entries = Object.entries(fixtures).map(([file, [message, expect, , violation]]) => ({
    file, message, expect, ...(violation ? { violation } : {}),
  })).sort((a, b) => cmp(a.file, b.file))
  const contract = {
    contract_id: 'atum.company-bot-profile',
    version: '1',
    status: 'frozen',
    migration: '0648_company_bot_profile.sql',
    pack_files: ['README.md', 'contract.json', ...entries.map(entry => entry.file)].sort(cmp),
    providers: ['Atum platform company bot profile authority'],
    consumers: ['desktop', 'phone', 'cloud-controller'],
    types,
    directions,
    messages,
    fixtures: entries,
  }
  const readme = readFileSync(join(here, 'readme-1.0.md'), 'utf8')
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
else console.log(`${check ? 'checked' : 'wrote'} atum.company-bot-profile/1 sha256=${expected.get('PINNED-SHA256').toString().trim()}`)
