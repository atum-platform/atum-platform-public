// How the Shell talks to MAS over the network: a short per-attempt timeout, one retry on a connection
// that did not exist before, and a record of which phase failed and how (mas_unavailable bursts,
// 2026-10-19; docs/session-logs/2026-10-19-shell-mas-hang.md).
//
// Why: 238 of 301 Shell 503s that day were 5 s client-side hangs on Shell -> Cloudflare -> MAS while
// MAS itself answered in ~10 ms (p99). A hang was never retried (the old retry only covered failures
// under 2 s), and a function instance that held a dead pooled keep-alive socket failed every
// concurrent caller for minutes. So: give up on an attempt after 2 s and try once more on a brand-new
// TCP+TLS connection, which cannot be the dead one.
//
// Timing (all constants, none from the environment):
//   one call      = attempt 1 (<= 2.00 s) + pause (0.15 s) + attempt 2, fresh connection (<= 2.00 s) = <= 4.15 s
//   one operation = discovery + operator grant + admin read when everything is cold. Each is one call,
//                   so the worst case would be 3 x 4.15 = 12.45 s; MAS_OPERATION_BUDGET_MS caps the
//                   whole operation at 7 s and no attempt starts with less than 0.5 s left.
//   Mac lease call times out at 10 s: 7 s here + the Shell's own database calls and the Mac->Shell hop
//                   stay under it. The warm path (discovery and grant cached) is one call, <= 4.15 s.
// A provider WRITE is never retried (it may have been applied) and keeps its old 5 s limit.

import { AsyncLocalStorage } from "node:async_hooks";
import * as http from "node:http";
import * as https from "node:https";
import { Readable } from "node:stream";

export type MasFetch = (input: string | URL, init?: RequestInit) => Promise<Response>;

export const MAS_PHASES = ["discovery", "token", "introspect", "admin"] as const;
export type MasPhase = (typeof MAS_PHASES)[number];
/** What was the failure's shape: timeout | connect | network | http_<status>. Never a message or a body. */
export interface MasFailure { readonly phase: MasPhase; readonly kind: string; readonly attempt: 1 | 2 }

export const MAS_ATTEMPT_TIMEOUT_MS = 2_000;
export const MAS_RETRY_DELAY_MS = 150;
export const MAS_OPERATION_BUDGET_MS = 7_000;
/** The write limit before this change; a write has no retry to share the budget with. */
export const MAS_WRITE_TIMEOUT_MS = 5_000;
const MIN_ATTEMPT_MS = 500;

export interface MasTimings { attemptTimeoutMs: number; retryDelayMs: number; operationBudgetMs: number }
export const DEFAULT_MAS_TIMINGS: MasTimings = {
  attemptTimeoutMs: MAS_ATTEMPT_TIMEOUT_MS, retryDelayMs: MAS_RETRY_DELAY_MS, operationBudgetMs: MAS_OPERATION_BUDGET_MS,
};

interface Scope {
  /** Absolute time (Date.now()) by which the whole MAS operation must be over. Absent outside an operation. */
  deadline?: number;
  /** Set once the operation is on a repeat: every attempt then starts on a fresh connection. */
  fresh: boolean;
  /** The operation has used its one repeat (its own, or a shared attempt it repeated). */
  repeated?: boolean;
  /** The most recent failure of this operation; cleared when the operation repeats. */
  failure?: MasFailure;
  /** Shared by every operation of one request, so a handler that turns the error into a Response
   * (and so never throws to the 503 line) can still name the phase. */
  request: { failure?: MasFailure };
}
// One store per process, whichever copy of this module a bundle or a test loader hands the caller: the request
// scope opened by a route handler must be the one the MAS client inside it writes to.
const SCOPE_KEY = Symbol.for("atum.shell.masTransportScope");
const scope: AsyncLocalStorage<Scope> = ((globalThis as Record<symbol, unknown>)[SCOPE_KEY] ??= new AsyncLocalStorage<Scope>()) as AsyncLocalStorage<Scope>;

/** Runs `fn` as one request: MAS failures inside it are readable afterwards with `requestMasFailure`. */
export function masRequestScope<T>(fn: () => T): T {
  if (scope.getStore()) return fn();
  return scope.run({ fresh: false, request: {} }, fn);
}
export const requestMasFailure = (): MasFailure | undefined => scope.getStore()?.request.failure;

/** Runs one MAS operation (a user-status read, an introspection, ...) under the shared time budget.
 * A 503 mas_unavailable that leaves it carries the failure that caused it as `.masFailure`. */
export async function masOperation<T>(budgetMs: number, fn: () => Promise<T>): Promise<T> {
  const parent = scope.getStore();
  if (parent?.deadline !== undefined) return fn();
  const store: Scope = { deadline: Date.now() + budgetMs, fresh: false, request: parent?.request ?? {} };
  try { return await scope.run(store, fn); }
  catch (error) {
    if (store.failure) {
      store.request.failure = store.failure;
      if (typeof error === "object" && error !== null && (error as { reason?: unknown }).reason === "mas_unavailable"
        && (error as { masFailure?: MasFailure }).masFailure === undefined)
        (error as { masFailure?: MasFailure }).masFailure = store.failure;
    }
    throw error;
  }
}
/** Runs one MAS cleanup/revocation operation with its own independent budget so a slow
 * outer Matrix/network call cannot exhaust the deadline and skip session revocation. */
export async function masFreshOperation<T>(budgetMs: number, fn: () => Promise<T>): Promise<T> {
  const parent = scope.getStore();
  const store: Scope = { deadline: Date.now() + budgetMs, fresh: false, request: parent?.request ?? {} };
  try { return await scope.run(store, fn); }
  catch (error) {
    if (store.failure) {
      store.request.failure = store.failure;
      if (typeof error === "object" && error !== null && (error as { reason?: unknown }).reason === "mas_unavailable"
        && (error as { masFailure?: MasFailure }).masFailure === undefined)
        (error as { masFailure?: MasFailure }).masFailure = store.failure;
    }
    throw error;
  }
}
export const masFailureOf = (error: unknown): MasFailure | undefined =>
  typeof error === "object" && error !== null ? (error as { masFailure?: MasFailure }).masFailure : undefined;

/** Time left in the current operation (or the full budget outside one). */
export const masRemainingMs = (): number => {
  const deadline = scope.getStore()?.deadline;
  return deadline === undefined ? Number.POSITIVE_INFINITY : deadline - Date.now();
};
/** True when another attempt can still be worth starting. */
export const masCanRepeat = (): boolean => masRemainingMs() >= MIN_ATTEMPT_MS + 1;
/** The operation is repeating: forget its last failure and use fresh connections from here on. */
export function masBeginRepeat(): void {
  const store = scope.getStore();
  if (store) { store.fresh = true; store.repeated = true; delete store.failure; }
}
export function recordMasFailure(phase: MasPhase, kind: string, attempt: 1 | 2 = 1): void {
  const store = scope.getStore();
  if (store) store.failure = { phase, kind, attempt: attempt === 2 || store.fresh ? 2 : 1 };
}
/** True once this operation has repeated anything: there is no second repeat. */
export const masRepeated = (): boolean => scope.getStore()?.repeated === true;
/** Marks an error with the failure the current operation has recorded, so whoever else receives this error
 * (a caller that joined the shared attempt that threw it) can name the phase too. */
export function tagMasFailure<E>(error: E): E {
  const failure = scope.getStore()?.failure;
  if (failure && typeof error === "object" && error !== null && (error as { masFailure?: MasFailure }).masFailure === undefined)
    (error as { masFailure?: MasFailure }).masFailure = failure;
  return error;
}
/** The reverse: this operation takes on the failure an error from a shared attempt carries. */
export function adoptMasFailure(error: unknown): void {
  const failure = masFailureOf(error);
  if (failure) recordMasFailure(failure.phase, failure.kind, failure.attempt);
}
export const masHasFailure = (): boolean => scope.getStore()?.failure !== undefined;
/** Whether the last recorded failure was a transport failure that the transport already retried. */
export function masTransportRetried(): boolean {
  const kind = scope.getStore()?.failure?.kind;
  return kind === "timeout" || kind === "connect" || kind === "network";
}

const CONNECT_CODES = new Set(["ECONNREFUSED", "ENOTFOUND", "EAI_AGAIN", "EHOSTUNREACH", "ENETUNREACH", "ETIMEDOUT",
  "UND_ERR_CONNECT_TIMEOUT", "EPROTO"]);
/** timeout | connect | network for something a fetch threw. Reads codes only, never messages. */
export function transportKind(error: unknown): string {
  const e = error as { name?: unknown; code?: unknown; cause?: { code?: unknown; name?: unknown } } | null;
  const name = typeof e?.name === "string" ? e.name : "", causeName = typeof e?.cause?.name === "string" ? e.cause.name : "";
  const code = typeof e?.cause?.code === "string" ? e.cause.code : typeof e?.code === "string" ? e.code : "";
  if (name === "TimeoutError" || name === "AbortError" || causeName === "TimeoutError" || causeName === "AbortError" || code === "ABORT_ERR")
    return "timeout";
  if (CONNECT_CODES.has(code) || code.startsWith("ERR_TLS") || code.startsWith("CERT_") || code.startsWith("ERR_SSL")) return "connect";
  return "network";
}
/** The HTTP status something openid-client threw carries, if any. */
export function httpStatusOf(error: unknown): number | undefined {
  const e = error as { status?: unknown; response?: { status?: unknown }; cause?: { status?: unknown } } | null;
  for (const status of [e?.status, e?.response?.status, e?.cause?.status])
    if (typeof status === "number" && Number.isInteger(status) && status >= 100 && status <= 599) return status;
  return undefined;
}
/** The failure kind for something openid-client threw after the transport had no failure to record. */
export const failureKindOf = (error: unknown): string => {
  const status = httpStatusOf(error);
  return status === undefined ? "network" : `http_${status}`;
};

export interface MasTransportOptions {
  /** The connection pool every ordinary call uses: global fetch, looked up at call time. */
  pooled?: MasFetch;
  /** A request on a socket opened for it alone, closed after it. */
  fresh?: MasFetch;
  timings?: MasTimings;
  /** Called when the repeat succeeded after the first attempt failed. Never throws into the caller. */
  recovered?: (failure: MasFailure) => void;
}
export interface MasPhaseFetchOptions {
  /** An idempotent call may repeat once on a fresh connection; a provider write never does. */
  retry: boolean;
  /** Overrides the per-attempt limit (a write keeps its old 5 s). */
  attemptTimeoutMs?: number;
}

export function masTransport(options: MasTransportOptions = {}) {
  const pooled = options.pooled ?? ((input, init) => globalThis.fetch(input, init));
  const fresh = options.fresh ?? freshConnectionFetch;
  const timings = options.timings ?? DEFAULT_MAS_TIMINGS;
  return (phase: MasPhase, phaseOptions: MasPhaseFetchOptions = { retry: true }): MasFetch =>
    async (input, init = {}) => {
      const store = scope.getStore();
      const deadline = store?.deadline ?? Date.now() + timings.operationBudgetMs;
      const attempts = phaseOptions.retry ? 2 : 1;
      let last: unknown, firstKind = "";
      for (let attempt = 1; attempt <= attempts; attempt++) {
        const remaining = deadline - Date.now();
        if (attempt > 1 && remaining < MIN_ATTEMPT_MS) break;
        if (remaining <= 0) { last = new DOMException("The MAS operation budget is spent", "TimeoutError"); break; }
        const limit = Math.min(phaseOptions.attemptTimeoutMs ?? timings.attemptTimeoutMs, remaining);
        const signals = [AbortSignal.timeout(limit), ...(init.signal ? [init.signal] : [])];
        const useFresh = attempt === 2 || store?.fresh === true;
        try {
          const response = await (useFresh ? fresh : pooled)(input, { ...init, signal: AbortSignal.any(signals) });
          if (attempt === 2) {
            if (store) delete store.failure; // the repeat worked: the first attempt's failure is history
            try { options.recovered?.({ phase, kind: firstKind, attempt: 2 }); } catch { /* never changes the outcome */ }
          }
          return response;
        } catch (error) {
          last = error;
          if (init.signal?.aborted) break; // the library's own overall limit, not ours: nothing left to repeat into
          const kind = transportKind(error);
          if (attempt === 1) firstKind = kind;
          recordMasFailure(phase, kind, attempt === 2 ? 2 : 1);
          if (attempt < attempts && timings.retryDelayMs > 0) await new Promise((resolve) => setTimeout(resolve, timings.retryDelayMs));
        }
      }
      if (!scope.getStore()?.failure) recordMasFailure(phase, transportKind(last), attempts === 2 ? 2 : 1);
      throw last;
    };
}

/** A fetch over node:http(s) on a socket that exists for this request only (`agent: false`, `Connection:
 * close`). Used for the retry: a pooled socket that went dead while the function was frozen cannot be
 * reused here, whatever state the pool is in. Covers what the Shell sends to MAS: a method, headers, a
 * string / URLSearchParams / no body, and an abort signal. */
export const freshConnectionFetch: MasFetch = (input, init = {}) => new Promise<Response>((resolve, reject) => {
  let url: URL;
  try { url = new URL(String(input)); } catch (error) { reject(error); return; }
  const transport = url.protocol === "https:" ? https : url.protocol === "http:" ? http : undefined;
  if (!transport) { reject(new TypeError("MAS fetch: unsupported protocol")); return; }
  const headers = new Headers(init.headers);
  headers.set("connection", "close");
  let body: string | undefined;
  if (init.body instanceof URLSearchParams) {
    body = init.body.toString();
    if (!headers.has("content-type")) headers.set("content-type", "application/x-www-form-urlencoded;charset=UTF-8");
  } else if (typeof init.body === "string") body = init.body;
  else if (init.body !== undefined && init.body !== null) { reject(new TypeError("MAS fetch: unsupported body")); return; }
  const request = transport.request(url, {
    method: init.method ?? "GET", agent: false, headers: Object.fromEntries(headers),
    ...(init.signal ? { signal: init.signal } : {}),
  }, (incoming) => {
    const status = incoming.statusCode ?? 0;
    if (init.redirect === "error" && status >= 300 && status < 400) {
      incoming.destroy(); reject(new TypeError("MAS fetch: unexpected redirect")); return;
    }
    const responseHeaders = new Headers();
    for (let i = 0; i + 1 < incoming.rawHeaders.length; i += 2) responseHeaders.append(incoming.rawHeaders[i]!, incoming.rawHeaders[i + 1]!);
    const noBody = status === 101 || status === 204 || status === 205 || status === 304;
    if (noBody) incoming.resume();
    resolve(new Response(noBody ? null : (Readable.toWeb(incoming) as unknown as ReadableStream<Uint8Array>),
      { status, statusText: incoming.statusMessage ?? "", headers: responseHeaders }));
  });
  request.once("error", reject);
  request.end(body);
});
