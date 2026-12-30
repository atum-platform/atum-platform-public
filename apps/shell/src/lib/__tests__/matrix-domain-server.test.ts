// @vitest-environment node
import { createHash } from "node:crypto";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { BoundaryError, bridgeHeader, bridgeVersion, type ConnectionServices } from "../connection-device-flow";
import * as connectionRegistry from "../connection-device-flow";
import { authenticateSupervisor } from "../connection-mint";
import { matrixV1RouteHandler } from "@/lib/matrix-v1-test-helper";
const postDeviceServices = matrixV1RouteHandler("device-services", "POST");
const postT3McpServers = matrixV1RouteHandler("cloud/host/t3-mcp-servers", "POST");
const postWorkBundle = matrixV1RouteHandler("cloud/host/work-bundle", "POST");
const postWorkSubscriptions = matrixV1RouteHandler("cloud/host/work-subscriptions", "POST");
import { afterEach, expect, it, vi } from "vitest";
import type { MasAuthority } from "../matrix-authority";
vi.mock("server-only", () => ({}));
const companyWorkLoads = vi.hoisted(() => new Set<string>());
vi.mock("../company-work", async (original) => {
  companyWorkLoads.add("routes");
  return original<typeof import("../company-work")>();
});
vi.mock("../atum-company-work-assertion", async (original) => {
  companyWorkLoads.add("signer");
  return original<typeof import("../atum-company-work-assertion")>();
});
const state = vi.hoisted(() => ({ rpc: vi.fn(), client: vi.fn(), introspect: vi.fn(), agentUser: vi.fn(), session: vi.fn(), userStatus: vi.fn(),
  allowanceIdentity: vi.fn<NonNullable<MasAuthority["allowanceIdentity"]>>(),
  userMatrixId: vi.fn<NonNullable<MasAuthority["userMatrixId"]>>(), synapseRoomState: vi.fn(), synapseRoomEvent: vi.fn(),
  strangerRoomStart: vi.fn(),
  configuredRegistration: vi.fn(), resolveRegistration: vi.fn() }));
vi.mock("../supabase/service", () => ({ createServiceRoleClient: state.client }));
vi.mock("../matrix-authority", async (original) => ({
  ...(await original<typeof import("../matrix-authority")>()),
  masAuthority: () => ({ introspect: state.introspect, agentUser: state.agentUser, session: state.session,
    userStatus: state.userStatus, allowanceIdentity: state.allowanceIdentity, userMatrixId: state.userMatrixId,
    synapseRoomState: state.synapseRoomState, synapseRoomEvent: state.synapseRoomEvent,
    strangerRoomStart: state.strangerRoomStart }),
}));
vi.mock("../app-registration", async (original) => ({
  ...(await original<typeof import("../app-registration")>()),
  configuredAppRegistration: state.configuredRegistration,
  resolveAppRegistration: state.resolveRegistration,
}));
import { SignedDataVerifier, Environment } from "@apple/app-store-server-library";
import { handleAgentLearningMcp, handleAppBotsHost, handleAppleNotifications, handleMatrixCloudController, handleMatrixCompanyHostBinding, handleMatrixCompanyHostPeople, handleMatrixDomain } from "../matrix-domain-server";
import { hostBinding } from "../../../../../spec/company-host/fixtures";
import * as agentLearningRoute from "../../app/api/mcp/agent-learning/route";
afterEach(() => { vi.unstubAllEnvs(); vi.clearAllMocks(); });
const request = () => new Request("https://api.example/api/matrix/v1/me", { headers: { authorization: "Bearer test-only" } });
function configured() {
  state.userStatus.mockResolvedValue("active");
  for (const [name, value] of Object.entries({ DOMAIN_ENABLED: "true", ISSUER: "https://mas.example/",
    NATIVE_CLIENT_ID: "native", INTROSPECTION_CLIENT_ID: "reader", INTROSPECTION_CLIENT_SECRET: "test-reader",
    OPERATOR_CLIENT_ID: "operator", OPERATOR_CLIENT_SECRET: "test-operator", ADMIN_BASE_URL: "https://admin.example/" })) vi.stubEnv(`ATUM_MATRIX_${name}`, value);
  state.introspect.mockResolvedValue({ active: true, client_id: "native", token_type: "access_token", sub: "subject",
    scope: "openid", nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 60 });
  state.client.mockReturnValue({ schema: (schema: string) => { expect(schema).toBe("atum"); return { rpc: state.rpc }; } });
}

it("admits runtime company bindings without bridge config only when S2 is enabled", async () => {
  configured();
  vi.stubEnv("ATUM_HOST_BRIDGE_CONFIG", undefined);
  vi.stubEnv("ATUM_COMPANY_S2_RUNTIME_ENABLED", undefined);
  const { computer, incarnation, owner } = hostBinding;
  const digest = createHash("sha256").update("host-secret").digest("hex");
  state.rpc.mockImplementation(async name => ({
    data: name === "agent_runtime_host_enrollments" ? [{ computer, incarnation, digest, owners: [owner] }] : hostBinding,
    error: null,
  }));
  const bind = () => handleMatrixCompanyHostBinding(new Request("https://api.example/api/matrix/v1/cloud/host/company/binding", {
    method: "POST", body: "{}", headers: {
      [bridgeHeader]: bridgeVersion, "x-atum-company-host": "1", "content-type": "application/json",
      "x-atum-computer": computer, "x-atum-incarnation": incarnation,
      authorization: "Bearer host-secret", "x-atum-runtime-credential": "runtime-secret",
    },
  }));
  expect((await bind()).status).toBe(403);
  expect(state.rpc).not.toHaveBeenCalled();
  vi.stubEnv("ATUM_COMPANY_S2_RUNTIME_ENABLED", "true");
  const response = await bind();
  expect(response.status).toBe(200);
  expect((await response.json()).binding).toEqual(hostBinding);
  expect(state.rpc.mock.calls.map(([name]) => name)).toEqual([
    "agent_runtime_host_enrollments", "company_host_binding",
  ]);
});

const roomController = "17100000-0000-4000-8000-000000000001";
const roomCompany = "17100000-0000-4000-8000-000000000002";
const roomChannel = "17100000-0000-4000-8000-000000000003";
const roomAttempt = "17100000-0000-4000-8000-000000000004";
const roomManager = "17100000-0000-4000-8000-000000000005";
const roomExecutor = "17100000-0000-4000-8000-000000000006";
const roomMember = "17100000-0000-4000-8000-000000000007";
const roomToken = "c".repeat(43);
it.each(["profile_mismatch", "app_onboarding_first_value_profile_mismatch", "app_onboarding_first_value_lease_invalid"])(
  "handles %s from the pre-send authorization RPC without exposing SQL errors", async message => {
    configured();
    vi.stubEnv("ATUM_APP_BOTS_ENABLED", "true");
    state.rpc.mockImplementation(async name => name === "settle_app_onboarding_first_value_delivery"
      ? { data: "retry_scheduled", error: null } : { data: null, error: { code: "42501", message } });
    const mismatch = message.endsWith("profile_mismatch");
    const response = await handleAppBotsHost(new Request("https://api.example/bots/moon/first-value", {
      method: "POST", headers: { authorization: `Bearer ${roomToken}`, "x-atum-bot-host": roomController,
        "content-type": "application/json" },
      body: JSON.stringify({ instance: roomAttempt, operation: "authorize", delivery_id: roomChannel, lease_token: roomManager }),
    }), ["bots", "moon", "first-value"]);
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "unavailable" });
    expect(state.rpc).toHaveBeenCalledTimes(mismatch ? 2 : 1);
    if (mismatch) expect(state.rpc).toHaveBeenLastCalledWith("settle_app_onboarding_first_value_delivery",
      expect.objectContaining({ target_delivery_id: roomChannel, target_lease_token: roomManager,
        delivered: false, failure_error_code: "profile_mismatch" }));
  },
);
function roomAssignment() {
  return { schemaVersion: 1, manager: { schemaVersion: 1, executorId: roomExecutor, managerPrincipal: roomManager,
    managerUserId: "@manager:example", deviceId: "ATUM_TEAM_MANAGER_DEVICE", assignmentEpoch: 1,
    storeGeneration: 1, custodyGeneration: 1, sessionState: "active", trustState: "active",
    role: "shared_sdk_channel_room_manager", capabilityProfile: "team_space_channel_rooms_only" },
    _issuer: "https://mas.example/", _masUser: "MANAGER", _sessionId: "MANAGERSESSION" };
}
function roomPlan() {
  return { schemaVersion: 1, companyId: roomCompany, channelId: roomChannel, issuer: "https://mas.example/",
    companyGeneration: 1, channelGeneration: 1, channelState: "provisioning", posting: "open",
    createState: "new", roomState: "not_provisioned", attemptId: roomAttempt,
    managerPrincipal: roomManager, managerMasUser: "MANAGER", managerUserId: "@manager:example",
    assignmentEpoch: 1, displayName: "Launch", roomId: null,
    members: [{ principal: roomMember, masUser: "MEMBER", userId: "@member:example" }], exclusions: [],
    reconciledAuthorityGeneration: 0, reconciledChannelGeneration: 0,
    reconciledManagerAssignmentEpoch: 0, reconciledChannelState: null };
}
function roomRequest() {
  return new Request("https://api.example/api/matrix/v1/cloud/controller/company-channel-rooms", { method: "POST", headers: {
    authorization: `Bearer ${roomToken}`, "x-atum-controller": roomController, "content-type": "application/json" },
  body: JSON.stringify({ schemaVersion: 1, operation: "plan", companyId: roomCompany, channelId: roomChannel }) });
}

it("serves the private CoS capability only while the feature is enabled", async () => {
  configured();
  const capabilityRequest = () => new Request(
    "https://api.example/api/matrix/v1/cloud/controller/company-private-cos");
  vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_AI_ENABLED", "true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_PRIVATE_COS_ENABLED", "false");
  expect((await handleMatrixCloudController(capabilityRequest(), ["company-private-cos"])).status).toBe(404);
  vi.stubEnv("ATUM_MATRIX_COMPANY_PRIVATE_COS_ENABLED", "true");
  const enabled = await handleMatrixCloudController(capabilityRequest(), ["company-private-cos"]);
  expect(enabled.status).toBe(200);
  expect(await enabled.json()).toMatchObject({ profile: "atum.company-private-cos/1.3",
    roomEncrypted: false, roomName: "Chief of Staff" });
  expect(state.rpc).not.toHaveBeenCalled();
});

it("gates company channel rooms on their workspace and dedicated manager flags before controller or MAS work", async () => {
  configured();
  for (const [workspace, channelRooms] of [["false", "true"], ["true", "false"]]) {
    vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", workspace);
    vi.stubEnv("ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED", channelRooms);
    const result = await handleMatrixCloudController(roomRequest(), ["company-channel-rooms"]);
    expect(result.status).toBe(503);
    expect(state.rpc).not.toHaveBeenCalled();
    expect(state.userStatus).not.toHaveBeenCalled();
    expect(state.userMatrixId).not.toHaveBeenCalled();
    vi.clearAllMocks();
  }
});

it("composes channel rooms through the singleton controller identity and projects no MAS subjects", async () => {
  configured();
  vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED", "true");
  const plan = roomPlan();
  state.rpc.mockImplementation(async (name: string) => name === "company_channel_manager_assignment"
    ? { data: roomAssignment(), error: null } : name === "company_channel_room_lifecycle_v11"
      ? { data: plan, error: null } : { data: null, error: { message: "unexpected" } });
  state.userMatrixId.mockImplementation(async ({ masUser }) => ({ MANAGER: "@manager:example", MEMBER: "@member:example" }[masUser]!));

  const result = await handleMatrixCloudController(roomRequest(), ["company-channel-rooms"]);
  expect(result.status).toBe(200);
  const body = await result.text();
  expect(JSON.parse(body)).toEqual({ schemaVersion: 1, companyId: roomCompany, channelId: roomChannel,
    displayName: "Launch", attemptId: roomAttempt, state: "new", companyGeneration: 1,
    channelGeneration: 1, assignmentEpoch: 1, managerUserId: "@manager:example",
    activeHumans: [{ principal: roomMember, userId: "@member:example" }], excludedHumans: [],
    posting: "open", roomId: null });
  expect(state.rpc.mock.calls).toEqual([
    ["company_channel_manager_assignment", { p_controller: roomController, p_credential_digest: expect.any(String) }],
    ["company_channel_room_lifecycle_v11", { p_controller: roomController, p_credential_digest: expect.any(String),
      p_company: roomCompany, p_channel: roomChannel, p_input: { operation: "plan" } }],
  ]);
  expect(state.userStatus.mock.calls).toEqual([
    [{ issuer: "https://mas.example/", masUser: "MANAGER" }], [{ issuer: "https://mas.example/", masUser: "MEMBER" }],
  ]);
  expect(state.userMatrixId.mock.calls).toEqual(state.userStatus.mock.calls);
  expect(state.rpc.mock.calls.map(([name]) => name)).not.toContain("matrix_resolve_principal");
  expect(state.rpc.mock.calls.map(([name]) => name)).not.toContain("matrix_wallet");
  expect(state.rpc.mock.calls.map(([name]) => name)).not.toContain("cloud_owner_serial");
  expect(body).not.toMatch(/issuer|MasUser|MANAGER|MEMBER/);
});

it("leaves the personal Matrix domain path on principal resolution when company rooms are enabled", async () => {
  configured();
  vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_ROOMS_ENABLED", "true");
  const owner = { issuer: "https://mas.example/", subject: "subject", principal: "17100000-0000-4000-8000-000000000008" };
  state.rpc.mockResolvedValueOnce({ data: owner, error: null })
    .mockResolvedValueOnce({ data: { audience: "public", entries: [] }, error: null });
  const result = await handleMatrixDomain(request(), "me");
  expect(result.status).toBe(200);
  expect(await result.json()).toEqual({ ...owner, betaFeatures: false });
  expect(state.rpc.mock.calls).toEqual([
    ["matrix_resolve_principal", { p_issuer: owner.issuer, p_subject: owner.subject }],
    ["roster_policy_effective", { p_owner: owner.principal }],
  ]);
  expect(state.rpc.mock.calls.map(([name]) => name)).not.toContain("company_room_controller");
});

it("/me returns exactly the closed identity fields even when the resolver adds a handle", async () => {
  // The iPhone's /me decoder is closed: an extra key (0424's `handle`) made every phone
  // account-services sign-in fail for accounts with an assigned handle.
  configured();
  const owner = { issuer: "https://mas.example/", subject: "subject", principal: "17100000-0000-4000-8000-000000000009" };
  state.rpc.mockResolvedValueOnce({ data: { ...owner, handle: "minh", legacy: false }, error: null })
    .mockResolvedValueOnce({ data: { audience: "internal", entries: [] }, error: null });
  const result = await handleMatrixDomain(request(), "me");
  expect(result.status).toBe(200);
  const body = await result.json();
  expect(Object.keys(body).sort()).toEqual(["betaFeatures", "issuer", "principal", "subject"]);
  expect(body).toEqual({ ...owner, betaFeatures: true });
});

it("disabled or missing config never contacts MAS or uses legacy identity", async () => {
  vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED", "false");
  expect((await handleMatrixDomain(request(), "me")).status).toBe(503);
  vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED", "true"); vi.stubEnv("ATUM_MATRIX_ISSUER", "");
  expect((await handleMatrixDomain(request(), "me")).status).toBe(503);
  expect(state.client).not.toHaveBeenCalled(); expect(state.introspect).not.toHaveBeenCalled();
});
it.each([
  { data: null, error: { message: "test-only database detail" } },
  { data: { audience: true }, error: null },
])("preserves the resolved identity without a confirmed audience (%j)", async (policyResult) => {
  configured(); const owner = { issuer: "https://mas.example/", subject: "subject", principal: "17100000-0000-4000-8000-000000000010" };
  state.rpc.mockResolvedValueOnce({ data: owner, error: null })
    .mockResolvedValueOnce(policyResult);
  const result = await handleMatrixDomain(request(), "me");
  expect(result.status).toBe(200); expect(await result.json()).toEqual({ ...owner, betaFeatures: false });
  expect(state.rpc).toHaveBeenCalledWith("matrix_resolve_principal", { p_issuer: owner.issuer, p_subject: owner.subject });
  expect(state.rpc).toHaveBeenCalledWith("roster_policy_effective", { p_owner: owner.principal });
});
it.each([["matrix_denied", 403], ["matrix_conflict", 403], ["matrix_invalid", 400], ["matrix_pending", 503], ["secret internal detail", 503]])(
  "maps SQL %s to a redacted %s without treating it as empty data", async (message, status) => {
    configured(); state.rpc.mockResolvedValue({ data: null, error: { message } });
    const result = await handleMatrixDomain(request(), "me");
    expect(result.status).toBe(status); expect(await result.json()).toEqual({ error: `matrix_${status}` });
    expect(result.headers.get("cache-control")).toBe("no-store");
  });
it("maps a per-owner bound (SQL PT429) to 429 with the database's Retry-After", async () => {
  configured(); state.rpc.mockResolvedValue({ data: null, error: { code: "PT429", message: "matrix_rate_limited", details: "42" } });
  const result = await handleMatrixDomain(request(), "me");
  expect(result.status).toBe(429); expect(result.headers.get("retry-after")).toBe("42");
  expect(await result.json()).toEqual({ error: "matrix_429" });
});
it("provisions a new owner's app proxy named from the approved registry entry, then enrolls it", async () => {
  configured(); vi.stubEnv("ATUM_MATRIX_APP_PROXIES_ENABLED", "true");
  const owner = { issuer: "https://mas.example/", subject: "subject", principal: "15000000-0000-4000-8000-000000000001" };
  const app = "15000000-0000-4000-8000-000000000002", version = "15000000-0000-4000-8000-000000000003";
  const executorId = "15000000-0000-4000-8000-000000000004", agent = "15000000-0000-4000-8000-000000000005";
  const username = "agent-0123456789abcdef0123", matrixUser = `@${username}:example`;
  state.resolveRegistration.mockResolvedValue({ status: "ready", appId: app, appVersionId: version, specialist: { name: "Moon" } });
  // The proxy's app id is an identity lookup by slug (plan 2.6): the `atum.apps` row answers.
  const lookups: unknown[][] = [];
  state.client.mockReturnValue({ schema: (schema: string) => { expect(schema).toBe("atum"); return { rpc: state.rpc, from: (table: string) => {
    const query = { select: () => query, eq: (column: string, value: unknown) => { lookups.push([table, column, value]); return query; },
      maybeSingle: async () => ({ data: { id: app, slug: "moon", status: "active", active_version_id: version }, error: null }) };
    return query;
  } }; } });
  state.agentUser.mockResolvedValue({ id: "01MASPROXY", matrixUser });
  state.session.mockResolvedValue({ data: { id: "Session150", attributes: { access_token: "test-proxy-token",
    expires_at: new Date(Date.now() + 3500000).toISOString() } } });
  const data: Record<string, unknown> = { matrix_resolve_principal: owner,
    matrix_app_proxy_provision_begin: { state: "create", username },
    matrix_app_proxy_provision_finish: { state: "bound", agentPrincipal: agent, matrixUser },
    matrix_app_executor_begin: { issuer: owner.issuer, action: "create", operationId: "15000000-0000-4000-8000-000000000006",
      sessionId: null, deviceId: "PROXY150", agentPrincipal: agent, masUser: "01MASPROXY", userId: matrixUser, appId: app,
      installationId: "15000000-0000-4000-8000-000000000007", appVersionId: version, linkEpoch: 1 },
    matrix_executor_mas_binding: { issuer: owner.issuer, masUser: "01MASPROXY", agentPrincipal: agent, appId: app },
    matrix_executor_finish: true };
  state.rpc.mockImplementation(async (name: string) => name in data ? { data: data[name], error: null } : { data: null, error: { message: "unexpected" } });
  const result = await handleMatrixDomain(new Request("https://api.example/api/matrix/v1/apps/moon/proxy", { method: "POST",
    headers: { authorization: "Bearer test-only", "content-type": "application/json" },
    body: JSON.stringify({ executorId, appVersionId: version, disclosureAccepted: true }) }), { kind: "app-proxy", slug: "moon", action: "executor" });
  expect(result.status).toBe(200);
  expect((await result.json()).agentPrincipal).toBe(agent);
  expect(state.agentUser).toHaveBeenCalledWith(username, "Moon");
  expect(state.rpc.mock.calls.map(([name]) => name)).toEqual(["matrix_resolve_principal", "matrix_app_proxy_provision_begin",
    "matrix_app_proxy_provision_finish", "matrix_executor_mas_binding", "matrix_app_executor_begin", "matrix_executor_finish"]);
  expect(lookups).toEqual([["apps", "slug", "moon"]]);
});
it("wires the wallet routes to the ledger reads for the introspected principal only (G2-01, 0151)", async () => {
  configured();
  const owner = { issuer: "https://mas.example/", subject: "subject", principal: "15100000-0000-4000-8000-0000000000a1" };
  const wallet = { unit: "micro_proton", checkout_open: false, allowance: null,
    balances: { paid: 0, earned: 0, promo: 50_000_000_000, held: 0, available: 50_000_000_000 } };
  const data: Record<string, unknown> = { matrix_resolve_principal: owner, matrix_wallet: wallet, matrix_wallet_history: [] };
  state.rpc.mockImplementation(async (name: string) => name in data ? { data: data[name], error: null } : { data: null, error: { message: "unexpected" } });
  const read = (path: string, headers: Record<string, string> = {}) => handleMatrixDomain(new Request(`https://api.example/api/matrix/v1${path}`,
    { headers: { authorization: "Bearer test-only", ...headers } }), path.startsWith("/wallet/history") ? "wallet-history" : "wallet");
  const result = await read("/wallet", { "x-atum-principal": "15100000-0000-4000-8000-0000000000b1" });
  expect(result.status).toBe(200);
  expect((await result.json()).balances.available).toBe(50_000_000_000);
  expect(state.rpc.mock.calls).toEqual([["matrix_resolve_principal", { p_issuer: owner.issuer, p_subject: owner.subject }],
    ["matrix_wallet", { p_owner: owner.principal }]]);
  state.rpc.mockClear();
  expect((await read("/wallet/history?limit=5")).status).toBe(200);
  expect(state.rpc.mock.calls.at(-1)).toEqual(["matrix_wallet_history", { p_owner: owner.principal, p_limit: 6, p_before_at: null, p_before_id: null }]);
  state.rpc.mockClear();
  expect((await read("/wallet?principal=15100000-0000-4000-8000-0000000000b1")).status).toBe(400);
  expect(state.rpc.mock.calls.map(([name]) => name)).toEqual(["matrix_resolve_principal"]);
});

it("opens Drive's account route on its own flag and server URL, whatever the cloud's flag says", async () => {
  configured();
  vi.stubEnv("ATUM_MATRIX_CLOUD_ENABLED", "false");
  vi.stubEnv("ATUM_DRIVE_SERVER_URL", "https://drive.example/");
  const owner = { issuer: "https://mas.example/", subject: "subject", principal: "18400000-0000-4000-8000-0000000000a1" };
  const data: Record<string, unknown> = { matrix_resolve_principal: owner, drive_mapping_provision_begin: { state: "provisioning" } };
  state.rpc.mockImplementation(async (name: string) => name in data ? { data: data[name], error: null } : { data: null, error: { message: "unexpected" } });
  const post = () => handleMatrixDomain(new Request("https://api.example/api/matrix/v1/drive/account", { method: "POST",
    headers: { authorization: "Bearer test-only", "content-type": "application/json" }, body: "{}" }), "drive-account");
  vi.stubEnv("ATUM_MATRIX_DRIVE_ENABLED", "false");
  expect((await post()).status).toBe(503);
  expect(state.rpc.mock.calls.map(([name]) => name)).not.toContain("drive_mapping_provision_begin");
  state.rpc.mockClear();
  vi.stubEnv("ATUM_MATRIX_DRIVE_ENABLED", "true");
  const response = await post();
  expect(response.status).toBe(200);
  expect(await response.json()).toEqual({ state: "provisioning", serverUrl: "https://drive.example" });
  expect(state.rpc.mock.calls).toEqual([["matrix_resolve_principal", { p_issuer: owner.issuer, p_subject: owner.subject }],
    ["drive_mapping_provision_begin", { p_issuer: owner.issuer, p_subject: owner.subject }]]);
  state.rpc.mockClear();
  vi.stubEnv("ATUM_DRIVE_SERVER_URL", "");
  expect((await post()).status).toBe(503);
  expect(state.rpc.mock.calls.map(([name]) => name)).not.toContain("drive_mapping_provision_begin");
});

it("wires C1 company commands to the authenticated Matrix principal without personal wallet or starter side effects", async () => {
  configured(); vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "true");
  const owner = { issuer: "https://mas.example/", subject: "subject", principal: "16100000-0000-4000-8000-0000000000a1" };
  const companyId = "16100000-0000-4000-8000-0000000000b1";
  const projectId = "16100000-0000-4000-8000-0000000000c1";
  const body = {
    schemaVersion: 1,
    company: { id: companyId, displayName: "Atum", role: "admin", authorityGeneration: 1 },
    members: [{ principal: owner.principal, role: "admin", state: "active" }],
    projects: [{ id: projectId, displayName: "Launch", memberPrincipals: [owner.principal], collaboration: "not_provisioned" }],
  };
  state.rpc.mockImplementation(async (name: string) => {
    if (name === "matrix_resolve_principal") return { data: owner, error: null };
    if (name === "matrix_human_user_recorded") return { data: true, error: null };
    if (name === "company_workspace_command") return { data: body, error: null };
    return { data: null, error: { message: "unexpected" } };
  });
  const request = new Request(`https://api.example/api/matrix/v1/companies/${companyId}`, {
    method: "POST",
    headers: { authorization: "Bearer test-only", "content-type": "application/json", "x-atum-principal": "forged" },
    body: JSON.stringify({ requestId: "16100000-0000-4000-8000-0000000000d1", displayName: "Launch" }),
  });
  const rejectedHeader = await handleMatrixDomain(request, { kind: "company", action: "create-project", id: companyId });
  expect(rejectedHeader.status).toBe(403);
  expect(state.rpc.mock.calls.map(([name]) => name)).toEqual([]);

  state.rpc.mockClear();
  const accepted = await handleMatrixDomain(new Request(`https://api.example/api/matrix/v1/companies/${companyId}`, {
    method: "POST", headers: { authorization: "Bearer test-only", "content-type": "application/json" },
    body: JSON.stringify({ requestId: "16100000-0000-4000-8000-0000000000d1", displayName: "Launch" }),
  }), { kind: "company", action: "create-project", id: companyId });
  expect(accepted.status).toBe(200); expect(await accepted.json()).toEqual(body);
  expect(state.rpc.mock.calls).toEqual([
    ["matrix_resolve_principal", { p_issuer: owner.issuer, p_subject: owner.subject }],
    ["company_workspace_command", {
      p_actor: owner.principal, p_operation: "create-project", p_company: companyId,
      p_input: { requestId: "16100000-0000-4000-8000-0000000000d1", displayName: "Launch" },
    }],
  ]);
  expect(state.rpc.mock.calls.map(([name]) => name)).not.toContain("matrix_wallet");
  expect(state.rpc.mock.calls.map(([name]) => name)).not.toContain("matrix_starter_grant");
});

it("binds a server-derived allowance identity before company creation", async () => {
  configured(); vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "true");
  const owner = { issuer: "https://mas.example/", subject: "subject", principal: "36000000-0000-4000-8000-000000000001" };
  const companyId = "36000000-0000-4000-8000-000000000002";
  const fingerprint = `\\x${"ab".repeat(32)}`;
  const body = { schemaVersion: 1,
    company: { id: companyId, displayName: "Starter", role: "admin", authorityGeneration: 1 },
    members: [{ principal: owner.principal, role: "admin", state: "active" }], projects: [] };
  state.allowanceIdentity.mockResolvedValue({ kind: "email", fingerprint });
  state.rpc.mockImplementation(async (name: string) => {
    if (name === "matrix_resolve_principal") return { data: owner, error: null };
    if (name === "matrix_human_user_recorded") return { data: true, error: null };
    if (name === "matrix_allowance_identity_status") return { data: false, error: null };
    if (name === "matrix_allowance_identity_bind") return { data: { state: "bound", kind: "email" }, error: null };
    if (name === "company_workspace_command") return { data: body, error: null };
    return { data: null, error: { message: "unexpected" } };
  });
  const response = await handleMatrixDomain(new Request("https://api.example/api/matrix/v1/companies", {
    method: "POST", headers: { authorization: "Bearer test-only", "content-type": "application/json" },
    body: JSON.stringify({ requestId: "36000000-0000-4000-8000-000000000003", displayName: "Starter" }),
  }), { kind: "company", action: "create" });
  expect(response.status).toBe(200);
  expect(state.allowanceIdentity).toHaveBeenCalledWith({ issuer: owner.issuer, masUser: owner.subject });
  expect(state.rpc.mock.calls).toEqual([
    ["matrix_resolve_principal", { p_issuer: owner.issuer, p_subject: owner.subject }],
    ["matrix_allowance_identity_status", { p_owner: owner.principal }],
    ["matrix_allowance_identity_bind", { p_owner: owner.principal, p_identity_kind: "email", p_identity_key: fingerprint }],
    ["company_workspace_command", { p_actor: owner.principal, p_operation: "create", p_company: null,
      p_input: { requestId: "36000000-0000-4000-8000-000000000003", displayName: "Starter" } }],
  ]);
  expect(JSON.stringify(state.rpc.mock.calls)).not.toContain("Person@");
});

it("creates the company even when the starter-grant identity cannot be read", async () => {
  configured(); vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "true");
  const owner = { issuer: "https://mas.example/", subject: "subject", principal: "36000000-0000-4000-8000-000000000011" };
  const body = { schemaVersion: 1,
    company: { id: "36000000-0000-4000-8000-000000000012", displayName: "Starter", role: "admin", authorityGeneration: 1 },
    members: [{ principal: owner.principal, role: "admin", state: "active" }], projects: [] };
  state.allowanceIdentity.mockRejectedValue(new Error("allowance_identity_unavailable"));
  // postgrest-js builders are thenables with abortSignal(); the deferral record must use it.
  const abortSignal = vi.fn(async (_signal: AbortSignal) => ({ data: true, error: null }));
  state.rpc.mockImplementation((name: string) => {
    if (name === "matrix_allowance_identity_deferred") return { abortSignal };
    if (name === "matrix_resolve_principal") return Promise.resolve({ data: owner, error: null });
    if (name === "matrix_allowance_identity_status") return Promise.resolve({ data: false, error: null });
    if (name === "company_workspace_command") return Promise.resolve({ data: body, error: null });
    return Promise.resolve({ data: null, error: { message: "unexpected" } });
  });
  const response = await handleMatrixDomain(new Request("https://api.example/api/matrix/v1/companies", {
    method: "POST", headers: { authorization: "Bearer test-only", "content-type": "application/json" },
    body: JSON.stringify({ requestId: "36000000-0000-4000-8000-000000000013", displayName: "Starter" }),
  }), { kind: "company", action: "create" });
  expect(response.status).toBe(200);
  expect(state.rpc.mock.calls.map(call => call[0])).toEqual(["matrix_resolve_principal", "matrix_allowance_identity_status",
    "matrix_allowance_identity_deferred", "company_workspace_command"]);
  // The deferral is recorded with closed codes only (0390), and its own failure did not block creation.
  expect(state.rpc.mock.calls[2]).toEqual(["matrix_allowance_identity_deferred",
    { p_owner: owner.principal, p_reason: "mas_unavailable", p_detail: "none" }]);
  expect(abortSignal).toHaveBeenCalledTimes(1);
  expect(abortSignal.mock.calls[0]![0]).toBeInstanceOf(AbortSignal);
});

it("keeps company C1 native-only and feature-gated before any company command", async () => {
  configured();
  const owner = { issuer: "https://mas.example/", subject: "subject", principal: "16100000-0000-4000-8000-0000000000a1" };
  const companyId = "16100000-0000-4000-8000-0000000000b1";
  state.rpc.mockImplementation(async (name: string) => name === "matrix_resolve_principal"
    ? { data: owner, error: null } : { data: null, error: { message: "unexpected" } });
  const resource = { kind: "company" as const, action: "read" as const, id: companyId };
  const native = (headers: Record<string, string> = {}) => new Request(`https://api.example/api/matrix/v1/companies/${companyId}`, {
    headers: { authorization: "Bearer test-only", ...headers },
  });
  vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "false");
  expect((await handleMatrixDomain(native(), resource)).status).toBe(503);
  expect(state.rpc.mock.calls.map(([name]) => name)).toEqual(["matrix_resolve_principal"]);

  state.rpc.mockClear();
  vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "true");
  expect((await handleMatrixDomain(native({ origin: "https://web.atum.test" }), resource)).status).toBe(403);
  expect(state.rpc).not.toHaveBeenCalled();
  expect((await handleMatrixDomain(native({ cookie: "session=forged" }), resource)).status).toBe(403);
  expect(state.rpc.mock.calls.map(([name]) => name)).toEqual([]);

  state.rpc.mockClear();
  state.introspect.mockResolvedValueOnce({ active: true, client_id: "browser", token_type: "access_token", sub: "subject",
    scope: "openid", nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 60 });
  expect((await handleMatrixDomain(native(), resource)).status).toBe(401);
  expect(state.rpc).not.toHaveBeenCalled();
});

it("gates company Drive files on workspace, ready-channel and file switches before file authority", async () => {
  configured();
  const owner = { issuer: "https://mas.example/", subject: "subject", principal: "16100000-0000-4000-8000-0000000000a1" };
  const companyId = "16100000-0000-4000-8000-0000000000b1";
  const channelId = "16100000-0000-4000-8000-0000000000c1";
  const requestId = "16100000-0000-4000-8000-0000000000d1";
  const file = { v: 1, company_id: companyId, channel_id: channelId,
    file_id: "16100000-0000-4000-8000-0000000000e1", revision: 1, name: "brief.txt",
    content_type: "text/plain", size: 5, sha256: "a".repeat(64) };
  state.rpc.mockImplementation(async (name: string) => name === "matrix_resolve_principal"
    ? { data: owner, error: null }
    : name === "company_drive_file_reserve"
      ? { data: { schemaVersion: 1, state: "reserved", requestId, file,
        uploadGrant: { expiresAtMs: Date.now() + 60_000 } }, error: null }
      : { data: null, error: { message: "unexpected" } });
  const resource = { kind: "company" as const, action: "reserve-file" as const, id: companyId, channelId };
  const request = () => new Request(`https://api.example/api/matrix/v1/companies/${companyId}/channels/${channelId}/files`, {
    method: "POST", headers: { authorization: "Bearer test", "content-type": "application/json" },
    body: JSON.stringify({ requestId, name: "brief.txt", contentType: "text/plain", size: 5, sha256: "a".repeat(64) }),
  });
  vi.stubEnv("ATUM_DRIVE_SERVER_URL", "https://drive.example/");
  for (const [workspace, rooms, files] of [["false", "true", "true"], ["true", "false", "true"], ["true", "true", "false"]]) {
    vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", workspace);
    vi.stubEnv("ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED", rooms);
    vi.stubEnv("ATUM_MATRIX_COMPANY_DRIVE_FILES_ENABLED", files);
    expect((await handleMatrixDomain(request(), resource)).status).toBe(503);
    expect(state.rpc.mock.calls.map(([name]) => name)).toEqual(["matrix_resolve_principal"]);
    state.rpc.mockClear();
  }
  vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED", "true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_DRIVE_FILES_ENABLED", "true");
  const response = await handleMatrixDomain(request(), resource);
  expect(response.status).toBe(200);
  const body = await response.json();
  expect(body).toMatchObject({ schemaVersion: 1, state: "reserved", requestId, file, serverUrl: "https://drive.example" });
  expect(body.uploadGrant.token).toMatch(/^[A-Za-z0-9_-]{43}$/);
  expect(state.rpc.mock.calls.map(([name]) => name)).toEqual(["matrix_resolve_principal", "company_drive_file_reserve"]);
});

it("wires company funding behind its independent gate and authenticates only the human actor", async () => {
  configured(); vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_FUNDING_ENABLED", "false");
  const owner = { issuer: "https://mas.example/", subject: "subject", principal: "16700000-0000-4000-8000-000000000001" };
  const companyId = "16700000-0000-4000-8000-000000000002";
  const body = { schemaVersion: 1, companyId, unit: "micro_proton", checkoutOpen: false,
    balances: { paid: 0, earned: 0, promo: 0, held: 0, available: 0 }, funding: { enabled: false, taskLimit: null, revision: 0 } };
  state.rpc.mockImplementation(async (name: string) => ({ data: name === "matrix_resolve_principal" ? owner : body, error: null }));
  const resource = { kind: "company" as const, action: "wallet" as const, id: companyId };
  const read = () => new Request(`https://api.example/api/matrix/v1/companies/${companyId}/wallet`, { headers: { authorization: "Bearer test" } });
  expect((await handleMatrixDomain(read(), resource)).status).toBe(503);
  expect(state.rpc.mock.calls.map(([name]) => name)).toEqual(["matrix_resolve_principal"]);
  state.rpc.mockClear();
  vi.stubEnv("ATUM_MATRIX_COMPANY_FUNDING_ENABLED", "true");
  const response = await handleMatrixDomain(read(), resource);
  expect(response.status).toBe(200);
  expect(await response.json()).toEqual(body);
  expect(state.rpc.mock.calls).toEqual([
    ["matrix_resolve_principal", { p_issuer: owner.issuer, p_subject: owner.subject }],
    ["company_wallet", { p_actor: owner.principal, p_company: companyId }],
  ]);
});

it("lights up company wallet v2 only when the existing personal PayOS checkout is ready", async () => {
  configured();
  vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_FUNDING_ENABLED", "true");
  vi.stubEnv("ATUM_MATRIX_CHECKOUT_ORIGIN", "https://checkout.atum.test");
  const owner = { issuer: "https://mas.example/", subject: "subject", principal: "16900000-0000-4000-8000-000000000001" };
  const companyId = "16900000-0000-4000-8000-000000000002";
  const walletV2 = { schemaVersion: 2, companyId, unit: "micro_proton", checkoutOpen: true, canTopUp: true,
    balances: { paid: 0, earned: 0, promo: 0, held: 0, available: 0 }, aiEnabled: true, policyRevision: 1 };
  state.rpc.mockImplementation(async (name: string) => ({ data: name === "matrix_resolve_principal" ? owner
    : name === "company_wallet_v2" ? walletV2 : null, error: null }));
  const resource = { kind: "company" as const, action: "wallet-v2" as const, id: companyId };
  const read = () => new Request(`https://api.example/api/matrix/v1/companies/${companyId}/wallet`, {
    headers: { authorization: "Bearer test", "X-Atum-Company-Funding": "2" },
  });

  const unavailable = await handleMatrixDomain(read(), resource);
  expect(unavailable.status).toBe(200);
  expect(await unavailable.json()).toMatchObject({ checkoutOpen: false, canTopUp: false });

  vi.stubEnv("PAYOS_CLIENT_ID", "fixture-client");
  vi.stubEnv("PAYOS_API_KEY", "fixture-api-key");
  vi.stubEnv("PAYOS_CHECKSUM_KEY", "fixture-checksum-key");
  const ready = await handleMatrixDomain(read(), resource);
  expect(ready.status).toBe(200);
  expect(await ready.json()).toMatchObject({ checkoutOpen: true, canTopUp: true });
  expect(state.rpc.mock.calls.filter(([name]) => name === "company_wallet_v2")).toHaveLength(2);
});

it("keeps singleton channel-manager custody independently gated and controller-only beside personal cloud", async () => {
  configured();
  const serviceRequest=()=>new Request("https://api.example/api/matrix/v1/cloud/controller/company-channel-rooms/assignment", {
    headers:{authorization:`Bearer ${roomToken}`,"x-atum-controller":roomController} });
  for(const [workspace,channelRooms] of [["false","true"],["true","false"]]) {
    vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED",workspace);
    vi.stubEnv("ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED",channelRooms);
    expect((await handleMatrixCloudController(serviceRequest(),["company-channel-rooms","assignment"])).status).toBe(503);
    expect(state.rpc).not.toHaveBeenCalled();
  }
  vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED","true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED","true");
  vi.stubEnv("ATUM_MATRIX_CLOUD_ENABLED","false");
  state.rpc.mockResolvedValue({data:roomAssignment(),error:null});
  state.userMatrixId.mockResolvedValue("@manager:example");
  const response=await handleMatrixCloudController(serviceRequest(),["company-channel-rooms","assignment"]);
  expect(response.status).toBe(200);
  expect(await response.json()).toEqual({...roomAssignment().manager,roomPlanVersions:["1","1.1","1.2","1.3","1.4","1.5"]});
  expect(state.rpc.mock.calls).toEqual([["company_channel_manager_assignment",{p_controller:roomController,p_credential_digest:expect.any(String)}]]);
  expect(state.introspect).not.toHaveBeenCalled();
});

it("serves legacy company capabilities without loading Company Work routes or the signer", async () => {
  configured();
  vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "true");
  vi.stubEnv("ATUM_COMPANY_WORK_ENABLED", "true");
  const owner = { issuer: "https://mas.example/", subject: "subject", principal: roomMember };
  state.rpc.mockResolvedValueOnce({ data: owner, error: null });
  const response = await handleMatrixDomain(new Request("https://api.example/api/matrix/v1/company-capabilities", {
    headers: { authorization: "Bearer test-only" },
  }), { kind: "company", action: "company-capabilities" });
  expect(response.status).toBe(200);
  expect(state.rpc.mock.calls.map(([name]) => name)).toEqual(["matrix_resolve_principal"]);
  expect([...companyWorkLoads]).toEqual([]);
});

it.each([
  ["42883", "function atum.company_work_admitted(text, text, text, uuid, text) does not exist", true],
  ["PGRST202", "missing RPC in schema cache", true],
  ["42883", "function atum_private.roster_audience(uuid) does not exist", false],
  ["42501", "permission denied for function company_work_admitted", false],
] as const)("redacts %s and retries only a missing Company Work wrapper (%s)", async (code, message, retry) => {
  configured();
  vi.stubEnv("ATUM_COMPANY_WORK_ENABLED", "true");
  state.rpc.mockImplementation(async name => {
    if (name === "company_work_admitted") return { data: null, error: { code, message, details: "private" } };
    if (name === "matrix_resolve_principal") return { data: { principal: roomMember }, error: null };
    if (name === "roster_policy_effective") return { data: { audience: "internal" }, error: null };
    if (name === "check_rate_limit") return { data: [{ allowed: false, retry_after_seconds: 17 }], error: null };
    throw new Error("unexpected RPC");
  });
  const { handleMatrixCompanyWork } = await import("../matrix-domain-server");
  const response = await handleMatrixCompanyWork(new Request(`https://api.example/api/matrix/v1/companies/${roomCompany}/work`, {
    headers: { authorization: "Bearer test-only", "x-atum-company-work-contract": "1" },
  }), { kind: "summary", companyId: roomCompany });
  expect(response.status).toBe(retry ? 429 : 503);
  expect(await response.json()).toEqual({ error: retry ? "rate_limited" : "unavailable" });
  expect(response.headers.get("retry-after")).toBe(retry ? "17" : null);
  expect(state.rpc.mock.calls.map(([name]) => name)).toEqual(retry
    ? ["company_work_admitted", "matrix_resolve_principal", "roster_policy_effective", "check_rate_limit"]
    : ["company_work_admitted"]);
});

it("advertises Team Space 1.5 only with both conversation flags; channel room plans 1.2-1.4 never wait on them", async () => {
  configured();
  vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED","true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED","true");
  const owner={issuer:"https://mas.example/",subject:"subject",
    principal:"17100000-0000-4000-8000-000000000030"};
  state.rpc.mockImplementation(async (name:string)=>name==="matrix_resolve_principal"
    ? {data:owner,error:null}:name==="company_channel_manager_assignment"
      ? {data:roomAssignment(),error:null}:{data:null,error:{message:"unexpected"}});
  state.userMatrixId.mockResolvedValue("@manager:example");
  const capabilityRequest=()=>new Request("https://api.example/api/matrix/v1/company-capabilities",{
    headers:{authorization:"Bearer test-only"}});
  const assignmentRequest=()=>new Request("https://api.example/api/matrix/v1/cloud/controller/company-channel-rooms/assignment",{
    headers:{authorization:`Bearer ${roomToken}`,"x-atum-controller":roomController}});
  const resource={kind:"company" as const,action:"company-capabilities" as const};

  for(const [enabled,classifier] of [["false","false"],["true","false"],["false","true"]]) {
    vi.stubEnv("ATUM_MATRIX_COMPANY_CONVERSATIONS_ENABLED",enabled);
    vi.stubEnv("ATUM_MATRIX_COMPANY_CONVERSATION_CLASSIFIER_READY",classifier);
    const capabilities=await handleMatrixDomain(capabilityRequest(),resource);
    expect(capabilities.status).toBe(200);
    const body=await capabilities.json();
    expect(body.supportedWireVersions).toEqual(["1","1.1","1.2","1.3","1.4"]);
    expect(body.features.companyConversations).toBe(false);
    expect(body.activation.companyConversations).toBe("inactive");
    const assignmentResponse=await handleMatrixCloudController(assignmentRequest(),["company-channel-rooms","assignment"]);
    expect((await assignmentResponse.json()).roomPlanVersions).toEqual(["1","1.1","1.2","1.3","1.4","1.5"]);
  }

  vi.stubEnv("ATUM_MATRIX_COMPANY_CONVERSATIONS_ENABLED","true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_CONVERSATION_CLASSIFIER_READY","true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED","false");
  const unavailableCapabilities=await handleMatrixDomain(capabilityRequest(),resource);
  expect((await unavailableCapabilities.json()).supportedWireVersions).toEqual(["1","1.1","1.2","1.3","1.4"]);
  vi.stubEnv("ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED","true");
  const capabilities=await handleMatrixDomain(capabilityRequest(),resource);
  const body=await capabilities.json();
  expect(body.supportedWireVersions).toEqual(["1","1.1","1.2","1.3","1.4","1.5"]);
  expect(body.features.companyConversations).toBe(true);
  expect(body.activation.companyConversations).toBe("active");
  const assignmentResponse=await handleMatrixCloudController(assignmentRequest(),["company-channel-rooms","assignment"]);
  expect((await assignmentResponse.json()).roomPlanVersions).toEqual(["1","1.1","1.2","1.3","1.4","1.5"]);
});

it("composes the project reader through its separate controller identity and three default-off gates", async () => {
  configured();
  const readerExecutor="17100000-0000-4000-8000-000000000021";
  const readerPrincipal="17100000-0000-4000-8000-000000000022";
  const project="17100000-0000-4000-8000-000000000023";
  const source="17100000-0000-4000-8000-000000000024";
  const assignment={schemaVersion:2,executorId:readerExecutor,readerPrincipal,
    readerUserId:"@project-reader:example",deviceId:"ATUM_PROJECT_READER_DEVICE",assignmentEpoch:1,
    storeGeneration:1,custodyGeneration:1,sessionState:"active",trustState:"active",
    role:"shared_project_source_reader",capabilityProfile:"team_space_project_sources_only"};
  const raw={schemaVersion:2,readers:[{companyId:roomCompany,projectId:project,authorityGeneration:4,
    sourceGeneration:1,assignment,sources:[{sourceId:source,kind:"channel",channelId:roomChannel,
      roomState:"ready",membershipState:"ready",roomId:"!project:example"}],_issuer:"https://mas.example/",
    _masUser:"PROJECTREADER",_sessionId:"PROJECTREADERSESSION"}],nextCursor:null};
  const serviceRequest=()=>new Request("https://api.example/api/matrix/v1/cloud/controller/company-project-readers/work",{
    headers:{authorization:`Bearer ${roomToken}`,"x-atum-controller":roomController}});
  for(const flags of [["false","true","true"],["true","false","true"],["true","true","false"]]) {
    vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED",flags[0]);
    vi.stubEnv("ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED",flags[1]);
    vi.stubEnv("ATUM_MATRIX_COMPANY_PROJECT_READER_ENABLED",flags[2]);
    expect((await handleMatrixCloudController(serviceRequest(),["company-project-readers","work"])).status).toBe(503);
    expect(state.rpc).not.toHaveBeenCalled();vi.clearAllMocks();
  }
  vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED","true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED","true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_PROJECT_READER_ENABLED","true");
  vi.stubEnv("ATUM_MATRIX_CLOUD_ENABLED","false");
  state.rpc.mockResolvedValue({data:raw,error:null});state.userMatrixId.mockResolvedValue("@project-reader:example");
  const response=await handleMatrixCloudController(serviceRequest(),["company-project-readers","work"]);
  expect(response.status).toBe(200);const text=await response.text();
  expect(JSON.parse(text)).toEqual({schemaVersion:2,items:[{companyId:roomCompany,projectId:project,
    authorityGeneration:4,sourceGeneration:1,assignment,sources:[{sourceId:source,kind:"channel",
      channelId:roomChannel,roomState:"ready",membershipState:"ready",roomId:"!project:example"}]}],nextCursor:null});
  expect(text).not.toMatch(/PROJECTREADER|_issuer|_sessionId/);
  expect(state.rpc.mock.calls).toEqual([["company_project_reader_work",{p_controller:roomController,
    p_credential_digest:expect.any(String),p_after_company:null,p_after_project:null}]]);
  expect(state.introspect).not.toHaveBeenCalled();
});

it("records a person's own Matrix ID through the composed MAS reader when they use the directory (0177)", async () => {
  configured();
  const owner = { issuer: "https://mas.example/", subject: "subject", principal: "17700000-0000-4000-8000-0000000000e1" };
  const found = { handle: "lan", state: "assigned", principal: "17700000-0000-4000-8000-0000000000e2", kind: "human",
    generation: 1, matrixUser: "@user-0123456789abcdef0123456789abcdef:example" };
  const data: Record<string, unknown> = { matrix_resolve_principal: owner, matrix_human_user_recorded: false,
    matrix_human_user_record: { matrixUser: "@ann:example", replayed: false }, alias_directory_lookup: found };
  state.rpc.mockImplementation(async (name: string) => name in data ? { data: data[name], error: null } : { data: null, error: { message: "unexpected" } });
  state.userMatrixId.mockResolvedValue("@ann:example");
  const result = await handleMatrixDomain(new Request("https://api.example/api/matrix/v1/aliases/lookup?handle=lan",
    { headers: { authorization: "Bearer test-only" } }), { kind: "alias", action: "lookup" });
  expect(result.status).toBe(200);
  expect(await result.json()).toEqual(found);
  expect(state.userMatrixId.mock.calls).toEqual([[{ issuer: owner.issuer, masUser: owner.subject }]]);
  expect(state.rpc.mock.calls).toEqual(expect.arrayContaining([
    ["matrix_human_user_recorded", { p_owner: owner.principal }],
    ["matrix_human_user_record", { p_owner: owner.principal, p_issuer: owner.issuer, p_mas_user: owner.subject, p_matrix_user: "@ann:example" }],
    ["alias_directory_lookup", { p_owner: owner.principal, p_handle: "lan" }],
  ]));
  expect(state.rpc.mock.calls).toHaveLength(4);
});

it("answers a spent directory budget (SQL PT429 from an alias RPC) as 429 with the database's Retry-After (G4-14)", async () => {
  configured();
  const owner = { issuer: "https://mas.example/", subject: "subject", principal: "17700000-0000-4000-8000-0000000000e1" };
  state.rpc.mockImplementation(async (name: string) => name === "matrix_resolve_principal" ? { data: owner, error: null }
    : name === "matrix_human_user_recorded" ? { data: true, error: null }
    : name === "alias_directory_lookup" || name === "alias_directory_check"
      ? { data: null, error: { code: "PT429", message: "alias_rate_limited", details: "540" } }
      : { data: null, error: { message: "unexpected" } });
  for (const [path, action] of [["lookup?handle=lan", "lookup"], ["check?handle=lan", "check"]] as const) {
    const result = await handleMatrixDomain(new Request(`https://api.example/api/matrix/v1/aliases/${path}`,
      { headers: { authorization: "Bearer test-only" } }), { kind: "alias", action });
    expect(result.status).toBe(429);
    expect(result.headers.get("retry-after")).toBe("540");
    expect(await result.json()).toEqual({ error: "matrix_429" });
  }
  expect(state.rpc).toHaveBeenCalledWith("alias_directory_lookup", { p_owner: owner.principal, p_handle: "lan" });
  expect(state.rpc).toHaveBeenCalledWith("alias_directory_check", { p_owner: owner.principal, p_handle: "lan", p_kind: "human" });
});

it("opens the cloud for every owner once ATUM_MATRIX_CLOUD_ENABLED is on, whatever ATUM_MATRIX_CLOUD_OWNERS says (cloud at sign-up)", async () => {
  configured();
  const owner = "17400000-0000-4000-8000-000000000001", executor = "17400000-0000-4000-8000-000000000002";
  const binding = { issuer: "https://mas.example/", ownerPrincipal: owner, agentPrincipal: "17400000-0000-4000-8000-000000000003",
    masUser: "AGENT", ownerMasUser: "HUMAN", userId: "@agent:example", deviceId: "DEVICE" };
  state.rpc.mockImplementation(async (name: string) => ({ data: name === "cloud_controller_mas_binding" ? binding
    : name === "cloud_controller_agent" ? { generation: 0, manifestKey: null, manifestSha256: null, committedAt: null } : null, error: null }));
  const agentRequest = () => new Request("https://api.example/api/matrix/v1/cloud/controller/agent", { method: "POST",
    headers: { authorization: `Bearer ${roomToken}`, "x-atum-controller": roomController, "content-type": "application/json" },
    body: JSON.stringify({ executorId: executor, operation: "home" }) });
  vi.stubEnv("ATUM_MATRIX_CLOUD_ENABLED", "true");
  for (const owners of [undefined, "", "not-a-uuid", "17400000-0000-4000-8000-0000000000ff", owner]) {
    if (owners === undefined) vi.stubEnv("ATUM_MATRIX_CLOUD_OWNERS", undefined as unknown as string); else vi.stubEnv("ATUM_MATRIX_CLOUD_OWNERS", owners);
    const open = await handleMatrixCloudController(agentRequest(), ["agent"]);
    expect(open.status).toBe(200);
    expect(await open.json()).toEqual({ generation: 0, manifestKey: null, manifestSha256: null, committedAt: null });
    expect(state.rpc.mock.calls.map(([name]) => name)).toContain("cloud_controller_agent");
    state.rpc.mockClear();
  }
  // Reader gating now follows the cloud switch too; the route still requires its own live authorization.
  const readerBinding = { ...binding, kind: "owner_reader", agentPrincipal: null };
  state.rpc.mockImplementation(async (name: string) => ({ data: name === "cloud_controller_mas_binding" ? readerBinding
    : name === "cloud_owner_reader_authorization" ? { executorId: executor, deviceId: binding.deviceId, readAllowed: true, validUntil: Date.now() + 1000 } : null, error: null }));
  vi.stubEnv("ATUM_MATRIX_CLOUD_OWNERS", "17400000-0000-4000-8000-0000000000ff");
  const readerRequest = () => new Request("https://api.example/api/matrix/v1/cloud/controller/executors/" + executor + "/reader",
    { headers: { authorization: `Bearer ${roomToken}`, "x-atum-controller": roomController } });
  const unlisted = await handleMatrixCloudController(readerRequest(), ["executors", executor, "reader"]);
  expect(unlisted.status).toBe(200);
  expect(state.rpc.mock.calls.map(([name]) => name)).toContain("cloud_owner_reader_authorization");
  expect(await unlisted.json()).toMatchObject({ executorId: executor, readAllowed: true });
  // The owner's native S1 routes are open for any owner while the cloud is enabled, and closed when it is not.
  state.rpc.mockReset();
  state.rpc.mockImplementation(async (name: string) => ({ data: name === "matrix_resolve_principal"
    ? { issuer: "https://mas.example/", subject: "subject", principal: "17400000-0000-4000-8000-0000000000aa" }
    : name === "device_services_list" ? { deviceServices: [] } : null, error: null }));
  const deviceServices = () => handleMatrixDomain(new Request("https://api.example/api/matrix/v1/device-services",
    { headers: { authorization: "Bearer test-only" } }), "device-services");
  expect((await deviceServices()).status).toBe(200);
  expect(state.rpc.mock.calls.map(([name]) => name)).toContain("device_services_list");
  state.rpc.mockClear();
  vi.stubEnv("ATUM_MATRIX_CLOUD_ENABLED", "false");
  expect((await deviceServices()).status).toBe(503);
  expect(state.rpc.mock.calls.map(([name]) => name)).toEqual(["matrix_resolve_principal"]);
});

const aiController = "18100000-0000-4000-8000-000000000001";
const aiCompany = "18100000-0000-4000-8000-000000000002";
const aiChannel = "18100000-0000-4000-8000-000000000003";
const aiAgent = "18100000-0000-4000-8000-000000000004";
const aiExecutor = "18100000-0000-4000-8000-000000000005";
const aiHome = "18100000-0000-4000-8000-000000000006";
const aiTask = "18100000-0000-4000-8000-000000000007";
const aiInvocation = "18100000-0000-4000-8000-000000000008";
const aiOutbox = "18100000-0000-4000-8000-000000000009";
const aiReservation = "18100000-0000-4000-8000-000000000010";
const aiAdmission = "18100000-0000-4000-8000-000000000011";
const aiRequester = "18100000-0000-4000-8000-000000000012";
const aiBearer = "a".repeat(43);
const aiLeaseToken = "l".repeat(64);
const aiDigest = "c".repeat(64);
const aiAgentUser = "@company-cos:example";
const aiRequesterUser = "@requester:example";
const aiRoom = "!company:example";
const aiBinding = () => ({ schemaVersion: 1, owner: { kind: "company", companyId: aiCompany },
  agentPrincipal: aiAgent, agentUserId: aiAgentUser, executorId: aiExecutor, deviceId: "ATUM_COMPANY_AI_DEVICE",
  assignmentEpoch: 1, assignmentState: "active", homeId: aiHome, homeEpoch: 1, executorTerm: 1,
  storeGeneration: 1, custodyGeneration: 0, sessionState: "active", trustState: "active",
  capabilityProfile: "company_cited_answer" });
const aiPlan = () => ({ schemaVersion: 1, companyId: aiCompany, channelId: aiChannel, roomId: aiRoom,
  companyGeneration: 8, channelGeneration: 4, managerAssignmentEpoch: 7, combinedScopeDigest: aiDigest,
  desiredServiceUsers: [], excludedServiceUsers: [], needsReconcile: false });
const aiObserved = () => ({ schemaVersion: 1, companyId: aiCompany, channelId: aiChannel, roomId: aiRoom,
  managerAssignmentEpoch: 7, combinedScopeDigest: aiDigest,
  serviceUsers: [{ kind: "company_cos", principal: aiAgent, userId: aiAgentUser, membership: "join",
    joinEventId: "$join:example" }] });
const aiContext = () => ({ schemaVersion: 1, scope: { companyId: aiCompany, channelId: aiChannel,
  threadRootEventId: "$root:example", historyScope: "channel_shared_history", scopeDigest: aiDigest,
  authorityGeneration: 8, channelGeneration: 4, sourceGeneration: 2, requesterMembershipEpoch: 3,
  channelAdmissionGeneration: 5, correctionRevision: 0 },
  evidence: [], coverage: { state: "live", asOf: "2026-10-27T01:00:00Z", gaps: [] },
  validUntil: "2026-10-27T01:05:00Z" });
const aiReservationValue = () => ({ schemaVersion: 2, reservationId: aiReservation, companyId: aiCompany,
  payer: { kind: "company", companyId: aiCompany }, policyRevision: 1, ceilingMicroProtons: 10317213000,
  modelCeilingMicroProtons: 10317213000, computeSeconds: 120, state: "reserved", chargedMicroProtons: null,
  scopeKind: "company_channel", requesterPrincipal: aiRequester, requesterMembershipEpoch: 3,
  channelId: aiChannel, channelAdmissionGeneration: 5, taskId: aiTask, agentPrincipal: aiAgent,
  authorityGeneration: 8, channelGeneration: 4, sourceGeneration: 2, publicationScopeDigest: aiDigest,
  cloudAdmissionReservationId: aiAdmission });

function companyAIRpc(name: string, args: Record<string, unknown>) {
  if (name === "company_owner_dm_onboarding_controller" && args.p_operation === "claim")
    return { schemaVersion: 1, items: [] };
  if (name === "company_ai_assignment_work")
    return { schemaVersion: 1, items: [], nextCursor: null, _identityWork: [] };
  if (name === "company_ai_membership_work")
    return { schemaVersion: 1, items: [aiPlan()], nextCursor: null };
  if (name === "company_ai_membership_plan") return aiPlan();
  if (name === "company_ai_channel_members") return aiObserved();
  if (name === "company_ai_membership_reconciled")
    return { schemaVersion: 1, recorded: true, companyId: aiCompany, channelId: aiChannel, combinedScopeDigest: aiDigest };
  if (name === "company_ai_controller") {
    if (args.p_resource === "plan")
      return { binding: aiBinding(), _issuer: "https://mas.example/", _masUser: "COS", _sessionId: null };
    if (args.p_resource === "lease")
      return { schemaVersion: 1, state: "free", assignmentEpoch: 1, homeEpoch: 1 };
    if (args.p_resource === "custody")
      return { schemaVersion: 1, state: "empty", executorId: aiExecutor, assignmentEpoch: 1, homeEpoch: 1,
        storeGeneration: 1, custodyGeneration: 0, sealedCiphertext: null };
    if (args.p_resource === "session_begin")
      return { binding: aiBinding(), _issuer: "https://mas.example/", _masUser: "COS", _sessionId: null,
        operationId: aiHome, action: "create", providerAllowed: true };
    if (args.p_resource === "session_commit") return { schemaVersion: 1, committed: true };
    throw new Error(`unexpected company_ai_controller resource ${String(args.p_resource)}`);
  }
  if (name === "company_ai_agent") return { schemaVersion: 1, item: null, stale: [] };
  if (name === "company_agent_presentation_cleanup") return { schemaVersion: 1, allowed: true };
  if (name === "company_ai_invocation")
    return { schemaVersion: 1, state: "claimed", taskId: aiTask, invocationId: aiInvocation,
      expiresAtMs: Date.now() + 60_000 };
  if (name === "company_ai_context") return aiContext();
  if (name === "company_ai_channel_roster_v1") return {schemaVersion: 1, companyId: aiCompany, channelId: aiChannel, members: []};
  if (name === "company_ai_channel_roster_v2") return {schemaVersion: 2, companyId: aiCompany, channelId: aiChannel, members: []};
  if (name === "company_ai_proactive") return { profile: "atum.company-ai/1.1", decision: "defer",
    reason: "not_due", retryAtMs: Date.now() + 60_000 };
  if (name === "company_ai_intake") return { schemaVersion: 1, state: "ignored" };
  if (name === "company_ai_verified_facts") return { schemaVersion: 1, companyId: aiCompany, channelId: aiChannel,
    roomId: aiRoom, senderPrincipal: aiRequester, senderMemberRef: "R".repeat(43),
    senderUserId: aiRequesterUser, agentPrincipal: aiAgent, agentUserId: aiAgentUser,
    requesterMembershipEpoch: 3, channelAdmissionGeneration: 5, authorityGeneration: 8, channelGeneration: 4 };
  if (name === "company_board_verified_room") return { schemaVersion: 1, companyId: aiCompany, channelId: aiChannel,
    roomId: aiRoom, agentPrincipal: aiAgent, agentUserId: aiAgentUser, authorityGeneration: 8,
    channelGeneration: 4, observedStreamPosition: 40, factsStreamPosition: 40, scopeDigest: aiDigest };
  if (name === "company_board_verified_facts") return { schemaVersion: 1, companyId: aiCompany, channelId: aiChannel,
    roomId: aiRoom, memberPrincipal: aiRequester, memberRef: "R".repeat(43), senderUserId: aiRequesterUser,
    agentPrincipal: aiAgent, agentUserId: aiAgentUser, senderRole: "member", admissionGeneration: 5,
    authorityGeneration: 8, channelGeneration: 4, observedStreamPosition: 40, factsStreamPosition: 40,
    scopeDigest: aiDigest, cardAssignee: false };
  if (name === "company_board_evidence") return { schemaVersion: 1, state: "ignored", card: null };
  if (name === "company_ai_publish_check")
    return { schemaVersion: 1, verdict: "publish", taskId: aiTask, outboxId: aiOutbox, roomId: aiRoom,
      threadRootEventId: "$root:example", triggerEventId: "$mention:example", transactionId: aiHome };
  if (name === "company_funding_reserve_v2" || name === "company_funding_check_v2") return aiReservationValue();
  if (name === "company_funding_settle_v2")
    return { schemaVersion: 2, reservationId: aiReservation, state: "closed",
      chargedMicroProtons: 3000000000, releasedMicroProtons: 7317213000 };
  throw new Error(`unexpected Company AI RPC ${name}`);
}
function aiRequest(pathname: string, method: string, body?: unknown, headers: Record<string, string> = {}) {
  return new Request(`https://api.example/api/matrix/v1/cloud/controller/${pathname}`, { method,
    headers: { authorization: `Bearer ${aiBearer}`, "x-atum-controller": aiController,
      ...(body === undefined ? {} : { "content-type": "application/json" }), ...headers },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }) });
}
function aiConfigured() {
  configured();
  vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_AI_ENABLED", "true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_BOARD_ENABLED", "true");
  vi.stubEnv("ATUM_MATRIX_COMPANY_FUNDING_ENABLED", "true");
  state.userStatus.mockResolvedValue("active");
  state.userMatrixId.mockResolvedValue(aiAgentUser);
  state.session.mockResolvedValue({ data: { id: "COSAISESSION", attributes: {
    access_token: "t".repeat(40), expires_at: new Date(Date.now() + 60_000).toISOString() } } });
  state.rpc.mockImplementation(async (name: string, args: Record<string, unknown>) =>
    ({ data: companyAIRpc(name, args), error: null }));
  state.synapseRoomState.mockResolvedValue({ state: [
    { type: "m.room.create", state_key: "", sender: "@manager:example", content: {
      type: "io.atum.company_channel.v1", room_version: "11",
      "io.atum.company_channel": { companyId: aiCompany, channelId: aiChannel } } },
    { type: "m.room.history_visibility", state_key: "", sender: "@manager:example",
      content: { history_visibility: "shared" } },
    { type: "m.room.member", state_key: aiRequesterUser, sender: aiRequesterUser,
      content: { membership: "join" } },
    { type: "m.room.member", state_key: aiAgentUser, sender: aiAgentUser, content: { membership: "join" } },
  ] });
  state.synapseRoomEvent.mockResolvedValue({ start: "t50-1", end: "t60-2", state: [
    { type: "m.room.create", state_key: "", sender: "@manager:example", content: {
      type: "io.atum.company_channel.v1", room_version: "11",
      "io.atum.company_channel": { companyId: aiCompany, channelId: aiChannel } } },
    { type: "m.room.history_visibility", state_key: "", sender: "@manager:example",
      content: { history_visibility: "shared" } },
    { type: "m.room.member", state_key: aiRequesterUser, sender: aiRequesterUser,
      content: { membership: "join" } },
    { type: "m.room.member", state_key: aiAgentUser, sender: aiAgentUser, content: { membership: "join" } },
  ], event: {
    event_id: "$mention:example", room_id: aiRoom, sender: aiRequesterUser, type: "m.room.message",
    origin_server_ts: 1761600000000, content: { msgtype: "m.text", body: "Ship the launch",
      "m.mentions": { user_ids: [aiAgentUser] } } } });
}

it("mounts every Company AI controller path the app's client calls", async () => {
  aiConfigured();
  const membership = { schemaVersion: 1, operation: "reconciled", companyId: aiCompany, channelId: aiChannel,
    roomId: aiRoom, managerAssignmentEpoch: 7, combinedScopeDigest: aiDigest, policyWitness: "b".repeat(64),
    observedServiceUsers: aiObserved().serviceUsers };
  const calls: Array<[string, readonly string[], string, unknown, number]> = [
    ["company-ai/work", ["company-ai", "work"], "GET", undefined, 200],
    ["company-ai/membership-work", ["company-ai", "membership-work"], "GET", undefined, 200],
    [`company-ai/channel-members?companyId=${aiCompany}&channelId=${aiChannel}`,
      ["company-ai", "channel-members"], "GET", undefined, 200],
    ["company-ai/membership", ["company-ai", "membership"], "POST", membership, 200],
    ["company-ai/intake", ["company-ai", "intake"], "POST", { schemaVersion: 1, requestId: aiHome,
      executorId: aiExecutor, roomId: aiRoom, eventId: "$mention:example" }, 200],
    ["company-ai/executors/" + aiExecutor + "/lease", ["company-ai", "executors", aiExecutor, "lease"], "POST",
      { schemaVersion: 1, operation: "acquire", assignmentEpoch: 1, homeEpoch: 1, holderId: aiHome }, 200],
    ["company-ai/executors/" + aiExecutor + "/session", ["company-ai", "executors", aiExecutor, "session"], "POST",
      { schemaVersion: 1, operation: "create", assignmentEpoch: 1, homeEpoch: 1, holderId: aiHome,
        leaseToken: aiLeaseToken, storeGeneration: 1 }, 200],
    ["company-ai/executors/" + aiExecutor + "/custody", ["company-ai", "executors", aiExecutor, "custody"], "POST",
      { schemaVersion: 1, operation: "get", assignmentEpoch: 1, homeEpoch: 1, holderId: aiHome,
        leaseToken: aiLeaseToken, storeGeneration: 1 }, 200],
    ["company-ai/executors/" + aiExecutor + "/presentation-cleanup",
      ["company-ai", "executors", aiExecutor, "presentation-cleanup"], "POST",
      { schemaVersion: 1, companyId: aiCompany, agentPrincipal: aiAgent, audience: {kind: "channel", channelId: aiChannel},
        roomId: aiRoom, threadRootEventId: "$root", triggerEventId: "$mention:example", taskId: aiTask,
        invocationId: aiTask, disclosureEpoch: 1, leaseToken: "l".repeat(43), leaseGeneration: 1 }, 200],
    ["company-ai/executors/" + aiExecutor + "/agent", ["company-ai", "executors", aiExecutor, "agent"], "POST",
      { schemaVersion: 1, operation: "take", leaseToken: aiLeaseToken }, 200],
    ["company-ai/executors/" + aiExecutor + "/invocations",
      ["company-ai", "executors", aiExecutor, "invocations"], "POST",
      { schemaVersion: 1, operation: "claim", taskId: aiTask, leaseToken: aiLeaseToken }, 200],
    ["company-ai/executors/" + aiExecutor + "/channel-roster", ["company-ai", "executors", aiExecutor, "channel-roster"], "POST",
      { schemaVersion: 1, taskId: aiTask, leaseToken: "l".repeat(64) }, 200],
    ["company-ai/executors/" + aiExecutor + "/channel-roster-v2", ["company-ai", "executors", aiExecutor, "channel-roster-v2"], "POST",
      { schemaVersion: 1, taskId: aiTask, leaseToken: "l".repeat(64) }, 404],
    ["company-ai/executors/" + aiExecutor + "/context", ["company-ai", "executors", aiExecutor, "context"], "POST",
      { schemaVersion: 1, taskId: aiTask, leaseToken: aiLeaseToken }, 200],
    ["company-ai/executors/" + aiExecutor + "/proactive", ["company-ai", "executors", aiExecutor, "proactive"], "POST",
      { profile: "atum.company-ai/1.1", operation: "claim", requestId: aiHome, leaseToken: aiLeaseToken }, 200],
    ["company-ai/publish-check", ["company-ai", "publish-check"], "POST",
      { schemaVersion: 1, taskId: aiTask, outboxId: aiOutbox, scopeDigest: aiDigest, correctionRevision: 0 }, 200],
    ["company-ai/onboarding-owner-dm/claim", ["company-ai", "onboarding-owner-dm", "claim"], "POST",
      { schemaVersion: 1, limit: 1 }, 200],
    ["company-ai/funding/reserve", ["company-ai", "funding", "reserve"], "POST",
      { schemaVersion: 2, taskId: aiTask, modelCeilingMicroProtons: 10317213000, computeSeconds: 120 }, 200],
    ["company-ai/funding/check", ["company-ai", "funding", "check"], "POST",
      { schemaVersion: 2, reservationId: aiReservation }, 200],
    ["company-ai/funding/settle", ["company-ai", "funding", "settle"], "POST",
      { schemaVersion: 2, reservationId: aiReservation, receipts: [], computeSeconds: 90,
        idempotencyKey: "settle-1" }, 200],
  ];
  for (const [pathname, path, method, body, status] of calls) {
    const response = await handleMatrixCloudController(aiRequest(pathname, method, body), path);
    expect(response.status, pathname).toBe(status);
    if (status === 503) expect(await response.json()).toEqual({ schemaVersion: 1, error: { code: "unavailable" } });
  }
  expect(state.rpc.mock.calls.map(([name]) => name)).toContain("company_ai_verified_facts");
  expect(state.rpc.mock.calls.map(([name]) => name)).toContain("company_ai_intake");
});

const aiPlanPath = ["company-ai", "membership-plan"];
const aiPlanQuery = `company-ai/membership-plan?companyId=${aiCompany}&channelId=${aiChannel}`;
const aiPlanLease = {
  "x-atum-room-manager-holder": aiHome,
  "x-atum-room-manager-lease": aiLeaseToken,
  "x-atum-room-manager-epoch": "7",
};

it("returns the exact scoped service plan and forwards the held manager term", async () => {
  aiConfigured();
  const response = await handleMatrixCloudController(aiRequest(aiPlanQuery, "GET", undefined, aiPlanLease), aiPlanPath);
  expect(response.status).toBe(200);
  expect(response.headers.get("cache-control")).toBe("no-store");
  expect(await response.json()).toEqual(aiPlan());
  expect(state.rpc.mock.calls).toEqual([["company_ai_membership_plan", {
    p_controller: aiController, p_credential_digest: createHash("sha256").update(aiBearer).digest("hex"),
    p_company: aiCompany, p_channel: aiChannel, p_holder: aiHome,
    p_lease_token: aiLeaseToken, p_assignment_epoch: 7,
  }]]);
});

it.each([
  ["wrong lease", { "x-atum-room-manager-lease": "z".repeat(64) }, "P0001", "matrix_denied", 403, "denied"],
  ["wrong controller", { "x-atum-controller": aiHome }, "P0001", "matrix_denied", 403, "denied"],
  ["foreign company channel", {}, "PT404", "matrix_not_found", 404, "not_found"],
  ["unbound room", {}, "PT503", "matrix_unavailable", 503, "unavailable"],
] as const)("maps the scoped service plan refusal for %s", async (_label, headers, code, message, status, error) => {
  aiConfigured();
  state.rpc.mockResolvedValue({ data: null, error: { code, message } });
  const response = await handleMatrixCloudController(
    aiRequest(aiPlanQuery, "GET", undefined, { ...aiPlanLease, ...headers }), aiPlanPath);
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ schemaVersion: 1, error: { code: error } });
});

it("rejects missing manager lease proof and duplicate company or channel query keys before SQL", async () => {
  aiConfigured();
  const missing = await handleMatrixCloudController(aiRequest(aiPlanQuery, "GET"), aiPlanPath);
  expect(missing.status).toBe(403);
  const duplicate = await handleMatrixCloudController(
    aiRequest(`${aiPlanQuery}&channelId=${aiChannel}`, "GET", undefined, aiPlanLease), aiPlanPath);
  expect(duplicate.status).toBe(400);
  expect(state.rpc).not.toHaveBeenCalled();
});

it.each([
  { channelId: aiHome }, { managerAssignmentEpoch: 6 }, { serviceUsers: [] },
])("rejects a mismatched or noncanonical SQL plan %j", async (patch) => {
  aiConfigured();
  state.rpc.mockResolvedValue({ data: { ...aiPlan(), ...patch }, error: null });
  const response = await handleMatrixCloudController(aiRequest(aiPlanQuery, "GET", undefined, aiPlanLease), aiPlanPath);
  expect(response.status).toBe(503);
});

it("mounts the Company Board controller paths and keeps near misses closed", async () => {
  aiConfigured();
  const reminder = { schemaVersion: 1, items: [], nextCursor: null };
  state.rpc.mockImplementation(async (name: string, args: Record<string, unknown>) => ({ data: name === "company_board_work"
    ? { schemaVersion: 1, items: [], nextCursor: null }
    : name === "company_board_reminders_v11" ? reminder
      : name === "company_board_verified_room" || name === "company_board_verified_facts"
        || name === "company_board_evidence" ? companyAIRpc(name, args)
        : { schemaVersion: 1, recorded: true, occurrenceId: aiOutbox }, error: null }));
  const work = await handleMatrixCloudController(aiRequest("company-board/work", "GET"), ["company-board", "work"]);
  expect(work.status).toBe(200);
  expect(await work.json()).toEqual({ schemaVersion: 1, items: [], nextCursor: null });
  const reminders = await handleMatrixCloudController(new Request(
    "https://api.example/api/matrix/v1/cloud/controller/company-board/reminders",
    { headers: { authorization: `Bearer ${aiBearer}`, "x-atum-controller": aiController,
      "x-atum-company-board": "1.1" } }), ["company-board", "reminders"]);
  expect(reminders.status).toBe(200);
  const commit = await handleMatrixCloudController(new Request(
    "https://api.example/api/matrix/v1/cloud/controller/company-board/reminders",
    { method: "POST", headers: { authorization: `Bearer ${aiBearer}`, "x-atum-controller": aiController,
      "x-atum-company-board": "1.1", "content-type": "application/json" },
    body: JSON.stringify({ schemaVersion: 1, occurrenceId: aiOutbox, cardId: aiTask, cardRevision: 1,
      reminderKind: "due", claimGeneration: 1, claimHolderId: aiController, claimToken: aiLeaseToken,
      outcome: "suppressed", publishedEvent: null }) }), ["company-board", "reminders"]);
  expect(commit.status).toBe(200);
  const evidence = await handleMatrixCloudController(aiRequest("company-board/evidence", "POST", {
    schemaVersion: 1, operation: "propose", requestId: aiHome, companyId: aiCompany, channelId: aiChannel,
    eventId: "$mention:example", actionDigest: aiDigest, cardId: null, expectedCardRevision: null,
    proposal: { title: "Ship" } }), ["company-board", "evidence"]);
  expect(evidence.status).toBe(200);
  expect(state.rpc.mock.calls.map(([name]) => name)).toContain("company_board_verified_room");
  expect(state.rpc.mock.calls.map(([name]) => name)).toContain("company_board_evidence");
  // A non-member sender is refused before the evidence RPC.
  state.synapseRoomState.mockResolvedValue({ state: [
    { type: "m.room.create", state_key: "", sender: "@manager:example", content: {
      type: "io.atum.company_channel.v1", room_version: "11",
      "io.atum.company_channel": { companyId: aiCompany, channelId: aiChannel } } },
    { type: "m.room.history_visibility", state_key: "", sender: "@manager:example",
      content: { history_visibility: "shared" } },
    { type: "m.room.member", state_key: aiAgentUser, sender: aiAgentUser, content: { membership: "join" } },
  ] });
  const refused = await handleMatrixCloudController(aiRequest("company-board/evidence", "POST", {
    schemaVersion: 1, operation: "propose", requestId: aiHome, companyId: aiCompany, channelId: aiChannel,
    eventId: "$mention:example", actionDigest: aiDigest, cardId: null, expectedCardRevision: null,
    proposal: { title: "Ship" } }), ["company-board", "evidence"]);
  expect(refused.status).toBe(403);
  for (const path of [["company-ai", "funding", "refund"], ["company-ai", "executors", aiExecutor, "reader"],
    ["company-board", "plans"]]) {
    const response = await handleMatrixCloudController(aiRequest(path.join("/"), "POST", {}), path);
    expect(response.status, path.join("/")).toBe(400);
  }
});

it('preserves the Postgres code through composition and logs exactly one redacted Apple failure', async () => {
  configured();
  vi.stubEnv('ATUM_APPLE_ENVIRONMENT', 'sandbox');
  const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
  vi.spyOn(SignedDataVerifier.prototype, 'verifyAndDecodeNotification').mockResolvedValue({
    notificationUUID:'a0000000-0000-4000-8000-000000000001',notificationType:'TEST' as any,signedDate:1791200000000,
    data:{environment:Environment.SANDBOX,bundleId:'com.atum.mobile',appAppleId:6819235537},
  });
  state.rpc.mockResolvedValue({data:null,error:{code:'55P03',message:'private SQL token/account details',details:'private detail'}});
  const response = await handleAppleNotifications(new Request('https://api.example/api/payments/apple/notifications', {
    method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify({signedPayload:'a.b.c'}),
  }));
  expect(response.status).toBe(503);
  expect(await response.json()).toEqual({error:'matrix_503',details:{reason:'unavailable'}});
  expect(warn).toHaveBeenCalledExactlyOnceWith(JSON.stringify({event:'atum_apple_notification_failure',
    route:'/api/payments/apple/notifications',reason:'unavailable',postgresCode:'55P03',notificationType:'TEST'}));
  expect(state.rpc).toHaveBeenCalledExactlyOnceWith('apple_record_transaction_v12',expect.objectContaining({p_transaction:null}));
});

function devicePost(body: object, bearer: string | null = "fixture-owner") {
  const headers = new Headers({ "content-type": "application/json" });
  if (bearer !== null) headers.set("authorization", `Bearer ${bearer}`);
  return postDeviceServices(new Request("https://api.example/api/matrix/v1/device-services", {
    method: "POST", headers, body: JSON.stringify(body),
  }));
}

it("requires an owner bearer for the Work readiness operation", async () => {
  configured();
  vi.stubEnv("ATUM_MATRIX_CLOUD_ENABLED", "true");

  const response = await devicePost({ operation: "work_plan_readiness_read" }, null);
  expect(response.status).toBe(401);
  expect(await response.json()).toEqual({ error: "matrix_401" });
  expect(state.introspect).not.toHaveBeenCalled();
  expect(state.rpc).not.toHaveBeenCalled();
});

it("serves the closed owner Work readiness response and rejects unknown operations", async () => {
  configured();
  vi.stubEnv("ATUM_MATRIX_CLOUD_ENABLED", "true");
  const owner = "17500000-0000-4000-8000-000000000001";
  const checkedAt = Date.now();
  const snapshot = { profile: "atum.work-plan-readiness/1", checkedAt, plans: {
    codex: { state: "ready", validUntil: checkedAt + 60_000 },
    claude: { state: "grant_expired" },
    antigravity: { state: "not_connected" },
  } };
  state.rpc.mockImplementation(async (name: string) => {
    if (name === "matrix_resolve_principal") {
      return { data: { issuer: "https://mas.example/", subject: "subject", principal: owner }, error: null };
    }
    expect(name).toBe("device_service_work_plan_readiness_read");
    return { data: snapshot, error: null };
  });

  const response = await devicePost({ operation: "work_plan_readiness_read" });
  expect(response.status).toBe(200);
  expect(response.headers.get("cache-control")).toBe("no-store");
  expect(await response.json()).toEqual(snapshot);
  expect(state.introspect).toHaveBeenCalledExactlyOnceWith("fixture-owner");
  expect(state.rpc.mock.calls).toEqual([
    ["matrix_resolve_principal", { p_issuer: "https://mas.example/", p_subject: "subject" }],
    ["device_service_work_plan_readiness_read", { p_owner: owner }],
  ]);

  state.rpc.mockClear();
  const unknown = await devicePost({ operation: "work_plan_readiness_unknown" });
  expect(unknown.status).toBe(400);
  expect(await unknown.json()).toEqual({ error: "matrix_400", details: { reason: "invalid" } });
  expect(state.rpc.mock.calls).toEqual([
    ["matrix_resolve_principal", { p_issuer: "https://mas.example/", p_subject: "subject" }],
  ]);
});

it.each(["runtime-fenced", "enrolled"] as const)("publishes and reads an owner Mac credential in %s host mode", async mode => {
  configured();
  vi.stubEnv("ATUM_MATRIX_CLOUD_ENABLED", "true");
  vi.stubEnv("ATUM_PROVIDER_CONNECTION_SEALING_KEY", Buffer.alloc(32, 7).toString("base64url"));
  vi.stubEnv("ATUM_PROVIDER_CONNECTION_SEALING_KEY_VERSION", "3");
  const owner = "17500000-0000-4000-8000-000000000001";
  const deviceServiceId = "17500000-0000-4000-8000-000000000002";
  const agent = "17500000-0000-4000-8000-000000000003";
  const computer = "17500000-0000-4000-8000-000000000004";
  const incarnation = "17500000-0000-4000-8000-000000000005";
  const runtimeCredential = "fixture-runtime";
  const hostCredential = "fixture-host-authority";
  const processCredential = mode === "enrolled" ? hostCredential : runtimeCredential;
  const sha256 = (value: string) => createHash("sha256").update(value).digest("hex");
  const connectUrl = "https://mac.example/mcp";
  const expiresAt = Date.now() + 600_000;
  const set = { operation: "work_t3_mcp_set", deviceServiceId, connectUrl, credential: "!".repeat(8191) + "~", expiresAt };
  const clear = { operation: "work_t3_mcp_clear", deviceServiceId };
  let servers: Record<string, unknown>[] = [];
  let active = true;
  let revokeOnRead = false;
  let rpcFailure = false;
  const authenticate = authenticateSupervisor({
    enrollments: async () => [{ computer, incarnation, owners: [owner], digest: sha256(hostCredential) }],
    checkRuntime: async credential => {
      expect(credential).toBe(runtimeCredential);
      if (!active) throw new BoundaryError(403);
      return { owner, agent, computer, incarnation, generation: 1, audience: "owner", runtime: "hermes", state: "active", desired: "running" };
    },
  });
  vi.spyOn(connectionRegistry, "connectionServices").mockReturnValue({ authenticateSupervisor: authenticate } as ConnectionServices);
  state.rpc.mockImplementation(async (name: string, args: Record<string, unknown>) => {
    if (name === "matrix_resolve_principal") return { data: { issuer: "https://mas.example/", subject: "subject", principal: owner }, error: null };
    if (name === "device_service_work_t3_mcp_set") {
      expect(args).toEqual({ p_owner: owner, p_device_service: deviceServiceId, p_connect_url: connectUrl,
        p_sealed: expect.stringMatching(/^v1\./u), p_key_version: 3, p_expires_at_ms: expiresAt });
      expect(JSON.stringify(args)).not.toContain(set.credential);
      servers = [{ deviceServiceId, url: args.p_connect_url, expiresAt, sealedCredential: args.p_sealed, keyVersion: args.p_key_version }];
      return { data: { deviceServiceId, expiresAt }, error: null };
    }
    if (name === "device_service_work_t3_mcp_clear") {
      expect(args).toEqual({ p_owner: owner, p_device_service: deviceServiceId });
      servers = [];
      return { data: { deviceServiceId }, error: null };
    }
    expect(name).toBe("agent_runtime_t3_mcp_servers");
    expect(args).toEqual({ p_credential: runtimeCredential });
    if (revokeOnRead) active = false;
    if (rpcFailure) return { data: null, error: { code: "P0001", message: "runtime_credential_denied" } };
    return { data: { owner, servers }, error: null };
  });
  const hostPost = (overrides: Record<string, unknown> = {}, headers: Record<string, string> = {}) =>
    postT3McpServers(new Request("https://api.example/api/matrix/v1/cloud/host/t3-mcp-servers", {
      method: "POST", headers: { [bridgeHeader]: bridgeVersion, authorization: `Bearer ${hostCredential}`,
        "x-atum-computer": computer, "x-atum-incarnation": incarnation, "x-atum-runtime-credential": runtimeCredential,
        "content-type": "application/json", ...headers },
      body: JSON.stringify({ owner, agent, generation: 1, operationId: "fixture-op", processCredentialId: sha256(processCredential), ...overrides }),
    }));

  for (const bad of [{ ...set, credential: set.credential + "x" }, ...["", "é", "a b", "a\n", "\u007f"].map(credential => ({ ...set, credential })),
    { ...set, connectUrl: "http://mac.example/mcp" },
    { ...set, connectUrl: "https://someone@mac.example/mcp" }, { ...set, connectUrl: "https://mac.example/?path=/mcp" },
    { ...set, expiresAt: 1 }, { ...set, owner }]) {
    expect((await devicePost(bad)).status).toBe(400);
  }
  expect(state.rpc.mock.calls.every(([name]) => name === "matrix_resolve_principal")).toBe(true);
  const saved = await devicePost(set);
  expect(saved.status).toBe(200);
  expect(await saved.json()).toEqual({ deviceServiceId, expiresAt });

  state.rpc.mockClear();
  expect((await hostPost({ owner: agent })).status).toBe(403);
  expect((await hostPost({ generation: 2 })).status).toBe(403);
  expect((await hostPost({ processCredentialId: "not-a-digest" })).status).toBe(400);
  expect((await hostPost({}, { authorization: "Bearer unknown-host" })).status).toBe(403);
  expect((await hostPost({}, { cookie: "owner=session" })).status).toBe(403);
  expect(state.rpc).not.toHaveBeenCalled();

  const admitted = await hostPost();
  expect(admitted.status).toBe(200);
  expect(admitted.headers.get("cache-control")).toBe("no-store");
  expect(await admitted.json()).toEqual({ servers: [{ deviceServiceId, url: connectUrl, credential: set.credential, expiresAt }] });

  const original = servers;
  const malformed = { ...original[0], url: "invalid" };
  const damaged = { ...original[0], sealedCredential: "damaged" };
  const expired = { ...original[0], expiresAt: 1 };
  for (const unusable of [[malformed], [damaged], [expired, malformed]]) {
    servers = unusable;
    expect((await hostPost()).status).toBe(503);
  }
  servers = [expired];
  const expiredReply = await hostPost();
  expect(expiredReply.status).toBe(200);
  expect(await expiredReply.json()).toEqual({ servers: [] });
  servers = [malformed, damaged, { ...original[0], deviceServiceId: "17500000-0000-4000-8000-000000000006",
    url: "https://elsewhere.example/mcp" }, ...original];
  const tampered = await hostPost();
  expect(tampered.status).toBe(200);
  expect(await tampered.json()).toEqual({ servers: [{ deviceServiceId, url: connectUrl, credential: set.credential, expiresAt }] });
  servers = original;

  rpcFailure = true;
  expect((await hostPost()).status).toBe(403);
  rpcFailure = false;
  revokeOnRead = true;
  const revoked = await hostPost();
  expect(revoked.status).toBe(403);
  expect(await revoked.json()).toEqual({ state: "refused" });
  revokeOnRead = false;
  active = true;

  vi.stubEnv("ATUM_PROVIDER_CONNECTION_SEALING_KEY", "");
  expect((await hostPost()).status).toBe(503);
  expect((await devicePost(set)).status).toBe(503);
  const cleared = await devicePost(clear);
  expect(cleared.status).toBe(200);
  expect(await cleared.json()).toEqual({ deviceServiceId });
  expect(await (await hostPost()).json()).toEqual({ servers: [] });
});

it("work-bundle route composes selection, subscriptions, and sealed t3-mcp-servers with OpenCode Go parity, isolation, and expiry safety", async () => {
  const owner = "17500000-0000-4000-8000-000000000101";
  const agent = "17500000-0000-4000-8000-000000000102";
  const deviceServiceId = "17500000-0000-4000-8000-000000000103";
  const computer = "17500000-0000-4000-8000-000000000104";
  const incarnation = "17500000-0000-4000-8000-000000000105";
  const hostCredential = "host-bundle-secret";
  const runtimeCredential = "runtime-bundle-token";
  const processCredential = "process-bundle-secret";
  const connectUrl = "https://mac.example/t3/mcp";
  const mcpCredential = "m".repeat(48);
  const expiresAt = Date.now() + 600_000;
  const sha256 = (value: string) => createHash("sha256").update(value).digest("hex");

  configured();
  vi.stubEnv("ATUM_MATRIX_CLOUD_ENABLED", "true");
  vi.stubEnv("ATUM_PROVIDER_CONNECTION_SEALING_KEY", Buffer.alloc(32, 9).toString("base64url"));
  vi.stubEnv("ATUM_PROVIDER_CONNECTION_SEALING_KEY_VERSION", "3");

  let sealedRow: Record<string, unknown> | null = null;
  let subscriptionsDenied = false;
  let subscriptionsUnavailable = false;
  const openCodeGoSelection = { provider: "atum-work", plan: "opencode-go", model: "opencode-go/deepseek-v4.1-flash", revision: 4 };
  const subscriptionRows = [
    { deviceServiceId, provider: "codex", consented: true, alsoWhenScheduled: false, connected: true, consentRevision: 1, appliedRevision: 1 },
    { deviceServiceId, provider: "opencode-go", consented: true, alsoWhenScheduled: false, connected: true, consentRevision: 2, appliedRevision: 2 },
  ];

  const authenticate = authenticateSupervisor({
    enrollments: async () => [{ computer, incarnation, owners: [owner], digest: sha256(hostCredential) }],
    checkRuntime: async (credential) => {
      if (credential !== runtimeCredential) throw new BoundaryError(401);
      return { owner, agent, generation: 1, computer, incarnation, audience: "owner", runtime: "hermes", state: "active", desired: "running" };
    },
  });
  const connSpy = vi.spyOn(connectionRegistry, "connectionServices").mockReturnValue({ authenticateSupervisor: authenticate } as ConnectionServices);

  try {
    state.rpc.mockImplementation(async (name: string, args: Record<string, unknown>) => {
      if (name === "matrix_resolve_principal") return { data: { issuer: "https://mas.example/", subject: "subject", principal: owner }, error: null };
      if (name === "device_service_work_t3_mcp_set") {
        sealedRow = { deviceServiceId, url: args.p_connect_url, expiresAt: args.p_expires_at_ms, sealedCredential: args.p_sealed, keyVersion: args.p_key_version };
        return { data: { deviceServiceId, expiresAt: args.p_expires_at_ms }, error: null };
      }
      if (name === "agent_runtime_work_selection") return { data: { selection: openCodeGoSelection }, error: null };
      if (name === "agent_runtime_work_subscriptions") {
        if (subscriptionsDenied) return { data: null, error: { code: "P0001", message: "runtime_credential_denied" } };
        if (subscriptionsUnavailable) return { data: null, error: { code: "08006", message: "connection_failure" } };
        return { data: { owner, agent, subscriptions: subscriptionRows }, error: null };
      }
      if (name === "agent_runtime_t3_mcp_servers") {
        return { data: { owner, servers: sealedRow ? [sealedRow] : [] }, error: null };
      }
      return { data: null, error: { message: `unexpected:${name}` } };
    });

    // Seed one real sealed T3 MCP credential through the owner device-services route.
    const seeded = await postDeviceServices(new Request("https://api.example/api/matrix/v1/device-services", {
      method: "POST",
      headers: { authorization: "Bearer owner-token", "content-type": "application/json" },
      body: JSON.stringify({ operation: "work_t3_mcp_set", deviceServiceId, connectUrl, credential: mcpCredential, expiresAt }),
    }));
    expect(seeded.status).toBe(200);

    const bundlePost = (overrides: Record<string, unknown> = {}, headers: Record<string, string> = {}) =>
      postWorkBundle(new Request("https://api.example/api/matrix/v1/cloud/host/work-bundle", {
        method: "POST",
        headers: {
          [bridgeHeader]: bridgeVersion,
          authorization: `Bearer ${hostCredential}`,
          "x-atum-computer": computer,
          "x-atum-incarnation": incarnation,
          "x-atum-runtime-credential": runtimeCredential,
          "content-type": "application/json",
          ...headers,
        },
        body: JSON.stringify({
          owner,
          agent,
          generation: 1,
          operationId: "bundle-op",
          processCredentialId: sha256(processCredential),
          ...overrides,
        }),
      }));

    // Without X-Atum-Work-OpenCode-Go: 1, OpenCode Go selection is null and OpenCode Go subscription is filtered out.
    const legacy = await bundlePost();
    expect(legacy.status).toBe(200);
    expect(legacy.headers.get("cache-control")).toBe("no-store");
    const legacyBody = await legacy.json();
    expect(legacyBody).toEqual({
      schemaVersion: 1,
      unchanged: false,
      revision: expect.stringMatching(/^[a-f0-9]{64}$/u),
      workSelection: { status: "ok", data: { selection: null } },
      workSubscriptions: { status: "ok", data: { subscriptions: [subscriptionRows[0]] } },
      t3McpServers: { status: "ok", data: { servers: [{ deviceServiceId, url: connectUrl, credential: mcpCredential, expiresAt }] } },
    });

    // M-R3: active sealed T3 MCP server far from expiry (+600s > 120s margin) elides cleanly as unchanged:true.
    const activeRepeat = await bundlePost({ sinceRevision: legacyBody.revision });
    expect(activeRepeat.status).toBe(200);
    expect(await activeRepeat.json()).toEqual({ schemaVersion: 1, unchanged: true, revision: legacyBody.revision });

    // Expiry safety: when a sealed T3 MCP server is within the 120s margin (+60s), matching sinceRevision MUST NOT elide.
    const savedRow = sealedRow;
    expect(savedRow).not.toBeNull();
    sealedRow = { ...(savedRow as unknown as Record<string, unknown>), expiresAt: Date.now() + 60_000 };
    const imminentFirst = await (await bundlePost()).json();
    expect(imminentFirst.unchanged).toBe(false);
    const imminentRepeat = await bundlePost({ sinceRevision: imminentFirst.revision });
    expect(imminentRepeat.status).toBe(200);
    expect((await imminentRepeat.json()).unchanged).toBe(false);
    sealedRow = savedRow;

    // With X-Atum-Work-OpenCode-Go: 1, both OpenCode Go selection and subscription are visible and change revision.
    const withGo = await (await bundlePost({}, { "x-atum-work-opencode-go": "1" })).json();
    expect(withGo.unchanged).toBe(false);
    expect(withGo.revision).not.toBe(legacyBody.revision);
    expect(withGo.workSelection).toEqual({ status: "ok", data: { selection: openCodeGoSelection } });
    expect(withGo.workSubscriptions).toEqual({ status: "ok", data: { subscriptions: subscriptionRows } });

    // Missing sealing key isolates ONLY t3McpServers as unavailable while selection & subscriptions stay ok.
    vi.stubEnv("ATUM_PROVIDER_CONNECTION_SEALING_KEY", "");
    const noSealing = await (await bundlePost({}, { "x-atum-work-opencode-go": "1" })).json();
    expect(noSealing.unchanged).toBe(false);
    expect(noSealing.workSelection).toEqual({ status: "ok", data: { selection: openCodeGoSelection } });
    expect(noSealing.workSubscriptions).toEqual({ status: "ok", data: { subscriptions: subscriptionRows } });
    expect(noSealing.t3McpServers).toEqual({ status: "unavailable", reason: "unavailable" });
    vi.stubEnv("ATUM_PROVIDER_CONNECTION_SEALING_KEY", Buffer.alloc(32, 9).toString("base64url"));

    // Transient DB error in subscriptions isolates only subscriptions.
    subscriptionsUnavailable = true;
    const subDown = await (await bundlePost({}, { "x-atum-work-opencode-go": "1" })).json();
    expect(subDown.workSubscriptions).toEqual({ status: "unavailable", reason: "unavailable" });
    expect(subDown.workSelection.status).toBe("ok");
    expect(subDown.t3McpServers.status).toBe("ok");
    subscriptionsUnavailable = false;

    // SQL runtime_credential_denied (403) in subscriptions fails the entire route closed with 403.
    subscriptionsDenied = true;
    const denied = await bundlePost({}, { "x-atum-work-opencode-go": "1" });
    expect(denied.status).toBe(403);
    expect(await denied.json()).toEqual({ state: "refused" });
    subscriptionsDenied = false;

    // When no expiring T3 MCP servers exist, matching sinceRevision returns unchanged:true.
    sealedRow = null;
    const steady = await (await bundlePost({}, { "x-atum-work-opencode-go": "1" })).json();
    expect(steady.unchanged).toBe(false);
    expect(steady.t3McpServers).toEqual({ status: "ok", data: { servers: [] } });
    const steadyMatched = await bundlePost({ sinceRevision: steady.revision }, { "x-atum-work-opencode-go": "1" });
    expect(steadyMatched.status).toBe(200);
    expect(steadyMatched.headers.get("cache-control")).toBe("no-store");
    expect(await steadyMatched.json()).toEqual({ schemaVersion: 1, unchanged: true, revision: steady.revision });
  } finally {
    connSpy.mockRestore();
  }
});

it("work-bundle route rejects malformed subscriptions and partial T3 MCP failures while preserving standalone route behavior", async () => {
  const owner = "17500000-0000-4000-8000-000000000201";
  const agent = "17500000-0000-4000-8000-000000000202";
  const deviceServiceId = "17500000-0000-4000-8000-000000000203";
  const otherDevice = "17500000-0000-4000-8000-000000000206";
  const computer = "17500000-0000-4000-8000-000000000204";
  const incarnation = "17500000-0000-4000-8000-000000000205";
  const hostCredential = "host-bundle-p1-secret";
  const runtimeCredential = "runtime-bundle-p1-token";
  const processCredential = "process-bundle-p1-secret";
  const connectUrl = "https://mac.example/t3/mcp";
  const mcpCredential = "m".repeat(48);
  const sha256 = (value: string) => createHash("sha256").update(value).digest("hex");

  configured();
  vi.stubEnv("ATUM_MATRIX_CLOUD_ENABLED", "true");
  vi.stubEnv("ATUM_PROVIDER_CONNECTION_SEALING_KEY", Buffer.alloc(32, 9).toString("base64url"));
  vi.stubEnv("ATUM_PROVIDER_CONNECTION_SEALING_KEY_VERSION", "3");

  let fakeNow = Date.now();
  const expiresAt = fakeNow + 5_000;
  let advanceOnSecondAuth = false;
  let authCount = 0;
  let subRows: unknown[] = [];
  let mcpRows: unknown[] = [];
  let seededMcpRow: Record<string, unknown> | null = null;

  const nowSpy = vi.spyOn(Date, "now").mockImplementation(() => fakeNow);
  const authenticate = authenticateSupervisor({
    enrollments: async () => [{ computer, incarnation, owners: [owner], digest: sha256(hostCredential) }],
    checkRuntime: async (credential) => {
      if (credential !== runtimeCredential) throw new BoundaryError(401);
      authCount++;
      if (advanceOnSecondAuth && authCount % 2 === 0) fakeNow = expiresAt;
      return { owner, agent, generation: 1, computer, incarnation, audience: "owner", runtime: "hermes", state: "active", desired: "running" };
    },
  });
  const connSpy = vi.spyOn(connectionRegistry, "connectionServices").mockReturnValue({ authenticateSupervisor: authenticate } as ConnectionServices);

  try {
    state.rpc.mockImplementation(async (name: string, args: Record<string, unknown>) => {
      if (name === "matrix_resolve_principal") return { data: { issuer: "https://mas.example/", subject: "subject", principal: owner }, error: null };
      if (name === "device_service_work_t3_mcp_set") {
        seededMcpRow = { deviceServiceId, url: args.p_connect_url, expiresAt: args.p_expires_at_ms, sealedCredential: args.p_sealed, keyVersion: args.p_key_version };
        return { data: { deviceServiceId, expiresAt: args.p_expires_at_ms }, error: null };
      }
      if (name === "agent_runtime_work_selection") return { data: { selection: null }, error: null };
      if (name === "agent_runtime_work_subscriptions") return { data: { owner, agent, subscriptions: subRows }, error: null };
      if (name === "agent_runtime_t3_mcp_servers") return { data: { owner, servers: mcpRows }, error: null };
      return { data: null, error: { message: `unexpected:${name}` } };
    });

    const seeded = await postDeviceServices(new Request("https://api.example/api/matrix/v1/device-services", {
      method: "POST",
      headers: { authorization: "Bearer owner-token", "content-type": "application/json" },
      body: JSON.stringify({ operation: "work_t3_mcp_set", deviceServiceId, connectUrl, credential: mcpCredential, expiresAt }),
    }));
    expect(seeded.status).toBe(200);
    expect(seededMcpRow).not.toBeNull();

    const makeHostRequest = (path: string, overrides: Record<string, unknown> = {}) =>
      new Request(`https://api.example/api/matrix/v1/cloud/host/${path}`, {
        method: "POST",
        headers: {
          [bridgeHeader]: bridgeVersion,
          authorization: `Bearer ${hostCredential}`,
          "x-atum-computer": computer,
          "x-atum-incarnation": incarnation,
          "x-atum-runtime-credential": runtimeCredential,
          "content-type": "application/json",
        },
        body: JSON.stringify({
          owner,
          agent,
          generation: 1,
          operationId: "p1-reg-op",
          processCredentialId: sha256(processCredential),
          ...overrides,
        }),
      });

    // Establish the revision of a healthy empty bundle.
    const emptyBundle = await (await postWorkBundle(makeHostRequest("work-bundle"))).json();
    expect(emptyBundle.unchanged).toBe(false);
    expect(emptyBundle.workSubscriptions).toEqual({ status: "ok", data: { subscriptions: [] } });
    expect(emptyBundle.t3McpServers).toEqual({ status: "ok", data: { servers: [] } });

    // P1 #1: 1 malformed subscription row + empty bundle sinceRevision -> unavailable & unchanged:false; standalone still returns 200 [].
    subRows = [{ deviceServiceId, provider: "codex", consented: true, alsoWhenScheduled: false, connected: true, consentRevision: 1, appliedRevision: 1, grant: "bad" }];
    const badSubBundle = await (await postWorkBundle(makeHostRequest("work-bundle", { sinceRevision: emptyBundle.revision }))).json();
    expect(badSubBundle.unchanged).toBe(false);
    expect(badSubBundle.workSubscriptions).toEqual({ status: "unavailable", reason: "unavailable" });
    const standaloneSub = await postWorkSubscriptions(makeHostRequest("work-subscriptions"));
    expect(standaloneSub.status).toBe(200);
    expect(await standaloneSub.json()).toEqual({ subscriptions: [] });

    // P1 #2: 1 unopenable T3 MCP publication + 1 valid credential that expires during reauthenticateHost -> unavailable & unchanged:false.
    subRows = [];
    const unopenable = { ...seededMcpRow!, deviceServiceId: otherDevice, sealedCredential: "damaged" };
    mcpRows = [unopenable, seededMcpRow!];
    authCount = 0;
    advanceOnSecondAuth = true;
    const expiringMcpBundle = await (await postWorkBundle(makeHostRequest("work-bundle", { sinceRevision: emptyBundle.revision }))).json();
    expect(expiringMcpBundle.unchanged).toBe(false);
    expect(expiringMcpBundle.t3McpServers).toEqual({ status: "unavailable", reason: "unavailable" });

    // Standalone t3-mcp-servers preserves its exact existing behavior while the valid publication is active.
    advanceOnSecondAuth = false;
    fakeNow = expiresAt - 5_000;
    const standaloneMcp = await postT3McpServers(makeHostRequest("t3-mcp-servers"));
    expect(standaloneMcp.status).toBe(200);
    expect(await standaloneMcp.json()).toEqual({
      servers: [{ deviceServiceId, url: connectUrl, credential: mcpCredential, expiresAt }],
    });
  } finally {
    nowSpy.mockRestore();
    connSpy.mockRestore();
  }
});

it("wires handleAgentLearningMcp and fails closed when disabled or connection services are unregistered", async () => {
  expect(agentLearningRoute.maxDuration).toBe(60);
  expect(agentLearningRoute.runtime).toBe("nodejs");
  expect(agentLearningRoute.dynamic).toBe("force-dynamic");
  for (const verb of ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"] as const) {
    expect(agentLearningRoute[verb]).toBe(handleAgentLearningMcp);
  }

  const mcpPost = (method: string, params: unknown = {}) =>
    new Request("https://api.example/api/mcp/agent-learning", {
      method: "POST",
      headers: {
        authorization: "Bearer synthetic-owner",
        "content-type": "application/json",
        accept: "application/json, text/event-stream",
      },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
    });

  // Disabled dark-launch flag -> 503 before touching config, MAS, or services.
  configured();
  vi.stubEnv("ATUM_AGENT_LEARNING_MCP_ENABLED", "false");
  const disabled = await handleAgentLearningMcp(mcpPost("tools/list"));
  expect(disabled.status).toBe(503);
  expect(state.introspect).not.toHaveBeenCalled();

  // Enabled, but connectionServices() throws (unregistered) -> 503.
  vi.stubEnv("ATUM_AGENT_LEARNING_MCP_ENABLED", "true");
  const connSpy = vi.spyOn(connectionRegistry, "connectionServices").mockImplementation(() => {
    throw new BoundaryError(503);
  });
  expect((await handleAgentLearningMcp(mcpPost("tools/list"))).status).toBe(503);

  // Enabled, connectionServices() missing learning methods -> 503.
  connSpy.mockReturnValue({} as ConnectionServices);
  expect((await handleAgentLearningMcp(mcpPost("tools/list"))).status).toBe(503);

  // Fully wired: human owner succeeds on tools/list & tools/call; agent bearer refused 403.
  const owner = "17600000-0000-4000-8000-000000000001";
  const agent = "17600000-0000-4000-8000-000000000002";
  const resolvePrimaryAgentLearning = vi.fn(async (resolvedOwner, input, requestId) => ({
    owner: resolvedOwner,
    agent,
    tool: input.tool,
    arguments: input.arguments,
    requestId,
    computer: "17600000-0000-4000-8000-000000000003",
    incarnation: "17600000-0000-4000-8000-000000000004",
    generation: 1,
  }));
  const agentLearning = vi.fn(async (target) =>
    new Response(JSON.stringify({ tool: target.tool, isError: false, text: '{"entries":"hello"}' }), {
      status: 200,
      headers: { [bridgeHeader]: bridgeVersion, "content-type": "application/json" },
    }),
  );
  connSpy.mockReturnValue({ resolvePrimaryAgentLearning, agentLearning } as unknown as ConnectionServices);
  state.introspect.mockResolvedValue({
    active: true,
    client_id: "01J00000000000000000000001",
    token_type: "access_token",
    sub: "OWNER",
    scope: "urn:matrix:client:api:* urn:matrix:client:device:DEVICE",
    nbf: Date.now() / 1000 - 10,
    exp: Date.now() / 1000 + 60,
  });
  state.rpc.mockImplementation(async (name: string) => {
    if (name === "owner_chats_agent_binding") return { data: null, error: { code: "42501", message: "matrix_denied" } };
    if (name === "owner_mcp_human_binding") return { data: owner, error: null };
    if (name === "check_rate_limit") return { data: [{ allowed: true, retry_after_seconds: 0 }], error: null };
    return { data: null, error: { message: "unexpected" } };
  });

  const listed = await handleAgentLearningMcp(mcpPost("tools/list"));
  expect(listed.status).toBe(200);
  expect((await listed.json()).result.tools.map((t: { name: string }) => t.name)).toEqual([
    "memory",
    "skills_list",
    "skill_view",
    "skill_manage",
    "session_search",
  ]);
  expect(resolvePrimaryAgentLearning).not.toHaveBeenCalled();

  const called = await handleAgentLearningMcp(mcpPost("tools/call", { name: "memory", arguments: { action: "recall", target: "memory" } }));
  expect(called.status).toBe(200);
  const calledBody = await called.json();
  expect(calledBody.result._meta).toEqual({ "atum/untrusted": true });
  expect(calledBody.result.content[0].text).toBe('{"entries":"hello"}');
  expect(resolvePrimaryAgentLearning).toHaveBeenCalledOnce();
  expect(agentLearning).toHaveBeenCalledOnce();

  // Agent bearer must be refused 403.
  state.rpc.mockImplementation(async (name: string) => {
    if (name === "owner_chats_agent_binding") {
      return { data: { issuer: "https://mas.example/", owner, agent, masUser: "OWNER", ownerMasUser: "OWNER" }, error: null };
    }
    return { data: null, error: { message: "unexpected" } };
  });
  const agentDenied = await handleAgentLearningMcp(mcpPost("tools/list"));
  expect(agentDenied.status).toBe(403);
  connSpy.mockRestore();
});

it("authenticates channel-roster-v2 controller via SQL before 404 when disabled and wires Read D senderUserId end-to-end", async () => {
  // 1. Read C (channel-roster-v2) with flag OFF: invalid/revoked controller SQL matrix_denied -> 403 denied (never 404/503).
  aiConfigured();
  state.rpc.mockImplementation(async (name: string) => {
    if (name === "company_ai_context") return { data: null, error: { code: "42501", message: "matrix_denied" } };
    throw new Error(`unexpected rpc ${name}`);
  });
  const deniedRoster = await handleMatrixCloudController(
    aiRequest(`company-ai/executors/${aiExecutor}/channel-roster-v2`, "POST", {
      schemaVersion: 1,
      taskId: aiTask,
      leaseToken: "l".repeat(64),
    }),
    ["company-ai", "executors", aiExecutor, "channel-roster-v2"],
  );
  expect(deniedRoster.status).toBe(403);
  expect(await deniedRoster.json()).toEqual({ schemaVersion: 1, error: { code: "denied" } });

  // 2. Read D (handleMatrixCompanyHostPeople) end-to-end wiring: captures verified senderUserId and requires it in final Synapse joined set.
  const hostSecret = "host-people-secret";
  const computer = "17700000-0000-4000-8000-000000000001";
  const incarnation = "17700000-0000-4000-8000-000000000002";
  const owner = aiCompany;
  const hostBinding = {
    owner,
    companyId: aiCompany,
    agent: aiAgent,
    computer,
    incarnation,
    generation: 1,
    memberPrincipal: aiRequester,
    membershipIncarnation: null,
    membershipEpoch: 3,
    authorityGeneration: 8,
    bindingRevision: 1,
    audience: { kind: "company", id: aiCompany },
    payer: aiCompany,
    budgetScope: aiCompany,
  };
  const tempDir = mkdtempSync(join(tmpdir(), "atum-host-people-"));
  const bridgeConfigPath = join(tempDir, "bridge.json");
  writeFileSync(bridgeConfigPath, JSON.stringify({
    enrollments: [{
      computer,
      incarnation,
      owners: [owner],
      digest: createHash("sha256").update(hostSecret).digest("hex"),
    }],
  }), "utf8");
  vi.stubEnv("ATUM_HOST_BRIDGE_CONFIG", bridgeConfigPath);
  try {
  const peopleRequest = () => new Request("https://api.example/api/matrix/v1/cloud/host/company/people", {
    method: "POST",
    headers: {
      [bridgeHeader]: bridgeVersion,
      "x-atum-company-host": "1",
      authorization: `Bearer ${hostSecret}`,
      "x-atum-computer": computer,
      "x-atum-incarnation": incarnation,
      "x-atum-runtime-credential": "runtime-people-secret",
      "content-type": "application/json",
    },
    body: JSON.stringify({ room: aiRoom, event: "$mention:example" }),
  });

  let roomStateCalls = 0;
  let senderLeavesBeforeFinalJoin = false;
  let peopleRpcCalls = 0;
  state.synapseRoomState.mockImplementation(async () => {
    roomStateCalls += 1;
    // Call 1: verifySource channel check; Call 2: companyBoardEvidenceVerifier; Call 3: joinedMembers final check.
    const includeRequester = !(senderLeavesBeforeFinalJoin && roomStateCalls >= 3);
    return {
      state: [
        {
          type: "m.room.create",
          state_key: "",
          sender: "@manager:example",
          content: {
            type: "io.atum.company_channel.v1",
            room_version: "11",
            "io.atum.company_channel": { companyId: aiCompany, channelId: aiChannel },
          },
        },
        { type: "m.room.history_visibility", state_key: "", sender: "@manager:example", content: { history_visibility: "shared" } },
        ...(includeRequester ? [{ type: "m.room.member", state_key: aiRequesterUser, sender: aiRequesterUser, content: { membership: "join" } }] : []),
        { type: "m.room.member", state_key: aiAgentUser, sender: aiAgentUser, content: { membership: "join" } },
      ],
    };
  });
  state.rpc.mockImplementation(async (name: string, args: Record<string, unknown>) => {
    if (name === "company_host_binding") return { data: hostBinding, error: null };
    if (name === "company_host_facts") {
      return {
        data: args.p_kind === "room"
          ? companyAIRpc("company_board_verified_room", args)
          : companyAIRpc("company_board_verified_facts", args),
        error: null,
      };
    }
    if (name === "s2_company_channel_people") {
      peopleRpcCalls += 1;
      return {
        data: {
          schemaVersion: 2,
          companyId: aiCompany,
          channelId: aiChannel,
          members: [
            { userId: aiRequesterUser, handle: "requester", kind: "human", role: "member", channelLead: false, title: "Engineer", reportsTo: null },
            { userId: aiAgentUser, handle: null, kind: "assistant", role: "company_cos" },
          ],
        },
        error: null,
      };
    }
    throw new Error(`unexpected rpc ${name}`);
  });

  const okPeople = await handleMatrixCompanyHostPeople(peopleRequest());
  expect(okPeople.status).toBe(200);
  expect(peopleRpcCalls).toBe(1);
  expect((await okPeople.json()).people.members.map((m: { userId: string }) => m.userId)).toEqual([aiRequesterUser, aiAgentUser]);

  // Now sender leaves before the final Synapse joinedMembers read -> 403, zero s2_company_channel_people calls!
  roomStateCalls = 0;
  peopleRpcCalls = 0;
  senderLeavesBeforeFinalJoin = true;
  const refusedPeople = await handleMatrixCompanyHostPeople(peopleRequest());
  expect(refusedPeople.status).toBe(403);
  expect(peopleRpcCalls).toBe(0);
  } finally {
    rmSync(tempDir, { recursive: true, force: true });
  }
});

it("wires W0a stranger participant gate, discovery refusal, and dedicated promotion switch dynamically in handleMatrixDomain", async () => {
  configured();
  vi.stubEnv("ATUM_MATRIX_CLOUD_ENABLED", "true");
  vi.stubEnv("ATUM_MATRIX_STRANGER_BOT_ENABLED", "true");
  const owner = { issuer: "https://mas.example/", subject: "subject", principal: "20260000-0000-4000-8000-000000000001" };
  const other = "20260000-0000-4000-8000-000000000002";
  const agent = "20260000-0000-4000-8000-000000000011";
  const sess = "20260000-0000-4000-8000-000000000077";
  state.rpc.mockImplementation(async (name: string, args: Record<string, unknown>) => {
    if (name === "matrix_resolve_principal") return { data: owner, error: null };
    if (name === "matrix_human_user_recorded") return { data: true, error: null };
    if (name === "agent_public_access_read") return { data: { audienceMode: "only_me", publicDiscoverable: false, revision: 0 }, error: null };
    if (name === "agent_public_access_write") return { data: { audienceMode: "anyone_requests", publicDiscoverable: false, revision: 1 }, error: null };
    if (name === "agent_stranger_approve") {
      return { data: { session: { id: sess, state: args.p_promote_to_guest ? "promoted_guest" : "active", revision: 2 }, promotedToGuest: Boolean(args.p_promote_to_guest), guestContact: null }, error: null };
    }
    if (name === "check_rate_limit") return { data: [{ allowed: true, retry_after_seconds: 0 }], error: null };
    if (name === "public_agent_start_context") {
      return {
        data: {
          accessKind: "stranger",
          issuer: owner.issuer,
          owner: other,
          agent,
          agentMasUser: "01AGENTA",
          agentMxid: "@agent-0123456789abcdef0123:example",
          callerMxid: "@caller:example",
          callerDisplayName: "Caller",
          ownerMxid: "@other:example",
          ownerDisplayName: "Other",
          assistantDisplayName: "Other Bot",
          ownerRoom: null,
          audienceMode: "anyone_requests",
          desiredState: "pending_approval",
          existingRoom: null,
          existingSessionId: null,
          publicGreeting: null,
        },
        error: null,
      };
    }
    return { data: null, error: { message: "unexpected" } };
  });

  // P1-3: Flag ON with allowlist unset or empty fails closed on BOTH policy writes and public-agent-start until explicit GA opt-in.
  state.rpc.mockClear();
  state.strangerRoomStart.mockClear();
  vi.stubEnv("ATUM_MATRIX_STRANGER_BOT_PARTICIPANTS", undefined as unknown as string);
  vi.stubEnv("ATUM_MATRIX_STRANGER_BOT_ALLOW_ALL", "false");
  expect((await handleMatrixDomain(
    new Request(`https://api.example/api/matrix/v1/agents/${agent}/access-policy`, {
      method: "PUT",
      headers: { authorization: "Bearer test-only", "content-type": "application/json" },
      body: JSON.stringify({ expectedRevision: 0, audienceMode: "anyone_requests" }),
    }),
    { kind: "agent", id: agent, action: "access-policy" },
  )).status).toBe(503);
  expect((await handleMatrixDomain(
    new Request("https://api.example/api/matrix/v1/public-agents/start", {
      method: "POST",
      headers: { authorization: "Bearer test-only", "content-type": "application/json" },
      body: JSON.stringify({ handle: "other_bot" }),
    }),
    "public-agent-start",
  )).status).toBe(503);
  expect(state.rpc.mock.calls.map(([name]) => name)).not.toContain("agent_public_access_write");
  expect(state.rpc.mock.calls.map(([name]) => name)).not.toContain("public_agent_start_context");
  expect(state.strangerRoomStart).not.toHaveBeenCalled();

  // Conflicting GA opt-in + set allowlist also fails closed.
  vi.stubEnv("ATUM_MATRIX_STRANGER_BOT_PARTICIPANTS", owner.principal);
  vi.stubEnv("ATUM_MATRIX_STRANGER_BOT_ALLOW_ALL", "true");
  expect((await handleMatrixDomain(
    new Request(`https://api.example/api/matrix/v1/agents/${agent}/access-policy`, { headers: { authorization: "Bearer test-only" } }),
    { kind: "agent", id: agent, action: "access-policy" },
  )).status).toBe(503);

  // Explicit GA opt-in (allowlist unset + ATUM_MATRIX_STRANGER_BOT_ALLOW_ALL=true) opens policy writes (incl. publicDiscoverable) and starts.
  delete process.env.ATUM_MATRIX_STRANGER_BOT_PARTICIPANTS;
  vi.stubEnv("ATUM_MATRIX_STRANGER_BOT_ALLOW_ALL", "true");
  expect((await handleMatrixDomain(
    new Request(`https://api.example/api/matrix/v1/agents/${agent}/access-policy`, {
      method: "PUT",
      headers: { authorization: "Bearer test-only", "content-type": "application/json" },
      body: JSON.stringify({ expectedRevision: 0, audienceMode: "anyone_requests", publicDiscoverable: true }),
    }),
    { kind: "agent", id: agent, action: "access-policy" },
  )).status).toBe(200);

  // W0-1: Non-participant owner blocked with 503.
  state.rpc.mockClear();
  vi.stubEnv("ATUM_MATRIX_STRANGER_BOT_ALLOW_ALL", "false");
  vi.stubEnv("ATUM_MATRIX_STRANGER_BOT_PARTICIPANTS", other);
  const policyGetOut = await handleMatrixDomain(
    new Request(`https://api.example/api/matrix/v1/agents/${agent}/access-policy`, { headers: { authorization: "Bearer test-only" } }),
    { kind: "agent", id: agent, action: "access-policy" },
  );
  expect(policyGetOut.status).toBe(503);
  expect(state.rpc.mock.calls.map(([name]) => name)).not.toContain("agent_public_access_read");

  // W0-11: Participant owner cannot enable publicDiscoverable while list is set.
  state.rpc.mockClear();
  vi.stubEnv("ATUM_MATRIX_STRANGER_BOT_PARTICIPANTS", owner.principal);
  const discoverablePut = await handleMatrixDomain(
    new Request(`https://api.example/api/matrix/v1/agents/${agent}/access-policy`, {
      method: "PUT",
      headers: { authorization: "Bearer test-only", "content-type": "application/json" },
      body: JSON.stringify({ expectedRevision: 0, audienceMode: "anyone_requests", publicDiscoverable: true }),
    }),
    { kind: "agent", id: agent, action: "access-policy" },
  );
  expect(discoverablePut.status).toBe(403);
  expect(state.rpc.mock.calls.map(([name]) => name)).not.toContain("agent_public_access_write");

  // W0-8: Promotion off by default -> 503 for promoteToGuest=true, 200 for plain approve; promotion on -> 200.
  state.rpc.mockClear();
  vi.stubEnv("ATUM_MATRIX_STRANGER_PROMOTION_ENABLED", "false");
  const promoteOff = await handleMatrixDomain(
    new Request(`https://api.example/api/matrix/v1/agents/${agent}/strangers/${sess}/approve`, {
      method: "POST",
      headers: { authorization: "Bearer test-only", "content-type": "application/json" },
      body: JSON.stringify({ promoteToGuest: true, monthlyMicroUsd: 500_000 }),
    }),
    { kind: "agent", id: agent, action: "strangers-approve", sessionId: sess },
  );
  expect(promoteOff.status).toBe(503);
  expect(state.rpc.mock.calls.map(([name]) => name)).not.toContain("agent_stranger_approve");

  const plainApprove = await handleMatrixDomain(
    new Request(`https://api.example/api/matrix/v1/agents/${agent}/strangers/${sess}/approve`, {
      method: "POST",
      headers: { authorization: "Bearer test-only", "content-type": "application/json" },
      body: JSON.stringify({}),
    }),
    { kind: "agent", id: agent, action: "strangers-approve", sessionId: sess },
  );
  expect(plainApprove.status).toBe(200);

  vi.stubEnv("ATUM_MATRIX_STRANGER_PROMOTION_ENABLED", "true");
  const promoteOn = await handleMatrixDomain(
    new Request(`https://api.example/api/matrix/v1/agents/${agent}/strangers/${sess}/approve`, {
      method: "POST",
      headers: { authorization: "Bearer test-only", "content-type": "application/json" },
      body: JSON.stringify({ promoteToGuest: true, monthlyMicroUsd: 500_000 }),
    }),
    { kind: "agent", id: agent, action: "strangers-approve", sessionId: sess },
  );
  expect(promoteOn.status).toBe(200);

  // W0-3: Participant caller targeting non-participant owner -> 403 public_agent_unavailable, zero room creation.
  state.strangerRoomStart.mockClear();
  const startNonParticipantOwner = await handleMatrixDomain(
    new Request("https://api.example/api/matrix/v1/public-agents/start", {
      method: "POST",
      headers: { authorization: "Bearer test-only", "content-type": "application/json" },
      body: JSON.stringify({ handle: "other_bot" }),
    }),
    "public-agent-start",
  );
  expect(startNonParticipantOwner.status).toBe(403);
  expect(await startNonParticipantOwner.json()).toEqual({ error: "matrix_403", details: { reason: "public_agent_unavailable" } });
  expect(state.strangerRoomStart).not.toHaveBeenCalled();
});
