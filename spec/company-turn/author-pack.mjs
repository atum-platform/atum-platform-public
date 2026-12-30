#!/usr/bin/env node
// Deterministically author the atum.company-turn/2 fixture pack (REQ-TEAMSPACE-UNIFIED-S2-RUNTIME-01, U0-9).
//
//   node spec/company-turn/author-pack.mjs           write spec/company-turn/v2
//   node spec/company-turn/author-pack.mjs --check   fail if the directory differs from what this script writes
//
// The pack is data only and nothing consumes it yet: it exists so the U1 lanes (SQL, Gateway,
// Shell) and the U2a lanes (host, guest plugin) build against the same bytes. README prose is
// readme-2.md; the ten locked notice lines come from notice-copy.json.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, unlinkSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = dirname(fileURLToPath(import.meta.url))
const targetDir = join(root, 'v2')
const check = process.argv.includes('--check')
const json = value => `${JSON.stringify(value, null, 2)}\n`
const compare = (left, right) => left < right ? -1 : left > right ? 1 : 0
const sha256Hex = text => createHash('sha256').update(text, 'utf8').digest('hex')
const ref = name => ({ ref: name })
const object = (required, optional = {}) => ({ type: 'object', required, optional, additional: false })
const literal = value => ({ const: value })
const oneOf = (...values) => ({ enum: values })
const packDigest = files => {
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

// ── The closed sets ─────────────────────────────────────────────────────────────────────────
const PHASES = ['reserve', 'check', 'settle']
const SPENDING = ['open', 'closing', 'settled']
const DISPOSITIONS = ['pending', 'reply', 'notice', 'cancelled', 'complete']
const NOTICE_KINDS = ['busy', 'insufficient_funds', 'daily_limit', 'unavailable', 'interrupted']
const REFUSAL_NOTICE = { // reserve refusal state -> the one line its row may publish (plan 6.6)
  busy: 'busy', insufficient_funds: 'insufficient_funds', daily_limit: 'daily_limit',
  policy_refused: 'unavailable', payer_stopped: 'unavailable',
}
const AUDIENCES = ['company', 'member']
const ROLES = { company: 'company-cos', member: 'member-pair' }
const HEADER = 'x-atum-company-turn'
const PLACEHOLDER_BEARER = 'atum-company-turn-unbillable'
const MODEL_ALIAS = 'nguyet-thuc'
const PROVIDER_MODEL = 'openai/gpt-6-luna'
// Statuses whose upstream HTTP status line alone proves the request was rejected before any
// generation, and the two that need the typed error as well (U0-11, session log 2026-12-15).
const REFUSAL_STATUSES = [401, 402, 404, 413, 422, 429]
const GUARDED_REFUSAL = { 400: ['max_tokens_exceeded'], 403: ['content_policy_violation', 'refusal'] }
const MISSING_TYPE = ['absent', 'unreadable']
// The pack format supports integer ranges. Cover every status outside the refusal list.
const otherStatuses = []
let first = 100
for (const code of [...REFUSAL_STATUSES, ...Object.keys(GUARDED_REFUSAL).map(Number), 600].sort((a, b) => a - b)) {
  if (first < code) otherStatuses.push({ type: 'integer', min: first, max: code - 1 })
  first = code + 1
}

// ── Synthetic identities (no production value appears in this pack) ─────────────────────────
const COMPANY = '0a000000-0000-4000-8000-00000000c001'
const SHARED_AGENT = '0a000000-0000-4000-8000-00000000a001'
const PAIR_AGENT = '0a000000-0000-4000-8000-00000000a002'
const OWNER = '0a000000-0000-4000-8000-00000000f001'
const COMPUTER = '0a000000-0000-4000-8000-00000000d001'
const INCARNATION = '0a000000-0000-4000-8000-00000000e001'
const MEMBERSHIP_INCARNATION = '0a000000-0000-4000-8000-00000000e002'
const CHANNEL_ROOM = '!u0DefaultChannel:example.invalid'
const PAIR_ROOM = '!u0PairRoom:example.invalid'
const CHANNEL_EVENT = '$u0ChannelMention000000000000000000000000001'
const CHANNEL_THREAD = '$u0ChannelThreadRoot0000000000000000000000001'
const PAIR_EVENT = '$u0PairMessage00000000000000000000000000001'
const MEMBER_MXID = '@u0-member:example.invalid'
const CAPABILITY = `${'U0FixtureCapabilityNotASecret'.padEnd(42, '0')}A` // 43 characters, fixture only
const OTHER_CAPABILITY = `${'U0FixtureCapabilityNotASecret'.padEnd(42, '0')}B`
if (CAPABILITY.length !== 43) throw new Error('fixture capability must be 43 characters')
const CAPABILITY_DIGEST = sha256Hex(CAPABILITY)
const deviceId = agent => `ATUM_HERMES_${agent.replaceAll('-', '')}`
const payloadDigest = (messageType, body) => sha256Hex(`${messageType}\u0000${body}`)

const copy = JSON.parse(readFileSync(join(root, 'notice-copy.json'), 'utf8'))
if (copy.status !== 'locked' || copy.messageType !== 'm.text'
  || JSON.stringify(Object.keys(copy.lines)) !== JSON.stringify(NOTICE_KINDS)
  || NOTICE_KINDS.some(kind => JSON.stringify(Object.keys(copy.lines[kind])) !== '["en","vi"]'
    || ['en', 'vi'].some(language => typeof copy.lines[kind][language] !== 'string' || !copy.lines[kind][language].trim())))
  throw new Error('notice-copy.json: expected status, messageType m.text, and en+vi bodies for the five kinds in order')
const noticeLine = (kind, language) => {
  const body = copy.lines[kind][language]
  if (body !== body.normalize('NFC') || /[\r\n]/.test(body)) throw new Error(`Invalid locked line: ${kind}.${language}`)
  return { kind, language, messageType: copy.messageType, body, payloadDigest: sha256Hex(body) }
}

// ── Types ───────────────────────────────────────────────────────────────────────────────────
const types = {
  room_id: { type: 'string', min: 3, max: 512, pattern: '![^ \\t\\r\\n]+' },
  event_id: { type: 'string', min: 2, max: 512, pattern: '[$][^ \\t\\r\\n]+' },
  mxid: { type: 'string', min: 4, max: 255, pattern: '@[^ \\t\\r\\n:]+:[^ \\t\\r\\n]+' },
  uuid: { type: 'string', pattern: '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' },
  sha256_hex: { type: 'string', pattern: '[0-9a-f]{64}' },
  capability_token: { type: 'string', pattern: '[A-Za-z0-9_-]{43}' },
  notice_kind: oneOf(...NOTICE_KINDS),
  counter: { type: 'integer', min: 0, max: 9007199254740991 },
  company_definition: object({
    revision: { type: 'integer', min: 1, max: 9007199254740991 },
    displayName: { type: 'string', min: 1, max: 200 },
    companyName: { type: 'string', min: 1, max: 200 },
    instructions: { type: 'string', min: 0, max: 100000 },
  }),
}

const request = (phase, body) => object({
  room: ref('room_id'), event: ref('event_id'), phase: literal(phase), request: body,
})
const replyCheck = object({
  capabilityDigest: ref('sha256_hex'), kind: literal('reply'),
  chunkIndex: { type: 'integer', min: 0, max: 255 }, chunkCount: { type: 'integer', min: 1, max: 256 },
  payloadDigest: ref('sha256_hex'),
})
const noticeCheck = object({
  capabilityDigest: ref('sha256_hex'), kind: literal('notice'),
  chunkIndex: literal(0), chunkCount: literal(1), payloadDigest: ref('sha256_hex'),
})
const homeIdentity = (audience, extra = {}) => object({
  company: ref('uuid'), agent: ref('uuid'), role: literal(ROLES[audience]), audienceKind: literal(audience),
  audienceId: ref('uuid'), room: ref('room_id'), ...extra,
})
const account = (audience, extra = {}, identityExtra = {}) => ({
  type: 'object',
  required: {
    companyRole: literal(ROLES[audience]), model: literal(MODEL_ALIAS), ownerRoom: ref('room_id'),
    companyDefinition: ref('company_definition'), homeIdentity: homeIdentity(audience, identityExtra),
    contextEpoch: ref('counter'), ...extra,
  },
  optional: {},
  additional: true, // the existing account answer's own keys are not restated here
})
const matrixSession = (audience, extra = {}) => object({
  companyRole: literal(ROLES[audience]), owner: ref('uuid'), agent: ref('uuid'), masUser: { type: 'string', min: 1, max: 255 },
  deviceId: { type: 'string', pattern: 'ATUM_HERMES_[0-9a-f]{32}' }, generation: ref('counter'),
  computer: ref('uuid'), incarnation: ref('uuid'), ...extra,
})
const turnRow = [
  // an admitted event: it has a spending state; a notice on it can only be `interrupted`
  object({ admitted: literal(true), spending: literal('open'), disposition: literal('pending') }),
  object({ admitted: literal(true), spending: oneOf('closing', 'settled'), disposition: oneOf('pending', 'reply', 'cancelled', 'complete') }),
  object({ admitted: literal(true), spending: oneOf('closing', 'settled'), disposition: oneOf('notice', 'cancelled', 'complete'),
    noticeKind: literal('interrupted') }),
  // a refused event: no hold, no reservation, no spending state; created directly as a notice
  object({ admitted: literal(false), spending: { type: 'null' }, disposition: oneOf('notice', 'cancelled', 'complete'),
    noticeKind: oneOf('busy', 'insufficient_funds', 'daily_limit', 'unavailable') }),
]
const statusChoice = values => ({ anyOf: values.map(literal) })
const failureFacts = (facts, outcome) => object({
  dispatched: { type: 'boolean' },
  statusSource: oneOf('none', 'http_status_line', 'body_error_code', 'sdk_synthetic'),
  upstreamHttpStatus: { anyOf: [{ type: 'integer', min: 100, max: 599 }, { type: 'null' }] },
  completeErrorResponse: { type: 'boolean' },
  errorType: { type: 'string', min: 1, max: 64, pattern: '[a-z_]+' },
  usage: oneOf('none', 'success_callback', 'generation_positive', 'generation_zero', 'generation_missing'),
  ...facts,
  class: literal(outcome.class), record: literal(outcome.record), allocation: literal(outcome.allocation),
})
const NO_CHARGE = { class: 'definitive_no_charge', record: 'zero', allocation: 'released' }
const AMBIGUOUS = { class: 'ambiguous', record: 'nothing', allocation: 'unresolved' }
const noUsage = oneOf('none', 'generation_zero', 'generation_missing')
const failureClassification = { anyOf: [
  failureFacts({ dispatched: literal(false) }, { class: 'proved_non_dispatch', record: 'zero', allocation: 'released' }),
  failureFacts({ dispatched: literal(true), usage: oneOf('success_callback', 'generation_positive') },
    { class: 'known_charge', record: 'amount', allocation: 'resolved' }),
  failureFacts({ dispatched: literal(true), usage: noUsage, statusSource: literal('http_status_line'),
    completeErrorResponse: literal(true), upstreamHttpStatus: statusChoice(REFUSAL_STATUSES) }, NO_CHARGE),
  failureFacts({ dispatched: literal(true), usage: noUsage, statusSource: literal('http_status_line'),
    completeErrorResponse: literal(true), upstreamHttpStatus: literal(400),
    errorType: { type: 'string', min: 1, max: 64, pattern: '[a-z_]+', notValues: [...GUARDED_REFUSAL[400], ...MISSING_TYPE] } }, NO_CHARGE),
  failureFacts({ dispatched: literal(true), usage: noUsage, statusSource: literal('http_status_line'),
    completeErrorResponse: literal(true), upstreamHttpStatus: literal(403),
    errorType: { type: 'string', min: 1, max: 64, pattern: '[a-z_]+', notValues: [...GUARDED_REFUSAL[403], ...MISSING_TYPE] } }, NO_CHARGE),
  // Everything else after dispatch is ambiguous. Each way of being "everything else" is spelled out
  // so that a vector cannot call a listed refusal ambiguous, or an unlisted failure free.
  failureFacts({ dispatched: literal(true), usage: noUsage, statusSource: oneOf('none', 'body_error_code', 'sdk_synthetic') }, AMBIGUOUS),
  failureFacts({ dispatched: literal(true), usage: noUsage, statusSource: literal('http_status_line'),
    completeErrorResponse: literal(false) }, AMBIGUOUS),
  failureFacts({ dispatched: literal(true), usage: noUsage, statusSource: literal('http_status_line'),
    upstreamHttpStatus: { anyOf: otherStatuses } }, AMBIGUOUS),
  failureFacts({ dispatched: literal(true), usage: noUsage, statusSource: literal('http_status_line'),
    upstreamHttpStatus: literal(400), errorType: oneOf(...GUARDED_REFUSAL[400], ...MISSING_TYPE) }, AMBIGUOUS),
  failureFacts({ dispatched: literal(true), usage: noUsage, statusSource: literal('http_status_line'),
    upstreamHttpStatus: literal(403), errorType: oneOf(...GUARDED_REFUSAL[403], ...MISSING_TYPE) }, AMBIGUOUS),
] }

const directions = {
  guest_to_platform: { from: 'company_guest_plugin', to: 'platform',
    forbidden_fields: ['capability', '*token*', '*secret*', 'company', 'agent', 'owner', 'sender', 'audience', 'thread',
      'noticeKind', 'generation', 'computer', 'incarnation', 'contextEpoch', 'operationId', 'amount', 'payer'] },
  platform_to_guest: { from: 'platform', to: 'company_guest_plugin',
    forbidden_fields: ['capability', 'capabilityDigest', '*token*', '*secret*', 'hold', 'reservation', 'balance', 'amount',
      'payer', 'operationId'] },
  platform_to_host: { from: 'platform', to: 's2_host',
    forbidden_fields: ['definitionRevision', 'persona', 'identityRevision', '*token*', '*secret*', 'providerKey', 'capability'] },
  guest_to_gateway: { from: 'company_guest_model_request', to: 'gateway',
    forbidden_fields: ['cookie', 'origin', 'x-atum-principal', 'x-atum-controller', 'x-atum-mac-job-signature',
      'x-atum-model-grant', 'x-atum-agent', 'x-atum-company-work', 'x-atum-store-*', 'x-atum-pet-operation'] },
  platform_internal: { from: 'platform', to: 'platform', forbidden_fields: ['capability', '*token*', '*secret*'] },
  reference_vector: { from: 'fixture', to: 'every_lane', forbidden_fields: [] },
}

const refusalReceipt = state => object({ state: literal(state), noticeKind: literal(REFUSAL_NOTICE[state]) })
const messages = {
  'turn.reserve.request': { direction: 'guest_to_platform', schema: request('reserve', object({ capabilityDigest: ref('sha256_hex') })) },
  'turn.check.request': { direction: 'guest_to_platform', schema: request('check', { anyOf: [replyCheck, noticeCheck] }) },
  'turn.settle.request': { direction: 'guest_to_platform',
    schema: request('settle', object({ capabilityDigest: ref('sha256_hex'), answered: { type: 'boolean' } })) },
  'turn.reserve.receipt': { direction: 'platform_to_guest', schema: { anyOf: [
    object({ state: literal('reserved'), thread: ref('event_id') }), // company: the proved thread root
    object({ state: literal('reserved') }), // member: a pair room has no thread
    object({ state: literal('duplicate') }),
    ...Object.keys(REFUSAL_NOTICE).map(refusalReceipt),
  ] } },
  'turn.check.receipt': { direction: 'platform_to_guest', schema: { anyOf: [
    object({ state: literal('checked'), thread: ref('event_id') }),
    object({ state: literal('checked') }),
    object({ state: literal('closed') }),
  ] } },
  'turn.settle.receipt': { direction: 'platform_to_guest', schema: { anyOf: [
    object({ state: literal('settled'), publication: literal('reply') }),
    object({ state: literal('settled'), publication: literal('notice'), noticeKind: ref('notice_kind') }),
    object({ state: literal('settled'), publication: literal('none') }),
    object({ state: literal('closed') }),
  ] } },
  'turn.row': { direction: 'platform_internal', schema: { anyOf: turnRow } },
  'projection.account.company': { direction: 'platform_to_host', schema: account('company') },
  'projection.account.member': { direction: 'platform_to_host',
    schema: account('member', { audienceUserId: ref('mxid') }, { membershipIncarnation: ref('uuid') }) },
  'projection.matrix_session.company': { direction: 'platform_to_host', schema: matrixSession('company') },
  'projection.matrix_session.member': { direction: 'platform_to_host',
    schema: matrixSession('member', { membershipIncarnation: ref('uuid') }) },
  'gateway.request_headers': { direction: 'guest_to_gateway', schema: {
    type: 'object',
    required: { authorization: literal(`Bearer ${PLACEHOLDER_BEARER}`), [HEADER]: ref('capability_token') },
    optional: {}, additional: true,
  } },
  'gateway.failure_classification': { direction: 'platform_internal', schema: failureClassification },
  'vector.capability_digest': { direction: 'reference_vector',
    schema: object({ capability: ref('capability_token'), capabilityDigest: ref('sha256_hex') }) },
  'vector.payload_digest': { direction: 'reference_vector',
    schema: object({ messageType: literal('m.text'), body: { type: 'string', min: 1, max: 65536 }, payloadDigest: ref('sha256_hex') }) },
  'vector.notice_line': { direction: 'reference_vector', schema: object({
    kind: ref('notice_kind'), language: oneOf('en', 'vi'), messageType: literal('m.text'),
    body: { type: 'string', min: 1, max: 2000, normalization: 'NFC', pattern: '[^\\r\\n]+' }, payloadDigest: ref('sha256_hex'),
  }) },
}

const invariants = [
  { id: 'check_chunk_inside_plan', message: 'turn.check.request', op: 'le', left: 'request.chunkIndex',
    right: ['request.chunkCount'], offset: -1, required: true },
  { id: 'account_company_room_is_partition', message: 'projection.account.company', op: 'same', left: 'ownerRoom',
    right: 'homeIdentity.room', required: true },
  { id: 'account_member_room_is_partition', message: 'projection.account.member', op: 'same', left: 'ownerRoom',
    right: 'homeIdentity.room', required: true },
]

const state_machines = {
  spending: {
    states: SPENDING, initial: ['open'], terminal: ['settled'],
    transitions: [['open', 'closing', 'close_begun'], ['closing', 'settled', 'hold_settled_once']],
  },
  publication: {
    states: DISPOSITIONS, initial: ['pending', 'notice'], terminal: ['cancelled', 'complete'],
    transitions: [
      ['pending', 'reply', 'settle_from_reserving_execution_with_answer'],
      ['pending', 'notice', 'eligible_interruption'],
      ['pending', 'cancelled', 'publication_authority_lost'],
      ['reply', 'cancelled', 'publication_authority_lost'],
      ['reply', 'complete', 'window_ended'],
      ['notice', 'cancelled', 'publication_authority_lost'],
      ['notice', 'complete', 'window_ended'],
    ],
  },
}

// ── Fixtures ────────────────────────────────────────────────────────────────────────────────
const fixtures = []
const bodies = new Map()
const add = (file, target, body, violation) => {
  if (bodies.has(file)) throw new Error(`duplicate fixture ${file}`)
  bodies.set(file, body)
  fixtures.push({ file: `fixtures/${file}`, ...target, expect: violation ? 'reject' : 'accept', ...(violation ? { violation } : {}) })
}
const message = name => ({ message: name })
const machine = name => ({ machine: name })
const steps = (...edges) => ({ steps: edges.map(([from, to, event]) => ({ from, to, event })) })
const where = { company: { room: CHANNEL_ROOM, event: CHANNEL_EVENT }, member: { room: PAIR_ROOM, event: PAIR_EVENT } }
const replyChunks = ['First part of the reply.', 'Second part of the reply.', 'Third and last part.']

for (const audience of AUDIENCES) {
  const at = where[audience]
  add(`turn/reserve.request.${audience}.json`, message('turn.reserve.request'),
    { ...at, phase: 'reserve', request: { capabilityDigest: CAPABILITY_DIGEST } })
  replyChunks.forEach((body, chunkIndex) => add(`turn/check.request.${audience}.reply-chunk-${chunkIndex}.json`, message('turn.check.request'),
    { ...at, phase: 'check', request: { capabilityDigest: CAPABILITY_DIGEST, kind: 'reply', chunkIndex,
      chunkCount: replyChunks.length, payloadDigest: payloadDigest('m.text', body) } }))
  for (const kind of NOTICE_KINDS) add(`turn/check.request.${audience}.notice-${kind}.json`, message('turn.check.request'),
    { ...at, phase: 'check', request: { capabilityDigest: CAPABILITY_DIGEST, kind: 'notice', chunkIndex: 0, chunkCount: 1,
      payloadDigest: noticeLine(kind, audience === 'company' ? 'vi' : 'en').payloadDigest } })
  for (const answered of [true, false]) add(`turn/settle.request.${audience}.${answered ? 'answered' : 'no-answer'}.json`,
    message('turn.settle.request'), { ...at, phase: 'settle', request: { capabilityDigest: CAPABILITY_DIGEST, answered } })
}
add('turn/reserve.receipt.reserved.company.json', message('turn.reserve.receipt'), { state: 'reserved', thread: CHANNEL_THREAD })
add('turn/reserve.receipt.reserved.member.json', message('turn.reserve.receipt'), { state: 'reserved' })
add('turn/reserve.receipt.duplicate.json', message('turn.reserve.receipt'), { state: 'duplicate' })
for (const [state, noticeKind] of Object.entries(REFUSAL_NOTICE))
  add(`turn/reserve.receipt.${state}.json`, message('turn.reserve.receipt'), { state, noticeKind })
add('turn/check.receipt.checked.company.json', message('turn.check.receipt'), { state: 'checked', thread: CHANNEL_THREAD })
add('turn/check.receipt.checked.member.json', message('turn.check.receipt'), { state: 'checked' })
add('turn/check.receipt.closed.json', message('turn.check.receipt'), { state: 'closed' })
add('turn/settle.receipt.reply.json', message('turn.settle.receipt'), { state: 'settled', publication: 'reply' })
for (const kind of NOTICE_KINDS) add(`turn/settle.receipt.notice-${kind}.json`, message('turn.settle.receipt'),
  { state: 'settled', publication: 'notice', noticeKind: kind })
add('turn/settle.receipt.none.json', message('turn.settle.receipt'), { state: 'settled', publication: 'none' })
add('turn/settle.receipt.closed.json', message('turn.settle.receipt'), { state: 'closed' })

add('turn/reserve.request.raw-capability.reject.json', message('turn.reserve.request'),
  { ...where.company, phase: 'reserve', request: { capabilityDigest: CAPABILITY_DIGEST, capability: CAPABILITY } }, 'forbidden_field')
add('turn/reserve.request.token-as-digest.reject.json', message('turn.reserve.request'),
  { ...where.company, phase: 'reserve', request: { capabilityDigest: CAPABILITY } }, 'pattern')
add('turn/reserve.request.names-its-sender.reject.json', message('turn.reserve.request'),
  { ...where.company, phase: 'reserve', sender: MEMBER_MXID, request: { capabilityDigest: CAPABILITY_DIGEST } }, 'forbidden_field')
add('turn/check.request.notice-two-chunks.reject.json', message('turn.check.request'),
  { ...where.company, phase: 'check', request: { capabilityDigest: CAPABILITY_DIGEST, kind: 'notice', chunkIndex: 0, chunkCount: 2,
    payloadDigest: noticeLine('busy', 'en').payloadDigest } }, 'variant')
add('turn/check.request.index-at-count.reject.json', message('turn.check.request'),
  { ...where.company, phase: 'check', request: { capabilityDigest: CAPABILITY_DIGEST, kind: 'reply', chunkIndex: 3, chunkCount: 3,
    payloadDigest: payloadDigest('m.text', replyChunks[2]) } }, 'invariant')
add('turn/check.request.no-payload-digest.reject.json', message('turn.check.request'),
  { ...where.member, phase: 'check', request: { capabilityDigest: CAPABILITY_DIGEST, kind: 'reply', chunkIndex: 0, chunkCount: 1 } }, 'variant')
add('turn/settle.request.operation-id.reject.json', message('turn.settle.request'),
  { ...where.company, phase: 'settle', request: { capabilityDigest: CAPABILITY_DIGEST, answered: true, operationId: 'op-1' } }, 'forbidden_field')
add('turn/reserve.receipt.settled-is-not-a-reserve-state.reject.json', message('turn.reserve.receipt'), { state: 'settled' }, 'variant')
add('turn/reserve.receipt.policy-refused-busy-line.reject.json', message('turn.reserve.receipt'),
  { state: 'policy_refused', noticeKind: 'busy' }, 'variant')
add('turn/reserve.receipt.reserved-with-notice.reject.json', message('turn.reserve.receipt'),
  { state: 'reserved', noticeKind: 'busy' }, 'variant')
add('turn/check.receipt.busy-is-not-a-check-state.reject.json', message('turn.check.receipt'), { state: 'busy' }, 'variant')
add('turn/settle.receipt.returns-capability.reject.json', message('turn.settle.receipt'),
  { state: 'settled', publication: 'reply', capabilityDigest: CAPABILITY_DIGEST }, 'forbidden_field')

const rows = {
  'admitted-pending-open': { admitted: true, spending: 'open', disposition: 'pending' },
  'admitted-pending-closing-money-only': { admitted: true, spending: 'closing', disposition: 'pending' },
  'admitted-reply-closing': { admitted: true, spending: 'closing', disposition: 'reply' },
  'admitted-reply-settled': { admitted: true, spending: 'settled', disposition: 'reply' },
  'admitted-complete-settled': { admitted: true, spending: 'settled', disposition: 'complete' },
  'admitted-cancelled-closing': { admitted: true, spending: 'closing', disposition: 'cancelled' },
  'admitted-notice-interrupted': { admitted: true, spending: 'closing', disposition: 'notice', noticeKind: 'interrupted' },
  'refused-busy': { admitted: false, spending: null, disposition: 'notice', noticeKind: 'busy' },
  'refused-insufficient-funds': { admitted: false, spending: null, disposition: 'notice', noticeKind: 'insufficient_funds' },
  'refused-daily-limit': { admitted: false, spending: null, disposition: 'notice', noticeKind: 'daily_limit' },
  'refused-unavailable': { admitted: false, spending: null, disposition: 'notice', noticeKind: 'unavailable' },
  'refused-notice-complete': { admitted: false, spending: null, disposition: 'complete', noticeKind: 'busy' },
}
for (const [name, body] of Object.entries(rows)) add(`row/${name}.json`, message('turn.row'), body)
add('row/refused-with-spending.reject.json', message('turn.row'),
  { admitted: false, spending: 'open', disposition: 'notice', noticeKind: 'busy' }, 'variant')
add('row/refused-pending.reject.json', message('turn.row'),
  { admitted: false, spending: null, disposition: 'pending', noticeKind: 'busy' }, 'variant')
add('row/open-reply.reject.json', message('turn.row'),
  { admitted: true, spending: 'open', disposition: 'reply' }, 'variant')
add('row/admitted-notice-busy.reject.json', message('turn.row'),
  { admitted: true, spending: 'closing', disposition: 'notice', noticeKind: 'busy' }, 'variant')
add('row/refused-interrupted.reject.json', message('turn.row'),
  { admitted: false, spending: null, disposition: 'notice', noticeKind: 'interrupted' }, 'variant')

const P = Object.fromEntries(state_machines.publication.transitions.map(edge => [`${edge[0]}>${edge[1]}`, edge]))
add('machine/spending.close.json', machine('spending'), steps(...state_machines.spending.transitions))
add('machine/spending.skip-closing.reject.json', machine('spending'), steps(['open', 'settled', 'hold_settled_once']), 'transition')
add('machine/spending.reopen.reject.json', machine('spending'),
  steps(...state_machines.spending.transitions, ['settled', 'open', 'close_begun']), 'transition')
add('machine/publication.normal-reply.json', machine('publication'), steps(P['pending>reply'], P['reply>complete']))
add('machine/publication.timeout-notice.json', machine('publication'), steps(P['pending>notice'], P['notice>complete']))
add('machine/publication.refused-notice.json', machine('publication'), steps(P['notice>complete']))
add('machine/publication.refused-notice-cancelled.json', machine('publication'), steps(P['notice>cancelled']))
add('machine/publication.pause-before-settle.json', machine('publication'), steps(P['pending>cancelled']))
add('machine/publication.pause-between-chunks.json', machine('publication'), steps(P['pending>reply'], P['reply>cancelled']))
add('machine/publication.reply-to-notice.reject.json', machine('publication'),
  steps(P['pending>reply'], ['reply', 'notice', 'eligible_interruption']), 'transition')
add('machine/publication.resume-revives-window.reject.json', machine('publication'),
  steps(P['pending>reply'], P['reply>cancelled'], ['cancelled', 'reply', 'settle_from_reserving_execution_with_answer']), 'transition')
add('machine/publication.complete-reopens.reject.json', machine('publication'),
  steps(P['pending>reply'], P['reply>complete'], ['complete', 'reply', 'settle_from_reserving_execution_with_answer']), 'transition')
add('machine/publication.reserve-opens-reply.reject.json', machine('publication'),
  steps(['reply', 'complete', 'window_ended']), 'transition')

const definition = { revision: 7, displayName: 'Example Assistant', companyName: 'Example Co',
  instructions: 'Answer briefly. Cite the handbook.' }
const companyAccount = {
  companyRole: ROLES.company, model: MODEL_ALIAS, ownerRoom: CHANNEL_ROOM, companyDefinition: definition,
  homeIdentity: { company: COMPANY, agent: SHARED_AGENT, role: ROLES.company, audienceKind: 'company', audienceId: COMPANY, room: CHANNEL_ROOM },
  contextEpoch: 0,
}
const memberAccount = {
  companyRole: ROLES.member, model: MODEL_ALIAS, ownerRoom: PAIR_ROOM, audienceUserId: MEMBER_MXID, companyDefinition: definition,
  homeIdentity: { company: COMPANY, agent: PAIR_AGENT, role: ROLES.member, audienceKind: 'member', audienceId: OWNER,
    membershipIncarnation: MEMBERSHIP_INCARNATION, room: PAIR_ROOM },
  contextEpoch: 3,
}
const session = agent => ({ owner: COMPANY, agent, masUser: `u0-mas-${agent.slice(-4)}`, deviceId: deviceId(agent),
  generation: 4, computer: COMPUTER, incarnation: INCARNATION })
add('projection/account.company.json', message('projection.account.company'), companyAccount)
add('projection/account.member.json', message('projection.account.member'), memberAccount)
add('projection/account.company.provider-model-id.reject.json', message('projection.account.company'),
  { ...companyAccount, model: PROVIDER_MODEL }, 'const')
add('projection/account.company.definition-revision.reject.json', message('projection.account.company'),
  { ...companyAccount, definitionRevision: 7 }, 'forbidden_field')
add('projection/account.company.persona.reject.json', message('projection.account.company'),
  { ...companyAccount, persona: 'pilot persona' }, 'forbidden_field')
add('projection/account.company.other-room.reject.json', message('projection.account.company'),
  { ...companyAccount, ownerRoom: PAIR_ROOM }, 'invariant')
add('projection/account.member.no-audience-user.reject.json', message('projection.account.member'),
  (({ audienceUserId, ...rest }) => rest)(memberAccount), 'missing')
add('projection/account.member.other-room.reject.json', message('projection.account.member'),
  { ...memberAccount, ownerRoom: CHANNEL_ROOM }, 'invariant')
add('projection/matrix-session.company.json', message('projection.matrix_session.company'),
  { companyRole: ROLES.company, ...session(SHARED_AGENT) })
add('projection/matrix-session.member.json', message('projection.matrix_session.member'),
  { companyRole: ROLES.member, ...session(PAIR_AGENT), membershipIncarnation: MEMBERSHIP_INCARNATION })
add('projection/matrix-session.company.hyphenated-device.reject.json', message('projection.matrix_session.company'),
  { companyRole: ROLES.company, ...session(SHARED_AGENT), deviceId: `ATUM_HERMES_${SHARED_AGENT}` }, 'pattern')
add('projection/matrix-session.company.access-token.reject.json', message('projection.matrix_session.company'),
  { companyRole: ROLES.company, ...session(SHARED_AGENT), accessToken: 'never-in-sql' }, 'forbidden_field')
add('projection/matrix-session.member.no-incarnation.reject.json', message('projection.matrix_session.member'),
  { companyRole: ROLES.member, ...session(PAIR_AGENT) }, 'missing')

const headers = { authorization: `Bearer ${PLACEHOLDER_BEARER}`, [HEADER]: CAPABILITY, 'content-type': 'application/json' }
add('gateway/request-headers.json', message('gateway.request_headers'), headers)
add('gateway/request-headers.no-capability.reject.json', message('gateway.request_headers'),
  (({ [HEADER]: dropped, ...rest }) => rest)(headers), 'missing')
add('gateway/request-headers.digest-as-capability.reject.json', message('gateway.request_headers'),
  { ...headers, [HEADER]: CAPABILITY_DIGEST }, 'pattern')
add('gateway/request-headers.other-bearer.reject.json', message('gateway.request_headers'),
  { ...headers, authorization: `Bearer ${OTHER_CAPABILITY}` }, 'const')
for (const [name, extra] of Object.entries({ cookie: { cookie: 'session=1' }, 'company-work': { 'x-atum-company-work': '1' },
  'store-task': { 'x-atum-store-task': 'task' }, principal: { 'x-atum-principal': OWNER } }))
  add(`gateway/request-headers.${name}.reject.json`, message('gateway.request_headers'), { ...headers, ...extra }, 'forbidden_field')

const failure = (facts, outcome) => ({ dispatched: true, statusSource: 'http_status_line', upstreamHttpStatus: null,
  completeErrorResponse: true, errorType: 'absent', usage: 'none', ...facts, ...outcome })
const NON_DISPATCH = { class: 'proved_non_dispatch', record: 'zero', allocation: 'released' }
const KNOWN = { class: 'known_charge', record: 'amount', allocation: 'resolved' }
const classify = (name, facts, outcome, violation) => add(`gateway/failure.${name}${violation ? '.reject' : ''}.json`,
  message('gateway.failure_classification'), failure(facts, outcome), violation)
classify('refused-at-reserve', { dispatched: false, statusSource: 'none', completeErrorResponse: false }, NON_DISPATCH)
classify('client-gone-before-dispatch', { dispatched: false, statusSource: 'none', completeErrorResponse: false }, NON_DISPATCH)
for (const status of REFUSAL_STATUSES) classify(`status-${status}`, { upstreamHttpStatus: status }, NO_CHARGE)
classify('status-400-invalid-request', { upstreamHttpStatus: 400, errorType: 'invalid_request' }, NO_CHARGE)
classify('status-400-untyped', { upstreamHttpStatus: 400 }, AMBIGUOUS)
classify('status-400-context-length', { upstreamHttpStatus: 400, errorType: 'context_length_exceeded' }, NO_CHARGE)
classify('status-403-permission-denied', { upstreamHttpStatus: 403, errorType: 'permission_denied' }, NO_CHARGE)
classify('status-403-untyped', { upstreamHttpStatus: 403 }, AMBIGUOUS)
for (const status of [400, 403])
  classify(`status-${status}-untyped-called-free`, { upstreamHttpStatus: status }, NO_CHARGE, 'variant')
classify('status-451', { upstreamHttpStatus: 451 }, AMBIGUOUS)
classify('success-with-usage', { statusSource: 'none', usage: 'success_callback' }, KNOWN)
classify('failure-then-positive-generation', { statusSource: 'body_error_code', upstreamHttpStatus: 200, usage: 'generation_positive' }, KNOWN)
classify('status-400-max-tokens', { upstreamHttpStatus: 400, errorType: 'max_tokens_exceeded' }, AMBIGUOUS)
classify('status-400-unreadable-body', { upstreamHttpStatus: 400, errorType: 'unreadable' }, AMBIGUOUS)
classify('status-403-refusal', { upstreamHttpStatus: 403, errorType: 'refusal' }, AMBIGUOUS)
classify('status-403-content-policy', { upstreamHttpStatus: 403, errorType: 'content_policy_violation' }, AMBIGUOUS)
classify('status-408', { upstreamHttpStatus: 408 }, AMBIGUOUS)
classify('status-500', { upstreamHttpStatus: 500, errorType: 'server' }, AMBIGUOUS)
classify('status-502', { upstreamHttpStatus: 502, errorType: 'provider_unavailable' }, AMBIGUOUS)
classify('status-503', { upstreamHttpStatus: 503, errorType: 'provider_overloaded' }, AMBIGUOUS)
classify('status-504', { upstreamHttpStatus: 504, errorType: 'timeout' }, AMBIGUOUS)
classify('error-429-inside-a-200-body', { statusSource: 'body_error_code', upstreamHttpStatus: 200, errorType: 'rate_limit_exceeded' }, AMBIGUOUS)
classify('sdk-synthetic-400', { statusSource: 'sdk_synthetic', upstreamHttpStatus: null }, AMBIGUOUS)
classify('connection-reset', { statusSource: 'none', completeErrorResponse: false }, AMBIGUOUS)
classify('truncated-429', { upstreamHttpStatus: 429, completeErrorResponse: false }, AMBIGUOUS)
classify('generation-zero-is-not-proof', { statusSource: 'none', completeErrorResponse: false, usage: 'generation_zero' }, AMBIGUOUS)
classify('generation-missing', { statusSource: 'none', completeErrorResponse: false, usage: 'generation_missing' }, AMBIGUOUS)
classify('status-500-called-free', { upstreamHttpStatus: 500, errorType: 'server' }, NO_CHARGE, 'variant')
classify('status-403-refusal-called-free', { upstreamHttpStatus: 403, errorType: 'refusal' }, NO_CHARGE, 'variant')
classify('body-429-called-free', { statusSource: 'body_error_code', upstreamHttpStatus: 200, errorType: 'rate_limit_exceeded' }, NO_CHARGE, 'variant')
classify('connection-reset-called-free', { statusSource: 'none', completeErrorResponse: false }, NO_CHARGE, 'variant')
classify('status-429-called-ambiguous', { upstreamHttpStatus: 429 }, AMBIGUOUS, 'variant')
classify('dispatched-called-non-dispatch', { upstreamHttpStatus: 502 }, NON_DISPATCH, 'variant')
classify('generation-zero-called-charge', { statusSource: 'none', completeErrorResponse: false, usage: 'generation_zero' }, KNOWN, 'variant')

add('vector/capability-digest.json', message('vector.capability_digest'), { capability: CAPABILITY, capabilityDigest: CAPABILITY_DIGEST })
replyChunks.forEach((body, index) => add(`vector/payload-digest.reply-chunk-${index}.json`, message('vector.payload_digest'),
  { messageType: 'm.text', body, payloadDigest: payloadDigest('m.text', body) }))
for (const kind of NOTICE_KINDS) for (const language of ['en', 'vi'])
  add(`vector/notice-line.${kind}.${language}.json`, message('vector.notice_line'), noticeLine(kind, language))
add('vector/notice-line.unknown-kind.reject.json', message('vector.notice_line'),
  { ...noticeLine('busy', 'en'), kind: 'policy_refused' }, 'enum')

const parameters = {
  wire: 'atum.company-turn/2',
  phases: PHASES,
  spending_states: SPENDING,
  publication_dispositions: DISPOSITIONS,
  notice_kinds: NOTICE_KINDS,
  reserve_refusal_notice_kind: REFUSAL_NOTICE,
  audiences: AUDIENCES,
  company_roles: ROLES,
  denied_code: 'matrix_denied',
  turn_deadline_seconds: 600,
  call_grace_seconds: 600,
  reply_window_seconds: 120,
  notice_window_seconds: 60,
  event_freshness_seconds: 180,
  event_future_skew_ms: 5000,
  capability_random_bytes: 32,
  capability_characters: 43,
  capability_digest: 'sha256_hex(ascii(capability))',
  payload_digest: { reply: 'sha256_hex(utf8(messageType + U+0000 + body))', notice: 'sha256_hex(utf8(exact_locked_nfc_body))' },
  notice_copy_status: copy.status,
  gateway_capability_header: HEADER,
  gateway_placeholder_bearer: PLACEHOLDER_BEARER,
  gateway_flag: 'ATUM_COMPANY_TURN_ENABLED',
  model_alias: MODEL_ALIAS,
  provider_model: PROVIDER_MODEL,
  matrix_device_id_prefix: 'ATUM_HERMES_',
  provider_refusal_evidence: 'upstream_http_status_line_of_a_complete_error_response',
  provider_refusal_statuses: REFUSAL_STATUSES,
  provider_refusal_guarded_statuses: GUARDED_REFUSAL,
  provider_refusal_strict_fallback_statuses: REFUSAL_STATUSES,
  failed_call_generation_id: 'not_surfaced_before_provider_acceptance',
}

// ── Self-checks the pack checkers cannot express ────────────────────────────────────────────
const fail = text => { throw new Error(text) }
for (const [file, body] of bodies) {
  if (file.startsWith('projection/matrix-session') && !file.includes('.reject') && body.deviceId !== deviceId(body.agent))
    fail(`${file}: device id is not the hyphen-free agent id`)
  if (file.startsWith('vector/') && !file.includes('.reject') && 'body' in body
    && body.payloadDigest !== (file.startsWith('vector/notice-line.') ? sha256Hex(body.body) : payloadDigest(body.messageType, body.body)))
    fail(`${file}: payload digest`)
}
const noticeDigests = new Set(NOTICE_KINDS.flatMap(kind => ['en', 'vi'].map(language => noticeLine(kind, language).payloadDigest)))
if (noticeDigests.size !== 10) fail('notice-copy.json: the ten lines must be ten different bodies')
for (const [file, body] of bodies)
  if (file.includes('.notice-') && file.startsWith('turn/check.request') && !file.includes('.reject') && !noticeDigests.has(body.request.payloadDigest))
    fail(`${file}: a notice check must carry the digest of a frozen line`)
const covered = (prefix, values) => values.every(value => [...bodies.keys()].some(file => file.startsWith(prefix) && file.includes(value)))
if (!covered('turn/', PHASES) || !covered('turn/reserve.receipt.', ['reserved', 'duplicate', ...Object.keys(REFUSAL_NOTICE)])
  || !covered('turn/check.request.', NOTICE_KINDS) || !covered('turn/', AUDIENCES)
  || !DISPOSITIONS.every(d => Object.values(rows).some(row => row.disposition === d))
  || !SPENDING.every(s => Object.values(rows).some(row => row.spending === s)))
  fail('coverage: every phase, state, disposition, notice kind and audience needs an accepted fixture')

// ── Emit ────────────────────────────────────────────────────────────────────────────────────
fixtures.sort((left, right) => compare(left.file, right.file))
const fixtureFiles = [...bodies].map(([file, body]) => [`fixtures/${file}`, Buffer.from(json(body), 'utf8')])
const contract = {
  contract_id: 'atum.company-turn', version: 2, status: 'frozen',
  require_reject_per_invariant: true, require_illegal_transition_per_machine: true,
  pack_files: ['README.md', 'contract.json', ...fixtureFiles.map(([name]) => name)].sort(compare),
  parameters, directions, types, messages, invariants, state_machines, fixtures,
}
const files = new Map([
  ['README.md', readFileSync(join(root, 'readme-2.md'))],
  ['contract.json', Buffer.from(json(contract), 'utf8')],
  ...fixtureFiles,
])
const pin = `${packDigest(contract.pack_files.map(name => [name, files.get(name)]))}\n`
files.set('PINNED-SHA256', Buffer.from(pin, 'utf8'))

const walk = directory => !existsSync(directory) ? [] : readdirSync(directory, { withFileTypes: true }).flatMap(entry =>
  entry.isDirectory() ? walk(join(directory, entry.name)) : [relative(targetDir, join(directory, entry.name))])
if (check) {
  const onDisk = walk(targetDir).sort(compare)
  const expected = [...files.keys()].sort(compare)
  if (JSON.stringify(onDisk) !== JSON.stringify(expected)) fail(`drift: file list differs (${onDisk.length} on disk, ${expected.length} authored)`)
  for (const [name, body] of files) if (!readFileSync(join(targetDir, name)).equals(body)) fail(`drift: ${name}`)
  console.log(`AUTHOR_CHECK_OK atum.company-turn/2 files=${files.size} fixtures=${fixtures.length} notice_copy=${copy.status} sha256=${pin.trim()}`)
} else {
  for (const stale of walk(targetDir)) if (!files.has(stale)) unlinkSync(join(targetDir, stale)) // only files this script once wrote
  for (const [name, body] of files) {
    mkdirSync(dirname(join(targetDir, name)), { recursive: true })
    writeFileSync(join(targetDir, name), body)
  }
  console.log(`AUTHORED atum.company-turn/2 files=${files.size} fixtures=${fixtures.length} notice_copy=${copy.status} sha256=${pin.trim()}`)
}
