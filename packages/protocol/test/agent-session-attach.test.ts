import { describe, expect, it } from "vitest";

import {
  AgentSessionAttachErrorSchema,
  AgentSessionAttachRefusalSchema,
  AgentSessionClaimResultSchema,
  AgentSessionClaimSchema,
  AgentSessionHeartbeatAckSchema,
  AgentSessionHeartbeatSchema,
  PendingOwnerRequestSchema,
} from "../src/index.js";

const pending = {
  request_id: "34125847-7f5e-4052-a848-ce40cc43abdd",
  sequence: 3,
  state: "pending",
  conversation_id: "23ecef00-3d3b-41ef-9e44-802dca41dc14",
  message_id: "6de16989-10d8-4d16-94bf-421f2e640553",
  requested_at: "2026-08-09T10:00:00Z",
  locale: "vi-VN",
  delivery_count: 1,
  text: "dọn dẹp ổ đĩa giúp mình",
} as const;

const heartbeatAck = {
  profile: "atum.agent-session-attach/1",
  status: "ok",
  session_id: "23ecef00-3d3b-41ef-9e44-802dca41dc14",
  session_state: "running",
  accepted_through_sequence: 4,
  replayed: false,
  lease_expires_at: "2026-08-09T10:03:00Z",
  hard_expires_at: "2026-08-09T18:00:00Z",
  next_heartbeat_seconds: 30,
  grants: [],
  requests: [pending],
  closed_through_request_sequence: 2,
  open_request_count: 1,
} as const;

describe("agent-session-attach", () => {
  it("accepts only client claim inputs and a fresh bounded opaque key", () => {
    const claim = { profile: "atum.agent-session-attach/1", boot_id: "boot-01", client_version: "1.2.3", claim_key: "process-random-01" };
    expect(AgentSessionClaimSchema.safeParse(claim).success).toBe(true);
    expect(AgentSessionClaimSchema.safeParse({ ...claim, session_id: heartbeatAck.session_id }).success).toBe(false);
    expect(AgentSessionClaimSchema.safeParse({ ...claim, claim_key: "contains spaces" }).success).toBe(false);
    expect(AgentSessionClaimSchema.safeParse({ ...claim, client_version: " 1.2.3" }).success).toBe(false);
    expect(AgentSessionClaimSchema.safeParse({ ...claim, client_version: "😀".repeat(60) }).success).toBe(true);
    expect(AgentSessionClaimSchema.safeParse({ ...claim, client_version: "😀".repeat(101) }).success).toBe(false);
  });

  it("discriminates typed polling from a claimed lease", () => {
    expect(AgentSessionClaimResultSchema.safeParse({ profile: "atum.agent-session-attach/1", result: "none", next_poll_seconds: 5 }).success).toBe(true);
    expect(AgentSessionClaimResultSchema.safeParse({ profile: "atum.agent-session-attach/1", result: "none", next_poll_seconds: 0 }).success).toBe(false);
    expect(AgentSessionClaimResultSchema.safeParse({ profile: "atum.agent-session-attach/1", result: "none", session_lease_token: "server-secret-token" }).success).toBe(false);
  });

  it("keeps lease tokens bounded opaque ASCII in every attach direction", () => {
    const claimed = {
      profile: "atum.agent-session-attach/1", result: "claimed", replayed: false,
      session: {
        session_id: heartbeatAck.session_id, session_state: "running",
        session_lease_token: "lease-token-0001", session_lease_fence: 1,
        lease_expires_at: heartbeatAck.lease_expires_at, hard_expires_at: heartbeatAck.hard_expires_at,
        next_heartbeat_seconds: 30, locale: "vi-VN", origin_conversation_id: pending.conversation_id,
        accepted_through_sequence: 0, closed_through_request_sequence: 0,
      },
      requests: [], grants: [],
    };
    expect(AgentSessionClaimResultSchema.safeParse(claimed).success).toBe(true);
    expect(AgentSessionClaimResultSchema.safeParse({
      ...claimed, session: { ...claimed.session, session_lease_token: "x".repeat(513) },
    }).success).toBe(false);
    expect(AgentSessionHeartbeatSchema.safeParse({
      profile: "atum.agent-session-attach/1", boot_id: "boot-01",
      session_lease_token: "lease-token-0001", session_lease_fence: 1, sent_at: "2026-08-09T10:01:00Z",
    }).success).toBe(true);
    for (const sessionLeaseToken of ["😀".repeat(6), "contains whitespace", "x".repeat(15)]) {
      expect(AgentSessionClaimResultSchema.safeParse({
        ...claimed, session: { ...claimed.session, session_lease_token: sessionLeaseToken },
      }).success).toBe(false);
    }
  });

  it("keeps pending text and recalled tombstones structurally disjoint", () => {
    const { text: _text, ...withoutText } = pending;
    expect(PendingOwnerRequestSchema.safeParse(pending).success).toBe(true);
    expect(PendingOwnerRequestSchema.safeParse({ ...withoutText, state: "recalled" }).success).toBe(true);
    expect(PendingOwnerRequestSchema.safeParse({ ...pending, state: "recalled" }).success).toBe(false);
    expect(PendingOwnerRequestSchema.safeParse({ ...pending, text: "😀".repeat(4_097) }).success).toBe(false);
  });

  it("requires unique ascending bounded delivery sequences", () => {
    const heartbeat = {
      profile: "atum.agent-session-attach/1", boot_id: "boot-01",
      session_lease_token: "session-lease-token-01", session_lease_fence: 1,
      sent_at: "2026-08-09T10:01:00Z", acknowledged_request_sequences: [1, 3], completed_request_sequences: [2],
    };
    expect(AgentSessionHeartbeatSchema.safeParse(heartbeat).success).toBe(true);
    expect(AgentSessionHeartbeatSchema.safeParse({ ...heartbeat, acknowledged_request_sequences: [3, 3] }).success).toBe(false);
    expect(AgentSessionHeartbeatSchema.safeParse({ ...heartbeat, acknowledged_request_sequences: [3, 2] }).success).toBe(false);
    expect(AgentSessionHeartbeatSchema.safeParse({ ...heartbeat, completed_request_sequences: [2_147_483_648] }).success).toBe(false);
  });

  it("bounds and orders delivered requests on every success response", () => {
    expect(AgentSessionHeartbeatAckSchema.safeParse(heartbeatAck).success).toBe(true);
    expect(AgentSessionHeartbeatAckSchema.safeParse({ ...heartbeatAck, requests: [{ ...pending, sequence: 2 }, pending] }).success).toBe(true);
    expect(AgentSessionHeartbeatAckSchema.safeParse({ ...heartbeatAck, requests: [pending, { ...pending, request_id: "f98e05c5-d0f1-476b-82c2-99199cafbb45", sequence: 2 }] }).success).toBe(false);
    expect(AgentSessionHeartbeatAckSchema.safeParse({ ...heartbeatAck, open_request_count: -1 }).success).toBe(false);
  });

  it("derives refusal semantics under the attach profile and maps raised wire errors", () => {
    const refusal = { profile: "atum.agent-session-attach/1", status: "session_not_live", session_id: heartbeatAck.session_id, session_state: "expired" };
    expect(AgentSessionAttachRefusalSchema.safeParse(refusal).success).toBe(true);
    expect(AgentSessionAttachRefusalSchema.safeParse({ ...refusal, profile: "atum.agent-session/1" }).success).toBe(false);
    expect(AgentSessionAttachErrorSchema.safeParse({ profile: "atum.agent-session-attach/1", code: "unauthorized", retryable: false }).success).toBe(true);
    expect(AgentSessionAttachErrorSchema.safeParse({ profile: "atum.agent-session-attach/1", code: "revoked", retryable: false }).success).toBe(true);
    for (const code of [
      "device_unauthorized", "credential_expired", "unknown_execution_request_key",
      "grant_not_signable", "grant_signature_conflict",
    ]) {
      expect(AgentSessionAttachErrorSchema.safeParse({
        profile: "atum.agent-session-attach/1", code, retryable: false,
      }).success).toBe(false);
    }
  });
});
