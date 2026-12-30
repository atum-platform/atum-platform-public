import "server-only";
import { APIError, APIException } from '@apple/app-store-server-library';
import {
  appleError, appleTransactionFacts, appleVerificationError, appleVerifier, recordAppleNotification,
  type AppleEnvironment, type AppleVerifier,
} from './apple-purchases.ts';
import { appleServerApi, type AppleServerApi } from './apple-server-api.ts';
import { MatrixAuthorityError, type Rpc } from './matrix-authority.ts';

const DAY = 86_400_000;
const APPLE_OPERATION_TIMEOUT_MS = 10_000;
/** Overlap daily runs so a missed run or failed receipt can be retried. */
export const APPLE_HISTORY_DEFAULT_WINDOW_MS = 4 * DAY;
/** Apple retains 30 days of Sandbox notification history. */
export const APPLE_HISTORY_MAX_AGE_MS = 30 * DAY;
export const APPLE_RECONCILIATION_LIMITS = Object.freeze({ maxPages: 20, maxTransactions: 50 });

export type AppleReconciliationOptions = {
  rpc: Rpc;
  serverEnvironment: AppleEnvironment;
  api?: () => AppleServerApi;
  verifier?: (environment: AppleEnvironment) => AppleVerifier;
  now?: () => number;
  /** Absolute epoch-ms deadline; remaining work is reported incomplete and retried next run. */
  deadline?: number;
  history?: { startDate?: number; endDate?: number; onlyFailures?: boolean } | false;
  transactions?: { limit?: number } | false;
  maxPages?: number;
};
export type AppleHistoryReport = {
  complete: boolean; pages: number; fetched: number; recorded: number; refused: number; failed: number;
  apiError: number | null;
};
export type AppleTransactionReport = {
  complete: boolean; checked: number; credited: number; alreadyCredited: number; revoked: number;
  flagged: number; notFound: number; refused: number; failed: number;
};
export type AppleReconciliationReport = {
  ok: boolean;
  serverEnvironment: AppleEnvironment;
  history: { sandbox?: AppleHistoryReport };
  transactions: AppleTransactionReport | null;
};

const object = (v: unknown): v is Record<string, unknown> => v !== null && typeof v === 'object' && !Array.isArray(v);
const transactionId = (v: unknown): v is string => typeof v === 'string' && /^[0-9]{1,32}$/u.test(v);
/** Any other API failure (auth, rate limit, Apple 5xx) is counted as failed and retried next run. */
const notFound = (error: unknown) => error instanceof APIException
  && (error.apiError === APIError.TRANSACTION_ID_NOT_FOUND || error.apiError === APIError.INVALID_TRANSACTION_ID);
/** Only Apple's numeric error code is reported; never message text, URLs or key material. */
const apiCode = (error: unknown) => error instanceof APIException
  ? (typeof error.apiError === 'number' ? error.apiError : error.httpStatusCode) : null;

const deadlineReached = (deadline: number | undefined, now: () => number) => deadline !== undefined && now() >= deadline;

/** Bound the SDK wait, including online certificate checks. Only timely results reach settlement. */
async function withinAppleBudget<T>(operation: () => Promise<T>, deadline: number | undefined, now: () => number): Promise<T> {
  const start = now();
  const stop = Math.min(start + APPLE_OPERATION_TIMEOUT_MS, deadline ?? Infinity);
  const budget = stop - start;
  if (budget <= 0) throw appleError(503, 'unavailable');
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timeout = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(appleError(503, 'unavailable')), budget);
  });
  try {
    const result = await Promise.race([operation(), timeout]);
    if (deadlineReached(stop, now)) throw appleError(503, 'unavailable');
    return result;
  } finally {
    clearTimeout(timer);
  }
}

/** Validate an operator-supplied history window against Apple's documented limits. */
export function appleHistoryWindow(now: number, startDate?: number, endDate?: number) {
  const end = endDate ?? now;
  const start = startDate ?? end - APPLE_HISTORY_DEFAULT_WINDOW_MS;
  if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start >= end
    || start < now - APPLE_HISTORY_MAX_AGE_MS || end > now) throw appleError(400, 'invalid');
  return { startDate: start, endDate: end };
}

/** Replay V2 notices in the history window, including failed deliveries. The shared
 * webhook handler verifies each payload and the ledger deduplicates by notificationUUID. */
async function recoverHistory(options: AppleReconciliationOptions,
  api: AppleServerApi, window: { startDate: number; endDate: number; onlyFailures?: boolean }): Promise<AppleHistoryReport> {
  const report: AppleHistoryReport = { complete: false, pages: 0, fetched: 0, recorded: 0, refused: 0, failed: 0, apiError: null };
  const now = options.now ?? Date.now;
  const verifier = options.verifier ?? appleVerifier;
  const rpc: Rpc = (name, args, rpcOptions) => {
    if (deadlineReached(options.deadline, now)) throw appleError(503, 'unavailable');
    return options.rpc(name, args, rpcOptions);
  };
  let token: string | null = null;
  do {
    if (report.pages >= (options.maxPages ?? APPLE_RECONCILIATION_LIMITS.maxPages)
      || deadlineReached(options.deadline, now)) return report;
    let page;
    try {
      page = await withinAppleBudget(() => api.getNotificationHistory(token, { startDate: window.startDate, endDate: window.endDate,
        ...(window.onlyFailures ? { onlyFailures: true } : {}) }), options.deadline, now);
    } catch (error) {
      report.failed += 1; report.apiError = apiCode(error); return report;
    }
    report.pages += 1;
    for (const item of page.notificationHistory ?? []) {
      if (deadlineReached(options.deadline, now)) return report;
      report.fetched += 1;
      if (typeof item.signedPayload !== 'string') { report.refused += 1; continue; }
      const verificationDeadline = Math.min(now() + APPLE_OPERATION_TIMEOUT_MS, options.deadline ?? Infinity);
      const outcome = await recordAppleNotification(item.signedPayload, rpc, options.serverEnvironment, environment => ({
        verifyAndDecodeNotification: signed => withinAppleBudget(
          () => verifier(environment).verifyAndDecodeNotification(signed), verificationDeadline, now),
        verifyAndDecodeTransaction: signed => withinAppleBudget(
          () => verifier(environment).verifyAndDecodeTransaction(signed), verificationDeadline, now),
      }), 'sandbox');
      if (outcome.ok) report.recorded += 1;
      else {
        if (outcome.failure.status === 503) report.failed += 1;
        else report.refused += 1; // This delivery did not pass verification or admission.
        if (deadlineReached(options.deadline, now)) return report;
      }
    }
    if (page.hasMore && (!page.paginationToken || page.paginationToken === token)) return report;
    token = page.hasMore ? page.paginationToken ?? null : null;
  } while (token !== null);
  report.complete = true;
  return report;
}

function claimedTransactionId(value: unknown): string | null {
  if (!Array.isArray(value) || value.length > 1) throw appleError(503, 'unavailable');
  if (value.length === 0) return null;
  const row = value[0];
  if (!object(row) || row.environment !== 'sandbox' || !transactionId(row.transactionId) || typeof row.state !== 'string')
    throw appleError(503, 'unavailable');
  return row.transactionId;
}

/** Submit current verified Apple facts through the credit/refund RPC. A missing, unverifiable
 * or mismatched response leaves the candidate's existing state intact for a later check. */
async function reconcileTransactions(options: AppleReconciliationOptions,
  api: AppleServerApi, limit: number): Promise<AppleTransactionReport> {
  const report: AppleTransactionReport = { complete: false, checked: 0, credited: 0, alreadyCredited: 0, revoked: 0,
    flagged: 0, notFound: 0, refused: 0, failed: 0 };
  const now = options.now ?? Date.now;
  const verifier = options.verifier ?? appleVerifier;
  for (let attempt = 0; attempt < limit; attempt += 1) {
    if (deadlineReached(options.deadline, now)) return report;
    // Start the cooldown one row at a time so a timed-out run leaves the rest eligible.
    const id = claimedTransactionId(await options.rpc('apple_reconciliation_candidates', { p_limit: 1 }));
    if (id === null) break;
    if (deadlineReached(options.deadline, now)) return report;
    report.checked += 1;
    let signed: string | undefined;
    try {
      const response = await withinAppleBudget(() => api.getTransactionInfo(id), options.deadline, now);
      signed = response.signedTransactionInfo;
    } catch (error) {
      if (notFound(error)) report.notFound += 1;
      else report.failed += 1;
      if (deadlineReached(options.deadline, now)) return report;
      continue;
    }
    if (typeof signed !== 'string') { report.notFound += 1; continue; }
    let facts;
    try {
      const decoded = await withinAppleBudget(() => verifier('sandbox').verifyAndDecodeTransaction(signed), options.deadline, now);
      facts = appleTransactionFacts(decoded, 'sandbox');
      // Apple answered for a different transaction: record nothing.
      if (facts.transactionId !== id) throw appleError(422, 'invalid_signature');
    } catch (error) {
      if (appleVerificationError(error).status === 503) report.failed += 1; else report.refused += 1;
      if (deadlineReached(options.deadline, now)) return report;
      continue;
    }
    if (deadlineReached(options.deadline, now)) return report;
    let result: unknown;
    try {
      result = await options.rpc('apple_record_transaction_v12', { p_server_environment: options.serverEnvironment,
        p_environment: 'sandbox', p_caller: null, p_transaction: facts, p_notification: null });
    } catch (error) {
      const failure = error instanceof MatrixAuthorityError ? error : appleError(503, 'unavailable');
      if (failure.status === 503) report.failed += 1; else report.refused += 1;
      continue;
    }
    const outcome = object(result) ? result : null;
    const state = outcome?.state;
    // The settlement RPC classifies the credit under the transaction row lock.
    if (state === 'credited' || (state === 'credited_to_other_account' && outcome?.creditApplied === true)) {
      report.credited += 1;
    } else if (state === 'already_credited' || (state === 'credited_to_other_account' && outcome?.creditApplied === false)) {
      report.alreadyCredited += 1;
    } else if (state === 'revoked') report.revoked += 1;
    else if (state === 'needs_support') report.flagged += 1;
    else report.failed += 1;
  }
  report.complete = true;
  return report;
}

/** Scheduled/operator entry point. Fails closed (throws 503) when the API key is unset. */
export async function runAppleReconciliation(options: AppleReconciliationOptions): Promise<AppleReconciliationReport> {
  const limit = (options.transactions === false ? undefined : options.transactions?.limit)
    ?? APPLE_RECONCILIATION_LIMITS.maxTransactions;
  if (!Number.isSafeInteger(limit) || limit < 1 || limit > 500
    || (options.history === false && options.transactions === false)) throw appleError(400, 'invalid');
  const now = options.now ?? Date.now;
  const window = options.history === false ? null : {
    ...appleHistoryWindow(now(), options.history?.startDate, options.history?.endDate),
    onlyFailures: options.history?.onlyFailures === true,
  };
  // Validate the whole plan, then require credentials before any ledger RPC.
  const client = (options.api ?? appleServerApi)();
  const report: AppleReconciliationReport = { ok: true, serverEnvironment: options.serverEnvironment, history: {}, transactions: null };
  if (window !== null) report.history.sandbox = await recoverHistory(options, client, window);
  if (options.transactions !== false) {
    report.transactions = await reconcileTransactions(options, client, limit);
  }
  report.ok = Object.values(report.history).every(h => h.complete && h.failed === 0)
    && (report.transactions === null || (report.transactions.complete && report.transactions.failed === 0));
  return report;
}
