// @vitest-environment node
import { createClient } from "@supabase/supabase-js";
import { TurnRequestSchema } from "@atum/protocol";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
vi.mock("../server", () => ({
  getSpecialistServiceConfig: async (specialist: string, _service: unknown, pinnedVersionId?: string | null) => (
    specialist === "troly" ? {
      kind: "internal" as const,
      appId: "00000000-0000-4000-8000-000000000001",
      appVersionId: pinnedVersionId ?? "00000000-0000-4000-8000-000000000001",
      registration: { ordinaryProfile: "atum.turn/1", memoryContext: "not_supplied" },
      specialist: { id: "troly", protocolCapabilities: ["response.streaming", "actions.confirm"], sharedMemoryCategories: [] },
    } : null
  ),
  specialistEndpoint: (baseUrl: URL, pathname: string) => new URL(pathname, baseUrl),
}));

import { processSpecialistTurnJob, type SpecialistTurnJob } from "../dispatch";
import { runInternalTroly } from "../troly-adapter";
import { loadTurnContextPolicy } from "../turn-context-policy";

const userId = "10000000-0000-4000-8000-000000000001";
const peerId = "10000000-0000-4000-8000-000000000002";
const conversationId = "10000000-0000-4000-8000-000000000003";
const messageId = "10000000-0000-4000-8000-000000000004";
const invocation = "Please answer this invocation.";
const privateMemory = "OWNER_PRIVATE_MEMORY_CANARY";
const peerHistory = "PEER_HISTORY_CANARY";
const ownerHistory = "OWNER_HISTORY_CANARY";
const handleSecret = "PRIVATE_ASSISTANT_NAME_CANARY";
const user = { participant_type: "user", user_id: userId, specialist: null };
const specialist = { participant_type: "specialist", user_id: null, specialist: "troly" };
const peer = { participant_type: "user", user_id: peerId, specialist: null };
const job: SpecialistTurnJob = {
  id: "10000000-0000-4000-8000-000000000005", source_message_id: messageId,
  conversation_id: conversationId, user_id: userId, app_id: "00000000-0000-4000-8000-000000000001",
  specialist: "troly", attempts: 1, lease_token: "10000000-0000-4000-8000-000000000006",
  invocation_app_version_id: null,
};

function fixture(options: {
  kind?: string | null; privatePair?: boolean; classificationError?: boolean;
  members?: Record<string, unknown>[]; conversation?: Record<string, unknown> | null;
} = {}) {
  const reads: URL[] = [];
  const writes: Array<{ name: string; body: unknown }> = [];
  const members = options.members ?? (options.privatePair ? [user, specialist] : [user, peer, specialist]);
  // Real Supabase SDK over a deterministic PostgREST transport. These seeded
  // rows are available if the actual adapter attempts a history/memory read.
  const databaseFetch = vi.fn<typeof fetch>(async (input, init) => {
    const url = new URL(input instanceof Request ? input.url : String(input));
    const table = url.pathname.split("/").at(-1)!;
    if (url.pathname.includes("/rpc/")) {
      writes.push({ name: table, body: JSON.parse(String(init?.body)) });
      const data = table === "load_specialist_turn_context"
        ? { shared_memory: [], memory_origins: [], handoff: null }
        : table === "persist_specialist_turn_reply" ? { state: "completed", reply_id: messageId } : true;
      return Response.json(data);
    }
    reads.push(url);
    let rows: unknown[];
    if (table === "conversations") {
      if (options.classificationError) return Response.json({ message: "classification unavailable" }, { status: 503 });
      rows = options.conversation === null ? [] : [{
        id: conversationId, mode: "normal", user_id: userId,
        specialist: options.privatePair ? "troly" : null,
        ...(options.kind !== undefined ? { kind: options.kind } : {}),
        conversation_participants: members, ...options.conversation,
      }];
    } else if (table === "conversation_participants") rows = members;
    else if (table === "handles") rows = [{ display_name: "A", assistant_name: handleSecret, assistant_naming_state: "done" }];
    else if (table === "memory_entries") rows = [{ category: "fact", content: privateMemory, source_specialist: "troly", source_kind: "user_stated" }];
    else if (table === "messages") {
      rows = url.searchParams.has("metadata") ? [] : url.searchParams.has("order") ? [{
        id: peerId, sender_type: "user", sender_id: options.privatePair ? userId : peerId,
        content: options.privatePair ? ownerHistory : peerHistory, created_at: "2026-09-04T00:00:00Z",
      }] : [{
        id: messageId, sender_type: "user", sender_id: userId, content: invocation,
        recalled_at: null, metadata: { locale: "en" }, created_at: "2026-09-05T00:00:00Z",
      }];
    } else throw new Error(`Unexpected table: ${table}`);
    const accept = new Headers(init?.headers).get("accept");
    return Response.json(accept?.includes("vnd.pgrst.object") ? rows[0] : rows);
  });
  const service = createClient("http://127.0.0.1:55321", "synthetic-test-key", {
    auth: { persistSession: false, autoRefreshToken: false }, global: { fetch: databaseFetch },
  });
  return { service, reads, writes };
}

const modelRequests: Record<string, unknown>[] = [];

beforeEach(() => {
  modelRequests.length = 0;
  vi.stubEnv("GEMINI_API_KEY", "synthetic-test-key");
  // Exercise the actual adapter, runner, prompt builder and Gemini serializer.
  // Only the external provider's HTTP response is replaced.
  vi.stubGlobal("fetch", vi.fn<typeof fetch>(async (_input, init) => {
    modelRequests.push(JSON.parse(String(init?.body)));
    return new Response(`data: ${JSON.stringify({ candidates: [{ content: { role: "model", parts: [{ text: "Invocation answered." }] } }] })}\n\n`, {
      headers: { "content-type": "text/event-stream" },
    });
  }));
});

afterEach(() => { vi.unstubAllGlobals(); vi.unstubAllEnvs(); });

function expectNoPrivateReads(f: ReturnType<typeof fixture>) {
  expect(f.reads.filter((url) => url.pathname.endsWith("/memory_entries"))).toEqual([]);
  expect(f.reads.filter((url) => url.pathname.endsWith("/messages") && url.searchParams.has("order"))).toEqual([]);
  expect(f.reads.filter((url) => url.pathname.endsWith("/handles") && url.searchParams.get("select")?.includes("assistant_name"))).toEqual([]);
  expect(f.writes.map((call) => call.name)).not.toContain("load_specialist_turn_context");
  expect(f.writes.map((call) => call.name)).not.toContain("load_app_memory_turn_context");
}

describe("addressed-only execution through real context assembly", () => {
  it.each([
    { label: "group", kind: "group" },
    { label: "group with only its owner left", kind: "group", members: [user, specialist] },
    { label: "legacy shared conversation" },
  ])("$label sends only the invocation and never reads history or memory", async ({ label: _label, ...options }) => {
    const f = fixture(options);
    await expect(processSpecialistTurnJob(f.service, job)).resolves.toBe("completed");
    expectNoPrivateReads(f);
    expect(modelRequests).toHaveLength(1);
    expect(modelRequests[0]?.contents).toEqual([{ role: "user", parts: [{ text: invocation }] }]);
    const bytes = JSON.stringify(modelRequests);
    for (const secret of [privateMemory, peerHistory, ownerHistory, handleSecret, userId, peerId]) expect(bytes).not.toContain(secret);
    expect(f.writes.map((call) => call.name)).toContain("persist_specialist_turn_reply");
  });

  it.each([undefined, null, "specialist"])("preserves positively verified owner-only context with kind %s", async (kind) => {
    const f = fixture({ privatePair: true, ...(kind !== undefined ? { kind } : {}) });
    await expect(processSpecialistTurnJob(f.service, job)).resolves.toBe("completed");
    expect(modelRequests).toHaveLength(1);
    const bytes = JSON.stringify(modelRequests);
    expect(bytes).toContain(privateMemory);
    expect(bytes).toContain(ownerHistory);
    expect(bytes).toContain(handleSecret);
    expect(f.writes.map((call) => call.name)).toContain("load_specialist_turn_context");
  });

  it("a classification outage retries without loading context or contacting a provider", async () => {
    const f = fixture({ privatePair: true, classificationError: true });
    await expect(processSpecialistTurnJob(f.service, job)).resolves.toBe("failed");
    expectNoPrivateReads(f);
    expect(modelRequests).toEqual([]);
    expect(f.writes).toEqual([{ name: "fail_specialist_turn_job", body: {
      target_job_id: job.id, target_lease_token: job.lease_token,
      error_code: "context_policy_unavailable", retryable: true,
    } }]);
  });

  it("an omitted adapter policy cannot fall back to private context", async () => {
    const f = fixture({ privatePair: true });
    const request = TurnRequestSchema.parse({
      protocol: 0, turn_id: messageId, conversation_id: conversationId,
      user: { id: userId, locale: "en", display_name: "A" },
      message: { text: invocation, attachments: [] },
      context: { channel: "atum", client: "web", capabilities: { version: 1, enabled: [] } },
    });
    for await (const _event of runInternalTroly({ request, messageId, service: f.service })) { /* drain */ }
    expect(f.reads).toEqual([]);
    expect(f.writes).toEqual([]);
    expect(modelRequests[0]?.contents).toEqual([{ role: "user", parts: [{ text: invocation }] }]);
  });
});

describe("positive private-context classification", () => {
  it.each([
    { kind: "group" }, { kind: "direct" }, { kind: "future" }, { conversation: null },
    { conversation: { mode: "anonymous" } }, { conversation: { user_id: peerId } },
    { members: [user, specialist, peer] },
    { members: [user, specialist, { ...peer, left_at: "2026-09-04T00:00:00Z" }] },
    { members: [{ ...user, left_at: "2026-09-04T00:00:00Z" }, specialist] },
    { members: [user] },
  ])("cannot authorize private context for %j", async (options) => {
    const f = fixture({ privatePair: true, ...options });
    await expect(loadTurnContextPolicy(f.service, { conversationId, userId, specialist: "troly" })).resolves.toBe("addressed_only");
    expect(f.reads).toHaveLength(1);
    expect(f.reads[0]?.searchParams.get("select")).toBe("*,conversation_participants(*)");
  });
});
