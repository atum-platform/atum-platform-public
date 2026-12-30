import "server-only";

import { createHash } from "node:crypto";
import { lookup } from "node:dns/promises";
import { Agent as HttpsAgent, request as httpsRequest } from "node:https";
import { isIP } from "node:net";
import { Readable } from "node:stream";
import { connect as tlsConnect } from "node:tls";

import { LifecycleEnvelopeV2WireSchema, LifecycleEnvelopeWireSchema } from "@atum/protocol";
import { ATUM_PROTOCOL_VERSION } from "@atum/protocol/adapter";

import {
  createLifecycleDeliveryCredentials,
  resolveOutboundAppLifecycleCredential,
  type CredentialEnv,
  type LifecycleCredentialCache,
  type LifecycleSsmReader,
} from "@/lib/app-credentials";
import { HttpBodyTooLargeError, readBoundedText } from "./http-body.ts";

type ServiceClient = {
  schema(name: string): {
    rpc(name: string, args: Record<string, unknown>): PromiseLike<{
      data: unknown;
      error: { message?: string } | null;
    }>;
  };
};

type LookupResult = { address: string; family?: number };
type DeliveryDependencies = {
  fetchImpl?: typeof fetch | undefined;
  lookupImpl?: ((hostname: string) => Promise<LookupResult[]>) | undefined;
  credentialEnv?: CredentialEnv | undefined;
  ssmReader?: LifecycleSsmReader | undefined;
  ssmEnvironment?: string | undefined;
  credentialCache?: LifecycleCredentialCache | undefined;
  oidcToken?: string | undefined;
  ssmFetchImpl?: typeof fetch | undefined;
};

type DeliveryLease = {
  outbox_id: string;
  lease_token: string;
  delivery_url: string;
  app_slug: string;
  credential_id: string;
  credential_secret_hash: string;
  wire: ReturnType<typeof LifecycleEnvelopeWireSchema.parse>
    | ReturnType<typeof LifecycleEnvelopeV2WireSchema.parse>;
};

export type LifecycleDeliveryResult =
  | { state: "idle" }
  | { state: "delivered"; eventId: string; outcome: "applied" | "replayed" }
  | { state: "retry_scheduled" | "dead_lettered"; eventId: string; errorCode: string };

function record(value: unknown): Record<string, unknown> | null {
  return value && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : null;
}

function parseLease(value: unknown): DeliveryLease | null {
  const row = record(value);
  if (!row || typeof row.outbox_id !== "string" || typeof row.lease_token !== "string"
    || typeof row.delivery_url !== "string" || typeof row.app_slug !== "string"
    || typeof row.credential_id !== "string" || typeof row.credential_secret_hash !== "string"
    || !/^[0-9a-f]{64}$/u.test(row.credential_secret_hash)) return null;
  const wire = LifecycleEnvelopeWireSchema.safeParse(row.wire);
  if (wire.success) return { ...row, wire: wire.data } as DeliveryLease;
  const wireV2 = LifecycleEnvelopeV2WireSchema.safeParse(row.wire);
  if (!wireV2.success) return null;
  return { ...row, wire: wireV2.data } as DeliveryLease;
}

function privateAddress(address: string): boolean {
  if (isIP(address) === 4) {
    const [a = 0, b = 0] = address.split(".").map(Number);
    return a === 0 || a === 10 || a === 127 || (a === 169 && b === 254)
      || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168)
      || (a === 100 && b >= 64 && b <= 127) || (a === 192 && b === 0)
      || (a === 198 && b >= 18 && b <= 19) || a >= 224;
  }
  const normalized = address.toLowerCase();
  return normalized === "::" || normalized === "::1" || normalized.includes(".")
    || normalized.startsWith("fc") || normalized.startsWith("fd")
    || normalized.startsWith("fe") || normalized.startsWith("ff")
    || normalized.startsWith("64:ff9b::");
}

async function safeEndpoint(
  raw: string,
  lookupImpl: (hostname: string) => Promise<LookupResult[]>,
): Promise<{ endpoint: URL; address: LookupResult }> {
  const endpoint = new URL(raw);
  if (endpoint.protocol !== "https:" || endpoint.username || endpoint.password
    || endpoint.search || endpoint.hash) throw new Error("lifecycle_endpoint_denied");
  const addresses = await lookupImpl(endpoint.hostname);
  if (addresses.length === 0 || addresses.some(({ address }) => privateAddress(address))) {
    throw new Error("lifecycle_endpoint_denied");
  }
  return { endpoint, address: addresses[0]! };
}

/**
 * Connect TLS to the address we just classified while retaining the original
 * hostname for SNI, certificate verification, and Host. A check-then-fetch
 * using global fetch would perform a second DNS lookup and reopen rebinding.
 */
export async function pinnedPost(
  endpoint: URL,
  address: LookupResult,
  headers: Record<string, string>,
  body: string,
  options: { ca?: string; timeoutMilliseconds?: number } = {},
): Promise<Response> {
  return new Promise((resolve, reject) => {
    const timeoutMilliseconds = options.timeoutMilliseconds ?? 8_000;
    const agent = new HttpsAgent({ keepAlive: false });
    agent.createConnection = () => tlsConnect({
      host: address.address,
      port: endpoint.port ? Number(endpoint.port) : 443,
      servername: endpoint.hostname,
      rejectUnauthorized: true,
      ca: options.ca,
    });
    const deadline = setTimeout(() => {
      request.destroy(new Error("lifecycle_delivery_timeout"));
    }, timeoutMilliseconds);
    const request = httpsRequest(endpoint, {
      method: "POST",
      headers,
      agent,
    }, (incoming) => {
      const responseHeaders = new Headers();
      for (const [name, value] of Object.entries(incoming.headers)) {
        if (Array.isArray(value)) value.forEach((entry) => responseHeaders.append(name, entry));
        else if (value !== undefined) responseHeaders.set(name, value);
      }
      incoming.once("end", () => {
        clearTimeout(deadline);
        agent.destroy();
      });
      resolve(new Response(Readable.toWeb(incoming) as ReadableStream<Uint8Array>, {
        status: incoming.statusCode ?? 500,
        headers: responseHeaders,
      }));
    });
    request.once("error", (error) => {
      clearTimeout(deadline);
      agent.destroy();
      reject(error);
    });
    request.end(body);
  });
}

async function boundedResponseText(response: Response, maximumBytes = 16_384): Promise<string> {
  try {
    return await readBoundedText(response, maximumBytes, {
      checkContentLength: "numeric",
      fatalUtf8: true,
    });
  } catch (error) {
    if (error instanceof HttpBodyTooLargeError) throw new Error("lifecycle_receipt_too_large");
    throw error;
  }
}

async function rpc(client: ServiceClient, name: string, args: Record<string, unknown>) {
  return client.schema("atum").rpc(name, args);
}

async function settleFailure(
  client: ServiceClient,
  lease: DeliveryLease,
  errorCode: string,
  retryAfterSeconds: number,
  consumesAttempt = true,
): Promise<LifecycleDeliveryResult> {
  const result = await rpc(client, "settle_app_lifecycle_delivery", {
    target_outbox_id: lease.outbox_id,
    target_lease_token: lease.lease_token,
    delivered: false,
    response_http_status: null,
    response_event_id: null,
    response_digest: null,
    failure_error_code: errorCode,
    retry_after_seconds: retryAfterSeconds,
    failure_consumes_attempt: consumesAttempt,
  });
  if (result.error || (result.data !== "retry_scheduled" && result.data !== "dead_lettered")) {
    throw new Error("lifecycle_settlement_failed");
  }
  return { state: result.data, eventId: lease.wire.event_id, errorCode };
}

/** Claims and delivers at most one event. No endpoint row means no work. */
export async function deliverNextAppLifecycleEvent(
  client: ServiceClient,
  dependencies: DeliveryDependencies = {},
): Promise<LifecycleDeliveryResult> {
  const claimed = await rpc(client, "claim_app_lifecycle_delivery", { lease_seconds: 60 });
  if (claimed.error) throw new Error("lifecycle_claim_failed");
  if (claimed.data === null) return { state: "idle" };
  const lease = parseLease(claimed.data);
  if (!lease) throw new Error("invalid_lifecycle_delivery_lease");

  const resolvedCredential = await resolveOutboundAppLifecycleCredential({
    appId: lease.app_slug,
    credentialId: lease.credential_id,
    expectedSecretHash: lease.credential_secret_hash,
    env: dependencies.credentialEnv,
    ssmReader: dependencies.ssmReader,
    ssmEnvironment: dependencies.ssmEnvironment,
    credentialCache: dependencies.credentialCache,
    oidcToken: dependencies.oidcToken,
    ssmFetchImpl: dependencies.ssmFetchImpl,
  });
  const credential = resolvedCredential?.token;
  if (!credential) {
    return settleFailure(client, lease, "credential_unavailable", 300, false);
  }

  let destination: { endpoint: URL; address: LookupResult };
  try {
    destination = await safeEndpoint(lease.delivery_url, dependencies.lookupImpl
      ?? (async (hostname) => lookup(hostname, { all: true, verbatim: true })));
  } catch {
    return settleFailure(client, lease, "endpoint_denied", 300, false);
  }

  let response: Response;
  const headers = {
    authorization: `Bearer ${credential}`,
    "content-type": "application/json",
    "atum-protocol-version": ATUM_PROTOCOL_VERSION,
    "idempotency-key": lease.wire.event_id,
  };
  const body = JSON.stringify(lease.wire);
  try {
    response = dependencies.fetchImpl
      ? await dependencies.fetchImpl(destination.endpoint, {
          method: "POST", headers, body, cache: "no-store", redirect: "error",
          signal: AbortSignal.timeout(8_000),
        })
      : await pinnedPost(destination.endpoint, destination.address, headers, body);
  } catch {
    return settleFailure(client, lease, "receiver_unavailable", 30);
  }
  if (!response.ok) {
    return settleFailure(client, lease,
      response.status >= 500 ? "receiver_unavailable" : "receiver_rejected",
      response.status >= 500 ? 30 : 300);
  }

  let responseText: string;
  let receipt: Record<string, unknown> | null;
  try {
    responseText = await boundedResponseText(response);
    receipt = record(JSON.parse(responseText));
  } catch {
    return settleFailure(client, lease, "invalid_receipt", 300);
  }
  const keys = receipt ? Object.keys(receipt).sort() : [];
  if (!receipt || keys.join(",") !== "event_id,outcome"
    || receipt.event_id !== lease.wire.event_id
    || (receipt.outcome !== "applied" && receipt.outcome !== "replayed")) {
    return settleFailure(client, lease, "invalid_receipt", 300);
  }

  const settled = await rpc(client, "settle_app_lifecycle_delivery", {
    target_outbox_id: lease.outbox_id,
    target_lease_token: lease.lease_token,
    delivered: true,
    response_http_status: response.status,
    response_event_id: receipt.event_id,
    response_digest: createHash("sha256").update(responseText).digest("hex"),
    failure_error_code: null,
    retry_after_seconds: 30,
    failure_consumes_attempt: true,
  });
  if (settled.error || settled.data !== "delivered") throw new Error("lifecycle_settlement_failed");
  return { state: "delivered", eventId: lease.wire.event_id, outcome: receipt.outcome };
}

type DeliverSoonOptions = {
  intervalMilliseconds?: number;
  budgetMilliseconds?: number;
  maxDeliveries?: number;
  sleep?: (milliseconds: number) => Promise<void>;
  now?: () => number;
};

type ClaimedLifecycleDeliveryResult = Exclude<LifecycleDeliveryResult, { state: "idle" }>;

/**
 * Delivers the event a link confirm or withdrawal just queued instead of leaving it
 * to the app-lifecycle cron. Only signed rows can be claimed and the separate signer
 * signs new rows about once a second, so an idle claim means "not signed yet" and is
 * tried again until the budget runs out. Claims take the oldest due event across all
 * apps and members, so a delivered event may belong to someone else: after a delivery
 * it keeps claiming, up to `maxDeliveries` (the cron's three per sweep). A scheduled
 * retry or a dead letter means the receiver is failing, so it stops there and leaves
 * retries to the cron instead of spending other rows' attempts. Returns the claimed
 * (non-idle) results in order.
 */
export async function deliverAppLifecycleSoon(
  deliverNext: () => Promise<LifecycleDeliveryResult>,
  options: DeliverSoonOptions = {},
): Promise<ClaimedLifecycleDeliveryResult[]> {
  const interval = options.intervalMilliseconds ?? 400;
  const maxDeliveries = options.maxDeliveries ?? 3;
  const now = options.now ?? Date.now;
  const sleep = options.sleep
    ?? ((milliseconds: number) => new Promise<void>((resolve) => setTimeout(resolve, milliseconds)));
  const deadline = now() + (options.budgetMilliseconds ?? 5_000);
  const results: ClaimedLifecycleDeliveryResult[] = [];
  for (;;) {
    const result = await deliverNext();
    if (result.state !== "idle") results.push(result);
    if (result.state === "retry_scheduled" || result.state === "dead_lettered") return results;
    if (result.state === "delivered") {
      // Another due row may be claimable right away, so claim again without waiting.
      if (results.length >= maxDeliveries || now() >= deadline) return results;
      continue;
    }
    if (now() + interval > deadline) return results;
    await sleep(interval);
  }
}

type AfterResponseDependencies<Client extends ServiceClient> = {
  /** `next/server` `after()` in production. */
  after: (task: () => Promise<void>) => void;
  createClient: () => Client | null;
  deliver?: (client: Client) => Promise<ClaimedLifecycleDeliveryResult[]>;
};

/** Fixed lifecycle error codes carry no identifiers, so only those are logged. */
function lifecycleErrorCode(error: unknown): string {
  const message = error instanceof Error ? error.message : "";
  return /^(?:invalid_)?lifecycle_[a-z_]{1,48}$/u.test(message) ? message : "unexpected";
}

/**
 * Returns a scheduler that only registers post-response work and returns at once.
 * The registered task delivers with `deliverAppLifecycleSoon` and catches every
 * failure, including a throwing client factory, so nothing escapes `after()`.
 */
export function lifecycleDeliveryAfterResponse<Client extends ServiceClient>(
  dependencies: AfterResponseDependencies<Client>,
): () => void {
  const deliver = dependencies.deliver
    ?? (async (client: Client) => {
      // Read the request token lazily inside the route's after() context so
      // importing this module in non-Next / jsdom test environments does not
      // trigger Next.js's AsyncLocalStorage invariant at module load time.
      let oidcToken: string | undefined;
      if (process.env.ATUM_LIFECYCLE_SSM_ENV) {
        const { headers } = await import("next/headers");
        oidcToken = (await headers()).get("x-vercel-oidc-token") ?? undefined;
      }
      const credentials = createLifecycleDeliveryCredentials(oidcToken);
      try {
        return await deliverAppLifecycleSoon(() => deliverNextAppLifecycleEvent(client, credentials));
      } finally {
        credentials.credentialCache.clear();
      }
    });
  return () => dependencies.after(async () => {
    try {
      const client = dependencies.createClient();
      if (!client) return;
      const results = await deliver(client);
      console.info("app lifecycle immediate delivery", {
        delivered: results.filter(({ state }) => state === "delivered").length,
        retried: results.filter(({ state }) => state === "retry_scheduled").length,
        deadLettered: results.filter(({ state }) => state === "dead_lettered").length,
      });
    } catch (error) {
      console.error("app lifecycle immediate delivery failed", { code: lifecycleErrorCode(error) });
    }
  });
}
