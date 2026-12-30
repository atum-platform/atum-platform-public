// Test-only App Store signing chain, generated in memory per run (no committed keys).
// Apple's npm package ships `dist/tests/util.js`, but its chain-verified fixtures and
// test CA are not published, and `createSignedDataFromJson` emits unsigned-chain JWS
// that only the Xcode/LocalTesting verifier accepts (never constructed by Atum).
// This mirrors Apple's test resources instead: root -> WWDR-style intermediate
// (OID 1.2.840.113635.100.6.2.1) -> leaf (OID 1.2.840.113635.100.6.11.1), signed with
// the same jsrsasign/jsonwebtoken modules the official library depends on, so the real
// `SignedDataVerifier` performs full chain, OID, date, bundle and environment checks.
import { createRequire } from 'node:module';
import { generateKeyPairSync, randomUUID } from 'node:crypto';
import { Environment, SignedDataVerifier } from '@apple/app-store-server-library';
import type { AppleEnvironment, AppleVerifier } from '@/lib/apple-purchases';

const appleRequire = createRequire(createRequire(import.meta.url).resolve('@apple/app-store-server-library'));
// Transitive dependencies of the official library, not Shell dependencies: typed structurally.
const { KJUR } = appleRequire('jsrsasign') as {
  KJUR: { asn1: { x509: { Certificate: new (params: Record<string, unknown>) => { getPEM(): string } } } } };
const jsonwebtoken = appleRequire('jsonwebtoken') as {
  sign(payload: object, key: string, options: Record<string, unknown>): string };

type Key = { privateKey: string; publicKey: string };
const ecKey = (): Key => generateKeyPairSync('ec', { namedCurve: 'prime256v1',
  publicKeyEncoding: { type: 'spki', format: 'pem' }, privateKeyEncoding: { type: 'pkcs8', format: 'pem' } });
const der = (pem: string) => Buffer.from(pem.replace(/-----[^-]+-----|\s/gu, ''), 'base64');
let serial = 1;
function certificate(subject: string, issuer: string, key: Key, issuerKey: Key, ext: Record<string, unknown>[]) {
  return new KJUR.asn1.x509.Certificate({
    version: 3, serial: { int: serial++ }, issuer: { str: issuer }, subject: { str: subject },
    notbefore: '200101000000Z', notafter: '400101000000Z', sbjpubkey: key.publicKey,
    ext, sigalg: 'SHA256withECDSA', cakey: issuerKey.privateKey,
  }).getPEM();
}

export type TestPki = { root: Buffer; chain: string[]; leaf: Key };
export function testPki(label = 'Atum Test'): TestPki {
  const rootKey = ecKey(), intermediateKey = ecKey(), leaf = ecKey();
  const root = certificate(`/CN=${label} Root`, `/CN=${label} Root`, rootKey, rootKey,
    [{ extname: 'basicConstraints', critical: true, cA: true }]);
  const intermediate = certificate(`/CN=${label} WWDR`, `/CN=${label} Root`, intermediateKey, rootKey,
    [{ extname: 'basicConstraints', critical: true, cA: true }, { extname: '1.2.840.113635.100.6.2.1', extn: '0500' }]);
  const leafCert = certificate(`/CN=${label} StoreKit Signing`, `/CN=${label} WWDR`, leaf, intermediateKey,
    [{ extname: 'basicConstraints', critical: true, cA: false }, { extname: '1.2.840.113635.100.6.11.1', extn: '0500' }]);
  return { root: der(root), chain: [leafCert, intermediate, root].map(pem => der(pem).toString('base64')), leaf };
}

/** Sign like the App Store: ES256 with a three-certificate x5c header. */
export function signApple(pki: TestPki, payload: object): string {
  return jsonwebtoken.sign(payload, pki.leaf.privateKey,
    { algorithm: 'ES256', noTimestamp: true, header: { alg: 'ES256', x5c: pki.chain } });
}

/** The real official verifier, trusting only the test root, with online (OCSP) checks off. */
export function testVerifier(pki: TestPki, bundleId = 'com.atum.mobile', appAppleId = 6819235537) {
  const verifiers = new Map<AppleEnvironment, AppleVerifier>();
  return (environment: AppleEnvironment): AppleVerifier => {
    let verifier = verifiers.get(environment);
    if (!verifier) {
      verifier = new SignedDataVerifier([pki.root], false,
        environment === 'sandbox' ? Environment.SANDBOX : Environment.PRODUCTION, bundleId, appAppleId);
      verifiers.set(environment, verifier);
    }
    return verifier;
  };
}

export const SIGNED_AT = 1_800_000_000_000;
export function transaction(overrides: Record<string, unknown> = {}) {
  return { transactionId: '2000000123456789', originalTransactionId: '2000000123456789', bundleId: 'com.atum.mobile',
    productId: 'com.atum.mobile.protons.100k', purchaseDate: SIGNED_AT - 60_000, quantity: 1, type: 'Consumable',
    inAppOwnershipType: 'PURCHASED', appAccountToken: 'e2d3c4b5-a697-4887-9a6b-5c4d3e2f1a0b',
    signedDate: SIGNED_AT, environment: 'Sandbox', storefront: 'VNM', storefrontId: '143471', ...overrides };
}
export function notification(type: string, environment: 'Sandbox' | 'Production', overrides: Record<string, unknown> = {},
  data: Record<string, unknown> = {}) {
  return { notificationType: type, notificationUUID: randomUUID(),
    version: '2.0', signedDate: SIGNED_AT,
    data: { bundleId: 'com.atum.mobile', appAppleId: 6819235537, environment, ...data }, ...overrides };
}
