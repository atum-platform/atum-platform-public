// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { TurnRoomRequestSchema, TurnSharedGroupRequestSchema } from "@atum/protocol";

vi.mock("server-only", () => ({}));
const registration = vi.hoisted(() => ({ andyEnabled: true }));
vi.mock("../server", () => ({
  getSpecialistServiceConfig: async (specialist: string, _service: unknown, pinnedVersionId?: string | null) => {
    const appId = specialist === "moon"
      ? "91000000-0000-4000-8000-000000000009"
      : specialist === "andy" && registration.andyEnabled
        ? "00000000-0000-4000-8000-000000000003"
        : null;
    return appId && pinnedVersionId ? {
      kind: "remote" as const, baseUrl: new URL(`https://${specialist}.example`), token: `${specialist}-secret`,
      appId, appVersionId: pinnedVersionId,
      registration: { ordinaryProfile: "atum.turn-memory/1", memoryContext: "not_supplied" },
      specialist: { id: specialist, protocolCapabilities: ["response.streaming"], sharedMemoryCategories: [] },
    } : null;
  },
  specialistEndpoint: (baseUrl: URL, pathname: string) => new URL(pathname, baseUrl),
}));
vi.mock("@/lib/provider-http", async original => ({
  ...(await original<typeof import("../../provider-http")>()),
  providerFetch: (url: URL, init?: RequestInit) => globalThis.fetch(url, init),
}));

import { processAddressedRoomJob, type AddressedRoomJob } from "../dispatch";

const job: AddressedRoomJob = {
  id: "91000000-0000-4000-8000-000000000006",
  lease_token: "91000000-0000-4000-8000-000000000008",
  conversation_id: "91000000-0000-4000-8000-000000000001",
};

const subject = {
  subject_id: `ps_${"a".repeat(43)}`,
  installation_id: "91000000-0000-4000-8000-000000000007",
  link_epoch: 1,
  locale: "en",
  display_name: "Member A",
};

function service(preflight: Record<string, unknown>) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  return {
    calls,
    schema: () => ({
      // The claimed job pin is the only permitted table read; room context comes from preflight.
      from: (table: string) => {
        if (table !== "addressed_turn_jobs") throw new Error("room dispatch must not read private context");
        const pin = { invocation_app_version_id: "91000000-0000-4000-8000-000000000010", app_id: preflight.app_id };
        const builder: Record<string, unknown> = {};
        for (const method of ["select", "eq"]) builder[method] = () => builder;
        builder.maybeSingle = async () => ({ data: pin, error: null });
        return builder;
      },
      rpc: async (name: string, args: Record<string, unknown>) => {
        calls.push({ name, args });
        if (name === "preflight_addressed_turn_job") return { data: preflight, error: null };
        if (name === "persist_addressed_turn_reply") return { data: { state: "completed" }, error: null };
        if (name === "fail_addressed_turn_job") return { data: { state: "failed" }, error: null };
        throw new Error(`unexpected RPC ${name}`);
      },
    }),
  };
}

describe("room specialist dispatch", () => {
  beforeEach(() => {
    registration.andyEnabled = true;
  });

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it("sends only the strict room envelope and persists the canonical provider reply", async () => {
    const sent: unknown[] = [];
    vi.stubGlobal("fetch", vi.fn(async (_url: URL, init?: RequestInit) => {
      sent.push(JSON.parse(String(init?.body)));
      return new Response([
        "event: delta\ndata: {\"text\":\"Hello\"}\n\n",
        `event: message.complete\ndata: {"message_id":"${job.id}","text":"Hello"}\n\n`,
      ].join(""), { headers: { "atum-protocol-version": "0" } });
    }));
    const fake = service({
      content: "@Moon help",
      quoted_content: "Explicitly shared message",
      invocation_kind: "mention",
      target_type: "specialist",
      specialist_id: "moon",
      app_id: "91000000-0000-4000-8000-000000000009",
      context_policy: "addressed_only",
      subject,
      // These private sentinels are intentionally ignored if a future RPC
      // accidentally returns them: the envelope is closed and built by name.
      private_memory: "PRIVATE_MEMORY_CANARY",
      history: "HISTORY_CANARY",
    });

    await expect(processAddressedRoomJob(fake as never, job)).resolves.toBe("completed");
    expect(sent).toHaveLength(1);
    expect(TurnRoomRequestSchema.parse(sent[0])).toEqual({
      profile: "atum.turn-room/1",
      turn_id: job.id,
      conversation_id: job.conversation_id,
      subject,
      invocation: { kind: "mention", text: "@Moon help" },
      quote: { text: "Explicitly shared message" },
      context: {
        channel: "atum",
        client: "desktop",
        room: { policy: "addressed_only" },
        capabilities: { version: 1, enabled: [] },
      },
    });
    const bytes = JSON.stringify(sent[0]);
    expect(bytes).not.toContain("PRIVATE_MEMORY_CANARY");
    expect(bytes).not.toContain("HISTORY_CANARY");
    expect(fake.calls.map((call) => call.name)).toEqual([
      "preflight_addressed_turn_job",
      "persist_addressed_turn_reply",
    ]);
  });

  it("sends canonical shared history only through the additive v2 contract", async () => {
    const history = {messages:[{id:job.id,version:1,speaker:{kind:"user",id:"sp_opaque",display_name:"Sam"},text:"Group-only idea"}],watermark:job.id,truncated:false};
    const sent: unknown[]=[];
    vi.stubGlobal("fetch",vi.fn(async (_url,init)=>{
      sent.push(JSON.parse(String(init?.body)));
      return new Response(`event: message.complete\ndata: {"message_id":"${job.id}","text":"OK"}\n\n`,{headers:{"atum-protocol-version":"0"}});
    }));
    const fake=service({content:"@Moon compare",quoted_content:null,invocation_kind:"mention",target_type:"specialist",
      specialist_id:"moon",app_id:"91000000-0000-4000-8000-000000000009",context_policy:"shared_group",subject,
      history, private_memory:"PRIVATE_CANARY"});
    await expect(processAddressedRoomJob(fake as never,job)).resolves.toBe("completed");
    expect(TurnSharedGroupRequestSchema.parse(sent[0]).context.room.history).toEqual(history);
    expect(TurnRoomRequestSchema.safeParse(sent[0]).success).toBe(false);
    expect(JSON.stringify(sent)).not.toContain("PRIVATE_CANARY");
    expect(TurnSharedGroupRequestSchema.safeParse({...sent[0] as object, private_memory:"x"}).success).toBe(false);
    const bad=service({content:"@Moon compare",quoted_content:null,invocation_kind:"mention",target_type:"specialist",
      specialist_id:"moon",app_id:"91000000-0000-4000-8000-000000000009",context_policy:"shared_group",subject,
      history:{...history,messages:[{...history.messages[0],speaker:{...history.messages[0]!.speaker,private_id:"x"}}]}});
    await expect(processAddressedRoomJob(bad as never,job)).resolves.toBe("failed");
    expect(sent).toHaveLength(1);
  });

  it("uses each preflight subject as-is, without loading an account identity", async () => {
    const subjects = [subject, { ...subject, subject_id: `ps_${"b".repeat(43)}`, display_name: "Member B" }];
    const sent: Record<string, unknown>[] = [];
    vi.stubGlobal("fetch", vi.fn(async (_url: URL, init?: RequestInit) => {
      sent.push(JSON.parse(String(init?.body)) as Record<string, unknown>);
      return new Response(`event: message.complete\ndata: {"message_id":"${job.id}","text":"OK"}\n\n`, {
        headers: { "atum-protocol-version": "0" },
      });
    }));
    for (const current of subjects) {
      const fake = service({
        content: "hi", quoted_content: null, invocation_kind: "reply", target_type: "specialist",
        specialist_id: "moon", app_id: "91000000-0000-4000-8000-000000000009",
        context_policy: "addressed_only", subject: current,
      });
      await expect(processAddressedRoomJob(fake as never, job)).resolves.toBe("completed");
    }
    expect(sent.map((request) => (request.subject as { subject_id: string }).subject_id)).toEqual(subjects.map(value => value.subject_id));
  });
  it.each([true, false])("resolves shared Andy through its approved version registration (%s)", async (enabled) => {
    registration.andyEnabled = enabled;
    const fetch = vi.fn(async (url: URL, init?: RequestInit) => {
      expect(url.toString()).toBe("https://andy.example/api/atum/turn");
      const parsed = TurnSharedGroupRequestSchema.parse(JSON.parse(String(init?.body)));
      expect(parsed.subject).toEqual(subject);
      return new Response(`event: message.complete\ndata: {"message_id":"${job.id}","text":"Shared Andy reply"}\n\n`, { headers: { "atum-protocol-version": "0" } });
    });
    vi.stubGlobal("fetch", fetch);
    const fake = service({
      content: "@Andy help", quoted_content: null, invocation_kind: "mention", target_type: "specialist",
      specialist_id: "andy", app_id: "00000000-0000-4000-8000-000000000003", context_policy: "shared_group", subject,
      history: { messages: [{ id: job.id, version: 1, speaker: { kind: "user", id: "sp_opaque", display_name: "Member" }, text: "Group-only" }], watermark: job.id, truncated: false },
    });
    await expect(processAddressedRoomJob(fake as never, job)).resolves.toBe(enabled ? "completed" : "failed");
    expect(fetch).toHaveBeenCalledTimes(enabled ? 1 : 0);
  });

});
