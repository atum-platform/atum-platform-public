// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const ANDY_APP_ID = "00000000-0000-4000-8000-000000000003";
const OWNER_ID = "11111111-1111-4111-8111-111111111111";
const STRANGER_ID = "22222222-2222-4222-8222-222222222222";
const ABSENT_ID = "44444444-4444-4444-8444-444444444444";
const OWNER_CONVERSATION = "55555555-5555-4555-8555-555555555555";
const MINTED_CONVERSATION = "66666666-6666-4666-8666-666666666666";

const state = vi.hoisted(() => ({
  /** Slug the presented credential authenticates as, or null for no credential. */
  authenticatedSlug: "andy" as string | null,
  /** Subjects this app has a user-authored relationship with. */
  authorizedSubjects: ["11111111-1111-4111-8111-111111111111"] as string[],
  /** Participant rows keyed by conversation id. */
  participants: {} as Record<string, { participant_type: string; user_id: string | null; specialist: string | null }[]>,
  rpcCalls: [] as { name: string; args: Record<string, unknown> }[],
  postedTexts: [] as { conversationId: string; specialist: string; text: string }[],
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/app-credential-auth", () => ({
  authenticateInboundApp: async (_service: unknown, bearer: string, scope: string) => {
    if (!bearer || scope !== "messages.write" || !state.authenticatedSlug) return null;
    return { appId: state.authenticatedSlug, source: "database" };
  },
}));
vi.mock("@/lib/rate-limit", () => ({
  consumeSpecialistMessage: async () => ({ allowed: true, retryAfterSeconds: 0 }),
}));
vi.mock("@/lib/specialists/persist", () => ({
  postPlatformSpecialistText: async (input: { conversationId: string; specialist: string; text: string }) => {
    state.postedTexts.push({
      conversationId: input.conversationId,
      specialist: input.specialist,
      text: input.text,
    });
    return { id: "77777777-7777-4777-8777-777777777777", conversation_id: input.conversationId };
  },
}));

/**
 * Stands in for `atum.ensure_app_specialist_conversation`. It reproduces the
 * contract the migration proves in pgTAP: the specialist slug is derived from
 * the authenticated app id, and a subject with no user-authored relationship is
 * refused with the same error whether or not that subject exists.
 */
function ensureAppConversation(args: Record<string, unknown>) {
  if (String(args.writer_app_id) !== ANDY_APP_ID) {
    return { data: null, error: { message: "unauthorized_conversation_app", code: "42501" } };
  }
  const subject = String(args.subject_user_id);
  if (!state.authorizedSubjects.includes(subject)) {
    return { data: null, error: { message: "app_conversation_not_authorized", code: "42501" } };
  }
  const conversationId = subject === OWNER_ID ? OWNER_CONVERSATION : MINTED_CONVERSATION;
  state.participants[conversationId] = [
    { participant_type: "user", user_id: subject, specialist: null },
    { participant_type: "specialist", user_id: null, specialist: "andy" },
  ];
  return { data: conversationId, error: null };
}

vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({
    schema: () => ({
      from: (table: string) => {
        if (table === "apps") {
          return {
            select: () => ({
              eq: () => ({
                eq: () => ({
                  maybeSingle: async () => ({
                    data: state.authenticatedSlug === "andy" ? { id: ANDY_APP_ID } : null,
                  }),
                }),
              }),
            }),
          };
        }
        if (table === "conversation_participants") {
          return {
            select: () => ({
              eq: (_column: string, conversationId: string) => ({
                is: async () => ({ data: state.participants[conversationId] ?? [], error: null }),
              }),
            }),
          };
        }
        throw new Error(`unexpected table ${table}`);
      },
      rpc: async (name: string, args: Record<string, unknown>) => {
        state.rpcCalls.push({ name, args });
        if (name === "ensure_app_specialist_conversation") return ensureAppConversation(args);
        throw new Error(`unexpected rpc ${name}`);
      },
    }),
  }),
}));

import { POST } from "./route";

function message(userId: string, overrides: Record<string, unknown> = {}) {
  return new Request("https://atum.test/api/platform/messages", {
    method: "POST",
    headers: { authorization: "Bearer andy-credential", "content-type": "application/json" },
    body: JSON.stringify({
      user_id: userId,
      specialist: "andy",
      content: "Your reading is ready.",
      ...overrides,
    }),
  });
}

describe("app-facing specialist messages", () => {
  beforeEach(() => {
    state.authenticatedSlug = "andy";
    state.authorizedSubjects = [OWNER_ID];
    state.participants = {
      [OWNER_CONVERSATION]: [
        { participant_type: "user", user_id: OWNER_ID, specialist: null },
        { participant_type: "specialist", user_id: null, specialist: "andy" },
      ],
    };
    state.rpcCalls = [];
    state.postedTexts = [];
  });

  it("stays legacy-only: a database-only app slug is 400, even with a credential for it (plug-and-play B4, plan 2.6)", async () => {
    // `river` exists only in the database registry. This transport serves the three legacy
    // apps' bundled slugs; new apps post through the Bot API.
    state.authenticatedSlug = "river";
    const response = await POST(message(OWNER_ID, { specialist: "river" }));
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid_request" });
    expect(state.rpcCalls).toHaveLength(0);
    expect(state.postedTexts).toHaveLength(0);
  });

  it("rejects an unauthenticated caller before touching the database", async () => {
    state.authenticatedSlug = null;
    const response = await POST(message(STRANGER_ID));
    expect(response.status).toBe(401);
    expect(state.rpcCalls).toHaveLength(0);
  });

  it("rejects a credential claiming a specialist it is not", async () => {
    state.authenticatedSlug = "moon";
    const response = await POST(message(OWNER_ID));
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual({ error: "credential_app_mismatch" });
    expect(state.rpcCalls).toHaveLength(0);
  });

  // The bypass. Step 1 was: post with no conversation_id naming any user, and
  // the route would mint the participant pair that `app_memory_subject_is_bound`
  // reads. It must now refuse.
  it("refuses to mint a conversation for a user the app has no relationship to", async () => {
    const response = await POST(message(STRANGER_ID));
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual({ error: "conversation_not_authorized" });
    expect(state.postedTexts).toHaveLength(0);
    expect(state.participants[MINTED_CONVERSATION]).toBeUndefined();
  });

  it("returns the identical refusal for a subject that does not exist", async () => {
    const absent = await POST(message(ABSENT_ID));
    const unrelated = await POST(message(STRANGER_ID));
    expect(absent.status).toBe(unrelated.status);
    expect(await absent.json()).toEqual(await unrelated.json());
  });

  it("never passes a client-supplied specialist slug to the minting procedure", async () => {
    await POST(message(OWNER_ID));
    const [call] = state.rpcCalls;
    expect(call?.name).toBe("ensure_app_specialist_conversation");
    expect(call?.args).toEqual({ writer_app_id: ANDY_APP_ID, subject_user_id: OWNER_ID });
    expect(Object.keys(call?.args ?? {})).not.toContain("specialist_id");
  });

  // The legitimate bootstrap. An app that the subject has authorized may still
  // open the thread without knowing its conversation id.
  it("still bootstraps a conversation for a subject the user has authorized", async () => {
    const response = await POST(message(OWNER_ID));
    expect(response.status).toBe(201);
    expect(state.postedTexts).toEqual([
      { conversationId: OWNER_CONVERSATION, specialist: "andy", text: "Your reading is ready." },
    ]);
  });

  it("bootstraps a first-contact thread when the subject authorized the app another way", async () => {
    state.authorizedSubjects = [OWNER_ID, STRANGER_ID];
    const response = await POST(message(STRANGER_ID));
    expect(response.status).toBe(201);
    expect(state.postedTexts[0]?.conversationId).toBe(MINTED_CONVERSATION);
  });

  // The explicit-conversation branch was already correct and must stay correct.
  it("accepts an explicit conversation the app and subject both participate in", async () => {
    const response = await POST(message(OWNER_ID, { conversation_id: OWNER_CONVERSATION }));
    expect(response.status).toBe(201);
    expect(state.rpcCalls).toHaveLength(0);
    expect(state.postedTexts[0]?.conversationId).toBe(OWNER_CONVERSATION);
  });

  it("refuses an explicit conversation the subject does not participate in", async () => {
    const response = await POST(message(STRANGER_ID, { conversation_id: OWNER_CONVERSATION }));
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual({ error: "forbidden" });
    expect(state.postedTexts).toHaveLength(0);
  });

  it("refuses an explicit conversation the app does not participate in", async () => {
    state.participants[OWNER_CONVERSATION] = [
      { participant_type: "user", user_id: OWNER_ID, specialist: null },
      { participant_type: "specialist", user_id: null, specialist: "moon" },
    ];
    const response = await POST(message(OWNER_ID, { conversation_id: OWNER_CONVERSATION }));
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual({ error: "forbidden" });
  });

  it("rejects a malformed body before authenticating or touching the database", async () => {
    const response = await POST(new Request("https://atum.test/api/platform/messages", {
      method: "POST",
      headers: { authorization: "Bearer andy-credential", "content-type": "application/json" },
      body: JSON.stringify({ user_id: "not-a-uuid", specialist: "andy", content: "hi" }),
    }));
    expect(response.status).toBe(400);
    expect(state.rpcCalls).toHaveLength(0);
  });
});
