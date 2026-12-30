// @vitest-environment node
import { afterEach, expect, it, vi } from "vitest";
import { MAS_SITE_CONFIG_CACHE_TTL_MS, masAuthority, matrixDomainHandler, type MatrixAuthorityConfig } from "../matrix-authority";
import { masOperation } from "../mas-transport";
const config: MatrixAuthorityConfig = { issuer: "https://mas.example/", nativeClientId: "native",
  introspectionClientId: "reader", introspectionClientSecret: "test-reader", operatorClientId: "operator", operatorClientSecret: "test-operator",
  adminBaseUrl: "https://admin.example/", adminAccess: { clientId: "test-access-id", clientSecret: "test-access-secret" },
  roomVerifierAccessToken: "test-synapse-admin-token" };
afterEach(() => { vi.unstubAllGlobals(); vi.restoreAllMocks(); });
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });
function transport(fail = false) {
  const calls: Array<{ url: string; init: RequestInit }> = [];
  vi.stubGlobal("fetch", vi.fn(async (input: string | URL, init: RequestInit = {}) => {
    const url = String(input); calls.push({ url, init });
    if (url.endsWith("/.well-known/openid-configuration")) return json({ issuer: config.issuer,
      token_endpoint: `${config.issuer}oauth2/token`, introspection_endpoint: `${config.issuer}oauth2/introspect` });
    if (url.endsWith("/oauth2/introspect")) return json({ active: true });
    if (url.endsWith("/oauth2/token")) return json({ access_token: "test-admin-token", token_type: "Bearer", expires_in: 60 });
    if (fail) return json({ error: "provider private detail" }, 503);
    if (url.endsWith("/revoke")) return new Response(null, { status: 204 });
    return json({ data: { id: "Session132", attributes: { access_token: "test-agent-token", expires_at: new Date(Date.now() + 3600000).toISOString() } } });
  }));
  return calls;
}
it("uses maintained OIDC introspection and distinct confidential credentials, no active-token cache", async () => {
  const calls = transport(); const mas = masAuthority(config);
  await mas.introspect("test-domain-token"); await mas.introspect("test-domain-token");
  expect(calls.filter(c => c.url.endsWith("/oauth2/introspect"))).toHaveLength(2);
  const inspect = calls.find(c => c.url.endsWith("/oauth2/introspect"))!;
  const basic = new Headers(inspect.init.headers).get("authorization")!;
  expect(decodeURIComponent(Buffer.from(basic.slice("Basic ".length), "base64").toString())).toBe("reader:test-reader");
  expect(String(inspect.init.body)).toContain("token=test-domain-token");
});
it("creates/rotates/revokes one scoped MAS personal session with a bounded reused admin grant and no redirects", async () => {
  const calls = transport(); const mas = masAuthority(config);
  const binding = { executorId: "executor132", masUser: "MasUser132", deviceId: "Device132", sessionId: "Session132" };
  await mas.session("create", binding); await mas.session("rotate", binding); await mas.session("revoke", binding);
  expect(calls.filter(c => c.url.endsWith("/oauth2/token"))).toHaveLength(1);
  const writes = calls.filter(c => c.url.includes("/api/admin/"));
  expect(writes.map(c => c.url)).toEqual([`${config.adminBaseUrl}api/admin/v1/personal-sessions`,
    `${config.adminBaseUrl}api/admin/v1/personal-sessions/Session132/regenerate`, `${config.adminBaseUrl}api/admin/v1/personal-sessions/Session132/revoke`]);
  expect(JSON.parse(String(writes[0]!.init.body))).toEqual({ actor_user_id: "MasUser132", human_name: "Atum Matrix executor executor132",
    expires_in: 3600, scope: "urn:matrix:org.matrix.msc2967.client:api:* urn:matrix:org.matrix.msc2967.client:device:Device132" });
  for (const write of writes) {
    expect(write.init.redirect).toBe("error"); expect(write.init.signal).toBeInstanceOf(AbortSignal);
    const headers = new Headers(write.init.headers);
    expect(headers.get("CF-Access-Client-Id")).toBe("test-access-id");
    expect(headers.get("CF-Access-Client-Secret")).toBe("test-access-secret");
    expect(headers.get("Authorization")).toBe("Bearer test-admin-token");
  }
  await mas.introspect("test-human-token");
  for (const call of calls.filter(c => !c.url.includes("/api/admin/"))) {
    expect(new URL(call.url).origin).toBe(new URL(config.issuer).origin);
    expect(new Headers(call.init.headers).has("CF-Access-Client-Id")).toBe(false);
    expect(new Headers(call.init.headers).has("CF-Access-Client-Secret")).toBe(false);
  }
});
it("omits Access headers for a private admin origin without an Access policy", async () => {
  const calls = transport();
  const { adminAccess: _access, ...privateConfig } = config;
  await masAuthority(privateConfig).session("revoke", { sessionId: "Session132" });
  const write = calls.find(c => c.url.includes("/api/admin/"))!;
  expect(new Headers(write.init.headers).has("CF-Access-Client-Secret")).toBe(false);
});
it("does not replay a failed provider write or disclose upstream bodies", async () => {
  const calls = transport(true);
  await expect(masAuthority(config).session("create", { executorId: "e", masUser: "m", deviceId: "d" })).rejects.toThrow("matrix_503");
  expect(calls.filter(c => c.url.includes("/api/admin/"))).toHaveLength(1);
});
function revokeConflict(body: unknown, readStatus = 200, writeStatus = 409) {
  const calls = transport(); const underlying = globalThis.fetch;
  vi.stubGlobal("fetch", async (url: string | URL, init: RequestInit) => {
    if (String(url).includes("/api/admin/")) {
      calls.push({ url: String(url), init });
      return json(init.method === "POST" ? { errors: [{ title: "private upstream detail" }] } : body,
        init.method === "POST" ? writeStatus : readStatus);
    }
    return underlying(url, init);
  });
  return calls;
}
const revokedSession = { type: "personal-session", id: "Session132", attributes: { revoked_at: "2026-09-30T10:46:20.876490Z" } };
it("reads one exact personal-session terminal state for the recovery operator", async () => {
  const revoked = revokeConflict({ data: revokedSession });
  await expect(masAuthority(config).personalSessionStatus!("Session132")).resolves.toBe("revoked");
  expect(revoked.filter(c => c.url.includes("/api/admin/"))).toMatchObject([
    { url: `${config.adminBaseUrl}api/admin/v1/personal-sessions/Session132`, init: { method: "GET" } },
  ]);

  revokeConflict({ data: { ...revokedSession, attributes: { revoked_at: null } } });
  await expect(masAuthority(config).personalSessionStatus!("Session132")).resolves.toBe("active");
});
it("refuses malformed or mismatched personal-session status reads", async () => {
  for (const data of [{ ...revokedSession, id: "OTHER" }, { ...revokedSession, attributes: {} }]) {
    revokeConflict({ data });
    await expect(masAuthority(config).personalSessionStatus!("Session132")).rejects.toThrow("matrix_503");
  }
  const calls = transport();
  await expect(masAuthority(config).personalSessionStatus!("../OTHER")).rejects.toThrow("matrix_503");
  expect(calls.filter(c => c.url.includes("/api/admin/"))).toHaveLength(0);
});
it("confirms an exact already-revoked session after conflict, without replaying the write", async () => {
  const calls = revokeConflict({ data: revokedSession });
  expect(await masAuthority(config).session("revoke", { sessionId: "Session132" })).toBeNull();
  const admin = calls.filter(c => c.url.includes("/api/admin/"));
  expect(admin.map(c => [c.init.method, c.url])).toEqual([
    ["POST", `${config.adminBaseUrl}api/admin/v1/personal-sessions/Session132/revoke`],
    ["GET", `${config.adminBaseUrl}api/admin/v1/personal-sessions/Session132`],
  ]);
  expect(admin[1]!.init.body).toBeUndefined();
  expect(admin[1]!.init.redirect).toBe("error");
  expect(admin[1]!.init.signal).toBeInstanceOf(AbortSignal);
  expect(new Headers(admin[1]!.init.headers).get("CF-Access-Client-Secret")).toBe("test-access-secret");
  expect(calls.filter(c => c.url.endsWith("/oauth2/token"))).toHaveLength(1);
});
it("refuses unconfirmed conflicts, active sessions and malformed or mismatched confirmation resources", async () => {
  for (const data of [
    { ...revokedSession, id: "OTHER" }, { ...revokedSession, type: "user" },
    { ...revokedSession, attributes: {} }, { ...revokedSession, attributes: [] },
    ...[null, false, "invalid", "2026-02-30T00:00:00Z", "2026-09-30T24:00:00Z"].map(revoked_at =>
      ({ ...revokedSession, attributes: { revoked_at } })),
  ]) {
    const calls = revokeConflict({ data });
    await expect(masAuthority(config).session("revoke", { sessionId: "Session132" })).rejects.toThrow("matrix_503");
    expect(calls.filter(c => c.url.endsWith("/revoke"))).toHaveLength(1);
  }
  for (const [body, status] of [[{ data: revokedSession }, 404], [{ data: revokedSession }, 503],
    ["x".repeat(20000), 200]] as const) {
    revokeConflict(body, status);
    await expect(masAuthority(config).session("revoke", { sessionId: "Session132" })).rejects.toThrow("matrix_503");
  }
});
it("does not reinterpret missing sessions or rotation/create conflicts as revocation", async () => {
  for (const action of ["create", "rotate", "revoke"] as const) {
    const calls = revokeConflict({ data: revokedSession }, 200, action === "revoke" ? 404 : 409);
    await expect(masAuthority(config).session(action, { sessionId: "Session132", masUser: "MasUser132", deviceId: "Device132" }))
      .rejects.toThrow("matrix_503");
    expect(calls.filter(c => c.url.includes("/api/admin/"))).toHaveLength(1);
  }
});
it("pins session identifiers before either revoke or confirmation can reach an admin path", async () => {
  for (const sessionId of ["../human", "Session132/../OTHER", "Session132?x=y", "", null, 42]) {
    for (const action of ["rotate", "revoke"] as const) {
      const calls = transport();
      await expect(masAuthority(config).session(action, { sessionId })).rejects.toThrow("matrix_503");
      expect(calls.filter(c => c.url.includes("/api/admin/"))).toHaveLength(0);
    }
  }
});
function agentAdmin(options: { create?: number; user?: Record<string, unknown>; serverName?: unknown; omitExpiresIn?: boolean } = {}) {
  const calls: Array<{ url: string; init: RequestInit }> = [];
  const user = { username: "agent-0123456789abcdef0123", created_at: "2026-09-26T00:00:00Z", locked_at: null,
    deactivated_at: null, admin: false, legacy_guest: false, ...options.user };
  vi.stubGlobal("fetch", vi.fn(async (input: string | URL, init: RequestInit = {}) => {
    const url = String(input); calls.push({ url, init });
    if (url.endsWith("/.well-known/openid-configuration")) return json({ issuer: config.issuer, token_endpoint: `${config.issuer}oauth2/token` });
    if (url.endsWith("/oauth2/token")) return json({ access_token: "test-admin-token", token_type: "Bearer",
      ...(options.omitExpiresIn ? {} : { expires_in: 60 }) });
    if (url.endsWith("/api/admin/v1/site-config")) return json({ server_name: options.serverName ?? "atum.example" });
    if (url.endsWith("/api/admin/v1/users") && (options.create ?? 201) !== 201) return json({ errors: [{ title: "private" }] }, options.create);
    return json({ data: { type: "user", id: "01MASAGENT", attributes: user } }, url.endsWith("/api/admin/v1/users") ? 201 : 200);
  }));
  return calls;
}
it("creates the reserved agent as a passwordless user named Atum (0192) and derives its Matrix ID from MAS", async () => {
  const calls = agentAdmin();
  expect(await masAuthority(config).agentUser("agent-0123456789abcdef0123"))
    .toEqual({ id: "01MASAGENT", matrixUser: "@agent-0123456789abcdef0123:atum.example" });
  const admin = calls.filter(c => c.url.includes("/api/admin/"));
  expect(admin.map(c => c.url)).toEqual([`${config.adminBaseUrl}api/admin/v1/site-config`, `${config.adminBaseUrl}api/admin/v1/users`]);
  expect(JSON.parse(String(admin[1]!.init.body))).toEqual({ username: "agent-0123456789abcdef0123", displayname: "Atum" });
  for (const call of admin) {
    expect(call.init.redirect).toBe("error");
    expect(new Headers(call.init.headers).get("CF-Access-Client-Id")).toBe("test-access-id");
    expect(new Headers(call.init.headers).get("Authorization")).toBe("Bearer test-admin-token");
  }
});
it("after an interrupted create, finds the same reserved user instead of making another", async () => {
  const calls = agentAdmin({ create: 409 });
  expect((await masAuthority(config).agentUser("agent-0123456789abcdef0123")).id).toBe("01MASAGENT");
  expect(calls.at(-1)?.url).toBe(`${config.adminBaseUrl}api/admin/v1/users/by-username/agent-0123456789abcdef0123`);
  expect(calls.at(-1)?.init.method).toBe("GET");
});
it("refuses anything but an active, non-admin user with exactly the reserved name", async () => {
  for (const user of [{ admin: true }, { locked_at: "2026-09-26T00:00:00Z" }, { deactivated_at: "2026-09-26T00:00:00Z" }, { username: "agent-ffffffffffffffffffff" }]) {
    agentAdmin({ create: 409, user });
    await expect(masAuthority(config).agentUser("agent-0123456789abcdef0123")).rejects.toThrow();
  }
  for (const serverName of ["", "bad/name", 42]) {
    agentAdmin({ serverName });
    await expect(masAuthority(config).agentUser("agent-0123456789abcdef0123")).rejects.toThrow();
  }
  agentAdmin({ create: 400 });
  await expect(masAuthority(config).agentUser("agent-0123456789abcdef0123")).rejects.toThrow();
  const calls = agentAdmin();
  for (const name of ["minh", "agent-XYZ", "agent-0123456789abcdef0123/../x", "@agent-0123456789abcdef0123:x"])
    await expect(masAuthority(config).agentUser(name)).rejects.toThrow();
  expect(calls.filter(c => c.url.includes("/api/admin/"))).toHaveLength(0);
});

it("reads fresh exact-user status with a bounded reused operator grant, transport and issuer pin", async () => {
  const calls = agentAdmin(); const mas = masAuthority(config);
  const binding = { issuer: config.issuer, masUser: "01MASAGENT" };
  expect(await mas.userStatus(binding)).toBe("active");
  expect(await mas.userStatus(binding)).toBe("active");
  expect(calls.filter(c => c.url.endsWith("/oauth2/token"))).toHaveLength(1);
  const reads = calls.filter(c => c.url.includes("/api/admin/"));
  expect(reads.map(c => c.url)).toEqual(Array(2).fill(`${config.adminBaseUrl}api/admin/v1/users/01MASAGENT`));
  for (const read of reads) {
    expect(read.init.method).toBe("GET"); expect(read.init.body).toBeUndefined();
    expect(read.init.redirect).toBe("error"); expect(read.init.signal).toBeInstanceOf(AbortSignal);
    expect(new Headers(read.init.headers).get("Authorization")).toBe("Bearer test-admin-token");
    expect(new Headers(read.init.headers).get("CF-Access-Client-Secret")).toBe("test-access-secret");
  }
  for (const user of [{ locked_at: "2026-09-30T00:00:00Z" }, { deactivated_at: "2026-09-30T00:00:00Z" },
    { locked_at: "2026-09-30T00:00:00Z", deactivated_at: "2026-09-30T00:00:00Z" }]) {
    agentAdmin({ user });
    expect(await masAuthority(config).userStatus(binding)).toBe(user.deactivated_at ? "deactivated" : "locked");
  }
  const noCalls = agentAdmin();
  for (const bad of [{ ...binding, issuer: "https://foreign.example/" }, { ...binding, masUser: "../human" }])
    await expect(masAuthority(config).userStatus(bad)).rejects.toThrow("matrix_503");
  expect(noCalls).toHaveLength(0);
});
it("coalesces concurrent status reads into one grant while every MAS user read remains fresh", async () => {
  const calls = agentAdmin(); const mas = masAuthority(config);
  const binding = { issuer: config.issuer, masUser: "01MASAGENT" };
  await expect(Promise.all([mas.userStatus(binding), mas.userStatus(binding)])).resolves.toEqual(["active", "active"]);
  expect(calls.filter(c => c.url.endsWith("/oauth2/token"))).toHaveLength(1);
  expect(calls.filter(c => c.url.endsWith("/api/admin/v1/users/01MASAGENT"))).toHaveLength(2);
});
it("refreshes the operator grant before its bounded reuse window expires", async () => {
  const calls = agentAdmin(); const mas = masAuthority(config);
  const clock = { now: 1_000_000 };
  vi.spyOn(Date, "now").mockImplementation(() => clock.now);
  const binding = { issuer: config.issuer, masUser: "01MASAGENT" };
  await mas.userStatus(binding);
  clock.now += 50_001; // expires_in 60s minus the 10s safety margin.
  await mas.userStatus(binding);
  expect(calls.filter(c => c.url.endsWith("/oauth2/token"))).toHaveLength(2);
});
it("does not retain a grant when MAS omits its expiry", async () => {
  const calls = agentAdmin({ omitExpiresIn: true }); const mas = masAuthority(config);
  const binding = { issuer: config.issuer, masUser: "01MASAGENT" };
  await mas.userStatus(binding); await mas.userStatus(binding);
  expect(calls.filter(c => c.url.endsWith("/oauth2/token"))).toHaveLength(2);
});
function roomState(stateStatus = 200, errorBody: unknown = { errcode: "M_NOT_FOUND" }) {
  const synapseFetch = vi.fn(async (input: RequestInfo | URL, init: RequestInit = {}) => {
    return stateStatus === 200
      ? json({ state: [{ type: "m.room.create", state_key: "", sender: "@owner:atum.test", content: {} }] })
      : json(errorBody, stateStatus);
  });
  return synapseFetch;
}
it("reads only room state with the pre-provisioned verifier bearer and existing Access pair", async () => {
  const providerCalls = transport();
  const synapseFetch = roomState();
  const state = await masAuthority(config, { synapseFetch }).synapseRoomState!("!room:atum.test");
  expect(state).toMatchObject({ state: expect.any(Array) });
  expect(synapseFetch).toHaveBeenCalledOnce();
  const [url, init] = synapseFetch.mock.calls[0]!;
  const requestInit = init!;
  expect(String(url)).toBe("https://admin.example/_synapse/admin/v1/rooms/!room%3Aatum.test/state");
  expect(requestInit.method).toBe("GET");
  expect(requestInit.body).toBeUndefined();
  expect(requestInit.redirect).toBe("error");
  expect(new Headers(requestInit.headers).get("authorization")).toBe("Bearer test-synapse-admin-token");
  expect(new Headers(requestInit.headers).get("CF-Access-Client-Id")).toBe("test-access-id");
  expect(new Headers(requestInit.headers).get("CF-Access-Client-Secret")).toBe("test-access-secret");
  expect(providerCalls).toEqual([]);
});
it("reads the exact event context on the same verifier bearer and refuses a foreign 404", async () => {
  const context = { start: "t9-1", end: "t10-2", event: { event_id: "$e:atum.test", room_id: "!room:atum.test" },
    events_before: [], events_after: [], state: [] };
  const synapseFetch = vi.fn(async (input: RequestInfo | URL, _init: RequestInit = {}) => {
    const url = String(input);
    if (url.includes("/context/%24e%3Aatum.test")) return json(context);
    return json({ errcode: "M_NOT_FOUND" }, 404);
  });
  const read = masAuthority(config, { synapseFetch }).synapseRoomEvent!("!room:atum.test", "$e:atum.test");
  await expect(read).resolves.toEqual(context);
  const [url, init] = synapseFetch.mock.calls[0]!;
  expect(String(url)).toBe("https://admin.example/_synapse/admin/v1/rooms/!room%3Aatum.test/context/%24e%3Aatum.test?limit=0");
  expect(init!.method).toBe("GET");
  expect(new Headers(init!.headers).get("authorization")).toBe("Bearer test-synapse-admin-token");
  await expect(masAuthority(config, { synapseFetch }).synapseRoomEvent!("!room:atum.test", "$missing:atum.test"))
    .resolves.toBeNull();
  const catchAll = vi.fn(async () => json({ error: "cloudflared catch-all" }, 404));
  await expect(masAuthority(config, { synapseFetch: catchAll }).synapseRoomEvent!("!room:atum.test", "$e:atum.test"))
    .rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  const { roomVerifierAccessToken: _token, ...withoutToken } = config;
  const notCalled = vi.fn();
  await expect(masAuthority(withoutToken, { synapseFetch: notCalled }).synapseRoomEvent!("!room:atum.test", "$e:atum.test"))
    .rejects.toMatchObject({ status: 503, reason: "not_configured" });
  expect(notCalled).not.toHaveBeenCalled();
});
it("returns no room only for a Synapse M_NOT_FOUND 404 and refuses a missing verifier secret before I/O", async () => {
  const missing = roomState(404);
  await expect(masAuthority(config, { synapseFetch: missing }).synapseRoomState!("!room:atum.test")).resolves.toBeNull();
  for (const body of [{ errcode: "M_UNKNOWN" }, {}, { error: "cloudflared catch-all" }]) {
    const other404 = roomState(404, body);
    await expect(masAuthority(config, { synapseFetch: other404 }).synapseRoomState!("!room:atum.test"))
      .rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  }
  const text404 = vi.fn(async () => new Response("404 page not found", { status: 404 }));
  await expect(masAuthority(config, { synapseFetch: text404 }).synapseRoomState!("!room:atum.test"))
    .rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  const { roomVerifierAccessToken: _token, ...withoutToken } = config;
  const notCalled = roomState();
  await expect(masAuthority(withoutToken, { synapseFetch: notCalled }).synapseRoomState!("!room:atum.test"))
    .rejects.toMatchObject({ status: 503, reason: "not_configured" });
  expect(notCalled).not.toHaveBeenCalled();
});
it("canaries the same room-state read and exposes only credential refusal", async () => {
  await expect(masAuthority(config, { synapseFetch: roomState() }).synapseRoomCanary!("!room:atum.test"))
    .resolves.toBe("ok");
  await expect(masAuthority(config, { synapseFetch: roomState(404) }).synapseRoomCanary!("!room:atum.test"))
    .resolves.toBe("room_not_found");
  for (const status of [401, 403]) {
    await expect(masAuthority(config, { synapseFetch: roomState(status, { errcode: "M_FORBIDDEN" }) })
      .synapseRoomCanary!("!room:atum.test")).resolves.toBe("credential_refused");
    await expect(masAuthority(config, { synapseFetch: roomState(status, { errcode: "M_FORBIDDEN" }) })
      .synapseRoomState!("!room:atum.test")).rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  }
});
it("invalidates an unauthorized operator grant without replaying the write", async () => {
  const calls: Array<{ url: string; init: RequestInit }> = []; let grants = 0;
  vi.stubGlobal("fetch", vi.fn(async (input: string | URL, init: RequestInit = {}) => {
    const url = String(input); calls.push({ url, init });
    if (url.endsWith("/.well-known/openid-configuration")) return json({ issuer: config.issuer,
      token_endpoint: `${config.issuer}oauth2/token` });
    if (url.endsWith("/oauth2/token")) return json({ access_token: `test-admin-token-${++grants}`, token_type: "Bearer", expires_in: 60 });
    if (url.endsWith("/api/admin/v1/personal-sessions")) return json({ error: "expired" }, 401);
    if (url.endsWith("/api/admin/v1/users/01MASAGENT")) return json({ data: { type: "user", id: "01MASAGENT",
      attributes: { locked_at: null, deactivated_at: null } } });
    throw new Error(`unexpected route ${url}`);
  }));
  const mas = masAuthority(config);
  await expect(mas.session("create", { executorId: "executor132", masUser: "MasUser132", deviceId: "Device132" })).rejects.toThrow("matrix_503");
  expect(calls.filter(c => c.url.endsWith("/oauth2/token"))).toHaveLength(1);
  expect(calls.filter(c => c.url.endsWith("/api/admin/v1/personal-sessions"))).toHaveLength(1);
  await expect(mas.userStatus({ issuer: config.issuer, masUser: "01MASAGENT" })).resolves.toBe("active");
  expect(calls.filter(c => c.url.endsWith("/oauth2/token"))).toHaveLength(2);
  expect(calls.filter(c => c.url.endsWith("/api/admin/v1/personal-sessions"))).toHaveLength(1);
});
it("missing, malformed, oversized or mismatched user resources and upstream failures never mean active", async () => {
  const binding = { issuer: config.issuer, masUser: "01MASAGENT" };
  for (const user of [{ locked_at: undefined }, { deactivated_at: undefined }, { locked_at: false },
    { locked_at: "" }, { locked_at: "invalid" }, { locked_at: "2026-09-30" }, { locked_at: "2026-02-30T00:00:00Z" },
    { locked_at: "2026-09-30T24:00:00Z" }, { deactivated_at: {} }]) {
    agentAdmin({ user });
    await expect(masAuthority(config).userStatus(binding)).rejects.toThrow("matrix_503");
  }
  for (const body of [{ data: { type: "user", id: "OTHER", attributes: { locked_at: null, deactivated_at: null } } },
    { data: { type: "session", id: binding.masUser, attributes: { locked_at: null, deactivated_at: null } } },
    { data: { type: "user", id: binding.masUser, attributes: [] } }, { error: "private detail" }, "x".repeat(20000)]) {
    agentAdmin(); const underlying = globalThis.fetch;
    vi.stubGlobal("fetch", async (url: string | URL, init: RequestInit) => String(url).includes("/api/admin/") ? json(body) : underlying(url, init));
    await expect(masAuthority(config).userStatus(binding)).rejects.toThrow("matrix_503");
  }
  for (const status of [302, 404, 503]) {
    agentAdmin(); const underlying = globalThis.fetch;
    vi.stubGlobal("fetch", async (url: string | URL, init: RequestInit) => String(url).includes("/api/admin/")
      ? json({ error: "private detail" }, status) : underlying(url, init));
    await expect(masAuthority(config).userStatus(binding)).rejects.toThrow("matrix_503");
  }
});

// Reliability R6: an idempotent MAS read repeats once after a quick transport failure, and every
// failure of it names a closed reason.
type ReadStep = "ok" | "network" | number;
function scriptedUserReads(script: ReadStep[], user: Record<string, unknown> = { type: "user", id: "01MASAGENT",
  attributes: { locked_at: null, deactivated_at: null } }, onRead?: () => void) {
  const calls: Array<{ url: string; init: RequestInit }> = []; let grants = 0, reads = 0;
  vi.stubGlobal("fetch", vi.fn(async (input: string | URL, init: RequestInit = {}) => {
    const url = String(input); calls.push({ url, init });
    if (url.endsWith("/.well-known/openid-configuration")) return json({ issuer: config.issuer, token_endpoint: `${config.issuer}oauth2/token` });
    if (url.endsWith("/oauth2/token")) return json({ access_token: `test-admin-token-${++grants}`, token_type: "Bearer", expires_in: 60 });
    if (url.endsWith("/api/admin/v1/users/01MASAGENT")) {
      onRead?.();
      const step = script[reads++] ?? "ok";
      if (step === "network") throw new TypeError("fetch failed: private detail");
      if (step === "ok") return json({ data: user });
      return json({ error: "private upstream detail" }, step);
    }
    throw new Error(`unexpected route ${url}`);
  }));
  return { calls, reads: () => calls.filter(c => c.url.endsWith("/api/admin/v1/users/01MASAGENT")), grants: () => grants };
}
const agentBinding = { issuer: config.issuer, masUser: "01MASAGENT" };
// The repeat goes out on its own connection in production; here it is the same fake the first try used.
const instant = { readRetryDelayMs: 0, freshFetch: (url: string | URL, init?: RequestInit) => globalThis.fetch(url, init) };

const emailMasUser = "01J00000000000000000000001";
const emailResource = { type: "user-email", id: "01J00000000000000000000002", attributes: {
  user_id: emailMasUser, email: "person@example.com", created_at: "2026-10-31T12:00:00Z",
} };
function emailAdmin(options: { resources?: unknown[]; count?: number; next?: string | null; locked?: boolean } = {}) {
  const resources = options.resources ?? [emailResource];
  const calls: string[] = [];
  vi.stubGlobal("fetch", vi.fn(async (input: string | URL) => {
    const url = String(input); calls.push(url);
    if (url.endsWith("/.well-known/openid-configuration")) return json({ issuer: config.issuer,
      token_endpoint: `${config.issuer}oauth2/token` });
    if (url.endsWith("/oauth2/token")) return json({ access_token: "test-admin-token", token_type: "Bearer", expires_in: 60 });
    if (url.includes("/api/admin/v1/user-emails?")) return json({ meta: { count: options.count ?? resources.length },
      data: resources, links: { self: "/api/admin/v1/user-emails", next: options.next ?? null } });
    if (url.endsWith(`/api/admin/v1/users/${emailMasUser}`)) return json({ data: { type: "user", id: emailMasUser,
      attributes: { username: "user-0123456789abcdef0123456789abcdef", locked_at: options.locked ? "2026-10-31T12:00:00Z" : null,
        deactivated_at: null } } });
    if (url.endsWith("/api/admin/v1/site-config")) return json({ server_name: "atumplatform.com" });
    throw new Error(`unexpected route ${url}`);
  }));
  return calls;
}

it("treats only a complete zero-count exact-email page as authoritative absence", async () => {
  const calls = emailAdmin({ resources: [] });
  await expect(masAuthority(config).emailByAddress!("none@example.com")).resolves.toEqual({ state: "absent" });
  expect(calls.some(url => url.includes("filter%5Bemail%5D=none%40example.com") && url.includes("count=true"))).toBe(true);
  for (const malformed of [
    { resources: [], count: 1 },
    { resources: [], next: "/api/admin/v1/user-emails?page[after]=x" },
    { resources: [emailResource, { ...emailResource, id: "01J00000000000000000000003" }], count: 2 },
  ]) {
    emailAdmin(malformed);
    await expect(masAuthority(config).emailByAddress!("person@example.com"))
      .rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  }
});

it("keeps a MAS list match unverified unless the narrow proof adapter attests it", async () => {
  emailAdmin();
  await expect(masAuthority(config).emailByAddress!("person@example.com")).resolves.toEqual({ state: "unverified" });
  emailAdmin();
  await expect(masAuthority(config, { verifiedEmailProof: () => "upstream_verified_claim" })
    .emailByAddress!("person@example.com")).resolves.toEqual({ state: "verified", email: "person@example.com",
      masUser: emailMasUser, matrixUser: "@user-0123456789abcdef0123456789abcdef:atumplatform.com",
      proof: "upstream_verified_claim" });
});

it("requires an active exact MAS user and complete ownership proof for claim facts", async () => {
  emailAdmin({ locked: true });
  await expect(masAuthority(config, { verifiedEmailProof: () => "password_registration" })
    .verifiedEmails!({ issuer: config.issuer, masUser: emailMasUser }))
    .rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  emailAdmin();
  await expect(masAuthority(config).verifiedEmails!({ issuer: config.issuer, masUser: emailMasUser }))
    .resolves.toEqual({ state: "unverified" });
  emailAdmin();
  await expect(masAuthority(config, { verifiedEmailProof: () => "password_registration" })
    .verifiedEmails!({ issuer: config.issuer, masUser: emailMasUser }))
    .resolves.toEqual({ state: "verified", facts: [{ email: "person@example.com", proof: "password_registration" }] });
});

it("repeats a user-status read once after a MAS 5xx, on the same operator grant", async () => {
  const t = scriptedUserReads([503, "ok"]);
  expect(await masAuthority(config, instant).userStatus(agentBinding)).toBe("active");
  expect(t.reads()).toHaveLength(2);
  expect(t.grants()).toBe(1);
  expect(t.reads().map(c => new Headers(c.init.headers).get("Authorization"))).toEqual(Array(2).fill("Bearer test-admin-token-1"));
  for (const read of t.reads()) { expect(read.init.method).toBe("GET"); expect(read.init.body).toBeUndefined(); }
});
it("repeats a user-status read once after a network error or timeout", async () => {
  const t = scriptedUserReads(["network", "ok"]);
  expect(await masAuthority(config, instant).userStatus(agentBinding)).toBe("active");
  expect(t.reads()).toHaveLength(2);
});
it("takes a fresh operator grant for the repeat when MAS no longer accepts the cached one", async () => {
  const t = scriptedUserReads([401, "ok"]);
  expect(await masAuthority(config, instant).userStatus(agentBinding)).toBe("active");
  expect(t.grants()).toBe(2);
  expect(t.reads().map(c => new Headers(c.init.headers).get("Authorization"))).toEqual(["Bearer test-admin-token-1", "Bearer test-admin-token-2"]);
});
it("gives up after exactly one repeat and says mas_unavailable", async () => {
  const t = scriptedUserReads([503, 503, "ok"]);
  await expect(masAuthority(config, instant).userStatus(agentBinding)).rejects.toMatchObject({ message: "matrix_503", status: 503, reason: "mas_unavailable" });
  expect(t.reads()).toHaveLength(2);
});
it("does not repeat an answer: a missing user is binding_invalid after one read", async () => {
  const t = scriptedUserReads([404, "ok"]);
  await expect(masAuthority(config, instant).userStatus(agentBinding)).rejects.toMatchObject({ status: 503, reason: "binding_invalid" });
  expect(t.reads()).toHaveLength(1);
});
it("does not repeat when MAS returns a different user than the one bound", async () => {
  const t = scriptedUserReads([], { type: "user", id: "OTHER", attributes: { locked_at: null, deactivated_at: null } });
  await expect(masAuthority(config, instant).userStatus(agentBinding)).rejects.toMatchObject({ status: 503, reason: "binding_invalid" });
  expect(t.reads()).toHaveLength(1);
});
it("does not repeat an unusable answer or a client error", async () => {
  const unusable = scriptedUserReads([], { type: "user", id: "01MASAGENT", attributes: { locked_at: "invalid", deactivated_at: null } });
  await expect(masAuthority(config, instant).userStatus(agentBinding)).rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  expect(unusable.reads()).toHaveLength(1);
  const refused = scriptedUserReads([400, "ok"]);
  await expect(masAuthority(config, instant).userStatus(agentBinding)).rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  expect(refused.reads()).toHaveLength(1);
});
it("does not repeat a read whose first try already used the operation's time budget (the Mac's lease call has 10 s)", async () => {
  const clock = { now: 1_000_000 };
  vi.spyOn(Date, "now").mockImplementation(() => clock.now);
  const t = scriptedUserReads([503, "ok"], undefined, () => { clock.now += 6_600; }); // 7 s budget, 0.5 s minimum for an attempt
  await expect(masAuthority(config, instant).userStatus(agentBinding)).rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  expect(t.reads()).toHaveLength(1);
});
it("rejects a binding for another issuer or a malformed MAS user before any request", async () => {
  const t = scriptedUserReads([]);
  for (const bad of [{ ...agentBinding, issuer: "https://foreign.example/" }, { ...agentBinding, masUser: "../human" }])
    await expect(masAuthority(config, instant).userStatus(bad)).rejects.toMatchObject({ status: 503, reason: "binding_invalid" });
  expect(t.calls).toHaveLength(0);
});
it("names mas_unavailable when discovery, introspection or the operator grant cannot reach MAS", async () => {
  vi.stubGlobal("fetch", vi.fn(async () => { throw new TypeError("fetch failed: private detail"); }));
  await expect(masAuthority(config, instant).introspect("test-domain-token")).rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  await expect(masAuthority(config, instant).userStatus(agentBinding)).rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  await expect(masAuthority(config, instant).session("create", { executorId: "e", masUser: "m", deviceId: "d" }))
    .rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
});
it("never repeats a provider write, whatever the failure", async () => {
  const calls = transport(true);
  await expect(masAuthority(config, instant).session("create", { executorId: "e", masUser: "m", deviceId: "d" }))
    .rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  await expect(masAuthority(config, instant).session("revoke", { sessionId: "Session132" })).rejects.toMatchObject({ status: 503 });
  expect(calls.filter(c => c.url.includes("/api/admin/") && c.init.method === "POST")).toHaveLength(2);
});
it("a late 401 for a superseded operator grant does not drop the grant that replaced it", async () => {
  let grants = 0, reads = 0, releaseLate!: () => void;
  const lateGate = new Promise<void>((resolve) => { releaseLate = resolve; });
  const used: string[] = [];
  vi.stubGlobal("fetch", vi.fn(async (input: string | URL, init: RequestInit = {}) => {
    const url = String(input);
    if (url.endsWith("/.well-known/openid-configuration")) return json({ issuer: config.issuer, token_endpoint: `${config.issuer}oauth2/token` });
    if (url.endsWith("/oauth2/token")) return json({ access_token: `test-admin-token-${++grants}`, token_type: "Bearer", expires_in: 60 });
    const read = ++reads; used.push(new Headers(init.headers).get("Authorization")!);
    const user = json({ data: { type: "user", id: "01MASAGENT", attributes: { locked_at: null, deactivated_at: null } } });
    if (read === 1 || read >= 4) { if (read === 4) { releaseLate(); await new Promise((resolve) => setTimeout(resolve, 20)); } return user; }
    if (read === 3) await lateGate; // the second concurrent read: its 401 arrives after the first read's retry got a new grant
    return json({ error: "expired" }, 401);
  }));
  const mas = masAuthority(config, instant);
  await mas.userStatus(agentBinding); // caches test-admin-token-1
  const both = await Promise.all([mas.userStatus(agentBinding), mas.userStatus(agentBinding)]);
  expect(both).toEqual(["active", "active"]);
  // One replacement grant served both retries; the stale 401 did not force a third.
  expect(grants).toBe(2);
  expect(used.filter((auth) => auth === "Bearer test-admin-token-1")).toHaveLength(3);
  expect(used.filter((auth) => auth === "Bearer test-admin-token-2")).toHaveLength(2);
});

it("reads one local user's joined rooms on the verifier bearer, none for an unknown user, and refuses anything else", async () => {
  const user = "@user-4c65a1b2c3d4e5f60718293a4b5c6d7e:atum.test";
  const synapseFetch = vi.fn(async (_input: RequestInfo | URL, _init: RequestInit = {}) =>
    json({ joined_rooms: ["!a:atum.test", "!b:atum.test"], total: 2 }));
  await expect(masAuthority(config, { synapseFetch }).synapseJoinedRooms!(user)).resolves.toEqual(["!a:atum.test", "!b:atum.test"]);
  const [url, init] = synapseFetch.mock.calls[0]!;
  expect(String(url)).toBe(`https://admin.example/_synapse/admin/v1/users/${encodeURIComponent(user)}/joined_rooms`);
  expect(init!.method).toBe("GET");
  expect(init!.redirect).toBe("error");
  expect(new Headers(init!.headers).get("authorization")).toBe("Bearer test-synapse-admin-token");
  expect(new Headers(init!.headers).get("CF-Access-Client-Id")).toBe("test-access-id");
  const unknown = vi.fn(async () => json({ errcode: "M_NOT_FOUND", error: "User not found" }, 404));
  await expect(masAuthority(config, { synapseFetch: unknown }).synapseJoinedRooms!(user)).resolves.toEqual([]);
  for (const body of [{ error: "cloudflared catch-all" }, { errcode: "M_UNKNOWN" }]) {
    const other = vi.fn(async () => json(body, 404));
    await expect(masAuthority(config, { synapseFetch: other }).synapseJoinedRooms!(user))
      .rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  }
  for (const bad of [{ joined_rooms: "!a:atum.test" }, { joined_rooms: [1] }, {}]) {
    const malformed = vi.fn(async () => json(bad));
    await expect(masAuthority(config, { synapseFetch: malformed }).synapseJoinedRooms!(user))
      .rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  }
  const refused = vi.fn(async () => json({ errcode: "M_FORBIDDEN" }, 403));
  await expect(masAuthority(config, { synapseFetch: refused }).synapseJoinedRooms!(user))
    .rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  const notCalled = vi.fn();
  await expect(masAuthority(config, { synapseFetch: notCalled }).synapseJoinedRooms!("not-a-user"))
    .rejects.toMatchObject({ status: 503, reason: "binding_invalid" });
  const { roomVerifierAccessToken: _token, ...withoutToken } = config;
  await expect(masAuthority(withoutToken, { synapseFetch: notCalled }).synapseJoinedRooms!(user))
    .rejects.toMatchObject({ status: 503, reason: "not_configured" });
  expect(notCalled).not.toHaveBeenCalled();
});

it.each([true, false])("routes signup room calls to the configured Matrix client origin (separate origin %s)", async separate => {
  const clientOrigin = separate ? "https://chat.example" : new URL(config.adminBaseUrl).origin;
  const owner = "@owner:test";
  const agent = "@assistant:test";
  const room = "!qa:test";
  const visited: string[] = [];
  const synapseFetch: typeof fetch = async (input, init) => {
    const url = new URL(String(input));
    expect(url.origin).toBe(clientOrigin);
    expect(init?.redirect).toBe("error");
    const headers = new Headers(init?.headers);
    expect(headers.get("CF-Access-Client-Id")).toBe(separate ? null : config.adminAccess!.clientId);
    expect(headers.get("CF-Access-Client-Secret")).toBe(separate ? null : config.adminAccess!.clientSecret);
    expect(headers.get("authorization")).toBe("Bearer agent-session");
    visited.push(url.pathname);
    if (url.pathname.includes("/directory/room/") || url.pathname.includes("/state/m.room.encryption")) return json({}, 404);
    if (url.pathname.endsWith("/createRoom")) return json({ room_id: room });
    if (url.pathname.endsWith("/joined_members")) return json({ joined: { [owner]: {}, [agent]: {} } });
    throw new Error("unexpected room request");
  };
  const authority = masAuthority({ ...config, ...(separate ? { profileBaseUrl: clientOrigin } : {}) }, { synapseFetch });
  vi.spyOn(authority, "userMatrixId").mockResolvedValue(owner);
  await expect(authority.ownerDirectRoom!({
    owner: { issuer: config.issuer, subject: "Owner1", principal: "00000000-0000-4000-8000-000000000001" },
    agent, token: "agent-session", deviceId: "ATUM_HERMES_00000000000040008000000000000002",
  })).resolves.toBe(room);
  expect(visited).toHaveLength(5);
});

it("ownerDirectRoom re-invites an unjoined owner on an existing room alias before creating a temporary owner session and joining", async () => {
  const owner = "@owner:test";
  const agent = "@assistant:test";
  const room = "!existing:test";
  const steps: string[] = [];
  let joined = false;
  const synapseFetch: typeof fetch = async (input, init) => {
    const url = new URL(String(input));
    const auth = new Headers(init?.headers).get("authorization");
    if (url.pathname.includes("/directory/room/")) {
      steps.push("directory");
      return json({ room_id: room });
    }
    if (url.pathname.includes("/state/m.room.encryption")) {
      steps.push("encryption");
      return json({}, 404);
    }
    if (url.pathname.endsWith("/joined_members")) {
      steps.push("joined_members");
      return json({ joined: joined ? { [owner]: {}, [agent]: {} } : { [agent]: {} } });
    }
    if (url.pathname.endsWith("/invite")) {
      steps.push("invite");
      expect(auth).toBe("Bearer agent-session");
      expect(JSON.parse(String(init?.body))).toEqual({ user_id: owner });
      return json({});
    }
    if (url.pathname.includes("/join/")) {
      steps.push("join");
      expect(auth).toBe("Bearer temp-owner-token");
      joined = true;
      return json({ room_id: room });
    }
    throw new Error(`unexpected ${url.pathname}`);
  };
  const authority = masAuthority(config, { synapseFetch });
  vi.spyOn(authority, "userMatrixId").mockResolvedValue(owner);
  const sessionSpy = vi.spyOn(authority, "session").mockImplementation(async (action) => {
    steps.push(`session:${action}`);
    if (action === "create") return { data: { id: "TempOwnerSession1", attributes: { access_token: "temp-owner-token" } } };
    return null;
  });
  await expect(authority.ownerDirectRoom!({
    owner: { issuer: config.issuer, subject: "Owner1", principal: "00000000-0000-4000-8000-000000000001" },
    agent, token: "agent-session", deviceId: "ATUM_HERMES_00000000000040008000000000000002",
  })).resolves.toBe(room);
  expect(steps).toEqual([
    "directory", "encryption", "joined_members", "invite", "session:create", "join", "session:revoke", "joined_members",
  ]);
  expect(sessionSpy).toHaveBeenCalledTimes(2);
  expect(sessionSpy).toHaveBeenLastCalledWith("revoke", { sessionId: "TempOwnerSession1" });
});

it("ownerDirectRoom handles already-in-room 403 on invite without creating a temporary owner session", async () => {
  const owner = "@owner:test";
  const agent = "@assistant:test";
  const room = "!raced:test";
  let memberReads = 0;
  const synapseFetch: typeof fetch = async (input) => {
    const url = new URL(String(input));
    if (url.pathname.includes("/directory/room/")) return json({ room_id: room });
    if (url.pathname.includes("/state/m.room.encryption")) return json({}, 404);
    if (url.pathname.endsWith("/joined_members")) {
      memberReads += 1;
      return json({ joined: memberReads === 1 ? { [agent]: {} } : { [owner]: {}, [agent]: {} } });
    }
    if (url.pathname.endsWith("/invite")) {
      return json({ errcode: "M_FORBIDDEN", error: `${owner} is already in the room.` }, 403);
    }
    throw new Error(`unexpected ${url.pathname}`);
  };
  const authority = masAuthority(config, { synapseFetch });
  vi.spyOn(authority, "userMatrixId").mockResolvedValue(owner);
  const sessionSpy = vi.spyOn(authority, "session");
  await expect(authority.ownerDirectRoom!({
    owner: { issuer: config.issuer, subject: "Owner1", principal: "00000000-0000-4000-8000-000000000001" },
    agent, token: "agent-session", deviceId: "ATUM_HERMES_00000000000040008000000000000002",
  })).resolves.toBe(room);
  expect(sessionSpy).not.toHaveBeenCalled();
});

it("ownerDirectRoom fails cleanly as retryable mas_unavailable on invite 403 race without leaking a temporary owner session", async () => {
  const owner = "@owner:test";
  const agent = "@assistant:test";
  const room = "!guarded:test";
  const synapseFetch: typeof fetch = async (input) => {
    const url = new URL(String(input));
    if (url.pathname.includes("/directory/room/")) return json({ room_id: room });
    if (url.pathname.includes("/state/m.room.encryption")) return json({}, 404);
    if (url.pathname.endsWith("/joined_members")) return json({ joined: { [agent]: {} } });
    if (url.pathname.endsWith("/invite")) {
      return json({ errcode: "M_FORBIDDEN", error: "Invite refused by atum_invite_guard" }, 403);
    }
    throw new Error(`unexpected ${url.pathname}`);
  };
  const authority = masAuthority(config, { synapseFetch });
  vi.spyOn(authority, "userMatrixId").mockResolvedValue(owner);
  const sessionSpy = vi.spyOn(authority, "session");
  await expect(authority.ownerDirectRoom!({
    owner: { issuer: config.issuer, subject: "Owner1", principal: "00000000-0000-4000-8000-000000000001" },
    agent, token: "agent-session", deviceId: "ATUM_HERMES_00000000000040008000000000000002",
  })).rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  expect(sessionSpy).not.toHaveBeenCalled();
});

it("ownerDirectRoom skips both invite and temporary session creation when owner is already joined", async () => {
  const owner = "@owner:test";
  const agent = "@assistant:test";
  const room = "!already-joined:test";
  const paths: string[] = [];
  const synapseFetch: typeof fetch = async (input) => {
    const url = new URL(String(input));
    paths.push(url.pathname);
    if (url.pathname.includes("/directory/room/")) return json({ room_id: room });
    if (url.pathname.includes("/state/m.room.encryption")) return json({}, 404);
    if (url.pathname.endsWith("/joined_members")) return json({ joined: { [owner]: {}, [agent]: {} } });
    throw new Error(`unexpected ${url.pathname}`);
  };
  const authority = masAuthority(config, { synapseFetch });
  vi.spyOn(authority, "userMatrixId").mockResolvedValue(owner);
  const sessionSpy = vi.spyOn(authority, "session");
  await expect(authority.ownerDirectRoom!({
    owner: { issuer: config.issuer, subject: "Owner1", principal: "00000000-0000-4000-8000-000000000001" },
    agent, token: "agent-session", deviceId: "ATUM_HERMES_00000000000040008000000000000002",
  })).resolves.toBe(room);
  expect(paths.some(p => p.endsWith("/invite") || p.includes("/join/"))).toBe(false);
  expect(sessionSpy).not.toHaveBeenCalled();
});

it("ownerDirectRoom revokes its temporary owner MAS session under a fresh budget even after the outer room operation budget expires", async () => {
  const clock = { now: 1_000_000 };
  const room = "!slowroom:test";
  const owner = "@owner:test";
  const agent = "@agent-0123456789abcdef0123:test";
  const masCalls: string[] = [];
  let joinedCalls = 0;
  const masFetch: typeof fetch = async (input, init) => {
    const url = new URL(String(input));
    masCalls.push(`${init?.method ?? "GET"} ${url.pathname}`);
    if (url.pathname.endsWith("/.well-known/openid-configuration")) {
      return json({ issuer: config.issuer, token_endpoint: `${config.issuer}oauth2/token`, introspection_endpoint: `${config.issuer}oauth2/introspect` });
    }
    if (url.pathname.endsWith("/oauth2/token")) {
      return json({ access_token: "test-admin-token", token_type: "Bearer", expires_in: 600 });
    }
    if (url.pathname === "/api/admin/v1/personal-sessions" && init?.method === "POST") {
      return json({ data: { type: "personal-session", id: "01TEMP0WNERSESS10N00000001", attributes: { access_token: "owner-temp-tok" } } });
    }
    if (url.pathname === "/api/admin/v1/personal-sessions/01TEMP0WNERSESS10N00000001/revoke" && init?.method === "POST") {
      return json({ data: { type: "personal-session", id: "01TEMP0WNERSESS10N00000001", attributes: { revoked_at: "2026-12-08T11:00:00Z" } } });
    }
    throw new Error(`unexpected MAS ${init?.method ?? "GET"} ${url.pathname}`);
  };
  const synapseFetch: typeof fetch = async (input, init) => {
    const url = new URL(String(input));
    if (url.pathname.startsWith("/_matrix/client/v3/directory/room/")) return json({ room_id: room });
    if (url.pathname.endsWith("/state/m.room.encryption/")) return new Response("not found", { status: 404 });
    if (url.pathname.endsWith("/joined_members")) {
      joinedCalls += 1;
      return json({ joined: joinedCalls === 1 ? { [agent]: {} } : { [agent]: {}, [owner]: {} } });
    }
    if (url.pathname.endsWith("/invite") && init?.method === "POST") {
      clock.now += 2_000;
      return json({});
    }
    if (url.pathname.startsWith("/_matrix/client/v3/join/") && init?.method === "POST") {
      // Simulate a slow Synapse join that exhausts the outer 7s operation budget.
      clock.now += 6_000;
      return json({ room_id: room });
    }
    throw new Error(`unexpected Synapse ${url.pathname}`);
  };
  const authority = masAuthority(config, {
    now: () => clock.now,
    pooledFetch: masFetch,
    freshFetch: masFetch,
    synapseFetch,
    readRetryDelayMs: 0,
  });
  vi.spyOn(authority, "userMatrixId").mockResolvedValue(owner);
  const dateNowSpy = vi.spyOn(Date, "now").mockImplementation(() => clock.now);
  try {
    await expect(authority.ownerDirectRoom!({
      owner: { issuer: config.issuer, subject: "01OWNERMASUSER000000000001", principal: "00000000-0000-4000-8000-000000000001" },
      agent, token: "agent-session", deviceId: "ATUM_HERMES_00000000000040008000000000000002",
    })).resolves.toBe(room);
  } finally {
    dateNowSpy.mockRestore();
  }
  expect(masCalls).toContain("POST /api/admin/v1/personal-sessions");
  expect(masCalls).toContain("POST /api/admin/v1/personal-sessions/01TEMP0WNERSESS10N00000001/revoke");
});

it("awaits recordHuman before cloudSignup / hermesSignup on POST /assistant and GET /agents", async () => {
  for (const mode of ["assistant", "agents"] as const) {
    const order: string[] = [];
    const owner = { issuer: config.issuer, subject: "Owner1", principal: "00000000-0000-4000-8000-000000000001" };
    const agentPrincipal = "00000000-0000-4000-8000-000000000002";
    let readCount = 0;
    const handle = matrixDomainHandler(
      { issuer: config.issuer, nativeClientId: "native" },
      {
        async introspect() {
          return { active: true, sub: owner.subject, client_id: "native", token_type: "access_token",
            scope: "openid", nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 3600 };
        },
        async userMatrixId() {
          await new Promise(resolve => setTimeout(resolve, 15));
          order.push("userMatrixId");
          return "@owner:test";
        },
      } as never,
      async (name) => {
        order.push(name);
        if (name === "matrix_resolve_principal") return owner;
        if (name === "matrix_human_user_recorded") return false;
        if (name === "matrix_human_user_record") return { matrixUser: "@owner:test", replayed: false };
        if (name === "matrix_agent_provision_begin") return { state: "bound", agentPrincipal, matrixUser: "@agent-0123456789abcdef0123:test" };
        if (name === "matrix_starter_grant") return { state: "deferred" };
        throw new Error(`unexpected rpc ${name}`);
      },
      undefined, undefined, undefined,
      async () => (++readCount === 1 ? [] : [{ is_default: true, status: "active", principal: agentPrincipal, answering: "cloud" }]) as never,
      undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
      {
        async ensure() {
          order.push("cloudSignup.ensure");
          return { state: "cloud", outcome: "placed" };
        },
      },
    );
    const req = mode === "assistant"
      ? new Request("https://api.example/api/matrix/v1/assistant", {
        method: "POST", headers: { authorization: "Bearer tok", "content-type": "application/json" }, body: "{}",
      })
      : new Request("https://api.example/api/matrix/v1/agents", {
        method: "GET", headers: { authorization: "Bearer tok" },
      });
    const res = await handle(req, mode);
    expect(res.status, mode).toBe(200);
    expect(order.indexOf("matrix_human_user_record"), `${mode}: ${order.join(",")}`).toBeGreaterThan(-1);
    expect(order.indexOf("matrix_human_user_record"), `${mode}: ${order.join(",")}`).toBeLessThan(order.indexOf("matrix_agent_provision_begin"));
    expect(order.indexOf("matrix_human_user_record"), `${mode}: ${order.join(",")}`).toBeLessThan(order.indexOf("cloudSignup.ensure"));
  }
});

it("caches only validated MAS site-config server_name within bounded TTL with zero stale-on-expiry", async () => {
  const clock = { now: 1_000_000 };
  const calls: string[] = [];
  let siteResponse: () => Response = () => json({ server_name: "atumplatform.com" });
  const fetchMock: typeof fetch = async (input) => {
    const url = String(input);
    calls.push(url);
    if (url.endsWith("/.well-known/openid-configuration")) {
      return json({ issuer: config.issuer, token_endpoint: `${config.issuer}oauth2/token`, introspection_endpoint: `${config.issuer}oauth2/introspect` });
    }
    if (url.endsWith("/oauth2/token")) return json({ access_token: "test-admin-token", token_type: "Bearer", expires_in: 600 });
    if (url.endsWith("/api/admin/v1/site-config")) return siteResponse();
    if (url.endsWith("/api/admin/v1/users/01MASAGENT")) {
      return json({ data: { type: "user", id: "01MASAGENT", attributes: { username: "agent-0123456789abcdef0123", locked_at: null, deactivated_at: null } } });
    }
    throw new Error(`unexpected ${url}`);
  };
  const mas = masAuthority(config, { now: () => clock.now, pooledFetch: fetchMock, freshFetch: fetchMock, readRetryDelayMs: 0 });
  const binding = { issuer: config.issuer, masUser: "01MASAGENT" };

  // First read populates the bounded server_name cache; second read within TTL skips site-config but keeps user read live.
  await expect(mas.userMatrixId!(binding)).resolves.toBe("@agent-0123456789abcdef0123:atumplatform.com");
  clock.now += MAS_SITE_CONFIG_CACHE_TTL_MS - 1;
  await expect(mas.userMatrixId!(binding)).resolves.toBe("@agent-0123456789abcdef0123:atumplatform.com");
  expect(calls.filter(u => u.endsWith("/api/admin/v1/site-config"))).toHaveLength(1);
  expect(calls.filter(u => u.endsWith("/api/admin/v1/users/01MASAGENT"))).toHaveLength(2);

  // At exact TTL expiry, must re-fetch live; if upstream fails or returns invalid metadata, NEVER serve stale expired server_name.
  clock.now += 1;
  siteResponse = () => json({ error: "down" }, 503);
  await expect(mas.userMatrixId!(binding)).rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  expect(calls.filter(u => u.endsWith("/api/admin/v1/site-config"))).toHaveLength(2);

  siteResponse = () => json({ server_name: "invalid/server" });
  await expect(mas.userMatrixId!(binding)).rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });
  expect(calls.filter(u => u.endsWith("/api/admin/v1/site-config"))).toHaveLength(3);

  // Recovery after failed/invalid reads fetches live and caches the new validated server_name.
  siteResponse = () => json({ server_name: "v2.atumplatform.com" });
  await expect(mas.userMatrixId!(binding)).resolves.toBe("@agent-0123456789abcdef0123:v2.atumplatform.com");
  await expect(mas.userMatrixId!(binding)).resolves.toBe("@agent-0123456789abcdef0123:v2.atumplatform.com");
  expect(calls.filter(u => u.endsWith("/api/admin/v1/site-config"))).toHaveLength(4);
});

it("coalesces concurrent site-config fetches and isolates one caller's timeout from peers and cache", async () => {
  const clock = { now: 2_000_000 };
  let siteCalls = 0;
  let releaseSite!: () => void;
  const siteGate = new Promise<void>(resolve => { releaseSite = resolve; });
  const fetchMock: typeof fetch = async (input) => {
    const url = String(input);
    if (url.endsWith("/.well-known/openid-configuration")) {
      return json({ issuer: config.issuer, token_endpoint: `${config.issuer}oauth2/token` });
    }
    if (url.endsWith("/oauth2/token")) return json({ access_token: "test-admin-token", token_type: "Bearer", expires_in: 600 });
    if (url.endsWith("/api/admin/v1/site-config")) {
      siteCalls += 1;
      await siteGate;
      return json({ server_name: "atumplatform.com" });
    }
    if (url.endsWith("/api/admin/v1/users/01MASAGENT")) {
      return json({ data: { type: "user", id: "01MASAGENT", attributes: { username: "agent-0123456789abcdef0123", locked_at: null, deactivated_at: null } } });
    }
    throw new Error(`unexpected ${url}`);
  };
  const mas = masAuthority(config, { now: () => clock.now, pooledFetch: fetchMock, freshFetch: fetchMock, readRetryDelayMs: 0 });
  const binding = { issuer: config.issuer, masUser: "01MASAGENT" };

  // Caller A has a tiny 25ms remaining operation budget; Caller B has the normal budget.
  const callerA = masOperation(25, () => mas.userMatrixId!(binding));
  const callerB = mas.userMatrixId!(binding);
  await expect(callerA).rejects.toMatchObject({ status: 503, reason: "mas_unavailable" });

  // Caller A timed out without cancelling the shared fetch; release it now and Caller B succeeds.
  releaseSite();
  await expect(callerB).resolves.toBe("@agent-0123456789abcdef0123:atumplatform.com");
  expect(siteCalls).toBe(1);

  // Subsequent caller hits the populated cache cleanly (no cache poisoning from Caller A's timeout).
  await expect(mas.userMatrixId!(binding)).resolves.toBe("@agent-0123456789abcdef0123:atumplatform.com");
  expect(siteCalls).toBe(1);
});

it("isolates site-config cache per config-keyed masAuthority instance and keeps introspect, userStatus, and allowanceIdentity live", async () => {
  vi.stubEnv("ATUM_IDENTIFIER_FINGERPRINT_KEY", "a".repeat(43));
  const clock = { now: 3_000_000 };
  const calls: string[] = [];
  const fetchMock: typeof fetch = async (input) => {
    const url = String(input);
    calls.push(url);
    if (url.endsWith("/.well-known/openid-configuration")) {
      const origin = new URL(url).origin + "/";
      return json({ issuer: origin, token_endpoint: `${origin}oauth2/token`, introspection_endpoint: `${origin}oauth2/introspect` });
    }
    if (url.endsWith("/oauth2/introspect")) return json({ active: true });
    if (url.endsWith("/oauth2/token")) return json({ access_token: "test-admin-token", token_type: "Bearer", expires_in: 600 });
    if (url.endsWith("/api/admin/v1/site-config")) {
      return json({ server_name: url.startsWith("https://admin2.example") ? "rotated.example" : "first.example" });
    }
    if (url.endsWith("/api/admin/v1/users/01MASAGENT")) {
      return json({ data: { type: "user", id: "01MASAGENT", attributes: { username: "agent-0123456789abcdef0123", locked_at: null, deactivated_at: null } } });
    }
    if (url.includes("/api/admin/v1/upstream-oauth-links")) return json({ data: [], links: { next: null } });
    if (url.includes("/api/admin/v1/upstream-oauth-providers")) return json({ data: [], links: { next: null } });
    if (url.includes("/api/admin/v1/user-emails")) {
      return json({
        data: [{ type: "user-email", id: "01J00000000000000000000009", attributes: { user_id: "01MASAGENT", email: "person@example.com" } }],
        links: { next: null },
      });
    }
    throw new Error(`unexpected ${url}`);
  };
  try {
    const mas1 = masAuthority(config, { now: () => clock.now, pooledFetch: fetchMock, freshFetch: fetchMock, readRetryDelayMs: 0 });
    const mas2 = masAuthority(
      { ...config, issuer: "https://mas2.example/", adminBaseUrl: "https://admin2.example/" },
      { now: () => clock.now, pooledFetch: fetchMock, freshFetch: fetchMock, readRetryDelayMs: 0 },
    );

    // Separate config-keyed instances never share site-config cache.
    await expect(mas1.userMatrixId!({ issuer: config.issuer, masUser: "01MASAGENT" })).resolves.toBe("@agent-0123456789abcdef0123:first.example");
    await expect(mas2.userMatrixId!({ issuer: "https://mas2.example/", masUser: "01MASAGENT" })).resolves.toBe("@agent-0123456789abcdef0123:rotated.example");
    expect(calls.filter(u => u.endsWith("/api/admin/v1/site-config"))).toHaveLength(2);

    // Astra P0 #5: introspect, userStatus, and allowanceIdentity remain 100% live and uncached.
    const binding = { issuer: config.issuer, masUser: "01MASAGENT" };
    await mas1.introspect("tok-1");
    await mas1.introspect("tok-1");
    await mas1.userStatus(binding);
    await mas1.userStatus(binding);
    const id1 = await mas1.allowanceIdentity!(binding);
    const id2 = await mas1.allowanceIdentity!(binding);
    expect(id1.kind).toBe("email");
    expect(id2).toEqual(id1);
    expect(calls.filter(u => u.endsWith("/oauth2/introspect"))).toHaveLength(2);
    expect(calls.filter(u => u.endsWith("/api/admin/v1/users/01MASAGENT"))).toHaveLength(4);
    expect(calls.filter(u => u.includes("/api/admin/v1/upstream-oauth-links"))).toHaveLength(2);
    expect(calls.filter(u => u.includes("/api/admin/v1/upstream-oauth-providers"))).toHaveLength(2);
    expect(calls.filter(u => u.includes("/api/admin/v1/user-emails"))).toHaveLength(2);
  } finally {
    vi.unstubAllEnvs();
  }
});

it("M-A5: coalesces 5 concurrent identical introspections into 1 upstream call, clones snapshots, and has 0s revocation lag after settlement", async () => {
  let introspectCalls = 0;
  let active = true;
  let releaseFirst!: () => void;
  const firstGate = new Promise<void>(resolve => { releaseFirst = resolve; });
  const fetchMock: typeof fetch = async (input) => {
    const url = String(input);
    if (url.endsWith("/.well-known/openid-configuration")) {
      return json({
        issuer: config.issuer,
        token_endpoint: `${config.issuer}oauth2/token`,
        introspection_endpoint: `${config.issuer}oauth2/introspect`,
      });
    }
    if (url.endsWith("/oauth2/introspect")) {
      introspectCalls += 1;
      if (introspectCalls === 1) await firstGate;
      return json({ active, sub: "01HUMAN", client_id: "native", scope: "openid", token_type: "access_token" });
    }
    throw new Error(`unexpected ${url}`);
  };
  const mas = masAuthority(config, { pooledFetch: fetchMock, freshFetch: fetchMock, readRetryDelayMs: 0 });

  // (a) 5 concurrent requests with identical (authority, token) -> exactly 1 upstream /oauth2/introspect call.
  const pending = Array.from({ length: 5 }, () => mas.introspect("same-token"));
  await new Promise(resolve => setTimeout(resolve, 10));
  expect(introspectCalls).toBe(1);
  releaseFirst();
  const results = await Promise.all(pending) as Array<Record<string, unknown>>;
  expect(introspectCalls).toBe(1);
  expect(results).toHaveLength(5);
  for (const r of results) {
    expect(r).toEqual({ active: true, sub: "01HUMAN", client_id: "native", scope: "openid", token_type: "access_token" });
  }
  // Mutating one caller's snapshot never mutates any peer caller's snapshot.
  results[0]!.scope = "mutated";
  expect(results[1]!.scope).toBe("openid");
  expect(results[0]).not.toBe(results[1]);

  // (b) Immediate next request after settlement issues a fresh upstream call (0s revocation lag).
  active = false;
  const afterRevocation = await mas.introspect("same-token") as Record<string, unknown>;
  expect(introspectCalls).toBe(2);
  expect(afterRevocation.active).toBe(false);
});

it("M-A5: does not coalesce different tokens or different authorities, and isolates concurrent failures and caller budgets", async () => {
  const introspections: Array<{ url: string; body: string }> = [];
  let releaseGate!: () => void;
  const gate = new Promise<void>(resolve => { releaseGate = resolve; });
  let shouldFail = false;

  const fetchMock: typeof fetch = async (input, init) => {
    const url = String(input);
    if (url.endsWith("/.well-known/openid-configuration")) {
      const origin = new URL(url).origin + "/";
      return json({
        issuer: origin,
        token_endpoint: `${origin}oauth2/token`,
        introspection_endpoint: `${origin}oauth2/introspect`,
      });
    }
    if (url.endsWith("/oauth2/introspect")) {
      const body = String(init?.body ?? "");
      introspections.push({ url, body });
      await gate;
      if (shouldFail) return json({ error: "upstream_down" }, 503);
      return json({ active: true, sub: body.includes("tok-b") ? "USER_B" : "USER_A", issuer: new URL(url).origin + "/" });
    }
    throw new Error(`unexpected ${url}`);
  };

  const mas1 = masAuthority(config, { pooledFetch: fetchMock, freshFetch: fetchMock, readRetryDelayMs: 0 });
  const mas2 = masAuthority(
    { ...config, issuer: "https://mas2.example/", adminBaseUrl: "https://admin2.example/" },
    { pooledFetch: fetchMock, freshFetch: fetchMock, readRetryDelayMs: 0 },
  );

  // (c) Different tokens on same authority + same token on different authority do not coalesce.
  const p1 = mas1.introspect("tok-a");
  const p2 = mas1.introspect("tok-b");
  const p3 = mas2.introspect("tok-a");
  await new Promise(resolve => setTimeout(resolve, 10));
  releaseGate();
  const [r1, r2, r3] = await Promise.all([p1, p2, p3]) as [
    Record<string, unknown>,
    Record<string, unknown>,
    Record<string, unknown>,
  ];
  expect(introspections).toHaveLength(3);
  expect(r1.sub).toBe("USER_A");
  expect(r2.sub).toBe("USER_B");
  expect(r3.issuer).toBe("https://mas2.example/");

  // Concurrent failures reject each caller with distinct error objects and discard the in-flight entry.
  shouldFail = true;
  const failBefore = introspections.length;
  const [e1, e2] = await Promise.all([
    mas1.introspect("tok-fail").catch(err => err),
    mas1.introspect("tok-fail").catch(err => err),
  ]);
  expect(e1).toMatchObject({ status: 503, reason: "mas_unavailable" });
  expect(e2).toMatchObject({ status: 503, reason: "mas_unavailable" });
  expect(e1).not.toBe(e2);
  // 1 shared failed attempt (with readOnce retry inside) — not 2 separate caller pipelines.
  expect(introspections.length - failBefore).toBeLessThanOrEqual(2);

  // Recovery immediately after failure makes a fresh call (no negative cache).
  shouldFail = false;
  const recovered = await mas1.introspect("tok-fail") as Record<string, unknown>;
  expect(recovered.active).toBe(true);
});
