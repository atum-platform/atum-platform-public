// Authoring check/generator for `atum.company-workspace/1.2` (B19 S5 invite links).
// It writes the data-only pack (`v1.2/`, README prose in readme-1.2.md) and --check proves no
// byte drifted. The relations the data checkers cannot express live in
// spec/_tools/company_workspace_1_2_contract.test.mjs.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const repo = join(here, '..', '..')
const targetDir = join(here, 'v1.2')
const baseDir = join(here, 'v1.1')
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
const integer = (min, max) => ({ type: 'integer', min, max })

// ---------------------------------------------------------------- pinned base (re-derived from disk)
const basePin = readFileSync(join(baseDir, 'PINNED-SHA256'), 'utf8').trim()
const baseContract = JSON.parse(readFileSync(join(baseDir, 'contract.json'), 'utf8'))
if (baseContract.contract_id !== 'atum.company-workspace' || baseContract.version !== '1.1') {
  throw new Error('spec/company-workspace/v1.1 is not atum.company-workspace/1.1')
}
if (basePin !== digest(baseContract.pack_files.map(file => [file, readFileSync(join(baseDir, file))]))) {
  throw new Error('spec/company-workspace/v1.1 does not match its PINNED-SHA256')
}

// ---------------------------------------------------------------- the contract
// One named constant for the owner-confirmed default: change it here only.
const DEFAULT_MAX_USES = 10
const LIVE_LINKS_PER_COMPANY = 20
const CREATIONS_PER_ADMIN_PER_HOUR = 10

const types = {
  uuid: { type: 'string', min: 36, max: 36, pattern: '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}' },
  epoch: integer(0, 9007199254740991),
  member_ref: { type: 'string', min: 43, max: 43, pattern: '[A-Za-z0-9_-]{43}' },
  company_name: { type: 'string', min: 1, max: 120 },
  profile_name: { type: 'string', min: 1, max: 120 },
  handle: { type: 'string', min: 3, max: 32, pattern: '[a-z][a-z0-9_]{2,31}' },
  token: { type: 'string', min: 43, max: 128, pattern: '[A-Za-z0-9_-]{43,128}' },
  link_url: { type: 'string', min: 60, max: 512, pattern: 'https://[a-z0-9][a-z0-9.-]{0,252}/j/[A-Za-z0-9_-]{43,128}' },
  role_member: constant('member'),
  link_state: enumOf(['active', 'exhausted', 'expired', 'revoked']),
  membership_state: enumOf(['invited', 'active', 'revoking', 'removed']),
  max_uses: integer(1, 100),
  uses: integer(0, 100),
  remaining: integer(0, 100),

  // ----- the link projection
  link_detail: object({
    id: ref('uuid'), companyId: ref('uuid'), role: ref('role_member'), state: ref('link_state'),
    createdAt: ref('epoch'), expiresAt: ref('epoch'), maxUses: ref('max_uses'), uses: ref('uses'),
    url: ref('link_url'),
  }),
  link_summary: object({
    id: ref('uuid'), role: ref('role_member'), state: ref('link_state'),
    createdAt: ref('epoch'), expiresAt: ref('epoch'), maxUses: ref('max_uses'), uses: ref('uses'),
  }),
  company_ref: object({ id: ref('uuid'), displayName: ref('company_name') }),
  inviter: object({ handle: nullable(ref('handle')), displayName: nullable(ref('profile_name')) }),

  // ----- requests
  create_request: object(
    { requestId: ref('uuid'), role: ref('role_member') },
    { expiresInSeconds: integer(3600, 2592000), maxUses: ref('max_uses') },
  ),
  revoke_request: object({ requestId: ref('uuid') }),
  preview_request: object({ token: ref('token') }),
  redeem_request: object({ requestId: ref('uuid'), token: ref('token') }),

  // ----- answers
  create_first_response: object({ schemaVersion: constant(3), replayed: constant(false), link: ref('link_detail') }),
  create_replay_response: object({ schemaVersion: constant(3), replayed: constant(true), link: ref('link_summary') }),
  create_response: oneOf(ref('create_first_response'), ref('create_replay_response')),
  list_response: object({ schemaVersion: constant(3), links: array(ref('link_summary'), { max: 100, unique: true }) }),
  revoke_response: object({
    schemaVersion: constant(3), linkId: ref('uuid'), state: constant('revoked'), revokedAt: ref('epoch'), replayed: bool,
  }),
  preview_response: object({
    schemaVersion: constant(3), company: ref('company_ref'), role: ref('role_member'), inviter: ref('inviter'),
    expiresAt: ref('epoch'), maxUses: ref('max_uses'), usesRemaining: ref('remaining'),
  }),
  redeem_link: object({
    id: ref('uuid'), maxUses: ref('max_uses'), usesRemaining: ref('remaining'),
    consumedNow: bool, replayed: bool,
  }),
  redeem_response: object({
    schemaVersion: constant(3), companyId: ref('uuid'), memberRef: ref('member_ref'), role: ref('role_member'),
    state: constant('active'), link: ref('redeem_link'),
  }),

  // ----- errors: closed bodies, one refusal for every unusable link
  error_plain: object({ error: enumOf(['matrix_400', 'matrix_401', 'matrix_403', 'matrix_404', 'matrix_409', 'matrix_429', 'matrix_503']) }),
  error_unavailable: object({ error: constant('matrix_404'), details: object({ reason: constant('invite_link_unavailable') }) }),
  error_limit: object({ error: constant('matrix_409'), details: object({ reason: constant('invite_link_limit_reached') }) }),
  error_rate: object({ error: constant('matrix_429'), details: object({ reason: constant('invite_link_rate_limited') }) }),
  error_response: oneOf(ref('error_plain'), ref('error_unavailable'), ref('error_limit'), ref('error_rate')),

  // ----- the link lifecycle as a provider must store it
  link_machine: object({ steps: array(ref('link_step'), { min: 1, max: 8 }) }),
  link_step: object({ from: ref('link_state'), to: ref('link_state'), event: enumOf(['uses_exhausted', 'expires', 'revoke']) }),

  // ----- reference traces (a reference interpreter in spec/_tools replays them)
  trace_link: object({ maxUses: ref('max_uses'), expiresInSeconds: integer(3600, 2592000) }),
  trace_person: { type: 'string', min: 1, max: 16, pattern: '[a-z][a-z0-9_]{0,15}' },
  trace_request: { type: 'string', min: 1, max: 16, pattern: '[a-z][a-z0-9_]{0,15}' },
  trace_preview_expect: oneOf(object({ result: constant('preview') }), object({ result: constant('unavailable') })),
  trace_redeem_joined: object({ result: constant('joined'), usesRemaining: ref('remaining'), consumedNow: constant(true) }),
  trace_redeem_accepted: object({ result: constant('joined'), usesRemaining: ref('remaining'), consumedNow: constant(false) }),
  trace_redeem_replayed: object({ result: constant('replayed'), usesRemaining: ref('remaining'), consumedNow: constant(false) }),
  trace_redeem_member: object({ result: constant('already_member'), usesRemaining: ref('remaining'), consumedNow: constant(false) }),
  trace_redeem_unavailable: object({ result: constant('unavailable') }),
  trace_redeem_conflict: object({ result: constant('conflict') }),
  trace_redeem_expect: oneOf(
    ref('trace_redeem_joined'), ref('trace_redeem_accepted'), ref('trace_redeem_replayed'), ref('trace_redeem_member'),
    ref('trace_redeem_unavailable'), ref('trace_redeem_conflict'),
  ),
  trace_create_expect: oneOf(
    object({ result: constant('created') }), object({ result: constant('replayed') }),
    object({ result: constant('denied') }), object({ result: constant('conflict') }),
    object({ result: constant('limited') }),
  ),
  trace_revoke_expect: oneOf(
    object({ result: constant('revoked') }), object({ result: constant('denied') }), object({ result: constant('conflict') }),
  ),
  trace_result: oneOf(ref('trace_redeem_expect'), ref('trace_revoke_expect')),
  trace_link_label: { type: 'string', min: 1, max: 16, pattern: '[a-z][a-z0-9_]{0,15}' },
  trace_step_preview: object({ do: constant('preview'), person: ref('trace_person'), expect: ref('trace_preview_expect') }),
  trace_step_redeem: object({
    do: constant('redeem'), request: ref('trace_request'), person: ref('trace_person'), expect: ref('trace_redeem_expect'),
  }, { linkLabel: ref('trace_link_label') }),
  trace_step_revoke: object({
    do: constant('revoke'), request: ref('trace_request'), admin: ref('trace_person'), expect: ref('trace_revoke_expect'),
  }),
  trace_step_create: object({
    do: constant('create'), request: ref('trace_request'), admin: ref('trace_person'), expect: ref('trace_create_expect'),
  }, { expiresInSeconds: integer(3600, 2592000), maxUses: ref('max_uses') }),
  trace_step_demote: object({ do: constant('demote'), person: ref('trace_person') }),
  trace_step_role: object({ do: constant('role'), person: ref('trace_person'), role: enumOf(['admin', 'member']) }),
  trace_step_live_links: object({ do: constant('live_links'), count: integer(0, 20) }),
  trace_step_advance: object({ do: constant('advance'), seconds: integer(1, 2592000) }),
  trace_step_membership: object({
    do: constant('membership'), person: ref('trace_person'), state: ref('membership_state'),
  }),
  trace_operation_redeem: object({ do: constant('redeem'), request: ref('trace_request'), person: ref('trace_person') }),
  trace_operation_revoke: object({ do: constant('revoke'), request: ref('trace_request'), admin: ref('trace_person') }),
  trace_operation: oneOf(ref('trace_operation_redeem'), ref('trace_operation_revoke')),
  trace_serialization: object({
    order: array(integer(0, 1), { min: 2, max: 2, unique: true }),
    results: array(ref('trace_result'), { min: 2, max: 2 }),
  }),
  trace_step_race: object({
    do: constant('race'),
    operations: array(ref('trace_operation'), { min: 2, max: 2 }),
    serializations: array(ref('trace_serialization'), { min: 2, max: 2 }),
  }),
  trace_step: oneOf(
    ref('trace_step_preview'), ref('trace_step_redeem'), ref('trace_step_revoke'), ref('trace_step_create'),
    ref('trace_step_demote'), ref('trace_step_role'), ref('trace_step_live_links'), ref('trace_step_advance'),
    ref('trace_step_membership'), ref('trace_step_race'),
  ),
  link_trace: object(
    { link: ref('trace_link'), steps: array(ref('trace_step'), { min: 1, max: 32 }) },
    { note: { type: 'string', min: 1, max: 1000 } },
  ),
}

const directions = {
  native_to_platform_v1_2: {
    from: 'authenticated native client', to: 'Atum platform (Atum-Company-Wire: 1.2)',
    forbidden_fields: [
      'actor*', 'owner*', 'payer*', '*principal*', '*Generation', 'roomId', 'manager*', 'agent*', 'controller',
      'userId', 'mxid',
    ],
  },
  platform_to_native_v1_2: {
    from: 'Atum platform', to: 'authenticated native client (Atum-Company-Wire: 1.2)',
    forbidden_fields: [
      '*principal*', '*token*', 'credential', 'url', '*email*', 'userId', 'mxid', 'matrixId', 'controller',
      'manager*', 'managerMasUser', 'payer',
    ],
  },
  platform_to_native_v1_2_create: {
    from: 'Atum platform', to: 'authenticated native client (Atum-Company-Wire: 1.2), the one answer that projects a link',
    forbidden_fields: [
      '*principal*', '*token*', 'credential', '*email*', 'userId', 'mxid', 'matrixId', 'controller',
      'manager*', 'managerMasUser', 'payer',
    ],
  },
  test_trace: {
    from: 'conformance trace', to: 'reference interpreter and provider tests',
    forbidden_fields: ['*principal*', '*token*'],
  },
}

const messages = {
  'invite-link.create.request': { direction: 'native_to_platform_v1_2', schema: ref('create_request') },
  'invite-link.create.response': { direction: 'platform_to_native_v1_2_create', schema: ref('create_response') },
  'invite-link.list.response': { direction: 'platform_to_native_v1_2', schema: ref('list_response') },
  'invite-link.revoke.request': { direction: 'native_to_platform_v1_2', schema: ref('revoke_request') },
  'invite-link.revoke.response': { direction: 'platform_to_native_v1_2', schema: ref('revoke_response') },
  'invite-link.preview.request': { direction: 'native_to_platform_v1_2', schema: ref('preview_request') },
  'invite-link.preview.response': { direction: 'platform_to_native_v1_2', schema: ref('preview_response') },
  'invite-link.redeem.request': { direction: 'native_to_platform_v1_2', schema: ref('redeem_request') },
  'invite-link.redeem.response': { direction: 'platform_to_native_v1_2', schema: ref('redeem_response') },
  'invite-link.error.response': { direction: 'platform_to_native_v1_2', schema: ref('error_response') },
  'invite-link.trace': { direction: 'test_trace', schema: ref('link_trace') },
}

const stateMachines = {
  invite_link: {
    states: ['active', 'exhausted', 'expired', 'revoked'],
    initial: ['active'],
    terminal: ['revoked'],
    transitions: [
      ['active', 'exhausted', 'uses_exhausted'],
      ['active', 'expired', 'expires'],
      ['active', 'revoked', 'revoke'],
      ['exhausted', 'expired', 'expires'],
      ['exhausted', 'revoked', 'revoke'],
      ['expired', 'revoked', 'revoke'],
    ],
  },
}

const invariants = [
  { id: 'create.expires_after_creation', message: 'invite-link.create.response', op: 'le', left: 'link.createdAt', right: ['link.expiresAt'] },
  { id: 'create.uses_within_cap', message: 'invite-link.create.response', op: 'le', left: 'link.uses', right: ['link.maxUses'] },
  { id: 'preview.remaining_within_cap', message: 'invite-link.preview.response', op: 'le', left: 'usesRemaining', right: ['maxUses'] },
  { id: 'redeem.remaining_within_cap', message: 'invite-link.redeem.response', op: 'le', left: 'link.usesRemaining', right: ['link.maxUses'] },
]

// ---------------------------------------------------------------- fixture values
const ids = n => `1c200000-0000-4000-8000-${String(n).padStart(12, '0')}`
const co = ids(1), link1 = ids(2), link2 = ids(3), link3 = ids(4), link4 = ids(5), req1 = ids(6), req2 = ids(7), link5 = ids(8)
const T0 = 1792540800
const DAY = 86400
const WEEK = 7 * DAY
const T1 = T0 + DAY
const T7 = T0 + WEEK
const token = label => createHash('sha256').update(`atum.company-workspace/1.2 invite link ${label}`).digest('base64url')
const R = label => createHash('sha256').update(`atum.company-workspace/1.2 member ${label}`).digest('base64url')
const url = label => `https://atumplatform.com/j/${token(label)}`
const summary = (id, state, maxUses, uses, expiresAt = T7) =>
  ({ id, role: 'member', state, createdAt: T0, expiresAt, maxUses, uses })
const unavailable = { error: 'matrix_404', details: { reason: 'invite_link_unavailable' } }
const created = (uses = 0) => ({
  schemaVersion: 3,
  replayed: false,
  link: {
    id: link1, companyId: co, role: 'member', state: 'active', createdAt: T0, expiresAt: T7,
    maxUses: 5, uses, url: url('primary'),
  },
})
// The raw token is never stored, so a replay answers the metadata with no url.
const createdReplay = (uses = 0) => ({ schemaVersion: 3, replayed: true, link: summary(link1, 'active', 5, uses) })
const redeem = (consumedNow, replayed, usesRemaining = 4) => ({
  schemaVersion: 3, companyId: co, memberRef: R('lan'), role: 'member', state: 'active',
  link: { id: link1, maxUses: 5, usesRemaining, consumedNow, replayed },
})

// ---------------------------------------------------------------- traces
const traces = {
  redeem: {
    link: { maxUses: 5, expiresInSeconds: WEEK },
    steps: [
      { do: 'preview', person: 'lan', expect: { result: 'preview' } },
      { do: 'redeem', request: 'r1', person: 'lan', expect: { result: 'joined', usesRemaining: 4, consumedNow: true } },
      { do: 'redeem', request: 'r2', person: 'lan', expect: { result: 'already_member', usesRemaining: 4, consumedNow: false } },
    ],
  },
  replay: {
    link: { maxUses: 5, expiresInSeconds: WEEK },
    steps: [
      { do: 'preview', person: 'lan', expect: { result: 'preview' } },
      { do: 'redeem', request: 'r1', person: 'lan', expect: { result: 'joined', usesRemaining: 4, consumedNow: true } },
      { do: 'redeem', request: 'r1', person: 'lan', expect: { result: 'replayed', usesRemaining: 4, consumedNow: false } },
      { do: 'redeem', request: 'r1', person: 'lan', expect: { result: 'replayed', usesRemaining: 4, consumedNow: false } },
    ],
  },
  replayAfterRevoke: {
    link: { maxUses: 5, expiresInSeconds: WEEK },
    steps: [
      { do: 'redeem', request: 'r1', person: 'lan', expect: { result: 'joined', usesRemaining: 4, consumedNow: true } },
      { do: 'revoke', request: 'v1', admin: 'minh', expect: { result: 'revoked' } },
      { do: 'redeem', request: 'r1', person: 'lan', expect: { result: 'replayed', usesRemaining: 4, consumedNow: false } },
      { do: 'redeem', request: 'r2', person: 'bao', expect: { result: 'unavailable' } },
    ],
  },
  replayAfterRemoval: {
    link: { maxUses: 5, expiresInSeconds: WEEK },
    note: 'Person eligibility is checked before replay lookup: after removal, replaying the formerly successful r1 returns the same uniform unavailable response as a fresh redemption and discloses no stored receipt.',
    steps: [
      { do: 'redeem', request: 'r1', person: 'lan', expect: { result: 'joined', usesRemaining: 4, consumedNow: true } },
      { do: 'membership', person: 'lan', state: 'removed' },
      { do: 'redeem', request: 'r1', person: 'lan', expect: { result: 'unavailable' } },
    ],
  },
  exhaustionRace: {
    link: { maxUses: 1, expiresInSeconds: WEEK },
    steps: [
      {
        do: 'race',
        operations: [
          { do: 'redeem', request: 'r1', person: 'lan' },
          { do: 'redeem', request: 'r2', person: 'bao' },
        ],
        serializations: [
          { order: [0, 1], results: [{ result: 'joined', usesRemaining: 0, consumedNow: true }, { result: 'unavailable' }] },
          { order: [1, 0], results: [{ result: 'unavailable' }, { result: 'joined', usesRemaining: 0, consumedNow: true }] },
        ],
      },
    ],
  },
  revokeRace: {
    link: { maxUses: 5, expiresInSeconds: WEEK },
    steps: [
      {
        do: 'race',
        operations: [
          { do: 'redeem', request: 'r1', person: 'lan' },
          { do: 'revoke', request: 'v1', admin: 'minh' },
        ],
        serializations: [
          { order: [0, 1], results: [{ result: 'joined', usesRemaining: 4, consumedNow: true }, { result: 'revoked' }] },
          { order: [1, 0], results: [{ result: 'unavailable' }, { result: 'revoked' }] },
        ],
      },
    ],
  },
  expiry: {
    link: { maxUses: 5, expiresInSeconds: 3600 },
    steps: [
      { do: 'preview', person: 'lan', expect: { result: 'preview' } },
      { do: 'advance', seconds: 3599 },
      { do: 'preview', person: 'lan', expect: { result: 'preview' } },
      { do: 'advance', seconds: 1 },
      { do: 'preview', person: 'lan', expect: { result: 'unavailable' } },
      { do: 'redeem', request: 'r1', person: 'lan', expect: { result: 'unavailable' } },
    ],
  },
  pendingRemoval: {
    link: { maxUses: 5, expiresInSeconds: WEEK },
    steps: [
      { do: 'redeem', request: 'r1', person: 'lan', expect: { result: 'joined', usesRemaining: 4, consumedNow: true } },
      { do: 'membership', person: 'lan', state: 'revoking' },
      { do: 'preview', person: 'lan', expect: { result: 'unavailable' } },
      { do: 'redeem', request: 'r2', person: 'lan', expect: { result: 'unavailable' } },
    ],
  },
  invitedExisting: {
    link: { maxUses: 5, expiresInSeconds: WEEK },
    note: 'Redeeming while a 1.3 direct invitation is pending atomically accepts that invitation attempt; the attempt becomes terminal accepted and the link consumes no use.',
    steps: [
      { do: 'membership', person: 'lan', state: 'invited' },
      { do: 'redeem', request: 'r1', person: 'lan', expect: { result: 'joined', usesRemaining: 5, consumedNow: false } },
      { do: 'redeem', request: 'r2', person: 'bao', expect: { result: 'joined', usesRemaining: 4, consumedNow: true } },
    ],
  },
  removedRefused: {
    link: { maxUses: 5, expiresInSeconds: WEEK },
    note: 'A removed person gets no oracle from either surface: preview and redeem both answer the uniform unavailable, with no company name, inviter, expiry or liveness.',
    steps: [
      { do: 'redeem', request: 'r1', person: 'lan', expect: { result: 'joined', usesRemaining: 4, consumedNow: true } },
      { do: 'membership', person: 'lan', state: 'removed' },
      { do: 'preview', person: 'lan', expect: { result: 'unavailable' } },
      { do: 'redeem', request: 'r2', person: 'lan', expect: { result: 'unavailable' } },
    ],
  },
  crossActor: {
    link: { maxUses: 5, expiresInSeconds: WEEK },
    steps: [
      { do: 'redeem', request: 'r1', person: 'lan', expect: { result: 'joined', usesRemaining: 4, consumedNow: true } },
      { do: 'redeem', request: 'r1', person: 'bao', expect: { result: 'conflict' } },
      { do: 'redeem', request: 'r2', person: 'bao', expect: { result: 'joined', usesRemaining: 3, consumedNow: true } },
    ],
  },
  authority: {
    link: { maxUses: 5, expiresInSeconds: WEEK },
    note: 'Create and revoke replay scope is (actor, requestId) for an active admin: minh creates c1, linh is a conflict on c1, minh replays c1; minh revokes v0 and linh is a conflict on v0; then a demoted and a revoking admin are denied on every call including replays.',
    steps: [
      { do: 'create', request: 'c1', admin: 'minh', expect: { result: 'created' } },
      { do: 'create', request: 'c1', admin: 'linh', expect: { result: 'conflict' } },
      { do: 'create', request: 'c1', admin: 'minh', expect: { result: 'replayed' } },
      { do: 'revoke', request: 'v0', admin: 'minh', expect: { result: 'revoked' } },
      { do: 'revoke', request: 'v0', admin: 'linh', expect: { result: 'conflict' } },
      { do: 'demote', person: 'minh' },
      { do: 'create', request: 'c1', admin: 'minh', expect: { result: 'denied' } },
      { do: 'create', request: 'c2', admin: 'minh', expect: { result: 'denied' } },
      { do: 'revoke', request: 'v1', admin: 'minh', expect: { result: 'denied' } },
      { do: 'membership', person: 'linh', state: 'revoking' },
      { do: 'create', request: 'c1', admin: 'linh', expect: { result: 'denied' } },
      { do: 'create', request: 'c3', admin: 'linh', expect: { result: 'denied' } },
      { do: 'revoke', request: 'v2', admin: 'linh', expect: { result: 'denied' } },
    ],
  },
  capAuthority: {
    link: { maxUses: 5, expiresInSeconds: WEEK },
    note: 'Authorization is checked before the live-link cap and the rate limit: a plain member at the 20-live-link cap is denied with 403 and never learns the cap was reached; an active admin at the same cap is limited with 409 invite_link_limit_reached.',
    steps: [
      { do: 'live_links', count: 20 },
      { do: 'role', person: 'minh', role: 'member' },
      { do: 'create', request: 'c1', admin: 'minh', expect: { result: 'denied' } },
      { do: 'create', request: 'c2', admin: 'linh', expect: { result: 'limited' } },
    ],
  },
  changedInput: {
    link: { maxUses: 5, expiresInSeconds: WEEK },
    note: 'A same-actor requestId reused with a different effective input is a 409 conflict and changes nothing: create maxUses 5, then 8, then a different expiry, and redeem with linkLabel a then b. Two linkLabels are two different tokens; a label is trace-local and never bearer material.',
    steps: [
      { do: 'create', request: 'c1', admin: 'minh', maxUses: 5, expect: { result: 'created' } },
      { do: 'create', request: 'c1', admin: 'minh', maxUses: 8, expect: { result: 'conflict' } },
      { do: 'create', request: 'c1', admin: 'minh', maxUses: 5, expiresInSeconds: 3600, expect: { result: 'conflict' } },
      { do: 'redeem', request: 'r1', person: 'lan', linkLabel: 'a', expect: { result: 'joined', usesRemaining: 4, consumedNow: true } },
      { do: 'redeem', request: 'r1', person: 'lan', linkLabel: 'b', expect: { result: 'conflict' } },
    ],
  },
  capacity: {
    link: { maxUses: 5, expiresInSeconds: WEEK },
    note: 'The company member cap (100) and the person ten-company cap are checked under a company-scoped lock, not only the link-row lock. Two concurrent redeems of distinct links at members_per_company - 1 admit at most one; this trace records one admitted join and the same cap rule applies across links.',
    steps: [
      { do: 'redeem', request: 'r1', person: 'lan', expect: { result: 'joined', usesRemaining: 4, consumedNow: true } },
    ],
  },
}

// path -> [message|machine, expect, value, violation?]
const M = (message, expect, value, violation) => ({ message, expect, value, violation })
const S = (machine, expect, steps, violation) => ({ machine, expect, value: { steps }, violation })
const step = (from, to, event) => ({ from, to, event })

const fixtures = {
  // ---- create
  'fixtures/invite-link.create.request.json': M('invite-link.create.request', 'accept', {
    requestId: req1, role: 'member', expiresInSeconds: WEEK, maxUses: 5,
  }),
  'fixtures/invite-link.create-defaults.request.json': M('invite-link.create.request', 'accept', {
    requestId: req1, role: 'member',
  }),
  'fixtures/invite-link.create-missing-request.request.json': M('invite-link.create.request', 'reject', {
    role: 'member',
  }, 'missing'),
  'fixtures/invite-link.create-missing-role.request.json': M('invite-link.create.request', 'reject', {
    requestId: req1,
  }, 'missing'),
  'fixtures/invite-link.create-role.request.json': M('invite-link.create.request', 'reject', {
    requestId: req1, role: 'admin', maxUses: 5,
  }, 'const'),
  'fixtures/invite-link.create-token.request.json': M('invite-link.create.request', 'reject', {
    requestId: req1, role: 'member', token: token('client-chosen'),
  }, 'unknown_field'),
  'fixtures/invite-link.create-uses.request.json': M('invite-link.create.request', 'reject', {
    requestId: req1, role: 'member', maxUses: 0,
  }, 'bound'),
  'fixtures/invite-link.create.response.json': M('invite-link.create.response', 'accept', created()),
  'fixtures/invite-link.create-defaults.response.json': M('invite-link.create.response', 'accept', {
    schemaVersion: 3,
    replayed: false,
    link: {
      id: link5, companyId: co, role: 'member', state: 'active', createdAt: T0, expiresAt: T7,
      maxUses: DEFAULT_MAX_USES, uses: 0, url: url('defaults'),
    },
  }),
  'fixtures/invite-link.create-replay.response.json': M('invite-link.create.response', 'accept', createdReplay(2)),
  'fixtures/invite-link.create-overused.response.json': M('invite-link.create.response', 'reject', createdReplay(6), 'invariant'),
  'fixtures/invite-link.create-before.response.json': M('invite-link.create.response', 'reject', {
    ...created(), link: { ...created().link, expiresAt: T0 - 1 },
  }, 'invariant'),

  // ---- list
  'fixtures/invite-link.list.response.json': M('invite-link.list.response', 'accept', {
    schemaVersion: 3,
    links: [
      summary(link1, 'active', 5, 2),
      summary(link2, 'exhausted', 3, 3),
      summary(link3, 'expired', 5, 1, T1),
      summary(link4, 'revoked', 10, 0),
    ],
  }),
  'fixtures/invite-link.list-empty.response.json': M('invite-link.list.response', 'accept', { schemaVersion: 3, links: [] }),
  'fixtures/invite-link.list-url.response.json': M('invite-link.list.response', 'reject', {
    schemaVersion: 3, links: [summary(link1, 'active', 5, 2), { ...summary(link2, 'active', 5, 0), url: url('leak') }],
  }, 'unknown_field'),
  'fixtures/invite-link.list-token.response.json': M('invite-link.list.response', 'reject', {
    schemaVersion: 3, links: [{ ...summary(link1, 'active', 5, 2), token: token('leak') }],
  }, 'forbidden_field'),
  'fixtures/invite-link.list-1.1.response.json': M('invite-link.list.response', 'reject', {
    schemaVersion: 2, links: [summary(link1, 'active', 5, 2)],
  }, 'const'),

  // ---- revoke
  'fixtures/invite-link.revoke.request.json': M('invite-link.revoke.request', 'accept', { requestId: req2 }),
  'fixtures/invite-link.revoke-missing.request.json': M('invite-link.revoke.request', 'reject', {}, 'missing'),
  'fixtures/invite-link.revoke-target.request.json': M('invite-link.revoke.request', 'reject', {
    requestId: req2, linkId: link1,
  }, 'unknown_field'),
  'fixtures/invite-link.revoke.response.json': M('invite-link.revoke.response', 'accept', {
    schemaVersion: 3, linkId: link1, state: 'revoked', revokedAt: T1, replayed: false,
  }),
  'fixtures/invite-link.revoke-replay.response.json': M('invite-link.revoke.response', 'accept', {
    schemaVersion: 3, linkId: link1, state: 'revoked', revokedAt: T1, replayed: true,
  }),
  'fixtures/invite-link.revoke-active.response.json': M('invite-link.revoke.response', 'reject', {
    schemaVersion: 3, linkId: link1, state: 'active', revokedAt: T1, replayed: false,
  }, 'const'),

  // ---- preview
  'fixtures/invite-link.preview.request.json': M('invite-link.preview.request', 'accept', { token: token('primary') }),
  'fixtures/invite-link.preview-missing.request.json': M('invite-link.preview.request', 'reject', {}, 'missing'),
  'fixtures/invite-link.preview-short.request.json': M('invite-link.preview.request', 'reject', {
    token: token('primary').slice(0, 42),
  }, 'bound'),
  'fixtures/invite-link.preview-scoped.request.json': M('invite-link.preview.request', 'reject', {
    token: token('primary'), companyId: co,
  }, 'unknown_field'),
  'fixtures/invite-link.preview.response.json': M('invite-link.preview.response', 'accept', {
    schemaVersion: 3, company: { id: co, displayName: 'Công ty Atum' }, role: 'member',
    inviter: { handle: 'minh', displayName: 'Minh' }, expiresAt: T7, maxUses: 5, usesRemaining: 3,
  }),
  'fixtures/invite-link.preview-inviter-gone.response.json': M('invite-link.preview.response', 'accept', {
    schemaVersion: 3, company: { id: co, displayName: 'Công ty Atum' }, role: 'member',
    inviter: { handle: null, displayName: null }, expiresAt: T7, maxUses: 5, usesRemaining: 5,
  }),
  'fixtures/invite-link.preview-principal.response.json': M('invite-link.preview.response', 'reject', {
    schemaVersion: 3, company: { id: co, displayName: 'Công ty Atum' }, role: 'member',
    inviter: { handle: 'minh', displayName: 'Minh', principal: ids(0xa1) }, expiresAt: T7, maxUses: 5, usesRemaining: 5,
  }, 'forbidden_field'),
  'fixtures/invite-link.preview-url.response.json': M('invite-link.preview.response', 'reject', {
    schemaVersion: 3, company: { id: co, displayName: 'Công ty Atum' }, role: 'member',
    inviter: { handle: 'minh', displayName: 'Minh' }, expiresAt: T7, maxUses: 5, usesRemaining: 5, url: url('leak'),
  }, 'forbidden_field'),
  'fixtures/invite-link.preview-overused.response.json': M('invite-link.preview.response', 'reject', {
    schemaVersion: 3, company: { id: co, displayName: 'Công ty Atum' }, role: 'member',
    inviter: { handle: 'minh', displayName: 'Minh' }, expiresAt: T7, maxUses: 5, usesRemaining: 6,
  }, 'invariant'),

  // ---- redeem
  'fixtures/invite-link.redeem.request.json': M('invite-link.redeem.request', 'accept', {
    requestId: req1, token: token('primary'),
  }),
  'fixtures/invite-link.redeem-missing.request.json': M('invite-link.redeem.request', 'reject', {
    requestId: req1,
  }, 'missing'),
  'fixtures/invite-link.redeem-scoped.request.json': M('invite-link.redeem.request', 'reject', {
    requestId: req1, token: token('primary'), role: 'admin',
  }, 'unknown_field'),
  'fixtures/invite-link.redeem.response.json': M('invite-link.redeem.response', 'accept', redeem(true, false)),
  'fixtures/invite-link.redeem-replay.response.json': M('invite-link.redeem.response', 'accept', redeem(false, true)),
  'fixtures/invite-link.redeem-member.response.json': M('invite-link.redeem.response', 'accept', redeem(false, false)),
  'fixtures/invite-link.redeem-1.1.response.json': M('invite-link.redeem.response', 'reject', {
    ...redeem(true, false), schemaVersion: 2,
  }, 'const'),
  'fixtures/invite-link.redeem-overused.response.json': M('invite-link.redeem.response', 'reject', {
    ...redeem(true, false), link: { ...redeem(true, false).link, usesRemaining: 6 },
  }, 'invariant'),

  // ---- errors
  'fixtures/error-invite-link-unavailable.response.json': M('invite-link.error.response', 'accept', unavailable),
  'fixtures/error-invite-link-denied.response.json': M('invite-link.error.response', 'accept', { error: 'matrix_403' }),
  'fixtures/error-invite-link-limit.response.json': M('invite-link.error.response', 'accept', {
    error: 'matrix_409', details: { reason: 'invite_link_limit_reached' },
  }),
  'fixtures/error-invite-link-rate.response.json': M('invite-link.error.response', 'accept', {
    error: 'matrix_429', details: { reason: 'invite_link_rate_limited' },
  }),
  'fixtures/error-invite-link-cause.response.json': M('invite-link.error.response', 'reject', {
    error: 'matrix_404', details: { reason: 'invite_link_unavailable', cause: 'revoked' },
  }, 'variant'),
  'fixtures/error-invite-link-status.response.json': M('invite-link.error.response', 'reject', {
    error: 'matrix_409', details: { reason: 'invite_link_unavailable' },
  }, 'variant'),

  // ---- the link lifecycle
  'fixtures/invite-link-exhaust.sequence.json': S('invite_link', 'accept', [
    step('active', 'exhausted', 'uses_exhausted'), step('exhausted', 'revoked', 'revoke'),
  ]),
  'fixtures/invite-link-exhaust-expire.sequence.json': S('invite_link', 'accept', [
    step('active', 'exhausted', 'uses_exhausted'), step('exhausted', 'expired', 'expires'),
  ]),
  'fixtures/invite-link-expire.sequence.json': S('invite_link', 'accept', [
    step('active', 'expired', 'expires'), step('expired', 'revoked', 'revoke'),
  ]),
  'fixtures/invite-link-revoke.sequence.json': S('invite_link', 'accept', [step('active', 'revoked', 'revoke')]),
  'fixtures/invite-link-revoked-active.sequence.json': S('invite_link', 'reject', [
    step('active', 'revoked', 'revoke'), step('revoked', 'active', 'revoke'),
  ], 'transition'),
  'fixtures/invite-link-exhausted-active.sequence.json': S('invite_link', 'reject', [
    step('active', 'exhausted', 'uses_exhausted'), step('exhausted', 'active', 'uses_exhausted'),
  ], 'transition'),

  // ---- traces
  'fixtures/invite-link-redeem.trace.json': M('invite-link.trace', 'accept', traces.redeem),
  'fixtures/invite-link-replay.trace.json': M('invite-link.trace', 'accept', traces.replay),
  'fixtures/invite-link-replay-after-revoke.trace.json': M('invite-link.trace', 'accept', traces.replayAfterRevoke),
  'fixtures/invite-link-replay-after-removal.trace.json': M('invite-link.trace', 'accept', traces.replayAfterRemoval),
  'fixtures/invite-link-exhaustion-race.trace.json': M('invite-link.trace', 'accept', traces.exhaustionRace),
  'fixtures/invite-link-revoke-race.trace.json': M('invite-link.trace', 'accept', traces.revokeRace),
  'fixtures/invite-link-expiry.trace.json': M('invite-link.trace', 'accept', traces.expiry),
  'fixtures/invite-link-pending-removal.trace.json': M('invite-link.trace', 'accept', traces.pendingRemoval),
  'fixtures/invite-link-invite-existing.trace.json': M('invite-link.trace', 'accept', traces.invitedExisting),
  'fixtures/invite-link-removed-refused.trace.json': M('invite-link.trace', 'accept', traces.removedRefused),
  'fixtures/invite-link-cross-actor.trace.json': M('invite-link.trace', 'accept', traces.crossActor),
  'fixtures/invite-link-admin-authority.trace.json': M('invite-link.trace', 'accept', traces.authority),
  'fixtures/invite-link-cap-authority.trace.json': M('invite-link.trace', 'accept', traces.capAuthority),
  'fixtures/invite-link-changed-input.trace.json': M('invite-link.trace', 'accept', traces.changedInput),
  'fixtures/invite-link-capacity.trace.json': M('invite-link.trace', 'accept', traces.capacity),
  'fixtures/invite-link-trace-token.trace.json': M('invite-link.trace', 'reject', {
    link: { maxUses: 1, expiresInSeconds: WEEK },
    steps: [{ do: 'redeem', request: 'r1', person: 'lan', token: token('leak'), expect: { result: 'unavailable' } }],
  }, 'forbidden_field'),
}

// ---------------------------------------------------------------- the pack
function pack() {
  const entries = Object.entries(fixtures).map(([file, f]) => ({
    file, ...(f.message ? { message: f.message } : { machine: f.machine }), expect: f.expect, ...(f.violation ? { violation: f.violation } : {}),
  })).sort((a, b) => compare(a.file, b.file))
  const contract = {
    contract_id: 'atum.company-workspace',
    version: '1.2',
    status: 'frozen',
    pack_files: ['README.md', 'contract.json', ...entries.map(e => e.file)].sort(compare),
    row: 'B19 S5: admin-created invite links for humans-only Team Space (create, list, preview, redeem, revoke)',
    providers: ['Atum platform company authority and Shell native routes'],
    consumers: ['Atum desktop Team Space', 'Atum phone (invite-link redemption)', 'Atum web handoff page'],
    base: {
      contract: 'atum.company-workspace/1.1',
      path: 'spec/company-workspace/v1.1',
      kind: 'pack',
      sha256: basePin,
      rule: 'additive minor version: every 1.1 wire byte is kept and answered unchanged; this pack adds the invite-link actions selected by Atum-Company-Wire: 1.2 with schemaVersion 3 for its own messages. The 1.1 pack is not edited',
    },
    dependencies: [
      { contract: 'atum.company-workspace/1.1', path: 'spec/company-workspace/v1.1', sha256: basePin },
      { contract: 'atum.company-channels/1', path: 'spec/company-channels/v1', sha256: readFileSync(join(repo, 'spec/company-channels/v1/PINNED-SHA256'), 'utf8').trim() },
      { contract: 'atum.company-channel-rooms/1', path: 'spec/company-channel-rooms/v1', sha256: readFileSync(join(repo, 'spec/company-channel-rooms/v1/PINNED-SHA256'), 'utf8').trim() },
    ],
    selection: {
      header: 'Atum-Company-Wire',
      value: '1.2',
      accepted_values: { '1': 'company-workspace/1, byte for byte', '1.1': 'company-workspace/1.1, byte for byte', '1.2': 'company-workspace/1.1 plus the invite-link messages' },
      absent: 'company-workspace/1, byte for byte',
      unknown_value: '400 matrix_400, no effect',
      additivity: 'under 1.2 every 1.1 request and answer is byte-identical to its 1.1 answer, including schemaVersion 2; only the messages this pack adds carry schemaVersion 3',
      response_marker: { field: 'schemaVersion', v1: 1, v1_1: 2, v1_2: 3, scope: 'the invite-link messages of this pack' },
      applies_to: ['create-invite-link', 'list-invite-links', 'revoke-invite-link', 'preview-invite-link', 'redeem-invite-link',
        'list', 'read', 'create', 'invite', 'accept', 'remove-member', 'leave', 'create-project', 'project-member',
        'list-channels', 'read-channel', 'create-channel', 'archive-channel', 'restore-channel'],
      probe: 'POST /api/matrix/v1/invite-links/preview or GET /api/matrix/v1/companies/{companyId}/invite-links: a 1.1 server answers 404 before authentication',
      vary: 'Atum-Company-Wire',
      cache: 'no-store on every answer to a 1.2 request',
    },
    routes: {
      'POST /api/matrix/v1/companies/{companyId}/invite-links': {
        action: 'create-invite-link', request: { '1.2': 'invite-link.create.request' },
        response: { '1.2': 'invite-link.create.response' }, v1: '404 before authentication', '1.1': '404 before authentication',
      },
      'GET /api/matrix/v1/companies/{companyId}/invite-links': {
        action: 'list-invite-links', response: { '1.2': 'invite-link.list.response' },
        v1: '404 before authentication', '1.1': '404 before authentication',
      },
      'POST /api/matrix/v1/companies/{companyId}/invite-links/{linkId}/revoke': {
        action: 'revoke-invite-link', request: { '1.2': 'invite-link.revoke.request' },
        response: { '1.2': 'invite-link.revoke.response' }, v1: '404 before authentication', '1.1': '404 before authentication',
      },
      'POST /api/matrix/v1/invite-links/preview': {
        action: 'preview-invite-link', request: { '1.2': 'invite-link.preview.request' },
        response: { '1.2': 'invite-link.preview.response' }, v1: '404 before authentication', '1.1': '404 before authentication',
      },
      'POST /api/matrix/v1/invite-links/redeem': {
        action: 'redeem-invite-link', request: { '1.2': 'invite-link.redeem.request' },
        response: { '1.2': 'invite-link.redeem.response' }, v1: '404 before authentication', '1.1': '404 before authentication',
      },
    },
    token: {
      entropy: 'at least 32 bytes from a CSPRNG',
      encoding: 'base64url, 43 to 128 characters',
      generation: 'server-side only; a client never sends or chooses one',
      projection: 'only the first create answer (replayed false) carries it, inside link.url; a create replay, list, preview, redeem and revoke answer never does',
      at_rest: 'only a keyed hash of the token is stored (SHA-256 with a server-side pepper held outside the database, or an equivalent salted hash), keyed by link id; lookup compares in constant time; the raw token is never stored, logged or recoverable, so a database read, backup or replica yields no usable link',
      replay: 'because the raw token is not stored, a create replay cannot re-emit url: it answers the link metadata with replayed true and no url; an admin who lost the first answer creates a new link, and may revoke the old one from its list row',
      form: 'https://atumplatform.com/j/<token>',
    },
    limits: {
      json_bytes: 4096,
      token_bytes_min: 32,
      token_chars: [43, 128],
      default_expiry_seconds: 604800,
      expiry_seconds: [3600, 2592000],
      default_max_uses: DEFAULT_MAX_USES,
      max_uses: [1, 100],
      links_per_list: 100,
      live_links_per_company: LIVE_LINKS_PER_COMPANY,
      creations_per_admin_per_hour: CREATIONS_PER_ADMIN_PER_HOUR,
      members_per_company: 100,
      companies_per_person: 10,
      roles: ['member'],
    },
    creation: {
      authorization: 'only a current active, non-revoking effective admin creates or replays a create; this includes the single owner introduced by 1.3, which older wires project as admin; adminship is re-checked on every call, so a demoted, removed or revoking caller is 403 matrix_403 with no url and no link metadata',
      replay: 'replay scope is (actor, requestId): the same admin and requestId answers the same link metadata with replayed true and no url; a different actor under the same requestId is 409 matrix_409 and never returns the first actor result; the same actor reusing the requestId with a different expiry or maxUses is also 409 and changes nothing; a role other than member is refused by the request shape as 400 before a replay is reachable (only member exists), so a changed role is never a 409',
      resend: 'a bearer-link resend or rotation is revoke plus create: revoke the old link, then create with a new requestId, link id, token, expiry and use counter; no operation recovers, extends or reuses the old secret',
      live_links: 'a company holds at most 20 live links (state active); authorization is checked before this cap, so a caller who is not a currently active, non-revoking admin gets 403 matrix_403 even when the company is at the cap and never learns the live-link count; a create at the cap by an active admin is 409 matrix_409 with details.reason invite_link_limit_reached',
      rate: 'an admin creates at most 10 links in any rolling hour; authorization is checked before the rate exactly as it is before the live-link cap, so a caller who is not a currently active, non-revoking admin gets 403 matrix_403 and never 429; beyond the rate an active admin gets 429 matrix_429 with details.reason invite_link_rate_limited',
    },
    link_projection: {
      audiences: {
        admin: 'the first create answer carries the url; list answers carry metadata for every link of the company and never the url',
        member: 'list answers are empty; a member cannot create or revoke',
        holder: 'preview shows the company, the role and the inviter after sign-in; redeem joins',
        other: 'nothing',
      },
      state: 'displayed state precedence: revoked if the link was revoked or the company is retired, else expired if now >= expiresAt, else exhausted if uses >= maxUses, else active; a retired company therefore never displays active, even when the link itself is live',
      ownership: 'the link belongs to the company; it survives its creator leaving and any current active non-revoking admin can revoke it',
      inviter: 'the creating admin current handle and displayName, or both null once that person is not an active member',
    },
    redemption: {
      order: ['authenticate the actor and check person eligibility before replay lookup; removed, revoking and non-human principals receive the uniform 404 even for a stored requestId',
        'look up the replay by (actor, requestId)',
        'link is active, not revoked, not expired, not exhausted, company active for a first execution',
        'quota locks in global order target-person quota, company, invite-link; then the person own-company cap and company member cap',
        'create and accept, or accept an existing invited row',
        'consume exactly one use only if the link created the membership row', 'store the replay'],
      replay: 'replay scope is (actor, requestId), after current person eligibility: an eligible same actor, requestId and token is answered from the stored result with replayed true, consumedNow false and the current usesRemaining, even after the link was revoked or exhausted; a removed, revoking or otherwise ineligible person receives the uniform 404 before receipt lookup; a requestId already used by a different actor is 409 matrix_409 and never returns another actor stored result; the same actor reusing a requestId with a different token is 409',
      use: 'a use is a successful joining that the link created; a preview, a replay, an already active member, an accept of an existing invitation and any refusal spend none',
      atomicity: 'link state, use count and membership change in one transaction; quota locks are acquired in one global order: target-person quota, company, invite-link; a proven SERIALIZABLE equivalent must cover both membership predicates; the last use admits exactly one person and a revoke concurrent with a redeem yields either redeem-then-revoke or revoke-then-unavailable',
      caps: 'the target-person quota lock serializes one human joining different companies, the company lock serializes different people joining one company, and the invite-link lock serializes use and revoke; every redemption that may create or accept membership uses the global target-person quota, company, invite-link order (or a proven SERIALIZABLE equivalent over both membership predicates), so concurrent redeems cannot overshoot companies_per_person or members_per_company',
      pending_removal: 'a person in revoking is never previewed, redeemed or re-added by a link; preview and redeem both answer the uniform invite_link_unavailable',
      pending_attempt: 'when a 1.3 direct invitation attempt is pending, link redeem atomically accepts that exact attempt, transitions it to terminal accepted, and consumes no link use; it never leaves an invited member_state because invited belongs to the invitation attempt, not the member row',
      removed: 'removal and ban are sticky for links: a removed person is never previewed or redeemed through a link, and both preview and redeem answer the uniform invite_link_unavailable with no company name, inviter, expiry or liveness; only a direct handle invitation from an active admin readmits them and restores no project grant; removing a person does not revoke other people links',
      first_channel: 'redeem answers with the membership; the client opens the company and default channel through the 1.1 snapshot and channel directory',
    },
    revocation: {
      actor: 'any current active, non-revoking effective admin, including the single owner introduced by 1.3; every revoke call, including a replay, re-checks that authority and answers 403 matrix_403 with no link metadata otherwise',
      idempotent: 'a same-actor replay of the same requestId answers revoked with replayed true; a requestId already used by a different actor is 409 matrix_409; a different requestId after revocation answers revoked without changing the first revokedAt',
      effect: 'immediate for new previews and redemptions; joins that already happened stand and people who joined are not removed',
      precedence: 'revoked (including a retired company) wins over expired and exhausted in the displayed state',
    },
    redaction: {
      server_logs: 'record route templates, never the concrete path, query or body; error logs and traces redact token and every /j/<token> substring; no metric label, analytics event or support bundle carries one',
      response_headers: 'Cache-Control: no-store, Pragma: no-cache and Referrer-Policy: no-referrer on every link answer',
      landing_page: 'Referrer-Policy: no-referrer, no third-party script, no analytics, Cache-Control: no-store, token not rendered as text and removed from the address bar with history.replaceState after the handoff',
      api: 'the token travels in the JSON body of preview and redeem, never in a path or query',
      clients: 'the pending token lives in memory or the platform secure store, never in a journal, log, crash report, analytics property or chat message',
    },
    errors: {
      statuses: { '400': 'invalid', '401': 'authentication', '403': 'denied', '404': 'not_found', '409': 'conflict', '429': 'limit', '503': 'unavailable' },
      invite_link_unavailable: 'one 404 body for every unusable link: unknown or malformed token, revoked, expired, exhausted, retired company, capacity, ineligible principal, and a removed person or a person in revoking on preview or redeem',
      invite_link_limit_reached: 'create refuses with 409 matrix_409 and details.reason invite_link_limit_reached when the company already holds live_links_per_company live links',
      invite_link_rate_limited: 'create refuses with 429 matrix_429 and details.reason invite_link_rate_limited after creations_per_admin_per_hour creations by the same admin in a rolling hour',
      changed_input: 'a replay whose requestId is reused by a different actor, or by the same actor with a different expiry, maxUses or token, is plain matrix_409 and changes nothing; a changed role never reaches replay because the create shape admits only member and refuses anything else with 400',
    },
    invariants,
    types,
    directions,
    messages,
    state_machines: stateMachines,
    fixtures: entries,
  }
  const readme = readFileSync(join(here, 'readme-1.2.md'), 'utf8').replaceAll('{{V1_1_PIN}}', basePin)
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
else console.log(`${check ? 'checked' : 'wrote'} atum.company-workspace/1.2 sha256=${expected.get('PINNED-SHA256').toString('utf8').trim()}`)
