// @vitest-environment node
// Reliability R6: the Shell's lease and custody 503s. One MAS client per process, a closed reason on
// every 503 the Macs and the controller see, and exactly one structural line per 503.
import { afterEach, beforeEach, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
const state = vi.hoisted(() => ({ rpc: vi.fn(), client: vi.fn(), masAuthority: vi.fn(), introspect: vi.fn(),
  userStatus: vi.fn(), built: 0 }));
vi.mock("../supabase/service", () => ({ createServiceRoleClient: state.client }));
vi.mock("../matrix-authority", async (original) => ({
  ...(await original<typeof import("../matrix-authority")>()),
  masAuthority: state.masAuthority,
}));
import { unavailable } from "../matrix-authority";

const issuer = "https://mas.example/";
const owner = { issuer, subject: "subject", principal: "17200000-0000-4000-8000-000000000001" };
const executorId = "17200000-0000-4000-8000-000000000002";
const agentPrincipal = "17200000-0000-4000-8000-000000000003";
const controllerId = "17200000-0000-4000-8000-000000000004";
const validBinding = { issuer, masUser: "MASAGENT", agentPrincipal, appId: null };
let warn: { mock: { calls: unknown[][] }; mockClear(): void };

beforeEach(() => {
  vi.resetModules();
  state.built = 0;
  // Every construction is a distinct client, so reuse is something a test can see.
  state.masAuthority.mockImplementation(() => ({ client: ++state.built, introspect: state.introspect,
    userStatus: state.userStatus, userMatrixId: vi.fn(), session: vi.fn(), agentUser: vi.fn() }));
  warn = vi.spyOn(console, "warn").mockImplementation(() => {});
});
afterEach(() => { vi.unstubAllEnvs(); vi.clearAllMocks(); vi.restoreAllMocks(); });
const load = () => import("../matrix-domain-server");

function configured(extra: Record<string, string> = {}) {
  for (const [name, value] of Object.entries({ DOMAIN_ENABLED: "true", ISSUER: issuer,
    NATIVE_CLIENT_ID: "native", INTROSPECTION_CLIENT_ID: "reader", INTROSPECTION_CLIENT_SECRET: "test-reader",
    OPERATOR_CLIENT_ID: "operator", OPERATOR_CLIENT_SECRET: "test-operator", ADMIN_BASE_URL: "https://admin.example/",
    ...extra })) vi.stubEnv(`ATUM_MATRIX_${name}`, value);
  state.introspect.mockResolvedValue({ active: true, client_id: "native", token_type: "access_token", sub: "subject",
    scope: "openid", nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 60 });
  state.userStatus.mockResolvedValue("active");
  state.client.mockReturnValue({ schema: () => ({ rpc: state.rpc }) });
}
/** The service-role RPC, answering by name; an unlisted name is a SQL error. */
function sql(answers: Record<string, unknown | (() => { data: unknown; error: unknown })>) {
  state.rpc.mockImplementation(async (name: string) => {
    const answer = answers[name];
    if (typeof answer === "function") return (answer as () => { data: unknown; error: unknown })();
    return name in answers ? { data: answer, error: null } : { data: null, error: { message: "unexpected" } };
  });
}
const leaseRequest = (token = "test-only-bearer") => new Request("https://api.example/api/matrix/v1/local-hermes/lease", {
  method: "POST", headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
  body: JSON.stringify({ operation: "acquire", executorId }) });
const meRequest = () => new Request("https://api.example/api/matrix/v1/me", { headers: { authorization: "Bearer test-only-bearer" } });
const controllerRequest = () => new Request("https://api.example/api/matrix/v1/cloud/controller/lease", {
  method: "POST", headers: { authorization: `Bearer ${"c".repeat(43)}`, "x-atum-controller": controllerId, "content-type": "application/json" },
  body: JSON.stringify({ executorId, protocol: 3, operation: "acquire" }) });
const lines = () => warn.mock.calls.map((call) => call.join(" "));
const LINE = (route: string, reason: string) => new RegExp(`^atum_matrix_503 route=${route} reason=${reason} ms=\\d+$`);

it("builds one MAS client per process for the lease, domain, controller and company-room routes", async () => {
  configured();
  const { handleMatrixDomain, handleMatrixCloudController, handleMatrixCompanyRoomController } = await load();
  sql({ matrix_resolve_principal: owner, matrix_executor_mas_binding: validBinding, matrix_executor_lease: { held: true },
    cloud_controller_mas_binding: { ...validBinding, kind: "cloud", ownerPrincipal: owner.principal, ownerMasUser: "MASOWNER" } });
  vi.stubEnv("ATUM_MATRIX_CLOUD_ENABLED", "true");
  for (let i = 0; i < 3; i++) expect((await handleMatrixDomain(leaseRequest(), "lease")).status).toBe(200);
  await handleMatrixDomain(meRequest(), "me");
  for (let i = 0; i < 3; i++) await handleMatrixCloudController(controllerRequest(), ["lease"]);
  await handleMatrixCompanyRoomController(controllerRequest());
  expect(state.masAuthority).toHaveBeenCalledTimes(1);
  // The controller path really used it: it asked MAS about both participants of the binding.
  expect(state.userStatus).toHaveBeenCalledWith({ issuer, masUser: "MASOWNER" });
});

it("builds a new client only when the MAS configuration changes", async () => {
  configured();
  const { handleMatrixDomain, handleMatrixCloudController } = await load();
  sql({ matrix_resolve_principal: owner });
  await handleMatrixDomain(meRequest(), "me");
  await handleMatrixCloudController(controllerRequest(), ["lease"]);
  expect(state.masAuthority).toHaveBeenCalledTimes(1);
  // A rotated operator credential must not keep serving from the old client's grant.
  vi.stubEnv("ATUM_MATRIX_OPERATOR_CLIENT_SECRET", "test-operator-rotated");
  await handleMatrixDomain(meRequest(), "me");
  await handleMatrixCloudController(controllerRequest(), ["lease"]);
  await handleMatrixDomain(meRequest(), "me");
  expect(state.masAuthority).toHaveBeenCalledTimes(2);
  expect(state.masAuthority.mock.calls[1]![0].operatorClientSecret).toBe("test-operator-rotated");
});

it("keeps no handler, and so no client, for a configuration that has been replaced (R6 review)", async () => {
  configured();
  const { handleMatrixDomain, handleMatrixCloudController } = await load();
  sql({ matrix_resolve_principal: owner });
  await handleMatrixDomain(meRequest(), "me");
  expect(state.masAuthority).toHaveBeenCalledTimes(1);
  // The secret is rotated and only the controller route sees it: the shared client is replaced.
  vi.stubEnv("ATUM_MATRIX_OPERATOR_CLIENT_SECRET", "test-operator-rotated");
  await handleMatrixCloudController(controllerRequest(), ["lease"]);
  expect(state.masAuthority).toHaveBeenCalledTimes(2);
  // Back to the first configuration. The domain route's handler still held the first client and answered
  // from it (its key matched); the replaced client must be gone, so the route builds from the current one.
  vi.stubEnv("ATUM_MATRIX_OPERATOR_CLIENT_SECRET", "test-operator");
  await handleMatrixDomain(meRequest(), "me");
  expect(state.masAuthority).toHaveBeenCalledTimes(3);
  expect(state.masAuthority.mock.calls[2]![0].operatorClientSecret).toBe("test-operator");
});

it("answers a switched-off cloud with not_configured, in the body and in the line", async () => {
  configured();
  const { handleMatrixCloudController } = await load();
  sql({});
  const response = await handleMatrixCloudController(controllerRequest(), ["lease"]);
  expect(response.status).toBe(503);
  expect(await response.json()).toEqual({ error: "matrix_503", details: { reason: "not_configured" } });
  expect(lines()).toHaveLength(1);
  expect(lines()[0]).toMatch(LINE("controller/lease", "not_configured"));
});

it("answers a lease whose MAS check failed with mas_unavailable, and writes one line without the request", async () => {
  configured();
  const { handleMatrixDomain } = await load();
  sql({ matrix_resolve_principal: owner, matrix_executor_mas_binding: validBinding, matrix_executor_lease: { held: true } });
  state.userStatus.mockRejectedValue(unavailable("mas_unavailable"));
  const response = await handleMatrixDomain(leaseRequest(), "lease");
  expect(response.status).toBe(503);
  expect(await response.json()).toEqual({ error: "matrix_503", details: { reason: "mas_unavailable" } });
  expect(state.rpc.mock.calls.map(([name]) => name)).not.toContain("matrix_executor_lease");
  expect(lines()).toHaveLength(1);
  expect(lines()[0]).toMatch(LINE("lease", "mas_unavailable"));
  expect(lines().join("\n")).not.toMatch(/test-only-bearer|MASAGENT|17200000|subject/);
});

it("answers an introspection outage with mas_unavailable before any database call", async () => {
  configured();
  const { handleMatrixDomain } = await load();
  state.introspect.mockRejectedValue(unavailable("mas_unavailable"));
  const response = await handleMatrixDomain(leaseRequest(), "lease");
  expect(await response.json()).toEqual({ error: "matrix_503", details: { reason: "mas_unavailable" } });
  expect(state.rpc).not.toHaveBeenCalled();
  expect(lines()[0]).toMatch(LINE("lease", "mas_unavailable"));
});

it("answers a binding that does not describe a MAS user with binding_invalid", async () => {
  configured();
  const { handleMatrixDomain } = await load();
  for (const bad of [{ ...validBinding, issuer: "https://other.example/" }, { ...validBinding, masUser: "not valid!" },
    { ...validBinding, agentPrincipal: "nope" }, null]) {
    warn.mockClear();
    sql({ matrix_resolve_principal: owner, matrix_executor_mas_binding: bad });
    const response = await handleMatrixDomain(leaseRequest(), "lease");
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "matrix_503", details: { reason: "binding_invalid" } });
    expect(lines()).toHaveLength(1);
    expect(lines()[0]).toMatch(LINE("lease", "binding_invalid"));
  }
  expect(state.userStatus).not.toHaveBeenCalled();
});

it("answers a database timeout on the lease call with store_unavailable", async () => {
  configured();
  const { handleMatrixDomain } = await load();
  sql({ matrix_resolve_principal: owner, matrix_executor_mas_binding: validBinding,
    matrix_executor_lease: () => ({ data: null, error: { code: "57014", message: "canceling statement due to statement timeout" } }) });
  const response = await handleMatrixDomain(leaseRequest(), "lease");
  expect(response.status).toBe(503);
  expect(await response.json()).toEqual({ error: "matrix_503", details: { reason: "store_unavailable" } });
  expect(lines()[0]).toMatch(LINE("lease", "store_unavailable"));
});

it("answers an unconfigured Matrix domain with not_configured on the lease route", async () => {
  vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED", "false");
  const { handleMatrixDomain } = await load();
  const response = await handleMatrixDomain(leaseRequest(), "lease");
  expect(response.status).toBe(503);
  expect(await response.json()).toEqual({ error: "matrix_503", details: { reason: "not_configured" } });
  expect(lines()).toHaveLength(1);
  expect(lines()[0]).toMatch(LINE("lease", "not_configured"));
  expect(state.masAuthority).not.toHaveBeenCalled();
});

it("leaves the phone's routes on their contract's bare 503 and still writes the line", async () => {
  configured();
  const { handleMatrixDomain } = await load();
  sql({ matrix_resolve_principal: () => ({ data: null, error: { code: "57014", message: "timeout" } }) });
  const response = await handleMatrixDomain(meRequest(), "me");
  expect(response.status).toBe(503);
  expect(await response.json()).toEqual({ error: "matrix_503" });
  expect(lines()).toHaveLength(1);
  expect(lines()[0]).toMatch(LINE("me", "store_unavailable"));
});

it("writes no 503 line for a request that does not fail", async () => {
  configured();
  const { handleMatrixDomain } = await load();
  sql({ matrix_resolve_principal: owner, matrix_executor_mas_binding: validBinding, matrix_executor_lease: { held: true } });
  expect((await handleMatrixDomain(leaseRequest(), "lease")).status).toBe(200);
  expect(warn).not.toHaveBeenCalled();
});

it("answers the controller's custody call with the closed reason and one line naming only the route", async () => {
  configured();
  vi.stubEnv("ATUM_MATRIX_CLOUD_ENABLED", "true");
  const { handleMatrixCloudController } = await load();
  sql({ cloud_controller_mas_binding: { ...validBinding, kind: "cloud", ownerPrincipal: owner.principal, ownerMasUser: "MASOWNER" } });
  state.userStatus.mockRejectedValue(unavailable("mas_unavailable"));
  const response = await handleMatrixCloudController(controllerRequest(), ["lease"]);
  expect(response.status).toBe(503);
  expect(await response.json()).toEqual({ error: "matrix_503", details: { reason: "mas_unavailable" } });
  expect(lines()).toHaveLength(1);
  expect(lines()[0]).toMatch(LINE("controller/lease", "mas_unavailable"));
  expect(lines().join("\n")).not.toMatch(/c{43}|MASOWNER|MASAGENT|17200000/);
});

it("answers a custody binding of the wrong shape with binding_invalid, and a database outage with store_unavailable", async () => {
  configured();
  vi.stubEnv("ATUM_MATRIX_CLOUD_ENABLED", "true");
  const { handleMatrixCloudController } = await load();
  sql({ cloud_controller_mas_binding: { ...validBinding, issuer: "https://other.example/", kind: "cloud",
    ownerPrincipal: owner.principal, ownerMasUser: "MASOWNER" } });
  const wrong = await handleMatrixCloudController(controllerRequest(), ["lease"]);
  expect(await wrong.json()).toEqual({ error: "matrix_503", details: { reason: "binding_invalid" } });
  expect(lines()[0]).toMatch(LINE("controller/lease", "binding_invalid"));
  warn.mockClear();
  sql({ cloud_controller_mas_binding: () => ({ data: null, error: { code: "57014", message: "store read timeout" } }) });
  const down = await handleMatrixCloudController(controllerRequest(), ["lease"]);
  expect(await down.json()).toEqual({ error: "matrix_503", details: { reason: "store_unavailable" } });
  expect(lines()).toHaveLength(1);
  expect(lines()[0]).toMatch(LINE("controller/lease", "store_unavailable"));
});

it("answers an unconfigured controller with not_configured", async () => {
  vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED", "false");
  const { handleMatrixCloudController } = await load();
  const response = await handleMatrixCloudController(controllerRequest(), ["executors", executorId, "session"]);
  expect(response.status).toBe(503);
  expect(await response.json()).toEqual({ error: "matrix_503", details: { reason: "not_configured" } });
  // The executor ID in the path never reaches the line.
  expect(lines()[0]).toMatch(LINE("controller/executors/:id/session", "not_configured"));
});

it("leaves one line and a named reason on the company controllers' own 503s (R6 review)", async () => {
  configured();
  const { handleMatrixCloudController, handleMatrixCompanyRoomController } = await load();
  const get = (path: string) => new Request(`https://api.example/api/matrix/v1/cloud/controller/${path}`, {
    headers: { authorization: `Bearer ${"c".repeat(43)}`, "x-atum-controller": controllerId } });
  const post = () => new Request("https://api.example/api/matrix/v1/cloud/company-rooms", { method: "POST",
    headers: { authorization: `Bearer ${"c".repeat(43)}`, "x-atum-controller": controllerId, "content-type": "application/json" },
    body: JSON.stringify({}) });
  // Switched off: the channel-room and project-reader controllers answer 503 themselves, as not_configured.
  for (const [path, route] of [["company-channel-rooms/work", "controller/company-channel-rooms/work"],
    ["company-project-readers/work", "controller/company-project-readers/work"]] as const) {
    warn.mockClear();
    const response = await handleMatrixCloudController(get(path), path.split("/"));
    expect(response.status, path).toBe(503);
    expect(await response.json(), path).toMatchObject({ details: { reason: "not_configured" } });
    expect(lines(), path).toHaveLength(1);
    expect(lines()[0], path).toMatch(LINE(route, "not_configured"));
  }
  // A database outage under an enabled channel-room controller names its closed reason.
  vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED", "true");
  sql({ company_channel_manager_assignment: () => ({ data: null, error: { code: "57014", message: "store read timeout" } }) });
  warn.mockClear();
  const down = await handleMatrixCloudController(get("company-channel-rooms/assignment"), ["company-channel-rooms", "assignment"]);
  expect(down.status).toBe(503);
  const body = await down.json() as { details?: { reason?: string } };
  expect(body.details?.reason).toBe("store_unavailable");
  expect(lines()).toHaveLength(1);
  expect(lines()[0]).toMatch(LINE("controller/company-channel-rooms/assignment", body.details!.reason!));
  // The company-room controller: switched off is a 503 with a line.
  warn.mockClear();
  const room = await handleMatrixCompanyRoomController(post());
  expect(room.status).toBe(503);
  expect(lines()).toHaveLength(1);
  expect(lines()[0]).toMatch(LINE("controller/company-rooms", "[a-z_]+"));
  expect(lines().join("\n")).not.toMatch(/c{43}|17200000/);
});
