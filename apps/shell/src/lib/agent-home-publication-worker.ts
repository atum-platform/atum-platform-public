import "server-only";

import { createHash } from "node:crypto";
import { z } from "zod";
import type { MasAuthority, Rpc } from "./matrix-authority.ts";

const uuid = z.string().uuid();
const claimRowSchema = z.object({
  outboxId: uuid,
  ownerPrincipal: uuid,
  agentPrincipal: uuid,
  homeEpoch: z.number().int().positive(),
  placementRevision: z.number().int().positive(),
  transactionId: z.string().min(1).max(255),
  leaseToken: uuid,
  publisherId: uuid,
  publisherDeviceId: z.string().min(1).max(255).regex(/^[!-~]+$/u),
  attempt: z.number().int().positive(),
  state: z.enum(["admitted", "sending"]),
}).strict();
const claimsSchema = z.object({ rows: z.array(claimRowSchema).max(32) }).strict();

const sendingSchema = z.object({
  outcome: z.literal("sending"),
  outboxId: uuid,
  ownerPrincipal: uuid,
  agentPrincipal: uuid,
  homeEpoch: z.number().int().positive(),
  placementRevision: z.number().int().positive(),
  roomId: z.string().min(2).max(1024).regex(/^![!-~]+$/u),
  transactionId: z.string().min(1).max(255),
  payloadSha256: z.string().regex(/^[a-f0-9]{64}$/u),
  eventType: z.enum(["m.room.message", "m.room.encrypted"]),
  payloadBase64: z.string().min(1),
  publisherId: uuid,
  publisherDeviceId: z.string().min(1).max(255).regex(/^[!-~]+$/u),
  leaseToken: uuid,
}).strict();
const refusedSchema = z.object({
  outcome: z.literal("refused"),
  reason: z.enum(["stale_authority", "move_in_progress", "matrix_error"]),
}).strict();
const leaseResultSchema = z.union([sendingSchema, refusedSchema]);

type ClaimRow = z.infer<typeof claimRowSchema>;
type SendingRow = z.infer<typeof sendingSchema>;
type Fetch = (input: string | URL, init?: RequestInit) => Promise<Response>;

class PublicationFailure extends Error {
  constructor(readonly disposition: "retry" | "permanent" | "uncertain") {
    super("agent_home_publication_failed");
  }
}

export interface AgentHomePublicationWorkerOptions {
  rpc: Rpc;
  mas: Pick<MasAuthority, "session" | "userStatus">;
  homeserverUrl: string;
  workerId: string;
  fetch?: Fetch;
  claimLimit?: number;
  leaseSeconds?: number;
  /** Inline enqueue path: claim only this durable row. Cron omits it and sweeps normally. */
  targetOutboxId?: string;
  /** Sweep-only recovery never applies receipts for ordinary rows while the general flag is off. */
  receiptsSweep?: boolean;
}

export interface AgentHomePublicationSweepResult {
  claimed: number;
  published: number;
  refused: number;
  retryScheduled: number;
  completionPending: number;
  receiptsCompleted: number;
  sessionRevocationPending: number;
}

function object(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

const publisherBindingSchema = z.object({
  issuer: z.string().min(1),
  masUser: z.string().regex(/^[A-Za-z0-9]{1,64}$/u),
  agentPrincipal: uuid,
  publisherId: uuid,
  deviceId: z.string().min(1).max(255).regex(/^[!-~]+$/u),
  sessionId: z.string().regex(/^[A-Za-z0-9]{1,255}$/u).nullable(),
}).strict();

function sessionBinding(value: unknown, row: ClaimRow) {
  const binding = publisherBindingSchema.safeParse(value);
  if (!binding.success || binding.data.agentPrincipal !== row.agentPrincipal
    || binding.data.publisherId !== row.publisherId || binding.data.deviceId !== row.publisherDeviceId) {
    throw new PublicationFailure("retry");
  }
  return binding.data;
}

interface PublisherSession {
  token: string;
  sessionId: string;
  deviceId: string;
}

async function revokePublisherSession(options: AgentHomePublicationWorkerOptions, row: ClaimRow,
  sessionId: string): Promise<boolean> {
  try {
    await options.mas.session("revoke", { sessionId });
    return await options.rpc("agent_home_publication_publisher_session_clear", {
      p_owner: row.ownerPrincipal,
      p_agent: row.agentPrincipal,
      p_publisher: row.publisherId,
      p_session: sessionId,
    }) === true;
  } catch {
    return false;
  }
}

async function openPublisherSession(options: AgentHomePublicationWorkerOptions, row: ClaimRow): Promise<PublisherSession> {
  const binding = sessionBinding(await options.rpc("agent_home_publication_publisher_binding", {
    p_owner: row.ownerPrincipal,
    p_agent: row.agentPrincipal,
    p_publisher: row.publisherId,
  }), row);
  if (binding.sessionId && !await revokePublisherSession(options, row, binding.sessionId)) {
    throw new PublicationFailure("retry");
  }
  const status = await options.mas.userStatus({ issuer: binding.issuer, masUser: binding.masUser });
  if (status !== "active") {
    await options.rpc("matrix_suspend_mas_participant", {
      p_owner: row.ownerPrincipal,
      p_agent: row.agentPrincipal,
      p_issuer: binding.issuer,
      p_mas_user: binding.masUser,
    });
    throw new PublicationFailure("permanent");
  }
  let provider: unknown;
  try {
    provider = await options.mas.session("create", {
      masUser: binding.masUser,
      deviceId: binding.deviceId,
      executorId: binding.publisherId,
      kind: "agent_home_publisher",
    });
  } catch {
    throw new PublicationFailure("retry");
  }
  const sessionId = object(provider) && object(provider.data) ? provider.data.id : undefined;
  const attributes = object(provider) && object(provider.data) && object(provider.data.attributes)
    ? provider.data.attributes : undefined;
  const accessToken = attributes?.access_token;
  const expiresAt = Date.parse(String(attributes?.expires_at ?? ""));
  if (typeof sessionId !== "string" || !/^[A-Za-z0-9]{1,255}$/u.test(sessionId)
    || typeof accessToken !== "string" || accessToken.length < 1 || accessToken.length > 8192
    || /[\r\n\0]/u.test(accessToken) || !Number.isFinite(expiresAt) || expiresAt <= Date.now()
    || expiresAt > Date.now() + 3_605_000) {
    if (typeof sessionId === "string" && /^[A-Za-z0-9]{1,255}$/u.test(sessionId)) {
      await options.mas.session("revoke", { sessionId }).catch(() => undefined);
    }
    throw new PublicationFailure("retry");
  }
  const recorded = await options.rpc("agent_home_publication_publisher_session", {
    p_owner: row.ownerPrincipal,
    p_agent: row.agentPrincipal,
    p_publisher: row.publisherId,
    p_session: sessionId,
  }).catch(() => false);
  if (recorded !== true) {
    await options.mas.session("revoke", { sessionId }).catch(() => undefined);
    throw new PublicationFailure("retry");
  }
  return { token: accessToken, sessionId, deviceId: binding.deviceId };
}

/*
 * MAS personal-session create binds the credential to binding.deviceId in its Matrix scope.
 * PostgreSQL pins that value once per agent, so each sweep gets a fresh credential without
 * changing the device-scoped transaction-id dedupe namespace.
 */
function assertSessionDevice(session: PublisherSession, row: ClaimRow): PublisherSession {
  if (session.deviceId !== row.publisherDeviceId) throw new PublicationFailure("permanent");
  return session;
}

function matrixEndpoint(homeserverUrl: string, row: SendingRow): URL {
  const base = new URL(homeserverUrl);
  if (base.protocol !== "https:" || base.username || base.password || base.search || base.hash
    || !["", "/"].includes(base.pathname)) throw new PublicationFailure("permanent");
  return new URL(`/_matrix/client/v3/rooms/${encodeURIComponent(row.roomId)}/send/${encodeURIComponent(row.eventType)}/${encodeURIComponent(row.transactionId)}`, base);
}

async function sendMatrix(options: AgentHomePublicationWorkerOptions, row: SendingRow, token: string): Promise<string> {
  const payload = Buffer.from(row.payloadBase64.replace(/\s/gu, ""), "base64");
  if (payload.byteLength < 2 || payload.byteLength > 131_072
    || createHash("sha256").update(payload).digest("hex") !== row.payloadSha256) {
    throw new PublicationFailure("permanent");
  }
  try {
    const parsed = JSON.parse(payload.toString("utf8"));
    if (!object(parsed)) throw new Error("payload_shape");
  } catch {
    throw new PublicationFailure("permanent");
  }
  let response: Response;
  try {
    response = await (options.fetch ?? globalThis.fetch)(matrixEndpoint(options.homeserverUrl, row), {
      method: "PUT",
      headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
      body: payload.toString("utf8"),
      signal: AbortSignal.timeout(10_000),
    });
  } catch {
    throw new PublicationFailure("retry");
  }
  if (!response.ok) {
    throw new PublicationFailure(response.status === 401 || response.status === 408
      || response.status === 429 || response.status >= 500 ? "retry" : "permanent");
  }
  let result: unknown;
  try { result = await response.json(); } catch { throw new PublicationFailure("retry"); }
  const eventId = object(result) ? result.event_id : undefined;
  if (typeof eventId !== "string" || !/^\$[!-~]+$/u.test(eventId) || eventId.length > 1024) {
    throw new PublicationFailure("retry");
  }
  return eventId;
}

export function agentHomePublicationWorker(options: AgentHomePublicationWorkerOptions) {
  // Three sequential 10 s Matrix attempts plus concurrent bounded per-agent MAS setup/cleanup stay
  // inside the cron route's 60 s ceiling, including one retained-session cleanup. A killed
  // invocation safely resumes by lease + txnId.
  const limit = options.claimLimit ?? 3;
  const leaseSeconds = options.leaseSeconds ?? 45;
  return async (): Promise<AgentHomePublicationSweepResult> => {
    const claimed = claimsSchema.parse(await options.rpc(
      options.targetOutboxId ? "agent_home_publication_claim_one" : "agent_home_publication_claim",
      options.targetOutboxId
        ? { p_outbox: options.targetOutboxId, p_worker: options.workerId, p_lease_seconds: leaseSeconds }
        : { p_worker: options.workerId, p_limit: limit, p_lease_seconds: leaseSeconds },
    )).rows;
    const result: AgentHomePublicationSweepResult = {
      claimed: claimed.length, published: 0, refused: 0, retryScheduled: 0, completionPending: 0,
      receiptsCompleted: 0, sessionRevocationPending: 0,
    };
    const sessions = new Map<string, { row: ClaimRow; pending: Promise<PublisherSession> }>();
    for (const claim of claimed) {
      const sessionKey = `${claim.ownerPrincipal}:${claim.agentPrincipal}:${claim.publisherId}`;
      if (!sessions.has(sessionKey)) {
        sessions.set(sessionKey, { row: claim, pending: openPublisherSession(options, claim) });
      }
    }
    await Promise.allSettled([...sessions.values()].map(({ pending }) => pending));
    const claimsBySession = new Map<string, ClaimRow[]>();
    for (const claim of claimed) {
      const sessionKey = `${claim.ownerPrincipal}:${claim.agentPrincipal}:${claim.publisherId}`;
      const bucket = claimsBySession.get(sessionKey);
      if (bucket) bucket.push(claim);
      else claimsBySession.set(sessionKey, [claim]);
    }
    const processClaim = async (sessionKey: string, claim: ClaimRow) => {
      let token: string;
      try {
        const entry = sessions.get(sessionKey)!;
        token = assertSessionDevice(await entry.pending, claim).token;
      } catch (error) {
        const disposition = error instanceof PublicationFailure ? error.disposition : "retry";
        await options.rpc("agent_home_publication_fail", {
          p_outbox: claim.outboxId, p_worker: options.workerId, p_lease: claim.leaseToken, p_disposition: disposition,
        }).catch(() => undefined);
        if (disposition === "permanent") result.refused += 1; else result.retryScheduled += 1;
        return;
      }

      let leased: z.infer<typeof leaseResultSchema>;
      try {
        leased = leaseResultSchema.parse(await options.rpc("agent_home_publication_lease", {
          p_outbox: claim.outboxId,
          p_worker: options.workerId,
          p_lease: claim.leaseToken,
          p_lease_seconds: leaseSeconds,
        }));
      } catch {
        result.retryScheduled += 1;
        return;
      }
      if (leased.outcome === "refused") {
        result.refused += 1;
        return;
      }
      if (leased.publisherId !== claim.publisherId || leased.publisherDeviceId !== claim.publisherDeviceId) {
        await options.rpc("agent_home_publication_fail", {
          p_outbox: claim.outboxId, p_worker: options.workerId, p_lease: claim.leaseToken, p_disposition: "permanent",
        }).catch(() => undefined);
        result.refused += 1;
        return;
      }
      let eventId: string;
      try {
        eventId = await sendMatrix(options, leased, token);
      } catch (error) {
        const disposition = error instanceof PublicationFailure ? error.disposition : "retry";
        await options.rpc("agent_home_publication_fail", {
          p_outbox: claim.outboxId, p_worker: options.workerId, p_lease: claim.leaseToken, p_disposition: disposition,
        }).catch(() => undefined);
        if (disposition === "permanent") result.refused += 1; else result.retryScheduled += 1;
        return;
      }
      try {
        await options.rpc("agent_home_publication_complete", {
          p_outbox: claim.outboxId,
          p_worker: options.workerId,
          p_lease: claim.leaseToken,
          p_event_id: eventId,
        });
        result.published += 1;
      } catch {
        // The Matrix PUT may already have committed. Leave `sending` leased; an expiry retry uses
        // the identical Matrix txnId and learns the same event before completing the receipt.
        result.completionPending += 1;
      }
    };
    // Preserve exact FIFO order within each publisher session while running distinct publishers in bounded parallel waves.
    const sessionEntries = [...claimsBySession.entries()];
    for (let i = 0; i < sessionEntries.length; i += 4) {
      await Promise.all(sessionEntries.slice(i, i + 4).map(async ([sessionKey, group]) => {
        for (const claim of group) {
          await processClaim(sessionKey, claim);
        }
      }));
    }
    await Promise.all([...sessions.values()].map(async ({ row, pending }) => {
      try {
        const session = await pending;
        if (!await revokePublisherSession(options, row, session.sessionId)) {
          result.sessionRevocationPending += 1;
        }
      } catch {
        // Session creation failures already scheduled every affected row. No known session exists.
      }
    }));
    if (options.receiptsSweep !== false) {
      const receipts = z.object({ completed: z.number().int().min(0).max(64) }).strict().parse(
        await options.rpc("agent_home_publication_receipts_sweep", { p_limit: 64 }),
      );
      result.receiptsCompleted = receipts.completed;
    }
    return result;
  };
}
