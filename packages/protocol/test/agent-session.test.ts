import { createHash, generateKeyPairSync, sign, verify } from "node:crypto";
import { describe, expect, it } from "vitest";

import {
  AGENT_GRANT_SIGNING_DOMAIN,
  AgentGrantDeliverySchema,
  AgentGrantProposeSchema,
  AgentGrantProposeResponseSchema,
  AgentReceiptBatchSchema,
  AgentSessionAckSchema,
  AgentSessionRefusalSchema,
  AgentSessionReportRefusalSchema,
  AgentSessionSettleSchema,
  DeviceResourceRefSchema,
  GrantRequestSchema,
  SignedAgentGrantSchema,
  agentGrantSigningInput,
  parseCanonicalFrame,
  parseAgentGrantDelivery,
  parseSignedAgentGrant,
  serializeAgentGrantRequest,
} from "../src/index.js";

const authority = {
  profile: "atum.agent-session/1",
  boot_id: "boot-01",
  session_lease_token: "session-lease-token-01",
  session_lease_fence: 1,
} as const;
const propose = {
  ...authority,
  proposal_key: "proposal-01",
  label: "Clean cache",
  command: "rm -rf ./cache",
  command_medium: "sqlite-cli",
  effect: { items: [{ label: "Files", value: "4" }], paths: [] },
  effect_measured: true,
  reversible: false,
  cancellable: true,
} as const;

const grantRequest = {
  protocol: 0,
  grant_id: "6de16989-10d8-4d16-94bf-421f2e640553",
  session_id: "23ecef00-3d3b-41ef-9e44-802dca41dc14",
  request_id: "34125847-7f5e-4052-a848-ce40cc43abdd",
  session_lease_fence: 1,
  subject: { installation_id: "f98e05c5-d0f1-476b-82c2-99199cafbb45" },
  command: "printf 'xin chào'",
  command_medium: "shell",
  effect: { paths: [], items: [{ label: "Output", value: "xin chào" }] },
  effect_measured: true,
  reversible: true,
  cancellable: true,
  approved_at: "2026-08-09T10:00:00Z",
  expires_at: "2026-08-09T10:10:00Z",
  request_fingerprint: "a".repeat(64),
} as const;

describe("agent-session", () => {
  it("loads the complete schema surface through the package index without an ESM cycle", async () => {
    const protocol = await import("../src/index.js");
    expect(protocol.AgentSessionAuthoritySchema).toBeDefined();
    expect(protocol.DeviceResourceRefSchema).toBeDefined();
    expect(protocol.DeviceTransportErrorCodeSchema).toBeDefined();
  });

  it("accepts free-text command mediums without a catalog", () => {
    expect(AgentGrantProposeSchema.parse(propose).command_medium).toBe("sqlite-cli");
  });

  it("reports durable grant state on idempotent proposal replay", () => {
    const response = {
      profile: "atum.agent-session/1",
      grant_id: grantRequest.grant_id,
      state: "approved",
      expires_at: grantRequest.expires_at,
      replayed: true,
    };
    expect(AgentGrantProposeResponseSchema.safeParse(response).success).toBe(true);
    expect(AgentGrantProposeResponseSchema.safeParse({ ...response, state: "executing" }).success).toBe(false);
  });

  it("bounds non-command text by Unicode scalar values", () => {
    expect(AgentGrantProposeSchema.safeParse({ ...propose, label: "😀".repeat(160) }).success).toBe(true);
    expect(AgentGrantProposeSchema.safeParse({ ...propose, label: "😀".repeat(161) }).success).toBe(false);
  });

  it("rejects server-owned fields and empty measured effects", () => {
    expect(AgentGrantProposeSchema.safeParse({ ...propose, session_id: grantRequest.session_id }).success).toBe(false);
    expect(AgentGrantProposeSchema.safeParse({ ...propose, effect: { items: [], paths: [] } }).success).toBe(false);
  });

  it("preserves open, bounded receipt effects and contiguous sequence accountability", () => {
    const batch = {
      ...authority,
      sent_at: "2026-08-09T10:01:00Z",
      receipts: [1, 2].map((sequence) => ({
        receipt_key: `receipt-${sequence}`, sequence, operation: "removed derived data", outcome: "succeeded",
        effect: { bytes_freed: 13_300_000_000, files: 431 }, resource_refs: [],
        started_at: "2026-08-09T10:00:00Z", completed_at: "2026-08-09T10:00:01Z",
      })),
    };
    expect(AgentReceiptBatchSchema.safeParse(batch).success).toBe(true);
    expect(AgentReceiptBatchSchema.safeParse({ ...batch, receipts: [batch.receipts[0], { ...batch.receipts[1], sequence: 3 }] }).success).toBe(false);
    expect(AgentSessionSettleSchema.safeParse({
      ...authority, outcome: "completed", message: "done", sent_at: "2026-08-09T10:01:00Z",
      receipts: [batch.receipts[0], { ...batch.receipts[1], sequence: 3 }],
    }).success).toBe(false);
    let effect: Record<string, unknown> = { files: 1 };
    for (let depth = 0; depth < 33; depth += 1) effect = { nested: effect };
    expect(AgentReceiptBatchSchema.safeParse({
      ...batch, receipts: [{ ...batch.receipts[0], effect }],
    }).success).toBe(false);
  });

  it("exports one strict canonical-frame parser for every protocol pack", () => {
    expect(parseCanonicalFrame('{"different":1,"key":2}')).toEqual({ different: 1, key: 2 });
    expect(() => parseCanonicalFrame('{"different":1,"different":2}')).toThrow(/duplicate JSON key/u);
  });

  it("preserves pre-0.7.5 device resource identifier and invisible-text fences", () => {
    const resource = { kind: "file", resource_id: "file-01", type: "text/plain", title: "report", status: "ready" };
    expect(DeviceResourceRefSchema.safeParse(resource).success).toBe(true);
    expect(DeviceResourceRefSchema.safeParse({ ...resource, resource_id: ".hidden" }).success).toBe(false);
    expect(DeviceResourceRefSchema.safeParse({ ...resource, title: "re\u200bport" }).success).toBe(false);
  });

  it("requires report refusals, but not generic refusals, to carry the durable sequence", () => {
    const refusal = { profile: "atum.agent-session/1", status: "session_not_live", session_id: grantRequest.session_id, session_state: "expired" };
    expect(AgentSessionRefusalSchema.safeParse(refusal).success).toBe(true);
    expect(AgentSessionReportRefusalSchema.safeParse(refusal).success).toBe(false);
    expect(AgentSessionReportRefusalSchema.safeParse({ ...refusal, accepted_through_sequence: 4 }).success).toBe(true);
    expect(AgentSessionRefusalSchema.safeParse({ ...refusal, status: "sequence_conflict" }).success).toBe(false);
    expect(AgentSessionRefusalSchema.safeParse({ ...refusal, status: "request_not_in_session" }).success).toBe(false);
  });

  it("preserves approved-but-unsigned as lifecycle state, never an executable signed grant", () => {
    const ack = {
      profile: "atum.agent-session/1", status: "ok", session_id: grantRequest.session_id, session_state: "running",
      accepted_through_sequence: 0, replayed: false, lease_expires_at: "2026-08-09T10:02:00Z",
      hard_expires_at: "2026-08-09T12:00:00Z", next_heartbeat_seconds: 30,
      grants: [{ grant_id: grantRequest.grant_id, state: "approved", expires_at: grantRequest.expires_at, grant_request: grantRequest }],
    };
    expect(AgentSessionAckSchema.safeParse(ack).success).toBe(true);
    expect(SignedAgentGrantSchema.safeParse(ack.grants[0]).success).toBe(false);
    expect(AgentSessionAckSchema.safeParse({ ...ack, grants: [{ ...ack.grants[0], grant_request_key_id: "key-1" }] }).success).toBe(false);
  });

  it("domain-separates and verifies exact canonical grant bytes before parsing", () => {
    const canonical = serializeAgentGrantRequest(grantRequest);
    const input = agentGrantSigningInput(canonical);
    expect(new TextDecoder().decode(input).startsWith(AGENT_GRANT_SIGNING_DOMAIN)).toBe(true);
    expect(createHash("sha256").update(input).digest("hex"))
      .not.toBe(createHash("sha256").update(`atum.execution-request.v1\0${canonical}`).digest("hex"));
    const { privateKey, publicKey } = generateKeyPairSync("ed25519");
    const signature = sign(null, input, privateKey).toString("base64url");
    const envelope = { grant_request: grantRequest, grant_request_canonical: canonical, grant_request_key_id: "key-1", grant_request_signature: signature };
    expect(SignedAgentGrantSchema.safeParse(envelope).success).toBe(true);
    expect(SignedAgentGrantSchema.safeParse({ ...envelope, grant_request: { ...grantRequest, command: "printf 'tampered'" } }).success).toBe(false);
    expect(parseSignedAgentGrant(envelope, (bytes, value) => verify(null, bytes, publicKey, Buffer.from(value, "base64url"))).grant_request).toEqual(grantRequest);
    expect(() => parseSignedAgentGrant({ ...envelope, grant_request_canonical: `${canonical} ` }, () => true)).toThrow();
  });

  it("delivers and verifies PostgreSQL-authored NFD grant bytes without normalization", () => {
    const nfd = "Cafe\u0301";
    const request = { ...grantRequest, command: `printf '${nfd}'`, effect: { paths: [`/tmp/${nfd}`], items: [] } };
    const canonical = JSON.stringify(request);
    expect(canonical.normalize("NFC")).not.toBe(canonical);
    const bytes = Buffer.from(canonical, "utf8");
    const { privateKey, publicKey } = generateKeyPairSync("ed25519");
    const signature = sign(null, agentGrantSigningInput(canonical), privateKey).toString("base64url");
    const envelope = {
      profile: "atum.agent-grant-delivery/1",
      grant_id: request.grant_id,
      grant_request_canonical_base64url: bytes.toString("base64url"),
      grant_request_key_id: "key-1",
      grant_request_signature: signature,
    };
    expect(AgentGrantDeliverySchema.safeParse(envelope).success).toBe(true);
    const parsed = parseAgentGrantDelivery(envelope, (input, value) => verify(null, input, publicKey, Buffer.from(value, "base64url")));
    expect(parsed.grant_request_canonical).toBe(canonical);
    expect(parsed.grant_request.command).toContain(nfd);
    expect(parsed.grant_request.effect.paths).toEqual([`/tmp/${nfd}`]);
    expect(verify(null, Buffer.from(`atum.execution-request.v1\0${canonical}`), publicKey, Buffer.from(signature, "base64url"))).toBe(false);
  });

  it("rejects malformed delivery transport and signed ambiguous JSON", () => {
    const canonical = JSON.stringify(grantRequest);
    const { privateKey, publicKey } = generateKeyPairSync("ed25519");
    const delivery = (text: string, grantId: string = grantRequest.grant_id) => ({
      profile: "atum.agent-grant-delivery/1",
      grant_id: grantId,
      grant_request_canonical_base64url: Buffer.from(text).toString("base64url"),
      grant_request_key_id: "key-1",
      grant_request_signature: sign(null, agentGrantSigningInput(text), privateKey).toString("base64url"),
    });
    const verifyDelivery = (input: Uint8Array, value: string) => verify(null, input, publicKey, Buffer.from(value, "base64url"));
    const duplicate = canonical.replace(`"protocol":0`, `"protocol":0,"protocol":0`);
    expect(() => parseAgentGrantDelivery(delivery(duplicate), verifyDelivery)).toThrow(/duplicate JSON key/u);
    expect(() => parseAgentGrantDelivery(delivery(canonical, "23ecef00-3d3b-41ef-9e44-802dca41dc14"), verifyDelivery)).toThrow(/id disagrees/u);
    expect(() => parseAgentGrantDelivery({ ...delivery(canonical), grant_request_canonical_base64url: "e30=" }, verifyDelivery)).toThrow();
    expect(() => parseAgentGrantDelivery({ ...delivery(canonical), grant_request_canonical_base64url: "A" }, verifyDelivery)).toThrow();
  });

  it("pins all fourteen grant request fields and excludes user_id", () => {
    expect(GrantRequestSchema.safeParse(grantRequest).success).toBe(true);
    expect(GrantRequestSchema.safeParse({ ...grantRequest, user_id: grantRequest.session_id }).success).toBe(false);
    expect(GrantRequestSchema.safeParse({
      ...grantRequest, effect_measured: true, effect: { items: [], paths: [] },
    }).success).toBe(false);
  });
});
