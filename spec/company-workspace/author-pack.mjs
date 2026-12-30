#!/usr/bin/env node
// Deterministically author the atum.company-workspace/1.1 pack (Team Space B19 / S1, contract first).
//
//   node spec/company-workspace/author-pack.mjs          # write spec/company-workspace/v1.1
//   node spec/company-workspace/author-pack.mjs --check  # rebuild in memory, diff on disk
//
// company-workspace/v1 is a README-only pack that is never edited (spec/team-space/v1 pins its
// bytes). This pack restates the v1 wire as machine-readable shapes (so "v1 stays byte compatible"
// is checkable) and specifies the v1.1 wire beside it. README prose lives in readme-1.1.md.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const repo = join(here, '..', '..')
const targetDir = join(here, 'v1.1')
const check = process.argv.includes('--check')
const json = value => `${JSON.stringify(value, null, 2)}\n`
const compare = (left, right) => left < right ? -1 : left > right ? 1 : 0
const sha256 = bytes => createHash('sha256').update(bytes).digest('hex')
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

// ---------------------------------------------------------------- schema helpers
const ref = name => ({ ref: name })
const object = (required, optional, additional) => ({
  type: 'object', required, ...(optional ? { optional } : {}), ...(additional === undefined ? {} : { additional }),
})
const array = (items, { min, max, unique } = {}) => ({
  type: 'array', items, ...(min === undefined ? {} : { min }), ...(max === undefined ? {} : { max }), ...(unique ? { unique: true } : {}),
})
const nullable = schema => ({ anyOf: [schema, { type: 'null' }] })
const constant = value => ({ const: value })
const enumOf = values => ({ enum: values })
const oneOf = (...options) => ({ anyOf: options })
const bool = { type: 'boolean' }

// ---------------------------------------------------------------- pinned bases (re-derived from disk)
const readPin = path => readFileSync(join(repo, path, 'PINNED-SHA256'), 'utf8').trim()
const v1Readme = readFileSync(join(repo, 'spec/company-workspace/v1/README.md'))

// ---------------------------------------------------------------- the contract
const TEAM_SPACE_REMOVAL_SOURCE = 'spec/team-space/v1'

const types = {
  uuid: { type: 'string', min: 36, max: 36, pattern: '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}' },
  generation: { type: 'integer', min: 1, max: 9007199254740991 },
  member_count: { type: 'integer', min: 1, max: 100 },
  company_name: { type: 'string', min: 1, max: 120 },
  channel_name: { type: 'string', min: 1, max: 80 },
  profile_name: { type: 'string', min: 1, max: 120 },
  handle: { type: 'string', min: 3, max: 32, pattern: '[a-z][a-z0-9_]{2,31}' },
  handle_input: { type: 'string', min: 3, max: 33, pattern: '@?[A-Za-z][A-Za-z0-9_]{2,31}' },
  member_ref: { type: 'string', min: 43, max: 43, pattern: '[A-Za-z0-9_-]{43}' },
  avatar_uri: { type: 'string', min: 10, max: 512, pattern: 'mxc://[A-Za-z0-9._-]{1,255}/[A-Za-z0-9_-]{1,255}' },
  room_id: { type: 'string', min: 4, max: 512, pattern: '![!-9;-~]{1,255}:[!-~]{1,255}' },
  label: { type: 'string', min: 1, max: 16, pattern: '[a-z][a-z0-9]{0,15}' },
  role: enumOf(['admin', 'member']),
  member_state: enumOf(['invited', 'active', 'revoking', 'removed']),
  revocation_state: enumOf(['revoking', 'removed']),

  // ----- company-workspace/1 as shipped (platform c1838651, desktop c6c0bbfa1b). Exact keys, as the parsers read them.
  v1_company: object({ id: ref('uuid'), displayName: ref('company_name'), role: ref('role'), authorityGeneration: ref('generation') }),
  v1_invitation: object({ id: ref('uuid'), companyId: ref('uuid'), displayName: ref('company_name'), role: ref('role') }),
  v1_member: object({ principal: ref('uuid'), role: ref('role'), state: ref('member_state') }),
  v1_project: object({
    id: ref('uuid'), displayName: ref('company_name'), memberPrincipals: array(ref('uuid'), { max: 100, unique: true }),
    collaboration: constant('not_provisioned'),
  }),
  v1_list_response: object({
    schemaVersion: constant(1),
    companies: array(ref('v1_company'), { max: 100, unique: true }),
    invitations: array(ref('v1_invitation'), { max: 100, unique: true }),
  }),
  v1_snapshot_response: object({
    schemaVersion: constant(1), company: ref('v1_company'),
    members: array(ref('v1_member'), { min: 1, max: 100, unique: true }),
    projects: array(ref('v1_project'), { max: 100, unique: true }),
  }),
  v1_removal_response: object({
    schemaVersion: constant(1), companyId: ref('uuid'), memberPrincipal: ref('uuid'),
    state: constant('revoking'), authorityGeneration: ref('generation'),
  }),
  v1_create_request: object({ requestId: ref('uuid'), displayName: ref('company_name') }),
  v1_invite_request: object({ requestId: ref('uuid'), memberPrincipal: ref('uuid'), role: ref('role') }),
  v1_accept_request: object({ requestId: ref('uuid'), invitationId: ref('uuid') }),
  v1_remove_member_request: object({ requestId: ref('uuid'), memberPrincipal: ref('uuid') }),

  // ----- company-workspace/1.1: selection
  selector_headers: object(
    { 'Atum-Company-Wire': constant('1.1') },
    { Accept: constant('application/json'), 'Content-Type': constant('application/json') },
    false,
  ),

  // ----- 1.1 identity projection (see README "Identity projection")
  member_visible: object(
    {
      memberRef: ref('member_ref'), role: ref('role'), state: enumOf(['invited', 'active', 'revoking']), self: bool,
      handle: nullable(ref('handle')), displayName: nullable(ref('profile_name')),
    },
    { avatarUri: ref('avatar_uri') },
  ),
  member_withheld: object({
    memberRef: ref('member_ref'), role: ref('role'), state: constant('removed'), self: constant(false),
    handle: constant(null), displayName: constant(null),
  }),
  member: oneOf(ref('member_visible'), ref('member_withheld')),
  inviter: object({ handle: nullable(ref('handle')), displayName: nullable(ref('profile_name')) }),
  invitation: object({
    id: ref('uuid'), companyId: ref('uuid'), displayName: ref('company_name'), role: ref('role'), inviter: ref('inviter'),
  }),
  project: object({
    id: ref('uuid'), displayName: ref('company_name'), memberRefs: array(ref('member_ref'), { max: 100, unique: true }),
    collaboration: constant('not_provisioned'),
  }),

  // ----- 1.1 responses
  list_response: object({
    schemaVersion: constant(2),
    companies: array(ref('v1_company'), { max: 100, unique: true }),
    invitations: array(ref('invitation'), { max: 100, unique: true }),
    canCreate: bool,
  }),
  snapshot_response: object({
    schemaVersion: constant(2), company: ref('v1_company'),
    members: array(ref('member'), { min: 1, max: 100, unique: true }),
    projects: array(ref('project'), { max: 100, unique: true }),
    defaultChannelId: nullable(ref('uuid')),
  }),
  removal_response: object({
    schemaVersion: constant(2), companyId: ref('uuid'), memberRef: ref('member_ref'),
    state: ref('revocation_state'), authorityGeneration: ref('generation'),
  }),
  leave_response: object({
    schemaVersion: constant(2), companyId: ref('uuid'), state: ref('revocation_state'), retired: bool,
    authorityGeneration: ref('generation'),
  }),
  channel: object(
    {
      id: ref('uuid'), companyId: ref('uuid'), displayName: ref('channel_name'), visibility: constant('company'),
      state: enumOf(['provisioning', 'active', 'archived']), projectId: nullable(ref('uuid')),
      authorityGeneration: ref('generation'), channelGeneration: ref('generation'),
    },
    { systemKey: constant('default') },
  ),
  room_pending: object({ state: enumOf(['not_provisioned', 'provisioning', 'reconciling', 'failed']), roomId: constant(null) }),
  room_ready: object({ state: constant('ready'), roomId: ref('room_id') }),
  channel_snapshot: object({
    schemaVersion: constant(2), channel: ref('channel'), memberCount: ref('member_count'),
    room: oneOf(ref('room_pending'), ref('room_ready')),
  }),
  channel_directory: object({ schemaVersion: constant(2), channels: array(ref('channel_snapshot'), { max: 100, unique: true }) }),

  // ----- 1.1 requests
  invite_request: object({ requestId: ref('uuid'), memberHandle: ref('handle_input'), role: ref('role') }),
  remove_member_request: object({ requestId: ref('uuid'), memberRef: ref('member_ref') }),
  leave_request: object({ requestId: ref('uuid') }),
  project_member_request: object({
    requestId: ref('uuid'), projectId: ref('uuid'), memberRef: ref('member_ref'), included: bool,
  }),

  // ----- 1.1 errors: bodies are closed; a reason never says which of several causes it was
  error_plain: object({ error: enumOf(['matrix_400', 'matrix_401', 'matrix_403', 'matrix_404', 'matrix_409', 'matrix_429', 'matrix_503']) }),
  error_invite_unavailable: object({ error: constant('matrix_404'), details: object({ reason: constant('invite_target_unavailable') }) }),
  error_invite_limited: object({ error: constant('matrix_429'), details: object({ reason: constant('invite_lookup_limited') }) }),
  error_creation_closed: object({ error: constant('matrix_403'), details: object({ reason: constant('company_creation_closed') }) }),
  error_last_admin: object({ error: constant('matrix_409'), details: object({ reason: constant('last_admin') }) }),
  error_response: oneOf(
    ref('error_plain'), ref('error_invite_unavailable'), ref('error_invite_limited'), ref('error_creation_closed'),
    ref('error_last_admin'),
  ),

  // ----- the internal revocation core (never a client route)
  revoke_leave: object({ entry: constant('leave'), companyId: ref('uuid'), memberPrincipal: ref('uuid'), requestId: ref('uuid') }),
  revoke_remove: object({
    entry: constant('remove-member'), companyId: ref('uuid'), memberPrincipal: ref('uuid'), requestId: ref('uuid'),
    adminPrincipal: ref('uuid'),
  }),
  revoke_deletion: object({ entry: constant('account-deletion'), companyId: ref('uuid'), memberPrincipal: ref('uuid'), requestId: ref('uuid') }),
  revoke_input: oneOf(ref('revoke_leave'), ref('revoke_remove'), ref('revoke_deletion')),
  revoke_progress: object({ outcome: ref('revocation_state'), retired: bool, authorityGeneration: ref('generation') }),
  revoke_blocked_admin: object({ outcome: constant('blocked'), blocker: constant('last_admin') }),
  revoke_blocked_deletion: object({ outcome: constant('blocked'), blocker: constant('company_owner_with_members') }),
  revoke_noop: object({ outcome: constant('noop') }),
  revoke_result: oneOf(ref('revoke_progress'), ref('revoke_blocked_admin'), ref('revoke_blocked_deletion'), ref('revoke_noop')),

  // ----- invitation-by-handle traces (a reference interpreter in spec/_tools replays them)
  trace_entry: object({ handle: ref('handle'), person: ref('label'), kind: enumOf(['human', 'agent']), inCompany: bool }),
  trace_expect_bound: object({ result: enumOf(['invited', 'replayed']), person: ref('label') }),
  trace_expect_refused: object({ result: enumOf(['unavailable', 'conflict', 'limited']) }),
  trace_invite: object({
    do: constant('invite'), request: ref('label'), admin: ref('label'), handle: ref('handle_input'),
    expect: oneOf(ref('trace_expect_bound'), ref('trace_expect_refused')),
  }),
  trace_rename: object({ do: constant('rename'), person: ref('label'), to: ref('handle') }),
  trace_reassign: object({ do: constant('reassign'), handle: ref('handle'), to: ref('label') }),
  invite_trace: object({
    directory: array(ref('trace_entry'), { min: 1, max: 16 }),
    steps: array(oneOf(ref('trace_invite'), ref('trace_rename'), ref('trace_reassign')), { min: 1, max: 32 }),
  }),
}

const directions = {
  native_to_platform_v1: {
    from: 'authenticated native client', to: 'Atum platform (no Atum-Company-Wire header)',
    forbidden_fields: ['actor', 'actorId', 'owner', 'payer', 'roomId', '*Generation', 'agent*', 'controller', 'manager*'],
  },
  platform_to_native_v1: {
    from: 'Atum platform', to: 'authenticated native client (no Atum-Company-Wire header)',
    forbidden_fields: ['*token*', '*email*', 'credential', 'controller', 'managerMasUser', 'userId', 'mxid'],
  },
  native_to_platform_v1_1: {
    from: 'authenticated native client', to: 'Atum platform (Atum-Company-Wire: 1.1)',
    forbidden_fields: ['actor*', 'owner*', 'payer*', '*principal*', '*Generation', 'roomId', 'manager*', 'agent*', 'controller', 'userId', 'mxid'],
  },
  platform_to_native_v1_1: {
    from: 'Atum platform', to: 'authenticated native client (Atum-Company-Wire: 1.1)',
    forbidden_fields: ['*principal*', '*token*', '*email*', 'credential', 'controller', 'managerMasUser', 'manager*', 'payer', 'userId', 'mxid', 'matrixId'],
  },
  platform_internal: {
    from: 'company authority entry point or account-deletion service', to: 'the revocation core (a database function; no route)',
    forbidden_fields: ['*token*', 'credential'],
  },
  test_trace: {
    from: 'conformance trace', to: 'reference interpreter and provider tests',
    forbidden_fields: ['*principal*', '*token*'],
  },
}

const messages = {
  // company-workspace/1, restated
  'v1.create.request': { direction: 'native_to_platform_v1', schema: ref('v1_create_request') },
  'v1.invite.request': { direction: 'native_to_platform_v1', schema: ref('v1_invite_request') },
  'v1.accept.request': { direction: 'native_to_platform_v1', schema: ref('v1_accept_request') },
  'v1.remove-member.request': { direction: 'native_to_platform_v1', schema: ref('v1_remove_member_request') },
  'v1.list.response': { direction: 'platform_to_native_v1', schema: ref('v1_list_response') },
  'v1.snapshot.response': { direction: 'platform_to_native_v1', schema: ref('v1_snapshot_response') },
  'v1.removal.response': { direction: 'platform_to_native_v1', schema: ref('v1_removal_response') },
  // company-workspace/1.1
  'selector.headers': { direction: 'native_to_platform_v1_1', schema: ref('selector_headers') },
  'invite.request': { direction: 'native_to_platform_v1_1', schema: ref('invite_request') },
  'remove-member.request': { direction: 'native_to_platform_v1_1', schema: ref('remove_member_request') },
  'leave.request': { direction: 'native_to_platform_v1_1', schema: ref('leave_request') },
  'project-member.request': { direction: 'native_to_platform_v1_1', schema: ref('project_member_request') },
  'list.response': { direction: 'platform_to_native_v1_1', schema: ref('list_response') },
  'snapshot.response': { direction: 'platform_to_native_v1_1', schema: ref('snapshot_response') },
  'removal.response': { direction: 'platform_to_native_v1_1', schema: ref('removal_response') },
  'leave.response': { direction: 'platform_to_native_v1_1', schema: ref('leave_response') },
  'channel.snapshot': { direction: 'platform_to_native_v1_1', schema: ref('channel_snapshot') },
  'channel-directory.response': { direction: 'platform_to_native_v1_1', schema: ref('channel_directory') },
  'error.response': { direction: 'platform_to_native_v1_1', schema: ref('error_response') },
  'revoke.input': { direction: 'platform_internal', schema: ref('revoke_input') },
  'revoke.result': { direction: 'platform_internal', schema: ref('revoke_result') },
  'invite.trace': { direction: 'test_trace', schema: ref('invite_trace') },
}

const stateMachines = {
  membership: {
    states: ['invited', 'active', 'revoking', 'removed'],
    initial: ['invited', 'active'],
    terminal: [],
    transitions: [
      ['invited', 'active', 'accept'],
      ['invited', 'revoking', 'withdraw'],
      ['active', 'revoking', 'leave'],
      ['active', 'revoking', 'remove'],
      ['active', 'revoking', 'account_deletion'],
      ['revoking', 'removed', 'bans_witnessed'],
      ['removed', 'invited', 'fresh_invitation'],
    ],
  },
  company: {
    states: ['active', 'retired'],
    initial: ['active'],
    terminal: ['retired'],
    transitions: [['active', 'retired', 'last_active_member_left']],
  },
}

// ---------------------------------------------------------------- fixture values
const ids = n => `1b190000-0000-4000-8000-${String(n).padStart(12, '0')}`
const co = ids(1), inv1 = ids(2), req1 = ids(3), ch1 = ids(4), proj1 = ids(5), co2 = ids(6)
const principalMe = ids(0xa1), principalLan = ids(0xa2), principalBao = ids(0xa3)
const R = label => createHash('sha256').update(`atum.company-workspace/1.1 member ${label}`).digest('base64url')
const company = role => ({ id: co, displayName: 'Công ty Atum', role, authorityGeneration: 7 })
const me = { memberRef: R('me'), role: 'admin', state: 'active', self: true, handle: 'minh', displayName: 'Minh' }
const lan = { memberRef: R('lan'), role: 'member', state: 'active', self: false, handle: 'lan_nguyen', displayName: 'Lan Nguyễn', avatarUri: 'mxc://atumplatform.com/lan-avatar' }
const bao = { memberRef: R('bao'), role: 'member', state: 'invited', self: false, handle: 'bao_tran', displayName: null }
const chi = { memberRef: R('chi'), role: 'member', state: 'revoking', self: false, handle: 'chi', displayName: 'Chi' }
const dung = { memberRef: R('dung'), role: 'member', state: 'removed', self: false, handle: null, displayName: null }
const lanSelf = { ...lan, self: true }
const meOther = { ...me, self: false }
const project = { id: proj1, displayName: 'Ra mắt', memberRefs: [R('me'), R('lan')], collaboration: 'not_provisioned' }
const snapshot = (role, members, projects = [], defaultChannelId = ch1) =>
  ({ schemaVersion: 2, company: company(role), members, projects, defaultChannelId })
const channelBody = { id: ch1, companyId: co, displayName: 'general', visibility: 'company', state: 'provisioning', projectId: null, authorityGeneration: 7, channelGeneration: 1 }
const channelSnap = (channel = { ...channelBody, systemKey: 'default' }, room = { state: 'not_provisioned', roomId: null }, memberCount = 3) =>
  ({ schemaVersion: 2, channel, memberCount, room })
const readyRoom = { state: 'ready', roomId: '!AbCdEf123:atumplatform.com' }
const headers = { 'Atum-Company-Wire': '1.1', Accept: 'application/json' }
const v1Snapshot = {
  schemaVersion: 1, company: company('admin'),
  members: [{ principal: principalMe, role: 'admin', state: 'active' }, { principal: principalLan, role: 'member', state: 'active' }],
  projects: [{ id: proj1, displayName: 'Ra mắt', memberPrincipals: [principalMe, principalLan], collaboration: 'not_provisioned' }],
}
const withdrawn = { error: 'matrix_404', details: { reason: 'invite_target_unavailable' } }

// Trace: replay after a rename binds to the first resolved person; one normalized refusal; budget.
const dir = [
  { handle: 'lan_nguyen', person: 'lan', kind: 'human', inCompany: false },
  { handle: 'moon_bot', person: 'moon', kind: 'agent', inCompany: false },
  { handle: 'bao_tran', person: 'bao', kind: 'human', inCompany: true },
]
const failing = i => ({ do: 'invite', request: `f${i}`, admin: 'minh', handle: `nobody_${i}x`, expect: { result: 'unavailable' } })

const trace = {
  rename: {
    directory: [dir[0]],
    steps: [
      { do: 'invite', request: 'r1', admin: 'minh', handle: '@Lan_Nguyen', expect: { result: 'invited', person: 'lan' } },
      { do: 'rename', person: 'lan', to: 'lan_new' },
      { do: 'reassign', handle: 'lan_nguyen', to: 'other' },
      { do: 'invite', request: 'r1', admin: 'minh', handle: 'lan_nguyen', expect: { result: 'replayed', person: 'lan' } },
      { do: 'invite', request: 'r1', admin: 'minh', handle: 'lan_new', expect: { result: 'conflict' } },
      { do: 'invite', request: 'r2', admin: 'minh', handle: 'lan_nguyen', expect: { result: 'invited', person: 'other' } },
    ],
  },
  normalized: {
    directory: dir,
    steps: [
      { do: 'invite', request: 'a1', admin: 'minh', handle: 'nobody_here', expect: { result: 'unavailable' } },
      { do: 'invite', request: 'a2', admin: 'minh', handle: 'moon_bot', expect: { result: 'unavailable' } },
      { do: 'invite', request: 'a3', admin: 'minh', handle: 'bao_tran', expect: { result: 'unavailable' } },
      { do: 'invite', request: 'a4', admin: 'minh', handle: 'lan_nguyen', expect: { result: 'invited', person: 'lan' } },
      { do: 'invite', request: 'a5', admin: 'minh', handle: 'lan_nguyen', expect: { result: 'unavailable' } },
    ],
  },
  budget: {
    directory: [dir[0]],
    steps: [
      ...Array.from({ length: 10 }, (_, i) => failing(i + 1)),
      { do: 'invite', request: 'ok1', admin: 'minh', handle: 'lan_nguyen', expect: { result: 'limited' } },
      { do: 'invite', request: 'ok2', admin: 'tuan', handle: 'lan_nguyen', expect: { result: 'invited', person: 'lan' } },
    ],
  },
  replayRefused: {
    directory: [dir[0]],
    steps: [
      { do: 'invite', request: 'r1', admin: 'minh', handle: 'lan_nguyen', expect: { result: 'invited', person: 'lan' } },
      { do: 'invite', request: 'r1', admin: 'minh', handle: 'lan_nguyen', expect: { result: 'invited', person: 'lan' } },
    ],
  },
}

// path -> [message|machine, expect, value, violation?]
const M = (message, expect, value, violation) => ({ message, expect, value, violation })
const S = (machine, expect, steps, violation) => ({ machine, expect, value: { steps }, violation })
const step = (from, to, event) => ({ from, to, event })

const fixtures = {
  // ---- v1, restated: accepted exactly as the shipped parsers accept them, and nothing more
  'fixtures/v1.create.request.json': M('v1.create.request', 'accept', { requestId: req1, displayName: 'Công ty Atum' }),
  'fixtures/v1.invite.request.json': M('v1.invite.request', 'accept', { requestId: req1, memberPrincipal: principalLan, role: 'member' }),
  'fixtures/v1.invite-handle.request.json': M('v1.invite.request', 'reject', { requestId: req1, memberHandle: 'lan_nguyen', role: 'member' }, 'unknown_field'),
  'fixtures/v1.accept.request.json': M('v1.accept.request', 'accept', { requestId: req1, invitationId: inv1 }),
  'fixtures/v1.remove-member.request.json': M('v1.remove-member.request', 'accept', { requestId: req1, memberPrincipal: principalLan }),
  'fixtures/v1.remove-member-ref.request.json': M('v1.remove-member.request', 'reject', { requestId: req1, memberRef: R('lan') }, 'unknown_field'),
  'fixtures/v1.list.response.json': M('v1.list.response', 'accept', {
    schemaVersion: 1, companies: [company('admin')], invitations: [{ id: inv1, companyId: co2, displayName: 'Another company', role: 'member' }],
  }),
  'fixtures/v1.list-extra-can-create.response.json': M('v1.list.response', 'reject', { schemaVersion: 1, companies: [], invitations: [], canCreate: true }, 'unknown_field'),
  'fixtures/v1.list-inviter.response.json': M('v1.list.response', 'reject', {
    schemaVersion: 1, companies: [],
    invitations: [{ id: inv1, companyId: co2, displayName: 'Another company', role: 'member', inviter: { handle: 'minh', displayName: 'Minh' } }],
  }, 'unknown_field'),
  'fixtures/v1.snapshot.response.json': M('v1.snapshot.response', 'accept', v1Snapshot),
  'fixtures/v1.snapshot-member-handle.response.json': M('v1.snapshot.response', 'reject', {
    ...v1Snapshot, members: [{ principal: principalMe, role: 'admin', state: 'active', handle: 'minh' }],
  }, 'unknown_field'),
  'fixtures/v1.snapshot-default-channel.response.json': M('v1.snapshot.response', 'reject', { ...v1Snapshot, defaultChannelId: ch1 }, 'unknown_field'),
  'fixtures/v1.snapshot-schema-2.response.json': M('v1.snapshot.response', 'reject', { ...v1Snapshot, schemaVersion: 2 }, 'const'),
  'fixtures/v1.removal.response.json': M('v1.removal.response', 'accept', {
    schemaVersion: 1, companyId: co, memberPrincipal: principalLan, state: 'revoking', authorityGeneration: 8,
  }),
  'fixtures/v1.removal-removed.response.json': M('v1.removal.response', 'reject', {
    schemaVersion: 1, companyId: co, memberPrincipal: principalLan, state: 'removed', authorityGeneration: 8,
  }, 'const'),

  // ---- selection
  'fixtures/selector.headers.json': M('selector.headers', 'accept', headers),
  'fixtures/selector-other-version.headers.json': M('selector.headers', 'reject', { 'Atum-Company-Wire': '2' }, 'const'),
  'fixtures/selector-patch-version.headers.json': M('selector.headers', 'reject', { 'Atum-Company-Wire': '1.1.0' }, 'const'),
  'fixtures/selector-absent.headers.json': M('selector.headers', 'reject', { Accept: 'application/json' }, 'missing'),

  // ---- requests
  'fixtures/invite.request.json': M('invite.request', 'accept', { requestId: req1, memberHandle: '@Lan_Nguyen', role: 'member' }),
  'fixtures/invite-admin.request.json': M('invite.request', 'accept', { requestId: req1, memberHandle: 'lan_nguyen', role: 'admin' }),
  'fixtures/invite-principal.request.json': M('invite.request', 'reject', { requestId: req1, memberPrincipal: principalLan, role: 'member' }, 'forbidden_field'),
  'fixtures/invite-both.request.json': M('invite.request', 'reject', { requestId: req1, memberHandle: 'lan_nguyen', memberPrincipal: principalLan, role: 'member' }, 'forbidden_field'),
  'fixtures/invite-hyphen.request.json': M('invite.request', 'reject', { requestId: req1, memberHandle: 'lan-nguyen', role: 'member' }, 'pattern'),
  'fixtures/invite-short.request.json': M('invite.request', 'reject', { requestId: req1, memberHandle: 'lo', role: 'member' }, 'bound'),
  'fixtures/invite-role.request.json': M('invite.request', 'reject', { requestId: req1, memberHandle: 'lan_nguyen', role: 'owner' }, 'enum'),
  'fixtures/remove-member.request.json': M('remove-member.request', 'accept', { requestId: req1, memberRef: R('lan') }),
  'fixtures/remove-member-principal.request.json': M('remove-member.request', 'reject', { requestId: req1, memberPrincipal: principalLan }, 'forbidden_field'),
  'fixtures/remove-member-short-ref.request.json': M('remove-member.request', 'reject', { requestId: req1, memberRef: 'lan' }, 'bound'),
  'fixtures/leave.request.json': M('leave.request', 'accept', { requestId: req1 }),
  'fixtures/leave-target.request.json': M('leave.request', 'reject', { requestId: req1, memberRef: R('lan') }, 'unknown_field'),
  'fixtures/leave-actor.request.json': M('leave.request', 'reject', { requestId: req1, actor: principalMe }, 'forbidden_field'),
  'fixtures/project-member.request.json': M('project-member.request', 'accept', { requestId: req1, projectId: proj1, memberRef: R('lan'), included: true }),
  'fixtures/project-member-principal.request.json': M('project-member.request', 'reject', { requestId: req1, projectId: proj1, memberPrincipal: principalLan, included: true }, 'forbidden_field'),

  // ---- responses
  'fixtures/list.response.json': M('list.response', 'accept', {
    schemaVersion: 2, companies: [company('admin')],
    invitations: [{ id: inv1, companyId: co2, displayName: 'Another company', role: 'member', inviter: { handle: 'minh', displayName: 'Minh' } }],
    canCreate: true,
  }),
  'fixtures/list-closed.response.json': M('list.response', 'accept', { schemaVersion: 2, companies: [], invitations: [], canCreate: false }),
  'fixtures/list-inviter-gone.response.json': M('list.response', 'accept', {
    schemaVersion: 2, companies: [],
    invitations: [{ id: inv1, companyId: co2, displayName: 'Another company', role: 'member', inviter: { handle: null, displayName: null } }],
    canCreate: false,
  }),
  'fixtures/list-v1-shape.response.json': M('list.response', 'reject', { schemaVersion: 1, companies: [], invitations: [] }, 'const'),
  'fixtures/list-inviter-ref.response.json': M('list.response', 'reject', {
    schemaVersion: 2, companies: [],
    invitations: [{ id: inv1, companyId: co2, displayName: 'Another company', role: 'member', inviter: { handle: 'minh', displayName: 'Minh', memberRef: R('me') } }],
    canCreate: false,
  }, 'unknown_field'),
  'fixtures/list-inviter-principal.response.json': M('list.response', 'reject', {
    schemaVersion: 2, companies: [],
    invitations: [{ id: inv1, companyId: co2, displayName: 'Another company', role: 'member', inviter: { principal: principalMe, handle: 'minh', displayName: 'Minh' } }],
    canCreate: false,
  }, 'forbidden_field'),
  'fixtures/snapshot-admin.response.json': M('snapshot.response', 'accept', snapshot('admin', [me, lan, bao, chi, dung], [project])),
  'fixtures/snapshot-member.response.json': M('snapshot.response', 'accept', snapshot('member', [meOther, lanSelf])),
  'fixtures/snapshot-create.response.json': M('snapshot.response', 'accept', snapshot('admin', [me])),
  'fixtures/snapshot-legacy.response.json': M('snapshot.response', 'accept', snapshot('admin', [me], [], null)),
  'fixtures/snapshot-v1-shape.response.json': M('snapshot.response', 'reject', v1Snapshot, 'const'),
  'fixtures/snapshot-principal.response.json': M('snapshot.response', 'reject', snapshot('admin', [{ ...me, principal: principalMe }]), 'forbidden_field'),
  'fixtures/snapshot-project-principals.response.json': M('snapshot.response', 'reject', snapshot('admin', [me], [{ ...project, memberPrincipals: [principalMe] }]), 'forbidden_field'),
  'fixtures/snapshot-removed-identity.response.json': M('snapshot.response', 'reject', snapshot('admin', [me, { ...dung, handle: 'dung' }]), 'variant'),
  'fixtures/snapshot-bad-ref.response.json': M('snapshot.response', 'reject', snapshot('admin', [{ ...me, memberRef: 'not-a-ref' }]), 'variant'),
  'fixtures/snapshot-avatar-url.response.json': M('snapshot.response', 'reject', snapshot('admin', [{ ...lan, avatarUri: 'https://example.com/a.png' }]), 'variant'),
  'fixtures/snapshot-email.response.json': M('snapshot.response', 'reject', snapshot('admin', [{ ...lan, email: 'lan@example.com' }]), 'forbidden_field'),
  'fixtures/snapshot-matrix-id.response.json': M('snapshot.response', 'reject', snapshot('admin', [{ ...lan, userId: '@user-0123456789abcdef0123456789abcdef:atumplatform.com' }]), 'forbidden_field'),
  'fixtures/removal.response.json': M('removal.response', 'accept', { schemaVersion: 2, companyId: co, memberRef: R('lan'), state: 'revoking', authorityGeneration: 8 }),
  'fixtures/removal-replayed.response.json': M('removal.response', 'accept', { schemaVersion: 2, companyId: co, memberRef: R('lan'), state: 'removed', authorityGeneration: 8 }),
  'fixtures/removal-principal.response.json': M('removal.response', 'reject', { schemaVersion: 1, companyId: co, memberPrincipal: principalLan, state: 'revoking', authorityGeneration: 8 }, 'forbidden_field'),
  'fixtures/leave.response.json': M('leave.response', 'accept', { schemaVersion: 2, companyId: co, state: 'revoking', retired: false, authorityGeneration: 9 }),
  'fixtures/leave-removed.response.json': M('leave.response', 'accept', { schemaVersion: 2, companyId: co, state: 'removed', retired: false, authorityGeneration: 9 }),
  'fixtures/leave-retired.response.json': M('leave.response', 'accept', { schemaVersion: 2, companyId: co, state: 'revoking', retired: true, authorityGeneration: 2 }),
  'fixtures/leave-active.response.json': M('leave.response', 'reject', { schemaVersion: 2, companyId: co, state: 'active', retired: false, authorityGeneration: 9 }, 'enum'),
  'fixtures/leave-no-retired.response.json': M('leave.response', 'reject', { schemaVersion: 2, companyId: co, state: 'revoking', authorityGeneration: 9 }, 'missing'),
  'fixtures/channel-default.snapshot.json': M('channel.snapshot', 'accept', channelSnap()),
  'fixtures/channel-ready.snapshot.json': M('channel.snapshot', 'accept', channelSnap({ ...channelBody, displayName: 'Ra mắt Việt Nam', state: 'active', channelGeneration: 2 }, readyRoom)),
  'fixtures/channel-principals.snapshot.json': M('channel.snapshot', 'reject', { ...channelSnap(), memberPrincipals: [principalMe, principalLan] }, 'forbidden_field'),
  'fixtures/channel-system-key.snapshot.json': M('channel.snapshot', 'reject', channelSnap({ ...channelBody, systemKey: 'announcements' }), 'const'),
  'fixtures/channel-v1-shape.snapshot.json': M('channel.snapshot', 'reject', { schemaVersion: 1, channel: channelBody, memberPrincipals: [principalMe], room: { state: 'not_provisioned', roomId: null } }, 'const'),
  'fixtures/channel-directory.response.json': M('channel-directory.response', 'accept', { schemaVersion: 2, channels: [channelSnap(), channelSnap({ ...channelBody, id: ids(7), displayName: 'Thiết kế' }, readyRoom, 2)] }),
  'fixtures/channel-directory-empty.response.json': M('channel-directory.response', 'accept', { schemaVersion: 2, channels: [] }),

  // ---- errors
  'fixtures/error-invite-unavailable.response.json': M('error.response', 'accept', withdrawn),
  'fixtures/error-invite-limited.response.json': M('error.response', 'accept', { error: 'matrix_429', details: { reason: 'invite_lookup_limited' } }),
  'fixtures/error-creation-closed.response.json': M('error.response', 'accept', { error: 'matrix_403', details: { reason: 'company_creation_closed' } }),
  'fixtures/error-last-admin.response.json': M('error.response', 'accept', { error: 'matrix_409', details: { reason: 'last_admin' } }),
  'fixtures/error-denied.response.json': M('error.response', 'accept', { error: 'matrix_403' }),
  'fixtures/error-invite-not-found.response.json': M('error.response', 'reject', { error: 'matrix_404', details: { reason: 'handle_not_found' } }, 'variant'),
  'fixtures/error-invite-already-member.response.json': M('error.response', 'reject', { error: 'matrix_409', details: { reason: 'already_member' } }, 'variant'),
  'fixtures/error-invite-agent.response.json': M('error.response', 'reject', { error: 'matrix_404', details: { reason: 'invite_target_unavailable', cause: 'agent' } }, 'variant'),
  'fixtures/error-invite-handle.response.json': M('error.response', 'reject', { error: 'matrix_404', details: { reason: 'invite_target_unavailable', handle: 'lan_nguyen' } }, 'variant'),
  'fixtures/error-reason-status.response.json': M('error.response', 'reject', { error: 'matrix_409', details: { reason: 'invite_target_unavailable' } }, 'variant'),

  // ---- the revocation core
  'fixtures/revoke-leave.input.json': M('revoke.input', 'accept', { entry: 'leave', companyId: co, memberPrincipal: principalLan, requestId: req1 }),
  'fixtures/revoke-remove.input.json': M('revoke.input', 'accept', { entry: 'remove-member', companyId: co, memberPrincipal: principalLan, requestId: req1, adminPrincipal: principalMe }),
  'fixtures/revoke-deletion.input.json': M('revoke.input', 'accept', { entry: 'account-deletion', companyId: co, memberPrincipal: principalLan, requestId: req1 }),
  'fixtures/revoke-leave-admin.input.json': M('revoke.input', 'reject', { entry: 'leave', companyId: co, memberPrincipal: principalLan, requestId: req1, adminPrincipal: principalMe }, 'variant'),
  'fixtures/revoke-remove-no-admin.input.json': M('revoke.input', 'reject', { entry: 'remove-member', companyId: co, memberPrincipal: principalLan, requestId: req1 }, 'variant'),
  'fixtures/revoke-unknown-entry.input.json': M('revoke.input', 'reject', { entry: 'operator', companyId: co, memberPrincipal: principalLan, requestId: req1 }, 'variant'),
  'fixtures/revoke-revoking.result.json': M('revoke.result', 'accept', { outcome: 'revoking', retired: false, authorityGeneration: 9 }),
  'fixtures/revoke-removed-retired.result.json': M('revoke.result', 'accept', { outcome: 'removed', retired: true, authorityGeneration: 3 }),
  'fixtures/revoke-blocked-admin.result.json': M('revoke.result', 'accept', { outcome: 'blocked', blocker: 'last_admin' }),
  'fixtures/revoke-blocked-deletion.result.json': M('revoke.result', 'accept', { outcome: 'blocked', blocker: 'company_owner_with_members' }),
  'fixtures/revoke-noop.result.json': M('revoke.result', 'accept', { outcome: 'noop' }),
  'fixtures/revoke-blocked-other.result.json': M('revoke.result', 'reject', { outcome: 'blocked', blocker: 'sole_member' }, 'variant'),
  'fixtures/revoke-no-retired.result.json': M('revoke.result', 'reject', { outcome: 'removed', authorityGeneration: 3 }, 'variant'),
  'fixtures/revoke-active.result.json': M('revoke.result', 'reject', { outcome: 'active', retired: false, authorityGeneration: 3 }, 'variant'),

  // ---- state machines
  'fixtures/membership-leave-readmit.sequence.json': S('membership', 'accept', [
    step('active', 'revoking', 'leave'), step('revoking', 'removed', 'bans_witnessed'),
    step('removed', 'invited', 'fresh_invitation'), step('invited', 'active', 'accept'),
  ]),
  'fixtures/membership-account-deletion.sequence.json': S('membership', 'accept', [
    step('active', 'revoking', 'account_deletion'), step('revoking', 'removed', 'bans_witnessed'),
  ]),
  'fixtures/membership-withdraw.sequence.json': S('membership', 'accept', [
    step('invited', 'revoking', 'withdraw'), step('revoking', 'removed', 'bans_witnessed'),
  ]),
  'fixtures/membership-revoking-active.sequence.json': S('membership', 'reject', [
    step('active', 'revoking', 'leave'), step('revoking', 'active', 'accept'),
  ], 'transition'),
  'fixtures/membership-skip-witness.sequence.json': S('membership', 'reject', [step('active', 'removed', 'leave')], 'transition'),
  'fixtures/membership-readmit-silent.sequence.json': S('membership', 'reject', [
    step('active', 'revoking', 'remove'), step('revoking', 'removed', 'bans_witnessed'), step('removed', 'active', 'accept'),
  ], 'transition'),
  'fixtures/company-retire.sequence.json': S('company', 'accept', [step('active', 'retired', 'last_active_member_left')]),
  'fixtures/company-reactivate.sequence.json': S('company', 'reject', [
    step('active', 'retired', 'last_active_member_left'), step('retired', 'active', 'accept'),
  ], 'transition'),

  // ---- invitation-by-handle traces
  'fixtures/invite-replay-after-rename.trace.json': M('invite.trace', 'accept', trace.rename),
  'fixtures/invite-normalized-errors.trace.json': M('invite.trace', 'accept', trace.normalized),
  'fixtures/invite-failed-budget.trace.json': M('invite.trace', 'accept', trace.budget),
  'fixtures/invite-trace-principal.trace.json': M('invite.trace', 'reject', {
    directory: [{ ...dir[0], principal: principalLan }], steps: trace.replayRefused.steps,
  }, 'forbidden_field'),
  'fixtures/invite-trace-bad-result.trace.json': M('invite.trace', 'reject', {
    directory: [dir[0]], steps: [{ do: 'invite', request: 'r1', admin: 'minh', handle: 'lan_nguyen', expect: { result: 'not_found' } }],
  }, 'variant'),
}

// ---------------------------------------------------------------- the pack
function pack() {
  const sources = [
    ['atum.company-workspace/1', 'spec/company-workspace/v1', sha256(v1Readme), 'README bytes (readme-only pack; spec/team-space/v1 pins the same bytes)'],
    ['atum.team-space/1', TEAM_SPACE_REMOVAL_SOURCE, readPin(TEAM_SPACE_REMOVAL_SOURCE), 'pack digest'],
    ['atum.company-channels/1', 'spec/company-channels/v1', readPin('spec/company-channels/v1'), 'pack digest'],
    ['atum.company-channel-rooms/1', 'spec/company-channel-rooms/v1', readPin('spec/company-channel-rooms/v1'), 'pack digest'],
    ['atum.account-deletion/1', 'spec/account-deletion/v1', readPin('spec/account-deletion/v1'), 'pack digest'],
  ]
  const entries = Object.entries(fixtures).map(([file, f]) => ({
    file, ...(f.message ? { message: f.message } : { machine: f.machine }), expect: f.expect, ...(f.violation ? { violation: f.violation } : {}),
  })).sort((a, b) => compare(a.file, b.file))
  const contract = {
    contract_id: 'atum.company-workspace',
    version: '1.1',
    status: 'frozen',
    pack_files: ['README.md', 'contract.json', ...entries.map(e => e.file)].sort(compare),
    row: 'B19 S1: humans-only Team Space contract (handle invite, leave and removal, member projection, default channel, pilot admission)',
    providers: ['Atum platform company authority and Shell native routes'],
    consumers: ['Atum desktop Team Space', 'Atum phone (read, send, accept, leave)', 'Atum account-deletion lane (service entry)'],
    base: {
      contract: 'atum.company-workspace/1', path: 'spec/company-workspace/v1', kind: 'readme_only', sha256: sha256(v1Readme),
      rule: 'v1 has no contract.json. Its wire is restated in this pack as v1.* types and messages, answered byte for byte as before whenever Atum-Company-Wire is absent',
    },
    dependencies: sources.slice(1).map(([contract_id, path, pin]) => ({ contract: contract_id, path, sha256: pin })),
    selection: {
      header: 'Atum-Company-Wire',
      value: '1.1',
      absent: 'company-workspace/1, byte for byte',
      unknown_value: '400 matrix_400, no effect',
      response_marker: { field: 'schemaVersion', v1: 1, v1_1: 2 },
      applies_to: ['list', 'read', 'create', 'invite', 'accept', 'remove-member', 'leave', 'create-project', 'project-member',
        'list-channels', 'read-channel', 'create-channel', 'archive-channel', 'restore-channel'],
      not_versioned_here: ['reserve-file', 'status-file', 'publish-file', 'download-file', 'project-sources', 'project-reader',
        'project-brief', 'project-brief-correction', 'wallet', 'funding'],
      v1_1_only_actions: ['leave'],
      probe: 'GET /api/matrix/v1/companies with the header: schemaVersion 2 means the server speaks 1.1, schemaVersion 1 means it does not',
      vary: 'Atum-Company-Wire',
    },
    routes: {
      'GET /api/matrix/v1/companies': { action: 'list', request: 'selector.headers', response: { '1': 'v1.list.response', '1.1': 'list.response' } },
      'POST /api/matrix/v1/companies': { action: 'create', request: { '1': 'v1.create.request', '1.1': 'v1.create.request' }, response: { '1': 'v1.snapshot.response', '1.1': 'snapshot.response' } },
      'GET /api/matrix/v1/companies/{companyId}': { action: 'read', response: { '1': 'v1.snapshot.response', '1.1': 'snapshot.response' } },
      'POST /api/matrix/v1/companies/{companyId}/invite': { action: 'invite', request: { '1': 'v1.invite.request', '1.1': 'invite.request' }, response: { '1': 'v1.snapshot.response', '1.1': 'snapshot.response' } },
      'POST /api/matrix/v1/companies/{companyId}/accept': { action: 'accept', request: { '1': 'v1.accept.request', '1.1': 'v1.accept.request' }, response: { '1': 'v1.snapshot.response', '1.1': 'snapshot.response' } },
      'POST /api/matrix/v1/companies/{companyId}/remove-member': { action: 'remove-member', request: { '1': 'v1.remove-member.request', '1.1': 'remove-member.request' }, response: { '1': 'v1.removal.response', '1.1': 'removal.response' } },
      'POST /api/matrix/v1/companies/{companyId}/leave': { action: 'leave', request: { '1.1': 'leave.request' }, response: { '1.1': 'leave.response' }, v1: '404 before authentication, as for any unknown action' },
      'POST /api/matrix/v1/companies/{companyId}/create-project': { action: 'create-project', request: { '1': 'v1.create.request', '1.1': 'v1.create.request' }, response: { '1': 'v1.snapshot.response', '1.1': 'snapshot.response' } },
      'POST /api/matrix/v1/companies/{companyId}/project-member': { action: 'project-member', request: { '1.1': 'project-member.request' }, response: { '1.1': 'snapshot.response' }, v1: 'unchanged: memberPrincipal, v1.snapshot.response' },
      'GET /api/matrix/v1/companies/{companyId}/channels': { action: 'list-channels', response: { '1.1': 'channel-directory.response' }, v1: 'unchanged: atum.company-channels/1' },
      'GET /api/matrix/v1/companies/{companyId}/channels/{channelId}': { action: 'read-channel', response: { '1.1': 'channel.snapshot' }, v1: 'unchanged: atum.company-channels/1' },
      'POST /api/matrix/v1/companies/{companyId}/channels': { action: 'create-channel', request: 'unchanged: atum.company-channels/1 channel_create_request', response: { '1.1': 'channel.snapshot' }, v1: 'unchanged: atum.company-channels/1' },
      'POST /api/matrix/v1/companies/{companyId}/channels/{channelId}/{archive|restore}': { action: 'archive-channel|restore-channel', request: 'unchanged: {requestId}', response: { '1.1': 'channel.snapshot' }, v1: 'unchanged: atum.company-channels/1' },
    },
    limits: {
      json_bytes: 4096,
      members_per_company: 100,
      companies_per_person: 100,
      companies_created_per_person: 10,
      snapshot_rows: 100,
      failed_handle_resolutions_per_admin: [{ window_seconds: 600, max: 10 }, { window_seconds: 86400, max: 50 }],
    },
    errors: {
      statuses: { '400': 'invalid', '401': 'authentication', '403': 'denied', '404': 'not_found', '409': 'conflict', '429': 'limit', '503': 'unavailable' },
      invite_target_unavailable: 'one status, body and header set for: handle not assigned, handle belongs to a non-person or an ineligible person, person already invited/active/revoking, person at their membership cap',
      invite_lookup_limited: 'Retry-After seconds; answered for every handle once the admin\'s failure budget is spent',
      company_creation_closed: 'create by a person the pilot admission does not allow',
      last_admin: 'leave or remove would leave members without an active admin',
    },
    identity_projection: {
      member_ref: '32 random bytes, base64url (43 characters), stored per (company, principal) in a private table at first invitation and reused on readmission; stable across readmission, unlinkable to the principal, the Matrix ID or another company without database access, with no key to manage or rotate',
      principal_on_1_1_wire: 'never, in any request or response of this pack',
      principal_on_1_wire: 'unchanged: members[].principal, channel memberPrincipals and project memberPrincipals, to the audiences that receive them today',
      principal_elsewhere: 'public-handles lookup answers the holder\'s principal for an assigned handle; a Matrix ID is visible to every member of a shared room. This pack claims neither is secret',
      audiences: {
        active_member: 'active rows only; handle, displayName, avatarUri, role, self',
        admin: 'invited, active and revoking rows with the same fields; removed rows keep memberRef, role and state only; at most 100 member rows, live rows first, then the newest removed rows, so the row cap never hides a live person',
        invitee: 'the invitation and the inviter\'s handle and displayName while the inviter is an active member; nothing about other members',
        other: 'nothing',
      },
      fields: {
        handle: 'the current alias, or null; changes when the person renames',
        displayName: 'the person\'s Matrix profile name, or null; text only',
        avatarUri: 'the person\'s Matrix profile avatar mxc URI, present only when one is set',
      },
    },
    invite: {
      order: ['authenticate the caller', 'caller is an active admin of the company, else 403 as in v1', 'replay lookup by actor and requestId',
        'failure budget, else 429 invite_lookup_limited', 'handle grammar, else 400', 'resolve the current assignment of the handle',
        'eligibility', 'bind the request to the resolved person and insert the invitation'],
      eligibility: 'an active human on the company\'s issuer who is not invited, active or revoking in this company and is under their own membership cap; a removed person is eligible (readmission)',
      refusal: 'every failure after grammar is one 404 invite_target_unavailable and counts against the admin\'s failure budget; successes do not',
      binding: 'a successful request stores operation, company, role, the normalized handle and the first resolved person',
      replay: 'same requestId, same normalized handle and role: answered from the stored person, never re-resolved; a different handle or role: 409; a request that failed resolution stores nothing',
      normalization: 'a leading @ is dropped and letters fold to lower case',
    },
    admission: {
      decided_by: 'server',
      modes: ['allow_list', 'public'],
      current: 'allow_list',
      public_requires: 'the account-deletion service entry of the revocation core is live (S7)',
      refusal: { status: 403, error: 'matrix_403', reason: 'company_creation_closed' },
      hint: 'list.canCreate, advisory only',
      replay: 'a replayed create that already succeeded is answered; admission is not re-evaluated',
    },
    default_channel: {
      systemKey: 'default',
      displayName: 'general',
      localized_by: 'clients, for systemKey default only',
      seeded_by: 'create, in its transaction, for both wires',
      idempotency: 'a replayed create returns the same company and the same defaultChannelId; at most one default channel per company',
      archive: 'an ordinary channel; archive and restore apply with no special refusal',
    },
    revocation: {
      entries: ['leave', 'remove-member', 'account-deletion'],
      states: 'active|invited -> revoking -> removed',
      authority_ends: 'in the transaction that records revoking',
      removed_after: 'the room manager has witnessed the ban in every registered channel room (atum.company-channel-rooms/1 bannedHumanPrincipals); a person in no room is removed in the same operation',
      blockers: { leave: 'last_admin', 'remove-member': 'last_admin', 'account-deletion': 'company_owner_with_members' },
      retire: 'the last active member leaving retires the company: invitations withdrawn, channels archived, caps released, never reactivated',
      replay: 'a leave replay is answered from the stored request of the same actor and requestId even after the actor has stopped being a member; every other replay re-authorizes the actor first',
      self_removal: 'remove-member naming the caller\'s own memberRef is 400; leave is the only self path',
      readmission: 'a fresh invitation to a removed person, same membership row and memberRef, same channel rooms, no project grant restored',
    },
    invariants: [],
    types,
    directions,
    messages,
    state_machines: stateMachines,
    fixtures: entries,
  }
  // Key order mirrors other packs: id/version/status/pack_files first, then the rest.
  const readme = readFileSync(join(here, 'readme-1.1.md'), 'utf8')
    .replaceAll('{{V1_README_SHA256}}', sha256(v1Readme))
  const files = new Map([['README.md', Buffer.from(readme, 'utf8')], ['contract.json', Buffer.from(json(contract), 'utf8')]])
  for (const [file, f] of Object.entries(fixtures)) files.set(file, Buffer.from(json(f.value), 'utf8'))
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
const ordered = [...files.entries()].sort(([left], [right]) => compare(left, right))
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
else console.log(`${check ? 'checked' : 'wrote'} atum.company-workspace/1.1 sha256=${expected.get('PINNED-SHA256').toString('utf8').trim()}`)
