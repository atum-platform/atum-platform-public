#!/usr/bin/env node
// Deterministically author the owner-private atum.cloud-home-read/1 pack.
//
//   node spec/cloud-home-read/author-pack.mjs
//   node spec/cloud-home-read/author-pack.mjs --check
//
// This data-only pack creates no route, object, lease, or production read.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = dirname(fileURLToPath(import.meta.url))
const targetDir = join(root, 'v1')
const check = process.argv.includes('--check')
const json = value => `${JSON.stringify(value, null, 2)}\n`
const compare = (left, right) => left < right ? -1 : left > right ? 1 : 0
const ref = name => ({ ref: name })
const object = (required, optional) => ({ type: 'object', required, ...(optional ? { optional } : {}) })
const array = (items, min, max, unique = false) => ({ type: 'array', items, min, max, ...(unique ? { unique: true } : {}) })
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

const agent = '66000000-0000-4000-8000-000000000001'
const sha = value => createHash('sha256').update(value).digest('hex')
const memory = Buffer.from('# Synthetic memory\n', 'utf8')
const memoryPath = 'memories/MEMORY.md'
const generation = 7
const committedAt = 1791877000000
const entry = (path = memoryPath, size = memory.length, fileSha = sha(memory)) => ({ path, size, sha256: fileSha })
const manifest = files => ({ profile: 'atum.cloud-home-read/1', agentPrincipal: agent, generation, committedAt, files })
const request = (path = memoryPath, valueGeneration = generation) => ({ generation: valueGeneration, path })
const response = (path = memoryPath, content = memory, valueGeneration = generation, fileSha = sha(content)) => ({
  generation: valueGeneration, path, sha256: fileSha, content: content.toString('base64'),
})
const getRequest = { method: 'GET', query: {}, body: null }
const emptySha = sha(Buffer.alloc(0))

function pack() {
  const contract = {
    contract_id: 'atum.cloud-home-read', version: 1, status: 'frozen',
    row: 'LA Contract 6: bounded owner-authorized committed cloud-home reads',
    routes: {
      'GET /api/matrix/v1/agents/{agentPrincipal}/cloud-home': {
        status: 'planned', auth: 'owner_mas_plus_live_cloud_enrollment_plus_current_owner_mac_v2_lease',
        cache_control: 'no-store', request: 'cloud-home.manifest.request', response: 'cloud-home.manifest.response',
        absent: 'HTTP 204 with empty body or HTTP 200 with JSON null',
      },
      'POST /api/matrix/v1/agents/{agentPrincipal}/cloud-home/file': {
        status: 'planned', auth: 'owner_mas_plus_live_cloud_enrollment_plus_current_owner_mac_v2_lease',
        cache_control: 'no-store', request: 'cloud-home.file.request', response: 'cloud-home.file.response',
      },
    },
    parameters: {
      maximum_files: 4000,
      maximum_path_utf8_bytes: 512,
      maximum_file_bytes: 8388608,
      maximum_total_bytes: 67108864,
      maximum_base64_characters: 11184812,
    },
    types: {
      uuid: { type: 'string', pattern: '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' },
      positive_integer: { type: 'integer', min: 1, max: 9007199254740991 },
      millis: { type: 'integer', min: 0, max: 9007199254740991 },
      sha256: { type: 'string', pattern: '[0-9a-f]{64}' },
      cloud_home_path: { type: 'string', min: 1, max: 512 },
      standard_base64: { type: 'string', max: 11184812, pattern: '(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?' },
      empty_query: object({}),
      manifest_request: object({ method: { const: 'GET' }, query: ref('empty_query'), body: { type: 'null' } }),
      file_entry: object({ path: ref('cloud_home_path'), size: { type: 'integer', min: 0, max: 8388608 }, sha256: ref('sha256') }),
      manifest: object({
        profile: { const: 'atum.cloud-home-read/1' }, agentPrincipal: ref('uuid'), generation: ref('positive_integer'),
        committedAt: ref('millis'), files: array(ref('file_entry'), 0, 4000, true),
      }),
      nullable_manifest: { anyOf: [ref('manifest'), { type: 'null' }] },
      file_request: object({ generation: ref('positive_integer'), path: ref('cloud_home_path') }),
      file_response: object({
        generation: ref('positive_integer'), path: ref('cloud_home_path'), sha256: ref('sha256'), content: ref('standard_base64'),
      }),
      validation_subject: { enum: ['manifest', 'file_binding'] },
      validation_violation: { enum: ['path', 'duplicate_path', 'total_size', 'content_base64', 'content_digest', 'generation_binding', 'path_binding', 'manifest_binding'] },
      json_value: { anyOf: [
        { type: 'object', additional: ref('json_value') }, { type: 'array', items: ref('json_value') },
        { type: 'string' }, { type: 'integer' }, { type: 'boolean' }, { type: 'null' },
      ] },
      authorization_case: object({
        caseId: { type: 'string', min: 1, max: 80, pattern: '[a-z][a-z0-9_-]*' },
        ownerMatches: { type: 'boolean' }, liveCloudEnrollment: { type: 'boolean' }, currentOwnerMacV2Lease: { type: 'boolean' },
        expected: { enum: ['allow', 'deny'] },
      }),
      bounds_case: object({
        caseId: { type: 'string', min: 1, max: 80, pattern: '[a-z][a-z0-9_-]*' },
        fileCount: { type: 'integer', min: 0, max: 9007199254740991 },
        pathUtf8Bytes: { type: 'integer', min: 0, max: 9007199254740991 },
        fileBytes: { type: 'integer', min: 0, max: 9007199254740991 },
        totalBytes: { type: 'integer', min: 0, max: 9007199254740991 },
        expected: { enum: ['allow', 'home_too_large'] },
      }),
      path_mapping_case: object({
        caseId: { type: 'string', min: 1, max: 80, pattern: '[a-z][a-z0-9_-]*' },
        committedPath: { type: 'string', min: 1, max: 1024 },
        apiPath: { anyOf: [ref('cloud_home_path'), { type: 'null' }] },
        included: { type: 'boolean' },
      }),
    },
    directions: {
      owner_to_platform: { forbidden_fields: [
        'owner', 'ownerId', 'ownerPrincipal', 'agent', 'agentId', 'agentPrincipal', 'executor', 'executorId',
        'device', 'deviceId', 'deviceServiceId', 'lease', 'leaseId', 'leaseToken', 'bucket', 'bucketKey', 'objectKey',
        'encryptionKey', '*secret*', '*credential*', '*password*', '*token*', '*authorization*', 'apiKey', 'api_key', 'endpoint', 'url',
      ] },
      platform_to_owner_manifest: { forbidden_fields: [
        'owner', 'ownerId', 'ownerPrincipal', 'executor', 'executorId', 'device', 'deviceId', 'deviceServiceId', 'lease',
        'leaseId', 'leaseToken', 'bucket', 'bucketKey', 'objectKey', 'storageKey', 'encryption', 'encryptionKey', 'manifestKey',
        'SOUL.md', 'config', '.env', 'auth', 'plugins', 'cron', 'sqlite', 'runtime', '*secret*', '*credential*', '*password*',
        '*token*', '*authorization*', 'apiKey', 'api_key', 'endpoint', 'url', 'content',
      ] },
      platform_to_owner_file: { forbidden_fields: [
        'owner', 'ownerId', 'ownerPrincipal', 'executor', 'executorId', 'device', 'deviceId', 'deviceServiceId', 'lease',
        'leaseId', 'leaseToken', 'bucket', 'bucketKey', 'objectKey', 'storageKey', 'encryption', 'encryptionKey', 'manifestKey',
        '*secret*', '*credential*', '*password*', '*token*', '*authorization*', 'apiKey', 'api_key', 'endpoint', 'url',
      ] },
      test_vector: { forbidden_fields: ['ownerPrincipal', 'executorId', 'deviceId', 'leaseToken', 'bucketKey', 'objectKey', 'encryptionKey', '*secret*', '*credential*', '*password*', '*token*', '*authorization*'] },
    },
    messages: {
      'cloud-home.manifest.request': { direction: 'owner_to_platform', schema: ref('manifest_request') },
      'cloud-home.manifest.response': { direction: 'platform_to_owner_manifest', schema: ref('nullable_manifest') },
      'cloud-home.file.request': { direction: 'owner_to_platform', schema: ref('file_request') },
      'cloud-home.file.response': { direction: 'platform_to_owner_file', schema: ref('file_response') },
      'cloud-home.error.response': { direction: 'platform_to_owner_manifest', schema: { anyOf: [
        object({ error: { const: 'matrix_400' }, details: object({ reason: { const: 'invalid' } }) }),
        object({ error: { const: 'matrix_409' }, details: object({ reason: { const: 'home_too_large' } }) }),
        object({ error: { const: 'matrix_503' }, details: object({ reason: { const: 'unavailable' } }) }),
      ] } },
      'cloud-home.validation.case': { direction: 'test_vector', schema: object({
        caseId: { type: 'string', min: 1, max: 80, pattern: '[a-z][a-z0-9_-]*' }, subject: ref('validation_subject'),
        value: ref('json_value'), accepted: { type: 'boolean' },
      }, { violation: ref('validation_violation') }) },
      'cloud-home.authorization.case': { direction: 'test_vector', schema: ref('authorization_case') },
      'cloud-home.bounds.case': { direction: 'test_vector', schema: ref('bounds_case') },
      'cloud-home.path-mapping.case': { direction: 'test_vector', schema: ref('path_mapping_case') },
    },
    semantic_rules: [
      { id: 'committed_only', rule: 'manifest is the latest committed generation; staging or orphan object-store data is never visible' },
      { id: 'path', rule: 'only USER.md and regular files below memories/ or skills/; relative POSIX; no backslash, NUL, empty, dot, dot-dot, dot-prefixed, directory, symlink, or non-regular entry' },
      { id: 'bounds', rule: 'after hermes-prefix stripping and allowlist projection: at most 4000 unique API paths, 512 UTF-8 bytes per path, 8 MiB per file, and 64 MiB cumulative plaintext; if that complete projected subset exceeds any read bound, refuse the whole read as matrix_409/home_too_large with no truncation or partial manifest' },
      { id: 'namespace', rule: 'committed manifest paths are rooted at hermes/; expose HERMES_HOME-relative API paths by stripping exactly one leading hermes/ and include only allowed USER.md, memories/**, or skills/** entries; file lookup re-adds that exact prefix' },
      { id: 'immutable_binding', rule: 'file generation, path, size and digest bind the exact immutable committed manifest; never substitute the current generation after manifest read' },
      { id: 'plaintext_digest', rule: 'response sha256 is lowercase SHA-256 of decoded standard-base64 plaintext and matches the committed manifest entry' },
      { id: 'authorization', rule: 'allow only authenticated owner plus owned agent live cloud enrollment plus one current owner Mac v2 lease holding that agent; caller cannot nominate a Mac or term' },
      { id: 'privacy', rule: 'foreign agent or home existence is not disclosed; no object keys, encryption material, lease data, credentials, prompts, unrelated files, or content/path/digest logging' },
      { id: 'one_way', rule: 'read only cloud-to-Mac; no upload, delete, list-other-generation, merge, or writeback surface' },
      { id: 'path_collision', rule: 'API paths are byte-exact and case-sensitive; a consumer that detects two distinct paths colliding under its target filesystem semantics must abort the whole hydration rather than overwrite, normalize, or pick one' },
    ],
    rollout: {
      contract_first: 'both manifest and file routes remain unavailable until implemented and enabled together',
      absent_capability: '404, 405, or 501 remains the desktop not-shipped outcome; other failures are closed and never partial',
      over_bound_home: 'matrix_409/home_too_large is stable and covers the complete allowed projection; never truncate, page, or mislabel it as temporary unavailability',
      activation: 'production enablement requires explicit owner go and serialized production receipts',
    },
  }

  const totalOverflow = Array.from({ length: 9 }, (_, index) => entry(`memories/large-${index}.bin`, 8388608, String(index).repeat(64)))
  const validBinding = { manifest: manifest([entry()]), request: request(), response: response() }
  const fixtures = {
    'fixtures/manifest.request.json': ['cloud-home.manifest.request', 'accept', getRequest],
    'fixtures/manifest-query-identity.request.json': ['cloud-home.manifest.request', 'reject', { method: 'GET', query: { ownerPrincipal: agent }, body: null }, 'forbidden_field'],
    'fixtures/manifest-body-identity.request.json': ['cloud-home.manifest.request', 'reject', { method: 'GET', query: {}, body: { deviceId: 'synthetic' } }, 'forbidden_field'],
    'fixtures/manifest.response.json': ['cloud-home.manifest.response', 'accept', manifest([entry('USER.md', 0, emptySha), entry()])],
    'fixtures/manifest-absent.response.json': ['cloud-home.manifest.response', 'accept', null],
    'fixtures/manifest-duplicate.response.json': ['cloud-home.manifest.response', 'reject', manifest([entry(), entry()]), 'variant'],
    'fixtures/manifest-file-too-large.response.json': ['cloud-home.manifest.response', 'reject', manifest([entry(memoryPath, 8388609)]), 'variant'],
    'fixtures/manifest-storage-key-leak.response.json': ['cloud-home.manifest.response', 'reject', { ...manifest([entry()]), bucketKey: 'synthetic-only' }, 'forbidden_field'],
    'fixtures/file.request.json': ['cloud-home.file.request', 'accept', request()],
    'fixtures/file-owner-injection.request.json': ['cloud-home.file.request', 'reject', { ...request(), ownerPrincipal: agent }, 'forbidden_field'],
    'fixtures/file.response.json': ['cloud-home.file.response', 'accept', response()],
    'fixtures/file-malformed-base64.response.json': ['cloud-home.file.response', 'reject', { ...response(), content: '***' }, 'pattern'],
    'fixtures/file-token-leak.response.json': ['cloud-home.file.response', 'reject', { ...response(), leaseToken: 'synthetic-only' }, 'forbidden_field'],
    'fixtures/error-invalid.response.json': ['cloud-home.error.response', 'accept', { error: 'matrix_400', details: { reason: 'invalid' } }],
    'fixtures/error-home-too-large.response.json': ['cloud-home.error.response', 'accept', { error: 'matrix_409', details: { reason: 'home_too_large' } }],
    'fixtures/error-unavailable.response.json': ['cloud-home.error.response', 'accept', { error: 'matrix_503', details: { reason: 'unavailable' } }],
    'fixtures/validation-valid-binding.case.json': ['cloud-home.validation.case', 'accept', { caseId: 'valid_binding', subject: 'file_binding', value: validBinding, accepted: true }],
    'fixtures/validation-absolute-path.case.json': ['cloud-home.validation.case', 'accept', { caseId: 'absolute_path', subject: 'manifest', value: manifest([entry('/memories/MEMORY.md')]), accepted: false, violation: 'path' }],
    'fixtures/validation-backslash-path.case.json': ['cloud-home.validation.case', 'accept', { caseId: 'backslash_path', subject: 'manifest', value: manifest([entry('memories\\MEMORY.md')]), accepted: false, violation: 'path' }],
    'fixtures/validation-nul-path.case.json': ['cloud-home.validation.case', 'accept', { caseId: 'nul_path', subject: 'manifest', value: manifest([entry('memories/unsafe\u0000.md')]), accepted: false, violation: 'path' }],
    'fixtures/validation-empty-segment.case.json': ['cloud-home.validation.case', 'accept', { caseId: 'empty_segment', subject: 'manifest', value: manifest([entry('memories//MEMORY.md')]), accepted: false, violation: 'path' }],
    'fixtures/validation-dot-segment.case.json': ['cloud-home.validation.case', 'accept', { caseId: 'dot_segment', subject: 'manifest', value: manifest([entry('memories/../USER.md')]), accepted: false, violation: 'path' }],
    'fixtures/validation-dotfile.case.json': ['cloud-home.validation.case', 'accept', { caseId: 'dotfile', subject: 'manifest', value: manifest([entry('skills/.private')]), accepted: false, violation: 'path' }],
    'fixtures/validation-root.case.json': ['cloud-home.validation.case', 'accept', { caseId: 'root', subject: 'manifest', value: manifest([entry('SOUL.md')]), accepted: false, violation: 'path' }],
    'fixtures/validation-path-too-long.case.json': ['cloud-home.validation.case', 'accept', { caseId: 'path_too_long', subject: 'manifest', value: manifest([entry(`memories/${'é'.repeat(252)}.md`)]), accepted: false, violation: 'path' }],
    'fixtures/validation-total-overflow.case.json': ['cloud-home.validation.case', 'accept', { caseId: 'total_overflow', subject: 'manifest', value: manifest(totalOverflow), accepted: false, violation: 'total_size' }],
    'fixtures/validation-duplicate-path-different-metadata.case.json': ['cloud-home.validation.case', 'accept', { caseId: 'duplicate_path_different_metadata', subject: 'manifest', value: manifest([entry(), entry(memoryPath, memory.length + 1, '0'.repeat(64))]), accepted: false, violation: 'duplicate_path' }],
    'fixtures/validation-content-base64.case.json': ['cloud-home.validation.case', 'accept', { caseId: 'content_base64', subject: 'file_binding', value: { ...validBinding, response: { ...validBinding.response, content: '***' } }, accepted: false, violation: 'content_base64' }],
    'fixtures/validation-digest-mismatch.case.json': ['cloud-home.validation.case', 'accept', { caseId: 'digest_mismatch', subject: 'file_binding', value: { ...validBinding, response: response(memoryPath, memory, generation, '0'.repeat(64)) }, accepted: false, violation: 'content_digest' }],
    'fixtures/validation-stale-generation.case.json': ['cloud-home.validation.case', 'accept', { caseId: 'stale_generation', subject: 'file_binding', value: { ...validBinding, request: request(memoryPath, generation - 1) }, accepted: false, violation: 'generation_binding' }],
    'fixtures/validation-path-mismatch.case.json': ['cloud-home.validation.case', 'accept', { caseId: 'path_mismatch', subject: 'file_binding', value: { ...validBinding, response: response('memories/OTHER.md') }, accepted: false, violation: 'path_binding' }],
    'fixtures/validation-manifest-binding.case.json': ['cloud-home.validation.case', 'accept', { caseId: 'manifest_binding', subject: 'file_binding', value: { ...validBinding, request: request('memories/MISSING.md'), response: response('memories/MISSING.md') }, accepted: false, violation: 'manifest_binding' }],
    'fixtures/authorization-allow.case.json': ['cloud-home.authorization.case', 'accept', { caseId: 'allow', ownerMatches: true, liveCloudEnrollment: true, currentOwnerMacV2Lease: true, expected: 'allow' }],
    'fixtures/authorization-foreign-owner.case.json': ['cloud-home.authorization.case', 'accept', { caseId: 'foreign_owner', ownerMatches: false, liveCloudEnrollment: true, currentOwnerMacV2Lease: true, expected: 'deny' }],
    'fixtures/authorization-no-enrollment.case.json': ['cloud-home.authorization.case', 'accept', { caseId: 'no_enrollment', ownerMatches: true, liveCloudEnrollment: false, currentOwnerMacV2Lease: true, expected: 'deny' }],
    'fixtures/authorization-no-mac-lease.case.json': ['cloud-home.authorization.case', 'accept', { caseId: 'no_mac_lease', ownerMatches: true, liveCloudEnrollment: true, currentOwnerMacV2Lease: false, expected: 'deny' }],
    'fixtures/bounds-at-limits.case.json': ['cloud-home.bounds.case', 'accept', { caseId: 'at_limits', fileCount: 4000, pathUtf8Bytes: 512, fileBytes: 8388608, totalBytes: 67108864, expected: 'allow' }],
    'fixtures/bounds-too-many.case.json': ['cloud-home.bounds.case', 'accept', { caseId: 'too_many', fileCount: 4001, pathUtf8Bytes: 512, fileBytes: 8388608, totalBytes: 67108864, expected: 'home_too_large' }],
    'fixtures/bounds-path-too-large.case.json': ['cloud-home.bounds.case', 'accept', { caseId: 'path_too_large', fileCount: 1, pathUtf8Bytes: 513, fileBytes: 0, totalBytes: 0, expected: 'home_too_large' }],
    'fixtures/bounds-file-too-large.case.json': ['cloud-home.bounds.case', 'accept', { caseId: 'file_too_large', fileCount: 1, pathUtf8Bytes: 20, fileBytes: 8388609, totalBytes: 8388609, expected: 'home_too_large' }],
    'fixtures/bounds-total-too-large.case.json': ['cloud-home.bounds.case', 'accept', { caseId: 'total_too_large', fileCount: 9, pathUtf8Bytes: 20, fileBytes: 8388608, totalBytes: 67108865, expected: 'home_too_large' }],
    'fixtures/path-mapping-memory.case.json': ['cloud-home.path-mapping.case', 'accept', { caseId: 'memory', committedPath: 'hermes/memories/MEMORY.md', apiPath: 'memories/MEMORY.md', included: true }],
    'fixtures/path-mapping-user.case.json': ['cloud-home.path-mapping.case', 'accept', { caseId: 'user', committedPath: 'hermes/USER.md', apiPath: 'USER.md', included: true }],
    'fixtures/path-mapping-soul-excluded.case.json': ['cloud-home.path-mapping.case', 'accept', { caseId: 'soul_excluded', committedPath: 'hermes/SOUL.md', apiPath: null, included: false }],
    'fixtures/path-mapping-outside-root.case.json': ['cloud-home.path-mapping.case', 'accept', { caseId: 'outside_root', committedPath: 'other/memories/MEMORY.md', apiPath: null, included: false }],
    'fixtures/path-mapping-double-prefix.case.json': ['cloud-home.path-mapping.case', 'accept', { caseId: 'double_prefix', committedPath: 'hermes/hermes/memories/MEMORY.md', apiPath: null, included: false }],
  }

  contract.fixtures = Object.entries(fixtures).map(([file, [message, expect, value, violation]]) => ({
    file, message, expect, ...(violation ? { violation } : {}),
  })).sort((left, right) => compare(left.file, right.file))
  contract.pack_files = ['README.md', 'contract.json', ...contract.fixtures.map(item => item.file)].sort(compare)

  const readme = [
    '# `atum.cloud-home-read/1`: bounded committed cloud-home reads', '',
    'This frozen data-only pack defines one owner-authorized, cloud-to-Mac read surface. It creates no route, object, lease, upload, delete, merge, writeback, or production read.', '',
    '## Routes and authority', '',
    '`GET /api/matrix/v1/agents/{agentPrincipal}/cloud-home` returns the latest committed generation manifest or no home (`204` empty body or `200 null`). `POST /api/matrix/v1/agents/{agentPrincipal}/cloud-home/file` reads one exact manifest-bound file. Both are `no-store` and must activate together; `404`, `405`, or `501` remains the client’s not-shipped capability outcome.', '',
    'The MAS bearer derives the owner and the route derives the agent. A read is allowed only when the agent belongs to that owner, has a live cloud enrollment, and one current Mac v2 lease belonging to the same owner holds that agent. The request cannot nominate a Mac, executor, term, bucket, key, generation authority, or alternate owner/agent. Foreign agent, home, generation, object and encryption existence are not disclosed.', '',
    'Malformed requests use `matrix_400/invalid`; a latest committed home whose complete allowed projection exceeds any read bound uses stable `matrix_409/home_too_large`; temporary provider or verification failure uses `matrix_503/unavailable`. Authentication, ownership and not-found behavior keeps the surrounding Matrix API’s closed 401/403/404 forms without distinguishing a foreign agent from a missing home. Failures never return partial manifests or content.', '',
    '## Committed manifest and immutable file binding', '',
    'The manifest is the latest committed generation only; staging/orphan object-store data is invisible. Committed home manifests use a `hermes/` root. The read API strips exactly one leading `hermes/` and exposes HERMES_HOME-relative paths; file lookup re-adds that exact prefix before binding the immutable committed entry. The server never substitutes a newer current generation. `content` is canonical standard base64 plaintext; its decoded byte count matches the manifest size, and lowercase SHA-256 matches both response and manifest.', '',
    'Only `USER.md` and regular non-symlink files below `memories/` or `skills/` are served after prefix stripping. Root `USER.md` is a reserved allowance for a future committed `hermes/USER.md`; it is never synthesized or remapped from `memories/USER.md`. Paths are relative POSIX, at most 512 UTF-8 bytes, with no backslash, NUL, empty, dot, dot-dot, or dot-prefixed segment. The manifest omits disallowed entries. Bounds are 4,000 unique files, 8 MiB each, and 64 MiB total plaintext. If the complete allowed projection exceeds any bound, the entire read is `matrix_409/home_too_large`; it is never truncated.', '',
    'API paths are byte-exact and case-sensitive. If distinct paths collide under the receiving filesystem’s case or Unicode-normalization semantics, the consumer aborts the whole hydration instead of overwriting, normalizing, or choosing one.', '',
    'The controller alone decrypts the existing sealed objects and verifies the committed manifest and plaintext digest without symlink traversal. Responses expose no object/storage keys, encryption metadata, lease material, credentials, prompts, unrelated files, or other generation. Logs contain only closed outcomes and counts—never content, path, digest, bearer, lease, or storage location.', '',
    '## Rollout boundary', '',
    'The pack defines no home merge/writeback, schedule import, Stop, progress/received records, or production activation. Platform, controller and desktop conformance, a synthetic end-to-end proof, rollback proof, exact-head CI, an explicit owner go, and serialized production receipts are all required before enablement.', '',
    'Run `pnpm verify:cloud-home-read-contract`.', '',
  ].join('\n')

  const files = new Map([['README.md', Buffer.from(readme, 'utf8')], ['contract.json', Buffer.from(json(contract), 'utf8')]])
  for (const [file, [, , value]] of Object.entries(fixtures)) files.set(file, Buffer.from(json(value), 'utf8'))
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
else console.log(`${check ? 'checked' : 'wrote'} atum.cloud-home-read/1 sha256=${expected.get('PINNED-SHA256').toString('utf8').trim()}`)
