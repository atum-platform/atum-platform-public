import { createHash, randomUUID } from "node:crypto";
import { z } from "zod";
import {
  WORK_DESKTOP_PEER_LIMITS, WorkDesktopPeersRead11Schema, WorkDesktopPeerRequestSchema, WorkDesktopPeerEntrySchema,
  WorkDesktopPeerHostSetResponseSchema, WorkDesktopPeerHostClearResponseSchema,
  WorkDesktopPeerAssertionMintResponseSchema, WorkDesktopPeersReadResponseSchema,
  WORK_DESKTOP_PEER_11_REFUSAL_STATUS, WORK_DESKTOP_PEER_PROOF_MAX_TTL_SECONDS, WorkDesktopPeerBindingSchema,
  WorkDesktopPeerCheckResponseSchema, WorkDesktopPeerRequest11Schema, workDesktopPeerProofBytes,
  companyWorkCanonicalJson, type WorkDesktopPeer11RefusalCode, type WorkDesktopPeerCheckRequest, type WorkDesktopPeerRequest11,
} from "@atum/protocol";
import { workDesktopPeerAssertionSigner } from "./atum-work-desktop-peer-assertion.ts";
import { provenDeviceIdentity, signedBodyMatches } from "./device-identity-proof.ts";
import type { Rpc } from "./matrix-authority.ts";

export class DesktopPeerError extends Error {
  readonly status: number;
  constructor(code: WorkDesktopPeer11RefusalCode) {
    super(code);
    this.status = WORK_DESKTOP_PEER_11_REFUSAL_STATUS[code];
  }
}

/** Whether the phone session behind a mobile binding still stands. A throw is an outage, never a removal. */
export type MobilePeerSessionCheck = (owner: string, session: unknown) => Promise<"active" | "revoked" | "capability_off">;

const refusal = z.strictObject({ error: z.enum([
  "caller_denied", "company_host_restricted", "invalid", "target_same_device", "bad_proof", "proof_replayed",
]) });
const checkRefusal = z.strictObject({ error: z.enum([
  "binding_revoked", "company_host_restricted", "target_unavailable", "caller_denied", "bad_proof",
]) });
const host = WorkDesktopPeerHostSetResponseSchema.omit({ ok: true, deviceServiceId: true });
const entry = WorkDesktopPeerEntrySchema.shape;
const snapshot = z.strictObject({
  ownerPrincipal: entry.deviceServiceId, callerId: entry.deviceServiceId, callerEpoch: entry.enrollmentEpoch,
  peers: z.array(z.strictObject({
    deviceServiceId: entry.deviceServiceId, displayName: entry.displayName, enrollmentEpoch: entry.enrollmentEpoch,
    livenessState: entry.livenessState, lastSeenAt: entry.lastSeenAt,
    companyRestricted: z.boolean(), host: host.nullable(),
  })),
});

type Peer = z.infer<typeof snapshot>["peers"][number];

function currentHost(peer: Peer, now: number) {
  const h = peer.host;
  return !peer.companyRestricted && h && h.enrollmentEpoch === peer.enrollmentEpoch && h.expiresAtMs > now ? h : null;
}

function unavailable(): never {
  throw new DesktopPeerError("desktop_peer_policy_unavailable");
}

/** Proves the Mac named in a 1.1 request signed this exact body, now, with its enrolled key. Returns that key's id. */
async function provenKeyId(rpc: Rpc, owner: string, request: WorkDesktopPeerRequest11, now: number): Promise<string> {
  const { proof: { payload, signature }, ...body } = request;
  const ttlMs = payload.expiresAt * 1000 - now;
  if (payload.operation !== request.operation || payload.owner !== owner
    || payload.deviceServiceId !== request.deviceServiceId
    || ttlMs <= 0 || ttlMs > WORK_DESKTOP_PEER_PROOF_MAX_TTL_SECONDS * 1000
    || !signedBodyMatches(body, payload.bodyDigest)) throw new DesktopPeerError("bad_proof");
  const { verifyCompanyWorkP256RawBytes } = await import("./company-work.ts");
  const bytes = workDesktopPeerProofBytes(payload);
  let device;
  try {
    device = await provenDeviceIdentity(rpc, owner, payload, key => verifyCompanyWorkP256RawBytes(key, bytes, signature));
  } catch {
    return unavailable();
  }
  if (!device) throw new DesktopPeerError("bad_proof");
  return device.identityKeyId;
}

const checkReply = z.strictObject({
  ownerPrincipal: entry.deviceServiceId, binding: WorkDesktopPeerBindingSchema, session: z.unknown(),
});

/** A target Mac asks, before one action, whether a peer it admitted may still act. Any doubt is a refusal. */
async function checkBinding(
  rpc: Rpc, owner: string, request: WorkDesktopPeerCheckRequest, keyId: string, nowMs: () => number,
  mobileSession: MobilePeerSessionCheck | undefined,
) {
  const { binding, deviceServiceId, proof } = request;
  // The target enrolled again since it admitted this peer, so nothing from the earlier enrollment stands.
  if (binding.targetEnrollmentEpoch !== proof.payload.enrollmentEpoch) throw new DesktopPeerError("binding_revoked");
  let raw: unknown;
  try {
    raw = await rpc("work_desktop_peer_check", {
      p_owner: owner, p_target: deviceServiceId, p_binding: binding, p_verified_key_id: keyId,
    });
  } catch {
    return unavailable();
  }
  const denied = checkRefusal.safeParse(raw);
  if (denied.success) throw new DesktopPeerError(denied.data.error);
  const reply = checkReply.safeParse(raw);
  const mobile = binding.callerKind === "mobile";
  if (!reply.success || reply.data.ownerPrincipal !== owner
    || companyWorkCanonicalJson(reply.data.binding) !== companyWorkCanonicalJson(binding)
    || (reply.data.session !== null) !== mobile) return unavailable();
  if (mobile) {
    let state;
    try {
      state = await mobileSession?.(owner, reply.data.session);
    } catch {
      return unavailable();
    }
    if (state === "revoked") throw new DesktopPeerError("binding_revoked");
    if (state === "capability_off") throw new DesktopPeerError("capability_off");
    if (state !== "active") return unavailable();
  }
  return WorkDesktopPeerCheckResponseSchema.parse({ ok: true, assertionId: binding.assertionId, checkedAtMs: nowMs() });
}

/**
 * Unsigned host and mint requests carry only the account's word for which Mac is calling, so they are refused.
 * The switch exists for the cutover alone: it keeps already installed desktops working until they sign. An
 * assertion minted that way records no binding, so the online check never accepts it.
 */
function unsignedAllowed(): boolean {
  return process.env.ATUM_WORK_DESKTOP_PEER_LEGACY_UNSIGNED === "true";
}

export async function workDesktopPeerOperation(
  rpc: Rpc, owner: string, input: Record<string, unknown>, nowMs = Date.now, mobileSession?: MobilePeerSessionCheck,
) {
  const directory11 = WorkDesktopPeersRead11Schema.safeParse(input);
  if (directory11.success) input = { operation: directory11.data.operation, deviceServiceId: directory11.data.deviceServiceId };
  const versioned = Object.hasOwn(input, "contract") || Object.hasOwn(input, "proof")
    || input.operation === "work_desktop_peer_check";
  if (versioned && !Object.hasOwn(input, "proof")) throw new DesktopPeerError("proof_required");
  const request = versioned ? WorkDesktopPeerRequest11Schema.safeParse(input) : WorkDesktopPeerRequestSchema.safeParse(input);
  if (!request.success) throw new DesktopPeerError("invalid");
  const body = request.data;
  const signed = "proof" in body ? body : null;
  if (!signed && body.operation !== "work_desktop_peers_read" && !unsignedAllowed()) throw new DesktopPeerError("proof_required");
  if (body.operation === "work_desktop_peer_host_set") {
    const ttl = body.expiresAtMs - nowMs();
    if (ttl <= 0 || ttl > WORK_DESKTOP_PEER_LIMITS.maxHostTtlMs) throw new DesktopPeerError("invalid");
  }
  if (body.operation === "work_desktop_peer_assertion_mint" && body.targetDeviceServiceId === body.deviceServiceId) {
    throw new DesktopPeerError("target_same_device");
  }

  const keyId = signed ? await provenKeyId(rpc, owner, signed, nowMs()) : null;
  if (body.operation === "work_desktop_peer_check") {
    return checkBinding(rpc, owner, body, keyId!, nowMs, mobileSession);
  }
  const assertionId = randomUUID();
  let raw: unknown;
  try {
    if (signed) {
      const { proof, contract: _contract, ...p_input } = signed;
      // One transaction re-reads the enrollment under lock, spends the nonce and applies the request.
      raw = await rpc("work_desktop_peer_signed", {
        p_owner: owner, p_input, p_proof: proof.payload, p_verified_key_id: keyId,
        p_assertion_id: body.operation === "work_desktop_peer_assertion_mint" ? assertionId : null,
      });
    } else {
      raw = await rpc("work_desktop_peer", { p_owner: owner, p_input: body });
    }
  } catch {
    // A failed policy join must never look like an empty directory or an unrestricted host.
    return unavailable();
  }
  const denied = refusal.safeParse(raw);
  if (denied.success) throw new DesktopPeerError(denied.data.error);

  if (body.operation === "work_desktop_peer_host_clear") {
    const reply = WorkDesktopPeerHostClearResponseSchema.safeParse(raw);
    return reply.success ? reply.data : unavailable();
  }
  if (body.operation === "work_desktop_peer_host_set") {
    const reply = WorkDesktopPeerHostSetResponseSchema.safeParse(raw);
    if (!reply.success || reply.data.deviceServiceId !== body.deviceServiceId
      || reply.data.environmentId !== body.environmentId || reply.data.endpoint !== body.endpoint
      || reply.data.routeEpoch !== body.routeEpoch || reply.data.expiresAtMs !== body.expiresAtMs
      || (signed && reply.data.enrollmentEpoch !== signed.proof.payload.enrollmentEpoch)) return unavailable();
    return reply.data;
  }

  const result = snapshot.safeParse(raw);
  if (!result.success || result.data.ownerPrincipal !== owner || result.data.callerId !== body.deviceServiceId
    || (signed && result.data.callerEpoch !== signed.proof.payload.enrollmentEpoch)) {
    return unavailable();
  }
  const { peers, callerId, callerEpoch, ownerPrincipal } = result.data;
  const now = nowMs();
  if (body.operation === "work_desktop_peers_read") {
    const ids = new Set(peers.map(peer => peer.deviceServiceId));
    if (ids.has(callerId) || ids.size !== peers.length) return unavailable();
    const rows = peers.sort((a, b) => a.deviceServiceId < b.deviceServiceId ? -1 : 1).map(peer => {
      const h = currentHost(peer, now);
      return {
        deviceServiceId: peer.deviceServiceId, displayName: peer.displayName, enrollmentEpoch: peer.enrollmentEpoch,
        livenessState: peer.livenessState, lastSeenAt: peer.lastSeenAt,
        reachable: h !== null && peer.livenessState === "online",
        endpoint: h?.endpoint ?? null, environmentId: h?.environmentId ?? null,
        routeEpoch: h?.routeEpoch ?? null, expiresAtMs: h?.expiresAtMs ?? null,
      };
    });
    const revision = createHash("sha256").update(JSON.stringify(rows)).digest("hex");
    const legacy = WorkDesktopPeersReadResponseSchema.parse({ revision, peers: rows });
    if (!directory11.success) return legacy;
    const entries = legacy.peers.map((row, i) => ({ ...row, companyRestricted: peers[i]!.companyRestricted }));
    return { revision: createHash("sha256").update(JSON.stringify(entries)).digest("hex"), peers: entries };
  }

  const target = peers[0];
  if (peers.length !== 1 || target?.deviceServiceId !== body.targetDeviceServiceId) {
    throw new DesktopPeerError("target_unknown");
  }
  if (target.companyRestricted) throw new DesktopPeerError("company_host_restricted");
  if (target.livenessState !== "online") throw new DesktopPeerError("target_offline");
  const h = currentHost(target, now);
  if (!h) throw new DesktopPeerError("target_unavailable");
  try {
    const minted = workDesktopPeerAssertionSigner(process.env).mint({
      sub: ownerPrincipal, caller: { id: callerId, epoch: callerEpoch, ...(signed ? { kind: "desktop" as const } : {}) },
      target: { id: target.deviceServiceId, epoch: target.enrollmentEpoch, route: h.routeEpoch },
      env: h.environmentId,
    }, Math.floor(now / 1000), assertionId);
    return WorkDesktopPeerAssertionMintResponseSchema.parse({
      ...minted, endpoint: h.endpoint, environmentId: h.environmentId, targetDeviceServiceId: target.deviceServiceId,
      targetEnrollmentEpoch: target.enrollmentEpoch, targetRouteEpoch: h.routeEpoch,
    });
  } catch {
    throw new DesktopPeerError("desktop_peer_signer_unavailable");
  }
}
