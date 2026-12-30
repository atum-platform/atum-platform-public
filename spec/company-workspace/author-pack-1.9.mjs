// Deterministic author/checker for atum.company-workspace/1.9.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const targetDir = join(here, 'v1.9')
const baseDir = join(here, 'v1.8')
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
const enumeration = values => ({ enum: values })
const integer = (min, max) => ({ type: 'integer', min, max })
const object = required => ({ type: 'object', required })

const basePin = readFileSync(join(baseDir, 'PINNED-SHA256'), 'utf8').trim()
const base = JSON.parse(readFileSync(join(baseDir, 'contract.json'), 'utf8'))
if (base.version !== '1.8' || basePin !== digest(base.pack_files.map(file => [file, readFileSync(join(baseDir, file))])))
  throw new Error('company-workspace/1.8 base is not pinned')

const uuid = { type: 'string', min: 36, max: 36, pattern: '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}' }
const types = {
  uuid,
  email: { type: 'string', min: 3, max: 254, pattern: '[^\\s@]+@[^\\s@]+\\.[^\\s@]+' },
  epoch: integer(0, 9007199254740991),
  fingerprint: { type: 'string', min: 66, max: 66, pattern: '\\\\x[0-9a-f]{64}' },
  create_request: object({ requestId: ref('uuid'), email: ref('email'), locale: enumeration(['vi', 'en']) }),
  create_response: object({ schemaVersion: constant(10), invitationId: ref('uuid'), state: constant('accepted'),
    mailStatus: constant('accepted'), expiresAt: ref('epoch'), replayed: { type: 'boolean' } }),
  claim_request: object({ requestId: ref('uuid') }),
  verified_fact: object({ issuer: { type: 'string', min: 1, max: 2048 }, masUser: { type: 'string', min: 26, max: 26 },
    matrixUser: { type: 'string', min: 4, max: 520 }, fingerprint: ref('fingerprint'), fingerprintKeyVersion: integer(1, 255),
    proof: enumeration(['password_registration', 'upstream_verified_claim', 'privileged_verified_assertion']) }),
  resolution_match: object({ state: constant('verified_match'), fact: ref('verified_fact'),
    directoryVisibility: enumeration(['visible', 'hidden']) }),
  resolution_absent: object({ state: constant('absent') }),
  legacy_refusal: object({ error: constant('matrix_409'), details: object({ reason: constant('email_invite_claim_required'), retryable: constant(false) }) }),
}
const directions = {
  native_to_platform_v1_9: { from: 'authenticated native client', to: 'Atum platform',
    forbidden_fields: ['actor', 'principal', 'issuer', 'masUser', 'matrixUser', 'fingerprint', 'token', 'verified'] },
  platform_to_native_v1_9: { from: 'Atum platform', to: 'authenticated native client',
    forbidden_fields: ['email', 'actor', 'principal', 'issuer', 'masUser', 'matrixUser', 'fingerprint', 'token', 'profile'] },
  trusted_server_v1_9: { from: 'verified MAS fact adapter', to: 'Atum company authority', forbidden_fields: ['email', 'token'] },
}
const messages = {
  'email-invitation.create.request': { direction: 'native_to_platform_v1_9', schema: ref('create_request') },
  'email-invitation.create.response': { direction: 'platform_to_native_v1_9', schema: ref('create_response') },
  'email-invitation.claim.request': { direction: 'native_to_platform_v1_9', schema: ref('claim_request') },
  'mas-verified-email.fact': { direction: 'trusted_server_v1_9', schema: ref('verified_fact') },
  'mas-email-resolution.match': { direction: 'trusted_server_v1_9', schema: ref('resolution_match') },
  'mas-email-resolution.absent': { direction: 'trusted_server_v1_9', schema: ref('resolution_absent') },
  'invite-link.email-bound-refusal': { direction: 'platform_to_native_v1_9', schema: ref('legacy_refusal') },
}
const id = suffix => `19000000-0000-4000-8000-${suffix.toString(16).padStart(12, '0')}`
const requestId = id(1), invitationId = id(2)
const fact = { issuer: 'https://auth.atumplatform.com/', masUser: '01J00000000000000000000001',
  matrixUser: '@user-0123456789abcdef0123456789abcdef:atumplatform.com',
  fingerprint: `\\x${'ab'.repeat(32)}`, fingerprintKeyVersion: 1, proof: 'upstream_verified_claim' }
const fixtures = {
  'fixtures/email-invitation.create.request.json': ['email-invitation.create.request', 'accept', { requestId, email: 'person@example.com', locale: 'vi' }],
  'fixtures/email-invitation.create.response.json': ['email-invitation.create.response', 'accept', { schemaVersion: 10, invitationId, state: 'accepted', mailStatus: 'accepted', expiresAt: 1800604800, replayed: false }],
  'fixtures/email-invitation.create-existing.response.json': ['email-invitation.create.response', 'accept', { schemaVersion: 10, invitationId, state: 'accepted', mailStatus: 'accepted', expiresAt: 1800604800, replayed: false }],
  'fixtures/email-invitation.create-email-leak.response.json': ['email-invitation.create.response', 'reject', { schemaVersion: 10, invitationId, state: 'accepted', mailStatus: 'accepted', expiresAt: 1800604800, replayed: false, email: 'person@example.com' }, 'unknown_field'],
  'fixtures/email-invitation.create-token-leak.response.json': ['email-invitation.create.response', 'reject', { schemaVersion: 10, invitationId, state: 'accepted', mailStatus: 'accepted', expiresAt: 1800604800, replayed: false, token: 'secret' }, 'unknown_field'],
  'fixtures/email-invitation.claim.request.json': ['email-invitation.claim.request', 'accept', { requestId }],
  'fixtures/email-invitation.claim-email.request.json': ['email-invitation.claim.request', 'reject', { requestId, email: 'person@example.com' }, 'unknown_field'],
  'fixtures/mas-verified-email.fact.json': ['mas-verified-email.fact', 'accept', fact],
  'fixtures/mas-verified-email-raw.fact.json': ['mas-verified-email.fact', 'reject', { ...fact, email: 'person@example.com' }, 'unknown_field'],
  'fixtures/mas-email-hidden.match.json': ['mas-email-resolution.match', 'accept', { state: 'verified_match', fact, directoryVisibility: 'hidden' }],
  'fixtures/mas-email-absent.result.json': ['mas-email-resolution.absent', 'accept', { state: 'absent' }],
  'fixtures/invite-link.email-bound-refusal.json': ['invite-link.email-bound-refusal', 'accept', { error: 'matrix_409', details: { reason: 'email_invite_claim_required', retryable: false } }],
}

function pack() {
  const entries = Object.entries(fixtures).map(([file, [message, expect, , violation]]) => ({ file, message, expect,
    ...(violation ? { violation } : {}) })).sort((a, b) => cmp(a.file, b.file))
  const contract = {
    contract_id: 'atum.company-workspace', version: '1.9', status: 'frozen',
    pack_files: ['README.md', 'contract.json', ...entries.map(entry => entry.file)].sort(cmp),
    row: 'verified-email company invitations and no-click claim', providers: ['Atum platform company authority'],
    consumers: ['desktop', 'phone'],
    base: { contract: 'atum.company-workspace/1.8', path: 'spec/company-workspace/v1.8', kind: 'pack', sha256: basePin,
      rule: 'additive minor; only email invitation messages use schemaVersion 10' },
    selection: { header: 'Atum-Company-Wire', value: '1.9', previous: ['1', '1.1', '1.2', '1.3', '1.4', '1.5', '1.6', '1.7', '1.8'],
      response_marker: { field: 'schemaVersion', v1_9: 10, scope: 'email invitation messages only' } },
    capability: { name: 'company.email-invitations', emailInvitations: true,
      emailAutoClaim: ['active', 'verification_required'], fail_closed_default: 'verification_required' },
    privacy: { directory_hidden: 'verified_match with hidden visibility; invitation resolution still uses the account',
      absent: 'only a complete authoritative MAS lookup with zero matches', outward_acknowledgement: 'identical accepted response' },
    verification: { list_resource_is_proof: false,
      accepted_proofs: ['password_registration', 'upstream_verified_claim', 'privileged_verified_assertion'],
      unproven_behavior: 'fail closed; never absent; no automatic claim' },
    legacy: { preview: 'email_invite_claim_required', redeem: 'email_invite_claim_required',
      rule: 'email-bound links never use bearer redemption; ordinary share links are unchanged' },
    lifecycle: { expiry_seconds: 604800, role: 'member', uses: 1, no_click_claim: true,
      p1_mail: 'private durable outbox only; no sender' },
    types, directions, messages, fixtures: entries,
  }
  const readme = readFileSync(join(here, 'readme-1.9.md'), 'utf8').replaceAll('{{BASE_PIN}}', basePin)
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
else console.log(`${check ? 'checked' : 'wrote'} atum.company-workspace/1.9 sha256=${expected.get('PINNED-SHA256').toString().trim()}`)
