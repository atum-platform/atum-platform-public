import { createHash } from "node:crypto";
import { connect, constants, type ClientHttp2Session, type ClientHttp2Stream } from "node:http2";

// The two calls below use the CS3 protobuf wire contract vendored in OpenCloud
// v7.2.5. Keep this private worker adapter separate from the public bearer path.
export interface OpenCloudPrivateConfig {
  gatewayUrl: string;
  serviceAccountId: string;
  serviceAccountSecret: string;
  machineAuthKey: string;
}

export type ServiceAccountConfig = Pick<OpenCloudPrivateConfig, "gatewayUrl" | "serviceAccountId" | "serviceAccountSecret">;

export class OpenCloudPrivateError extends Error {
  readonly code: string;
  constructor(code: string) { super(code); this.code = code; }
}

export type Fields = Map<number, number | Buffer | Buffer[]>;
const invalid = () => new OpenCloudPrivateError("cs3_invalid_response");

const DEFAULT_RPC_TIMEOUT_MS = 10_000;
const DEFAULT_POOL_IDLE_TTL_MS = 60_000;
const MAX_POOLED_SESSIONS = 32;
const SERVICE_TOKEN_MAX_TTL_MS = 5 * 60_000;
const SERVICE_TOKEN_MAX_ENTRIES = 64;
const CS3_CODE_UNAUTHENTICATED = 9;
const GRPC_STATUS_UNAUTHENTICATED = "16";
const IDEMPOTENT_METHODS = new Set<Cs3Method>(["Authenticate", "Stat", "ListContainer", "InitiateFileDownload"]);

interface PooledSession {
  key: string;
  session: ClientHttp2Session;
  activeStreams: number;
  draining: boolean;
  goawayReceived: boolean;
  connected: boolean;
  idleTimer: ReturnType<typeof setTimeout> | null;
}

class StreamRetryError extends Error {
  readonly transportError: OpenCloudPrivateError;
  readonly beforeSend: boolean;
  constructor(transportError: OpenCloudPrivateError, beforeSend: boolean) {
    super(transportError.code);
    this.transportError = transportError;
    this.beforeSend = beforeSend;
  }
}

const sessionPool = new Map<string, PooledSession>();
const serviceTokenCache = new Map<string, { gatewayOrigin: string; token: string; until: number }>();
const serviceTokenInFlight = new Map<string, { origin: string; promise: Promise<string>; rejected: Set<string> }>();
let poolIdleTtlMs = DEFAULT_POOL_IDLE_TTL_MS;
let rpcTimeoutMs = DEFAULT_RPC_TIMEOUT_MS;

function gatewayKey(gatewayUrl: string): string {
  try { return new URL(gatewayUrl).origin; } catch { return gatewayUrl; }
}

function serviceTokenKey(config: ServiceAccountConfig): string {
  const secretDigest = createHash("sha256").update(config.serviceAccountSecret).digest("hex");
  return `${gatewayKey(config.gatewayUrl)}\0${config.serviceAccountId}\0${secretDigest}`;
}

function clearIdleTimer(entry: PooledSession): void {
  if (entry.idleTimer !== null) {
    clearTimeout(entry.idleTimer);
    entry.idleTimer = null;
  }
}

function closeSession(entry: PooledSession): void {
  if (entry.session.destroyed) return;
  if (entry.goawayReceived) {
    if (!entry.session.closed) entry.session.close();
    entry.session.destroy();
    return;
  }
  if (!entry.session.closed) entry.session.close();
}

function evictSession(entry: PooledSession, closeNow = false): void {
  entry.draining = true;
  if (sessionPool.get(entry.key) === entry) sessionPool.delete(entry.key);
  clearIdleTimer(entry);
  if (closeNow || entry.activeStreams === 0) closeSession(entry);
}

function acquireSession(gatewayUrl: string): { entry: PooledSession; reused: boolean } {
  const key = gatewayKey(gatewayUrl);
  const existing = sessionPool.get(key);
  if (existing && !existing.draining && !existing.session.closed && !existing.session.destroyed) {
    sessionPool.delete(key);
    sessionPool.set(key, existing);
    clearIdleTimer(existing);
    return { entry: existing, reused: true };
  }
  if (existing) evictSession(existing);

  while (sessionPool.size >= MAX_POOLED_SESSIONS) {
    let victim: PooledSession | undefined;
    for (const candidate of sessionPool.values()) {
      if (candidate.activeStreams === 0) { victim = candidate; break; }
    }
    if (!victim) throw new OpenCloudPrivateError("cs3_transport");
    evictSession(victim);
  }

  const session = connect(gatewayUrl);
  session.setMaxListeners(0);
  const entry: PooledSession = {
    key,
    session,
    activeStreams: 0,
    draining: false,
    goawayReceived: false,
    connected: false,
    idleTimer: null,
  };
  session.on("connect", () => { entry.connected = true; });
  session.on("goaway", () => { entry.goawayReceived = true; evictSession(entry); });
  session.on("error", () => {
    entry.draining = true;
    if (sessionPool.get(key) === entry) sessionPool.delete(key);
    clearIdleTimer(entry);
  });
  session.on("close", () => {
    entry.draining = true;
    if (sessionPool.get(key) === entry) sessionPool.delete(key);
    clearIdleTimer(entry);
  });
  sessionPool.set(key, entry);
  return { entry, reused: false };
}

function releaseStream(entry: PooledSession): void {
  entry.activeStreams = Math.max(0, entry.activeStreams - 1);
  if (entry.activeStreams > 0) return;
  if (entry.draining || sessionPool.get(entry.key) !== entry) {
    clearIdleTimer(entry);
    closeSession(entry);
    return;
  }
  entry.session.unref();
  clearIdleTimer(entry);
  entry.idleTimer = setTimeout(() => {
    entry.idleTimer = null;
    if (entry.activeStreams === 0) evictSession(entry, true);
  }, poolIdleTtlMs);
  entry.idleTimer.unref();
}

function invalidateServiceAccountTokenByValue(gatewayOrigin: string, token: string): void {
  for (const [key, entry] of serviceTokenCache) {
    if (entry.gatewayOrigin === gatewayOrigin && entry.token === token) {
      serviceTokenCache.delete(key);
      serviceTokenInFlight.delete(key);
    }
  }
  // The rejected entry may already have expired while a refresh started.
  for (const flight of serviceTokenInFlight.values()) {
    if (flight.origin === gatewayOrigin) flight.rejected.add(token);
  }
}

/** Evict a cached CS3 service-account token immediately (e.g. on HTTP 401 or CS3 UNAUTHENTICATED). */
export function invalidateServiceAccountToken(config: ServiceAccountConfig, expectedToken?: string): void {
  const key = serviceTokenKey(config);
  const existing = serviceTokenCache.get(key);
  if (existing && expectedToken !== undefined && existing.token !== expectedToken) return;
  serviceTokenCache.delete(key);
  if (expectedToken === undefined) serviceTokenInFlight.delete(key);
  else serviceTokenInFlight.get(key)?.rejected.add(expectedToken);
}

/** Gracefully close all pooled HTTP/2 CS3 sessions and clear cached service-account tokens. */
export async function closeOpenCloudPrivatePool(): Promise<void> {
  const entries = [...sessionPool.values()];
  sessionPool.clear();
  serviceTokenCache.clear();
  serviceTokenInFlight.clear();
  await Promise.all(entries.map(entry => new Promise<void>(resolve => {
    entry.draining = true;
    clearIdleTimer(entry);
    if (entry.session.closed || entry.session.destroyed) { resolve(); return; }
    let done = false;
    const finish = () => {
      if (done) return;
      done = true;
      clearTimeout(fallback);
      resolve();
    };
    const fallback = setTimeout(() => {
      if (!entry.session.destroyed) entry.session.destroy();
      finish();
    }, 2_000);
    fallback.unref();
    entry.session.once("close", finish);
    try { entry.session.close(finish); } catch {
      if (!entry.session.destroyed) entry.session.destroy();
      finish();
    }
  })));
}

/** Test hook for adjusting idle TTL / RPC timeout without waiting for production defaults. */
export function configureOpenCloudPrivatePoolForTests(options: { idleTtlMs?: number; rpcTimeoutMs?: number } = {}): void {
  poolIdleTtlMs = options.idleTtlMs ?? DEFAULT_POOL_IDLE_TTL_MS;
  rpcTimeoutMs = options.rpcTimeoutMs ?? DEFAULT_RPC_TIMEOUT_MS;
}

function serviceTokenExpiryMs(token: string, now: number): number | null {
  const parts = token.split(".");
  if (parts.length !== 3 || !parts[0] || !parts[1] || !parts[2]) return null;
  try {
    const header = JSON.parse(Buffer.from(parts[0], "base64url").toString("utf8"));
    if (typeof header?.alg !== "string" || !header.alg || header.alg === "none") return null;
    const parsed = JSON.parse(Buffer.from(parts[1], "base64url").toString("utf8")) as { exp?: unknown };
    if (typeof parsed.exp !== "number" || !Number.isFinite(parsed.exp)) return null;
    const expMs = parsed.exp * 1000;
    if (expMs <= now) return null;
    const remaining = expMs - now;
    const skew = Math.min(30_000, Math.floor(remaining / 10));
    const bounded = Math.min(expMs - skew, now + SERVICE_TOKEN_MAX_TTL_MS);
    return bounded > now ? bounded : null;
  } catch {
    return null;
  }
}

function varint(value: number): Buffer {
  const bytes: number[] = [];
  do { bytes.push((value & 127) | (value > 127 ? 128 : 0)); value >>>= 7; } while (value);
  return Buffer.from(bytes);
}

export function stringField(id: number, value: string | Buffer): Buffer {
  const bytes = Buffer.isBuffer(value) ? value : Buffer.from(value);
  return Buffer.concat([varint((id << 3) | 2), varint(bytes.length), bytes]);
}

export function fields(bytes: Buffer): Fields {
  let position = 0;
  // A varint up to 64 bits (a container's size is uint64); exact to 2^53, which bounds every
  // size, status and length this adapter reads.
  const read = () => {
    let value = 0, multiplier = 1, count = 0, byte: number;
    do {
      if (position >= bytes.length || count >= 10) throw invalid();
      byte = bytes[position++]!; value += (byte & 127) * multiplier; multiplier *= 128; count++;
    } while (byte & 128);
    return value;
  };
  const result: Fields = new Map();
  while (position < bytes.length) {
    const tag = read(), wire = tag % 8, id = Math.floor(tag / 8);
    if (!id) throw invalid();
    if (wire === 0) { result.set(id, read()); continue; }
    if (wire === 1 || wire === 5) {
      position += wire === 1 ? 8 : 4;
      if (position > bytes.length) throw invalid();
      continue;
    }
    if (wire !== 2) throw invalid();
    const length = read();
    if (position + length > bytes.length) throw invalid();
    const value = bytes.subarray(position, position + length);
    const repeated = result.get(-id) as Buffer[] | undefined;
    if (repeated) repeated.push(value); else result.set(-id, [value]);
    result.set(id, value); position += length;
  }
  return result;
}

export function nested(result: Fields, id: number): Fields {
  const value = result.get(id);
  if (!Buffer.isBuffer(value)) throw invalid();
  return fields(value);
}

export function text(result: Fields, id: number): string {
  const value = result.get(id);
  if (!Buffer.isBuffer(value)) throw invalid();
  return value.toString("utf8");
}

export type Cs3Method = "Authenticate" | "CreateHome" | "Stat" | "InitiateFileDownload" | "InitiateFileUpload" | "ListContainer" | "CreateContainer" | "Move" | "Delete";

async function runStream(
  entry: PooledSession,
  method: Cs3Method,
  payload: Buffer,
  token: string | undefined,
  maxBytes: number,
): Promise<Fields> {
  clearIdleTimer(entry);
  entry.session.ref();
  entry.activeStreams += 1;
  let released = false;
  const release = () => {
    if (released) return;
    released = true;
    releaseStream(entry);
  };

  let request: ClientHttp2Stream;
  try {
    request = entry.session.request({
      ":method": "POST",
      ":path": `/cs3.gateway.v1beta1.GatewayAPI/${method}`,
      "content-type": "application/grpc",
      te: "trailers",
      ...(token ? { "x-access-token": token } : {}),
    });
  } catch {
    evictSession(entry);
    release();
    throw new StreamRetryError(new OpenCloudPrivateError("cs3_transport"), true);
  }

  return await new Promise<Fields>((resolve, reject) => {
    let settled = false;
    let timedOut = false;
    let responseReceived = false;
    const chunks: Buffer[] = [];
    let size = 0;
    let status: string | undefined;

    const cleanup = () => {
      clearTimeout(deadline);
      entry.session.off("error", onSessionFail);
      entry.session.off("close", onSessionFail);
      release();
    };
    const finishResolve = (value: Fields) => {
      if (settled) return;
      settled = true;
      cleanup();
      resolve(value);
    };
    const finishReject = (error: Error) => {
      if (settled) return;
      settled = true;
      cleanup();
      reject(error);
    };
    const failTransport = (allowRetry: boolean) => {
      if (settled) return;
      const err = new OpenCloudPrivateError("cs3_transport");
      if (!allowRetry || timedOut) {
        finishReject(err);
        return;
      }
      // Once request() returned, even REFUSED_STREAM can follow sent headers.
      finishReject(new StreamRetryError(err, false));
    };
    const onSessionFail = () => {
      evictSession(entry);
      failTransport(true);
    };
    const onTimeout = () => {
      timedOut = true;
      request.destroy(new Error("timeout"));
      if (!entry.connected) {
        evictSession(entry);
        if (!entry.session.destroyed) entry.session.destroy(new Error("timeout"));
      }
      failTransport(false);
    };

    const deadline = setTimeout(onTimeout, rpcTimeoutMs);
    deadline.unref();
    entry.session.on("error", onSessionFail);
    entry.session.on("close", onSessionFail);
    request.setTimeout(rpcTimeoutMs, onTimeout);
    request.on("response", headers => {
      responseReceived = true;
      if (headers[":status"] !== 200) {
        if (headers[":status"] === 401 && token) invalidateServiceAccountTokenByValue(entry.key, token);
        request.destroy();
        finishReject(new OpenCloudPrivateError("cs3_rejected"));
        return;
      }
      if (headers["grpc-status"] !== undefined) status = String(headers["grpc-status"]);
    });
    request.on("trailers", headers => {
      if (headers["grpc-status"] !== undefined) status = String(headers["grpc-status"]);
    });
    request.on("error", () => {
      if (entry.session.closed || entry.session.destroyed) evictSession(entry);
      failTransport(true);
    });
    request.on("close", () => {
      if (!settled) {
        if (entry.session.closed || entry.session.destroyed) evictSession(entry);
        failTransport(true);
      }
    });
    request.on("data", (chunk: Buffer) => {
      size += chunk.length;
      if (size > maxBytes) {
        request.destroy();
        finishReject(invalid());
        return;
      }
      chunks.push(chunk);
    });
    request.on("end", () => {
      if (settled) return;
      // An RST_STREAM / aborted stream emits "end" without response headers before "close";
      // defer to "close" so rstCode (e.g. NGHTTP2_REFUSED_STREAM) is observed accurately.
      if (!responseReceived || request.aborted || request.destroyed || request.rstCode !== constants.NGHTTP2_NO_ERROR) return;
      try {
        const bytes = Buffer.concat(chunks);
        if (status !== "0") {
          if (status === GRPC_STATUS_UNAUTHENTICATED && token) {
            invalidateServiceAccountTokenByValue(entry.key, token);
          }
          throw new OpenCloudPrivateError("cs3_rejected");
        }
        if (bytes.length < 5 || bytes[0] !== 0 || bytes.readUInt32BE(1) !== bytes.length - 5) throw invalid();
        const parsed = fields(bytes.subarray(5));
        if (token) {
          const statusField = parsed.get(1);
          if (Buffer.isBuffer(statusField)) {
            try {
              if (fields(statusField).get(1) === CS3_CODE_UNAUTHENTICATED) {
                invalidateServiceAccountTokenByValue(entry.key, token);
              }
            } catch { /* Malformed status handled by caller. */ }
          }
        }
        finishResolve(parsed);
      } catch (error) {
        finishReject(error instanceof Error ? error : invalid());
      }
    });
    const frame = Buffer.alloc(5);
    frame.writeUInt32BE(payload.length, 1);
    request.end(Buffer.concat([frame, payload]));
  });
}

/** One unary CS3 call over a pooled HTTP/2 session. `maxBytes` bounds the response (a workspace listing needs more than 64 KiB). */
export async function rpc(config: Pick<OpenCloudPrivateConfig, "gatewayUrl">, method: Cs3Method, payload: Buffer, token?: string, maxBytes = 65536): Promise<Fields> {
  const first = acquireSession(config.gatewayUrl);
  try {
    return await runStream(first.entry, method, payload, token, maxBytes);
  } catch (error) {
    if (first.reused && error instanceof StreamRetryError && (error.beforeSend || IDEMPOTENT_METHODS.has(method))) {
      evictSession(first.entry);
      const second = acquireSession(config.gatewayUrl);
      try {
        return await runStream(second.entry, method, payload, token, maxBytes);
      } catch (retryError) {
        throw retryError instanceof StreamRetryError ? retryError.transportError : retryError;
      }
    }
    throw error instanceof StreamRetryError ? error.transportError : error;
  }
}

export async function authenticate(config: Pick<OpenCloudPrivateConfig, "gatewayUrl">, type: "serviceaccounts" | "machine", identity: string, secret: string): Promise<{ token: string; user: Fields }> {
  const result = await rpc(config, "Authenticate", Buffer.concat([stringField(2, type), stringField(3, identity), stringField(4, secret)]));
  if (nested(result, 1).get(1) !== 1) throw new OpenCloudPrivateError("cs3_auth_rejected");
  const token = text(result, 3);
  if (!token || /[\s\0]/.test(token)) throw invalid();
  return { token, user: nested(result, 4) };
}

export async function graphServiceToken(config: ServiceAccountConfig): Promise<string> {
  const key = serviceTokenKey(config);
  const now = Date.now();
  const cached = serviceTokenCache.get(key);
  if (cached) {
    if (cached.until > now) {
      serviceTokenCache.delete(key);
      serviceTokenCache.set(key, cached);
      return cached.token;
    }
    serviceTokenCache.delete(key);
  }
  const existing = serviceTokenInFlight.get(key);
  if (existing) return existing.promise;

  const rejected = new Set<string>();
  const pending: Promise<string> = authenticate(config, "serviceaccounts", config.serviceAccountId, config.serviceAccountSecret).then(result => {
    if (serviceTokenInFlight.get(key)?.promise !== pending || rejected.has(result.token)) throw new OpenCloudPrivateError("cs3_auth_rejected");
    const id = nested(result.user, 1);
    if (text(id, 2) !== config.serviceAccountId || id.get(3) !== 3) throw new OpenCloudPrivateError("cs3_identity_mismatch");
    const storeNow = Date.now();
    const until = serviceTokenExpiryMs(result.token, storeNow);
    if (until !== null) {
      serviceTokenCache.delete(key);
      while (serviceTokenCache.size >= SERVICE_TOKEN_MAX_ENTRIES) {
        serviceTokenCache.delete(serviceTokenCache.keys().next().value!);
      }
      serviceTokenCache.set(key, { gatewayOrigin: gatewayKey(config.gatewayUrl), token: result.token, until });
    }
    return result.token;
  }).finally(() => {
    if (serviceTokenInFlight.get(key)?.promise === pending) serviceTokenInFlight.delete(key);
  });
  serviceTokenInFlight.set(key, { origin: gatewayKey(config.gatewayUrl), promise: pending, rejected });
  return pending;
}

/** Authenticate one already-reconciled primary user for provider effects that require a human creator. */
export async function machineUserToken(config: OpenCloudPrivateConfig, userId: string): Promise<string> {
  const result = await authenticate(config, "machine", `userid:${userId}`, config.machineAuthKey);
  const id = nested(result.user, 1);
  if (text(id, 2) !== userId || id.get(3) !== 1) throw new OpenCloudPrivateError("cs3_identity_mismatch");
  return result.token;
}

/** Authenticate the exact reconciled user, then invoke upstream's idempotent home creation. */
export async function ensurePersonalHome(config: OpenCloudPrivateConfig, userId: string, username: string): Promise<void> {
  const result = await authenticate(config, "machine", `userid:${userId}`, config.machineAuthKey);
  if (text(nested(result.user, 1), 2) !== userId || text(result.user, 2) !== username)
    throw new OpenCloudPrivateError("cs3_identity_mismatch");
  const home = await rpc(config, "CreateHome", Buffer.alloc(0), result.token);
  if (![1, 7].includes(Number(nested(home, 1).get(1)))) throw new OpenCloudPrivateError("cs3_home_rejected");
}
