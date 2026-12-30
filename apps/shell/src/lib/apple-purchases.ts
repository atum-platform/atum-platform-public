import "server-only";
import { isLedgerWalletBalances, publicWalletBalances, walletTotalsRequested } from "./wallet-projection.ts";
import {
  Environment, NotificationTypeV2, SignedDataVerifier, VerificationException, VerificationStatus,
  type JWSTransactionDecodedPayload, type ResponseBodyV2DecodedPayload,
} from '@apple/app-store-server-library';
import { APPLE_ROOT_CA_G3 } from './apple/root-ca.ts';
import { MatrixAuthorityError, type DomainIdentity, type Rpc } from './matrix-authority.ts';

export type AppleEnvironment = 'sandbox' | 'production';
export type AppleResource = { kind: 'apple-purchases'; action: 'products' | 'account-token' | 'transactions' };
export type AppleDomain = (owner: DomainIdentity, request: Request, resource: AppleResource) => Promise<unknown>;
export interface AppleVerifier {
  verifyAndDecodeTransaction(jws: string): Promise<JWSTransactionDecodedPayload>;
  verifyAndDecodeNotification(jws: string): Promise<ResponseBodyV2DecodedPayload>;
}
const object = (v: unknown): v is Record<string, unknown> => v !== null && typeof v === 'object' && !Array.isArray(v);
const integer = (v: unknown): v is number => typeof v === 'number' && Number.isSafeInteger(v);
const uint = (v: unknown): v is number => integer(v) && v >= 0;
const uuid = (v: unknown): v is string => typeof v === 'string' && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iu.test(v);
const id = (v: unknown): v is string => typeof v === 'string' && /^[0-9]{1,32}$/u.test(v);
export function appleError(status: 400 | 403 | 409 | 422 | 503, reason: 'invalid' | 'checkout_closed' | 'environment_mismatch' | 'invalid_signature' | 'wrong_bundle' | 'unavailable' | 'sandbox_cap_exceeded') {
  return new MatrixAuthorityError(status, undefined, undefined, undefined, reason);
}
/** Keep only a structural database code across the RPC boundary, never SQL text/details. */
class AppleRpcError extends MatrixAuthorityError {
  readonly postgresCode: string | null;
  constructor(failure: MatrixAuthorityError, code?: string) {
    super(failure.status, undefined, undefined, undefined, failure.reason);
    this.postgresCode = typeof code === 'string' && /^(?:[0-9A-Z]{5}|PGRST[0-9]{3})$/u.test(code) ? code : null;
  }
}
export function appleRpcError(error: { message: string; code?: string }): MatrixAuthorityError {
  const failure = error.message === 'apple_environment_mismatch' ? appleError(409, 'environment_mismatch')
    : error.message === 'apple_sandbox_cap_exceeded' ? appleError(403, 'sandbox_cap_exceeded')
      : error.message === 'apple_checkout_closed' ? appleError(403, 'checkout_closed')
        : error.message === 'matrix_denied' ? new MatrixAuthorityError(403) : appleError(503, 'unavailable');
  return new AppleRpcError(failure, error.code);
}
const notificationTypes = new Set<string>(Object.values(NotificationTypeV2));

/** Well-formed App Store storefront (ISO 3166-1 alpha-3). Mirrors the SQL purchase check in
 * apple_record_transaction_d1 (0624: `storefront !~ '^[A-Z]{3}$'` -> needs_support).
 * Change both together; the signed storefront in SQL stays the credit authority. */
const APPLE_STOREFRONT = /^[A-Z]{3}$/u;
/** Opt-in native header carrying StoreKit `Storefront.current.countryCode` (ISO 3166-1 alpha-3). */
export const APPLE_STOREFRONT_HEADER = 'X-Atum-Apple-Storefront';
/** Absent header keeps the frozen legacy shape; a present header must be well formed. */
export function appleRequestedStorefront(headers: Headers): string | null {
  const value = headers.get(APPLE_STOREFRONT_HEADER);
  if (value === null) return null;
  if (!APPLE_STOREFRONT.test(value)) throw appleError(400, 'invalid');
  return value;
}
/** REQ-ASC-2519-REJECT-01 (owner, 2026-12-09): every App Store storefront is eligible in
 * both environments; Sandbox remains limited to allowlisted testers by apple_purchase_context. */
export function appleStorefrontEligible(_environment: AppleEnvironment, countryCode: string): boolean {
  return APPLE_STOREFRONT.test(countryCode);
}

export function appleEnvironment(env: Record<string, string | undefined> = process.env): AppleEnvironment {
  const value = env.ATUM_APPLE_ENVIRONMENT;
  if (value !== 'sandbox' && value !== 'production') throw appleError(503, 'unavailable');
  // Production stays in production mode; Sandbox verifier selection below requires token-owner eligibility.
  if (value === 'sandbox' && [env.NEXT_PUBLIC_SUPABASE_URL, env.SUPABASE_URL].some(url => url?.includes('fixtureprojectref000')))
    throw appleError(503, 'unavailable');
  return value;
}
const verifiers = new Map<AppleEnvironment, AppleVerifier>();
export function appleVerifier(environment: AppleEnvironment): AppleVerifier {
  let verifier = verifiers.get(environment);
  if (!verifier) {
    verifier = new SignedDataVerifier([Buffer.from(APPLE_ROOT_CA_G3, 'base64')], true,
      environment === 'sandbox' ? Environment.SANDBOX : Environment.PRODUCTION, 'com.atum.mobile', 6819235537);
    verifiers.set(environment, verifier);
  }
  return verifier;
}
/** An untrusted hint can only refuse local StoreKit data, never authorize a payment.
 * Apple's Xcode verifier skips crypto, so it must never be selected here. */
function rejectLocalTesting(jws: string) {
  let payload: unknown;
  try { payload = JSON.parse(Buffer.from(jws.split('.')[1]!, 'base64url').toString('utf8')); } catch { return; }
  if (!object(payload)) return;
  const environment = payload.environment ?? (object(payload.data) ? payload.data.environment : undefined);
  if (environment === 'Xcode' || environment === 'LocalTesting') throw appleError(409, 'environment_mismatch');
}
/** Untrusted bytes only select a verifier after a token-owner allowlist lookup.
 * The complete signed envelope and nested transaction still pass Apple's verifier,
 * and the atomic SQL authority rechecks that same verified owner under lock. */
function unsignedPayload(jws: string): Record<string, unknown> | null {
  try { const v: unknown=JSON.parse(Buffer.from(jws.split('.')[1]!, 'base64url').toString('utf8')); return object(v)?v:null; }
  catch { return null; }
}
async function verificationEnvironment(jws: string, server: AppleEnvironment, rpc: Rpc, notification=false): Promise<AppleEnvironment> {
  rejectLocalTesting(jws);
  if (server !== 'production') return server;
  const payload=unsignedPayload(jws);
  const data=object(payload?.data)?payload.data:null;
  const hint=notification?data?.environment:payload?.environment;
  if (hint !== 'Sandbox') return server;
  // A signed TEST/non-transaction notice can be retained without admitting a purchase.
  if (notification && typeof data?.signedTransactionInfo!=='string' && typeof payload?.notificationType==='string'
    && !['ONE_TIME_CHARGE','REFUND','REFUND_REVERSED'].includes(payload.notificationType)) return 'sandbox';
  // Refunds cannot mint a new purchase: SQL binds them to the original credit.
  // Verify them even after Sandbox allowlist removal or account deletion.
  if (notification && ['REFUND','REFUND_REVERSED'].includes(String(payload?.notificationType))) return 'sandbox';
  const transaction=notification && typeof data?.signedTransactionInfo==='string' ? unsignedPayload(data.signedTransactionInfo) : payload;
  const token=transaction?.appAccountToken;
  if (!uuid(token) || await rpc('apple_sandbox_eligible',{p_owner:null,p_token:token.toLowerCase()}) !== true)
    throw appleError(409,'environment_mismatch');
  return 'sandbox';
}
export function appleVerificationError(error: unknown): MatrixAuthorityError {
  if (error instanceof MatrixAuthorityError) return error;
  if (error instanceof VerificationException) {
    if (error.status === VerificationStatus.INVALID_ENVIRONMENT) return appleError(409, 'environment_mismatch');
    if (error.status === VerificationStatus.INVALID_APP_IDENTIFIER) return appleError(422, 'wrong_bundle');
    if (error.status === VerificationStatus.RETRYABLE_VERIFICATION_FAILURE) return appleError(503, 'unavailable');
    return appleError(422, 'invalid_signature');
  }
  return appleError(503, 'unavailable');
}

/** Bound the stream, including chunked requests. Never buffer an unbounded JWS. */
export async function appleBody(request: Request, field: 'signedTransaction' | 'signedPayload'): Promise<string> {
  if (request.headers.get('content-type')?.split(';')[0]?.trim() !== 'application/json') throw appleError(400, 'invalid');
  const maximum = 16384 + 128;
  const reader = request.body?.getReader();
  if (!reader) throw appleError(400, 'invalid');
  const chunks: Uint8Array[] = []; let length = 0;
  try {
    while (true) {
      const chunk = await reader.read(); if (chunk.done) break;
      length += chunk.value.byteLength;
      if (length > maximum) throw appleError(400, 'invalid');
      chunks.push(chunk.value);
    }
    const value: unknown = JSON.parse(Buffer.concat(chunks).toString('utf8'));
    if (!object(value) || Object.keys(value).length !== 1 || typeof value[field] !== 'string'
      || value[field].length > 16384
      || !/^[A-Za-z0-9_-]+[.][A-Za-z0-9_-]+[.][A-Za-z0-9_-]+$/u.test(value[field])) throw appleError(400, 'invalid');
    return value[field];
  } catch (error) {
    if (error instanceof MatrixAuthorityError) throw error;
    throw appleError(400, 'invalid');
  } finally { void reader.cancel().catch(() => {}); }
}

/** Only call with SDK-verified data. Purchase-check failures belong to durable SQL states. */
export function appleTransactionFacts(value: JWSTransactionDecodedPayload, environment: AppleEnvironment) {
  if (value.environment !== (environment === 'sandbox' ? 'Sandbox' : 'Production')) throw appleError(409, 'environment_mismatch');
  if (value.bundleId !== 'com.atum.mobile' || ('appAppleId' in value && value.appAppleId !== 6819235537)) throw appleError(422, 'wrong_bundle');
  if (!id(value.transactionId) || !id(value.originalTransactionId) || !uint(value.purchaseDate)
    || (value.revocationDate !== undefined && !uint(value.revocationDate))
    || (value.revocationType !== undefined && (typeof value.revocationType !== 'string' || !/^[A-Z_]{1,64}$/u.test(value.revocationType)))
    || (value.revocationPercentage !== undefined && (!uint(value.revocationPercentage) || value.revocationPercentage > 100000)))
    throw appleError(422, 'invalid_signature');
  // Store only fields needed for credit/support/reconciliation; never the JWS.
  return {
    transactionId: value.transactionId, originalTransactionId: value.originalTransactionId,
    environment: value.environment, productId: value.productId ?? null, type: value.type ?? null,
    quantity: value.quantity ?? null, appAccountToken: value.appAccountToken?.toLowerCase() ?? null,
    purchaseDate: value.purchaseDate, storefront: value.storefront ?? null,
    ...(value.revocationDate === undefined ? {} : { revocationDate: value.revocationDate }),
    ...(value.revocationReason === undefined ? {} : { revocationReason: value.revocationReason }),
    ...(value.revocationType === undefined ? {} : { revocationType: value.revocationType }),
    ...(value.revocationPercentage === undefined ? {} : { revocationPercentage: value.revocationPercentage }),
  };
}

export function appleProductsResponse(value: unknown, environment: AppleEnvironment, totals = false) {
  if (!object(value) || value.environment !== environment || !uint(value.catalogVersion) || value.catalogVersion < 1
    || typeof value.checkoutOpen !== 'boolean' || !Array.isArray(value.products) || value.products.length > 20)
    throw appleError(503, 'unavailable');
  const products = value.products.map(p => {
    if (!object(p) || typeof p.productId !== 'string' || !/^com[.]atum[.]mobile[.]protons[.][a-z0-9_]{1,40}$/u.test(p.productId)
      || typeof p.packId !== 'string' || !/^[a-z0-9_]{1,40}$/u.test(p.packId)
      || !uint(p.paidMicroProtons) || p.paidMicroProtons < 1 || !uint(p.bonusMicroProtons)
      || !Number.isSafeInteger(p.paidMicroProtons + p.bonusMicroProtons)) throw appleError(503, 'unavailable');
    return { productId: p.productId, packId: p.packId, ...(totals
      ? { microProtons: p.paidMicroProtons + p.bonusMicroProtons }
      : { paidMicroProtons: p.paidMicroProtons, bonusMicroProtons: p.bonusMicroProtons }) };
  });
  return { catalogVersion: value.catalogVersion, environment, checkoutOpen: value.checkoutOpen, products };
}
export function appleTransactionResponse(value: unknown, totals = false) {
  if (!object(value) || !id(value.transactionId) || value.finish !== true
    || !['credited','already_credited','credited_to_other_account','revoked','needs_support'].includes(String(value.state))) throw appleError(503, 'unavailable');
  const balances = value.balances;
  if (value.state === 'credited') {
    if (!object(value.credited) || !uint(value.credited.paidMicroProtons) || !uint(value.credited.bonusMicroProtons)
      || !isLedgerWalletBalances(balances)
      || !Number.isSafeInteger(value.credited.paidMicroProtons + value.credited.bonusMicroProtons)) throw appleError(503, 'unavailable');
  } else if (value.credited !== null || balances !== null) throw appleError(503, 'unavailable');
  return { transactionId: value.transactionId, state: value.state, finish: true,
    credited: object(value.credited) ? (totals
      ? { microProtons: Number(value.credited.paidMicroProtons) + Number(value.credited.bonusMicroProtons) }
      : { paidMicroProtons: value.credited.paidMicroProtons, bonusMicroProtons: value.credited.bonusMicroProtons }) : null,
    balances: balances === null ? null : publicWalletBalances(balances, totals) };
}
export function applePurchases(rpc: Rpc, environment: () => AppleEnvironment = appleEnvironment,
  verifier: (env: AppleEnvironment) => AppleVerifier = appleVerifier): AppleDomain {
  return async (owner, request, resource) => {
    try {
      const env = environment();
      const totals = walletTotalsRequested(request.headers);
      if (new URL(request.url).search) throw appleError(400, 'invalid');
      if (resource.action !== 'transactions') {
        if (request.method !== 'GET' || request.body !== null) throw appleError(400, 'invalid');
        const context: unknown=await rpc('apple_purchase_context',{p_owner:owner.principal,p_server_environment:env});
        if (!object(context) || !['sandbox','production'].includes(String(context.environment)) || typeof context.sandboxAllowed!=='boolean'
          || (env==='sandbox' && context.environment!=='sandbox')) throw appleError(503,'unavailable');
        const selected=context.environment as AppleEnvironment;
        const storefront=appleRequestedStorefront(request.headers);
        const eligible=storefront===null || appleStorefrontEligible(selected,storefront);
        if (resource.action === 'products') {
          const response=appleProductsResponse(await rpc('apple_products', {p_environment:selected}),selected,totals);
          const open=response.checkoutOpen && (selected!=='sandbox' || context.sandboxAllowed);
          // Opted-in clients learn eligibility before the payment sheet; legacy bytes are unchanged.
          return storefront===null ? {...response,checkoutOpen:open}
            : {...response,checkoutOpen:open && eligible,storefront:{countryCode:storefront,eligible}};
        }
        if (selected==='sandbox' && !context.sandboxAllowed) throw appleError(409,'environment_mismatch');
        // Never issue a purchase binding for a storefront that cannot be credited.
        if (!eligible) throw appleError(403,'checkout_closed');
        const result: unknown = await rpc('apple_account_token', { p_owner: owner.principal, p_environment: selected });
        if (!object(result) || !uuid(result.appAccountToken) || !/^[0-9a-f-]{14}4[0-9a-f-]{3}-[89ab]/iu.test(result.appAccountToken)) throw appleError(503, 'unavailable');
        return { appAccountToken: result.appAccountToken };
      }
      if (request.method !== 'POST') throw appleError(400, 'invalid');
      const signed = await appleBody(request, 'signedTransaction');
      const selected=await verificationEnvironment(signed,env,rpc);
      const facts = appleTransactionFacts(await verifier(selected).verifyAndDecodeTransaction(signed), selected);
      return appleTransactionResponse(await rpc('apple_record_transaction_v12', {
        p_server_environment:env,p_environment: selected, p_caller: owner.principal, p_transaction: facts, p_notification: null,
      }), totals);
    } catch (error) { throw appleVerificationError(error); }
  };
}

export const appleHeaders = { 'Cache-Control': 'private, no-store', 'Content-Type': 'application/json', 'X-Content-Type-Options': 'nosniff' };
export type AppleNotificationOutcome =
  | { ok: true; notificationType: string }
  | { ok: false; failure: MatrixAuthorityError; notificationType: string | null; postgresCode: string | null };
/** Verify one signed V2 payload and durably record it through the ledger RPC.
 * Shared by the public webhook and history recovery; idempotent by notificationUUID in SQL.
 * `ok` only after the RPC commits, so callers acknowledge Apple only after a durable record. */
export async function recordAppleNotification(signed: string, rpc: Rpc, env: AppleEnvironment,
  verifier: (env: AppleEnvironment) => AppleVerifier = appleVerifier,
  expectedEnvironment?: AppleEnvironment): Promise<AppleNotificationOutcome> {
  let notificationType: string | null = null;
  try {
    const selected=await verificationEnvironment(signed,env,rpc,true);
    if (expectedEnvironment !== undefined && selected !== expectedEnvironment) throw appleError(409, 'environment_mismatch');
    const notification = await verifier(selected).verifyAndDecodeNotification(signed);
    if (!uuid(notification.notificationUUID) || typeof notification.notificationType !== 'string'
      || !uint(notification.signedDate)) throw appleError(422, 'invalid_signature');
    notificationType = notificationTypes.has(notification.notificationType) ? notification.notificationType : 'UNKNOWN';
    const data = notification.data;
    const app = data ?? notification.summary ?? notification.appData;
    if (app?.appAppleId !== undefined && app.appAppleId !== 6819235537) throw appleError(422, 'wrong_bundle');
    // TEST/unknown notifications can omit transaction data; the SDK verifies their outer envelope.
    let facts = null;
    if (data?.signedTransactionInfo) facts = appleTransactionFacts(await verifier(selected).verifyAndDecodeTransaction(data.signedTransactionInfo), selected);
    if (['ONE_TIME_CHARGE','REFUND','REFUND_REVERSED'].includes(notification.notificationType) && !facts) throw appleError(503, 'unavailable');
    const result: unknown = await rpc('apple_record_transaction_v12', { p_server_environment:env,p_environment: selected, p_caller: null,
      p_transaction: facts, p_notification: { notificationUUID: notification.notificationUUID,
        notificationType: notification.notificationType, signedDate: notification.signedDate,
        subtype: notification.subtype ?? null, version: notification.version ?? null } });
    if (!object(result) || !(result.recorded === true || result.finish === true)) throw appleError(503, 'unavailable');
    return { ok: true, notificationType };
  } catch (error) {
    return { ok: false, failure: appleVerificationError(error), notificationType,
      postgresCode: error instanceof AppleRpcError ? error.postgresCode : null };
  }
}
export async function appleNotifications(request: Request, rpc: Rpc, environment: () => AppleEnvironment = appleEnvironment,
  verifier: (env: AppleEnvironment) => AppleVerifier = appleVerifier): Promise<Response> {
  let outcome: AppleNotificationOutcome;
  try {
    if (request.method !== 'POST' || new URL(request.url).search) throw appleError(400, 'invalid');
    const env = environment();
    const signed = await appleBody(request, 'signedPayload');
    outcome = await recordAppleNotification(signed, rpc, env, verifier);
  } catch (error) {
    outcome = { ok: false, failure: appleVerificationError(error), notificationType: null, postgresCode: null };
  }
  if (outcome.ok) return new Response(JSON.stringify({ recorded: true }), { status: 200, headers: appleHeaders });
  const { failure } = outcome;
  // One redacted line per failed delivery. Fixed route and closed type, no payload/error text/IDs.
  try { console.warn(JSON.stringify({ event: 'atum_apple_notification_failure',
    route: '/api/payments/apple/notifications', reason: failure.reason ?? (failure.status === 403 ? 'denied' : 'unavailable'),
    postgresCode: outcome.postgresCode, notificationType: outcome.notificationType })); } catch { /* Diagnostics cannot suppress retry. */ }
  return new Response(JSON.stringify({ error: `matrix_${failure.status}`, details: { reason: failure.reason } }),
    { status: failure.status, headers: appleHeaders });
}
