import "server-only";

import { createHash } from "node:crypto";
import { lookup } from "node:dns/promises";
import { Agent as HttpsAgent, request as httpsRequest } from "node:https";
import { connect as tlsConnect } from "node:tls";
import { appIntakeDomainProofPath } from "@atum-platform/app-protocol";
import { privateAddress } from "../provider-http.ts";

/**
 * One GET against a developer's accepted origin (plan §2.13). The rules:
 * - the target is `new URL(path, origin)` and its origin must equal the accepted origin;
 * - HTTPS only, no credentials in the URL;
 * - the name is resolved once and every answer must be public; the request then connects to
 *   that resolved address with the hostname as SNI and Host, so a second resolution can never
 *   move it (DNS rebinding);
 * - certificate and hostname verification stay on;
 * - one deadline covers connect, headers and body;
 * - the body is streamed and cut at `maxBytes`;
 * - redirects are never followed: any 3xx is a failure.
 *
 * `lookupImpl`, `isAllowedAddress` and `ca` exist for tests (a loopback TLS fixture); production
 * callers pass none of them.
 */
export interface GuardedFetchOptions {
  timeoutMilliseconds?: number;
  maxBytes?: number;
  lookupImpl?: (hostname: string) => Promise<Array<{ address: string; family?: number }>>;
  isAllowedAddress?: (address: string) => boolean;
  ca?: string;
}

export type GuardedFetchFailure =
  | "target_denied" | "address_denied" | "redirect" | "too_large" | "timeout" | "network";

export class GuardedFetchError extends Error {
  readonly reason: GuardedFetchFailure;
  constructor(reason: GuardedFetchFailure) { super(`guarded_fetch_${reason}`); this.reason = reason; }
}

export interface GuardedFetchResult { status: number; body: Buffer }

const DEFAULT_TIMEOUT = 10_000;
const DEFAULT_MAX_BYTES = 1_048_576;

async function systemLookup(hostname: string) {
  return lookup(hostname, { all: true, verbatim: true });
}

export function guardedTarget(acceptedOrigin: string, path: string): URL {
  let origin: URL;
  let target: URL;
  try {
    origin = new URL(acceptedOrigin);
    target = new URL(path, origin);
  } catch {
    throw new GuardedFetchError("target_denied");
  }
  if (origin.protocol !== "https:" || origin.origin !== acceptedOrigin || target.origin !== origin.origin
    || target.username || target.password || target.hash) {
    throw new GuardedFetchError("target_denied");
  }
  return target;
}

export async function guardedGet(acceptedOrigin: string, path: string, options: GuardedFetchOptions = {}): Promise<GuardedFetchResult> {
  const target = guardedTarget(acceptedOrigin, path);
  const timeout = options.timeoutMilliseconds ?? DEFAULT_TIMEOUT;
  const maxBytes = options.maxBytes ?? DEFAULT_MAX_BYTES;
  const allowed = options.isAllowedAddress ?? ((address: string) => !privateAddress(address));
  const hostname = target.hostname.startsWith("[") ? target.hostname.slice(1, -1) : target.hostname;

  let timer: ReturnType<typeof setTimeout> | undefined;
  const deadline = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new GuardedFetchError("timeout")), timeout);
  });
  let request: ReturnType<typeof httpsRequest> | undefined;
  let agent: HttpsAgent | undefined;
  try {
    const addresses = await Promise.race([(options.lookupImpl ?? systemLookup)(hostname), deadline])
      .catch((error: unknown) => { throw error instanceof GuardedFetchError ? error : new GuardedFetchError("network"); });
    if (addresses.length === 0 || addresses.some(({ address }) => !allowed(address))) {
      throw new GuardedFetchError("address_denied");
    }
    const pinned = addresses[0]!.address;
    const pinnedAgent = new HttpsAgent({ keepAlive: false });
    agent = pinnedAgent;
    pinnedAgent.createConnection = () => tlsConnect({
      host: pinned,
      port: target.port ? Number(target.port) : 443,
      servername: hostname,
      rejectUnauthorized: true,
      ...(options.ca ? { ca: options.ca } : {}),
    });
    const exchange = new Promise<GuardedFetchResult>((resolve, reject) => {
      request = httpsRequest({
        protocol: "https:",
        hostname,
        port: target.port || undefined,
        path: `${target.pathname}${target.search}`,
        method: "GET",
        headers: { host: target.host, accept: "*/*", "user-agent": "atum-app-intake/1" },
        agent: pinnedAgent,
      }, (incoming) => {
        const status = incoming.statusCode ?? 0;
        if (status >= 300 && status < 400) {
          incoming.destroy();
          reject(new GuardedFetchError("redirect"));
          return;
        }
        const declared = Number(incoming.headers["content-length"]);
        if (Number.isFinite(declared) && declared > maxBytes) {
          incoming.destroy();
          reject(new GuardedFetchError("too_large"));
          return;
        }
        const chunks: Buffer[] = [];
        let total = 0;
        incoming.on("data", (chunk: Buffer) => {
          total += chunk.byteLength;
          if (total > maxBytes) {
            incoming.destroy();
            reject(new GuardedFetchError("too_large"));
            return;
          }
          chunks.push(chunk);
        });
        incoming.once("end", () => resolve({ status, body: Buffer.concat(chunks) }));
        incoming.once("close", () => {
          if (!incoming.complete) reject(new GuardedFetchError("network"));
        });
        incoming.once("error", () => reject(new GuardedFetchError("network")));
      });
      request.once("error", (error) => reject(error instanceof GuardedFetchError ? error : new GuardedFetchError("network")));
      request.end();
    });
    return await Promise.race([exchange, deadline]);
  } finally {
    clearTimeout(timer);
    request?.destroy();
    agent?.destroy();
  }
}

/** The 64 KiB cut and the 256-byte proof body (§2.12, §2.13). */
export const DOMAIN_PROOF_FETCH_MAX_BYTES = 65_536;
export const DOMAIN_PROOF_BODY_MAX_BYTES = 256;

/**
 * Fetches the proof path for a submission and returns the SHA-256 (hex) of the body when the
 * answer is a direct 200 with at most 256 bytes; any other outcome is `null`, which the
 * database counts as a mismatched attempt. The database compares the digest with the stored
 * token digest in constant time, so the clear token never needs to be kept.
 */
export async function fetchDomainProofDigest(
  acceptedOrigin: string,
  submissionId: string,
  options: GuardedFetchOptions = {},
): Promise<{ digest: string | null; failure: GuardedFetchFailure | "status" | "body" | null }> {
  try {
    const result = await guardedGet(acceptedOrigin, appIntakeDomainProofPath(submissionId), {
      ...options,
      maxBytes: DOMAIN_PROOF_FETCH_MAX_BYTES,
    });
    if (result.status !== 200) return { digest: null, failure: "status" };
    if (result.body.byteLength === 0 || result.body.byteLength > DOMAIN_PROOF_BODY_MAX_BYTES) {
      return { digest: null, failure: "body" };
    }
    return { digest: createHash("sha256").update(result.body).digest("hex"), failure: null };
  } catch (error) {
    return { digest: null, failure: error instanceof GuardedFetchError ? error.reason : "network" };
  }
}
