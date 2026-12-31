#!/usr/bin/env node
// ES256 (P-256) JWKS generation, zero-downtime rotation, retirement, and verification helper
// for Atum ID (Master Plan §4 Phase 0 G3 & §3.3 N-K1/N-K2).
//
// Usage:
//   node deploy/atum-id/generate-keys.mjs init   --dir /abs/path/to/keys
//   node deploy/atum-id/generate-keys.mjs rotate --dir /abs/path/to/keys
//   node deploy/atum-id/generate-keys.mjs retire --dir /abs/path/to/keys --kid <kid>
//   node deploy/atum-id/generate-keys.mjs verify --dir /abs/path/to/keys
//
// Security invariants:
// - Enforces 0700 directory mode and 0600 file mode on jwks.private.json and jwks.public.json.
// - Refuses symlink directories or symlink key files.
// - Never prints private key material (`d` or private JWK JSON) to stdout or stderr.
// - Writes atomically via temporary file + fsync + chmod 0600 + rename.

import { generateKeyPairSync, randomBytes } from 'node:crypto'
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
import { isAbsolute, join } from 'node:path'

const PRIVATE_NAME = 'jwks.private.json'
const PUBLIC_NAME = 'jwks.public.json'
const KID_RE = /^[A-Za-z0-9_-]{8,64}$/

function fail(message) {
  process.stderr.write(`ATUM_ID_KEYS_ERROR ${message}\n`)
  process.exit(1)
}

function parseArgs(argv) {
  const [command, ...rest] = argv
  if (!['init', 'rotate', 'retire', 'verify'].includes(command)) {
    fail('usage: generate-keys.mjs <init|rotate|retire|verify> --dir <abs-dir> [--kid <kid>]')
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

const { command, dir, kid } = parseArgs(process.argv.slice(2))

if (command === 'init') {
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
} else if (command === 'rotate') {
  const { privPath, pubPath, privDoc, pubDoc } = loadExisting(dir)
  const generated = generateEs256Pair()
  // New active signing key is prepended; prior keys remain for overlap verification.
  const nextPriv = { keys: [generated.privateJwk, ...privDoc.keys] }
  const nextPub = { keys: [generated.publicJwk, ...pubDoc.keys] }
  const kids = validateJwksSet(nextPriv, nextPub)
  writePrivateAtomic(privPath, JSON.stringify(nextPriv, null, 2) + '\n')
  writePrivateAtomic(pubPath, JSON.stringify(nextPub, null, 2) + '\n')
  emitSummary('rotate', dir, kids)
} else if (command === 'retire') {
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
} else if (command === 'verify') {
  const { privDoc, pubDoc } = loadExisting(dir)
  const kids = validateJwksSet(privDoc, pubDoc)
  emitSummary('verify', dir, kids)
}
