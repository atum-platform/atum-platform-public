#!/usr/bin/env node
/**
 * store-entitlement-public-key.mjs — prints the base64url raw Ed25519 public
 * key derived from ATUM_STORE_ENTITLEMENT_SIGNING_KEY (base64url PKCS#8), so
 * the owner can pin it in the desktop and in Hermes (workstream H1). It prints
 * a public key only — never the private one — and refuses a missing, malformed
 * or non-Ed25519 key exactly as the signing route does.
 *
 *   ATUM_STORE_ENTITLEMENT_SIGNING_KEY=… node scripts/store-entitlement-public-key.mjs
 */
import { createPrivateKey, createPublicKey } from 'node:crypto';

const encoded = process.env.ATUM_STORE_ENTITLEMENT_SIGNING_KEY ?? '';
if (!/^[A-Za-z0-9_-]+$/.test(encoded)) {
  console.error('store-entitlement-public-key: ATUM_STORE_ENTITLEMENT_SIGNING_KEY is missing or not base64url');
  process.exit(1);
}
let publicKey;
try {
  const privateKey = createPrivateKey({ key: Buffer.from(encoded, 'base64url'), format: 'der', type: 'pkcs8' });
  if (privateKey.asymmetricKeyType !== 'ed25519') throw new Error('not ed25519');
  publicKey = createPublicKey(privateKey).export({ format: 'der', type: 'spki' });
} catch {
  console.error('store-entitlement-public-key: the signing key is not a valid Ed25519 PKCS#8 key');
  process.exit(1);
}
// A DER SPKI for Ed25519 is a fixed 12-byte prefix followed by the 32 raw bytes.
const raw = publicKey.subarray(publicKey.length - 32);
console.log(raw.toString('base64url'));
