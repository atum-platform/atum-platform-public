// @vitest-environment node
import { afterEach, describe, expect, it, vi } from "vitest";

import type { SharedMemoryEntry } from "@atum/protocol";

vi.mock("server-only", () => ({}));
vi.mock("../server", () => ({
  getSpecialistServiceConfig: async (specialist: string, _service: unknown, pinnedVersionId?: string | null) => (
    specialist === "troly" ? {
      kind: "internal" as const,
      appId: "6f0904bc-d934-4b4a-950f-68b115227c78",
      appVersionId: pinnedVersionId ?? "c1971acb-cf90-4e85-bc35-7253d1e0d88c",
      registration: { ordinaryProfile: "atum.turn/1", memoryContext: "not_supplied" },
      specialist: { id: "troly", protocolCapabilities: ["response.streaming", "actions.confirm"], sharedMemoryCategories: [] },
    } : null
  ),
  specialistEndpoint: (baseUrl: URL, pathname: string) => new URL(pathname, baseUrl),
}));
const capture = vi.hoisted(() => ({ turnRequests: [] as unknown[] }));
vi.mock("../troly-adapter", () => ({
  runInternalTroly: async function* (input: { request: unknown }) {
    capture.turnRequests.push(input.request);
    yield {
      event: "action.request",
      data: {
        action_id: "machine.repository.test",
        kind: "machine.repository.test",
        summary: "Run repository tests",
        details: [{ label: "Suite", value: "All tests" }],
        params: { suite: "all" },
        risk: { domain: "machine", reversible: true, cancellable: true },
        expires_at: "2026-08-10T07:00:00.000Z",
      },
    };
    yield { event: "message.complete", data: { message_id: firstId, text: "Ready for approval" } };
  },
}));

import {
  mapOwnerMemorySelections,
  processSpecialistTurnJob,
  type SpecialistTurnJob,
} from "../dispatch";

const firstId = "23ecef00-3d3b-41ef-9e44-802dca41dc14";
const secondId = "cdb13b10-c411-4dd0-9f8a-c4e28fddae9b";
const firstAppId = "6f0904bc-d934-4b4a-950f-68b115227c78";
const secondAppId = "32cf5432-7ae0-4a11-82bf-24f084cd0f91";
const selectedAt = "2026-08-10T06:20:00.000Z";

const sharedMemory: SharedMemoryEntry[] = [
  {
    entry_id: firstId,
    content: "Moon ghi nhớ điều thứ nhất.",
    category: "career",
    sensitivity: "normal",
    source: { specialist: "moon", kind: "user_stated", date: "2026-08-09" },
    grant_version: 1,
  },
  {
    entry_id: secondId,
    content: "Ứng dụng khác ghi nhớ điều thứ hai.",
    category: "preference",
    sensitivity: "normal",
    source: { specialist: "other", kind: "inferred", date: "2026-08-08" },
    grant_version: 2,
  },
];

const origins = [
  {
    entry_id: firstId,
    source_app_id: firstAppId,
    source_app_name: "Moon 🌙",
    recorded_at: "2026-08-09T10:00:00.123Z",
  },
  {
    entry_id: secondId,
    source_app_id: secondAppId,
    source_app_name: "Ứng dụng khác",
    recorded_at: "2026-08-08T09:00:00.456Z",
  },
];

function query(result: { data: unknown }) {
  const builder: Record<string, unknown> = {};
  for (const method of ["select", "eq", "contains", "limit"]) builder[method] = () => builder;
  builder.maybeSingle = async () => result;
  builder.then = (resolve: (value: unknown) => unknown, reject: (reason: unknown) => unknown) =>
    Promise.resolve(result).then(resolve, reject);
  return builder;
}

type RpcCall = { name: string; args: Record<string, unknown> | undefined };

function actionService(
  rpcCalls: RpcCall[],
  context: { sharedMemory: SharedMemoryEntry[]; memoryOrigins?: unknown } = {
    sharedMemory: sharedMemory.slice(0, 1),
    memoryOrigins: origins.slice(0, 1),
  },
) {
  let messageQuery = 0;
  return {
    schema: () => ({
      from: (table: string) => {
        if (table === "messages") {
          messageQuery += 1;
          return messageQuery === 1
            ? query({ data: {
                id: firstId,
                content: "Please test the repository",
                sender_type: "user",
                sender_id: firstAppId,
                created_at: "2026-08-10T06:00:00.000Z",
                recalled_at: null,
                metadata: { locale: "en" },
              } })
            : query({ data: null });
        }
        if (table === "conversation_participants") return query({ data: [
          { participant_type: "user", user_id: firstAppId, specialist: null },
          { participant_type: "specialist", user_id: null, specialist: "troly" },
        ] });
        if (table === "conversations") return query({ data: {
          id: "f594f837-5095-4f16-9994-ea7b29a92c7a", user_id: firstAppId, specialist: "troly", mode: "normal",
          conversation_participants: [
            { participant_type: "user", user_id: firstAppId, specialist: null, left_at: null },
            { participant_type: "specialist", user_id: null, specialist: "troly", left_at: null },
          ],
        } });
        if (table === "handles") return query({ data: { display_name: "Minh" } });
        throw new Error(`unexpected table ${table}`);
      },
      rpc: async (name: string, args?: Record<string, unknown>) => {
        rpcCalls.push({ name, args });
        if (name === "load_specialist_turn_context") return {
          data: {
            shared_memory: context.sharedMemory,
            ...("memoryOrigins" in context ? { memory_origins: context.memoryOrigins } : {}),
            handoff: null,
            memory_truncated: false,
          },
          error: null,
        };
        if (name === "persist_specialist_turn_reply_with_action" || name === "persist_specialist_turn_reply") return {
          data: { state: "completed", reply_id: secondId },
          error: null,
        };
        return { data: true, error: null };
      },
    }),
  };
}

function largeMemory(contentScalars: number) {
  const entries: SharedMemoryEntry[] = [];
  const projected: typeof origins = [];
  for (let counter = 1; counter <= 50; counter += 1) {
    const entryId = `44000000-0000-4000-8000-${String(counter).padStart(12, "0")}`;
    entries.push({
      ...sharedMemory[0]!,
      entry_id: entryId,
      content: "x".repeat(contentScalars),
    });
    projected.push({
      entry_id: entryId,
      source_app_id: firstAppId,
      source_app_name: "M".repeat(80),
      recorded_at: "2026-08-09T10:00:00.123Z",
    });
  }
  return { entries, projected };
}

afterEach(() => {
  capture.turnRequests.length = 0;
  delete process.env.ATUM_ACTION_OWNER_USER_IDS;
  delete process.env.ATUM_ACTIONS_ENABLED;
});

describe("specialist memory-origin mapping", () => {
  it("joins the host-only projection by entry ID instead of array position", () => {
    expect(mapOwnerMemorySelections(sharedMemory, [...origins].reverse(), selectedAt)).toEqual([
      {
        content: sharedMemory[0]!.content,
        provenance: {
          source: "owner_memory",
          source_id: firstId,
          selected_at: selectedAt,
          source_app_id: firstAppId,
          source_app_name: "Moon 🌙",
          recorded_at: "2026-08-09T10:00:00.123Z",
        },
      },
      {
        content: sharedMemory[1]!.content,
        provenance: {
          source: "owner_memory",
          source_id: secondId,
          selected_at: selectedAt,
          source_app_id: secondAppId,
          source_app_name: "Ứng dụng khác",
          recorded_at: "2026-08-08T09:00:00.456Z",
        },
      },
    ]);
  });

  it("fails closed on missing, extra, or duplicate entry projections", () => {
    expect(() => mapOwnerMemorySelections(sharedMemory, origins.slice(0, 1), selectedAt))
      .toThrow("shared_context_origin_invalid");
    expect(() => mapOwnerMemorySelections(sharedMemory.slice(0, 1), origins, selectedAt))
      .toThrow("shared_context_origin_invalid");
    expect(() => mapOwnerMemorySelections(sharedMemory, [origins[0], origins[0]], selectedAt))
      .toThrow("shared_context_origin_invalid");
  });

  it("rejects partial or widened database projection objects", () => {
    const partial = { ...origins[0] } as Record<string, string>;
    delete partial.source_app_name;
    expect(() => mapOwnerMemorySelections(sharedMemory.slice(0, 1), [partial], selectedAt))
      .toThrow("shared_context_origin_invalid");
    expect(() => mapOwnerMemorySelections(sharedMemory.slice(0, 1), [{
      ...origins[0],
      source_date: "2020-01-02",
    }], selectedAt)).toThrow("shared_context_origin_invalid");
  });

  it("fails closed instead of collapsing wire-invalid non-owner origins to the owner band", () => {
    expect(() => mapOwnerMemorySelections(sharedMemory.slice(0, 1), [{
      ...origins[0],
      source_app_id: "00000000-0000-0000-0000-000000000000",
    }], selectedAt)).toThrow("shared_context_origin_invalid");
    expect(() => mapOwnerMemorySelections(sharedMemory.slice(0, 1), [{
      ...origins[0],
      recorded_at: "2026-08-09",
    }], selectedAt)).toThrow("shared_context_origin_invalid");
    expect(() => mapOwnerMemorySelections(sharedMemory.slice(0, 1), [{
      ...origins[0],
      source_app_name: "Moon\u202eexe",
    }], selectedAt)).toThrow("shared_context_origin_invalid");
    expect(() => mapOwnerMemorySelections(sharedMemory.slice(0, 1), [{
      ...origins[0],
      source_app_name: ` ${"M".repeat(80)} `,
    }], selectedAt)).toThrow("shared_context_origin_invalid");
    expect(() => mapOwnerMemorySelections(sharedMemory.slice(0, 1), [{
      ...origins[0],
      source_app_name: "Gia đình 👨‍👩‍👧",
    }], selectedAt)).toThrow("shared_context_origin_invalid");
    expect(() => mapOwnerMemorySelections([{
      ...sharedMemory[0]!,
      content: " padded memory",
    }], origins.slice(0, 1), selectedAt)).toThrow("shared_context_origin_invalid");
    expect(() => mapOwnerMemorySelections([{
      ...sharedMemory[0]!,
      content: "🌙".repeat(1_500),
    }], origins.slice(0, 1), selectedAt)).toThrow("shared_context_origin_invalid");
    expect(mapOwnerMemorySelections([{
      ...sharedMemory[0]!,
      content: "🌙".repeat(1_000),
    }], origins.slice(0, 1), selectedAt)[0]?.content).toBe("🌙".repeat(1_000));
  });

  it("normalizes a registry name to NFC and rejects a shell-ahead-of-database origin gap", () => {
    const normalized = mapOwnerMemorySelections(sharedMemory.slice(0, 1), [{
      ...origins[0],
      source_app_name: "Ứng dụng Việt".normalize("NFD"),
    }], selectedAt);
    expect((normalized[0]?.provenance as Record<string, unknown>).source_app_name)
      .toBe("Ứng dụng Việt".normalize("NFC"));

    expect(() => mapOwnerMemorySelections(sharedMemory.slice(0, 1), undefined, selectedAt))
      .toThrow("shared_context_origin_invalid");
    expect(mapOwnerMemorySelections([], undefined, selectedAt)).toEqual([]);
  });

  it("withholds an action rather than dropping non-owner origins at the durable JSON budget", () => {
    const { entries, projected } = largeMemory(950);
    expect(() => mapOwnerMemorySelections(entries, projected, selectedAt))
      .toThrow("action_context_too_large");
  });

  it("persists the mapped origin in durable owner memory without widening the provider turn", async () => {
    const rpcCalls: RpcCall[] = [];
    process.env.ATUM_ACTION_OWNER_USER_IDS = firstAppId;
    process.env.ATUM_ACTIONS_ENABLED = "true";
    const job: SpecialistTurnJob = {
      id: secondId,
      source_message_id: firstId,
      conversation_id: "f594f837-5095-4f16-9994-ea7b29a92c7a",
      user_id: firstAppId,
      app_id: firstAppId,
      specialist: "troly",
      attempts: 1,
      lease_token: "7502fbdf-92c8-425b-825c-13337c516cbd",
      invocation_app_version_id: "c1971acb-cf90-4e85-bc35-7253d1e0d88c",
    };

    await expect(processSpecialistTurnJob(actionService(rpcCalls) as never, job)).resolves.toBe("completed");

    const persisted = rpcCalls.find((call) => call.name === "persist_specialist_turn_reply_with_action")?.args;
    expect(persisted?.target_owner_memory).toEqual([{
      content: sharedMemory[0]!.content,
      provenance: expect.objectContaining({
        source: "owner_memory",
        source_id: firstId,
        source_app_id: firstAppId,
        source_app_name: "Moon 🌙",
        recorded_at: "2026-08-09T10:00:00.123Z",
      }),
    }]);
    expect(capture.turnRequests).toHaveLength(1);
    expect((capture.turnRequests[0] as { context: { shared_memory: unknown } }).context.shared_memory)
      .toEqual(sharedMemory.slice(0, 1));

  });

  it("persists the assistant reply without an action when legacy evidence exceeds the budget", async () => {
    const rpcCalls: RpcCall[] = [];
    const { entries, projected } = largeMemory(1_150);
    process.env.ATUM_ACTION_OWNER_USER_IDS = firstAppId;
    process.env.ATUM_ACTIONS_ENABLED = "true";
    const job: SpecialistTurnJob = {
      id: secondId,
      source_message_id: firstId,
      conversation_id: "f594f837-5095-4f16-9994-ea7b29a92c7a",
      user_id: firstAppId,
      app_id: firstAppId,
      specialist: "troly",
      attempts: 1,
      lease_token: "7502fbdf-92c8-425b-825c-13337c516cbd",
      invocation_app_version_id: "c1971acb-cf90-4e85-bc35-7253d1e0d88c",
    };

    await expect(processSpecialistTurnJob(
      actionService(rpcCalls, { sharedMemory: entries, memoryOrigins: projected }) as never,
      job,
    )).resolves.toBe("completed");
    expect(rpcCalls.some((call) => call.name === "persist_specialist_turn_reply")).toBe(true);
    expect(rpcCalls.some((call) => call.name === "persist_specialist_turn_reply_with_action")).toBe(false);
    expect(rpcCalls.find((call) => call.name === "persist_specialist_turn_reply")?.args?.reply_text)
      .toContain("complete context evidence exceeds the safety limit");
  });
});
