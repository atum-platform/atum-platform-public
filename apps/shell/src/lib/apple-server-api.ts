import "server-only";
import { createHash, createPrivateKey } from 'node:crypto';
import { AppStoreServerAPIClient, Environment } from '@apple/app-store-server-library';
import { appleError } from './apple-purchases.ts';

/** The subset of Apple's official client that reconciliation uses. Tests substitute a fake;
 * production always gets a real `AppStoreServerAPIClient` (JWT signing and HTTP are Apple's). */
export type AppleServerApi = Pick<AppStoreServerAPIClient, 'getNotificationHistory' | 'getTransactionInfo'>;

export const APPLE_BUNDLE_ID = 'com.atum.mobile';

type Credentials = { signingKey: string; keyId: string; issuerId: string };

/** Read the In-App Purchase key from the env slots. Any missing or malformed slot fails
 * closed with the closed `503 unavailable` envelope and never echoes key material.
 * Phase 1 verification (webhook and app delivery) never calls this. */
export function appleServerApiCredentials(env: Record<string, string | undefined> = process.env): Credentials {
  const keyId = env.ATUM_APPLE_IAP_KEY_ID?.trim();
  const issuerId = env.ATUM_APPLE_IAP_ISSUER_ID?.trim().toLowerCase();
  // Secret stores often keep PEM newlines escaped on one line.
  const signingKey = env.ATUM_APPLE_IAP_PRIVATE_KEY?.replace(/\\n/gu, '\n').trim();
  if (!keyId || !/^[A-Z0-9]{10}$/u.test(keyId) || !issuerId
    || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u.test(issuerId) || !signingKey)
    throw appleError(503, 'unavailable');
  try {
    const key = createPrivateKey(signingKey);
    if (key.asymmetricKeyType !== 'ec' || key.asymmetricKeyDetails?.namedCurve !== 'prime256v1') throw new Error();
  } catch { throw appleError(503, 'unavailable'); }
  return { signingKey, keyId, issuerId };
}

let cached: { fingerprint: string; client: AppleServerApi } | undefined;
/** IAP-2 reads Sandbox only, including TestFlight purchases on a Production-configured Shell. */
export function appleServerApi(env: Record<string, string | undefined> = process.env): AppleServerApi {
  const credentials = appleServerApiCredentials(env);
  const fingerprint = createHash('sha256')
    .update([credentials.keyId, credentials.issuerId, credentials.signingKey].join('\n')).digest('hex');
  if (cached?.fingerprint !== fingerprint) {
    cached = { fingerprint, client: new AppStoreServerAPIClient(credentials.signingKey, credentials.keyId,
      credentials.issuerId, APPLE_BUNDLE_ID, Environment.SANDBOX) };
  }
  return cached.client;
}
