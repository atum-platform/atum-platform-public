// Deterministic author/checker for atum.company-workspace/1.3 (C1 Team admin).
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const targetDir = join(here, 'v1.3')
const baseDir = join(here, 'v1.2')
const check = process.argv.includes('--check')
const json = value => `${JSON.stringify(value, null, 2)}\n`
const compare = (a, b) => a < b ? -1 : a > b ? 1 : 0
const digest = files => {
  const hash = createHash('sha256')
  for (const [name, body] of files) {
    const path = Buffer.from(name)
    const pl = Buffer.alloc(4); pl.writeUInt32BE(path.length)
    const bl = Buffer.alloc(8); bl.writeBigUInt64BE(BigInt(body.length))
    hash.update(pl).update(path).update(bl).update(body)
  }
  return hash.digest('hex')
}
const ref = name => ({ ref: name })
const object = (required, optional) => ({ type: 'object', required, ...(optional ? { optional } : {}) })
const array = (items, min, max, unique = false) => ({ type: 'array', items, ...(min === undefined ? {} : { min }), ...(max === undefined ? {} : { max }), ...(unique ? { unique: true } : {}) })
const constant = value => ({ const: value })
const enumOf = values => ({ enum: values })
const oneOf = (...options) => ({ anyOf: options })
const nullable = schema => ({ anyOf: [schema, { type: 'null' }] })
const integer = (min, max) => ({ type: 'integer', min, max })
const bool = { type: 'boolean' }

const basePin = readFileSync(join(baseDir, 'PINNED-SHA256'), 'utf8').trim()
const base = JSON.parse(readFileSync(join(baseDir, 'contract.json'), 'utf8'))
if (base.contract_id !== 'atum.company-workspace' || base.version !== '1.2'
  || basePin !== digest(base.pack_files.map(file => [file, readFileSync(join(baseDir, file))]))) {
  throw new Error('company-workspace/1.2 base is not pinned')
}

const types = {
  uuid: { type: 'string', min: 36, max: 36, pattern: '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}' },
  member_ref: { type: 'string', min: 43, max: 43, pattern: '[A-Za-z0-9_-]{43}' },
  handle: { type: 'string', min: 3, max: 32, pattern: '[a-z][a-z0-9_]{2,31}' },
  handle_input: { type: 'string', min: 3, max: 33, pattern: '@?[A-Za-z][A-Za-z0-9_]{2,31}' },
  text120: { type: 'string', min: 1, max: 120 },
  epoch: integer(0, 9007199254740991),
  generation: integer(1, 9007199254740991),
  role: enumOf(['owner', 'admin', 'member']),
  assignable_role: enumOf(['admin', 'member']),
  member_state: enumOf(['active', 'revoking', 'removed']),
  invitation_state: enumOf(['pending', 'accepted', 'declined', 'cancelled', 'expired', 'superseded']),
  inviter: object({ handle: nullable(ref('handle')), displayName: nullable(ref('text120')) }),
  policy: object({ channelCreation: enumOf(['members', 'admins_only']) }),
  activation: enumOf(['inactive', 'active']),
  capabilities_response: object({
    schemaVersion: constant(4), wireVersion: constant('1.3'),
    supportedWireVersions: { type: 'array', items: enumOf(['1', '1.1', '1.2', '1.3', '1.4', '1.5']), min: 4, max: 6, unique: true },
    features: object({ ownership: constant(true), invitationLifecycle: constant(true), capabilityDiscovery: constant(true), channelAdmission: bool, companyConversations: bool }),
    activation: object({ teamAdmin: ref('activation'), channelAdmission: ref('activation'), companyConversations: ref('activation') }),
    controller: object({ roomReconciliation: enumOf(['not_ready', 'ready']) }),
  }),
  member: object({ memberRef: ref('member_ref'), role: ref('role'), state: ref('member_state'), admissionEpoch: ref('generation') }),
  invitation: object({
    id: ref('uuid'), companyId: ref('uuid'), targetHandle: ref('handle'), role: ref('assignable_role'),
    state: ref('invitation_state'), createdAt: ref('epoch'), expiresAt: ref('epoch'), inviter: ref('inviter'),
  }, { supersededByInvitationId: ref('uuid') }),
  admin_snapshot: object({
    schemaVersion: constant(4),
    company: object({ id: ref('uuid'), displayName: ref('text120'), role: ref('role'), ownerMemberRef: ref('member_ref'), authorityGeneration: ref('generation'), policy: ref('policy') }),
    members: array(ref('member'), 1, 100, true), invitations: array(ref('invitation'), 0, 100, true),
  }),
  role_request: object({ requestId: ref('uuid'), memberRef: ref('member_ref'), role: ref('assignable_role'), expectedAuthorityGeneration: ref('generation') }),
  role_response: object({ schemaVersion: constant(4), companyId: ref('uuid'), memberRef: ref('member_ref'), role: ref('assignable_role'), ownerMemberRef: ref('member_ref'), authorityGeneration: ref('generation'), replayed: bool }),
  transfer_request: object({ requestId: ref('uuid'), targetMemberRef: ref('member_ref'), expectedAuthorityGeneration: ref('generation') }),
  transfer_response: object({ schemaVersion: constant(4), companyId: ref('uuid'), previousOwnerMemberRef: ref('member_ref'), ownerMemberRef: ref('member_ref'), previousOwnerRole: constant('admin'), authorityGeneration: ref('generation'), replayed: bool }),
  policy_request: object({ requestId: ref('uuid'), policy: ref('policy'), expectedAuthorityGeneration: ref('generation') }),
  policy_response: object({ schemaVersion: constant(4), companyId: ref('uuid'), policy: ref('policy'), authorityGeneration: ref('generation'), replayed: bool }),
  invitation_create_request: object({ requestId: ref('uuid'), memberHandle: ref('handle_input'), role: ref('assignable_role') }),
  invitation_create_response: object({ schemaVersion: constant(4), invitation: ref('invitation'), authorityGeneration: ref('generation'), replayed: bool }),
  invitation_self_request: object({ requestId: ref('uuid'), action: enumOf(['accept', 'decline']) }),
  invitation_admin_request: object({ requestId: ref('uuid'), action: constant('cancel') }),
  invitation_mutation_response: object({ schemaVersion: constant(4), invitation: ref('invitation'), replayed: bool }),
  invitation_resend_request: object({ requestId: ref('uuid') }),
  invitation_resend_response: object({ schemaVersion: constant(4), superseded: ref('invitation'), replacement: ref('invitation'), authorityGeneration: ref('generation'), replayed: bool }),
  error_plain: object({ error: enumOf(['matrix_400', 'matrix_401', 'matrix_403', 'matrix_404', 'matrix_409', 'matrix_429', 'matrix_503']) }),
  error_conflict: object({ error: constant('matrix_409'), details: object({ reason: enumOf(['owner_transfer_required', 'owner_generation_conflict', 'role_change_forbidden', 'invitation_terminal', 'invitation_expired', 'invitation_changed_input']) }) }),
  error_unavailable: object({ error: constant('matrix_404'), details: object({ reason: enumOf(['owner_target_unavailable', 'invitation_unavailable']) }) }),
  error_response: oneOf(ref('error_plain'), ref('error_conflict'), ref('error_unavailable')),
  legacy_error: oneOf(ref('error_plain'), object({ error: constant('matrix_409'), details: object({ reason: constant('last_admin') }) })),
  invitation_step: object({ from: ref('invitation_state'), to: ref('invitation_state'), event: enumOf(['accept', 'decline', 'cancel', 'expire', 'resend']) }),
  invitation_machine: object({ steps: array(ref('invitation_step'), 1, 8) }),
}

const directions = {
  native_to_platform_v1_3: { from: 'authenticated native client', to: 'Atum platform', forbidden_fields: ['*principal*', 'owner*', 'actor*', '*email*', 'userId', 'mxid', 'roomId', 'controller*'] },
  platform_to_native_v1_3: { from: 'Atum platform', to: 'authenticated native client', forbidden_fields: ['*principal*', '*email*', '*token*', 'userId', 'mxid', 'roomId', 'manager*', 'credential'] },
}
const messages = {
  'capabilities.response': { direction: 'platform_to_native_v1_3', schema: ref('capabilities_response') },
  'admin.snapshot.response': { direction: 'platform_to_native_v1_3', schema: ref('admin_snapshot') },
  'role-change.request': { direction: 'native_to_platform_v1_3', schema: ref('role_request') },
  'role-change.response': { direction: 'platform_to_native_v1_3', schema: ref('role_response') },
  'ownership-transfer.request': { direction: 'native_to_platform_v1_3', schema: ref('transfer_request') },
  'ownership-transfer.response': { direction: 'platform_to_native_v1_3', schema: ref('transfer_response') },
  'policy-update.request': { direction: 'native_to_platform_v1_3', schema: ref('policy_request') },
  'policy-update.response': { direction: 'platform_to_native_v1_3', schema: ref('policy_response') },
  'invitation-create.request': { direction: 'native_to_platform_v1_3', schema: ref('invitation_create_request') },
  'invitation-create.response': { direction: 'platform_to_native_v1_3', schema: ref('invitation_create_response') },
  'invitation-self.request': { direction: 'native_to_platform_v1_3', schema: ref('invitation_self_request') },
  'invitation-admin.request': { direction: 'native_to_platform_v1_3', schema: ref('invitation_admin_request') },
  'invitation-mutation.response': { direction: 'platform_to_native_v1_3', schema: ref('invitation_mutation_response') },
  'invitation-resend.request': { direction: 'native_to_platform_v1_3', schema: ref('invitation_resend_request') },
  'invitation-resend.response': { direction: 'platform_to_native_v1_3', schema: ref('invitation_resend_response') },
  'admin.error.response': { direction: 'platform_to_native_v1_3', schema: ref('error_response') },
  'legacy-admin.error.response': { direction: 'platform_to_native_v1_3', schema: ref('legacy_error') },
}
const stateMachines = { invitation_attempt: {
  states: ['pending', 'accepted', 'declined', 'cancelled', 'expired', 'superseded'], initial: ['pending'],
  terminal: ['accepted', 'declined', 'cancelled', 'expired', 'superseded'], transitions: [
    ['pending', 'accepted', 'accept'], ['pending', 'declined', 'decline'], ['pending', 'cancelled', 'cancel'],
    ['pending', 'expired', 'expire'], ['pending', 'superseded', 'resend'],
  ],
}, ownership_transfer_race: { states: ['owner_current', 'transferred'], initial: ['owner_current'], terminal: [], transitions: [['owner_current', 'transferred', 'transfer_commit'], ['owner_current', 'owner_current', 'owner_leave_refused'], ['transferred', 'transferred', 'former_owner_leave']] }, role_removal_race: { states: ['current', 'role_changed', 'removed'], initial: ['current'], terminal: [], transitions: [['current', 'role_changed', 'role_change_commit'], ['role_changed', 'removed', 'removal_commit'], ['current', 'removed', 'removal_commit'], ['removed', 'removed', 'role_change_refused']] } }

const id = n => `13000000-0000-4000-8000-${n.toString(16).padStart(12, '0')}`
const memberRef = n => Buffer.alloc(32, n).toString('base64url')
const co = id(1), owner = memberRef(1), admin = memberRef(2), member = memberRef(3)
const invitationId = id(11), replacementId = id(12), requestId = id(20)
const createdAt = 1800000000, expiresAt = createdAt + 604800
const invitation = (state = 'pending', extra = {}) => ({
  id: invitationId, companyId: co, targetHandle: 'lan_nguyen', role: 'member', state,
  createdAt, expiresAt, inviter: { handle: 'minh', displayName: 'Minh' }, ...extra,
})
const replacement = { ...invitation('pending'), id: replacementId, createdAt: createdAt + 60, expiresAt: expiresAt + 60 }
const M = (message, expect, value, violation) => ({ message, expect, value, ...(violation ? { violation } : {}) })
const S = (expect, steps, violation) => ({ machine: 'invitation_attempt', expect, value: { steps }, ...(violation ? { violation } : {}) })
const step = (from, to, event) => ({ from, to, event })
const fixtures = {
  'fixtures/capabilities-active.response.json': M('capabilities.response', 'accept', { schemaVersion: 4, wireVersion: '1.3', supportedWireVersions: ['1', '1.1', '1.2', '1.3', '1.4', '1.5'], features: { ownership: true, invitationLifecycle: true, capabilityDiscovery: true, channelAdmission: true, companyConversations: true }, activation: { teamAdmin: 'active', channelAdmission: 'active', companyConversations: 'inactive' }, controller: { roomReconciliation: 'ready' } }),
  'fixtures/capabilities-extra.response.json': M('capabilities.response', 'reject', { schemaVersion: 4, wireVersion: '1.3', supportedWireVersions: ['1', '1.1', '1.2', '1.3'], features: { ownership: true, invitationLifecycle: true, capabilityDiscovery: true, channelAdmission: false, companyConversations: false, emailInvites: true }, activation: { teamAdmin: 'active', channelAdmission: 'inactive', companyConversations: 'inactive' }, controller: { roomReconciliation: 'ready' } }, 'unknown_field'),
  'fixtures/admin-snapshot.response.json': M('admin.snapshot.response', 'accept', { schemaVersion: 4, company: { id: co, displayName: 'Atum', role: 'owner', ownerMemberRef: owner, authorityGeneration: 7, policy: { channelCreation: 'members' } }, members: [{ memberRef: owner, role: 'owner', state: 'active', admissionEpoch: 1 }, { memberRef: admin, role: 'admin', state: 'active', admissionEpoch: 1 }, { memberRef: member, role: 'member', state: 'active', admissionEpoch: 2 }], invitations: [invitation()] }),
  'fixtures/admin-snapshot-no-owner.response.json': M('admin.snapshot.response', 'reject', { schemaVersion: 4, company: { id: co, displayName: 'Atum', role: 'owner', ownerMemberRef: owner, authorityGeneration: 7, policy: { channelCreation: 'members' } }, members: [{ memberRef: owner, role: 'admin', state: 'active', admissionEpoch: 1 }, { memberRef: admin, role: 'admin', state: 'active', admissionEpoch: 1 }], invitations: [] }, 'invariant'),
  'fixtures/admin-snapshot-schema-2.response.json': M('admin.snapshot.response', 'reject', { schemaVersion: 2, company: { id: co, displayName: 'Atum', role: 'owner', ownerMemberRef: owner, authorityGeneration: 7, policy: { channelCreation: 'members' } }, members: [{ memberRef: owner, role: 'owner', state: 'active', admissionEpoch: 1 }], invitations: [] }, 'const'),
  'fixtures/role-change.request.json': M('role-change.request', 'accept', { requestId, memberRef: member, role: 'admin', expectedAuthorityGeneration: 7 }),
  'fixtures/role-change-owner.request.json': M('role-change.request', 'reject', { requestId, memberRef: member, role: 'owner', expectedAuthorityGeneration: 7 }, 'enum'),
  'fixtures/role-change.response.json': M('role-change.response', 'accept', { schemaVersion: 4, companyId: co, memberRef: member, role: 'admin', ownerMemberRef: owner, authorityGeneration: 8, replayed: false }),
  'fixtures/ownership-transfer.request.json': M('ownership-transfer.request', 'accept', { requestId, targetMemberRef: member, expectedAuthorityGeneration: 8 }),
  'fixtures/ownership-transfer-missing-generation.request.json': M('ownership-transfer.request', 'reject', { requestId, targetMemberRef: member }, 'missing'),
  'fixtures/ownership-transfer.response.json': M('ownership-transfer.response', 'accept', { schemaVersion: 4, companyId: co, previousOwnerMemberRef: owner, ownerMemberRef: member, previousOwnerRole: 'admin', authorityGeneration: 9, replayed: false }),
  'fixtures/ownership-transfer-replay.response.json': M('ownership-transfer.response', 'accept', { schemaVersion: 4, companyId: co, previousOwnerMemberRef: owner, ownerMemberRef: member, previousOwnerRole: 'admin', authorityGeneration: 9, replayed: true }),
  'fixtures/policy-update.request.json': M('policy-update.request', 'accept', { requestId, policy: { channelCreation: 'admins_only' }, expectedAuthorityGeneration: 9 }),
  'fixtures/policy-update.response.json': M('policy-update.response', 'accept', { schemaVersion: 4, companyId: co, policy: { channelCreation: 'admins_only' }, authorityGeneration: 10, replayed: false }),
  'fixtures/invitation-create.request.json': M('invitation-create.request', 'accept', { requestId, memberHandle: '@Lan_Nguyen', role: 'member' }),
  'fixtures/invitation-create-guest.request.json': M('invitation-create.request', 'reject', { requestId, memberHandle: '@Lan_Nguyen', role: 'guest' }, 'enum'),
  'fixtures/invitation-create.response.json': M('invitation-create.response', 'accept', { schemaVersion: 4, invitation: invitation(), authorityGeneration: 10, replayed: false }),
  'fixtures/invitation-self-decline.request.json': M('invitation-self.request', 'accept', { requestId, action: 'decline' }),
  'fixtures/invitation-self-cancel.request.json': M('invitation-self.request', 'reject', { requestId, action: 'cancel' }, 'enum'),
  'fixtures/invitation-admin-cancel.request.json': M('invitation-admin.request', 'accept', { requestId, action: 'cancel' }),
  'fixtures/invitation-mutation-declined.response.json': M('invitation-mutation.response', 'accept', { schemaVersion: 4, invitation: invitation('declined'), replayed: false }),
  'fixtures/invitation-resend.request.json': M('invitation-resend.request', 'accept', { requestId }),
  'fixtures/invitation-resend.response.json': M('invitation-resend.response', 'accept', { schemaVersion: 4, superseded: invitation('superseded', { supersededByInvitationId: replacementId }), replacement, authorityGeneration: 12, replayed: false }),
  'fixtures/invitation-resend-same-id.response.json': M('invitation-resend.response', 'reject', { schemaVersion: 4, superseded: invitation('superseded', { supersededByInvitationId: invitationId }), replacement: invitation('pending'), authorityGeneration: 12, replayed: false }, 'invariant'),
  'fixtures/error-owner-transfer.response.json': M('admin.error.response', 'accept', { error: 'matrix_409', details: { reason: 'owner_transfer_required' } }),
  'fixtures/error-invitation-unavailable.response.json': M('admin.error.response', 'accept', { error: 'matrix_404', details: { reason: 'invitation_unavailable' } }),
  'fixtures/error-unknown-reason.response.json': M('admin.error.response', 'reject', { error: 'matrix_409', details: { reason: 'last_admin' } }, 'variant'),
  'fixtures/legacy-owner-transfer-required.response.json': M('legacy-admin.error.response', 'accept', { error: 'matrix_409', details: { reason: 'last_admin' } }),
  'fixtures/legacy-generation-conflict.response.json': M('legacy-admin.error.response', 'accept', { error: 'matrix_409' }),
  'fixtures/invitation-accept.sequence.json': S('accept', [step('pending', 'accepted', 'accept')]),
  'fixtures/invitation-decline.sequence.json': S('accept', [step('pending', 'declined', 'decline')]),
  'fixtures/invitation-cancel.sequence.json': S('accept', [step('pending', 'cancelled', 'cancel')]),
  'fixtures/invitation-expire.sequence.json': S('accept', [step('pending', 'expired', 'expire')]),
  'fixtures/invitation-resend.sequence.json': S('accept', [step('pending', 'superseded', 'resend')]),
  'fixtures/invitation-terminal-reopen.sequence.json': S('reject', [step('pending', 'declined', 'decline'), step('declined', 'pending', 'resend')], 'transition'),
  'fixtures/transfer-vs-owner-leave.sequence.json': { machine: 'ownership_transfer_race', expect: 'accept', value: { steps: [step('owner_current', 'transferred', 'transfer_commit'), step('transferred', 'transferred', 'former_owner_leave')] } },
  'fixtures/owner-leave-vs-transfer.sequence.json': { machine: 'ownership_transfer_race', expect: 'accept', value: { steps: [step('owner_current', 'owner_current', 'owner_leave_refused'), step('owner_current', 'transferred', 'transfer_commit')] } },
  'fixtures/role-change-vs-removal.sequence.json': { machine: 'role_removal_race', expect: 'accept', value: { steps: [step('current', 'role_changed', 'role_change_commit'), step('role_changed', 'removed', 'removal_commit')] } },
  'fixtures/removal-vs-role-change.sequence.json': { machine: 'role_removal_race', expect: 'accept', value: { steps: [step('current', 'removed', 'removal_commit'), step('removed', 'removed', 'role_change_refused')] } },
}

function pack() {
  const entries = Object.entries(fixtures).map(([file, f]) => ({ file, ...(f.message ? { message: f.message } : { machine: f.machine }), expect: f.expect, ...(f.violation ? { violation: f.violation } : {}) })).sort((a, b) => compare(a.file, b.file))
  const contract = {
    contract_id: 'atum.company-workspace', version: '1.3', status: 'frozen',
    pack_files: ['README.md', 'contract.json', ...entries.map(entry => entry.file)].sort(compare),
    row: 'C1 Team administration: single owner, roles, invitation attempts, capabilities and audit',
    providers: ['Atum platform company authority and Shell native routes'],
    consumers: ['Atum desktop Team Space', 'Atum phone Team Space', 'hosted room controller capability gate'],
    base: { contract: 'atum.company-workspace/1.2', path: 'spec/company-workspace/v1.2', kind: 'pack', sha256: basePin, rule: 'additive minor version; 1.1 schema 2 and 1.2 schema 3 messages remain byte-identical; only 1.3 messages use schema 4' },
    selection: { header: 'Atum-Company-Wire', value: '1.3', accepted_values: { '1': 'v1 byte-identical', '1.1': 'v1.1 byte-identical', '1.2': 'v1.2 byte-identical', '1.3': 'v1.2 plus C1 messages' }, absent: 'v1 byte-identical', unknown_value: '400 matrix_400, no effect', vary: 'Atum-Company-Wire', cache: 'no-store', response_marker: { field: 'schemaVersion', v1: 1, v1_1: 2, v1_2: 3, v1_3: 4, scope: 'new C1 messages only' } },
    authority: { owner: 'exactly one active human owner in every nonempty company; old wires project owner as admin', transfer: 'atomic under target-person quota then company lock; target active human; former owner stays admin; authority generation and audit advance', admin_boundary: 'admins cannot alter owner or another admin; owner-only admin promotion/demotion; rank never grants private audience', admission_epoch: 'stable memberRef plus a monotonically increasing internal admission epoch; readmission restores no restricted grant', locks: 'accept/create with reserved capacity, ownership transfer and role change acquire target-person quota then company, then invitation/link where applicable' },
    invitations: { expiry_seconds: 604800, machine: 'pending to accepted, declined, cancelled, expired or superseded', resend: 'fresh invitation id and expiry; old pending attempt becomes superseded; replay returns same replacement', enforcement: 'expiry checked on reads and acceptance; sweeper is cleanup only; legacy routes use current terminal checks', migration: 'an existing pending invitation without expiresAt receives expiresAt = migration time + 604800 seconds', email: 'not supported until a verified-email assertion contract exists; use handle or copy invite link' },
    capabilities: { authenticated: true, mutation_rule: 'clients never downgrade and retry a mutation after an ambiguous result', activation: 'feature support, tenant activation and room-controller readiness are distinct fields' },
    replay: { scope: '(actor, requestId)', changed_input: '409 and no effect', cross_actor: '409 and no stored receipt disclosure', reauthorization: 'current privilege rechecked except narrow self receipts: a former owner may replay their own completed ownership transfer and an invitee may confirm their own accept/decline', removal: 'replay never revives membership or a terminal invitation' },
    policy_update: { authority: 'owner or active admin per Decision 3', generation: 'expectedAuthorityGeneration is required; success advances authorityGeneration', replay: '(actor, requestId), immutable policy input and current authority', effect: 'channelCreation members (default) or admins_only affects future channel creation only; existing channels and admissions are unchanged', audit: 'record actor, old/new policy and generations without message content or credentials' },
    authority_generation: { bumps: ['membership admission/revocation commit', 'role change', 'ownership transfer', 'policy update'], stable: ['invitation create', 'decline', 'cancel', 'expire', 'resend until membership acceptance'], invitee_projection: 'invitation responses do not expose company authorityGeneration to an invitee; admin-only mutation responses may carry it' },
    audience: { member: 'own role/policy and own invitations', admin: 'authorized roster and invitation history', owner: 'admin audience plus owner-only controls', invitee: 'own attempt plus bounded inviter/company projection', outsider: 'nothing; guessed ids normalize' },
    audit: { events: ['membership', 'role', 'ownership', 'policy', 'invitation'], excludes: ['message content', 'bearer tokens', 'email address', 'Matrix credentials', 'provider errors'] },
    compatibility: { old_owner_projection: 'owner is admin', old_invitation_projection: 'pending attempt only', shared_enforcement: 'legacy routes cannot remove owner, accept terminal attempt, or grant admin by ordinary admin', error_mapping: { owner_transfer_required: '1.1/1.2 last_admin body', owner_generation_conflict: 'plain matrix_409', role_change_forbidden: 'plain matrix_409', invitation_terminal: 'plain matrix_409', owner_target_unavailable: 'plain matrix_404' }, unchanged_schema_versions: { '1.1': 2, '1.2': 3 } },
    error_codes: ['owner_transfer_required', 'owner_generation_conflict', 'role_change_forbidden', 'owner_target_unavailable', 'invitation_unavailable', 'invitation_terminal', 'invitation_expired', 'invitation_changed_input'],
    invariants: [
      { id: 'admin_snapshot.exactly_one_active_owner', message: 'admin.snapshot.response', op: 'count_match', left: 'members', match: { role: 'owner', state: 'active' }, count: 1, required: true },
      { id: 'invitation_resend.fresh_id', message: 'invitation-resend.response', op: 'not_same', left: 'superseded.id', right: 'replacement.id', required: true },
    ],
    types, directions, messages, state_machines: stateMachines, fixtures: entries,
  }
  const readme = readFileSync(join(here, 'readme-1.3.md'), 'utf8').replaceAll('{{BASE_PIN}}', basePin)
  const files = new Map([['README.md', Buffer.from(readme)], ['contract.json', Buffer.from(json(contract))]])
  for (const [file, fixture] of Object.entries(fixtures)) files.set(file, Buffer.from(json(fixture.value)))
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
const ordered = [...files.entries()].sort(([a], [b]) => compare(a, b))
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
else console.log(`${check ? 'checked' : 'wrote'} atum.company-workspace/1.3 sha256=${expected.get('PINNED-SHA256').toString().trim()}`)
