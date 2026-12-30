#!/usr/bin/env node
// Deterministically author the atum.work-route/1 pack (self-work plan, lane P0).
//
//   node spec/work-route/author-pack.mjs
//   node spec/work-route/author-pack.mjs --check
//
// A data-only pack. It creates no route, token, tunnel, migration or production read. README prose
// lives in readme-1.md (this directory) and is copied into v1/README.md.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = dirname(fileURLToPath(import.meta.url))
const targetDir = join(root, 'v1')
const check = process.argv.includes('--check')
const json = value => `${JSON.stringify(value, null, 2)}\n`
const compare = (a, b) => (a < b ? -1 : a > b ? 1 : 0)
const sha = value => createHash('sha256').update(value).digest('hex')
const b64u = value => createHash('sha256').update(value).digest('base64url')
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

// ---------------------------------------------------------------------------------------------
// Constants. Values marked provisional are proposals the owner or the load-bearing review may change;
// each is changed by an amendment (v1.x text amendment), never in place once merged.
// ---------------------------------------------------------------------------------------------
const MAX = 9007199254740991
const parameters = {
  tools: ['launch', 'interrupt', 'read', 'wait', 'list', 'request'],
  deferred_tools: ['send', 'schedule_task', 'create_threads', 't3_thread_update'],
  surface_id: 'work',
  gate_path: '/agent/mcp',
  wait_max_milliseconds: 50000,
  wait_answer_max_milliseconds: 55000,
  edge_idle_limit_seconds: 100,
  request_body_max_bytes: 65536,
  task_max_code_points: 16000,
  derived_title_max_code_points: 60,
  call_message_max_code_points: 24000,
  read_passthrough_max_encoded_bytes: 262144,
  list_max_threads: 100,
  socket_path_max_bytes: 100,
  grant_random_bytes: 32,
  grant_encoding: 'base64url-no-padding',
  grant_lifetime_seconds: 2592000,
  entitled_agents_max: 256,
  sync_page_changes_max: 256,
  assertion_algorithm: 'RS256',
  assertion_session_duration_seconds: 3600,
  launch_deadline_seconds: 120,
  clock_skew_tolerance_seconds: 60,
  owner_event_max_age_seconds: 900,
  entitlement_freshness_bound_seconds: 300,
  entitlement_sync_interval_seconds: 60,
  terminal_thread_statuses: ['completed', 'failed', 'cancelled', 'interrupted', 'rolled_back'],
  thread_id_prefix: 'mcp:launch:',
  provisional: [
    'launch_deadline_seconds',
    'clock_skew_tolerance_seconds',
    'owner_event_max_age_seconds',
    'entitlement_freshness_bound_seconds',
    'entitlement_sync_interval_seconds',
    'grant_lifetime_seconds',
    'entitled_agents_max',
    'socket_path_max_bytes',
    'assertion_session_duration_seconds',
    'task_max_code_points',
  ],
}

// ---------------------------------------------------------------------------------------------
// Schema helpers
// ---------------------------------------------------------------------------------------------
const ref = name => ({ ref: name })
const str = (min, max, pattern) => ({ type: 'string', min, max, ...(pattern ? { pattern } : {}) })
const int = (min, max) => ({ type: 'integer', min, max })
const bool = { type: 'boolean' }
const cst = value => ({ const: value })
const en = (...values) => ({ enum: values })
const obj = (required, optional) => ({ type: 'object', required, ...(optional ? { optional } : {}) })
const arr = (items, min, max, unique = false) => ({ type: 'array', items, min, max, ...(unique ? { unique: true } : {}) })
const any = (...options) => ({ anyOf: options })

const uuid = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
const hostnamePattern = '[a-z0-9][a-z0-9.-]{1,251}[a-z0-9]'

const refusalReasons = [
  'unknown_field', 'invalid_field', 'expired', 'deadline_too_long', 'params_mismatch', 'balance_empty',
  'event_already_used', 'owner_event_not_found', 'owner_event_redacted', 'owner_event_not_owner',
  'owner_event_wrong_room', 'owner_event_too_old', 'owner_event_future', 'owner_event_undecryptable',
  'owner_event_device_not_owner',
]
const rejectionReasons = [
  't3_invalid_request', 't3_model_unavailable', 't3_runtime_mode_escalation_denied', 't3_invalid_mode_limit',
  't3_unauthorized', 't3_schema_error',
]
const threadStatuses = [
  'no_run_yet', 'queued', 'preparing', 'starting', 'running', 'waiting', 'idle',
  'completed', 'failed', 'cancelled', 'interrupted', 'rolled_back',
]
const admissionErrors = [
  { type: 'wrong_host', status: 404 },
  { type: 'no_route', status: 404 },
  { type: 'method_not_allowed', status: 405 },
  { type: 'origin_header', status: 403 },
  { type: 'cookie', status: 403 },
  { type: 'no_assertion', status: 401 },
  { type: 'bad_assertion', status: 401 },
  { type: 'no_grant', status: 401 },
  { type: 'unknown_grant', status: 401 },
  { type: 'agent_mismatch', status: 403, reserved: true },
  { type: 'revoked', status: 403 },
  { type: 'stale_entitlements', status: 503 },
  { type: 'body_too_large', status: 413 },
  { type: 'bad_request', status: 400 },
  { type: 'tool_not_allowed', status: 403 },
  { type: 'internal', status: 500 },
]
const admissionOrder = [
  ['host', 'wrong_host'], ['path', 'no_route'], ['method', 'method_not_allowed'], ['origin', 'origin_header'],
  ['cookie', 'cookie'], ['assertion_present', 'no_assertion'], ['assertion_valid', 'bad_assertion'],
  ['grant_present', 'no_grant'], ['grant_known', 'unknown_grant'], ['counters', 'revoked'],
  ['entitlements_fresh', 'stale_entitlements'], ['body_size', 'body_too_large'], ['body_json', 'bad_request'],
  ['rpc_method', 'bad_request'], ['tool_listed', 'tool_not_allowed'],
]
// What a launch checks, after the admission layer and in this order. An existing row for (agent, requestId)
// answers first and short-circuits everything below it.
const launchOrder = [
  ['shape', 'refused', 'invalid_field'],
  ['deadline_open', 'refused', 'expired'],
  ['deadline_bound', 'refused', 'deadline_too_long'],
  ['no_stop_owed', 'revocation_pending', null],
  ['provider_ready', 'unavailable', 'provider_not_ready'],
  ['balance', 'refused', 'balance_empty'],
  ['owner_event_verifiable', 'unavailable', 'owner_event_unverifiable'],
  ['owner_event_valid', 'refused', 'owner_event_*'],
  ['event_unused', 'refused', 'event_already_used'],
]

// ---------------------------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------------------------
const types = {
  uuid: str(36, 36, uuid),
  sha256: str(64, 64, '[0-9a-f]{64}'),
  positive_integer: int(1, MAX),
  nonnegative_integer: int(0, MAX),
  millis: int(0, MAX),
  request_id: str(22, 64, '[A-Za-z0-9_-]{22,64}'),
  matrix_event_id: str(2, 255, '[$][A-Za-z0-9_+/=-]{1,254}'),
  thread_id: str(1, 200, '[A-Za-z0-9:._-]{1,200}'),
  run_id: str(1, 200, '[A-Za-z0-9:._-]{1,200}'),
  t3_session_id: str(1, 200, '[A-Za-z0-9:._-]{1,200}'),
  t3_name: str(1, 200, '[A-Za-z0-9:._/-]{1,200}'),
  t3_code: str(1, 64, '[a-z0-9_]{1,64}'),
  project_id: str(1, 200, '[A-Za-z0-9:._-]{1,200}'),
  grant_bearer: str(43, 43, '[A-Za-z0-9_-]{43}'),
  hostname: str(3, 253, hostnamePattern),
  work_url: str(20, 270, `https://${hostnamePattern}/agent/mcp`),
  team_domain: str(20, 160, '[a-z0-9][a-z0-9.-]{1,120}[.]cloudflareaccess[.]com'),
  audience_tag: str(64, 64, '[0-9a-f]{64}'),
  access_client_id: str(23, 71, '[A-Za-z0-9]{16,64}[.]access'),
  socket_path: str(2, parameters.socket_path_max_bytes, '/[A-Za-z0-9._/-]{1,99}'),
  thread_status: { enum: threadStatuses },
  refusal_reason: { enum: refusalReasons },
  rejection_reason: { enum: rejectionReasons },
  json_object: { type: 'object', required: {}, additional: true },
  gate_id: obj({
    deviceServiceId: ref('uuid'),
    accountId: ref('uuid'),
    routeEpoch: ref('positive_integer'),
  }),
  text_content: arr(obj({ type: cst('text'), text: str(1, 500) }), 1, 1),

  // ----- agent -> gate: tool arguments (the caller never names account, device, agent, room or provider)
  launch_arguments: obj({
    requestId: ref('request_id'),
    projectId: ref('project_id'),
    task: str(1, parameters.task_max_code_points),
    ownerEvent: ref('matrix_event_id'),
    notAfter: ref('millis'),
  }),
  interrupt_arguments: obj({ threadId: ref('thread_id') }),
  read_arguments: obj({ threadId: ref('thread_id') }),
  wait_arguments: obj({ threadId: ref('thread_id') }, { timeoutMs: int(1000, parameters.wait_max_milliseconds) }),
  list_arguments: obj({}, { limit: int(1, parameters.list_max_threads), cursor: str(1, 200, '[A-Za-z0-9_-]{1,200}') }),
  request_arguments: obj({ requestId: ref('request_id'), action: en('status', 'void') }),
  rpc_id: any(int(0, MAX), str(1, 64)),

  // ----- the call the gate builds for T3 (the caller's arguments and headers are never forwarded)
  t3_launch_call: obj({
    projectId: ref('project_id'),
    workspaceStrategy: obj({ type: cst('root') }),
    modelSelection: obj({ instanceId: ref('t3_name'), model: ref('t3_name') }),
    message: str(1, parameters.call_message_max_code_points),
    title: str(1, parameters.derived_title_max_code_points),
    clientRequestId: ref('request_id'),
  }),
  stop_owed: obj({
    scope: en('route', 'agent'),
    at: ref('millis'),
  }),
}

// ----- answers. A variant per class, so a field that must be absent in a class is rejected as unknown.
const base = extra => obj({ gateId: ref('gate_id'), requestId: ref('request_id'), ...extra }, undefined)
const withOpt = (required, optional) => ({ ...obj({ gateId: ref('gate_id'), requestId: ref('request_id'), ...required }), optional })
const variants = {
  none: base({ class: cst('none'), receipt: cst('none') }),
  pending: base({ class: cst('pending'), receipt: cst('admitted'), forwarded: bool }),
  accepted: withOpt(
    { class: cst('accepted'), receipt: cst('launched'), threadId: ref('thread_id') },
    { runId: ref('run_id'), threadStatus: ref('thread_status') },
  ),
  refused: base({ class: cst('refused'), receipt: cst('refused'), reason: ref('refusal_reason') }),
  rejected: base({ class: cst('refused'), receipt: cst('rejected'), reason: ref('rejection_reason') }),
  void: base({ class: cst('refused'), receipt: cst('void'), reason: cst('void_by_agent') }),
  ambiguous: base({
    class: cst('ambiguous'), receipt: cst('admitted'), forwarded: bool,
    cause: en('session_replaced', 'deadline_passed', 'setting_changed', 'not_found'),
  }),
  revoked: base({ class: cst('revoked'), receipt: cst('revoked'), scope: en('route', 'agent') }),
  unavailable: base({ class: cst('unavailable'), receipt: cst('none'), reason: en('provider_not_ready', 'owner_event_unverifiable') }),
  revocation_pending: base({ class: cst('revocation_pending'), receipt: cst('none') }),
}
const launchVariants = ['pending', 'accepted', 'refused', 'rejected', 'void', 'ambiguous', 'revoked', 'unavailable', 'revocation_pending']
const requestVariants = ['none', ...launchVariants]
for (const [name, schema] of Object.entries(variants)) types[`answer_${name}`] = schema
types.launch_answer = any(...launchVariants.map(name => ref(`answer_${name}`)))
types.request_answer = any(...requestVariants.map(name => ref(`answer_${name}`)))

const threadBase = (cls, extra, optional) => ({
  ...obj({ gateId: ref('gate_id'), threadId: ref('thread_id'), class: cst(cls), ...extra }),
  ...(optional ? { optional } : {}),
})
types.thread_revoked = obj({ gateId: ref('gate_id'), class: cst('revoked'), scope: en('route', 'agent') }, { threadId: ref('thread_id') })
types.thread_error = obj({ gateId: ref('gate_id'), class: cst('t3_error'), code: ref('t3_code') }, { threadId: ref('thread_id') })
types.thread_refused = threadBase('refused', { reason: en('not_in_ledger', 'thread_from_earlier_session', 'invalid_arguments') })
types.interrupt_answer = any(
  threadBase('ok', { stopped: bool, status: ref('thread_status') }),
  ref('thread_refused'), ref('thread_revoked'), ref('thread_error'),
)
types.run_summary = obj({ runId: ref('run_id'), ordinal: ref('positive_integer'), status: ref('thread_status') })
types.read_answer = any(
  threadBase('ok', {
    status: ref('thread_status'),
    runs: arr(ref('run_summary'), 0, 100),
    t3: { type: 'object', required: {}, additional: true, maxEncodedBytes: parameters.read_passthrough_max_encoded_bytes },
  }, { activeRunId: ref('run_id') }),
  ref('thread_refused'), ref('thread_revoked'), ref('thread_error'),
)
types.wait_answer = any(
  threadBase('ok', {
    status: ref('thread_status'),
    waitedMs: int(0, parameters.wait_answer_max_milliseconds),
  }, { runId: ref('run_id') }),
  ref('thread_refused'), ref('thread_revoked'), ref('thread_error'),
)
types.list_entry = obj({ threadId: ref('thread_id'), status: ref('thread_status'), mine: bool }, { title: str(1, 200) })
types.list_answer = any(
  obj({
    gateId: ref('gate_id'), class: cst('ok'),
    threads: arr(ref('list_entry'), 0, parameters.list_max_threads),
  }, { nextCursor: str(1, 200, '[A-Za-z0-9_-]{1,200}') }),
  obj({ gateId: ref('gate_id'), class: cst('refused'), reason: cst('invalid_arguments') }),
  ref('thread_revoked'), ref('thread_error'),
)
const envelope = answer => obj({ content: ref('text_content'), structuredContent: ref(answer), isError: bool })
types.launch_result = envelope('launch_answer')
types.request_result = envelope('request_answer')
types.interrupt_result = envelope('interrupt_answer')
types.read_result = envelope('read_answer')
types.wait_result = envelope('wait_answer')
types.list_result = envelope('list_answer')

// ----- JSON-RPC envelopes (the gate speaks plain-request MCP: one JSON reply, no stream, no session id)
const toolCall = (name, args) => obj({ name: cst(name), arguments: ref(args) })
types.tools_call_request = obj({
  jsonrpc: cst('2.0'),
  id: ref('rpc_id'),
  method: cst('tools/call'),
  params: any(
    toolCall('launch', 'launch_arguments'), toolCall('interrupt', 'interrupt_arguments'), toolCall('read', 'read_arguments'),
    toolCall('wait', 'wait_arguments'), toolCall('list', 'list_arguments'), toolCall('request', 'request_arguments'),
  ),
})
types.rpc_request = obj(
  { jsonrpc: cst('2.0'), id: ref('rpc_id'), method: en('initialize', 'ping', 'tools/list') },
  { params: { type: 'object', required: {}, additional: true, maxEncodedBytes: 4096 } },
)
types.gate_error = obj({
  gateId: ref('gate_id'),
  error: obj({ type: en(...admissionErrors.map(entry => entry.type)) }),
})

// ----- receipts, grants, enrollment, sync
const receiptCommon = {
  agentPrincipal: ref('uuid'), requestId: ref('request_id'), paramsHash: ref('sha256'),
  createdAt: ref('millis'), updatedAt: ref('millis'),
}
const admittedFields = {
  ownerEvent: ref('matrix_event_id'), notAfter: ref('millis'), call: ref('t3_launch_call'),
  settingsFingerprint: ref('sha256'), t3SessionId: ref('t3_session_id'), threadId: ref('thread_id'),
  forwarded: bool, forwardCount: ref('nonnegative_integer'),
  routeEpochAtAdmit: ref('positive_integer'), agentGenerationAtAdmit: ref('positive_integer'),
}
const markers = { stopOwed: ref('stop_owed'), settled: en('stopped', 'never_sent', 'nothing_started') }
types.receipt = any(
  obj({ ...receiptCommon, state: cst('admitted'), ...admittedFields }, markers),
  obj({ ...receiptCommon, state: cst('launched'), ...admittedFields }, { ...markers, runId: ref('run_id') }),
  obj({ ...receiptCommon, state: cst('rejected'), reason: ref('rejection_reason'), ...admittedFields }, markers),
  obj({ ...receiptCommon, state: cst('refused'), reason: ref('refusal_reason') }, { ownerEvent: ref('matrix_event_id'), notAfter: ref('millis') }),
  obj({ ...receiptCommon, state: cst('void'), reason: cst('void_by_agent') }),
)
types.grant_record = obj({
  grantHash: ref('sha256'), accountId: ref('uuid'), deviceServiceId: ref('uuid'), agentPrincipal: ref('uuid'),
  routeEpoch: ref('positive_integer'), agentGeneration: ref('positive_integer'),
  mintedAt: ref('millis'), expiresAt: ref('millis'),
})
types.grant_carry = obj({
  gateId: ref('gate_id'), agentPrincipal: ref('uuid'), grant: ref('grant_bearer'),
  agentGeneration: ref('positive_integer'), mintedAt: ref('millis'), expiresAt: ref('millis'),
})
types.agent_enrollment = obj({
  workUrl: ref('work_url'), gateId: ref('gate_id'), agentPrincipal: ref('uuid'),
  accessClientId: ref('access_client_id'), grant: ref('grant_bearer'),
  agentGeneration: ref('positive_integer'), mintedAt: ref('millis'), expiresAt: ref('millis'),
  launchDeadlineSeconds: int(1, 600),
})
types.enrollment_facts = obj({
  surface: cst('work'),
  workHostname: ref('hostname'),
  workUrl: ref('work_url'),
  accessTeamDomain: ref('team_domain'),
  accessAudienceTag: ref('audience_tag'),
  accessClientIds: arr(ref('access_client_id'), 1, 2, true),
  sessionDurationSeconds: int(60, 86400),
  socketPath: ref('socket_path'),
  gateId: ref('gate_id'),
}, {
  workGrant: obj({ acceptedAt: ref('millis'), routeEpoch: ref('positive_integer') }),
})
types.sync_pull = obj({
  deviceServiceId: ref('uuid'), accountId: ref('uuid'),
  appliedSeq: ref('nonnegative_integer'), routeEpoch: ref('positive_integer'),
})
types.sync_change = any(
  obj({ seq: ref('positive_integer'), kind: cst('agent_added'), agentPrincipal: ref('uuid'), at: ref('millis') }),
  obj({ seq: ref('positive_integer'), kind: cst('agent_removed'), agentPrincipal: ref('uuid'), scope: en('owner', 'this_mac'), at: ref('millis') }),
  obj({ seq: ref('positive_integer'), kind: cst('device_revoked'), at: ref('millis') }),
)
types.sync_page = obj({
  deviceServiceId: ref('uuid'), accountId: ref('uuid'), issuedAt: ref('millis'),
  fromSeq: ref('nonnegative_integer'), headSeq: ref('nonnegative_integer'),
  entitled: arr(ref('uuid'), 0, parameters.entitled_agents_max, true),
  changes: arr(ref('sync_change'), 0, parameters.sync_page_changes_max),
  hasMore: bool,
})
types.sync_ack = obj({
  deviceServiceId: ref('uuid'), accountId: ref('uuid'),
  appliedSeq: ref('nonnegative_integer'), settledSeq: ref('nonnegative_integer'),
  routeEpoch: ref('positive_integer'), appliedAt: ref('millis'),
})
types.mac_event = obj({
  deviceServiceId: ref('uuid'), accountId: ref('uuid'),
  kind: en('route_closed', 'route_opened', 'agent_closed', 'agent_opened'),
  routeEpoch: ref('positive_integer'), at: ref('millis'),
}, { agentPrincipal: ref('uuid'), agentGeneration: ref('positive_integer') })

// ----- test vectors
types.thread_id_vector = obj({ t3SessionId: ref('t3_session_id'), requestId: ref('request_id'), threadId: ref('thread_id') })
types.params_hash_vector = obj({
  projectId: ref('project_id'), task: str(1, parameters.task_max_code_points),
  ownerEvent: ref('matrix_event_id'), paramsHash: ref('sha256'),
})
const failureList = names => arr(en(...names), 0, names.length, true)
types.admission_vector = obj({
  caseId: str(1, 80, '[a-z][a-z0-9_-]*'),
  failing: failureList(admissionOrder.map(entry => entry[0])),
  expect: any(cst('admitted'), obj({ status: int(100, 599), type: en(...admissionErrors.map(entry => entry.type)) })),
})
types.launch_vector = obj({
  caseId: str(1, 80, '[a-z][a-z0-9_-]*'),
  rowExists: bool,
  failing: failureList(launchOrder.map(entry => entry[0])),
  expect: any(
    cst('admitted'), cst('answer_from_row'),
    obj({ class: en('refused', 'unavailable', 'revocation_pending') }, { reason: str(1, 64) }),
  ),
})
types.freshness_vector = obj({
  caseId: str(1, 80, '[a-z][a-z0-9_-]*'),
  ageSeconds: ref('nonnegative_integer'), boundSeconds: ref('positive_integer'),
  headRegressed: bool, expect: en('fresh', 'stale'),
})
types.owner_event_age_vector = obj({
  caseId: str(1, 80, '[a-z][a-z0-9_-]*'),
  ageSeconds: int(-MAX, MAX), maxAgeSeconds: ref('positive_integer'), skewSeconds: ref('nonnegative_integer'),
  expect: en('ok', 'owner_event_too_old', 'owner_event_future'),
})
types.deadline_vector = obj({
  caseId: str(1, 80, '[a-z][a-z0-9_-]*'),
  notAfterMinusNowSeconds: int(-MAX, MAX), launchDeadlineSeconds: ref('positive_integer'), skewSeconds: ref('nonnegative_integer'),
  expect: en('ok', 'expired', 'deadline_too_long'),
})
types.revocation_scope_vector = obj({
  caseId: str(1, 80, '[a-z][a-z0-9_-]*'),
  event: en(
    'switch_off', 'sign_out', 'work_off', 'device_revoked', 'agent_removed_owner', 'agent_removed_this_mac', 'rollback_restore',
  ),
  madeOn: en('mac', 'platform'),
  scope: en('route', 'agent'),
  counter: en('routeEpoch', 'agentGeneration'),
})

// ---------------------------------------------------------------------------------------------
// Directions: the fields a sender in that direction must never send, at any depth
// ---------------------------------------------------------------------------------------------
const secrets = ['*secret*', '*token*', '*bearer*', '*authorization*', '*cookie*', '*assertion*', '*password*']
const t3Internals = ['t3Session', 't3SessionId', 'ownerSession', 'bearer', 'sessionId']
const directions = {
  agent_to_gate: {
    forbidden_fields: [
      'agent', 'agentId', 'agentPrincipal', 'account', 'accountId', 'owner', 'ownerId', 'ownerPrincipal',
      'device', 'deviceId', 'deviceServiceId', 'gateId', 'routeEpoch', 'agentGeneration', 'generation', 'epoch',
      'room', 'roomId', 'conversation', 'grant', 'headers',
      'scratch', 'attachments', 'delegatedFrom', 'environmentId', 'runtimeMode', 'modelSelection',
      'provider', 'providerId', 'providerInstanceId', 'instanceId', 'workspaceStrategy', 'title',
      'T3-Mode-Limit', 'clientRequestId', ...t3Internals, ...secrets,
    ],
  },
  gate_to_agent: {
    forbidden_fields: [
      'grant', 'call', 'ownerEvent', 'ownerText', 'ownerEventBody', 'paramsHash', 'settingsFingerprint',
      'socketPath', ...t3Internals, ...secrets,
    ],
  },
  gate_to_t3: {
    forbidden_fields: [
      'scratch', 'attachments', 'delegatedFrom', 'environmentId', 'runtimeMode', 'T3-Mode-Limit',
      'agent', 'agentPrincipal', 'grant', ...secrets,
    ],
  },
  mac_internal: {
    forbidden_fields: ['grant', ...secrets],
  },
  mac_to_platform: {
    forbidden_fields: [
      'grant', 'task', 'prompt', 'message', 'content', 'body', 'threadId', 'requestId', 'ownerEvent', 'call',
      ...t3Internals, ...secrets,
    ],
  },
  mac_to_platform_grant: {
    forbidden_fields: [
      'task', 'prompt', 'message', 'content', 'body', 'threadId', 'requestId', 'ownerEvent', 'call',
      ...t3Internals, ...secrets,
    ],
  },
  platform_to_mac: {
    forbidden_fields: [
      'grant', 'grantHash', 'routeEpoch', 'agentGeneration', 'generation', 'epoch', 'task', 'prompt',
      ...t3Internals, ...secrets,
    ],
  },
  platform_to_agent: {
    forbidden_fields: ['socketPath', 'task', 'prompt', ...t3Internals, ...secrets],
  },
  platform_record: {
    forbidden_fields: ['grant', 'grantHash', ...t3Internals, ...secrets],
  },
  test_vector: { forbidden_fields: ['grant', ...secrets] },
}

const messages = {
  'work.tools_call.request': { direction: 'agent_to_gate', schema: ref('tools_call_request') },
  'work.rpc.request': { direction: 'agent_to_gate', schema: ref('rpc_request') },
  'work.launch.result': { direction: 'gate_to_agent', schema: ref('launch_result') },
  'work.request.result': { direction: 'gate_to_agent', schema: ref('request_result') },
  'work.interrupt.result': { direction: 'gate_to_agent', schema: ref('interrupt_result') },
  'work.read.result': { direction: 'gate_to_agent', schema: ref('read_result') },
  'work.wait.result': { direction: 'gate_to_agent', schema: ref('wait_result') },
  'work.list.result': { direction: 'gate_to_agent', schema: ref('list_result') },
  'work.gate.error': { direction: 'gate_to_agent', schema: ref('gate_error') },
  'work.t3.launch_call': { direction: 'gate_to_t3', schema: ref('t3_launch_call') },
  'work.receipt': { direction: 'mac_internal', schema: ref('receipt') },
  'work.grant.record': { direction: 'mac_internal', schema: ref('grant_record') },
  'work.grant.carry': { direction: 'mac_to_platform_grant', schema: ref('grant_carry') },
  'work.agent.enrollment': { direction: 'platform_to_agent', schema: ref('agent_enrollment') },
  'work.enrollment.facts': { direction: 'platform_record', schema: ref('enrollment_facts') },
  'work.sync.pull': { direction: 'mac_to_platform', schema: ref('sync_pull') },
  'work.sync.page': { direction: 'platform_to_mac', schema: ref('sync_page') },
  'work.sync.ack': { direction: 'mac_to_platform', schema: ref('sync_ack') },
  'work.mac.event': { direction: 'mac_to_platform', schema: ref('mac_event') },
  'work.vector.thread_id': { direction: 'test_vector', schema: ref('thread_id_vector') },
  'work.vector.params_hash': { direction: 'test_vector', schema: ref('params_hash_vector') },
  'work.vector.admission': { direction: 'test_vector', schema: ref('admission_vector') },
  'work.vector.launch': { direction: 'test_vector', schema: ref('launch_vector') },
  'work.vector.freshness': { direction: 'test_vector', schema: ref('freshness_vector') },
  'work.vector.owner_event_age': { direction: 'test_vector', schema: ref('owner_event_age_vector') },
  'work.vector.deadline': { direction: 'test_vector', schema: ref('deadline_vector') },
  'work.vector.revocation_scope': { direction: 'test_vector', schema: ref('revocation_scope_vector') },
}

const invariants = [
  { id: 'ack_settled_not_after_applied', message: 'work.sync.ack', op: 'le', left: 'settledSeq', right: ['appliedSeq'], required: true },
  { id: 'page_from_not_after_head', message: 'work.sync.page', op: 'le', left: 'fromSeq', right: ['headSeq'], required: true },
  { id: 'carry_expiry_bounded', message: 'work.grant.carry', op: 'le', left: 'expiresAt', right: ['mintedAt'], offset: parameters.grant_lifetime_seconds * 1000, required: true },
  { id: 'carry_expiry_after_mint', message: 'work.grant.carry', op: 'le', left: 'mintedAt', right: ['expiresAt'], required: true },
  { id: 'enrollment_expiry_bounded', message: 'work.agent.enrollment', op: 'le', left: 'expiresAt', right: ['mintedAt'], offset: parameters.grant_lifetime_seconds * 1000, required: true },
  { id: 'enrollment_expiry_after_mint', message: 'work.agent.enrollment', op: 'le', left: 'mintedAt', right: ['expiresAt'], required: true },
  { id: 'record_expiry_bounded', message: 'work.grant.record', op: 'le', left: 'expiresAt', right: ['mintedAt'], offset: parameters.grant_lifetime_seconds * 1000, required: true },
  { id: 'record_expiry_after_mint', message: 'work.grant.record', op: 'le', left: 'mintedAt', right: ['expiresAt'], required: true },
  { id: 'call_binds_request_id', message: 'work.receipt', op: 'same', left: 'call.clientRequestId', right: 'requestId' },
]

const stateMachines = {
  receipt: {
    states: ['admitted', 'launched', 'rejected', 'refused', 'void', 'stop_owed', 'stopped', 'settled_never_sent', 'settled_nothing_started'],
    initial: ['admitted', 'refused', 'void'],
    terminal: ['rejected', 'refused', 'void', 'stopped', 'settled_never_sent', 'settled_nothing_started'],
    transitions: [
      ['admitted', 'launched', 't3_reply_or_read'],
      ['admitted', 'rejected', 't3_typed_refusal'],
      ['admitted', 'stop_owed', 'revocation_cutoff'],
      ['launched', 'stop_owed', 'revocation_cutoff'],
      ['stop_owed', 'stopped', 'thread_stopped_and_confirmed'],
      ['stop_owed', 'settled_never_sent', 'forwarded_mark_unset'],
      ['stop_owed', 'settled_nothing_started', 'restart_read_or_typed_refusal'],
    ],
  },
  request_record: {
    states: [
      'created', 'dispatching', 'launched', 'completed', 'failed', 'cancelled', 'interrupted', 'rolled_back',
      'not_sent', 'refused', 'void', 'unknown', 'revoked',
    ],
    initial: ['created'],
    terminal: ['completed', 'failed', 'cancelled', 'interrupted', 'rolled_back', 'not_sent', 'refused', 'void', 'revoked'],
    transitions: [
      ['created', 'dispatching', 'single_winner_claim'],
      ['dispatching', 'not_sent', 'probe_no_status_answer'],
      ['dispatching', 'launched', 'receipt_launched'],
      ['dispatching', 'refused', 'receipt_refused_rejected'],
      ['dispatching', 'void', 'receipt_void'],
      ['dispatching', 'unknown', 'reconcile_bound_passed'],
      ['dispatching', 'revoked', 'revoked_answer'],
      ['launched', 'completed', 't3_status_completed'],
      ['launched', 'failed', 't3_status_failed'],
      ['launched', 'cancelled', 't3_status_cancelled'],
      ['launched', 'interrupted', 't3_status_interrupted'],
      ['launched', 'rolled_back', 't3_status_rolled_back'],
      ['launched', 'revoked', 'revoked_answer'],
      ['unknown', 'launched', 'late_receipt_launched'],
      ['unknown', 'refused', 'late_receipt_refused_rejected'],
      ['unknown', 'void', 'late_receipt_void'],
      ['unknown', 'revoked', 'late_revoked_answer'],
    ],
  },
  revocation: {
    states: ['cutoff', 'silenced', 'drained', 'stopped', 'settled', 'acknowledged'],
    initial: ['cutoff'],
    terminal: ['acknowledged'],
    transitions: [
      ['cutoff', 'silenced', 'silence_replies'],
      ['silenced', 'drained', 'drain_forwarded_calls'],
      ['drained', 'stopped', 'stop_owed_threads'],
      ['stopped', 'settled', 'settle_unseen_launches'],
      ['settled', 'acknowledged', 'acknowledge'],
    ],
  },
}

// ---------------------------------------------------------------------------------------------
// Synthetic values (no real identity, no real secret)
// ---------------------------------------------------------------------------------------------
const AGENT_A = '67000000-0000-4000-8000-000000000001'
const AGENT_B = '67000000-0000-4000-8000-000000000002'
const ACCOUNT = '67000000-0000-4000-8000-0000000000a1'
const DEVICE = '67000000-0000-4000-8000-0000000000d1'
const gateId = { deviceServiceId: DEVICE, accountId: ACCOUNT, routeEpoch: 3 }
const requestId = b64u('work-route request 1').slice(0, 22)
const requestId2 = b64u('work-route request 2').slice(0, 22)
const ownerEvent = `$${b64u('work-route owner event 1')}`
const ownerEvent2 = `$${b64u('work-route owner event 2')}`
const sessionId = 'session-a-7f3c'
const projectId = 'project-reports'
const task = 'List the PDFs in the Reports folder and write their names to index.txt.'
const paramsHash = sha(JSON.stringify([projectId, task, ownerEvent]))
const threadId = `mcp:launch:${sha(JSON.stringify([`client:${sessionId}`, requestId]))}`
const runId = `run:thread:${threadId}:ordinal:1`
const grantBearer = b64u('synthetic grant a').slice(0, 43)
const now = 1795000000000
const call = {
  projectId,
  workspaceStrategy: { type: 'root' },
  modelSelection: { instanceId: 'atum', model: 'atum-default' },
  message: `OWNER (verified, event ${ownerEvent}):\nlist the PDFs in Reports\n\nASSISTANT (unverified):\n${task}`,
  title: 'List the PDFs in the Reports folder',
  clientRequestId: requestId,
}
const content = text => [{ type: 'text', text }]
const env = (answer, isError, text) => ({ content: content(text), structuredContent: answer, isError })
const gid = { ...gateId }
const answer = (extra, id = requestId) => ({ gateId: gid, requestId: id, ...extra })
const A = {
  none: answer({ class: 'none', receipt: 'none' }),
  pending: answer({ class: 'pending', receipt: 'admitted', forwarded: true }),
  accepted: answer({ class: 'accepted', receipt: 'launched', threadId, runId, threadStatus: 'running' }),
  acceptedNoRun: answer({ class: 'accepted', receipt: 'launched', threadId }),
  refused: answer({ class: 'refused', receipt: 'refused', reason: 'event_already_used' }, requestId2),
  rejected: answer({ class: 'refused', receipt: 'rejected', reason: 't3_invalid_request' }),
  void: answer({ class: 'refused', receipt: 'void', reason: 'void_by_agent' }),
  ambiguous: answer({ class: 'ambiguous', receipt: 'admitted', forwarded: true, cause: 'session_replaced' }),
  revoked: answer({ class: 'revoked', receipt: 'revoked', scope: 'agent' }),
  unavailable: answer({ class: 'unavailable', receipt: 'none', reason: 'provider_not_ready' }),
  revocationPending: answer({ class: 'revocation_pending', receipt: 'none' }),
}

// ---------------------------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------------------------
const fixtures = []
const bodies = new Map()
const fx = (name, message, expect, body, violation) => {
  const file = `fixtures/${name}.json`
  if (bodies.has(file)) throw new Error(`duplicate fixture ${file}`)
  bodies.set(file, body)
  fixtures.push({ file, message, expect, ...(violation ? { violation } : {}) })
}
const seq = (name, machine, expect, steps, violation) => {
  const file = `fixtures/${name}.json`
  bodies.set(file, { steps })
  fixtures.push({ file, machine, expect, ...(violation ? { violation } : {}) })
}
const rpc = (name, args, id = 1) => ({ jsonrpc: '2.0', id, method: 'tools/call', params: { name, arguments: args } })
const launchArgs = { requestId, projectId, task, ownerEvent, notAfter: now + 120000 }

// ----- agent -> gate
fx('call-launch.accept', 'work.tools_call.request', 'accept', rpc('launch', launchArgs))
fx('call-interrupt.accept', 'work.tools_call.request', 'accept', rpc('interrupt', { threadId }, 2))
fx('call-read.accept', 'work.tools_call.request', 'accept', rpc('read', { threadId }, 3))
fx('call-wait.accept', 'work.tools_call.request', 'accept', rpc('wait', { threadId, timeoutMs: 50000 }, 4))
fx('call-list.accept', 'work.tools_call.request', 'accept', rpc('list', { limit: 20 }, 5))
fx('call-request-status.accept', 'work.tools_call.request', 'accept', rpc('request', { requestId, action: 'status' }, 'probe-1'))
fx('call-request-void.accept', 'work.tools_call.request', 'accept', rpc('request', { requestId: requestId2, action: 'void' }, 7))
fx('call-send.reject', 'work.tools_call.request', 'reject', rpc('send', { threadId, message: 'hello' }), 'variant')
fx('call-schedule-task.reject', 'work.tools_call.request', 'reject', rpc('schedule_task', { requestId }), 'variant')
fx('call-launch-scratch.reject', 'work.tools_call.request', 'reject', rpc('launch', { ...launchArgs, scratch: true }), 'forbidden_field')
fx('call-launch-attachments.reject', 'work.tools_call.request', 'reject', rpc('launch', { ...launchArgs, attachments: [] }), 'forbidden_field')
fx('call-launch-delegated-from.reject', 'work.tools_call.request', 'reject', rpc('launch', { ...launchArgs, delegatedFrom: 'x' }), 'forbidden_field')
fx('call-launch-environment.reject', 'work.tools_call.request', 'reject', rpc('launch', { ...launchArgs, environmentId: 'other' }), 'forbidden_field')
fx('call-launch-provider.reject', 'work.tools_call.request', 'reject', rpc('launch', { ...launchArgs, modelSelection: { instanceId: 'x', model: 'y' } }), 'forbidden_field')
fx('call-launch-title.reject', 'work.tools_call.request', 'reject', rpc('launch', { ...launchArgs, title: 'mine' }), 'forbidden_field')
fx('call-launch-room.reject', 'work.tools_call.request', 'reject', rpc('launch', { ...launchArgs, roomId: '!r:example.org' }), 'forbidden_field')
fx('call-launch-agent.reject', 'work.tools_call.request', 'reject', rpc('launch', { ...launchArgs, agentPrincipal: AGENT_B }), 'forbidden_field')
fx('call-launch-unknown-field.reject', 'work.tools_call.request', 'reject', rpc('launch', { ...launchArgs, note: 'x' }), 'variant')
fx('call-launch-missing-event.reject', 'work.tools_call.request', 'reject', rpc('launch', { requestId, projectId, task, notAfter: now }), 'variant')
fx('call-launch-bad-event.reject', 'work.tools_call.request', 'reject', rpc('launch', { ...launchArgs, ownerEvent: 'not-an-event' }), 'variant')
fx('call-wait-too-long.reject', 'work.tools_call.request', 'reject', rpc('wait', { threadId, timeoutMs: 120000 }), 'variant')
fx('call-request-bad-action.reject', 'work.tools_call.request', 'reject', rpc('request', { requestId, action: 'delete' }), 'variant')
fx('call-launch-task-too-long.reject', 'work.tools_call.request', 'reject', rpc('launch', { ...launchArgs, task: 'x'.repeat(parameters.task_max_code_points + 1) }), 'variant')
fx('rpc-initialize.accept', 'work.rpc.request', 'accept', { jsonrpc: '2.0', id: 0, method: 'initialize', params: { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'hermes', version: '1' } } })
fx('rpc-tools-list.accept', 'work.rpc.request', 'accept', { jsonrpc: '2.0', id: 1, method: 'tools/list' })
fx('rpc-resources-list.reject', 'work.rpc.request', 'reject', { jsonrpc: '2.0', id: 1, method: 'resources/list' }, 'enum')

// ----- gate -> agent
fx('result-launch-pending.accept', 'work.launch.result', 'accept', env(A.pending, false, 'The Mac has the request and has not answered yet.'))
fx('result-launch-accepted.accept', 'work.launch.result', 'accept', env(A.accepted, false, 'Started on the Mac.'))
fx('result-launch-accepted-no-run.accept', 'work.launch.result', 'accept', env(A.acceptedNoRun, false, 'Started on the Mac.'))
fx('result-launch-refused.accept', 'work.launch.result', 'accept', env(A.refused, true, 'Refused: the owner message was already used.'))
fx('result-launch-rejected.accept', 'work.launch.result', 'accept', env(A.rejected, true, 'Refused by the work server.'))
fx('result-launch-void.accept', 'work.launch.result', 'accept', env(A.void, true, 'This request was voided.'))
fx('result-launch-ambiguous.accept', 'work.launch.result', 'accept', env(A.ambiguous, true, 'Could not confirm whether it ran.'))
fx('result-launch-revoked.accept', 'work.launch.result', 'accept', env(A.revoked, true, 'Stopped: access was withdrawn.'))
fx('result-launch-unavailable.accept', 'work.launch.result', 'accept', env(A.unavailable, true, 'Not ready yet. Nothing was claimed.'))
fx('result-launch-revocation-pending.accept', 'work.launch.result', 'accept', env(A.revocationPending, true, 'A stop is still being settled.'))
fx('result-launch-none.reject', 'work.launch.result', 'reject', env(A.none, false, 'No such request.'), 'variant')
fx('result-launch-revoked-with-thread.reject', 'work.launch.result', 'reject', env({ ...A.revoked, threadId }, true, 'Stopped.'), 'variant')
fx('result-launch-accepted-without-thread.reject', 'work.launch.result', 'reject', env({ gateId: gid, requestId, class: 'accepted', receipt: 'launched' }, false, 'Started.'), 'variant')
fx('result-launch-no-gate-id.reject', 'work.launch.result', 'reject', env({ requestId, class: 'pending', receipt: 'admitted', forwarded: false }, false, 'Pending.'), 'variant')
fx('result-launch-leaks-session.reject', 'work.launch.result', 'reject', env({ ...A.accepted, t3SessionId: sessionId }, false, 'Started.'), 'forbidden_field')
fx('result-launch-leaks-owner-text.reject', 'work.launch.result', 'reject', env({ ...A.refused, ownerEventBody: 'secret words' }, true, 'Refused.'), 'forbidden_field')
fx('result-launch-refused-wrong-receipt.reject', 'work.launch.result', 'reject', env({ ...A.refused, receipt: 'launched' }, true, 'Refused.'), 'variant')
fx('result-launch-rejected-gate-reason.reject', 'work.launch.result', 'reject', env({ ...A.rejected, reason: 'expired' }, true, 'Refused.'), 'variant')
fx('result-request-none.accept', 'work.request.result', 'accept', env(A.none, false, 'No such request.'))
fx('result-request-launched.accept', 'work.request.result', 'accept', env(A.accepted, false, 'Started on the Mac.'))
fx('result-request-void.accept', 'work.request.result', 'accept', env(A.void, true, 'This request was voided.'))
fx('result-request-error-flag-text.reject', 'work.request.result', 'reject', { content: [], structuredContent: A.none, isError: false }, 'bound')
fx('result-interrupt-ok.accept', 'work.interrupt.result', 'accept', env({ gateId: gid, threadId, class: 'ok', stopped: true, status: 'interrupted' }, false, 'Stopped.'))
fx('result-interrupt-not-in-ledger.accept', 'work.interrupt.result', 'accept', env({ gateId: gid, threadId, class: 'refused', reason: 'not_in_ledger' }, true, 'That thread is not yours to stop.'))
fx('result-interrupt-earlier-session.accept', 'work.interrupt.result', 'accept', env({ gateId: gid, threadId, class: 'refused', reason: 'thread_from_earlier_session' }, true, 'Only the owner can stop that thread now.'))
fx('result-interrupt-revoked.accept', 'work.interrupt.result', 'accept', env({ gateId: gid, class: 'revoked', scope: 'route' }, true, 'Access was withdrawn.'))
fx('result-interrupt-t3-error.accept', 'work.interrupt.result', 'accept', env({ gateId: gid, threadId, class: 't3_error', code: 'thread_not_found' }, true, 'No such thread.'))
fx('result-interrupt-bad-reason.reject', 'work.interrupt.result', 'reject', env({ gateId: gid, threadId, class: 'refused', reason: 'because' }, true, 'No.'), 'variant')
fx('result-read-ok.accept', 'work.read.result', 'accept', env({
  gateId: gid, threadId, class: 'ok', status: 'running', activeRunId: runId,
  runs: [{ runId, ordinal: 1, status: 'running' }], t3: { messages: [{ role: 'user', text: 'list the PDFs' }] },
}, false, 'Read.'))
fx('result-read-revoked.accept', 'work.read.result', 'accept', env({ gateId: gid, threadId, class: 'revoked', scope: 'agent' }, true, 'Access was withdrawn.'))
fx('result-read-revoked-with-content.reject', 'work.read.result', 'reject', env({ gateId: gid, threadId, class: 'revoked', scope: 'agent', t3: { messages: [] } }, true, 'Withdrawn.'), 'variant')
fx('result-wait-completed.accept', 'work.wait.result', 'accept', env({ gateId: gid, threadId, class: 'ok', status: 'completed', runId, waitedMs: 12300 }, false, 'Finished.'))
fx('result-wait-no-run-yet.accept', 'work.wait.result', 'accept', env({ gateId: gid, threadId, class: 'ok', status: 'no_run_yet', waitedMs: 0 }, false, 'No run yet.'))
fx('result-wait-too-long.reject', 'work.wait.result', 'reject', env({ gateId: gid, threadId, class: 'ok', status: 'running', waitedMs: 180000 }, false, 'Still running.'), 'variant')
fx('result-list-ok.accept', 'work.list.result', 'accept', env({
  gateId: gid, class: 'ok', threads: [{ threadId, status: 'running', mine: true, title: 'List the PDFs' }, { threadId: 'thread-owner-1', status: 'idle', mine: false }],
}, false, 'Two threads.'))
fx('result-list-too-many.reject', 'work.list.result', 'reject', env({
  gateId: gid, class: 'ok', threads: Array.from({ length: 101 }, (_, index) => ({ threadId: `thread-${index}`, status: 'idle', mine: false })),
}, false, 'Many.'), 'variant')
fx('gate-error-revoked.accept', 'work.gate.error', 'accept', { gateId: gid, error: { type: 'revoked' } })
fx('gate-error-stale.accept', 'work.gate.error', 'accept', { gateId: gid, error: { type: 'stale_entitlements' } })
fx('gate-error-tool-not-allowed.accept', 'work.gate.error', 'accept', { gateId: gid, error: { type: 'tool_not_allowed' } })
fx('gate-error-unknown-type.reject', 'work.gate.error', 'reject', { gateId: gid, error: { type: 'teapot' } }, 'enum')
fx('gate-error-no-gate-id.reject', 'work.gate.error', 'reject', { error: { type: 'revoked' } }, 'missing')
fx('gate-error-carries-detail.reject', 'work.gate.error', 'reject', { gateId: gid, error: { type: 'bad_assertion', assertion: 'eyJhbGciOi' } }, 'forbidden_field')

// ----- the call the gate builds
fx('t3-call.accept', 'work.t3.launch_call', 'accept', call)
fx('t3-call-scratch.reject', 'work.t3.launch_call', 'reject', { ...call, scratch: true }, 'forbidden_field')
fx('t3-call-attachments.reject', 'work.t3.launch_call', 'reject', { ...call, attachments: [] }, 'forbidden_field')
fx('t3-call-delegated-from.reject', 'work.t3.launch_call', 'reject', { ...call, delegatedFrom: 'x' }, 'forbidden_field')
fx('t3-call-environment.reject', 'work.t3.launch_call', 'reject', { ...call, environmentId: 'e' }, 'forbidden_field')
fx('t3-call-runtime-mode.reject', 'work.t3.launch_call', 'reject', { ...call, runtimeMode: 'full-access' }, 'forbidden_field')
fx('t3-call-worktree.reject', 'work.t3.launch_call', 'reject', { ...call, workspaceStrategy: { type: 'worktree' } }, 'const')

// ----- receipts
const admittedRow = {
  agentPrincipal: AGENT_A, requestId, paramsHash, createdAt: now, updatedAt: now, state: 'admitted',
  ownerEvent, notAfter: now + 120000, call, settingsFingerprint: sha('settings-1'), t3SessionId: sessionId, threadId,
  forwarded: false, forwardCount: 0, routeEpochAtAdmit: 3, agentGenerationAtAdmit: 2,
}
fx('receipt-admitted.accept', 'work.receipt', 'accept', admittedRow)
fx('receipt-launched.accept', 'work.receipt', 'accept', { ...admittedRow, state: 'launched', forwarded: true, forwardCount: 1, runId })
fx('receipt-launched-stop-owed.accept', 'work.receipt', 'accept', { ...admittedRow, state: 'launched', forwarded: true, forwardCount: 1, stopOwed: { scope: 'agent', at: now + 5000 } })
fx('receipt-admitted-settled-never-sent.accept', 'work.receipt', 'accept', { ...admittedRow, stopOwed: { scope: 'route', at: now + 5000 }, settled: 'never_sent' })
fx('receipt-rejected.accept', 'work.receipt', 'accept', { ...admittedRow, state: 'rejected', reason: 't3_model_unavailable', forwarded: true, forwardCount: 1 })
fx('receipt-refused.accept', 'work.receipt', 'accept', { agentPrincipal: AGENT_A, requestId: requestId2, paramsHash, createdAt: now, updatedAt: now, state: 'refused', reason: 'event_already_used', ownerEvent })
fx('receipt-void.accept', 'work.receipt', 'accept', { agentPrincipal: AGENT_A, requestId: requestId2, paramsHash: sha('void'), createdAt: now, updatedAt: now, state: 'void', reason: 'void_by_agent' })
fx('receipt-call-other-request.reject', 'work.receipt', 'reject', { ...admittedRow, call: { ...call, clientRequestId: requestId2 } }, 'invariant')
fx('receipt-launched-without-thread.reject', 'work.receipt', 'reject', (({ threadId: _omit, ...rest }) => ({ ...rest, state: 'launched' }))(admittedRow), 'variant')
fx('receipt-admitted-with-reason.reject', 'work.receipt', 'reject', { ...admittedRow, reason: 'expired' }, 'variant')
fx('receipt-refused-with-thread.reject', 'work.receipt', 'reject', { agentPrincipal: AGENT_A, requestId, paramsHash, createdAt: now, updatedAt: now, state: 'refused', reason: 'expired', threadId }, 'variant')
fx('receipt-holds-session-bearer.reject', 'work.receipt', 'reject', { ...admittedRow, t3Bearer: 'x' }, 'forbidden_field')

// ----- grants, enrollment
const mintedAt = now - 86400000
fx('grant-record.accept', 'work.grant.record', 'accept', {
  grantHash: sha(grantBearer), accountId: ACCOUNT, deviceServiceId: DEVICE, agentPrincipal: AGENT_A,
  routeEpoch: 3, agentGeneration: 2, mintedAt, expiresAt: mintedAt + 2592000000,
})
fx('grant-record-lifetime.reject', 'work.grant.record', 'reject', {
  grantHash: sha(grantBearer), accountId: ACCOUNT, deviceServiceId: DEVICE, agentPrincipal: AGENT_A,
  routeEpoch: 3, agentGeneration: 2, mintedAt, expiresAt: mintedAt + 2592000001,
}, 'invariant')
fx('grant-record-expired-before-mint.reject', 'work.grant.record', 'reject', {
  grantHash: sha(grantBearer), accountId: ACCOUNT, deviceServiceId: DEVICE, agentPrincipal: AGENT_A,
  routeEpoch: 3, agentGeneration: 2, mintedAt, expiresAt: mintedAt - 1,
}, 'invariant')
fx('grant-carry.accept', 'work.grant.carry', 'accept', {
  gateId: gid, agentPrincipal: AGENT_A, grant: grantBearer, agentGeneration: 2, mintedAt, expiresAt: mintedAt + 2592000000,
})
fx('grant-carry-lifetime.reject', 'work.grant.carry', 'reject', {
  gateId: gid, agentPrincipal: AGENT_A, grant: grantBearer, agentGeneration: 2, mintedAt, expiresAt: mintedAt + 2592000001,
}, 'invariant')
fx('grant-carry-expired-before-mint.reject', 'work.grant.carry', 'reject', {
  gateId: gid, agentPrincipal: AGENT_A, grant: grantBearer, agentGeneration: 2, mintedAt, expiresAt: mintedAt - 1,
}, 'invariant')
fx('grant-carry-short-bearer.reject', 'work.grant.carry', 'reject', {
  gateId: gid, agentPrincipal: AGENT_A, grant: 'short', agentGeneration: 2, mintedAt, expiresAt: mintedAt + 1000,
}, 'bound')
fx('grant-carry-with-t3-session.reject', 'work.grant.carry', 'reject', {
  gateId: gid, agentPrincipal: AGENT_A, grant: grantBearer, agentGeneration: 2, mintedAt, expiresAt: mintedAt + 1000, t3SessionId: sessionId,
}, 'forbidden_field')
const enrollment = {
  workUrl: 'https://work-7f3c2a1d.example.org/agent/mcp', gateId: gid, agentPrincipal: AGENT_A,
  accessClientId: 'a1b2c3d4e5f60718.access', grant: grantBearer, agentGeneration: 2, mintedAt, expiresAt: mintedAt + 2592000000,
  launchDeadlineSeconds: 120,
}
fx('agent-enrollment.accept', 'work.agent.enrollment', 'accept', enrollment)
fx('agent-enrollment-lifetime.reject', 'work.agent.enrollment', 'reject', { ...enrollment, expiresAt: mintedAt + 2592000001 }, 'invariant')
fx('agent-enrollment-expired-before-mint.reject', 'work.agent.enrollment', 'reject', { ...enrollment, expiresAt: mintedAt - 1 }, 'invariant')
fx('agent-enrollment-socket-path.reject', 'work.agent.enrollment', 'reject', { ...enrollment, socketPath: '/tmp/atum-work/gate.sock' }, 'forbidden_field')
fx('agent-enrollment-http.reject', 'work.agent.enrollment', 'reject', { ...enrollment, workUrl: 'http://work-7f3c2a1d.example.org/agent/mcp' }, 'pattern')
const facts = {
  surface: 'work', workHostname: 'work-7f3c2a1d.example.org', workUrl: 'https://work-7f3c2a1d.example.org/agent/mcp',
  accessTeamDomain: 'atum-team.cloudflareaccess.com', accessAudienceTag: sha('work application audience'),
  accessClientIds: ['a1b2c3d4e5f60718.access'], sessionDurationSeconds: 3600,
  socketPath: '/Users/example/.atum/w/7f3c/gate.sock', gateId: gid,
}
fx('enrollment-facts-off.accept', 'work.enrollment.facts', 'accept', facts)
fx('enrollment-facts-on.accept', 'work.enrollment.facts', 'accept', { ...facts, workGrant: { acceptedAt: now - 1000, routeEpoch: 3 } })
fx('enrollment-facts-rotation.accept', 'work.enrollment.facts', 'accept', { ...facts, accessClientIds: ['a1b2c3d4e5f60718.access', 'b2c3d4e5f60718a1.access'] })
fx('enrollment-facts-long-socket.reject', 'work.enrollment.facts', 'reject', { ...facts, socketPath: `/${'a'.repeat(100)}` }, 'bound')
fx('enrollment-facts-no-client-id.reject', 'work.enrollment.facts', 'reject', { ...facts, accessClientIds: [] }, 'bound')
fx('enrollment-facts-per-agent-token.reject', 'work.enrollment.facts', 'reject', { ...facts, accessClientIds: ['a1b2c3d4e5f60718.access', 'b2c3d4e5f60718a1.access', 'c3d4e5f60718a1b2.access'] }, 'bound')
fx('enrollment-facts-carries-grant.reject', 'work.enrollment.facts', 'reject', { ...facts, grant: grantBearer }, 'forbidden_field')
fx('enrollment-facts-carries-secret.reject', 'work.enrollment.facts', 'reject', { ...facts, accessClientSecret: 'x' }, 'forbidden_field')

// ----- sync and revocation delivery
fx('sync-pull.accept', 'work.sync.pull', 'accept', { deviceServiceId: DEVICE, accountId: ACCOUNT, appliedSeq: 41, routeEpoch: 3 })
fx('sync-pull-with-task.reject', 'work.sync.pull', 'reject', { deviceServiceId: DEVICE, accountId: ACCOUNT, appliedSeq: 41, routeEpoch: 3, task: 'x' }, 'forbidden_field')
const page = {
  deviceServiceId: DEVICE, accountId: ACCOUNT, issuedAt: now, fromSeq: 41, headSeq: 44,
  entitled: [AGENT_A, AGENT_B],
  changes: [
    { seq: 42, kind: 'agent_added', agentPrincipal: AGENT_B, at: now - 5000 },
    { seq: 43, kind: 'agent_removed', agentPrincipal: AGENT_A, scope: 'this_mac', at: now - 3000 },
    { seq: 44, kind: 'device_revoked', at: now - 1000 },
  ],
  hasMore: false,
}
fx('sync-page.accept', 'work.sync.page', 'accept', page)
fx('sync-page-empty.accept', 'work.sync.page', 'accept', { ...page, fromSeq: 44, headSeq: 44, changes: [] })
fx('sync-page-more.accept', 'work.sync.page', 'accept', { ...page, headSeq: 900, changes: page.changes, hasMore: true })
fx('sync-page-from-after-head.reject', 'work.sync.page', 'reject', { ...page, fromSeq: 50, headSeq: 44 }, 'invariant')
fx('sync-page-duplicate-agent.reject', 'work.sync.page', 'reject', { ...page, entitled: [AGENT_A, AGENT_A] }, 'unique')
fx('sync-page-sets-counter.reject', 'work.sync.page', 'reject', { ...page, routeEpoch: 9 }, 'forbidden_field')
fx('sync-page-unknown-change.reject', 'work.sync.page', 'reject', { ...page, changes: [{ seq: 45, kind: 'agent_promoted', agentPrincipal: AGENT_A, at: now }] }, 'variant')
fx('sync-page-mints-grant.reject', 'work.sync.page', 'reject', { ...page, grant: grantBearer }, 'forbidden_field')
fx('sync-ack.accept', 'work.sync.ack', 'accept', { deviceServiceId: DEVICE, accountId: ACCOUNT, appliedSeq: 44, settledSeq: 43, routeEpoch: 4, appliedAt: now + 100 })
fx('sync-ack-settled-ahead.reject', 'work.sync.ack', 'reject', { deviceServiceId: DEVICE, accountId: ACCOUNT, appliedSeq: 43, settledSeq: 44, routeEpoch: 4, appliedAt: now + 100 }, 'invariant')
fx('mac-event-route-closed.accept', 'work.mac.event', 'accept', { deviceServiceId: DEVICE, accountId: ACCOUNT, kind: 'route_closed', routeEpoch: 4, at: now })
fx('mac-event-agent-closed.accept', 'work.mac.event', 'accept', { deviceServiceId: DEVICE, accountId: ACCOUNT, kind: 'agent_closed', agentPrincipal: AGENT_A, agentGeneration: 3, routeEpoch: 3, at: now })
fx('mac-event-with-thread.reject', 'work.mac.event', 'reject', { deviceServiceId: DEVICE, accountId: ACCOUNT, kind: 'route_closed', routeEpoch: 4, at: now, threadId }, 'forbidden_field')

// ----- vectors
fx('vector-thread-id.accept', 'work.vector.thread_id', 'accept', { t3SessionId: sessionId, requestId, threadId })
fx('vector-params-hash.accept', 'work.vector.params_hash', 'accept', { projectId, task, ownerEvent, paramsHash })
const adm = (caseId, failing, expect) => ({ caseId, failing, expect })
const refuseWith = (status, type) => ({ status, type })
fx('vector-admission-clean.accept', 'work.vector.admission', 'accept', adm('clean', [], 'admitted'))
fx('vector-admission-wrong-host.accept', 'work.vector.admission', 'accept', adm('wrong-host', ['host'], refuseWith(404, 'wrong_host')))
fx('vector-admission-no-route.accept', 'work.vector.admission', 'accept', adm('no-route', ['path'], refuseWith(404, 'no_route')))
fx('vector-admission-get.accept', 'work.vector.admission', 'accept', adm('get', ['method'], refuseWith(405, 'method_not_allowed')))
fx('vector-admission-origin.accept', 'work.vector.admission', 'accept', adm('origin', ['origin'], refuseWith(403, 'origin_header')))
fx('vector-admission-cookie.accept', 'work.vector.admission', 'accept', adm('cookie', ['cookie'], refuseWith(403, 'cookie')))
fx('vector-admission-no-assertion.accept', 'work.vector.admission', 'accept', adm('no-assertion', ['assertion_present', 'assertion_valid', 'grant_present'], refuseWith(401, 'no_assertion')))
fx('vector-admission-bad-assertion.accept', 'work.vector.admission', 'accept', adm('bad-assertion', ['assertion_valid'], refuseWith(401, 'bad_assertion')))
fx('vector-admission-no-grant.accept', 'work.vector.admission', 'accept', adm('no-grant', ['grant_present', 'grant_known'], refuseWith(401, 'no_grant')))
fx('vector-admission-unknown-grant.accept', 'work.vector.admission', 'accept', adm('unknown-grant', ['grant_known'], refuseWith(401, 'unknown_grant')))
fx('vector-admission-revoked.accept', 'work.vector.admission', 'accept', adm('revoked', ['counters'], refuseWith(403, 'revoked')))
fx('vector-admission-revoked-and-stale.accept', 'work.vector.admission', 'accept', adm('revoked-and-stale', ['counters', 'entitlements_fresh'], refuseWith(403, 'revoked')))
fx('vector-admission-stale.accept', 'work.vector.admission', 'accept', adm('stale', ['entitlements_fresh', 'tool_listed'], refuseWith(503, 'stale_entitlements')))
fx('vector-admission-oversize.accept', 'work.vector.admission', 'accept', adm('oversize', ['body_size', 'body_json'], refuseWith(413, 'body_too_large')))
fx('vector-admission-bad-json.accept', 'work.vector.admission', 'accept', adm('bad-json', ['body_json'], refuseWith(400, 'bad_request')))
fx('vector-admission-bad-rpc.accept', 'work.vector.admission', 'accept', adm('bad-rpc', ['rpc_method'], refuseWith(400, 'bad_request')))
fx('vector-admission-send.accept', 'work.vector.admission', 'accept', adm('send', ['tool_listed'], refuseWith(403, 'tool_not_allowed')))
fx('vector-admission-unknown-check.reject', 'work.vector.admission', 'reject', adm('unknown-check', ['moon_phase'], 'admitted'), 'enum')
fx('vector-admission-duplicate-check.reject', 'work.vector.admission', 'reject', adm('duplicate-check', ['host', 'host'], refuseWith(404, 'wrong_host')), 'unique')
const lv = (caseId, rowExists, failing, expect) => ({ caseId, rowExists, failing, expect })
fx('vector-launch-clean.accept', 'work.vector.launch', 'accept', lv('clean', false, [], 'admitted'))
fx('vector-launch-existing-row.accept', 'work.vector.launch', 'accept', lv('existing-row', true, ['deadline_open', 'no_stop_owed'], 'answer_from_row'))
fx('vector-launch-shape.accept', 'work.vector.launch', 'accept', lv('shape', false, ['shape', 'deadline_open'], { class: 'refused', reason: 'invalid_field' }))
fx('vector-launch-expired.accept', 'work.vector.launch', 'accept', lv('expired', false, ['deadline_open', 'owner_event_valid'], { class: 'refused', reason: 'expired' }))
fx('vector-launch-deadline-bound.accept', 'work.vector.launch', 'accept', lv('deadline-bound', false, ['deadline_bound'], { class: 'refused', reason: 'deadline_too_long' }))
fx('vector-launch-stop-owed.accept', 'work.vector.launch', 'accept', lv('stop-owed', false, ['no_stop_owed', 'provider_ready'], { class: 'revocation_pending' }))
fx('vector-launch-provider.accept', 'work.vector.launch', 'accept', lv('provider-not-ready', false, ['provider_ready', 'balance'], { class: 'unavailable', reason: 'provider_not_ready' }))
fx('vector-launch-balance.accept', 'work.vector.launch', 'accept', lv('balance-empty', false, ['balance', 'owner_event_valid'], { class: 'refused', reason: 'balance_empty' }))
fx('vector-launch-homeserver.accept', 'work.vector.launch', 'accept', lv('homeserver-unreachable', false, ['owner_event_verifiable', 'owner_event_valid'], { class: 'unavailable', reason: 'owner_event_unverifiable' }))
fx('vector-launch-owner-event.accept', 'work.vector.launch', 'accept', lv('not-the-owner', false, ['owner_event_valid'], { class: 'refused', reason: 'owner_event_not_owner' }))
fx('vector-launch-event-used.accept', 'work.vector.launch', 'accept', lv('event-used', false, ['event_unused'], { class: 'refused', reason: 'event_already_used' }))
fx('vector-launch-unknown-check.reject', 'work.vector.launch', 'reject', lv('unknown-check', false, ['moon_phase'], 'admitted'), 'enum')
const fv = (caseId, ageSeconds, headRegressed, expect) => ({ caseId, ageSeconds, boundSeconds: 300, headRegressed, expect })
fx('vector-freshness-fresh.accept', 'work.vector.freshness', 'accept', fv('fresh', 59, false, 'fresh'))
fx('vector-freshness-at-bound.accept', 'work.vector.freshness', 'accept', fv('at-bound', 300, false, 'fresh'))
fx('vector-freshness-past-bound.accept', 'work.vector.freshness', 'accept', fv('past-bound', 301, false, 'stale'))
fx('vector-freshness-head-regressed.accept', 'work.vector.freshness', 'accept', fv('head-regressed', 10, true, 'stale'))
fx('vector-freshness-bad-expect.reject', 'work.vector.freshness', 'reject', fv('bad-expect', 10, false, 'maybe'), 'enum')
const ov = (caseId, ageSeconds, expect) => ({ caseId, ageSeconds, maxAgeSeconds: 900, skewSeconds: 60, expect })
fx('vector-owner-event-age-ok.accept', 'work.vector.owner_event_age', 'accept', ov('ok', 30, 'ok'))
fx('vector-owner-event-age-at-bound.accept', 'work.vector.owner_event_age', 'accept', ov('at-bound', 900, 'ok'))
fx('vector-owner-event-age-too-old.accept', 'work.vector.owner_event_age', 'accept', ov('too-old', 901, 'owner_event_too_old'))
fx('vector-owner-event-age-skew.accept', 'work.vector.owner_event_age', 'accept', ov('within-skew', -60, 'ok'))
fx('vector-owner-event-age-future.accept', 'work.vector.owner_event_age', 'accept', ov('future', -61, 'owner_event_future'))
fx('vector-owner-event-age-bad-expect.reject', 'work.vector.owner_event_age', 'reject', ov('bad-expect', 30, 'fine'), 'enum')
const dv = (caseId, notAfterMinusNowSeconds, expect) => ({ caseId, notAfterMinusNowSeconds, launchDeadlineSeconds: 120, skewSeconds: 60, expect })
fx('vector-deadline-ok.accept', 'work.vector.deadline', 'accept', dv('ok', 90, 'ok'))
fx('vector-deadline-edge.accept', 'work.vector.deadline', 'accept', dv('edge', 180, 'ok'))
fx('vector-deadline-too-long.accept', 'work.vector.deadline', 'accept', dv('too-long', 181, 'deadline_too_long'))
fx('vector-deadline-expired.accept', 'work.vector.deadline', 'accept', dv('expired', -1, 'expired'))
fx('vector-deadline-bad-expect.reject', 'work.vector.deadline', 'reject', dv('bad-expect', 10, 'late'), 'enum')
const rv = (caseId, event, madeOn, scope, counter) => ({ caseId, event, madeOn, scope, counter })
fx('vector-scope-switch-off.accept', 'work.vector.revocation_scope', 'accept', rv('switch-off', 'switch_off', 'mac', 'route', 'routeEpoch'))
fx('vector-scope-sign-out.accept', 'work.vector.revocation_scope', 'accept', rv('sign-out', 'sign_out', 'mac', 'route', 'routeEpoch'))
fx('vector-scope-work-off.accept', 'work.vector.revocation_scope', 'accept', rv('work-off', 'work_off', 'mac', 'route', 'routeEpoch'))
fx('vector-scope-device-revoked.accept', 'work.vector.revocation_scope', 'accept', rv('device-revoked', 'device_revoked', 'platform', 'route', 'routeEpoch'))
fx('vector-scope-agent-removed.accept', 'work.vector.revocation_scope', 'accept', rv('agent-removed', 'agent_removed_owner', 'platform', 'agent', 'agentGeneration'))
fx('vector-scope-agent-removed-here.accept', 'work.vector.revocation_scope', 'accept', rv('agent-removed-here', 'agent_removed_this_mac', 'platform', 'agent', 'agentGeneration'))
fx('vector-scope-restore.accept', 'work.vector.revocation_scope', 'accept', rv('restore', 'rollback_restore', 'mac', 'route', 'routeEpoch'))
fx('vector-scope-bad-counter.reject', 'work.vector.revocation_scope', 'reject', rv('bad-counter', 'switch_off', 'mac', 'route', 'generation'), 'enum')

// ----- state machines
const step = (from, to, event) => ({ from, to, event })
seq('machine-receipt-launched-stopped.accept', 'receipt', 'accept', [
  step('admitted', 'launched', 't3_reply_or_read'), step('launched', 'stop_owed', 'revocation_cutoff'), step('stop_owed', 'stopped', 'thread_stopped_and_confirmed'),
])
seq('machine-receipt-never-sent.accept', 'receipt', 'accept', [
  step('admitted', 'stop_owed', 'revocation_cutoff'), step('stop_owed', 'settled_never_sent', 'forwarded_mark_unset'),
])
seq('machine-receipt-rejected.accept', 'receipt', 'accept', [step('admitted', 'rejected', 't3_typed_refusal')])
seq('machine-receipt-nothing-started.accept', 'receipt', 'accept', [
  step('admitted', 'stop_owed', 'revocation_cutoff'), step('stop_owed', 'settled_nothing_started', 'restart_read_or_typed_refusal'),
])
seq('machine-receipt-back-from-stop.reject', 'receipt', 'reject', [
  step('admitted', 'launched', 't3_reply_or_read'), step('launched', 'stop_owed', 'revocation_cutoff'), step('stop_owed', 'launched', 't3_reply_or_read'),
], 'transition')
seq('machine-receipt-void-to-launched.reject', 'receipt', 'reject', [step('void', 'launched', 't3_reply_or_read')], 'transition')
seq('machine-receipt-stopped-without-cutoff.reject', 'receipt', 'reject', [step('launched', 'stopped', 'thread_stopped_and_confirmed')], 'transition')
seq('machine-record-happy.accept', 'request_record', 'accept', [
  step('created', 'dispatching', 'single_winner_claim'), step('dispatching', 'launched', 'receipt_launched'), step('launched', 'completed', 't3_status_completed'),
])
seq('machine-record-not-sent.accept', 'request_record', 'accept', [
  step('created', 'dispatching', 'single_winner_claim'), step('dispatching', 'not_sent', 'probe_no_status_answer'),
])
seq('machine-record-unknown-then-ran.accept', 'request_record', 'accept', [
  step('created', 'dispatching', 'single_winner_claim'), step('dispatching', 'unknown', 'reconcile_bound_passed'),
  step('unknown', 'launched', 'late_receipt_launched'), step('launched', 'failed', 't3_status_failed'),
])
seq('machine-record-revoked.accept', 'request_record', 'accept', [
  step('created', 'dispatching', 'single_winner_claim'), step('dispatching', 'launched', 'receipt_launched'), step('launched', 'revoked', 'revoked_answer'),
])
seq('machine-record-skip-claim.reject', 'request_record', 'reject', [step('created', 'launched', 'receipt_launched')], 'transition')
seq('machine-record-relaunch-after-refusal.reject', 'request_record', 'reject', [
  step('created', 'dispatching', 'single_winner_claim'), step('dispatching', 'refused', 'receipt_refused_rejected'), step('refused', 'dispatching', 'single_winner_claim'),
], 'transition')
seq('machine-record-relaunch-after-not-sent.reject', 'request_record', 'reject', [
  step('created', 'dispatching', 'single_winner_claim'), step('dispatching', 'not_sent', 'probe_no_status_answer'), step('not_sent', 'dispatching', 'single_winner_claim'),
], 'transition')
seq('machine-revocation-full.accept', 'revocation', 'accept', [
  step('cutoff', 'silenced', 'silence_replies'), step('silenced', 'drained', 'drain_forwarded_calls'), step('drained', 'stopped', 'stop_owed_threads'),
  step('stopped', 'settled', 'settle_unseen_launches'), step('settled', 'acknowledged', 'acknowledge'),
])
seq('machine-revocation-skip-silence.reject', 'revocation', 'reject', [step('cutoff', 'drained', 'drain_forwarded_calls')], 'transition')
seq('machine-revocation-acknowledge-early.reject', 'revocation', 'reject', [
  step('cutoff', 'silenced', 'silence_replies'), step('silenced', 'acknowledged', 'acknowledge'),
], 'transition')

// ---------------------------------------------------------------------------------------------
// contract.json
// ---------------------------------------------------------------------------------------------
const semantic = [
  ['one_edge_token', 'Decision D20 (owner, 2026-11-21, option 2): the edge authenticates the Atum platform, never an agent or a Mac. One Atum service token and one shared Work Access application gate the Work hostnames. The Mac tells assistants apart by the grant alone, and revokes them with its counters. Per-agent revocation at the edge is not used. Edge-level switches that exist: remove a Mac\'s Work route (one Mac), or rotate or disable the platform token (every Mac, so an incident switch).'],
  ['agent_identity', 'The agent is the one the grant names. The gate resolves a bearer by SHA-256 against its own store; the assertion\'s common_name must be one of the enrollment record\'s accessClientIds (one, or two during a rotation). The caller never names an agent, account, device, room or provider in a body or header it controls; the contract forbids those fields in agent_to_gate.'],
  ['grant', 'The Mac mints the grant (32 random bytes, base64url without padding, 43 characters), stores only its SHA-256 with the names in grant_record, and hands the bearer to the platform in work.grant.carry. The platform stores the bearer only as ciphertext in the agent credential channel, never logs it, never derives one, and cannot mint one the Mac accepts. One live grant per (agent, Mac): minting a new one replaces the old one at once. A grant is refused when its route epoch or its agent generation is no longer current, or after expiresAt.'],
  ['counters', 'Two counters live on the Mac and move forward only. The route epoch covers every agent on this Mac for one account; an agent generation covers one agent on this Mac. An event moves the narrowest counter that covers it (revocation_scopes). A platform change message never carries a counter (platform_to_mac forbids them): the Mac decides what moves.'],
  ['gate_identity', 'Every gate reply carries gateId (deviceServiceId, accountId, routeEpoch), in the body and in the X-Gate-Id header as deviceServiceId.accountId.routeEpoch. Identity match is deviceServiceId and accountId equal to the enrollment record; routeEpoch is informational and must never be behind the recorded one. A reply without it came from the edge and is not the Mac\'s. The id is a routing check, not a signature.'],
  ['wire', 'POST /agent/mcp on the Work hostname only; plain request and reply, no stream, no session id. initialize, ping, tools/list and tools/call are served; a notification is answered 202 with an empty body; anything else is 400 bad_request. tools/list returns exactly the six tools. Replies carry Cache-Control no-store. Admission failures are HTTP errors with a work.gate.error body; every tool outcome, including a refusal, is HTTP 200 with a tool result whose structuredContent is the answer and whose isError is true unless the class is ok, accepted, none or pending.'],
  ['admission_order', 'Admission checks run in the order of admission_order and the first failure answers (so a revoked grant on a stale list answers revoked). Checks before the assertion run without parsing any credential. A Cookie header is refused unless it is exactly CF_Authorization equal to the assertion header (Access adds that cookie itself when strict service-token authentication is off).'],
  ['assertion', 'RS256 only; signature by the key whose kid matches, from the team\'s certs endpoint (cached, fetched again on an unknown kid, refuse when none); iss exactly the team domain\'s issuer; aud (a string or an array) holds the Work application\'s audience tag; exp ahead; nbf, when present, not ahead (Cloudflare\'s carries none); a service token (common_name present, sub empty); common_name in accessClientIds. Any failure answers bad_assertion; the typed detail goes to the gate log only, never the wire.'],
  ['request_ids', 'requestId is opaque, created once by the caller and never reused. The row is keyed by (agent, requestId), not by grant or T3 session, and outlives both. The thread id is known before the launch: thread_id_prefix + SHA-256 hex of JSON.stringify(["client:" + t3SessionId, requestId]) (vector thread_id). paramsHash is SHA-256 hex of JSON.stringify([projectId, task, ownerEvent]) (vector params_hash). A retry whose paramsHash or notAfter differs from the row is refused params_mismatch.'],
  ['launch_is_the_gates', 'The gate builds the T3 launch itself (t3_launch_call) and never forwards the caller\'s arguments or headers. workspaceStrategy is fixed to root, modelSelection is the delegated Atum instance, the title is derived by the gate and at most derived_title_max_code_points, and the message is the verified owner text first and the assistant\'s task second, marked as the assistant\'s. A request carrying any other field is refused, not trimmed, so paramsHash covers exactly what ran. Never sent to T3: scratch, attachments, delegatedFrom, environmentId, runtimeMode, any T3-* or sender header from the caller.'],
  ['launch_order', 'After admission a launch answers from an existing row first. Otherwise its checks run in launch_order and the first failure answers. unavailable and revocation_pending are not receipts: nothing is claimed, the request id is not retired and the owner message stays unused. Every other failure before T3 is a refused receipt. Then, in one durable write under the admission lock, the claim on (account, owner event) and the admitted row are inserted; a second request id on the same event gets refused/event_already_used. Counters are re-checked, the forwarded mark is set durably, and only then is T3 called.'],
  ['outcome_classes', 'Every request ends in exactly one class. accepted: the gate admitted and T3 has the thread (receipt launched). refused: decided before a thread could exist (receipt refused, rejected or void). ambiguous: a launch byte may have crossed and no answer about this request came back, or the row is admitted, the session was replaced and a read does not find the thread (receipt admitted, cause given). revoked: a revocation cut the request off after the gate admitted it; the reply carries no thread. An answer is a receipt only if it is the gate\'s answer about this request id: gate errors (work.gate.error), unavailable, revocation_pending and all thread-tool answers are not.'],
  ['receipts', 'One durable row per (agent, requestId) in the Mac\'s own store, outside T3\'s database. Rows only move forward (receipt machine). Creation is a single-winner write under a per-request lock; an admit and a void cannot both win. The row stores the T3 call the gate built, so a resend is the gate\'s own act; a resend happens only while the row\'s T3 session is still the agent\'s live one, its grant is valid, notAfter has not passed and the settings fingerprint matches; otherwise the answer is ambiguous. The gate never launches one request under a second session.'],
  ['deadline', 'notAfter is an absolute epoch-millisecond set once by the cloud side when the request record is created, at launch_deadline_seconds after creation. The Mac compares it with its own clock: past it the answer is refused/expired; beyond now + launch_deadline_seconds + clock_skew_tolerance_seconds it is refused/deadline_too_long (so a caller cannot buy a long deadline). A Mac that slept with queued launch bytes runs none of them after notAfter.'],
  ['owner_event', 'The launch names one Matrix event. The gate fetches it itself and checks: it exists and is not redacted; its sender is the signed-in owner; its room is the owner\'s conversation with this agent as the account\'s agent record gives it (never as the caller says); its age is at most owner_event_max_age_seconds (an event dated more than clock_skew_tolerance_seconds in the future is refused owner_event_future); in an encrypted room the gate decrypted it and the sending device is the owner\'s. One owner message, one launch. A homeserver that cannot be reached or answers with an error is unavailable/owner_event_unverifiable, not a refusal.'],
  ['revocation', 'A revocation is a cutoff then a cleanup (revocation machine, steps 1 to 6). Step 1 is one durable write under the gate lock: move the narrowest counter and mark every unfinished row in scope stop owed with that scope. Calls in flight at the cutoff get a revoked answer that carries no thread and no thread content. A scope owing a stop admits no new launch: revocation_pending. The Mac acknowledges to the platform (work.sync.ack, appliedSeq) after step 1 and reports settledSeq only when every row in scope is stopped or settled (step 6).'],
  ['sync', 'The Mac pulls the entitlement list and the platform-made changes over the signed-in account sync (work.sync.pull / work.sync.page), at least every entitlement_sync_interval_seconds. Changes carry strictly increasing sequence numbers; the Mac applies them in order without a gap, writes the highest applied sequence durably, and only then acknowledges it. A page whose headSeq is behind the Mac\'s appliedSeq is a regression: the list is stale. A Mac that was offline applies every change it missed before the gate serves anything.'],
  ['freshness', 'The gate serves a call only if the entitlement list was last confirmed by a successful pull within entitlement_freshness_bound_seconds, measured on the Mac\'s monotonic clock (no platform clock is trusted for it) and without a head regression. Past it every gate call, reads included, is refused 503 stale_entitlements. Work already running is not stopped by staleness alone; it is stopped if the list, once fresh, says so.'],
  ['thread_tools', 'read, wait and list are environment-wide (decision D14) and need no owner message. interrupt stops only a thread in this agent\'s ledger that was launched under the agent\'s current T3 session. wait returns within wait_max_milliseconds and is called again; until the launch\'s own run exists the status is no_run_yet. Stop is T3\'s native interrupt. send, schedule_task, create_threads and every environment tool are never forwarded.'],
  ['no_secrets_on_the_wire', 'The gate logs identifiers and typed reasons only: never a header, an assertion, a grant, a prompt or a reply body. The T3 session id and bearer never leave the Mac (gate_to_agent and the Mac to platform directions forbid them). The shared edge token\'s secret travels only through the cloud stager\'s credential channel, not through any message of this pack.'],
  ['amending', 'Provisional parameters are the only values expected to change. A change is a text amendment (v1.1) naming the new value; a change to a shape is a new version directory. This pack is data only: it creates no route, endpoint, token, tunnel or migration. The product endpoints, the enrollment-record column and the `work` surface state belong to lane P.'],
].map(([id, rule]) => ({ id, rule }))

const buildContract = (packFiles) => ({
  contract_id: 'atum.work-route',
  version: 1,
  status: 'frozen',
  row: 'Self-work slice A lane P0: the Work route contract between a cloud agent, the platform and the Work gate on a Mac',
  decisions: {
    D5: 'Delegation transport: HTTPS through the Mac\'s existing tunnel, behind the Work gate',
    D9: 'Delegation is on only after the person accepts the Work enrollment screen once per Mac',
    D14: 'A delegated session may read every Work conversation and launch in every folder added to Work',
    D18: 'One owner message allows one launch',
    D19: 'Turning assistants off stops their work, keeps it listed, never resumes it by itself',
    D20: 'Owner, 2026-11-21, option 2: one Atum service token at the Cloudflare edge for the Work route; the Mac\'s gate tells assistants apart and revokes them; edge-level per-agent revocation is not used',
  },
  routes: {
    'POST {workUrl}': {
      status: 'planned',
      path: '/agent/mcp',
      auth: 'edge_access_service_token_then_mac_assertion_check_then_mac_minted_grant',
      cache_control: 'no-store',
      request: 'work.tools_call.request',
      response: 'work.<tool>.result or work.gate.error',
    },
  },
  parameters,
  admission_order: admissionOrder.map(([check, type]) => ({ check, type, status: admissionErrors.find(entry => entry.type === type).status })),
  admission_errors: admissionErrors,
  launch_order: launchOrder.map(([check, answer, reason]) => ({ check, class: answer, reason })),
  revocation_scopes: [
    { event: 'switch_off', made_on: 'mac', scope: 'route', counter: 'routeEpoch' },
    { event: 'sign_out', made_on: 'mac', scope: 'route', counter: 'routeEpoch' },
    { event: 'work_off', made_on: 'mac', scope: 'route', counter: 'routeEpoch' },
    { event: 'device_revoked', made_on: 'platform', scope: 'route', counter: 'routeEpoch' },
    { event: 'agent_removed_owner', made_on: 'platform', scope: 'agent', counter: 'agentGeneration' },
    { event: 'agent_removed_this_mac', made_on: 'platform', scope: 'agent', counter: 'agentGeneration' },
    { event: 'rollback_restore', made_on: 'mac', scope: 'route', counter: 'routeEpoch' },
  ],
  outcome_map: [
    { receipt: 'none', class: 'none', note: 'No row. A status answer, so the helper may launch. Not retired.' },
    { receipt: 'admitted', class: 'pending', note: 'The gate holds the request; T3 may have it once forwarded is set.' },
    { receipt: 'admitted', class: 'ambiguous', note: 'Admitted, session replaced or deadline passed, thread not found.' },
    { receipt: 'launched', class: 'accepted', note: 'The thread is known. Accepted is not started: T3 reports the terminal status.' },
    { receipt: 'refused', class: 'refused', note: 'A gate check failed before T3 was called.' },
    { receipt: 'rejected', class: 'refused', note: 'T3 answered with a typed refusal that says no thread was created.' },
    { receipt: 'void', class: 'refused', note: 'The reachable gate voided the id under a valid grant.' },
    { receipt: 'revoked', class: 'revoked', note: 'A revocation cut the request off after admission. Never a thread.' },
    { receipt: 'none', class: 'unavailable', note: 'Not a receipt: nothing claimed, the id is not retired.' },
    { receipt: 'none', class: 'revocation_pending', note: 'Not a receipt: a stop is still owed in the scope.' },
  ],
  types,
  directions,
  messages,
  invariants,
  state_machines: stateMachines,
  require_reject_per_invariant: true,
  require_illegal_transition_per_machine: true,
  semantic_rules: semantic,
  rollout: {
    contract_first: 'Lanes P, G and C build only on fields this pack declares. A field the pack lacks is added by an amendment first.',
    activation: 'Nothing here is live. Activation of the Work route needs the lanes of the self-work plan section 16.8 and an explicit owner go for the release.',
    provisional: 'The values listed in parameters.provisional are proposals pending the load-bearing review and measurement (U37 for the sync delay).',
  },
  fixtures,
  pack_files: packFiles,
})

// ---------------------------------------------------------------------------------------------
// Write or check
// ---------------------------------------------------------------------------------------------
const readme = readFileSync(join(root, 'readme-1.md'), 'utf8')
const outputs = new Map()
outputs.set('README.md', Buffer.from(readme, 'utf8'))
for (const [file, body] of bodies) outputs.set(file, Buffer.from(json(body), 'utf8'))
const packFiles = [...new Set(['README.md', 'contract.json', ...bodies.keys()])].sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)))
outputs.set('contract.json', Buffer.from(json(buildContract(packFiles)), 'utf8'))
const hashed = packFiles.map(file => [file, outputs.get(file)])
outputs.set('PINNED-SHA256', Buffer.from(`${digest(hashed)}\n`, 'utf8'))

const listFiles = dir => {
  if (!existsSync(dir)) return []
  const found = []
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name)
    if (entry.isDirectory()) found.push(...listFiles(full))
    else found.push(relative(targetDir, full).split('\\').join('/'))
  }
  return found.sort(compare)
}

if (check) {
  const expected = [...outputs.keys()].sort(compare)
  const actual = listFiles(targetDir)
  const problems = []
  for (const name of expected) {
    const path = join(targetDir, name)
    if (!existsSync(path)) problems.push(`missing ${name}`)
    else if (!readFileSync(path).equals(outputs.get(name))) problems.push(`differs ${name}`)
  }
  for (const name of actual) if (!outputs.has(name)) problems.push(`extra ${name}`)
  if (problems.length) {
    console.error(`work-route pack is not what author-pack.mjs writes:\n${problems.slice(0, 20).join('\n')}`)
    process.exit(1)
  }
  console.log(`OK work-route pack matches author-pack.mjs (${expected.length} files)`)
} else {
  rmSync(targetDir, { recursive: true, force: true })
  for (const [name, body] of outputs) {
    const path = join(targetDir, name)
    mkdirSync(dirname(path), { recursive: true })
    writeFileSync(path, body)
  }
  console.log(`wrote ${outputs.size} files to ${relative(process.cwd(), targetDir)}`)
}
