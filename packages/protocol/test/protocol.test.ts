import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  ATUM_CAPABILITIES,
  ActionExecutionAuditSchema,
  ActionExecutionRequestSchema,
  ActionExecutionResponseSchema,
  ActionProjectionSchema,
  ActionRequestEventPayloadSchema,
  ActionProposalSchema,
  ActionProviderErrorCodeSchema,
  ActionProviderErrorResponseSchema,
  ArtifactListingResponseSchema,
  ArtifactResponseSchema,
  ConversationCreationAuditSchema,
  ConversationCreationRequestSchema,
  ConversationCreationResponseSchema,
  ConversationParticipantSchema,
  ConversationProviderErrorCodeSchema,
  ConversationProviderErrorResponseSchema,
  CredentialRotationRequestSchema,
  DeviceClaimSchema,
  ClaimedExecutionSchema,
  DeviceProgressSchema,
  HeartbeatSchema,
  PairingExchangeSchema,
  PairingRequestSchema,
  RevokeDeviceSchema,
  SettleSchema,
  MemoryEntrySchema,
  NegotiatedCapabilitiesSchema,
  ResourceRefsSchema,
  SpecialistEventSchema,
  TurnRequestSchema,
  parseSpecialistEvent,
  serializeConversationCreationFingerprintInput,
  serializeActionCanonicalJson,
  serializeActionProposalFingerprintInput,
  serializeActionScopeFingerprintInput,
  serializeSpecialistEvent,
  specialistEventIsNegotiated,
  type SpecialistEvent,
} from "../src/index.js";

const id = "6f68ddf8-a8ea-4f16-a78c-bb54dfcf3ac1";

describe("Audience-of-1 0.7.2 device transport", () => {
  const authority = {
    profile: "atum.audience-one/1",
    boot_id: "boot-001",
    lease_token: "lease-token-with-enough-entropy",
    lease_fence: 1,
  } as const;

  it("keeps owner and installation authority out of browser and device request bodies", () => {
    expect(PairingRequestSchema.parse({ profile: "atum.audience-one/1", display_name: "Minh's MacBook" }))
      .toMatchObject({ display_name: "Minh's MacBook" });
    expect(() => PairingRequestSchema.parse({ profile: "atum.audience-one/1", display_name: "Mac", user_id: id })).toThrow();
    expect(() => HeartbeatSchema.parse({
      profile: "atum.audience-one/1", boot_id: "boot", presence: "online",
      client_version: "0.1.0", sent_at: "2026-08-04T13:10:00Z", installation_id: id,
    })).toThrow();
    expect(() => RevokeDeviceSchema.parse({ profile: "atum.audience-one/1", reason: "owner_request", installation_id: id })).toThrow();
  });

  it("requires one-time pairing possession and bounded claim capabilities", () => {
    expect(PairingExchangeSchema.parse({
      profile: "atum.audience-one/1", pairing_code: "7K9M2Q4R8T6WX", installation_nonce: "nonce-001",
      device_name: "MacBook", client_version: "0.1.0",
    })).toMatchObject({ pairing_code: "7K9M2Q4R8T6WX" });
    expect(() => PairingExchangeSchema.parse({
      profile: "atum.audience-one/1", pairing_code: "7K9M2Q4R8T6W", installation_nonce: "nonce-001",
      device_name: "MacBook", client_version: "0.1.0",
    })).toThrow();
    expect(() => DeviceClaimSchema.parse({
      profile: "atum.audience-one/1", boot_id: "boot", capabilities: ["machine.repository.test", "machine.repository.test"],
      client_version: "0.1.0",
    })).toThrow();
  });

  it("requires a bounded machine id as the credential-rotation idempotency key", () => {
    expect(CredentialRotationRequestSchema.parse({
      profile: "atum.audience-one/1", idempotency_key: "rotation:boot-001:42",
    })).toMatchObject({ idempotency_key: "rotation:boot-001:42" });
    expect(() => CredentialRotationRequestSchema.parse({ profile: "atum.audience-one/1" })).toThrow();
    expect(() => CredentialRotationRequestSchema.parse({
      profile: "atum.audience-one/1", idempotency_key: "contains spaces",
    })).toThrow();
  });

  it("separates nonterminal partial progress from terminal partial settlement", () => {
    expect(DeviceProgressSchema.parse({
      ...authority, sequence: 1, state: "partial", label: "18 kiểm thử đã đạt", sent_at: "2026-08-04T13:10:30Z",
    }).state).toBe("partial");
    expect(SettleSchema.parse({
      ...authority, outcome: "partial", message: "Một phần công việc đã hoàn tất.", resource_refs: [],
      completed_at: "2026-08-04T13:10:45Z",
    }).outcome).toBe("partial");
    expect(() => SettleSchema.parse({
      ...authority, outcome: "failed", message: "Không thể hoàn tất.", resource_refs: [],
      completed_at: "2026-08-04T13:10:45Z",
    })).toThrow();
  });

  it("requires the complete immutable authority inside every device claim", () => {
    const approvedAt = "2026-08-05T08:00:00.000Z";
    const executionRequest = {
      protocol: 0 as const,
      proposal_id: id,
      execution_id: "10000000-0000-4000-8000-000000000003",
      action_id: "machine.repository.test",
      app_id: "10000000-0000-4000-8000-000000000010",
      app_version_id: "10000000-0000-4000-8000-000000000011",
      subject: { subject_id: id, installation_id: "10000000-0000-4000-8000-000000000012" },
      params: { suite: "all" },
      approved_at: approvedAt,
      scope: {
        domain: "machine" as const,
        constraints: [{ name: "action.kind", operator: "equals" as const, value: "machine.repository.test" }],
        expires_at: "2026-08-05T08:15:00.000Z",
        max_executions: 1 as const,
      },
      request_fingerprint: "a".repeat(64),
    };
    const claimed = {
      execution_id: executionRequest.execution_id,
      proposal_id: id,
      conversation_id: "10000000-0000-4000-8000-000000000013",
      source_message_id: "10000000-0000-4000-8000-000000000014",
      request_text: "Run the repository tests.",
      locale: "vi-VN",
      bounded_turn_context: [],
      owner_memory: [],
      execution_request: executionRequest,
      execution_request_canonical: JSON.stringify(executionRequest),
      execution_request_key_id: "authority-2026-08",
      execution_request_signature: "A".repeat(86),
      scope_fingerprint: "b".repeat(64),
      lease_token: "fixture-only-lease-token-not-valid",
      lease_fence: 1,
      lease_expires_at: "2026-08-05T08:01:00.000Z",
    };
    expect(ClaimedExecutionSchema.parse(claimed).execution_request).toEqual(executionRequest);
    expect(ClaimedExecutionSchema.parse(claimed).execution_request_canonical).toBe(JSON.stringify(executionRequest));
    const { execution_request: _missing, ...withoutAuthority } = claimed;
    expect(() => ClaimedExecutionSchema.parse(withoutAuthority)).toThrow();
  });

  it("validates the exact nested live action projection", () => {
    const projection = {
      proposal_id: id,
      execution_id: null,
      conversation_id: "10000000-0000-4000-8000-000000000013",
      source_message_id: "10000000-0000-4000-8000-000000000014",
      assistant_message_id: null,
      app_name: "Moon",
      action_id: "moon.reading.reverse",
      state: "proposed" as const,
      summary: "Hoàn tác lượt đọc thử nghiệm",
      details: [{ label: "Lượt đọc", value: "Hôm nay" }],
      risk: "low" as const,
      confirmation_tier: "standard" as const,
      copy_key: "proposal.proposed",
      workspace_path: `/actions/${id}`,
      progress: [],
      device_name: null,
      cancellable: false,
      outcome_message: null,
      resource_refs: [],
      failure_message_id: null,
      updated_at: "2026-08-05T08:00:00.000Z",
      expires_at: "2026-08-05T12:00:00.000Z",
      reconciliation_deadline: null,
    };
    expect(ActionProjectionSchema.parse(projection)).toEqual(projection);
    expect(() => ActionProjectionSchema.parse({ ...projection, executor_kind: "device" })).toThrow();
  });
});

describe("TurnRequestSchema", () => {
  it("accepts a protocol v0 turn", () => {
    expect(
      TurnRequestSchema.parse({
        protocol: 0,
        turn_id: id,
        conversation_id: id,
        user: { id, locale: "vi-VN", display_name: "Minh" },
        message: {
          text: "Hello",
          attachments: [{ kind: "image", url: "https://example.com/image.png", mime: "image/png" }],
        },
        context: { channel: "atum", client: "web" },
      }),
    ).toMatchObject({ protocol: 0, context: { channel: "atum" } });
  });

  it("rejects a different protocol version", () => {
    expect(() =>
      TurnRequestSchema.parse({
        protocol: 1,
        turn_id: id,
        conversation_id: id,
        user: { id, locale: "vi-VN", display_name: "Minh" },
        message: { text: "Hello", attachments: [] },
        context: { channel: "atum", client: "web" },
      }),
    ).toThrow();
  });

  it("rejects empty text, oversized attachment sets, and undeclared fields", () => {
    const turn = {
      protocol: 0,
      turn_id: id,
      conversation_id: id,
      user: { id, locale: "vi-VN", display_name: "Minh" },
      message: { text: "Hello", attachments: [] },
      context: { channel: "atum", client: "web" },
    };
    expect(() => TurnRequestSchema.parse({ ...turn, message: { ...turn.message, text: "" } })).toThrow();
    expect(() => TurnRequestSchema.parse({
      ...turn,
      message: {
        ...turn.message,
        attachments: Array.from({ length: 11 }, () => ({
          kind: "image",
          url: "https://example.com/image.png",
          mime: "image/png",
        })),
      },
    })).toThrow();
    expect(() => TurnRequestSchema.parse({ ...turn, local_user_id: id })).toThrow();
  });

  it("defaults an omitted capability envelope and validates namespaced unique capabilities", () => {
    const turn = TurnRequestSchema.parse({
      protocol: 0,
      turn_id: id,
      conversation_id: id,
      user: { id, locale: "vi-VN", display_name: "Minh" },
      message: { text: "Hello", attachments: [] },
      context: { channel: "atum", client: "web" },
    });
    expect(turn.context.capabilities).toEqual({ version: 1, enabled: [] });
    expect(turn.context.memory_context_id).toBeNull();
    expect(turn.context.shared_memory).toEqual([]);
    expect(turn.context.handoff).toBeNull();
    expect(() => NegotiatedCapabilitiesSchema.parse({ version: 1, enabled: ["panel.artifact", "panel.artifact"] })).toThrow();
    expect(() => NegotiatedCapabilitiesSchema.parse({ version: 1, enabled: ["artifact"] })).toThrow();
  });

  it("accepts attributed consent-scoped memory and a transcript-free handoff", () => {
    const turn = TurnRequestSchema.parse({
      protocol: 0,
      turn_id: id,
      conversation_id: id,
      user: { id, locale: "vi-VN", display_name: "Minh" },
      message: { text: "Mình bắt đầu nhé", attachments: [] },
      context: {
        channel: "atum",
        client: "web",
        shared_memory: [{
          entry_id: id,
          content: "Đang cân nhắc đổi công việc.",
          category: "career",
          sensitivity: "normal",
          source: { specialist: "troly", kind: "user_stated", date: "2026-08-01" },
          grant_version: 2,
        }],
        handoff: {
          introduction_id: id,
          from_specialist: "troly",
          reason: "Muốn xem thời điểm chuyển việc.",
          context_summary: "Người dùng muốn Moon hỗ trợ góc nhìn thời điểm cho một quyết định nghề nghiệp.",
        },
      },
    });
    expect(turn.context.shared_memory[0]?.source.specialist).toBe("troly");
    expect(turn.context.handoff?.from_specialist).toBe("troly");
    expect(JSON.stringify(turn.context.handoff)).not.toContain("transcript");
  });

  it("rejects specialist side events outside the negotiated capability set", () => {
    const artifact = {
      event: "artifact" as const,
      data: { artifact_id: "a1", type: "reading", title: "Chart", url: "https://example.com/chart", status: "ready" as const },
    };
    expect(specialistEventIsNegotiated(artifact, { version: 1, enabled: [] })).toBe(false);
    expect(specialistEventIsNegotiated(artifact, { version: 1, enabled: [ATUM_CAPABILITIES.panelArtifact] })).toBe(true);
    const embeddedArtifact = SpecialistEventSchema.parse({
      ...artifact,
      data: {
        ...artifact.data,
        embed: {
          url: "https://example.com/atum/embed/reading/token",
          kind: "reading" as const,
          expires_at: "2026-08-02T12:10:00Z",
        },
      },
    });
    expect(embeddedArtifact.data).toMatchObject({ embed: { kind: "interactive_view" } });
    expect(specialistEventIsNegotiated(embeddedArtifact, {
      version: 1,
      enabled: [ATUM_CAPABILITIES.panelArtifact],
    })).toBe(false);
    expect(specialistEventIsNegotiated(embeddedArtifact, {
      version: 1,
      enabled: [ATUM_CAPABILITIES.panelArtifact, ATUM_CAPABILITIES.panelEmbed],
    })).toBe(true);
    expect(specialistEventIsNegotiated({ event: "typing", data: {} }, { version: 1, enabled: [] })).toBe(true);
  });

  it("normalizes legacy embed kinds and accepts generic resource kinds", () => {
    const legacyEvent = SpecialistEventSchema.parse({
      event: "artifact",
      data: {
        artifact_id: "a1",
        type: "reading",
        title: "Chart",
        url: "https://moon.example/s/public",
        status: "ready",
        embed: {
          url: "https://moon.example/atum/embed/reading/signed-token",
          kind: "reading",
          expires_at: "2026-08-02T12:10:00Z",
        },
      },
    });
    const genericEvent = SpecialistEventSchema.parse({
      event: "artifact",
      data: {
        artifact_id: "a2",
        type: "report",
        title: "Report",
        url: "https://app.example/reports/public",
        status: "ready",
        embed: {
          url: "https://app.example/atum/embed/report/signed-token",
          kind: "document",
          expires_at: "2026-08-02T12:10:00Z",
        },
        presentation: { intent: "open" },
      },
    });
    expect(legacyEvent.data).toMatchObject({ embed: { kind: "interactive_view" } });
    expect(genericEvent.data).toMatchObject({
      embed: { kind: "document" },
      presentation: { intent: "open" },
    });
    expect(ATUM_CAPABILITIES.panelEmbed).toBe("panel.embed");
  });
});

describe("MemoryEntrySchema", () => {
  it("requires complete provenance", () => {
    const entry = {
      user_id: id,
      content: "User prefers concise answers.",
      category: "preference",
      sensitivity: "normal",
      source: { specialist: "moon", kind: "user_stated", date: "2026-08-01" },
    };
    expect(MemoryEntrySchema.parse(entry)).toEqual(entry);
    expect(() => MemoryEntrySchema.parse({ ...entry, source: { specialist: "moon" } })).toThrow();
  });
});

describe("artifact resources", () => {
  const artifact = {
    artifact_id: "reading-1",
    type: "reading",
    title: "Natal chart",
    url: "https://moon.example/readings/reading-1",
    status: "ready" as const,
  };

  it("bounds listing responses and accepts exact resource responses", () => {
    expect(ArtifactResponseSchema.parse({ artifact })).toEqual({ artifact });
    expect(ArtifactListingResponseSchema.parse({ artifacts: [artifact] })).toEqual({ artifacts: [artifact] });
    expect(() => ArtifactListingResponseSchema.parse({
      artifacts: Array.from({ length: 101 }, (_, index) => ({ ...artifact, artifact_id: `reading-${index}` })),
    })).toThrow();
    for (const url of ["javascript:alert(1)", "mailto:user@example.com", "ftp://moon.example/report", "https://user:secret@moon.example/report"]) {
      expect(() => ArtifactResponseSchema.parse({ artifact: { ...artifact, url } })).toThrow();
    }
  });

  it("persists bounded URL-free resource references", () => {
    const reference = {
      kind: "artifact" as const,
      resource_id: artifact.artifact_id,
      type: artifact.type,
      title: artifact.title,
      status: artifact.status,
    };
    expect(ResourceRefsSchema.parse([reference])).toEqual([reference]);
    expect(ResourceRefsSchema.parse([{
      ...reference,
      presentation: { intent: "open" },
    }])).toEqual([{
      ...reference,
      presentation: { intent: "open" },
    }]);
    expect(() => ResourceRefsSchema.parse([{ ...reference, url: artifact.url }])).toThrow();
    expect(() => ResourceRefsSchema.parse([{
      ...reference,
      presentation: { intent: "replace" },
    }])).toThrow();
    expect(() => ResourceRefsSchema.parse(Array.from({ length: 17 }, (_, index) => ({
      ...reference,
      resource_id: `reading-${index}`,
    })))).toThrow();
  });
});

describe("action-provider contract", () => {
  const appVersionId = "f734f04a-3919-48ce-8ea7-cb0e2f534faf";
  const executionId = "b5df0791-7e4c-4a08-9358-856b92bb72cd";
  const installationId = "9b90e478-8d21-4685-b782-5374dfaaac17";
  const proposal = {
    action_id: "calendar-create-123",
    kind: "calendar.event.create",
    summary: "Create the project review event",
    details: [
      { label: "When", value: "Tuesday, 09:00" },
      { label: "Calendar", value: "Work" },
    ],
    params: { starts_at: "2026-08-04T02:00:00Z", calendar_id: "work" },
    risk: { domain: "self" as const, reversible: true, cancellable: false },
    expires_at: "2026-08-03T12:15:00Z",
  };

  it("matches the language-neutral canonical JSON vectors", () => {
    const document = JSON.parse(readFileSync(
      new URL("../conformance/action-canonicalization.json", import.meta.url),
      "utf8",
    )) as {
      profile: string;
      vectors: { name: string; valid: boolean; value: unknown; canonical?: string; sha256?: string }[];
    };
    expect(document.profile).toBe("atum.action-canonical-json/1");
    for (const vector of document.vectors) {
      if (!vector.valid) {
        expect(() => serializeActionCanonicalJson(vector.value), vector.name).toThrow();
        continue;
      }
      const canonical = serializeActionCanonicalJson(vector.value);
      expect(canonical, vector.name).toBe(vector.canonical);
      expect(createHash("sha256").update(canonical, "utf8").digest("hex"), vector.name)
        .toBe(vector.sha256);
    }
  });

  it("accepts bounded plain-text proposals and keeps params machine-only", () => {
    expect(ActionProposalSchema.parse(proposal)).toEqual(proposal);
    expect(() => ActionProposalSchema.parse({
      ...proposal,
      details: [{ label: "Open", value: "https://app.example/action" }],
    })).toThrow();
    expect(() => ActionProposalSchema.parse({ ...proposal, kind: "calendar" })).toThrow();
    expect(() => ActionProposalSchema.parse({
      ...proposal,
      details: Array.from({ length: 7 }, (_, index) => ({ label: `Field ${index}`, value: "value" })),
    })).toThrow();
    expect(() => ActionProposalSchema.parse({
      ...proposal,
      params: { callback: () => "not JSON" },
    })).toThrow();
    expect(() => ActionProposalSchema.parse({
      ...proposal,
      summary: "Create\u202econfirmed event",
    })).toThrow();
    expect(() => ActionProposalSchema.parse({
      ...proposal,
      details: [{ label: "Destination", value: "calendar.example.com/event" }],
    })).toThrow();
    expect(ActionProposalSchema.parse({
      ...proposal,
      details: [{ label: "Check", value: "report.pdf says 3 > 2" }],
    }).details[0]?.value).toBe("report.pdf says 3 > 2");
    expect(() => ActionProposalSchema.parse({ ...proposal, summary: "Create\u2028event" })).toThrow();
  });

  it("keeps the legacy action event parser rollout-compatible", () => {
    const legacy = {
      action_id: "legacy-action",
      kind: "calendar",
      summary: "See https://legacy.example for a < b comparison",
      params: { ["x".repeat(101)]: "legacy" },
      legacy_presentation: { color: "purple" },
    };
    expect(ActionRequestEventPayloadSchema.parse(legacy)).toMatchObject({
      action_id: legacy.action_id,
      summary: legacy.summary,
      params: legacy.params,
    });
    expect(() => ActionRequestEventPayloadSchema.parse({
      ...legacy,
      details: [],
      risk: proposal.risk,
      expires_at: proposal.expires_at,
    })).toThrow();
    expect(() => ActionRequestEventPayloadSchema.parse({
      ...proposal,
      unexpected: "new-contract payloads are strict",
    })).toThrow();
  });

  it("rejects deep, oversized, non-plain, and unsafe params without throwing", () => {
    let deeplyNested: unknown = 1;
    for (let depth = 0; depth < 8_000; depth += 1) deeplyNested = [deeplyNested];
    expect(() => ActionProposalSchema.safeParse({ ...proposal, params: { deeplyNested } })).not.toThrow();
    expect(ActionProposalSchema.safeParse({ ...proposal, params: { deeplyNested } }).success).toBe(false);
    expect(ActionProposalSchema.safeParse({ ...proposal, params: { body: "x".repeat(32_769) } }).success).toBe(false);
    expect(ActionProposalSchema.safeParse({ ...proposal, params: { when: new Date() } }).success).toBe(false);
    expect(ActionProposalSchema.safeParse({
      ...proposal,
      params: JSON.parse('{"safe":1,"nested":{"__proto__":{"polluted":true}}}'),
    }).success).toBe(false);
    let depth32: unknown = 1;
    for (let depth = 0; depth < 31; depth += 1) depth32 = [depth32];
    expect(ActionProposalSchema.safeParse({ ...proposal, params: { nested: depth32 } }).success).toBe(true);
    expect(ActionProposalSchema.safeParse({ ...proposal, params: { nested: [depth32] } }).success).toBe(false);

    const mutableParams = { nested: { value: 1 } };
    const parsed = ActionProposalSchema.parse({ ...proposal, params: mutableParams });
    mutableParams.nested.value = 2;
    expect(parsed.params).toEqual({ nested: { value: 1 } });
  });

  it("serializes proposal identity deterministically across param key order", () => {
    const canonical = serializeActionProposalFingerprintInput(id, appVersionId, proposal);
    const reordered = serializeActionProposalFingerprintInput(id.toUpperCase(), appVersionId.toUpperCase(), {
      ...proposal,
      params: { calendar_id: "work", starts_at: "2026-08-04T02:00:00Z" },
    });
    expect(canonical).toBe(reordered);
    expect(createHash("sha256").update(canonical, "utf8").digest("hex")).toMatch(/^[0-9a-f]{64}$/);
    expect(serializeActionProposalFingerprintInput(id, appVersionId, {
      ...proposal,
      params: { ...proposal.params, calendar_id: "personal" },
    })).not.toBe(canonical);
    expect(serializeActionProposalFingerprintInput(id, appVersionId, {
      ...proposal,
      expires_at: "2026-08-03T12:15:00.000+00:00",
      params: { nested: { z: 1, a: 2 }, calendar_id: "work" },
    })).toBe(serializeActionProposalFingerprintInput(id, appVersionId, {
      ...proposal,
      expires_at: "2026-08-03T12:15:00Z",
      params: { calendar_id: "work", nested: { a: 2, z: 1 } },
    }));
    expect(() => serializeActionProposalFingerprintInput("not-a-uuid", appVersionId, proposal)).toThrow();
  });

  it("pins execution to one version, subject installation, scope, and execution key", () => {
    const request = {
      protocol: 0 as const,
      proposal_id: id,
      execution_id: executionId,
      action_id: proposal.action_id,
      app_id: "4a2d2820-577e-4093-a1c4-569395f8309a",
      app_version_id: appVersionId,
      subject: { subject_id: "subject:atum:019fc771", installation_id: installationId },
      params: proposal.params,
      approved_at: "2026-08-03T12:05:00Z",
      scope: {
        domain: "self" as const,
        constraints: [{ name: "calendar_id", operator: "equals" as const, value: "work" }],
        expires_at: proposal.expires_at,
        max_executions: 1 as const,
      },
      request_fingerprint: "a".repeat(64),
    };
    expect(ActionExecutionRequestSchema.parse(request)).toEqual(request);
    const scopeFingerprint = serializeActionScopeFingerprintInput(id, request.scope);
    expect(scopeFingerprint).toBe(serializeActionScopeFingerprintInput(id.toUpperCase(), {
      max_executions: 1,
      expires_at: "2026-08-03T13:15:00+01:00",
      constraints: request.scope.constraints.map(({ value, operator, name }) => ({ value, operator, name })),
      domain: "self",
    }));
    expect(() => ActionExecutionRequestSchema.parse({
      ...request,
      scope: { ...request.scope, max_executions: 2 },
    })).toThrow();
    expect(() => ActionExecutionRequestSchema.parse({
      ...request,
      scope: { ...request.scope, domain: "outbound", constraints: [] },
    })).toThrow();
    expect(() => ActionExecutionRequestSchema.parse({
      ...request,
      scope: { ...request.scope, expires_at: "2026-08-04T12:05:01Z" },
    })).toThrow();
    expect(() => ActionExecutionRequestSchema.parse({
      ...request,
      approved_at: request.scope.expires_at,
    })).toThrow();
    expect(() => ActionExecutionRequestSchema.parse({
      ...request,
      scope: {
        ...request.scope,
        constraints: Array.from({ length: 17 }, (_, index) => ({ name: `path_${index}`, operator: "allow", value: "/tmp" })),
      },
    })).toThrow();
    expect(() => ActionExecutionRequestSchema.parse({
      ...request,
      scope: { ...request.scope, constraints: [{ name: "Invalid Name", operator: "equals", value: "work" }] },
    })).toThrow();
    expect(() => ActionExecutionRequestSchema.parse({ ...request, auth_user_id: id })).toThrow();
  });

  it("accepts URL-free exact-resource receipts and strict replay errors", () => {
    const receipt = {
      receipt_id: "36cc980d-e7cc-47fe-a210-f0ab0b8e1504",
      proposal_id: id,
      execution_id: executionId,
      action_id: proposal.action_id,
      app_id: "4a2d2820-577e-4093-a1c4-569395f8309a",
      app_version_id: appVersionId,
      subject_id: "subject:atum:019fc771",
      request_fingerprint: "a".repeat(64),
      scope_fingerprint: "b".repeat(64),
      outcome: "succeeded" as const,
      result: {
        code: "event_created",
        message: "Created the project review event",
        resource_refs: [{
          kind: "artifact" as const,
          resource_id: "event-123",
          type: "calendar_event",
          title: "Project review",
          status: "ready" as const,
          presentation: { intent: "open" as const },
        }],
      },
      proposed_at: "2026-08-03T12:00:00Z",
      approved_at: "2026-08-03T12:05:00Z",
      started_at: "2026-08-03T12:05:01Z",
      completed_at: "2026-08-03T12:05:02Z",
      replayed: false,
    };
    expect(ActionExecutionResponseSchema.parse({ protocol: 0, receipt })).toEqual({ protocol: 0, receipt });
    expect(() => ActionExecutionResponseSchema.parse({
      protocol: 0,
      receipt: {
        ...receipt,
        result: {
          ...receipt.result,
          resource_refs: [{ ...receipt.result.resource_refs[0], url: "https://app.example/event-123" }],
        },
      },
    })).toThrow();
    expect(() => ActionExecutionResponseSchema.parse({
      protocol: 0,
      receipt: { ...receipt, completed_at: "2026-08-03T12:04:59Z" },
    })).toThrow();
    expect(() => ActionExecutionResponseSchema.parse({
      protocol: 0,
      receipt: { ...receipt, credential_id: "5feff5a0-8299-46c4-95f7-988433c18049" },
    })).toThrow();

    const codes = [
      "unauthorized", "unsupported_protocol_version", "invalid_request", "insufficient_scope",
      "capability_unavailable", "policy_denied", "action_not_found", "action_expired",
      "action_stale", "idempotency_conflict", "execution_in_progress", "rate_limited",
      "provider_unavailable", "reconciliation_required",
    ];
    expect(ActionProviderErrorCodeSchema.options).toEqual(codes);
    expect(ActionProviderErrorResponseSchema.parse({
      error: { code: "reconciliation_required", retryable: true, retry_after_seconds: 5 },
    })).toMatchObject({ error: { code: "reconciliation_required", retryable: true } });
    expect(() => ActionProviderErrorResponseSchema.parse({
      error: { code: "reconciliation_required", retryable: false },
    })).toThrow();

    const audit = {
      event_id: id,
      proposal_id: id,
      execution_id: executionId,
      app_id: receipt.app_id,
      app_version_id: appVersionId,
      credential_id: "5feff5a0-8299-46c4-95f7-988433c18049",
      subject_id: receipt.subject_id,
      request_fingerprint: receipt.request_fingerprint,
      scope_fingerprint: receipt.scope_fingerprint,
      outcome: "executed" as const,
      receipt_id: receipt.receipt_id,
      recorded_at: receipt.completed_at,
    };
    expect(ActionExecutionAuditSchema.parse(audit)).toEqual(audit);
    expect(() => ActionExecutionAuditSchema.parse({ ...audit, params: proposal.params })).toThrow();
  });
});

describe("ConversationParticipantSchema", () => {
  it("accepts a human participant with profile-lite fields", () => {
    const participant = {
      id,
      conversation_id: id,
      participant_type: "user",
      user_id: id,
      specialist: null,
      display_name: "An",
      read_at: "2026-08-01T10:00:00+07:00",
    };

    expect(ConversationParticipantSchema.parse(participant)).toEqual(participant);
  });

  it("accepts a specialist participant and rejects invalid participant types", () => {
    expect(
      ConversationParticipantSchema.parse({
        id,
        conversation_id: id,
        participant_type: "specialist",
        user_id: null,
        specialist: "moon",
        display_name: "Moon",
        read_at: null,
      }),
    ).toMatchObject({ participant_type: "specialist", specialist: "moon" });

    expect(() =>
      ConversationParticipantSchema.parse({
        id,
        conversation_id: id,
        participant_type: "assistant",
      }),
    ).toThrow();

    expect(() =>
      ConversationParticipantSchema.parse({
        id,
        conversation_id: id,
        participant_type: "user",
        user_id: id,
        specialist: "moon",
      }),
    ).toThrow();
  });
});

describe("conversation-provider contract", () => {
  const secondUserId = "b5df0791-7e4c-4a08-9358-856b92bb72cd";
  const externalRef = { type: "mutual-match", id: "match:moon:123" };
  const request = {
    protocol: 0 as const,
    idempotency_key: "delivery:moon:123",
    external_ref: externalRef,
    participants: [{ user_id: id }, { user_id: secondUserId }],
    mode: "anonymous" as const,
    policy_id: "anonymous.match.v1",
    metadata: {
      occurred_at: "2026-08-02T15:45:00Z",
    },
  };

  it("accepts a strict, URL-free, two-user creation request", () => {
    expect(ConversationCreationRequestSchema.parse(request)).toEqual(request);
    expect(JSON.stringify(request)).not.toMatch(/dossier|score|reason|url/i);
  });

  it("rejects duplicate users, app-local identity, free-form metadata, and unversioned policies", () => {
    expect(() => ConversationCreationRequestSchema.parse({
      ...request,
      participants: [{ user_id: id }, { user_id: id }],
    })).toThrow();
    expect(() => ConversationCreationRequestSchema.parse({
      ...request,
      participants: [{ user_id: id, local_user_id: "moon-user-1" }, { user_id: secondUserId }],
    })).toThrow();
    expect(() => ConversationCreationRequestSchema.parse({
      ...request,
      metadata: { ...request.metadata, matching_dossier: "private compatibility details" },
    })).toThrow();
    expect(() => ConversationCreationRequestSchema.parse({ ...request, policy_id: "anonymous.match" })).toThrow();
    expect(() => ConversationCreationRequestSchema.parse({ ...request, protocol: 1 })).toThrow();
  });

  it("defines stable created/replayed responses without participant data", () => {
    const response = {
      protocol: 0 as const,
      conversation_id: id,
      external_ref: externalRef,
      mode: "anonymous" as const,
      policy_id: "anonymous.match.v1",
      created_at: "2026-08-02T15:45:01Z",
      replayed: false,
    };
    expect(ConversationCreationResponseSchema.parse(response)).toEqual(response);
    expect(ConversationCreationResponseSchema.parse({ ...response, replayed: true })).toEqual({ ...response, replayed: true });
    expect(() => ConversationCreationResponseSchema.parse({ ...response, participants: request.participants })).toThrow();
  });

  it("serializes semantic identity deterministically and excludes delivery metadata", () => {
    const canonical = serializeConversationCreationFingerprintInput(secondUserId, request);
    const reversed = serializeConversationCreationFingerprintInput(secondUserId.toUpperCase(), {
      ...request,
      idempotency_key: "delivery:moon:retry",
      participants: [...request.participants]
        .reverse()
        .map((participant) => ({ user_id: participant.user_id.toUpperCase() })),
      metadata: { occurred_at: "2026-08-02T16:45:00+01:00" },
    });
    expect(canonical).toBe(reversed);
    expect(canonical).toBe(
      `{"source_app_id":"${secondUserId}","external_ref":{"type":"mutual-match","id":"match:moon:123"},` +
      `"participant_user_ids":["${id}","${secondUserId}"],"mode":"anonymous","policy_id":"anonymous.match.v1"}`,
    );
    expect(createHash("sha256").update(canonical, "utf8").digest("hex")).toMatch(/^[0-9a-f]{64}$/);
    expect(serializeConversationCreationFingerprintInput(secondUserId, {
      ...request,
      policy_id: "anonymous.match.v2",
    })).not.toBe(canonical);
  });

  it("bounds stable errors and keeps audit evidence server-produced", () => {
    const errors = [
      { code: "unauthorized", retryable: false },
      { code: "unsupported_protocol_version", retryable: false },
      { code: "invalid_request", retryable: false },
      { code: "insufficient_scope", retryable: false },
      { code: "policy_not_allowed", retryable: false },
      { code: "participant_not_authorized", retryable: false },
      { code: "participant_unavailable", retryable: false },
      { code: "idempotency_conflict", retryable: false },
      { code: "external_reference_conflict", retryable: false },
      { code: "rate_limited", retryable: true, retry_after_seconds: 30 },
      { code: "conversation_unavailable", retryable: true },
    ] as const;
    expect(ConversationProviderErrorCodeSchema.options).toEqual(errors.map((error) => error.code));
    for (const error of errors) {
      expect(ConversationProviderErrorResponseSchema.parse({ error })).toEqual({ error });
    }

    expect(ConversationProviderErrorResponseSchema.parse({
      error: { code: "participant_unavailable", retryable: false },
    })).toEqual({ error: { code: "participant_unavailable", retryable: false } });
    expect(ConversationProviderErrorResponseSchema.parse({
      error: { code: "invalid_request", retryable: false, fields: { participants: ["must contain two users"] } },
    })).toMatchObject({ error: { code: "invalid_request", retryable: false } });
    expect(ConversationProviderErrorResponseSchema.parse({
      error: { code: "rate_limited", retryable: true, retry_after_seconds: 30 },
    })).toMatchObject({ error: { code: "rate_limited", retryable: true } });
    expect(() => ConversationProviderErrorResponseSchema.parse({
      error: { code: "rate_limited", retryable: true },
    })).toThrow();
    expect(() => ConversationProviderErrorResponseSchema.parse({
      error: { code: "participant_unavailable", retryable: true },
    })).toThrow();
    expect(() => ConversationProviderErrorResponseSchema.parse({
      error: {
        code: "participant_unavailable",
        retryable: false,
        fields: { participants: ["first user is blocked"] },
      },
    })).toThrow();
    expect(() => ConversationProviderErrorResponseSchema.parse({
      error: { code: "user_not_found", retryable: false },
    })).toThrow();

    const audit = {
      event_id: id,
      source_app_id: secondUserId,
      credential_id: "4a2d2820-577e-4093-a1c4-569395f8309a",
      idempotency_key: request.idempotency_key,
      external_ref: externalRef,
      source_occurred_at: request.metadata.occurred_at,
      request_fingerprint: "a".repeat(64),
      conversation_id: id,
      outcome: "created" as const,
      recorded_at: "2026-08-02T15:45:01Z",
    };
    expect(ConversationCreationAuditSchema.parse(audit)).toEqual(audit);
    expect(() => ConversationCreationAuditSchema.parse({ ...audit, participant_user_ids: request.participants })).toThrow();
  });
});

describe("specialist SSE events", () => {
  const events: SpecialistEvent[] = [
    { event: "delta", data: { text: "Hi" } },
    { event: "message.complete", data: { message_id: "message-1", text: "Hi" } },
    {
      event: "artifact",
      data: {
        artifact_id: "artifact-1",
        type: "reading",
        title: "Reading",
        url: "https://example.com/reading",
        status: "ready",
        accent: "gray",
      },
    },
    { event: "introduction.offer", data: { target: "ben", reason: "Career question", context_summary: "Considering a role change." } },
    { event: "action.request", data: { action_id: "action-1", kind: "calendar", summary: "Create a reminder", params: { day: "Monday" } } },
    { event: "progress", data: { label: "Preparing report", detail: "Reading source files", state: "running", progress_id: "report-1" } },
    { event: "typing", data: {} },
    { event: "intake_required", data: {} },
    { event: "error", data: { code: "upstream_timeout", message: "Try again", retryable: true } },
  ];

  it.each(events)("round-trips $event", (event) => {
    expect(parseSpecialistEvent(serializeSpecialistEvent(event))).toEqual(event);
  });

  it("rejects unknown event names", () => {
    expect(() => SpecialistEventSchema.parse({ event: "unknown", data: {} })).toThrow();
  });

  it("rejects invalid progress state and missing progress ids", () => {
    expect(() => SpecialistEventSchema.parse({
      event: "progress",
      data: { label: "Preparing report", state: "waiting", progress_id: "report-1" },
    })).toThrow();
    expect(() => SpecialistEventSchema.parse({
      event: "progress",
      data: { label: "Preparing report", state: "running" },
    })).toThrow();
  });
});
