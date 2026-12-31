import { createHash, randomUUID } from "node:crypto";
import { canonicalJson, MatrixHomePublicationEnqueueSchema, PersonalEnvelopeSchema } from "@atum/protocol";
import { z } from "zod";
import { agentHomePublicationWorker } from "./agent-home-publication-worker.ts";
import { verifyAgentHomeSignature } from "./matrix-agent-home.ts";
import type { MasAuthority, Rpc } from "./matrix-authority.ts";
import { personalSessionExpiry } from "./matrix-device-session.ts";
import {
  PERSONAL_SEND_SQL, PersonalLiveSchema, PersonalLockedSchema, personalMacAdmission, type PersonalReceiver,
} from "./personal-mac-admission.ts";
import { matrixJson } from "./team-space-wave2.ts";

type Fetch = (input: string | URL, init?: RequestInit) => Promise<Response>;
type Reason = "unsupported_host" | "invalid_request" | "unavailable" | "stale_authority" | "conflict"
  | "uncertain" | "no_effect";
/** `published` is a lookup result for verified read-back. Nothing here lets the Mac send. */
export type PersonalPublicationDecision =
  | { outcome: "published"; publishedEvent: string }
  | { outcome: "pending" }
  | { outcome: "refused"; reason: Reason };
export type PersonalPublicationGate = PersonalReceiver & {
  /** Service-role `atum` RPC, as in agent-home-publication-runtime.ts. */
  rpc: Rpc;
  mas: Pick<MasAuthority, "introspect" | "session" | "userStatus">;
  homeserverUrl: string;
  fetch?: Fetch;
  /** atum_private.personal_mac_record(id,'publish',result,evidence) from the trusted reconciler, never service_role. */
  record(requestId: string, result: "completed" | "unknown" | "refused" | "failed_no_effect",
    evidence: { eventId: string; transactionId: string } | null): Promise<void>;
};

const text = z.string().min(1).max(255);
const event = z.string().regex(/^\$[!-~]+$/u).max(1024);
const request = z.strictObject({
  envelope: PersonalEnvelopeSchema,
  publication: MatrixHomePublicationEnqueueSchema,
  payloadBase64: z.string().min(4).max(174_764).regex(/^[A-Za-z0-9+/]*={0,2}$/u),
});
// Megolm content only. The exact key set keeps every plaintext and relation field out.
// The server holds no room key and cannot tell real ciphertext from encoded text.
const megolm = z.strictObject({
  algorithm: z.literal("m.megolm.v1.aes-sha2"), ciphertext: z.string().min(1).regex(/^[A-Za-z0-9+/]+={0,2}$/u),
  session_id: text, sender_key: text.optional(), device_id: text.optional(),
});
const facts = PersonalLockedSchema.extend({
  authority: PersonalLockedSchema.shape.authority.extend({ matrixSession: text }),
  wireSha256: z.string().regex(/^[a-f0-9]{64}$/u).nullable(), publishedEvent: event.nullable(),
});
const status = z.object({
  state: z.enum(["queued", "admitted", "sending", "published", "refused", "uncertain", "partial"]),
  eventId: event.nullable(),
});
type Facts = z.infer<typeof facts>;
const sha = (bytes: string | Buffer) => createHash("sha256").update(bytes).digest("hex");
const refused = (reason: Reason) => ({ outcome: "refused", reason }) as const;
// A renewed lease may advance its expiry. Everything else must stay as first read.
const stable = (row: Facts) => canonicalJson({ ...row, nowPlatform: 0, publish: "", wireSha256: null, publishedEvent: null,
  authority: { ...row.authority, leaseExpiresAtPlatform: 0 } });

// The registered publisher and this invocation's session, checked in SQL before the mint,
// at the lease and immediately before the PUT. Service-role calls, never through PostgREST.
const PUBLISHER_SQL = "select atum_private.personal_mac_publisher($1,$2,$3,$4,$5,$6) as result";
const LEASE_SQL = "select atum_private.personal_mac_publication_lease($1,$2,$3,$4,$5,$6,$7) as result";
const CURRENT_SQL = "select atum_private.personal_mac_publication_current($1,$2,$3,$4,$5,$6) as result";

// One short transaction on the receiver's connection, closed before any network I/O.
async function sql(gate: PersonalPublicationGate, text: string, values: unknown[], commit = false): Promise<any> {
  const client = await gate.connect();
  let discard = false;
  try {
    await client.query("begin");
    await client.query("set local statement_timeout='3s'");
    const result = (await client.query(text, values)).rows[0]?.result;
    if (commit) await client.query("commit");
    return result;
  } finally {
    try { await client.query("rollback"); } catch { discard = true; }
    client.release(discard);
  }
}
// Fresh locked facts. SQL raises for a stopped, expired or rebound turn.
const read = async (gate: PersonalPublicationGate, requestId: string): Promise<Facts> =>
  facts.parse(await sql(gate, PERSONAL_SEND_SQL, [gate.owner, requestId, null, null]));

/**
 * Receiving side of one encrypted personal document. The Mac hands over ciphertext and two
 * signed frames. The existing outbox and publisher worker make the only send, on one
 * transaction ID, after a fresh check of the turn. An unknown outcome is never sent again.
 * The send uses one session minted and verified in this call for the registered publisher.
 * Disabled by default. Require independent denial of direct sends from the executor device.
 */
export async function personalMacPublication(gate: PersonalPublicationGate, raw: unknown): Promise<PersonalPublicationDecision> {
  // SQL fences both paths. Only this targeted path also verifies the live peer at PUT.
  if (gate.enabled !== true || process.env.ATUM_AGENT_HOME_PUBLICATION_ENABLED === "true") return refused("unavailable");
  const parsed = request.safeParse(raw);
  if (!parsed.success) return refused("invalid_request");
  const { envelope, publication, payloadBase64 } = parsed.data;
  const { check } = envelope;
  const id = check.requestId;
  const payload = Buffer.from(payloadBase64, "base64");
  let content: unknown;
  try { content = JSON.parse(payload.toString("utf8")); } catch { return refused("invalid_request"); }
  if (check.phase !== "publish" || publication.meta.signer !== "mac_executor"
    || publication.meta.signerKeyId !== envelope.meta.signerKeyId
    || publication.meta.deviceServiceId !== envelope.meta.deviceServiceId
    || canonicalJson(publication.fence) !== canonicalJson(envelope.fence)
    || sha(payload) !== publication.payloadSha256 || !megolm.safeParse(content).success) return refused("invalid_request");
  try {
    // Deterministic refusals come first so they never consume the one publish claim.
    const before = await read(gate, id);
    const { authority, approval, key, work, file } = before;
    const { placement } = authority;
    if (placement.location.kind !== "mac" || key.status !== "active" || key.keyId !== authority.keyId
      || key.keyId !== publication.meta.signerKeyId || key.deviceServiceId !== publication.meta.deviceServiceId
      || key.deviceServiceId !== placement.location.deviceServiceId
      || publication.meta.issuedAt > before.nowPlatform || publication.meta.expiresAt <= before.nowPlatform
      || !verifyAgentHomeSignature("MatrixPublicationEnqueue", publication, key.publicKey)) return refused("stale_authority");
    if (!work || !file || before.document !== "completed" || check.documentSha256 !== file.documentSha256
      || publication.roomId !== approval.roomId || publication.outboxId !== file.outboxId
      || publication.transactionId !== file.transactionId || file.matrixSession !== approval.matrixSession
      || approval.matrixSession !== authority.matrixSession
      || (before.wireSha256 !== null && before.wireSha256 !== publication.payloadSha256)) return refused("conflict");

    const decision = await personalMacAdmission(gate, envelope, publication.payloadSha256);
    if (decision.outcome === "refused") return decision;
    if (decision.outcome === "lookup" && before.publish === "completed" && before.publishedEvent)
      return { outcome: "published", publishedEvent: before.publishedEvent };
    const publish = decision.outcome === "admit" ? "started" : before.publish;
    const agent = placement.agentPrincipal;
    const { outboxId, transactionId } = publication;
    if (publish === "started") {
      // Idempotent on the recorded outbox ID. A changed frame or payload conflicts in SQL.
      const { meta: { commandId, sequence, issuedAt, expiresAt, nonce }, ...frame } = publication;
      const receipt = await gate.rpc("agent_home_publication_enqueue", {
        p_owner: gate.owner, p_agent: agent, p_input: { ...frame, replay: { commandId, sequence, issuedAt, expiresAt, nonce } },
        p_signer_key_id: key.keyId, p_signature_valid: true, p_event_type: "m.room.encrypted",
        p_payload_base64: payloadBase64, p_part_index: 0, p_part_count: 1,
      });
      if (receipt?.outcome === "refused") {
        await gate.record(id, "refused", null);
        return refused("stale_authority");
      }
    }
    const state = async () => status.parse(await gate.rpc("agent_home_publication_status",
      { p_owner: gate.owner, p_agent: agent, p_outbox: outboxId }));

    // The worker's RPC and fetch callbacks assign these. Keep them wide for the checks below.
    let attempt = "none" as "none" | "lease_lost" | "withheld" | "unminted" | "unknown" | "rejected" | "accepted";
    let claim = undefined as { leaseToken: string; publisherId: string; publisherDeviceId: string } | undefined;
    let binding = undefined as { issuer: string; masUser: string } | undefined;
    let minted = undefined as { id: string; token: string; expiresAt: number } | undefined;
    let published = undefined as string | undefined;
    const outbox = (await state()).state;
    if ((publish === "started" && ["queued", "admitted"].includes(outbox))
      || (["started", "unknown"].includes(publish) && outbox === "sending")) {
      const url = new URL(`/_matrix/client/v3/rooms/${encodeURIComponent(publication.roomId)}/send/m.room.encrypted/${
        encodeURIComponent(transactionId)}`, gate.homeserverUrl).href;
      const current = async () => {
        const now = await read(gate, id);
        const released = await sql(gate, CURRENT_SQL, [outboxId, workerId, claim!.leaseToken, claim!.publisherId,
          claim!.publisherDeviceId, minted!.id], true);
        const proof = PersonalLiveSchema.parse(gate.resolve(id, "publish"));
        return released === true && minted!.expiresAt > Date.now() && gate.enabled === true && gate.peer.current() === true && now.publish === "started"
          && now.wireSha256 === publication.payloadSha256 && stable(now) === stable(before)
          && proof.owner === gate.owner && proof.requestId === id
          && proof.receivingSendFence
          && canonicalJson([proof.approval, proof.work, proof.file]) === canonicalJson([approval, work, file]);
      };
      // The worker's only network effect. One exact PUT, checked against the turn just before it leaves.
      const send: Fetch = async (input, init) => {
        const exact = attempt === "none" && String(input) === url && init?.method === "PUT"
          && typeof init.body === "string" && sha(init.body) === publication.payloadSha256
          && new Headers(init.headers).get("authorization") === `Bearer ${minted?.token}`;
        attempt = "withheld";
        if (!exact || !await current().catch(() => false)) return new Response(null, { status: 403 });
        attempt = "unknown";
        const response = await (gate.fetch ?? fetch)(input, init);
        if (response.status >= 400 && response.status < 500 && response.status !== 408) {
          await response.body?.cancel();
          attempt = "rejected";
          return new Response(null, { status: 403 });
        }
        if (!response.ok) return response;
        const body = await response.text();
        try {
          published = event.parse(JSON.parse(body).event_id);
          attempt = "accepted";
        } catch { /* accepted without a usable event ID stays unknown */ }
        return new Response(body, { status: 200, headers: { "content-type": "application/json" } });
      };
      const workerId = "personal:" + randomUUID();
      // MAS introspection and Synapse must both name the pinned actor and the publisher device.
      const verified = async () => {
        const token = await gate.mas.introspect(minted!.token);
        const device = claim!.publisherDeviceId;
        try {
          minted!.expiresAt = personalSessionExpiry(token, binding!.issuer, binding!.masUser, device, minted!.expiresAt);
        } catch { return false; }
        const who = await matrixJson((gate.fetch ?? fetch) as typeof fetch, new URL(gate.homeserverUrl).origin,
          "/_matrix/client/v3/account/whoami", minted!.token) as { user_id?: unknown; device_id?: unknown; is_guest?: unknown } | null;
        return who?.user_id === approval.agentUserId && who.device_id === device && who.is_guest !== true;
      };
      const mas: PersonalPublicationGate["mas"] = {
        introspect: token => gate.mas.introspect(token),
        userStatus: input => gate.mas.userStatus(input),
        session: async (action, input) => {
          // A session this call did not mint is left for reconciliation: no revoke, no second mint.
          if (action !== "create") {
            if (action !== "revoke" || !minted || input?.sessionId !== minted.id) throw Error("personal_session");
            return gate.mas.session(action, input);
          }
          if (attempt !== "none" || minted || !claim || input?.executorId !== claim.publisherId
            || input.deviceId !== claim.publisherDeviceId || await sql(gate, PUBLISHER_SQL,
              [gate.owner, id, claim.publisherId, claim.publisherDeviceId, workerId, claim.leaseToken], true) !== true) {
            attempt = "withheld";
            throw Error("personal_session");
          }
          // Until its ID is recorded the session may exist unseen in MAS. This turn never mints again.
          attempt = "unminted";
          const provider: any = await gate.mas.session(action, input);
          if (typeof provider?.data?.id !== "string") throw Error("personal_session");
          minted = { id: provider.data.id, token: provider.data.attributes?.access_token,
            expiresAt: Date.parse(provider.data.attributes?.expires_at) };
          return provider;
        },
      };
      const rpc: Rpc = async (name, args, options) => {
        // The worker would retry. Park an unanswered PUT as effect-unknown and close a withheld turn.
        if (name === "agent_home_publication_fail" && ["unknown", "withheld", "unminted"].includes(attempt)) {
          return gate.rpc(name, { ...args, p_disposition: attempt === "unknown" ? "uncertain" : "permanent" }, options);
        }
        if (name === "agent_home_publication_lease") {
          if (!claim || !binding || typeof minted?.token !== "string" || !await verified()) {
            attempt = "withheld";
            await gate.rpc("agent_home_publication_fail", { p_outbox: outboxId, p_worker: workerId, p_lease: args.p_lease,
              p_disposition: "permanent" });
            return { outcome: "refused", reason: "stale_authority" };
          }
          const leased = await sql(gate, LEASE_SQL, [outboxId, workerId, claim.leaseToken, args.p_lease_seconds,
            claim.publisherId, claim.publisherDeviceId, minted.id], true);
          // A successor may already be sending. Only the outbox can settle a lost claim.
          if (leased?.outcome === "refused" && leased.reason === "stale_authority") attempt = "lease_lost";
          return leased;
        }
        const result = await gate.rpc(name, args, options);
        if (name === "agent_home_publication_publisher_binding") binding = result;
        if (name === "agent_home_publication_publisher_session" && result === true && attempt === "unminted") attempt = "none";
        const row = name === "agent_home_publication_claim_one" ? result?.rows?.[0] : undefined;
        if (row?.state !== "sending") {
          claim = row ?? claim;
          return result;
        }
        // An earlier lease on this row lapsed with no recorded outcome. Its PUT may have reached
        // Synapse, so the worker never sees the row again.
        attempt = "unknown";
        await gate.rpc("agent_home_publication_fail",
          { p_outbox: outboxId, p_worker: workerId, p_lease: row.leaseToken, p_disposition: "uncertain" });
        return { rows: [] };
      };
      await agentHomePublicationWorker({
        rpc, mas, homeserverUrl: gate.homeserverUrl, fetch: send, workerId,
        targetOutboxId: outboxId, claimLimit: 1, receiptsSweep: false,
      })().catch(() => undefined);
      if (attempt === "unknown") {
        if (publish === "started") await gate.record(id, "unknown", null);
        return refused("uncertain");
      }
      if (attempt === "withheld" || attempt === "unminted" || attempt === "rejected") {
        // A stale claimant cannot settle a successor's outbox. Refusal must
        // have committed under this lease before it can close the receipt.
        if ((await state()).state !== "refused") return { outcome: "pending" };
        await gate.record(id, attempt === "rejected" ? "failed_no_effect" : "refused", null);
        return refused(attempt === "withheld" ? "stale_authority" : "no_effect");
      }
    }
    if (publish === "refused" || publish === "failed_no_effect") return refused("no_effect");
    if (!published) {
      const now = await state();
      if (now.state === "published" && now.eventId) published = now.eventId;
      else if (publish === "unknown" || now.state === "uncertain") {
        if (publish === "started") await gate.record(id, "unknown", null);
        return refused("uncertain");
      } else if (now.state === "refused" || now.state === "partial") {
        if (publish === "started") await gate.record(id, "refused", null);
        return refused(attempt === "lease_lost" ? "stale_authority" : "no_effect");
      } else return { outcome: "pending" };
    }
    if (publish !== "completed") await gate.record(id, "completed", { eventId: published, transactionId });
    return { outcome: "published", publishedEvent: published };
  } catch {
    // Includes a lost acknowledgement. The next call looks the outcome up.
    return refused("unavailable");
  }
}
