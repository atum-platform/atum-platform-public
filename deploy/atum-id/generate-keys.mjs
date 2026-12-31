#!/usr/bin/env node
// ES256 (P-256) JWKS generation, zero-downtime rotation, retirement, verification,
// and frozen atum.id/1 client_metadata_digest helper for Atum ID
// (Master Plan §4 Phase 0 G3, §3.3 N-K1/N-K2, and RES-10).
//
// Usage:
//   node deploy/atum-id/generate-keys.mjs init            --dir /abs/path/to/keys
//   node deploy/atum-id/generate-keys.mjs rotate          --dir /abs/path/to/keys
//   node deploy/atum-id/generate-keys.mjs retire          --dir /abs/path/to/keys --kid <kid>
//   node deploy/atum-id/generate-keys.mjs verify          --dir /abs/path/to/keys
//   node deploy/atum-id/generate-keys.mjs metadata-digest --file <client-json>
//   node deploy/atum-id/generate-keys.mjs metadata-digest --stdin
//
// Security invariants:
// - Enforces 0700 directory mode and 0600 file mode on jwks.private.json and jwks.public.json.
// - Refuses symlink directories or symlink key files.
// - Never prints private key material (`d` or private JWK JSON) to stdout or stderr.
// - Writes atomically via temporary file + fsync + chmod 0600 + rename.

import { createHash, generateKeyPairSync, randomBytes } from 'node:crypto'
import {
  chmodSync,
  closeSync,
  existsSync,
  fsyncSync,
  lstatSync,
  mkdirSync,
  openSync,
  readFileSync,
  renameSync,
  unlinkSync,
  writeSync,
} from 'node:fs'
import { isAbsolute, join, resolve } from 'node:path'

const PRIVATE_NAME = 'jwks.private.json'
const PUBLIC_NAME = 'jwks.public.json'
const KID_RE = /^[A-Za-z0-9_-]{8,64}$/
const CONTRACT_KID_RE = /^[A-Za-z0-9._-]{1,64}$/
const CLIENT_ID_RE = /^[a-z][a-z0-9-]{2,62}$/
const B64U43_RE = /^[A-Za-z0-9_-]{43}$/
const REDIRECT_URI_RE = /^https:\/\/[a-z0-9.-]{1,253}(?:\/[A-Za-z0-9._~/-]{0,200})?$/
const PUBLIC_JWK_KEYS = new Set(['alg', 'crv', 'kid', 'kty', 'use', 'x', 'y'])
const METADATA_KEYS = new Set([
  'application_type',
  'client_id',
  'grant_types',
  'id_token_signed_response_alg',
  'jwks',
  'redirect_uris',
  'response_types',
  'scope',
  'subject_type',
  'token_endpoint_auth_method',
  'token_endpoint_auth_signing_alg',
])
const REGISTRATION_KEYS = new Set([
  'app_id',
  'client_id',
  'jwks',
  'metadata_sha256',
  'redirect_uri',
  'status',
  'version',
])

function fail(message) {
  process.stderr.write(`ATUM_ID_KEYS_ERROR ${message}\n`)
  process.exit(1)
}

function parseArgs(argv) {
  const [command, ...rest] = argv
  if (!['init', 'rotate', 'retire', 'verify', 'metadata-digest'].includes(command)) {
    fail(
      'usage: generate-keys.mjs <init|rotate|retire|verify> --dir <abs-dir> [--kid <kid>] | metadata-digest <--file <path>|--stdin>',
    )
  }
  if (command === 'metadata-digest') {
    let file = null
    let stdin = false
    for (let i = 0; i < rest.length; i++) {
      if (rest[i] === '--file' && i + 1 < rest.length) {
        file = rest[++i]
      } else if (rest[i] === '--stdin') {
        stdin = true
      } else {
        fail(`unknown or incomplete argument: ${rest[i]}`)
      }
    }
    if ((file && stdin) || (!file && !stdin)) {
      fail('metadata-digest requires exactly one of --file <path> or --stdin')
    }
    return { command, file, stdin }
  }
  let dir = null
  let kid = null
  for (let i = 0; i < rest.length; i++) {
    if (rest[i] === '--dir' && i + 1 < rest.length) {
      dir = rest[++i]
    } else if (rest[i] === '--kid' && i + 1 < rest.length) {
      kid = rest[++i]
    } else {
      fail(`unknown or incomplete argument: ${rest[i]}`)
    }
  }
  if (!dir || !isAbsolute(dir)) {
    fail('--dir must be an absolute path')
  }
  if (command === 'retire' && (!kid || !KID_RE.test(kid))) {
    fail('retire requires a valid --kid')
  }
  return { command, dir, kid }
}

function isPlainObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value)
}

function canonicalJson(value) {
  if (Array.isArray(value)) return `[${value.map(canonicalJson).join(',')}]`
  if (isPlainObject(value)) {
    return `{${Object.keys(value)
      .sort()
      .map((key) => `${JSON.stringify(key)}:${canonicalJson(value[key])}`)
      .join(',')}}`
  }
  return JSON.stringify(value)
}

function validateRedirectUri(uri) {
  if (typeof uri !== 'string' || !REDIRECT_URI_RE.test(uri)) {
    fail('redirect_uri must match frozen atum.id/1 HTTPS URL rules')
  }
  let parsed
  try {
    parsed = new URL(uri)
  } catch {
    fail('redirect_uri is not a valid URL')
  }
  if (
    parsed.protocol !== 'https:' ||
    parsed.href !== uri ||
    parsed.port !== '' ||
    parsed.username !== '' ||
    parsed.password !== '' ||
    /[?#%*\\]/.test(uri) ||
    /(?:^|\/)\.\.?(?:\/|$)/.test(parsed.pathname) ||
    /^(?:localhost|127\.|\[)|\.localhost\.?$/.test(parsed.hostname)
  ) {
    fail('redirect_uri violates frozen atum.id/1 redirect URI rules')
  }
}

function normalizeAndValidateClientMetadata(raw) {
  if (!isPlainObject(raw)) {
    fail('client metadata JSON must be an object')
  }
  let metadata
  if ('redirect_uri' in raw && !('redirect_uris' in raw)) {
    for (const key of Object.keys(raw)) {
      if (!REGISTRATION_KEYS.has(key)) {
        fail(`unknown registration field: ${key}`)
      }
    }
    metadata = {
      client_id: raw.client_id,
      application_type: 'web',
      redirect_uris: [raw.redirect_uri],
      response_types: ['code'],
      grant_types: ['authorization_code'],
      scope: 'openid',
      subject_type: 'pairwise',
      token_endpoint_auth_method: 'private_key_jwt',
      token_endpoint_auth_signing_alg: 'ES256',
      id_token_signed_response_alg: 'ES256',
      jwks: raw.jwks,
    }
  } else {
    for (const key of Object.keys(raw)) {
      if (!METADATA_KEYS.has(key)) {
        fail(`unknown client metadata field: ${key}`)
      }
    }
    for (const key of METADATA_KEYS) {
      if (!(key in raw)) {
        fail(`missing required client metadata field: ${key}`)
      }
    }
    metadata = raw
  }

  if (typeof metadata.client_id !== 'string' || !CLIENT_ID_RE.test(metadata.client_id)) {
    fail('invalid client_id')
  }
  if (metadata.application_type !== 'web') fail('application_type must be "web"')
  if (!Array.isArray(metadata.redirect_uris) || metadata.redirect_uris.length !== 1) {
    fail('redirect_uris must contain exactly one URI')
  }
  validateRedirectUri(metadata.redirect_uris[0])
  if (
    !Array.isArray(metadata.response_types) ||
    metadata.response_types.length !== 1 ||
    metadata.response_types[0] !== 'code'
  ) {
    fail('response_types must be ["code"]')
  }
  if (
    !Array.isArray(metadata.grant_types) ||
    metadata.grant_types.length !== 1 ||
    metadata.grant_types[0] !== 'authorization_code'
  ) {
    fail('grant_types must be ["authorization_code"]')
  }
  if (metadata.scope !== 'openid') fail('scope must be "openid"')
  if (metadata.subject_type !== 'pairwise') fail('subject_type must be "pairwise"')
  if (metadata.token_endpoint_auth_method !== 'private_key_jwt') {
    fail('token_endpoint_auth_method must be "private_key_jwt"')
  }
  if (metadata.token_endpoint_auth_signing_alg !== 'ES256') {
    fail('token_endpoint_auth_signing_alg must be "ES256"')
  }
  if (metadata.id_token_signed_response_alg !== 'ES256') {
    fail('id_token_signed_response_alg must be "ES256"')
  }
  if (
    !isPlainObject(metadata.jwks) ||
    Object.keys(metadata.jwks).length !== 1 ||
    !Array.isArray(metadata.jwks.keys) ||
    metadata.jwks.keys.length < 1 ||
    metadata.jwks.keys.length > 2
  ) {
    fail('jwks must be { keys: [...] } with 1 to 2 public ES256 keys')
  }

  const kids = new Set()
  const xs = new Set()
  for (let i = 0; i < metadata.jwks.keys.length; i++) {
    const key = metadata.jwks.keys[i]
    if (!isPlainObject(key)) fail(`jwks.keys[${i}] must be an object`)
    if ('d' in key) fail(`jwks.keys[${i}] must never carry a private scalar (d)`)
    for (const field of Object.keys(key)) {
      if (!PUBLIC_JWK_KEYS.has(field)) fail(`jwks.keys[${i}] has disallowed field: ${field}`)
    }
    if (key.kty !== 'EC' || key.crv !== 'P-256' || key.alg !== 'ES256' || key.use !== 'sig') {
      fail(`jwks.keys[${i}] must be EC P-256 ES256 sig`)
    }
    if (typeof key.kid !== 'string' || !CONTRACT_KID_RE.test(key.kid)) {
      fail(`jwks.keys[${i}] has invalid kid`)
    }
    if (
      typeof key.x !== 'string' ||
      !B64U43_RE.test(key.x) ||
      typeof key.y !== 'string' ||
      !B64U43_RE.test(key.y)
    ) {
      fail(`jwks.keys[${i}] has invalid P-256 public coordinates`)
    }
    if (kids.has(key.kid)) fail(`duplicate kid: ${key.kid}`)
    if (xs.has(key.x)) fail(`duplicate key coordinate x in jwks.keys[${i}]`)
    kids.add(key.kid)
    xs.add(key.x)
  }

  const sortedKeys = [...metadata.jwks.keys].sort((a, b) =>
    a.kid < b.kid ? -1 : a.kid > b.kid ? 1 : 0,
  )
  const canonicalMetadata = {
    ...metadata,
    jwks: { keys: sortedKeys },
  }
  const canonical_json = canonicalJson(canonicalMetadata)
  const metadata_sha256 = createHash('sha256').update(canonical_json, 'utf8').digest('hex')
  return {
    client_id: metadata.client_id,
    metadata_sha256,
    keyCount: sortedKeys.length,
    kids: sortedKeys.map((k) => k.kid),
    canonical_json,
  }
}

function ensurePrivateDir(dir, { create = false } = {}) {
  if (!existsSync(dir)) {
    if (!create) fail('key directory does not exist')
    mkdirSync(dir, { recursive: true, mode: 0o700 })
    chmodSync(dir, 0o700)
  }
  const st = lstatSync(dir)
  if (st.isSymbolicLink() || !st.isDirectory()) {
    fail('key directory must be a real non-symlink directory')
  }
  if ((st.mode & 0o777) !== 0o700) {
    if (!create) fail(`key directory must have mode 0700 (found 0${(st.mode & 0o777).toString(8)})`)
    chmodSync(dir, 0o700)
  }
}

function checkPrivateFile(path) {
  const st = lstatSync(path)
  if (st.isSymbolicLink() || !st.isFile()) {
    fail(`${path} must be a regular non-symlink file`)
  }
  if ((st.mode & 0o777) !== 0o600) {
    fail(`${path} must have mode 0600 (found 0${(st.mode & 0o777).toString(8)})`)
  }
}

function writePrivateAtomic(path, text) {
  const dir = join(path, '..')
  const tmp = join(dir, `.${randomBytes(8).toString('hex')}.tmp`)
  let fd
  try {
    fd = openSync(tmp, 'wx', 0o600)
    writeSync(fd, text, 0, 'utf8')
    fsyncSync(fd)
    closeSync(fd)
    fd = undefined
    chmodSync(tmp, 0o600)
    renameSync(tmp, path)
  } catch (error) {
    if (fd !== undefined) {
      try { closeSync(fd) } catch {}
    }
    try { unlinkSync(tmp) } catch {}
    fail(`failed writing key file safely (${error?.code ?? 'write_error'})`)
  }
}

function generateEs256Pair() {
  const now = new Date()
  const stamp = now.toISOString().slice(0, 10).replaceAll('-', '')
  const kid = `atum-id-${stamp}-${randomBytes(6).toString('hex')}`
  const { privateKey, publicKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' })
  const privateJwk = {
    ...privateKey.export({ format: 'jwk' }),
    kid,
    use: 'sig',
    alg: 'ES256',
  }
  const publicJwk = {
    ...publicKey.export({ format: 'jwk' }),
    kid,
    use: 'sig',
    alg: 'ES256',
  }
  // Defense in depth: ensure no private scalar can ever enter public JWKS.
  delete publicJwk.d
  return { kid, privateJwk, publicJwk }
}

function validateJwksSet(privDoc, pubDoc) {
  if (!privDoc || !Array.isArray(privDoc.keys) || privDoc.keys.length === 0) {
    fail('private JWKS has no keys')
  }
  if (!pubDoc || !Array.isArray(pubDoc.keys) || pubDoc.keys.length !== privDoc.keys.length) {
    fail('public JWKS key count does not match private JWKS')
  }
  const seen = new Set()
  for (let i = 0; i < privDoc.keys.length; i++) {
    const priv = privDoc.keys[i]
    const pub = pubDoc.keys[i]
    for (const [label, key] of [['private', priv], ['public', pub]]) {
      if (!key || typeof key !== 'object') fail(`${label} key[${i}] is not an object`)
      if (key.kty !== 'EC' || key.crv !== 'P-256' || key.alg !== 'ES256' || key.use !== 'sig') {
        fail(`${label} key[${i}] must be EC P-256 ES256 sig`)
      }
      if (typeof key.kid !== 'string' || !KID_RE.test(key.kid)) {
        fail(`${label} key[${i}] has invalid kid`)
      }
      if (typeof key.x !== 'string' || typeof key.y !== 'string') {
        fail(`${label} key[${i}] is missing public coordinates`)
      }
    }
    if (typeof priv.d !== 'string' || priv.d.length < 32) {
      fail(`private key[${i}] is missing private scalar`)
    }
    if ('d' in pub) {
      fail(`public key[${i}] must never carry private scalar`)
    }
    if (priv.kid !== pub.kid || priv.x !== pub.x || priv.y !== pub.y) {
      fail(`key[${i}] private/public parity mismatch`)
    }
    if (seen.has(priv.kid)) {
      fail(`duplicate kid ${priv.kid}`)
    }
    seen.add(priv.kid)
  }
  return privDoc.keys.map(k => k.kid)
}

function loadExisting(dir) {
  ensurePrivateDir(dir, { create: false })
  const privPath = join(dir, PRIVATE_NAME)
  const pubPath = join(dir, PUBLIC_NAME)
  if (!existsSync(privPath) || !existsSync(pubPath)) {
    fail('both jwks.private.json and jwks.public.json must exist')
  }
  checkPrivateFile(privPath)
  checkPrivateFile(pubPath)
  let privDoc
  let pubDoc
  try {
    privDoc = JSON.parse(readFileSync(privPath, 'utf8'))
    pubDoc = JSON.parse(readFileSync(pubPath, 'utf8'))
  } catch {
    fail('key files are not valid JSON')
  }
  validateJwksSet(privDoc, pubDoc)
  return { privPath, pubPath, privDoc, pubDoc }
}

function emitSummary(action, dir, kids) {
  // Public metadata ONLY: never emit private key material.
  process.stdout.write(
    `${JSON.stringify({ action, dir, activeKid: kids[0], publicKids: kids, keyCount: kids.length })}\n`,
  )
}

const args = parseArgs(process.argv.slice(2))

if (args.command === 'metadata-digest') {
  let rawText
  if (args.stdin) {
    rawText = readFileSync(0, 'utf8')
  } else {
    const filePath = resolve(args.file)
    if (!existsSync(filePath)) fail('client metadata file does not exist')
    const st = lstatSync(filePath)
    if (st.isSymbolicLink() || !st.isFile()) fail('client metadata file must be a regular non-symlink file')
    rawText = readFileSync(filePath, 'utf8')
  }
  let parsed
  try {
    parsed = JSON.parse(rawText)
  } catch {
    fail('client metadata input is not valid JSON')
  }
  const digest = normalizeAndValidateClientMetadata(parsed)
  process.stdout.write(`${JSON.stringify({ action: 'metadata-digest', ...digest })}\n`)
} else if (args.command === 'init') {
  const { dir } = args
  ensurePrivateDir(dir, { create: true })
  const privPath = join(dir, PRIVATE_NAME)
  const pubPath = join(dir, PUBLIC_NAME)
  if (existsSync(privPath) || existsSync(pubPath)) {
    fail('key files already exist; use rotate instead of init to preserve identity continuity')
  }
  const generated = generateEs256Pair()
  const privDoc = { keys: [generated.privateJwk] }
  const pubDoc = { keys: [generated.publicJwk] }
  const kids = validateJwksSet(privDoc, pubDoc)
  writePrivateAtomic(privPath, JSON.stringify(privDoc, null, 2) + '\n')
  writePrivateAtomic(pubPath, JSON.stringify(pubDoc, null, 2) + '\n')
  emitSummary('init', dir, kids)
} else if (args.command === 'rotate') {
  const { dir } = args
  const { privPath, pubPath, privDoc, pubDoc } = loadExisting(dir)
  const generated = generateEs256Pair()
  // New active signing key is prepended; prior keys remain for overlap verification.
  const nextPriv = { keys: [generated.privateJwk, ...privDoc.keys] }
  const nextPub = { keys: [generated.publicJwk, ...pubDoc.keys] }
  const kids = validateJwksSet(nextPriv, nextPub)
  writePrivateAtomic(privPath, JSON.stringify(nextPriv, null, 2) + '\n')
  writePrivateAtomic(pubPath, JSON.stringify(nextPub, null, 2) + '\n')
  emitSummary('rotate', dir, kids)
} else if (args.command === 'retire') {
  const { dir, kid } = args
  const { privPath, pubPath, privDoc, pubDoc } = loadExisting(dir)
  if (!privDoc.keys.some(k => k.kid === kid)) {
    fail(`kid ${kid} not found in JWKS`)
  }
  if (privDoc.keys.length <= 1) {
    fail('refusing to retire the only remaining signing key; rotate first')
  }
  const nextPriv = { keys: privDoc.keys.filter(k => k.kid !== kid) }
  const nextPub = { keys: pubDoc.keys.filter(k => k.kid !== kid) }
  const kids = validateJwksSet(nextPriv, nextPub)
  writePrivateAtomic(privPath, JSON.stringify(nextPriv, null, 2) + '\n')
  writePrivateAtomic(pubPath, JSON.stringify(nextPub, null, 2) + '\n')
  emitSummary('retire', dir, kids)
} else if (args.command === 'verify') {
  const { dir } = args
  const { privDoc, pubDoc } = loadExisting(dir)
  const kids = validateJwksSet(privDoc, pubDoc)
  emitSummary('verify', dir, kids)
}
