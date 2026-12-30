// @vitest-environment node
import { afterEach, describe, expect, it, vi } from "vitest";
import { canonicalJson } from "@atum/protocol";

vi.mock("server-only", () => ({}));
vi.mock("../server", () => ({
  getSpecialistServiceConfig: async (specialist: string, _service: unknown, pinnedVersionId?: string | null) => (
    specialist === "moon" && pinnedVersionId === "52000000-0000-4000-8000-000000000009"
      ? {
          kind: "remote" as const, baseUrl: new URL("https://moon.example"), token: "moon-secret",
          appId: "52000000-0000-4000-8000-000000000002", appVersionId: pinnedVersionId,
          registration: { ordinaryProfile: "atum.turn-memory/1", memoryContext: "not_supplied" },
          specialist: { id: "moon", protocolCapabilities: ["response.streaming"], sharedMemoryCategories: [] },
        }
      : null
  ),
  specialistEndpoint: (baseUrl: URL, pathname: string) => new URL(pathname, baseUrl),
}));
vi.mock("@/lib/provider-http", async original => ({
  ...(await original<typeof import("../../provider-http")>()),
  providerFetch: (url: URL, init?: RequestInit) => globalThis.fetch(url, init),
}));

import { processSpecialistTurnJob, type SpecialistTurnJob } from "../dispatch";

const USER_ID = "52000000-0000-4000-8000-000000000001";
const APP_ID = "52000000-0000-4000-8000-000000000002";
const JOB_ID = "52000000-0000-4000-8000-000000000003";
const MESSAGE_ID = "52000000-0000-4000-8000-000000000004";
const CONVERSATION_ID = "52000000-0000-4000-8000-000000000005";
const LEASE_ID = "52000000-0000-4000-8000-000000000006";
const INSTALLATION_ID = "52000000-0000-4000-8000-000000000007";
const SUBJECT = `ps_${"M".repeat(43)}`;

function job(): SpecialistTurnJob {
  return {
    id: JOB_ID,
    source_message_id: MESSAGE_ID,
    conversation_id: CONVERSATION_ID,
    user_id: USER_ID,
    app_id: APP_ID,
    specialist: "moon",
    attempts: 1,
    lease_token: LEASE_ID,
    invocation_app_version_id: "52000000-0000-4000-8000-000000000009",
  };
}

function query(result: { data: unknown }) {
  const builder: Record<string, unknown> = {};
  for (const method of ["select", "eq", "contains", "limit"]) builder[method] = () => builder;
  builder.maybeSingle = async () => result;
  builder.then = (resolve: (value: unknown) => unknown, reject: (reason: unknown) => unknown) =>
    Promise.resolve(result).then(resolve, reject);
  return builder;
}

function ownerOnlyConversation() {
  return {
    id: CONVERSATION_ID,
    user_id: USER_ID,
    specialist: "moon",
    mode: "normal",
    conversation_participants: [
      { participant_type: "user", user_id: USER_ID, specialist: null, left_at: null },
      { participant_type: "specialist", user_id: null, specialist: "moon", left_at: null },
    ],
  };
}

function service(options: {
  authority?: unknown;
  linkError?: boolean;
  conversation?: unknown;
  classifierThrows?: boolean;
} = {}) {
  let messageQuery = 0;
  const rpcNames: string[] = [];
  const failures: Record<string, unknown>[] = [];
  return {
    rpcNames,
    failures,
    schema: () => ({
      from: (table: string) => {
        if (table === "messages") {
          messageQuery += 1;
          return messageQuery === 1
            ? query({ data: {
                id: MESSAGE_ID, content: "Tell me what matters", sender_type: "user", sender_id: USER_ID,
                created_at: "2026-08-20T00:00:00Z", recalled_at: null, metadata: { locale: "en" },
              } })
            : query({ data: null });
        }
        if (table === "conversation_participants") return query({ data: [
          { participant_type: "user", user_id: USER_ID, specialist: null },
          { participant_type: "specialist", user_id: null, specialist: "moon" },
        ] });
        if (table === "conversations") {
          if (options.classifierThrows) throw new Error("classifier unavailable");
          return query({ data: options.conversation ?? ownerOnlyConversation() });
        }
        if (table === "handles") return query({ data: { display_name: "Minh" } });
        throw new Error(`unexpected table ${table}`);
      },
      rpc: async (name: string, args: Record<string, unknown>) => {
        rpcNames.push(name);
        if (name === "fail_specialist_turn_job") failures.push(args);
        if (name === "load_specialist_turn_context") return { data: {
          shared_memory: [],
          memory_origins: [],
          handoff: null,
          memory_truncated: false,
        }, error: null };
        if (name === "prepare_app_connection_turn") {
          if (options.linkError) return { data: null, error: { message: "unavailable" } };
          return { data: "authority" in options ? options.authority : {
            state: "linked",
            pairwise_subject: SUBJECT,
            link_epoch: 1,
            installation_id: INSTALLATION_ID,
          }, error: null };
        }
        if (name === "persist_specialist_turn_reply") return {
          data: { state: "completed", reply_id: "52000000-0000-4000-8000-000000000010" }, error: null,
        };
        return { data: true, error: null };
      },
    }),
  };
}

describe("linked Moon dispatch", () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it("sends the linked pairwise profile and no global Atum user id", async () => {
    const requestBodies: Record<string, unknown>[] = [];
    vi.stubGlobal("fetch", vi.fn(async (_url: URL, init?: RequestInit) => {
      requestBodies.push(JSON.parse(String(init?.body)) as Record<string, unknown>);
      return new Response([
        "event: delta\ndata: {\"text\":\"Hello\"}\n\n",
        `event: message.complete\ndata: {"message_id":"${MESSAGE_ID}","text":"Hello"}\n\n`,
      ].join(""), { headers: { "atum-protocol-version": "0" } });
    }));
    const fake = service();

    await expect(processSpecialistTurnJob(fake as never, job())).resolves.toBe("completed");

    expect(requestBodies).toHaveLength(1);
    expect(canonicalJson(requestBodies[0])).not.toContain(USER_ID);
    expect(requestBodies[0]).toMatchObject({
      profile: "atum.turn-memory/1",
      subject: { subject_id: SUBJECT, installation_id: INSTALLATION_ID },
      context: {
        memory: {
          state: "not_supplied",
          context_id: JOB_ID,
          entries: [],
        },
      },
    });
    expect(requestBodies[0]).not.toHaveProperty("user");
    expect(fake.rpcNames).toContain("prepare_app_connection_turn");
    expect(fake.rpcNames).not.toContain("load_specialist_turn_context");
  });

  it("fails closed for a never-linked user instead of provisioning a legacy identity", async () => {
    const fetchSpy = vi.fn();
    vi.stubGlobal("fetch", fetchSpy);
    const fake = service({ authority: { state: "never_linked" } });

    await expect(processSpecialistTurnJob(fake as never, job())).resolves.toBe("failed");

    expect(fetchSpy).not.toHaveBeenCalled();
    expect(fake.failures).toEqual([expect.objectContaining({ error_code: "app_not_linked", retryable: false })]);
  });

  it("fails closed when link authority cannot be read", async () => {
    const fetchSpy = vi.fn();
    vi.stubGlobal("fetch", fetchSpy);
    const fake = service({ linkError: true });

    await expect(processSpecialistTurnJob(fake as never, job())).resolves.toBe("failed");

    expect(fetchSpy).not.toHaveBeenCalled();
    expect(fake.rpcNames).toContain("fail_specialist_turn_job");
    expect(fake.rpcNames).not.toContain("load_specialist_turn_context");
  });

  it.each([
    ["withdrawn link", { state: "unlinked", link_epoch: 2 }, "app_not_linked", false],
    ["revoked identity", { state: "unavailable", reason: "identity_inconsistent" }, "linked_subject_load_failed", true],
    ["inactive membership", { state: "unavailable", reason: "membership_inactive" }, "linked_subject_load_failed", true],
    ["queued work from an old link", { state: "unavailable", reason: "app_connection_changed" }, "app_connection_changed", false],
    ["unknown authority", { state: "future_state" }, "linked_subject_load_failed", true],
    ["missing authority", null, "linked_subject_load_failed", true],
    ["invalid pairwise subject", { state: "linked", pairwise_subject: USER_ID, installation_id: INSTALLATION_ID, link_epoch: 1 }, "linked_subject_invalid", false],
    ["unclaimed epoch", { state: "linked", pairwise_subject: SUBJECT, installation_id: INSTALLATION_ID, link_epoch: 0 }, "linked_subject_invalid", false],
  ])("refuses %s before private context or provider delivery", async (_label, authority, code, retryable) => {
    const fetchSpy = vi.fn();
    vi.stubGlobal("fetch", fetchSpy);
    const fake = service({ authority });

    await expect(processSpecialistTurnJob(fake as never, job())).resolves.toBe("failed");

    expect(fetchSpy).not.toHaveBeenCalled();
    expect(fake.rpcNames).not.toContain("load_specialist_turn_context");
    expect(fake.rpcNames).not.toContain("persist_specialist_turn_reply");
    expect(fake.failures).toEqual([expect.objectContaining({ error_code: code, retryable })]);
  });

  it.each([
    ["a group marker even with only its owner and Moon", {
      ...ownerOnlyConversation(), kind: "group",
    }],
    ["an unknown conversation kind", {
      ...ownerOnlyConversation(), kind: "future_kind",
    }],
    ["a legacy conversation with more than one human", {
      ...ownerOnlyConversation(),
      conversation_participants: [
        ...ownerOnlyConversation().conversation_participants,
        { participant_type: "user", user_id: "52000000-0000-4000-8000-000000000099", specialist: null, left_at: null },
      ],
    }],
  ])("rejects %s before link, private context, or remote delivery", async (_label, conversation) => {
    const fetchSpy = vi.fn();
    vi.stubGlobal("fetch", fetchSpy);
    const fake = service({ conversation });

    await expect(processSpecialistTurnJob(fake as never, job())).resolves.toBe("failed");

    expect(fetchSpy).not.toHaveBeenCalled();
    expect(fake.rpcNames).toContain("fail_specialist_turn_job");
    expect(fake.rpcNames).not.toContain("prepare_app_connection_turn");
    expect(fake.rpcNames).not.toContain("load_specialist_turn_context");
  });

  it("fails closed when the context classifier throws", async () => {
    const fetchSpy = vi.fn();
    vi.stubGlobal("fetch", fetchSpy);
    const fake = service({ classifierThrows: true });

    await expect(processSpecialistTurnJob(fake as never, job())).resolves.toBe("failed");

    expect(fetchSpy).not.toHaveBeenCalled();
    expect(fake.rpcNames).toContain("fail_specialist_turn_job");
    expect(fake.rpcNames).not.toContain("prepare_app_connection_turn");
    expect(fake.rpcNames).not.toContain("load_specialist_turn_context");
  });
});
