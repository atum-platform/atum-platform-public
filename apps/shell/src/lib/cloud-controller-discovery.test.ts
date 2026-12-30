import assert from "node:assert/strict";
import { test } from "node:test";
import { credentialDigest } from "./cloud-execution-authority.ts";
import { matrixCloudController } from "./matrix-cloud-controller.ts";
import type { MasAuthority, MatrixAppWorkspace, Rpc } from "./matrix-authority.ts";

const controller = "21400000-0000-4000-8000-000000000001";
const executor = "21400000-0000-4000-8000-000000000002";
const owner = "21400000-0000-4000-8000-000000000003";
const agent = "21400000-0000-4000-8000-000000000004";
const assistant = "21400000-0000-4000-8000-000000000005";
const offer = "21400000-0000-4000-8000-000000000006";
const entitlement = "21400000-0000-4000-8000-000000000007";
const issuer = "https://mas.test/";
const token = "s".repeat(43);

const storeCatalog = {
  items: [{
    itemId: "skill/research", kind: "skill", title: { vi: "Nghiên cứu" },
    summary: { vi: "Tóm tắt" }, description: { vi: "Mô tả công khai" },
    tryPrompt: { vi: "Thử kỹ năng" }, needs: [], glyph: "✦", accent: "#204060",
    featured: true, sortOrder: 1,
    offer: { id: offer, version: 7, priceMicroProtons: 50_000_000, renewalPriceMicroProtons: 50_000_000,
      scope: "agent", billingInterval: "month", delivery: "cloud" },
    privateInstructions: "must never cross the discovery boundary",
  }],
};
const inventory = { entitlements: [{
  id: entitlement, itemId: "skill/research", kind: "skill", state: "active", assistantId: assistant,
  delivery: "cloud", grantedAt: "2026-10-11T00:00:00.000Z", subscription: null,
}] };
const appCatalog = { profile: "atum.app-catalog/1", apps: [] };

function request(catalog: "store" | "apps", options: { headers?: Record<string, string>; query?: string } = {}) {
  return new Request(`https://api.test/api/matrix/v1/cloud/controller/executors/${executor}/discovery/${catalog}${options.query ?? ""}`, {
    headers: { authorization: `Bearer ${token}`, "x-atum-controller": controller, ...options.headers },
  });
}

function fixture(options: { apps?: MatrixAppWorkspace; revokeAfterCatalog?: boolean; revokeMasAfterCatalog?: boolean } = {}) {
  const calls: string[] = [];
  const sent: Array<{ method: string; path: string; query: string; body: unknown; authorization: string | null; cookie: string | null }> = [];
  const appCalls: Array<{ resource: unknown; input: unknown }> = [];
  const state = {
    enabled: true,
    allowed: true,
    binding: { kind: "cloud", issuer, ownerPrincipal: owner, agentPrincipal: agent, masUser: "AGENT", ownerMasUser: "OWNER", deviceId: "CLOUD" } as Record<string, unknown>,
    masStatus: { OWNER: "active", AGENT: "active" } as Record<string, string>,
    discovery: { agents: [{ agentPrincipal: agent, executor: "cloud", readiness: "ready", enrollment: { state: "active", trust: "trusted" } }] } as any,
  };
  const rpc: Rpc = async (name, args) => {
    calls.push(name);
    if (name === "cloud_controller_mas_binding") {
      assert.deepEqual(args, { p_controller: controller, p_executor: executor, p_credential_digest: credentialDigest(token) });
      return state.binding;
    }
    if (name === "cloud_execution_status") {
      assert.deepEqual(args, { p_owner: owner });
      return state.discovery;
    }
    throw new Error(`unexpected RPC ${name}`);
  };
  const mas: MasAuthority = {
    introspect: async () => { throw new Error("not used"); },
    agentUser: async () => { throw new Error("not used"); },
    session: async () => { throw new Error("not used"); },
    userStatus: async ({ issuer: actualIssuer, masUser }) => {
      assert.equal(actualIssuer, issuer);
      calls.push(`status:${masUser}`);
      return (state.masStatus[masUser] ?? "unknown") as "active";
    },
  };
  const transport = (async (url: string, init?: RequestInit) => {
    const parsed = new URL(url);
    sent.push({ method: init?.method ?? "GET", path: parsed.pathname, query: parsed.search, body: init?.body,
      authorization: new Headers(init?.headers).get("authorization"), cookie: new Headers(init?.headers).get("cookie") });
    assert.equal(parsed.origin, "https://market.test");
    assert.equal(parsed.search, "");
    assert.equal(init?.method, "GET");
    assert.equal(init?.body, undefined);
    if (parsed.pathname === "/atum-store/catalog") {
      if (options.revokeAfterCatalog) state.discovery.agents[0].enrollment.state = "revoked";
      if (options.revokeMasAfterCatalog) state.masStatus.OWNER = "locked";
      return Response.json(storeCatalog);
    }
    if (parsed.pathname === "/atum-store/entitlements") return Response.json(inventory);
    throw new Error(`unexpected Store path ${parsed.pathname}`);
  }) as typeof fetch;
  const apps: MatrixAppWorkspace | undefined = options.apps && (async (identity, resource, input) => {
    assert.deepEqual(identity, { principal: owner, issuer, subject: "OWNER" });
    appCalls.push({ resource, input });
    return options.apps!(identity, resource, input);
  });
  const handle = matrixCloudController({ issuer }, mas, rpc, () => state.enabled, () => state.allowed,
    { config: () => ({ origin: "https://market.test", key: "store-discovery-test-key-000000000" }), transport }, undefined, apps);
  return { state, calls, sent, appCalls, handle };
}

test("cloud Store discovery uses the canonical projector: fixed ownership capability, current offer and ownership only", async () => {
  const f = fixture();
  const response = await f.handle(request("store"), ["executors", executor, "discovery", "store"]);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "no-store");
  const value: any = await response.json();
  assert.deepEqual(value, {
    executorId: executor, agentPrincipal: agent, catalog: "store", result: {
      items: [{
        itemId: "skill/research", kind: "skill", title: { vi: "Nghiên cứu" }, summary: { vi: "Tóm tắt" },
        description: { vi: "Mô tả công khai" }, tryPrompt: { vi: "Thử kỹ năng" }, needs: [], glyph: "✦", accent: "#204060",
        featured: true, sortOrder: 1,
        offer: { id: offer, version: 7, priceMicroProtons: 50_000_000, renewalPriceMicroProtons: 50_000_000,
          scope: "agent", billingInterval: "month", delivery: "cloud" },
        ownership: { state: "owned", source: "purchase", assistantIds: [assistant], until: null },
      }],
    },
  });
  assert.equal(JSON.stringify(value).includes("privateInstructions"), false);
  assert.deepEqual(f.sent.map(({ method, path, query, body }) => ({ method, path, query, body })), [
    { method: "GET", path: "/atum-store/catalog", query: "", body: undefined },
    { method: "GET", path: "/atum-store/entitlements", query: "", body: undefined },
  ]);
  assert.ok(f.sent.every(entry => entry.authorization === null && entry.cookie === null));
  assert.deepEqual(f.calls, ["cloud_controller_mas_binding", "cloud_execution_status", "status:OWNER", "status:AGENT",
    "cloud_controller_mas_binding", "cloud_execution_status", "status:OWNER", "status:AGENT"]);
});

test("discovery admits only a live active, trusted cloud-agent enrollment", async () => {
  const cases: Array<[string, (f: ReturnType<typeof fixture>) => void, number, string?]> = [
    ["wrong executor", f => { f.state.discovery.agents[0].executor = "mac"; }, 403],
    ["offline readiness", f => { f.state.discovery.agents[0].readiness = "offline"; }, 403],
    ["inactive enrollment", f => { f.state.discovery.agents[0].enrollment.state = "awaiting_trust"; }, 403],
    ["untrusted enrollment", f => { f.state.discovery.agents[0].enrollment.trust = "pending"; }, 403],
    ["missing agent row", f => { f.state.discovery.agents = []; }, 403],
    ["malformed status source", f => { f.state.discovery = {}; }, 503, "store_unavailable"],
  ];
  for (const [name, arrange, status, reason] of cases) {
    const f = fixture(); arrange(f);
    const response = await f.handle(request("store"), ["executors", executor, "discovery", "store"]);
    assert.equal(response.status, status, name);
    assert.deepEqual(await response.json(), { error: `matrix_${status}`, ...(reason ? { details: { reason } } : {}) }, name);
    assert.deepEqual(f.sent, [], name);
  }
  // A cloud agent that is executing another ordinary turn remains live; "busy" is
  // not an enrollment revocation and must not be misreported as unavailable.
  const busy = fixture();
  busy.state.discovery.agents[0].readiness = "busy";
  const response = await busy.handle(request("store"), ["executors", executor, "discovery", "store"]);
  assert.equal(response.status, 200);
});

test("owner readers, inactive or unknown MAS participants, and non-allowlisted owners cannot discover", async () => {
  const cases: Array<[string, (f: ReturnType<typeof fixture>) => void, number, string?]> = [
    ["owner reader", f => { f.state.binding = { ...f.state.binding, kind: "owner_reader", agentPrincipal: null }; }, 403],
    ["owner allowlist", f => { f.state.allowed = false; }, 403],
    ["locked owner MAS participant", f => { f.state.masStatus.OWNER = "locked"; }, 403],
    ["deactivated agent MAS participant", f => { f.state.masStatus.AGENT = "deactivated"; }, 403],
    ["unknown agent MAS participant", f => { f.state.masStatus.AGENT = "unknown"; }, 503, "binding_invalid"],
  ];
  for (const [name, arrange, status, reason] of cases) {
    const f = fixture(); arrange(f);
    const response = await f.handle(request("store"), ["executors", executor, "discovery", "store"]);
    assert.equal(response.status, status, name);
    assert.deepEqual(await response.json(), { error: `matrix_${status}`, ...(reason ? { details: { reason } } : {}) }, name);
    assert.deepEqual(f.sent, [], name);
  }
});

test("the controller rechecks binding and enrollment after the public read, so a mid-read revocation cannot reply", async () => {
  const f = fixture({ revokeAfterCatalog: true });
  const response = await f.handle(request("store"), ["executors", executor, "discovery", "store"]);
  assert.equal(response.status, 403);
  assert.deepEqual(await response.json(), { error: "matrix_403" });
  assert.deepEqual(f.sent.map(entry => entry.path).sort(), ["/atum-store/catalog", "/atum-store/entitlements"]);
  assert.deepEqual(f.calls, ["cloud_controller_mas_binding", "cloud_execution_status", "status:OWNER", "status:AGENT",
    "cloud_controller_mas_binding", "cloud_execution_status"]);
});

test("a MAS participant revoked during the catalog read cannot receive the result", async () => {
  const f = fixture({ revokeMasAfterCatalog: true });
  const response = await f.handle(request("store"), ["executors", executor, "discovery", "store"]);
  assert.equal(response.status, 403);
  assert.deepEqual(await response.json(), { error: "matrix_403" });
});

test("the discovery route refuses query, body, forged browser authority, and caller-supplied principal before catalog work", async () => {
  for (const [name, req] of [
    ["query", request("store", { query: "?owner=forged" })],
    ["origin", request("store", { headers: { origin: "https://evil.test" } })],
    ["cookie", request("store", { headers: { cookie: "session=forged" } })],
    ["principal", request("store", { headers: { "x-atum-principal": owner } })],
  ] as const) {
    const f = fixture();
    const response = await f.handle(req, ["executors", executor, "discovery", "store"]);
    assert.equal(response.status, name === "query" ? 400 : 401, name);
    assert.deepEqual(f.sent, [], name);
    assert.deepEqual(f.calls, [], name);
  }
  const f = fixture();
  const body = {
    method: "GET", url: request("store").url, headers: request("store").headers,
    body: new ReadableStream(), signal: AbortSignal.abort(),
  } as unknown as Request;
  const response = await f.handle(body, ["executors", executor, "discovery", "store"]);
  assert.equal(response.status, 400);
  assert.deepEqual(f.sent, []);
  assert.deepEqual(f.calls, []);
});

test("Apps discovery only reads the existing Apps catalog; it never launches, and an unconfigured adapter is explicitly unavailable", async () => {
  const apps: MatrixAppWorkspace = async (_owner, resource, input) => {
    assert.equal(resource, "apps");
    assert.equal(input, null);
    return structuredClone(appCatalog);
  };
  const f = fixture({ apps });
  const response = await f.handle(request("apps"), ["executors", executor, "discovery", "apps"]);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { executorId: executor, agentPrincipal: agent, catalog: "apps", result: appCatalog });
  assert.deepEqual(f.appCalls, [{ resource: "apps", input: null }]);
  assert.deepEqual(f.sent, []);

  const missing = fixture();
  const unavailable = await missing.handle(request("apps"), ["executors", executor, "discovery", "apps"]);
  assert.equal(unavailable.status, 503);
  assert.deepEqual(await unavailable.json(), { error: "matrix_503", details: { reason: "not_configured" } });
  assert.deepEqual(missing.appCalls, []);
  assert.deepEqual(missing.sent, []);
});
