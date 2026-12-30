#!/usr/bin/env node
// Deterministically author the additive atum.agent-presentation/1.1 pack.
//
//   node spec/agent-presentation/author-pack.mjs
//   node spec/agent-presentation/author-pack.mjs --check
//
// This data-only authoring tool copies every v1 fixture byte-for-byte.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = dirname(fileURLToPath(import.meta.url))
const baseDir = join(root, 'v1')
const targetDir = join(root, 'v1.1')
const check = process.argv.includes('--check')
const json = value => `${JSON.stringify(value, null, 2)}\n`
const readJson = path => JSON.parse(readFileSync(path, 'utf8'))
const ref = name => ({ ref: name })
const object = (required, optional) => ({ type: 'object', required, ...(optional ? { optional } : {}) })
const compareText = (left, right) => left < right ? -1 : left > right ? 1 : 0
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

const assistantOne = 'a1000000-0000-4000-8000-000000000001'
const assistantTwo = 'a1000000-0000-4000-8000-000000000002'
const origin = assistantOne
const executor = 'a1000000-0000-4000-8000-000000000004'
const mac = (name, online, leaseHolder) => ({ kind: 'mac', name, online, leaseHolder })
const cloud = (online, leaseHolder) => ({ kind: 'cloud', online, leaseHolder })
const agent = ({ principal, displayName, title, isMain, definitionRevision, identityRevision, avatarUrl, failoverOrder, matrixUser }) => ({
  principal, displayName, title, isMain, definitionRevision, identityRevision, avatarUrl,
  ...(matrixUser === undefined ? {} : { matrixUser }),
  placement: { failoverOrder },
})
const nativeResponse = agents => ({ originPrincipal: origin, originIsMain: true, agents })
const controllerResponse = agents => ({ executorId: executor, originPrincipal: origin, originIsMain: true, agents })

function pack() {
  const base = readJson(join(baseDir, 'contract.json'))
  const basePin = readFileSync(join(baseDir, 'PINNED-SHA256'), 'utf8').trim()
  const contract = structuredClone(base)
  contract.version = '1.1'
  contract.row = 'LA Contract 4: agent-profile list projection'
  contract.base = {
    contract: 'atum.agent-presentation/1',
    path: 'spec/agent-presentation/v1',
    sha256: basePin,
    rule: 'additive: every v1 fixture is carried byte for byte; v1 presentation.snapshot is unchanged and does not acquire placement',
  }
  contract.routes.operations['POST /agent-profiles list'] = ['profiles.list.native.request', 'profiles.list.native']
  contract.routes.operations['POST /cloud/controller/executors/{executorId}/profiles list'] = ['profiles.list.request', 'profiles.list.controller']
  contract.types.matrix_user = { type: 'string', min: 4, max: 1024, pattern: String.raw`@[^:\s]+:[^\s]+` }
  contract.types.failover_entry = { anyOf: [
    object({ kind: { const: 'cloud' }, online: { type: 'boolean' }, leaseHolder: { type: 'boolean' } }),
    object({ kind: { const: 'mac' }, name: { type: 'string', min: 1, max: 64 }, online: { type: 'boolean' }, leaseHolder: { type: 'boolean' } }),
  ] }
  contract.types.placement = object({ failoverOrder: { type: 'array', min: 1, max: 65, items: ref('failover_entry') } })
  contract.types.profiles_list_request = object({ operation: { const: 'list' } })
  contract.types.native_profiles_list_request = object({ originPrincipal: ref('uuid'), request: ref('profiles_list_request') })
  contract.types.native_agent_profile = object({
    principal: ref('uuid'), displayName: { type: 'string', min: 1, max: 4096 }, title: ref('title'), isMain: { type: 'boolean' },
    definitionRevision: { type: 'integer', min: 0, max: 9007199254740991 }, identityRevision: { type: 'integer', min: 1, max: 9007199254740991 },
    avatarUrl: ref('https_url'), placement: ref('placement'),
  })
  contract.types.controller_agent_profile = object({
    principal: ref('uuid'), displayName: { type: 'string', min: 1, max: 4096 }, title: ref('title'), isMain: { type: 'boolean' },
    definitionRevision: { type: 'integer', min: 0, max: 9007199254740991 }, identityRevision: { type: 'integer', min: 1, max: 9007199254740991 },
    avatarUrl: ref('https_url'), placement: ref('placement'),
  }, { matrixUser: ref('matrix_user') })
  contract.directions.profiles_list_request = { forbidden_fields: [
    'title', 'placement', 'online', 'leaseHolder', 'failoverOrder', 'order', 'owner', 'ownerPrincipal', 'role', 'isMain',
    'executor', 'executorId', 'device', 'deviceId', 'deviceService', 'deviceServiceId', 'destination', 'destinationId', 'matrixUser',
    '*secret*', '*credential*', '*password*', '*token*', '*api_key*', 'apiKey', 'endpoint', 'url',
  ] }
  contract.directions.provider_to_native = { forbidden_fields: [
    'owner', 'ownerPrincipal', 'role', 'executor', 'executorId', 'device', 'deviceId', 'deviceService', 'deviceServiceId',
    'destination', 'destinationId', 'matrixUser', 'matrixDevice', 'matrixDeviceId', 'policyRevision', 'leaseToken',
    'leaseExpiry', 'leaseExpiresAt', 'expiresAt', 'reason', 'diagnostic', 'disabled', 'eligible', 'stable', 'activity',
    '*secret*', '*credential*', '*password*', '*token*', '*api_key*', 'apiKey', 'endpoint', 'url',
  ] }
  contract.directions.provider_to_controller = { forbidden_fields: [
    'owner', 'ownerPrincipal', 'role', 'device', 'deviceId', 'deviceService', 'deviceServiceId', 'destination', 'destinationId',
    'policyRevision', 'leaseToken', 'leaseExpiry', 'leaseExpiresAt', 'expiresAt', 'reason', 'diagnostic',
    'matrixDevice', 'matrixDeviceId', 'disabled', 'eligible', 'stable', 'activity', '*secret*', '*credential*', '*password*', '*token*',
    '*api_key*', 'apiKey', 'endpoint', 'url',
  ] }
  contract.messages['profiles.list.request'] = { direction: 'profiles_list_request', schema: ref('profiles_list_request') }
  contract.messages['profiles.list.native.request'] = { direction: 'profiles_list_request', schema: ref('native_profiles_list_request') }
  contract.messages['profiles.list.native'] = { direction: 'provider_to_native', schema: object({
    originPrincipal: ref('uuid'), originIsMain: { type: 'boolean' }, agents: { type: 'array', min: 1, max: 100, items: ref('native_agent_profile') },
  }) }
  contract.messages['profiles.list.controller'] = { direction: 'provider_to_controller', schema: object({
    executorId: ref('uuid'), originPrincipal: ref('uuid'), originIsMain: { type: 'boolean' }, agents: { type: 'array', min: 1, max: 100, items: ref('controller_agent_profile') },
  }) }
  contract.amendments = [
    'A1: adds the existing agent-profile list projection only',
    'A2: v1 presentation.snapshot remains unchanged and never exposes placement',
    'A3: placement is a safe server projection, not policy or lease state',
  ]
  contract.semantics = {
    profile_list: {
      title: 'canonical_normalized_atum.assistants.title; null_means_absent_and_is_not_a_role_or_authority_claim',
      failover_order: 'server_policy_projected_failover_order_of_cloud_plus_active_device_services_including_disabled_destinations_without_a_disabled_flag',
      mac_name: 'device_service_registry_display_name_not_a_uuid',
      online: 'server_derived_eligible_and_stable',
      lease_holder: 'derived_from_one_current_unexpired_lease_per_agent_placement; at_most_one_true_and_possibly_none',
      origin_binding: 'originPrincipal_names_one_agents_entry_and_originIsMain_equals_that_entries_isMain',
      native_request_envelope: 'native_route_posts_exactly_{originPrincipal,request:profiles.list.request}; caller_names_originPrincipal_but_SQL_reauthorizes_it_under_the_MAS_owner_and_it_is_never_an_authority_grant',
      controller_request_envelope: 'controller_route_posts_profiles.list.request_literally; path_executorId_must_match_the_authenticated_controller_binding',
      roster_bound: 'response_contains_1_to_100_agents; server_implementation_must_cap_or_fail_closed_before_emission',
      online_scope: 'online_is_reachability_only_not_dispatch_authority; a_disabled_destination_can_be_online_and_clients_must_not_infer_selection',
      hidden: 'never_expose_disabled_flags_policy_revision_destination_executor_device_service_or_matrix_device_ids_lease_tokens_or_expiry_internal_reasons_or_diagnostics_credentials_endpoints_or_secrets',
      contract_first: 'later_implementation_updates_the_strict_desktop_shared_parser_with_LB_before_the_server_emits_fields; no_route_migration_or_runtime_activation_now',
      errors: 'surrounding_denied_invalid_and_unavailable_forms_remain_outside_these_success_envelopes',
    },
    request_fence: 'request_cannot_supply_title_placement_online_lease_holder_order_owner_role_main_executor_or_device_fields_or_secret_shaped_fields',
    placement: {
      exact: '{failoverOrder:[cloud|mac]}',
      failover_order_bounds: { min: 1, max: 65 },
      duplicate_mac_display_names: 'allowed; no_canonical_unique_constraint',
      cloud_cardinality: 'exactly_one_cloud_entry_per_failoverOrder',
    },
  }
  const acceptedNative = nativeResponse([
    agent({ principal: assistantOne, displayName: 'Moon', title: null, isMain: true, definitionRevision: 0, identityRevision: 1, avatarUrl: null,
      failoverOrder: [cloud(true, false), mac('Studio Mac', true, true)] }),
    agent({ principal: assistantTwo, displayName: 'Sol', title: 'Research guide', isMain: false, definitionRevision: 7, identityRevision: 3, avatarUrl: 'https://cdn.example.test/sol.png',
      failoverOrder: [cloud(false, false), mac('Studio Mac', false, false)] }),
  ])
  const acceptedController = controllerResponse([
    agent({ principal: assistantOne, displayName: 'Moon', title: null, isMain: true, definitionRevision: 0, identityRevision: 1, avatarUrl: null,
      matrixUser: '@moon:atum.example', failoverOrder: [cloud(true, false), mac('Studio Mac', true, true)] }),
    agent({ principal: assistantTwo, displayName: 'Sol', title: 'Research guide', isMain: false, definitionRevision: 7, identityRevision: 3, avatarUrl: 'https://cdn.example.test/sol.png',
      failoverOrder: [cloud(false, false), mac('Studio Mac', false, false)] }),
  ])
  const nativeLeak = (field, value) => nativeResponse([{
    ...acceptedNative.agents[0], [field]: value,
  }])
  const additions = {
    'fixtures/profiles-list.request.json': ['profiles.list.request', 'accept', { operation: 'list' }],
    'fixtures/profiles-list-native.request.json': ['profiles.list.native.request', 'accept', { originPrincipal: origin, request: { operation: 'list' } }],
    'fixtures/profiles-list-native-owner-injection.request.json': ['profiles.list.native.request', 'reject', { originPrincipal: origin, request: { operation: 'list' }, ownerPrincipal: origin }, 'forbidden_field'],
    'fixtures/profiles-list-native.response.json': ['profiles.list.native', 'accept', acceptedNative],
    'fixtures/profiles-list-controller.response.json': ['profiles.list.controller', 'accept', acceptedController],
    'fixtures/profiles-list-native-duplicate-mac-names.response.json': ['profiles.list.native', 'accept', nativeResponse([
      agent({ principal: assistantOne, displayName: 'Moon', title: null, isMain: true, definitionRevision: 0, identityRevision: 1, avatarUrl: null,
        failoverOrder: [cloud(true, false), mac('Studio Mac', false, false), mac('Studio Mac', true, false)] }),
    ])],
    'fixtures/profiles-list-native-cloud-only-holder.response.json': ['profiles.list.native', 'accept', nativeResponse([
      agent({ principal: assistantOne, displayName: 'Moon', title: null, isMain: true, definitionRevision: 0, identityRevision: 1, avatarUrl: null,
        failoverOrder: [cloud(true, true)] }),
    ])],
    'fixtures/profiles-list-controller-lease-leak.response.json': ['profiles.list.controller', 'reject', controllerResponse([{
      ...acceptedController.agents[0], leaseToken: 'synthetic-only',
    }]), 'forbidden_field'],
    'fixtures/profiles-list-title-injection.request.json': ['profiles.list.request', 'reject', { operation: 'list', title: 'forged' }, 'forbidden_field'],
    'fixtures/profiles-list-placement-injection.request.json': ['profiles.list.request', 'reject', { operation: 'list', placement: { failoverOrder: [cloud(true, true)] } }, 'forbidden_field'],
    'fixtures/profiles-list-owner-role-injection.request.json': ['profiles.list.request', 'reject', { operation: 'list', owner: origin, role: 'admin' }, 'forbidden_field'],
    'fixtures/profiles-list-executor-device-injection.request.json': ['profiles.list.request', 'reject', { operation: 'list', executorId: executor, deviceId: 'device-1' }, 'forbidden_field'],
    'fixtures/profiles-list-secret-injection.request.json': ['profiles.list.request', 'reject', { operation: 'list', metadata: { apiKey: 'synthetic-only', endpoint: 'https://internal.example.test' } }, 'forbidden_field'],
    'fixtures/profiles-list-placement-unknown-kind.response.json': ['profiles.list.native', 'reject', nativeResponse([agent({ principal: assistantOne, displayName: 'Moon', title: null, isMain: true, definitionRevision: 0, identityRevision: 1, avatarUrl: null, failoverOrder: [{ kind: 'tablet', online: true, leaseHolder: false }] })]), 'variant'],
    'fixtures/profiles-list-placement-cloud-name.response.json': ['profiles.list.native', 'reject', nativeResponse([agent({ principal: assistantOne, displayName: 'Moon', title: null, isMain: true, definitionRevision: 0, identityRevision: 1, avatarUrl: null, failoverOrder: [{ kind: 'cloud', name: 'not-allowed', online: true, leaseHolder: false }] })]), 'variant'],
    'fixtures/profiles-list-placement-mac-no-name.response.json': ['profiles.list.native', 'reject', nativeResponse([agent({ principal: assistantOne, displayName: 'Moon', title: null, isMain: true, definitionRevision: 0, identityRevision: 1, avatarUrl: null, failoverOrder: [{ kind: 'mac', online: true, leaseHolder: false }] })]), 'variant'],
    'fixtures/profiles-list-placement-nonboolean.response.json': ['profiles.list.native', 'reject', nativeResponse([agent({ principal: assistantOne, displayName: 'Moon', title: null, isMain: true, definitionRevision: 0, identityRevision: 1, avatarUrl: null, failoverOrder: [{ kind: 'cloud', online: 'yes', leaseHolder: 1 }] })]), 'variant'],
    'fixtures/profiles-list-placement-unknown-field.response.json': ['profiles.list.native', 'reject', nativeResponse([agent({ principal: assistantOne, displayName: 'Moon', title: null, isMain: true, definitionRevision: 0, identityRevision: 1, avatarUrl: null, failoverOrder: [{ kind: 'cloud', online: true, leaseHolder: false, state: 'ready' }] })]), 'variant'],
    'fixtures/profiles-list-native-matrix-user.response.json': ['profiles.list.native', 'reject', nativeResponse([agent({ principal: assistantOne, displayName: 'Moon', title: null, isMain: true, definitionRevision: 0, identityRevision: 1, avatarUrl: null, matrixUser: '@moon:atum.example', failoverOrder: [cloud(true, false)] })]), 'forbidden_field'],
    'fixtures/profiles-list-native-executor-leak.response.json': ['profiles.list.native', 'reject', nativeLeak('executorId', executor), 'forbidden_field'],
    'fixtures/profiles-list-native-device-leak.response.json': ['profiles.list.native', 'reject', nativeLeak('deviceId', 'device-1'), 'forbidden_field'],
    'fixtures/profiles-list-native-lease-token-leak.response.json': ['profiles.list.native', 'reject', nativeLeak('leaseToken', 'synthetic-only'), 'forbidden_field'],
    'fixtures/profiles-list-native-reason-leak.response.json': ['profiles.list.native', 'reject', nativeLeak('reason', 'internal-only'), 'forbidden_field'],
  }
  contract.fixtures = [...base.fixtures, ...Object.entries(additions).map(([file, [message, expect, value, violation]]) => ({ file, message, expect, ...(violation ? { violation } : {}) }))].sort((left, right) => compareText(left.file, right.file))
  contract.pack_files = ['README.md', 'contract.json', ...contract.fixtures.map(entry => entry.file)].sort(compareText)
  const readme = [
    '# `atum.agent-presentation/1.1`: agent-profile list projection', '',
    'This frozen additive pack carries every `atum.agent-presentation/1` fixture byte-for-byte. It adds the existing agent-profile list projection only. The v1 `presentation.snapshot` remains unchanged: it never gains volatile placement.', '',
    '## Base and verification', '',
    'The exact `/1` digest is pinned in `contract.json.base.sha256`. Rebuild or compare this pack with `node spec/agent-presentation/author-pack.mjs --check`; both independent standard-library contract checkers validate v1 and v1.1.', '',
    '## Closed list forms', '',
    'The controller request message is exactly `{operation: "list"}`. The native HTTP body is exactly `{originPrincipal, request:{operation:"list"}}`: its caller-named origin is re-authorized by SQL under the MAS owner and never grants authority. The native response is exactly `{originPrincipal, originIsMain, agents}`. The controller response is exactly `{executorId, originPrincipal, originIsMain, agents}`; only controller roster entries may optionally include the bounded Matrix `matrixUser` compatibility field. Native entries never include it.', '',
    'Each response contains 1 through 100 agents. The later server implementation must cap or fail closed at 100 before emission; it cannot rely only on client parser limits. Every entry has principal, displayName, canonical nullable title, isMain, definitionRevision, identityRevision, nullable HTTPS avatar URL, and placement. `title` is canonical normalized `atum.assistants.title`; null means absent and is not a role or authority claim. `originPrincipal` names one roster entry and `originIsMain` equals that entry\'s `isMain` value.', '',
    'Placement is exactly `{failoverOrder:[...]}` with exactly one cloud entry. Its order is the server policy’s projected failover order: cloud plus active device services, including disabled destinations without exposing a disabled flag. Mac `name` is the device-service registry `display_name`, not a UUID; duplicate display names are permitted. `online` is server-derived `eligible && stable` reachability only, not dispatch authority—a disabled destination may be online. `leaseHolder` derives from the one current unexpired lease for that agent placement, so at most one entry is true and none may be true.', '',
    'The projection never exposes disabled flags, policy revision, destination/executor/device-service/Matrix-device IDs, lease tokens or expiry, internal reasons or diagnostics, credentials, endpoints, or secrets. Apart from native `originPrincipal`, which is re-authorized, request bodies cannot supply presentation, placement, role, owner, main, executor, device, or secret-shaped fields. Surrounding denied/invalid/unavailable errors are not success envelopes in this pack.', '',
    'This is contract-first. Before emission, LB must widen the exact desktop/shared parser, LA must widen the exact platform controller parser, and LC must verify its mobile consumer; only then may the server cap and project the new fields. This pack activates no route, migration, or runtime behavior.', '',
  ].join('\n')
  const files = new Map([['README.md', Buffer.from(readme, 'utf8')], ['contract.json', Buffer.from(json(contract), 'utf8')]])
  for (const entry of base.fixtures) files.set(entry.file, readFileSync(join(baseDir, entry.file)))
  for (const [file, [, , value]] of Object.entries(additions)) files.set(file, Buffer.from(json(value), 'utf8'))
  return files
}

function walk(dir) {
  if (!existsSync(dir)) return []
  return readdirSync(dir, { withFileTypes: true }).flatMap(entry => {
    const path = join(dir, entry.name)
    return entry.isDirectory() ? walk(path) : [relative(targetDir, path).replaceAll('\\\\', '/')]
  })
}

const files = pack()
const ordered = [...files.entries()].sort(([left], [right]) => compareText(left, right))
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
else console.log(`${check ? 'checked' : 'wrote'} atum.agent-presentation/1.1 sha256=${expected.get('PINNED-SHA256').toString('utf8').trim()}`)
