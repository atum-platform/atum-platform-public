import {
  AgentHomeMacExecutorKeySchema, AgentHomePlacementRecordSchema, canonicalJson,
  decidePersonalAdmission, LedgerStateSchema, PERSONAL_ADMISSION_PROFILE,
  PersonalAdmissionFactsSchema, PersonalDecisionSchema, PersonalEnvelopeSchema, PersonalHostSchema,
  WorkRunIdSchema, WorkThreadIdSchema,
} from "@atum/protocol";
import { z } from "zod";
import { verifyAgentHomeSignature } from "./matrix-agent-home.ts";
import { personalLaunchFingerprint, probePersonalWork, type PersonalWorkConnection } from "./personal-work-host.ts";

const id = PersonalHostSchema.shape.environmentId;
const digest = z.string().regex(/^[a-f0-9]{64}$/u);
const positive = z.int().positive();
const opaque = z.string().min(1).max(255);
const approval = z.strictObject({
  source: z.literal("encrypted_owner_dm"), ownerUserId: opaque, agentUserId: opaque,
  roomId: opaque, eventId: opaque, senderDevice: opaque, audienceRevision: positive, inputDigest: digest,
  deviceServiceId: id, host: PersonalHostSchema, accountEpoch: positive, connectionId: id,
  provider: z.literal("approved_personal_unattended"), isolated: z.literal(true),
  providerBindingSha256: digest, selection: z.strictObject({
    provider: z.literal("atum-work"), plan: opaque, model: opaque, effort: opaque.optional(), deviceServiceId: id.optional(),
  }),
  workPrincipal: opaque, launchFingerprint: digest, matrixSession: opaque, expiresAt: positive,
});
const work = z.strictObject({
  principal: opaque, fingerprint: digest, threadId: WorkThreadIdSchema, runId: WorkRunIdSchema, documentSha256: digest,
});
const file = z.strictObject({
  documentId: id, documentSha256: digest, outboxId: opaque, payloadSha256: digest,
  matrixSession: opaque, transactionId: opaque,
});
export const PersonalLockedSchema = z.strictObject({
  authority: z.object({
    placement: AgentHomePlacementRecordSchema, executorTerm: positive, leaseId: id, leaseExpiresAtPlatform: positive,
    keyId: opaque, enrollmentEpoch: positive,
  }),
  approval, key: AgentHomeMacExecutorKeySchema, nowPlatform: positive,
  grant: z.strictObject({ grantId: id, documentId: id, workspaceId: id, issuedAt: positive, expiresAt: positive }),
  launch: LedgerStateSchema, document: LedgerStateSchema, publish: LedgerStateSchema,
  work: work.nullable(), file: file.nullable(),
});

type Decision = z.infer<typeof PersonalDecisionSchema>;
type Client = {
  query(sql: string, values?: unknown[]): Promise<{ rows: Record<string, unknown>[] }>;
  release(discard?: boolean): void;
};
export type PersonalReceiver = {
  enabled?: boolean;
  owner: string; // Authenticated server principal. Never use fence.ownerUserId.
  peer: PersonalWorkConnection;
  connect(): Promise<Client>;
  // Local read of the authenticated connection, never a URL from the Mac.
  // Re-prove possession, current process, exclusive selection, source/readers,
  // exact O8 grant and isolation. For effects re-read the original durable receipts.
  resolve(requestId: string, phase: "launch" | "document" | "publish"): unknown;
};
export const PersonalLiveSchema = z.strictObject({
  owner: id, requestId: id, approval, stopped: z.literal(false), authenticated: z.literal(true),
  work: work.nullable(), file: file.nullable(), receivingSendFence: z.boolean(),
});
const unavailable = { outcome: "refused", reason: "unavailable" } as const;
const stale = { outcome: "refused", reason: "stale_authority" } as const;
const PERSONAL_CHECK_SQL = "select atum_private.personal_mac_check($1,$2,$3) as result";
export const PERSONAL_SEND_SQL = "select atum_private.personal_mac_start_send($1,$2,$3,$4) as result";

/** Receiver-internal only. A fresh command can look up an ambiguous phase.
 * Never expose an admit response as a transferable authorization. */
export async function personalMacAdmission(receiver: PersonalReceiver, raw: unknown, wireDigest?: string): Promise<Decision> {
  if (receiver.enabled !== true) return unavailable;
  const parsed = PersonalEnvelopeSchema.safeParse(raw);
  if (!parsed.success) return decidePersonalAdmission(raw, null);
  const input = parsed.data;
  const { check, meta } = input;
  let client: Client | undefined;
  let committed = false;
  try {
    const connection = receiver.peer;
    const peer = await probePersonalWork(connection);
    if (!peer || canonicalJson(peer.host) !== canonicalJson(input.host)) return stale;
    const current = () => receiver.peer === connection && peer.current();
    client = await receiver.connect();
    await client.query("begin");
    await client.query("set local statement_timeout='3s'");
    const args = [receiver.owner, check.requestId];
    const row = PersonalLockedSchema.parse((await client.query(PERSONAL_CHECK_SQL, [...args, null])).rows[0]?.result);
    const { authority: a, key, grant, work, file, nowPlatform } = row;
    const { placement: p } = a;
    if (key.status !== "active" || key.deviceServiceId !== meta.deviceServiceId || key.keyId !== a.keyId
      || !verifyAgentHomeSignature("PersonalAdmissionV1", input, key.publicKey)) return stale;
    // After waiting for database locks, recheck the actual authenticated peer.
    // No network I/O inside the transaction. Reject a disconnect before COMMIT.
    const readLive = () => PersonalLiveSchema.parse(receiver.resolve(check.requestId, check.phase));
    const proof = readLive();
    if (!current() || proof.owner !== receiver.owner || proof.requestId !== check.requestId
      || proof.approval.connectionId !== peer.connectionId || proof.approval.workPrincipal !== peer.workPrincipal
      || proof.approval.launchFingerprint !== personalLaunchFingerprint(peer.host, peer.connectionId,
        check.inputDigest, proof.approval.providerBindingSha256)
      || (check.phase === "publish" && !proof.receivingSendFence)
      || canonicalJson(proof.approval) !== canonicalJson(row.approval)
      || (check.phase !== "launch" && canonicalJson(proof.work) !== canonicalJson(work))
      || (check.phase === "publish" && canonicalJson(proof.file) !== canonicalJson(file))) return stale;

    const binding = (v: typeof proof.approval) => ({
      ...grant, host: v.host, ownerUserId: v.ownerUserId, recipient: v.ownerUserId, agentPrincipal: p.agentPrincipal,
      homeId: p.homeId, homeEpoch: p.homeEpoch, selectedGeneration: p.selectedGeneration, executorTerm: a.executorTerm,
      targetDeviceServiceId: v.deviceServiceId, enrollmentEpoch: a.enrollmentEpoch, accountEpoch: v.accountEpoch,
      connectionId: v.connectionId, roomId: v.roomId, eventId: v.eventId, audienceRevision: v.audienceRevision,
      providerBindingSha256: v.providerBindingSha256,
    });
    const facts = PersonalAdmissionFactsSchema.parse({
      profile: PERSONAL_ADMISSION_PROFILE, enabled: true, placement: p,
      trusted: {
        ownerUserId: p.ownerUserId, agentPrincipal: p.agentPrincipal, homeId: p.homeId, homeEpoch: p.homeEpoch,
        executorTerm: a.executorTerm, leaseId: a.leaseId, leaseExpiresAtPlatform: a.leaseExpiresAtPlatform,
        operation: { kind: "invocation", id: proof.requestId }, placement: p.location,
        pinnedSignerKeyId: key.keyId, signatureValid: true, nowPlatform,
      },
      current: binding(proof.approval), enrollment: "active", lease: "active", grant: "active",
      source: proof.approval.source, provider: proof.approval.provider, isolated: proof.approval.isolated, stopped: proof.stopped,
      receipt: {
        bound: binding(row.approval), requestId: proof.requestId, inputDigest: row.approval.inputDigest, launch: row.launch,
        approved: work && { threadId: work.threadId, runId: work.runId, documentSha256: work.documentSha256,
          document: row.document, publish: row.publish },
      },
    });
    const decision = decidePersonalAdmission(input, facts);
    if (decision.outcome === "refused") return decision;
    const claimed = wireDigest === undefined
      ? await client.query(PERSONAL_CHECK_SQL, [...args, input])
      : await client.query(PERSONAL_SEND_SQL, [...args, input, wireDigest]);
    const result = PersonalDecisionSchema.parse(claimed.rows[0]?.result);
    if (decision.outcome !== result.outcome || receiver.enabled !== true
      || canonicalJson(readLive()) !== canonicalJson(proof) || !current()) return stale;
    await client.query("commit");
    committed = true;
    // A disconnect during COMMIT requires receipt lookup on the original host.
    return current() && receiver.enabled === true ? result : unavailable;
  } catch {
    // A lost COMMIT acknowledgement is ambiguous. Never retry inside this call.
    return unavailable;
  } finally {
    if (client && !committed) {
      try { await client.query("rollback"); } catch { client.release(true); client = undefined; }
    }
    client?.release();
  }
}
