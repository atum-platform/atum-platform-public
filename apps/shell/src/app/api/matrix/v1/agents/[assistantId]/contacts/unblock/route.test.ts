// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  rpc: vi.fn(),
  introspect: vi.fn(),
  userStatus: vi.fn(),
  userMatrixId: vi.fn(),
  agentUser: vi.fn(),
  session: vi.fn(),
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({
    schema: () => ({
      rpc: (name: string, args: Record<string, unknown>) => state.rpc(name, args),
    }),
  }),
}));
vi.mock("@/lib/matrix-authority", async (original) => ({
  ...(await original<typeof import("@/lib/matrix-authority")>()),
  masAuthority: () => ({
    introspect: (...args: unknown[]) => state.introspect(...args),
    userStatus: (...args: unknown[]) => state.userStatus(...args),
    userMatrixId: (...args: unknown[]) => state.userMatrixId(...args),
    agentUser: (...args: unknown[]) => state.agentUser(...args),
    session: (...args: unknown[]) => state.session(...args),
  }),
}));

import { matrixV1RouteHandler } from "@/lib/matrix-v1-test-helper";
const POST = matrixV1RouteHandler("agents/[assistantId]/contacts/unblock", "POST");

const ownerPrincipal = "06450000-0000-4000-8000-000000000001";
const agentId = "06450000-0000-4000-8000-000000000011";
const visitorMxid = "@visitor0645:atumplatform.com";

function stubMatrixEnv(reachEnabled = "true") {
  vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED", "true");
  vi.stubEnv("ATUM_MATRIX_ISSUER", "https://mas.example/");
  vi.stubEnv("ATUM_MATRIX_NATIVE_CLIENT_ID", "native-client");
  vi.stubEnv("ATUM_MATRIX_INTROSPECTION_CLIENT_ID", "reader");
  vi.stubEnv("ATUM_MATRIX_INTROSPECTION_CLIENT_SECRET", "reader-secret");
  vi.stubEnv("ATUM_MATRIX_OPERATOR_CLIENT_ID", "operator");
  vi.stubEnv("ATUM_MATRIX_OPERATOR_CLIENT_SECRET", "operator-secret");
  vi.stubEnv("ATUM_MATRIX_ADMIN_BASE_URL", "https://admin.example/");
  vi.stubEnv("ATUM_MATRIX_CLOUD_ENABLED", "true");
  vi.stubEnv("ATUM_MATRIX_CONTACT_REACH_ENABLED", reachEnabled);
  vi.stubEnv("ATUM_MATRIX_STRANGER_BOT_ENABLED", "false");
}

function allowOwnerBearer() {
  const now = Math.floor(Date.now() / 1000);
  state.introspect.mockResolvedValue({
    active: true,
    sub: "owner-mas-sub",
    iss: "https://mas.example/",
    scope: "openid",
    token_type: "access_token",
    client_id: "native-client",
    nbf: now - 60,
    exp: now + 600,
  });
  state.userStatus.mockResolvedValue("active");
  state.userMatrixId.mockResolvedValue("@owner0645:atumplatform.com");
}

function setupRpc(handlers: Record<string, (args: Record<string, unknown>) => { data?: unknown; error?: unknown }>) {
  state.rpc.mockImplementation(async (name: string, args: Record<string, unknown>) => {
    if (name === "matrix_resolve_principal_named" || name === "matrix_resolve_principal") {
      return { data: { principal: ownerPrincipal }, error: null };
    }
    if (name === "matrix_identity_handle") {
      return { data: { principal: ownerPrincipal, handle: "owner0645" }, error: null };
    }
    if (name === "matrix_human_user_record") {
      return { data: null, error: null };
    }
    const handler = handlers[name];
    if (handler) return handler(args);
    throw new Error(`unexpected rpc: ${name}`);
  });
}

describe("POST /api/matrix/v1/agents/[assistantId]/contacts/unblock", () => {
  beforeEach(() => {
    stubMatrixEnv("true");
  });

  afterEach(() => {
    vi.unstubAllEnvs();
    vi.resetAllMocks();
  });

  it("enforces 401 unauth, 403 cookie/non-owner, 400 invalid, 404 unknown visitor, 503 DB/flag failure, and 200 happy paths", async () => {
    const context = () => ({ params: Promise.resolve({ assistantId: agentId }) });

    // Unauthenticated -> 401 before MAS/DB.
    const unauth = await POST(
      new Request(`https://api.example/api/matrix/v1/agents/${agentId}/contacts/unblock`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ visitorMxid }),
      }),
      context(),
    );
    expect(unauth.status).toBe(401);
    expect(state.introspect).not.toHaveBeenCalled();

    // Cookie -> 403 fail-closed.
    allowOwnerBearer();
    setupRpc({});
    const withCookie = await POST(
      new Request(`https://api.example/api/matrix/v1/agents/${agentId}/contacts/unblock`, {
        method: "POST",
        headers: {
          authorization: "Bearer owner-token",
          cookie: "sb-access-token=forged",
          "content-type": "application/json",
        },
        body: JSON.stringify({ visitorMxid }),
      }),
      context(),
    );
    expect(withCookie.status).toBe(403);

    // Invalid body -> 400.
    const invalid = await POST(
      new Request(`https://api.example/api/matrix/v1/agents/${agentId}/contacts/unblock`, {
        method: "POST",
        headers: {
          authorization: "Bearer owner-token",
          "content-type": "application/json",
        },
        body: JSON.stringify({ visitorMxid: "@agent-0123456789abcdef0123:atumplatform.com" }),
      }),
      context(),
    );
    expect(invalid.status).toBe(400);

    // Non-owner DB rejection -> 403.
    setupRpc({
      agent_contact_unblock: () => ({ data: null, error: { code: "P0001", message: "matrix_denied" } }),
    });
    const nonOwner = await POST(
      new Request(`https://api.example/api/matrix/v1/agents/${agentId}/contacts/unblock`, {
        method: "POST",
        headers: {
          authorization: "Bearer owner-token",
          "content-type": "application/json",
        },
        body: JSON.stringify({ visitorMxid }),
      }),
      context(),
    );
    expect(nonOwner.status).toBe(403);

    // Unknown visitor -> 404.
    setupRpc({
      agent_contact_unblock: () => ({ data: null, error: { code: "P0001", message: "matrix_not_found" } }),
    });
    const notFound = await POST(
      new Request(`https://api.example/api/matrix/v1/agents/${agentId}/contacts/unblock`, {
        method: "POST",
        headers: {
          authorization: "Bearer owner-token",
          "content-type": "application/json",
        },
        body: JSON.stringify({ visitorMxid }),
      }),
      context(),
    );
    expect(notFound.status).toBe(404);

    // DB timeout/failure -> fail-closed 503.
    setupRpc({
      agent_contact_unblock: () => ({ data: null, error: { code: "57014", message: "statement timeout" } }),
    });
    const dbFail = await POST(
      new Request(`https://api.example/api/matrix/v1/agents/${agentId}/contacts/unblock`, {
        method: "POST",
        headers: {
          authorization: "Bearer owner-token",
          "content-type": "application/json",
        },
        body: JSON.stringify({ visitorMxid }),
      }),
      context(),
    );
    expect(dbFail.status).toBe(503);

    // Reach flag off -> fail-closed 503.
    vi.stubEnv("ATUM_MATRIX_CONTACT_REACH_ENABLED", "false");
    const flagOff = await POST(
      new Request(`https://api.example/api/matrix/v1/agents/${agentId}/contacts/unblock`, {
        method: "POST",
        headers: {
          authorization: "Bearer owner-token",
          "content-type": "application/json",
        },
        body: JSON.stringify({ visitorMxid }),
      }),
      context(),
    );
    expect(flagOff.status).toBe(503);
    vi.stubEnv("ATUM_MATRIX_CONTACT_REACH_ENABLED", "true");

    // Happy path (all-assistants unblock) -> 200 with structured receipt.
    setupRpc({
      agent_contact_unblock: (args) => {
        expect(args).toEqual({
          p_owner: ownerPrincipal,
          p_agent: agentId,
          p_visitor_mxid: visitorMxid,
          p_unblock_all_assistants: true,
        });
        return {
          data: {
            blocked: false,
            unblocked: true,
            visitorMxid,
            blockedAllAssistants: false,
            clearedRows: 2,
          },
          error: null,
        };
      },
    });
    const ok = await POST(
      new Request(`https://api.example/api/matrix/v1/agents/${agentId}/contacts/unblock`, {
        method: "POST",
        headers: {
          authorization: "Bearer owner-token",
          "content-type": "application/json",
        },
        body: JSON.stringify({ visitorMxid, unblockAllAssistants: true }),
      }),
      context(),
    );
    expect(ok.status).toBe(200);
    expect(ok.headers.get("cache-control")).toBe("no-store");
    expect(await ok.json()).toEqual({
      blocked: false,
      unblocked: true,
      visitorMxid,
      blockedAllAssistants: false,
      clearedRows: 2,
    });
  });
});
