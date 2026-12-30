// Deterministic author/checker for atum.company-workspace/1.10.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const targetDir = join(here, 'v1.10')
const baseDir = join(here, 'v1.9')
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
const nullable = name => ({ anyOf: [ref(name), { type: 'null' }] })
const object = (required, optional) => ({ type: 'object', required, ...(optional ? { optional } : {}) })
const array = (name, min, max) => ({ type: 'array', items: ref(name), min, max, unique: true })

const basePin = readFileSync(join(baseDir, 'PINNED-SHA256'), 'utf8').trim()
const base = JSON.parse(readFileSync(join(baseDir, 'contract.json'), 'utf8'))
if (base.version !== '1.9' || basePin !== digest(base.pack_files.map(file => [file, readFileSync(join(baseDir, file))])))
  throw new Error('company-workspace/1.9 base is not pinned')
// The invitation family's shared shapes are 1.3's, verbatim.
const v13 = JSON.parse(readFileSync(join(here, 'v1.3', 'contract.json'), 'utf8'))
if (v13.version !== '1.3') throw new Error('company-workspace/1.3 pack missing')
const inherited = Object.fromEntries(['uuid', 'member_ref', 'handle', 'text120', 'epoch', 'generation', 'role',
  'assignable_role', 'member_state', 'invitation_state', 'inviter', 'policy', 'member']
  .map(name => [name, v13.types[name]]))

const types = {
  ...inherited,
  matrix_user: { type: 'string', min: 4, max: 520, pattern: '@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?' },
  invitation: object({ id: ref('uuid'), companyId: ref('uuid'), targetHandle: nullable('handle'),
    role: ref('assignable_role'), state: ref('invitation_state'), createdAt: ref('epoch'), expiresAt: ref('epoch'),
    inviter: ref('inviter') }, { supersededByInvitationId: ref('uuid') }),
  create_request: object({ requestId: ref('uuid'), memberMatrixUser: ref('matrix_user'), role: ref('assignable_role') }),
  create_response: object({ schemaVersion: constant(11), invitation: ref('invitation'),
    authorityGeneration: ref('generation'), replayed: { type: 'boolean' } }),
  mutation_response: object({ schemaVersion: constant(11), invitation: ref('invitation'), replayed: { type: 'boolean' } }),
  resend_response: object({ schemaVersion: constant(11), superseded: ref('invitation'), replacement: ref('invitation'),
    authorityGeneration: ref('generation'), replayed: { type: 'boolean' } }),
  admin_snapshot: object({ schemaVersion: constant(11),
    company: object({ id: ref('uuid'), displayName: ref('text120'), role: ref('role'), ownerMemberRef: ref('member_ref'),
      authorityGeneration: ref('generation'), policy: ref('policy') }),
    members: array('member', 1, 100), invitations: array('invitation', 0, 100) }),
  capabilities_response: object({ schemaVersion: constant(11), wireVersion: constant('1.10'),
    supportedWireVersions: { type: 'array', items: { type: 'string', min: 1, max: 8 }, min: 1, max: 16, unique: true },
    features: object({ directoryInvitations: constant(true) }) }),
}
const directions = {
  native_to_platform_v1_10: { from: 'authenticated native client', to: 'Atum platform',
    forbidden_fields: ['*principal*', 'owner*', 'actor*', '*email*', 'userId', 'mxid', 'memberHandle', 'roomId', 'controller*'] },
  platform_to_native_v1_10: { from: 'Atum platform', to: 'authenticated native client',
    forbidden_fields: ['*principal*', '*email*', '*token*', 'userId', 'mxid', '*matrixUser*', '*MatrixUser*', 'roomId', 'manager*', 'credential'] },
}
const messages = {
  'invitation-create.request': { direction: 'native_to_platform_v1_10', schema: ref('create_request') },
  'invitation-create.response': { direction: 'platform_to_native_v1_10', schema: ref('create_response') },
  'invitation-mutation.response': { direction: 'platform_to_native_v1_10', schema: ref('mutation_response') },
  'invitation-resend.response': { direction: 'platform_to_native_v1_10', schema: ref('resend_response') },
  'admin.snapshot.response': { direction: 'platform_to_native_v1_10', schema: ref('admin_snapshot') },
  'capabilities.response': { direction: 'platform_to_native_v1_10', schema: ref('capabilities_response') },
}

const id = suffix => `11000000-0000-4000-8000-${suffix.toString(16).padStart(12, '0')}`
const ownerRef = 'O'.repeat(43), memberRef = 'M'.repeat(43)
const requestId = id(1), companyId = id(2), invitationId = id(3), replacementId = id(4), handledId = id(5)
const matrixUser = '@user-0123456789abcdef0123456789abcdef:atumplatform.com'
const inviter = { handle: 'owner_person', displayName: null }
const invitation = { id: invitationId, companyId, targetHandle: null, role: 'member', state: 'pending',
  createdAt: 1800000000, expiresAt: 1800604800, inviter }
const handled = { ...invitation, id: handledId, targetHandle: 'lan_nguyen' }
const created = { schemaVersion: 11, invitation, authorityGeneration: 3, replayed: false }
const snapshot = { schemaVersion: 11,
  company: { id: companyId, displayName: 'SKINEXA', role: 'owner', ownerMemberRef: ownerRef, authorityGeneration: 3,
    policy: { channelCreation: 'members' } },
  members: [{ memberRef: ownerRef, role: 'owner', state: 'active', admissionEpoch: 1 },
    { memberRef, role: 'member', state: 'active', admissionEpoch: 1 }],
  invitations: [invitation, handled] }
const { targetHandle: _omitted, ...withoutHandle } = invitation
const fixtures = {
  'fixtures/invitation-create.request.json': ['invitation-create.request', 'accept', { requestId, memberMatrixUser: matrixUser, role: 'member' }],
  'fixtures/invitation-create-admin.request.json': ['invitation-create.request', 'accept', { requestId, memberMatrixUser: matrixUser, role: 'admin' }],
  'fixtures/invitation-create-handle.request.json': ['invitation-create.request', 'reject', { requestId, memberHandle: 'lan_nguyen', role: 'member' }, 'forbidden_field'],
  'fixtures/invitation-create-principal.request.json': ['invitation-create.request', 'reject', { requestId, memberMatrixUser: matrixUser, role: 'member', memberPrincipal: id(9) }, 'forbidden_field'],
  'fixtures/invitation-create-uppercase.request.json': ['invitation-create.request', 'reject', { requestId, memberMatrixUser: '@User-0123:atumplatform.com', role: 'member' }, 'pattern'],
  'fixtures/invitation-create-owner.request.json': ['invitation-create.request', 'reject', { requestId, memberMatrixUser: matrixUser, role: 'owner' }, 'enum'],
  'fixtures/invitation-create.response.json': ['invitation-create.response', 'accept', created],
  'fixtures/invitation-create-handled.response.json': ['invitation-create.response', 'accept', { ...created, invitation: handled }],
  'fixtures/invitation-create-missing-handle.response.json': ['invitation-create.response', 'reject', { ...created, invitation: withoutHandle }, 'missing'],
  'fixtures/invitation-create-matrix-leak.response.json': ['invitation-create.response', 'reject', { ...created, invitation: { ...invitation, targetMatrixUser: matrixUser } }, 'forbidden_field'],
  'fixtures/invitation-create-v13.response.json': ['invitation-create.response', 'reject', { ...created, schemaVersion: 4 }, 'const'],
  'fixtures/invitation-accept.response.json': ['invitation-mutation.response', 'accept', { schemaVersion: 11, invitation: { ...invitation, state: 'accepted' }, replayed: false }],
  'fixtures/invitation-resend.response.json': ['invitation-resend.response', 'accept', { schemaVersion: 11,
    superseded: { ...invitation, state: 'superseded', supersededByInvitationId: replacementId },
    replacement: { ...invitation, id: replacementId }, authorityGeneration: 3, replayed: false }],
  'fixtures/admin.snapshot.response.json': ['admin.snapshot.response', 'accept', snapshot],
  'fixtures/capabilities.response.json': ['capabilities.response', 'accept', { schemaVersion: 11, wireVersion: '1.10',
    supportedWireVersions: ['1', '1.1', '1.2', '1.3', '1.4', '1.5', '1.6', '1.7', '1.8', '1.10'], features: { directoryInvitations: true } }],
}

function pack() {
  const entries = Object.entries(fixtures).map(([file, [message, expect, , violation]]) => ({ file, message, expect,
    ...(violation ? { violation } : {}) })).sort((a, b) => cmp(a.file, b.file))
  const contract = {
    contract_id: 'atum.company-workspace', version: '1.10', status: 'frozen',
    pack_files: ['README.md', 'contract.json', ...entries.map(entry => entry.file)].sort(cmp),
    row: 'invite an existing person by Matrix user ID; handle-less invitations', providers: ['Atum platform company authority'],
    consumers: ['desktop', 'phone'],
    base: { contract: 'atum.company-workspace/1.9', path: 'spec/company-workspace/v1.9', kind: 'pack', sha256: basePin,
      rule: 'additive minor; only the reselected invitation family uses schemaVersion 11' },
    selection: { header: 'Atum-Company-Wire', value: '1.10',
      previous: ['1', '1.1', '1.2', '1.3', '1.4', '1.5', '1.6', '1.7', '1.8', '1.9'],
      response_marker: { field: 'schemaVersion', v1_10: 11, scope: 'invitation family and its capability probe only' } },
    capability: { name: 'company.directory-invitations', directoryInvitations: true,
      absent_platform: 'answers the 1.10 probe with its 1.3 capability message, which the 1.10 schema refuses' },
    resolution: { input: 'memberMatrixUser', resolver: 'recorded human Matrix user (0177): active human, company issuer',
      order: 'owner/admin authority before any identity lookup', client_principal: 'never', client_handle: 'never trusted for the target',
      refusal: 'invitation_unavailable for unknown, unrecorded, foreign-issuer and already-invited people' },
    predecessors: { 'admin.snapshot.v1_3': 'omits handle-less invitations', 'invitation-page.v1_8': 'omits handle-less invitations; cursor unchanged',
      'mutations.v1_3': 'refuse a handle-less invitation with invitation_unavailable before any change',
      'accept.v1_1': 'admits a handle-less invitee', 'memberHandle.v1_3': 'unchanged' },
    types, directions, messages, fixtures: entries,
  }
  const readme = readFileSync(join(here, 'readme-1.10.md'), 'utf8').replaceAll('{{BASE_PIN}}', basePin)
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
else console.log(`${check ? 'checked' : 'wrote'} atum.company-workspace/1.10 sha256=${expected.get('PINNED-SHA256').toString().trim()}`)
