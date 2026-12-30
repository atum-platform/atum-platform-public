// Deterministic author/checker for atum.company-workspace/1.6 (Team Space A1/A2).
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const targetDir = join(here, 'v1.6')
const baseDir = join(here, 'v1.5')
const check = process.argv.includes('--check')
const json = value => `${JSON.stringify(value, null, 2)}\n`
const cmp = (a, b) => a < b ? -1 : a > b ? 1 : 0
const digest = files => {
  const hash = createHash('sha256')
  for (const [name, body] of files) {
    const path = Buffer.from(name)
    const pathLength = Buffer.alloc(4)
    const bodyLength = Buffer.alloc(8)
    pathLength.writeUInt32BE(path.length)
    bodyLength.writeBigUInt64BE(BigInt(body.length))
    hash.update(pathLength).update(path).update(bodyLength).update(body)
  }
  return hash.digest('hex')
}
const ref = name => ({ ref: name })
const constant = value => ({ const: value })
const enumOf = values => ({ enum: values })
const integer = (min, max) => ({ type: 'integer', min, max })
const object = (required, optional) => ({ type: 'object', required, ...(optional ? { optional } : {}) })
const array = (items, min, max, unique = false) => ({ type: 'array', items, min, max, ...(unique ? { unique: true } : {}) })

const basePin = readFileSync(join(baseDir, 'PINNED-SHA256'), 'utf8').trim()
const base = JSON.parse(readFileSync(join(baseDir, 'contract.json'), 'utf8'))
if (base.version !== '1.5' || basePin !== digest(base.pack_files.map(file => [file, readFileSync(join(baseDir, file))])))
  throw new Error('company-workspace/1.5 base is not pinned')

const types = {
  uuid: { type: 'string', min: 36, max: 36, pattern: '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}' },
  generation: integer(1, 9007199254740991),
  epoch: integer(0, 9007199254740991),
  channel_name: { type: 'string', min: 1, max: 80 },
  company_name: { type: 'string', min: 1, max: 120 },
  topic: { type: 'string', min: 0, max: 250 },
  purpose: { type: 'string', min: 0, max: 500 },
  channel_state: enumOf(['provisioning', 'active', 'archived']),
  public_summary: object({
    id: ref('uuid'), companyId: ref('uuid'), displayName: ref('channel_name'),
    visibility: constant('public'), topic: ref('topic'), purpose: ref('purpose'),
    state: ref('channel_state'), memberCount: integer(0, 100), joined: { type: 'boolean' },
    channelGeneration: ref('generation'),
  }, { systemKey: constant('default') }),
  browse_response: object({ schemaVersion: constant(7), channels: array(ref('public_summary'), 0, 100, true) }),
  invitation_summary: object({
    id: ref('uuid'), companyId: ref('uuid'), companyDisplayName: ref('company_name'),
    role: enumOf(['admin', 'member']), expiresAt: ref('epoch'),
  }),
  invitation_directory: object({ schemaVersion: constant(7), invitations: array(ref('invitation_summary'), 0, 100, true) }),
}

const directions = {
  platform_to_native_v1_6: {
    from: 'Atum platform',
    to: 'authenticated native client',
    forbidden_fields: ['*principal*', 'userId', 'mxid', 'roomId', 'memberRef', 'targetHandle', 'inviter', 'authorityGeneration', '*token*', 'credential'],
  },
}
const messages = {
  'channel-browse.response': { direction: 'platform_to_native_v1_6', schema: ref('browse_response') },
  'invitation-self-directory.response': { direction: 'platform_to_native_v1_6', schema: ref('invitation_directory') },
}

const id = suffix => `16000000-0000-4000-8000-${suffix.toString(16).padStart(12, '0')}`
const companyId = id(1)
const channelId = id(2)
const invitationId = id(3)
const summary = {
  id: channelId, companyId, displayName: 'ops', visibility: 'public', topic: 'Operations',
  purpose: 'Coordinate launches', state: 'active', memberCount: 3, joined: false,
  channelGeneration: 4,
}
const invitation = {
  id: invitationId, companyId, companyDisplayName: 'Atum Labs', role: 'member', expiresAt: 1792890000,
}
const fixture = (message, expect, value, violation) => ({ message, expect, value, ...(violation ? { violation } : {}) })
const fixtures = {
  'fixtures/channel-browse.response.json': fixture('channel-browse.response', 'accept', { schemaVersion: 7, channels: [summary] }),
  'fixtures/channel-browse-empty.response.json': fixture('channel-browse.response', 'accept', { schemaVersion: 7, channels: [] }),
  'fixtures/channel-browse-empty-channel.response.json': fixture('channel-browse.response', 'accept', {
    schemaVersion: 7, channels: [{ ...summary, memberCount: 0 }],
  }),
  'fixtures/channel-browse-missing-generation.response.json': fixture('channel-browse.response', 'reject', { schemaVersion: 7, channels: [{ ...summary, channelGeneration: undefined }] }, 'missing'),
  'fixtures/channel-browse-zero-generation.response.json': fixture('channel-browse.response', 'reject', { schemaVersion: 7, channels: [{ ...summary, channelGeneration: 0 }] }, 'bound'),
  'fixtures/channel-browse-private.response.json': fixture('channel-browse.response', 'reject', { schemaVersion: 7, channels: [{ ...summary, visibility: 'private' }] }, 'const'),
  'fixtures/channel-browse-room-leak.response.json': fixture('channel-browse.response', 'reject', { schemaVersion: 7, channels: [{ ...summary, room: { state: 'ready', roomId: '!ops:matrix.atum.app' } }] }, 'unknown_field'),
  'fixtures/channel-browse-duplicate.response.json': fixture('channel-browse.response', 'reject', { schemaVersion: 7, channels: [summary, summary] }, 'unique'),
  'fixtures/invitation-self-directory.response.json': fixture('invitation-self-directory.response', 'accept', { schemaVersion: 7, invitations: [invitation] }),
  'fixtures/invitation-self-directory-empty.response.json': fixture('invitation-self-directory.response', 'accept', { schemaVersion: 7, invitations: [] }),
  'fixtures/invitation-self-directory-target-leak.response.json': fixture('invitation-self-directory.response', 'reject', { schemaVersion: 7, invitations: [{ ...invitation, targetHandle: 'other_person' }] }, 'forbidden_field'),
  'fixtures/invitation-self-directory-inviter-leak.response.json': fixture('invitation-self-directory.response', 'reject', { schemaVersion: 7, invitations: [{ ...invitation, inviter: { displayName: 'Owner' } }] }, 'forbidden_field'),
  'fixtures/invitation-self-directory-terminal-state.response.json': fixture('invitation-self-directory.response', 'reject', { schemaVersion: 7, invitations: [{ ...invitation, state: 'accepted' }] }, 'unknown_field'),
  'fixtures/invitation-self-directory-duplicate.response.json': fixture('invitation-self-directory.response', 'reject', { schemaVersion: 7, invitations: [invitation, invitation] }, 'unique'),
}

function pack() {
  const entries = Object.entries(fixtures).map(([file, item]) => ({
    file, message: item.message, expect: item.expect, ...(item.violation ? { violation: item.violation } : {}),
  })).sort((a, b) => cmp(a.file, b.file))
  const contract = {
    contract_id: 'atum.company-workspace', version: '1.6', status: 'frozen',
    pack_files: ['README.md', 'contract.json', ...entries.map(entry => entry.file)].sort(cmp),
    row: 'Team Space A1 joinable browse and A2 invitee directory',
    providers: ['Atum platform company and channel authority'], consumers: ['desktop', 'phone'],
    base: { contract: 'atum.company-workspace/1.5', path: 'spec/company-workspace/v1.5', kind: 'pack', sha256: basePin,
      rule: 'additive minor; only the A1/A2 reads use schemaVersion 7' },
    selection: { header: 'Atum-Company-Wire', value: '1.6', previous: ['1', '1.1', '1.2', '1.3', '1.4', '1.5'],
      unchanged_schema_versions: { '1.1': 2, '1.2': 3, '1.3': 4, '1.4': 5, '1.5': 6 },
      response_marker: { field: 'schemaVersion', v1_6: 7, scope: 'new A1/A2 reads only' } },
    browse: { addition: 'channelGeneration is required on every 1.6 public summary',
      join: 'the existing join expectedChannelGeneration is copied from this summary',
      old_wires: '1.4 and 1.5 retain schemaVersion 5 and their exact old public summary' },
    invitation_directory: { scope: 'authenticated caller pending unexpired attempts only',
      fields: ['id', 'companyId', 'companyDisplayName', 'role', 'expiresAt'],
      absent: ['target identity', 'inviter', 'state/history', 'company roster', 'authority generation', 'other invitees'],
      expiry: 'applied synchronously before projection',
      route: 'GET /api/matrix/v1/company-invitations' },
    security: { actor: 'resolved authenticated caller; never client input',
      rpc: 'SECURITY DEFINER, search_path pg_catalog and pg_temp, service-role Shell only',
      cache: 'no-store' },
    types, directions, messages, fixtures: entries,
  }
  const readme = readFileSync(join(here, 'readme-1.6.md'), 'utf8').replaceAll('{{BASE_PIN}}', basePin)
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

const files = pack()
const ordered = [...files.entries()].sort(([a], [b]) => cmp(a, b))
const expected = new Map([...ordered, ['PINNED-SHA256', Buffer.from(`${digest(ordered)}\n`)]])
let failed = false
for (const [file, body] of expected) {
  const path = join(targetDir, file)
  if (check) {
    if (!existsSync(path) || !readFileSync(path).equals(body)) {
      console.error(`drift: ${file}`)
      failed = true
    }
  } else {
    mkdirSync(dirname(path), { recursive: true })
    writeFileSync(path, body)
  }
}
for (const file of walk(targetDir)) {
  if (!expected.has(file)) {
    console.error(`unexpected file: ${file}`)
    failed = true
  }
}
if (failed) process.exitCode = 1
else console.log(`${check ? 'checked' : 'wrote'} atum.company-workspace/1.6 sha256=${expected.get('PINNED-SHA256').toString().trim()}`)
