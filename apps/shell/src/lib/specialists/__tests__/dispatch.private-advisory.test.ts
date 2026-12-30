// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { TurnAdvisoryRequestSchema } from "@atum/protocol";

vi.mock("server-only", () => ({}));
const registration = vi.hoisted(() => ({ andyEnabled: true }));
vi.mock("../server", () => ({
  getSpecialistServiceConfig: async (specialist: string, _service: unknown, pinnedVersionId?: string | null) => {
    const appId = specialist === "moon"
      ? "92000000-0000-4000-8000-000000000009"
      : specialist === "andy" && registration.andyEnabled
        ? "00000000-0000-4000-8000-000000000003"
        : null;
    return appId && pinnedVersionId ? {
      kind: "remote" as const, baseUrl: new URL(`https://${specialist}.example`), token: `${specialist}-secret`,
      appId, appVersionId: pinnedVersionId,
      registration: { ordinaryProfile: "atum.turn-memory/1", memoryContext: "not_supplied" },
      specialist: { id: specialist, protocolCapabilities: ["response.streaming", "panel.artifact", "panel.embed"], sharedMemoryCategories: [] },
    } : null;
  },
  specialistEndpoint: (baseUrl: URL, pathname: string) => new URL(pathname, baseUrl),
}));
vi.mock("@/lib/provider-http", async original => ({
  ...(await original<typeof import("../../provider-http")>()),
  providerFetch: (url: URL, init?: RequestInit) => globalThis.fetch(url, init),
}));

import { dispatchNextPrivateAdvisorySpecialist, processPrivateAdvisorySpecialistJob, type PrivateAdvisorySpecialistJob } from "../dispatch";

const job: PrivateAdvisorySpecialistJob = {
  id: "92000000-0000-4000-8000-000000000006",
  lease_token: "92000000-0000-4000-8000-000000000008",
  conversation_id: "92000000-0000-4000-8000-000000000001",
};

const subject = {
  subject_id: `ps_${"a".repeat(43)}`,
  installation_id: "92000000-0000-4000-8000-000000000007",
  link_epoch: 1,
  locale: "en",
  display_name: "Owner",
};

function preflight() {
  return {
    turn_id: job.id,
    conversation_id: job.conversation_id,
    request: { message_id: "92000000-0000-4000-8000-000000000002", text: "Please help", locale: "en" },
    round: { id: "92000000-0000-4000-8000-000000000003", slot: 1 },
    audience_revision: 1,
    target: { type: "specialist", id: "moon" },
    subject,
    context: {
      context_revision: 3,
      invalidations: [],
      messages: [{
        id: "92000000-0000-4000-8000-000000000002", version: 1, sequence: 1,
        speaker: { kind: "owner", id: "92000000-0000-4000-8000-000000000004" }, text: "Please help",
      }],
      watermark: { sequence: 1, message_id: "92000000-0000-4000-8000-000000000002" },
      ignored_private_memory: "MUST_NOT_LEAK",
    },
  };
}

function service(value = preflight()) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  return {
    calls,
    schema: () => ({
      from: (table: string) => {
        if (table !== "private_advisory_turn_jobs") throw new Error("advisory dispatch must use the preflight only");
        const appId = value.target?.id === "andy" ? "00000000-0000-4000-8000-000000000003" : "92000000-0000-4000-8000-000000000009";
        const builder: Record<string, unknown> = {};
        for (const method of ["select", "eq"]) builder[method] = () => builder;
        builder.maybeSingle = async () => ({ data: { invocation_app_version_id: "92000000-0000-4000-8000-000000000010", app_id: appId }, error: null });
        return builder;
      },
      rpc: async (name: string, args: Record<string, unknown>) => {
        calls.push({ name, args });
        if (name === "preflight_private_advisory_turn_job") return { data: value, error: null };
        if (name === "freeze_private_advisory_turn_request") return { data: args.request_payload, error: null };
        if (name === "persist_private_advisory_turn_reply") return { data: { state: "completed" }, error: null };
        if (name === "fail_private_advisory_turn_job") return { data: { state: "failed" }, error: null };
        throw new Error(`unexpected RPC ${name}`);
      },
    }),
  };
}

describe("private advisory specialist dispatch", () => {
  it("claims one eligible slot with both owner and room filters and leaves an empty round untouched", async () => {
    const rpc = vi.fn().mockResolvedValue({ data: [], error: null });
    const owner = "92000000-0000-4000-8000-000000000004";
    await expect(dispatchNextPrivateAdvisorySpecialist({ schema: () => ({ rpc }) } as never, owner, job.conversation_id)).resolves.toBe("empty");
    expect(rpc).toHaveBeenCalledExactlyOnceWith("claim_private_advisory_specialist_jobs", {
      batch_size: 1, lease_seconds: 150, requested_owner_user_id: owner, requested_conversation_id: job.conversation_id,
    });
  });
  beforeEach(() => {
    registration.andyEnabled = true;
  });

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it("freezes and sends the strict advisory envelope, then persists negotiated artifact references", async () => {
    const sent: unknown[] = [];
    vi.stubGlobal("fetch", vi.fn(async (_url: URL, init?: RequestInit) => {
      sent.push(JSON.parse(String(init?.body)));
      return new Response([
        "event: artifact\ndata: {\"artifact_id\":\"reading-1\",\"type\":\"reading\",\"title\":\"Chart\",\"url\":\"https://moon.example/embed\",\"status\":\"ready\",\"embed\":{\"url\":\"https://moon.example/embed\",\"kind\":\"interactive_view\",\"expires_at\":\"2026-09-07T00:00:00Z\"}}\n\n",
        `event: message.complete\ndata: {"message_id":"${job.id}","text":"Here is the reading."}\n\n`,
      ].join(""), { headers: { "atum-protocol-version": "0" } });
    }));
    const fake = service();

    await expect(processPrivateAdvisorySpecialistJob(fake as never, job)).resolves.toBe("completed");
    expect(sent).toHaveLength(1);
    expect(TurnAdvisoryRequestSchema.parse(sent[0])).toMatchObject({
      profile: "atum.turn-advisory/1", turn_id: job.id, conversation_id: job.conversation_id,
      subject, request: { text: "Please help" }, context: { advisor: { kind: "specialist", id: "moon" }, context_revision: 3 },
    });
    expect(JSON.stringify(sent[0])).not.toContain("MUST_NOT_LEAK");
    const persisted = fake.calls.find((call) => call.name === "persist_private_advisory_turn_reply");
    expect(persisted?.args.resource_refs).toEqual([{
      kind: "artifact", resource_id: "reading-1", type: "reading", title: "Chart", status: "ready",
    }]);
    expect(fake.calls.map((call) => call.name)).toEqual([
      "preflight_private_advisory_turn_job", "freeze_private_advisory_turn_request", "persist_private_advisory_turn_reply",
    ]);
  });
  it.each([true, false])("uses Andy only while its approved version registration is enabled (%s)", async (enabled) => {
    registration.andyEnabled = enabled;
    const fetch = vi.fn(async (url: URL, init?: RequestInit) => {
      expect(url.toString()).toBe("https://andy.example/api/atum/turn");
      expect(new Headers(init?.headers).get("authorization")).toBe("Bearer andy-secret");
      expect(TurnAdvisoryRequestSchema.parse(JSON.parse(String(init?.body))).context.advisor.id).toBe("andy");
      return new Response(`event: message.complete\ndata: {"message_id":"${job.id}","text":"Andy reply"}\n\n`, { headers: { "atum-protocol-version": "0" } });
    });
    vi.stubGlobal("fetch", fetch);
    const fake = service({ ...preflight(), target: { type: "specialist", id: "andy" } });
    await expect(processPrivateAdvisorySpecialistJob(fake as never, job)).resolves.toBe(enabled ? "completed" : "failed");
    expect(fetch).toHaveBeenCalledTimes(enabled ? 1 : 0);
  });

});
