// @vitest-environment node
import { afterEach, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
const state = vi.hoisted(() => ({ client: vi.fn(), rpc: vi.fn(), introspect: vi.fn() }));
vi.mock("../supabase/service", () => ({ createServiceRoleClient: state.client }));
vi.mock("../matrix-authority", async original => ({
  ...(await original<typeof import("../matrix-authority")>()),
  masAuthority: () => ({ introspect: state.introspect, userStatus: async () => "active" }),
}));
import { handleMatrixDomain, handleMatrixCloudController } from "../matrix-domain-server";
import { managedBrainRuntime } from "../managed-brain-runtime";

const owner = "10000000-0000-4000-8000-000000000001";
const agent = "10000000-0000-4000-8000-000000000002";
const executor = "10000000-0000-4000-8000-000000000003";
const issuer = "https://mas.test/";
function configure() {
  for (const [key, value] of Object.entries({ DOMAIN_ENABLED: "true", ISSUER: issuer, NATIVE_CLIENT_ID: "native",
    INTROSPECTION_CLIENT_ID: "reader", INTROSPECTION_CLIENT_SECRET: "test-only-reader",
    OPERATOR_CLIENT_ID: "operator", OPERATOR_CLIENT_SECRET: "test-only-operator", ADMIN_BASE_URL: "https://admin.test/",
    CLOUD_ENABLED: "true" })) vi.stubEnv(`ATUM_MATRIX_${key}`, value);
  state.introspect.mockResolvedValue({ active: true, client_id: "native", token_type: "access_token", sub: "OWNER", scope: "openid",
    nbf: Date.now() / 1000 - 5, exp: Date.now() / 1000 + 60 });
  state.client.mockReturnValue({ schema: () => ({ rpc: state.rpc }) });
  state.rpc.mockImplementation(async (name: string) => {
    const values: Record<string, unknown> = {
      matrix_resolve_principal: { issuer, subject: "OWNER", principal: owner },
      matrix_agents_projection: [{ id: executor, principal: agent, agentPrincipal: agent, status: "active", roomId: null }],
      cloud_controller_mas_binding: { kind: "cloud", issuer, ownerPrincipal: owner, agentPrincipal: agent,
        masUser: "AGENT", ownerMasUser: "OWNER", deviceId: "CLOUD" },
      cloud_execution_status: { agents: [{ agentPrincipal: agent, executor: "cloud", readiness: "ready", enrollment: { state: "active", trust: "trusted" } }] },
    };
    if (!(name in values)) throw Error(`unexpected fixture RPC ${name}`);
    return { data: values[name], error: null };
  });
}
function request(cloud = false, bodyOverride?: unknown) {
  return new Request("https://api.test/api/matrix/v1/recall", { method: "POST",
    headers: { authorization: `Bearer ${cloud ? "s".repeat(43) : "owner-token"}`, "content-type": "application/json",
      ...(cloud ? { "x-atum-controller": executor } : {}) },
    body: JSON.stringify(bodyOverride ?? { requestId: executor, audience: { class: cloud ? "background_private" : "private_owner" },
      agentPrincipal: agent, query: "current query", limits: { maxItems: 5, maxContentBytes: 1536 } }) });
}
afterEach(async () => { await managedBrainRuntime.close(); vi.unstubAllEnvs(); vi.clearAllMocks(); });

it("retired managed-brain recall stub fails closed with 503 in BOTH fronts even if env is set", async () => {
  configure();
  vi.stubEnv("ATUM_MANAGED_BRAIN_CONFIG", "/synthetic/private-memory.json");
  const nativeRes = await handleMatrixDomain(request(), "recall");
  const cloudRes = await handleMatrixCloudController(request(true), ["executors", executor, "recall"]);
  expect(nativeRes.status).toBe(503);
  expect(await nativeRes.json()).toEqual({ error: "unavailable" });
  expect(cloudRes.status).toBe(503);
  expect(await cloudRes.json()).toEqual({ error: "unavailable" });
  expect(await managedBrainRuntime.runtime()).toBeNull();
});

it("missing runtime configuration fails closed in both fronts without opening a runtime", async () => {
  configure();
  vi.stubEnv("ATUM_MANAGED_BRAIN_CONFIG", "");
  expect((await handleMatrixDomain(request(), "recall")).status).toBe(503);
  expect((await handleMatrixCloudController(request(true), ["executors", executor, "recall"])).status).toBe(503);
});

it("authentication and schema validation preserve exact 401 and 400 responses on retired recall fronts", async () => {
  configure();
  expect((await handleMatrixDomain(request(false, { invalid: true }), "recall")).status).toBe(400);
  expect((await handleMatrixCloudController(request(true, { invalid: true }), ["executors", executor, "recall"])).status).toBe(400);
  state.introspect.mockResolvedValue({ active: false });
  expect((await handleMatrixDomain(request(), "recall")).status).toBe(401);
});
