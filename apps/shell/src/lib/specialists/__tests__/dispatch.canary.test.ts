// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { canonicalJson } from "@atum/protocol";

vi.mock("server-only", () => ({}));

const registration = vi.hoisted(() => ({ enabled: true }));
vi.mock("../server", () => ({
  getSpecialistServiceConfig: async (specialist: string, _service: unknown, pinnedVersionId?: string | null) => (
    registration.enabled && specialist === "andy" && pinnedVersionId === "42000000-0000-4000-8000-000000000015"
      ? {
          kind: "remote" as const, baseUrl: new URL("https://andy.example"), token: "andy-secret",
          appId: "42000000-0000-4000-8000-000000000017", appVersionId: pinnedVersionId,
          registration: { ordinaryProfile: "atum.turn-memory/1", memoryContext: "consented" },
          specialist: { id: "andy", protocolCapabilities: ["response.streaming"], sharedMemoryCategories: ["life_event", "relationship", "concern", "health"] },
        }
      : null
  ),
  specialistEndpoint: (baseUrl: URL, pathname: string) => new URL(pathname, baseUrl),
}));
vi.mock("@/lib/provider-http", async original => ({
  ...(await original<typeof import("../../provider-http")>()),
  providerFetch: (url: URL, init?: RequestInit) => globalThis.fetch(url, init),
}));
vi.mock("@/lib/app-registration", () => ({
  resolveAppRegistration: async () => ({ status: "ready", appVersionId: "42000000-0000-4000-8000-000000000015" }),
}));

import { processSpecialistTurnJob, type SpecialistTurnJob } from "../dispatch";

const OWNER_ID = "42000000-0000-4000-8000-000000000001";
const JOB_ID = "42000000-0000-4000-8000-000000000010";
const MESSAGE_ID = "42000000-0000-4000-8000-000000000011";
const CONVERSATION_ID = "42000000-0000-4000-8000-000000000012";
const LEASE_ID = "42000000-0000-4000-8000-000000000013";
const INSTALLATION_ID = "42000000-0000-4000-8000-000000000014";

function job(): SpecialistTurnJob {
  return {
    id: JOB_ID,
    source_message_id: MESSAGE_ID,
    conversation_id: CONVERSATION_ID,
    user_id: OWNER_ID,
    app_id: "42000000-0000-4000-8000-000000000017",
    specialist: "andy",
    attempts: 1,
    lease_token: LEASE_ID,
    invocation_app_version_id: "42000000-0000-4000-8000-000000000015",
  };
}

function query(result: { data: unknown }) {
  const builder: Record<string, unknown> = {};
  for (const method of ["select", "eq", "contains", "limit"]) {
    builder[method] = () => builder;
  }
  builder.maybeSingle = async () => result;
  builder.then = (resolve: (value: unknown) => unknown, reject: (reason: unknown) => unknown) =>
    Promise.resolve(result).then(resolve, reject);
  return builder;
}

type RpcCall = { name: string; args: Record<string, unknown> | undefined };

function service(rpcNames: string[], options: {
  contextError?: { message: string; details?: string; hint?: string };
  rpcCalls?: RpcCall[];
} = {}) {
  let messageQuery = 0;
  return {
    schema: () => ({
      from: (table: string) => {
        if (table === "messages") {
          messageQuery += 1;
          return messageQuery === 1
            ? query({ data: {
                id: MESSAGE_ID, content: "Help me prepare", sender_type: "user", sender_id: OWNER_ID,
                created_at: "2026-08-09T00:00:00Z", recalled_at: null, metadata: { locale: "en" },
              } })
            : query({ data: null });
        }
        if (table === "conversation_participants") return query({ data: [
          { participant_type: "user", user_id: OWNER_ID, specialist: null },
          { participant_type: "specialist", user_id: null, specialist: "andy" },
        ] });
        if (table === "conversations") return query({ data: {
          id: CONVERSATION_ID, user_id: OWNER_ID, specialist: "andy", mode: "normal",
          conversation_participants: [
            { participant_type: "user", user_id: OWNER_ID, specialist: null, left_at: null },
            { participant_type: "specialist", user_id: null, specialist: "andy", left_at: null },
          ],
        } });
        if (table === "handles") return query({ data: { display_name: "Minh" } });
        throw new Error(`unexpected table ${table}`);
      },
      rpc: async (name: string, args?: Record<string, unknown>) => {
        rpcNames.push(name);
        options.rpcCalls?.push({ name, args });
        if (name === "prepare_app_connection_turn") return { data: { state: "linked", pairwise_subject: `ps_${"a".repeat(43)}`, installation_id: INSTALLATION_ID, link_epoch: 1, available: true, readiness: "ready" }, error: null };
        if (name === "load_app_memory_turn_context" && options.contextError) {
          return { data: null, error: options.contextError };
        }
        if (name === "load_app_memory_turn_context") return { data: {
          subject_id: `ps_${"a".repeat(43)}`,
          installation_id: INSTALLATION_ID,
          memory: { state: "not_supplied", context_id: JOB_ID, entries: [] },
        }, error: null };
        if (name === "persist_app_memory_turn_reply") return {
          data: { state: "completed", reply_id: "42000000-0000-4000-8000-000000000016" }, error: null,
        };
        return { data: true, error: null };
      },
    }),
  };
}

describe("Andy canary dispatch", () => {
  beforeEach(() => {
    registration.enabled = true;
  });
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it("sends only pairwise v1 identity and uses the canary finalizer", async () => {
    const rpcNames: string[] = [];
    const rpcCalls: RpcCall[] = [];
    const requestBodies: Record<string, unknown>[] = [];
    const requestBytes: string[] = [];
    vi.stubGlobal("fetch", vi.fn(async (_url: URL, init?: RequestInit) => {
      requestBytes.push(String(init?.body));
      requestBodies.push(JSON.parse(String(init?.body)) as Record<string, unknown>);
      return new Response([
        "event: delta\ndata: {\"text\":\"Hello\"}\n\n",
        `event: message.complete\ndata: {"message_id":"${MESSAGE_ID}","text":"Hello"}\n\n`,
      ].join(""), { headers: { "atum-protocol-version": "0" } });
    }));

    await expect(processSpecialistTurnJob(service(rpcNames, { rpcCalls }) as never, job())).resolves.toBe("completed");
    const requestBody = requestBodies[0]!;
    expect(requestBytes[0]).toBe(canonicalJson(requestBody));
    expect(requestBody?.profile).toBe("atum.turn-memory/1");
    expect(requestBody).not.toHaveProperty("user");
    expect(JSON.stringify(requestBody)).not.toContain(OWNER_ID);
    expect(requestBody?.subject).toEqual(expect.objectContaining({
      subject_id: `ps_${"a".repeat(43)}`,
      installation_id: INSTALLATION_ID,
    }));
    expect(rpcNames).toContain("load_app_memory_turn_context");
    expect(rpcCalls.find((call) => call.name === "load_app_memory_turn_context")?.args)
      .toMatchObject({ target_job_id: JOB_ID, target_lease_token: LEASE_ID,
        target_allowed_categories: ["life_event", "relationship", "concern", "health"] });
    expect(rpcNames).toContain("persist_app_memory_turn_reply");
    expect(rpcNames).not.toContain("load_specialist_turn_context");
  });

  it("rejects an app disabled by its approved registration before provider or context access", async () => {
    registration.enabled = false;
    const rpcNames: string[] = [];
    const fetchSpy = vi.fn();
    vi.stubGlobal("fetch", fetchSpy);
    await expect(processSpecialistTurnJob(service(rpcNames) as never, job())).resolves.toBe("failed");
    expect(fetchSpy).not.toHaveBeenCalled();
    expect(rpcNames).not.toContain("load_app_memory_turn_context");
    expect(rpcNames).toEqual(["fail_specialist_turn_job"]);
  });

  it.each([
    ["app_installation_revoked", "app_installation_revoked"],
    ["app_version_unavailable", "app_version_unavailable"],
    ["app_memory_version_unavailable", "app_version_unavailable"],
    ["app_memory_categories_changed", "app_context_invalid"],
    ["app_memory_context_snapshot_missing", "app_context_invalid"],
    ["app_identity_changed", "app_identity_changed"],
  ])("preserves the safe preparation failure %s", async (databaseCode, expectedCode) => {
    const rpcNames: string[] = [];
    const rpcCalls: RpcCall[] = [];
    vi.stubGlobal("fetch", vi.fn());

    await expect(processSpecialistTurnJob(service(rpcNames, {
      contextError: { message: `database error: ${databaseCode}` },
      rpcCalls,
    }) as never, job())).resolves.toBe("failed");

    expect(fetch).not.toHaveBeenCalled();
    const failure = rpcCalls.find((call) => call.name === "fail_specialist_turn_job")?.args;
    expect(failure?.error_code).toBe(expectedCode);
    expect(failure?.retryable).toBe(false);
  });

  it("retries an unreadable memory authority without invoking the provider", async () => {
    const rpcNames: string[] = [];
    const rpcCalls: RpcCall[] = [];
    vi.stubGlobal("fetch", vi.fn());
    await expect(processSpecialistTurnJob(service(rpcNames, {
      contextError: { message: "database request timed out" }, rpcCalls,
    }) as never, job())).resolves.toBe("failed");
    expect(fetch).not.toHaveBeenCalled();
    expect(rpcCalls.find((call) => call.name === "fail_specialist_turn_job")?.args)
      .toMatchObject({ error_code: "app_context_load_failed", retryable: true });
  });

  it("reads a safe preparation failure from PostgREST details", async () => {
    const rpcNames: string[] = [];
    const rpcCalls: RpcCall[] = [];
    vi.stubGlobal("fetch", vi.fn());

    await expect(processSpecialistTurnJob(service(rpcNames, {
      contextError: { message: "database request failed", details: "app_identity_changed" },
      rpcCalls,
    }) as never, job())).resolves.toBe("failed");

    const failure = rpcCalls.find((call) => call.name === "fail_specialist_turn_job")?.args;
    expect(failure?.error_code).toBe("app_identity_changed");
    expect(failure?.retryable).toBe(false);
  });

  it("preserves provider timeout instead of collapsing it to a generic failure", async () => {
    const rpcNames: string[] = [];
    const rpcCalls: RpcCall[] = [];
    const timeout = Object.assign(new Error("timed out"), { name: "TimeoutError" });
    vi.stubGlobal("fetch", vi.fn().mockRejectedValue(timeout));

    await expect(processSpecialistTurnJob(service(rpcNames, { rpcCalls }) as never, job())).resolves.toBe("failed");

    const failure = rpcCalls.find((call) => call.name === "fail_specialist_turn_job")?.args;
    expect(failure?.error_code).toBe("provider_timeout");
    expect(failure?.retryable).toBe(true);
  });

  it("preserves a timeout raised while reading the provider stream", async () => {
    const rpcNames: string[] = [];
    const rpcCalls: RpcCall[] = [];
    const timeout = Object.assign(new Error("timed out while streaming"), { name: "TimeoutError" });
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(new Response(new ReadableStream({
      pull(controller) {
        controller.error(timeout);
      },
    }), { headers: { "atum-protocol-version": "0" } })));

    await expect(processSpecialistTurnJob(service(rpcNames, { rpcCalls }) as never, job())).resolves.toBe("failed");

    const failure = rpcCalls.find((call) => call.name === "fail_specialist_turn_job")?.args;
    expect(failure?.error_code).toBe("provider_timeout");
    expect(failure?.retryable).toBe(true);
  });

  it("turns malformed provider bytes into one typed terminal failure", async () => {
    const rpcNames: string[] = [];
    const rpcCalls: RpcCall[] = [];
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(new Response(
      "event: message.complete\ndata: {not-json}\n\n",
      { headers: { "atum-protocol-version": "0" } },
    )));

    await expect(processSpecialistTurnJob(service(rpcNames, { rpcCalls }) as never, job())).resolves.toBe("failed");

    const failure = rpcCalls.find((call) => call.name === "fail_specialist_turn_job")?.args;
    expect(failure?.error_code).toBe("malformed_provider_stream");
    expect(failure?.retryable).toBe(false);
    expect(rpcNames).not.toContain("persist_app_memory_turn_reply");
  });

  it("rejects an unnegotiated Andy artifact event before persisting a reply", async () => {
    const rpcNames: string[] = [];
    const rpcCalls: RpcCall[] = [];
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(new Response([
      "event: artifact\ndata: {\"artifact_id\":\"report-1\",\"type\":\"report\",\"title\":\"Report\",\"url\":\"https://andy.example/reports/1\",\"status\":\"ready\"}\n\n",
      `event: message.complete\ndata: {"message_id":"${MESSAGE_ID}","text":"Hello"}\n\n`,
    ].join(""), { headers: { "atum-protocol-version": "0" } })));

    await expect(processSpecialistTurnJob(service(rpcNames, { rpcCalls }) as never, job())).resolves.toBe("failed");

    const failure = rpcCalls.find((call) => call.name === "fail_specialist_turn_job")?.args;
    expect(failure?.error_code).toBe("unnegotiated_capability_event");
    expect(failure?.retryable).toBe(false);
    expect(rpcNames).not.toContain("persist_app_memory_turn_reply");
  });

  it("ignores legal SSE heartbeat and advisory frames", async () => {
    const rpcNames: string[] = [];
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(new Response([
      ": keep-alive\n\n",
      "retry: 3000\n\n",
      "id: provider-event-1\n\n",
      `event: message.complete\ndata: {"message_id":"${MESSAGE_ID}","text":"Hello"}\n\n`,
      ": final-heartbeat-without-terminator",
    ].join(""), { headers: { "atum-protocol-version": "0" } })));

    await expect(processSpecialistTurnJob(service(rpcNames) as never, job())).resolves.toBe("completed");
    expect(rpcNames).toContain("persist_app_memory_turn_reply");
  });

  it("retries a provider stream truncated before its frame terminator", async () => {
    const rpcNames: string[] = [];
    const rpcCalls: RpcCall[] = [];
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(new Response(
      `event: message.complete\ndata: {"message_id":"${MESSAGE_ID}","text":"Hello"}`,
      { headers: { "atum-protocol-version": "0" } },
    )));

    await expect(processSpecialistTurnJob(service(rpcNames, { rpcCalls }) as never, job())).resolves.toBe("failed");

    const failure = rpcCalls.find((call) => call.name === "fail_specialist_turn_job")?.args;
    expect(failure?.error_code).toBe("incomplete_turn");
    expect(failure?.retryable).toBe(true);
    expect(rpcNames).not.toContain("persist_app_memory_turn_reply");
  });
});
