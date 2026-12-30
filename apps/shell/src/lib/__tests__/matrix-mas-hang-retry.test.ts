// @vitest-environment node
// mas_unavailable bursts (2026-10-19): a MAS call that hangs is given up on after 2 s and repeated once on a
// fresh connection; a caller that joined a failed shared attempt tries once itself; the 503 line names the
// phase. Timings are shrunk here (the production constants are in mas-transport.ts); the budget rules are not.
import * as http from "node:http";
import type { AddressInfo } from "node:net";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
const state = vi.hoisted(() => ({ rpc: vi.fn(), client: vi.fn(), masAuthority: vi.fn(),
  real: undefined as undefined | typeof import("../matrix-authority").masAuthority }));
vi.mock("../supabase/service", () => ({ createServiceRoleClient: state.client }));
// The domain server gets a spy; the spy (and these tests) run the real client, from the module graph that is current.
vi.mock("../matrix-authority", async (original) => {
  const actual = await original<typeof import("../matrix-authority")>();
  state.real = actual.masAuthority;
  return { ...actual, masAuthority: state.masAuthority };
});
import "../matrix-authority"; // runs the mock factory above, which captures the real client
import type { MatrixAuthorityConfig } from "../matrix-authority";
import { freshConnectionFetch } from "../mas-transport";

const realMasAuthority: typeof import("../matrix-authority").masAuthority = (c, o) => state.real!(c, o);
const issuer = "https://mas.example/";
const config: MatrixAuthorityConfig = { issuer, nativeClientId: "native", introspectionClientId: "reader",
  introspectionClientSecret: "test-reader", operatorClientId: "operator", operatorClientSecret: "test-operator",
  adminBaseUrl: "https://admin.example/" };
const owner = { issuer, subject: "subject", principal: "17200000-0000-4000-8000-000000000001" };
const executorId = "17200000-0000-4000-8000-000000000002";
const agentPrincipal = "17200000-0000-4000-8000-000000000003";
const controllerId = "17200000-0000-4000-8000-000000000004";
const validBinding = { issuer, masUser: "MASAGENT", agentPrincipal, appId: null };
const quick = { attemptTimeoutMs: 40, readRetryDelayMs: 5, operationBudgetMs: 2_500 };

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });
const userBody = (id = "MASAGENT") => ({ data: { type: "user", id, attributes: { locked_at: null, deactivated_at: null } } });

/** A MAS that can hang. `hangs[path]` is how many requests to that path never answer (until their attempt is aborted);
 * `via` says which transport carried each request, so "on a fresh connection" is something a test can see. */
function fakeMas(hangs: Record<string, number> = {}) {
  const requests: Array<{ path: string; via: "pooled" | "fresh"; authorization: string | null }> = [];
  let grants = 0;
  const serve = (via: "pooled" | "fresh") => async (input: string | URL, init: RequestInit = {}): Promise<Response> => {
    const url = new URL(String(input)), path = url.pathname;
    requests.push({ path, via, authorization: new Headers(init.headers).get("authorization") });
    if ((hangs[path] ?? 0) > 0) {
      hangs[path]!--;
      return new Promise<Response>((_, reject) => {
        const signal = init.signal!;
        const abort = () => reject(signal.reason);
        if (signal.aborted) abort(); else signal.addEventListener("abort", abort, { once: true });
      });
    }
    if (path === "/.well-known/openid-configuration") return json({ issuer, token_endpoint: `${issuer}oauth2/token`, introspection_endpoint: `${issuer}oauth2/introspect` });
    if (path === "/oauth2/introspect") return json({ active: true, client_id: "native", token_type: "access_token", sub: "subject",
      scope: "openid", nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 60 });
    if (path === "/oauth2/token") return json({ access_token: `test-admin-token-${++grants}`, token_type: "Bearer", expires_in: 60 });
    if (path.startsWith("/api/admin/v1/users/")) return json(userBody(path.split("/").pop()));
    throw new Error(`unexpected route ${path}`);
  };
  const pooled = serve("pooled"), fresh = serve("fresh");
  vi.stubGlobal("fetch", vi.fn(pooled));
  return { requests, pooled, fresh, count: (path: string, via?: "pooled" | "fresh") =>
    requests.filter((r) => r.path === path && (via === undefined || r.via === via)).length };
}

let warn: { mock: { calls: unknown[][] }; mockClear(): void };
beforeEach(() => {
  vi.resetModules();
  warn = vi.spyOn(console, "warn").mockImplementation(() => {});
});
afterEach(() => { vi.unstubAllEnvs(); vi.unstubAllGlobals(); vi.clearAllMocks(); vi.restoreAllMocks(); });
const lines = () => warn.mock.calls.map((call) => call.join(" "));
const mas503 = () => lines().filter((line) => line.startsWith("atum_matrix_503"));

// --- MAS client level -------------------------------------------------------------------------------

const status = (mas: ReturnType<typeof realMasAuthority>) => mas.userStatus({ issuer, masUser: "MASAGENT" });

it("a hung admin read is given up on and repeated once on a fresh connection, and the caller never sees it", async () => {
  const mas = fakeMas({ "/api/admin/v1/users/MASAGENT": 1 });
  const client = realMasAuthority(config, { ...quick, freshFetch: mas.fresh });
  const started = Date.now();
  expect(await status(client)).toBe("active");
  expect(Date.now() - started).toBeLessThan(1_000);
  expect(mas.count("/api/admin/v1/users/MASAGENT", "pooled")).toBe(1);
  expect(mas.count("/api/admin/v1/users/MASAGENT", "fresh")).toBe(1);
  // The recovery is counted, so the next burst shows what the retry saved.
  expect(lines()).toContain("atum_mas_retry phase=admin kind=timeout");
});

it("a hung operator grant, discovery and introspection are each repeated once on a fresh connection", async () => {
  for (const path of ["/oauth2/token", "/.well-known/openid-configuration", "/oauth2/introspect"]) {
    const mas = fakeMas({ [path]: 1 });
    const client = realMasAuthority(config, { ...quick, freshFetch: mas.fresh });
    if (path === "/oauth2/introspect") await expect(client.introspect("test-domain-token")).resolves.toMatchObject({ active: true });
    else expect(await status(client)).toBe("active");
    expect(mas.count(path, "fresh")).toBe(1);
  }
});

it("two hangs end in mas_unavailable inside the budget, naming the phase, the kind and the attempt", async () => {
  const mas = fakeMas({ "/api/admin/v1/users/MASAGENT": 2 });
  const client = realMasAuthority(config, { ...quick, freshFetch: mas.fresh });
  const started = Date.now();
  await expect(status(client)).rejects.toMatchObject({ status: 503, reason: "mas_unavailable",
    masFailure: { phase: "admin", kind: "timeout", attempt: 2 } });
  expect(Date.now() - started).toBeLessThan(1_000);
  // Exactly one repeat: pooled once, fresh once. No third try, and the HTTP-answer repeat did not stack on top.
  expect(mas.count("/api/admin/v1/users/MASAGENT")).toBe(2);
});

it("a connect failure and a network error are told apart from a timeout", async () => {
  const cases: Array<[unknown, string]> = [
    [Object.assign(new TypeError("fetch failed"), { cause: Object.assign(new Error("x"), { code: "ECONNREFUSED" }) }), "connect"],
    [Object.assign(new TypeError("fetch failed"), { cause: Object.assign(new Error("x"), { code: "ENOTFOUND" }) }), "connect"],
    [new TypeError("fetch failed: private detail"), "network"],
    [Object.assign(new TypeError("fetch failed"), { cause: Object.assign(new Error("x"), { code: "ECONNRESET" }) }), "network"],
  ];
  for (const [error, kind] of cases) {
    const fail = vi.fn(async () => { throw error; });
    const client = realMasAuthority(config, { ...quick, pooledFetch: fail, freshFetch: fail });
    await expect(client.introspect("test-domain-token")).rejects.toMatchObject({ reason: "mas_unavailable", masFailure: { phase: "discovery", kind, attempt: 2 } });
    expect(fail).toHaveBeenCalledTimes(2); // pooled once, fresh once
  }
});

it("a quick MAS 5xx is still repeated once, now on a fresh connection", async () => {
  const mas = fakeMas();
  let reads = 0;
  const flaky = (via: "pooled" | "fresh") => async (input: string | URL, init?: RequestInit) =>
    String(input).includes("/api/admin/v1/users/") && ++reads === 1 ? json({ error: "private detail" }, 503) : mas[via](input, init);
  const client = realMasAuthority(config, { ...quick, pooledFetch: flaky("pooled"), freshFetch: flaky("fresh") });
  expect(await status(client)).toBe("active");
  expect(mas.count("/api/admin/v1/users/MASAGENT", "pooled")).toBe(0); // the first try's 503 came from the wrapper
  expect(mas.count("/api/admin/v1/users/MASAGENT", "fresh")).toBe(1);   // the repeat went out on its own connection
});

it("a quick MAS 5xx twice says http_503 and attempt 2", async () => {
  const always503 = async (input: string | URL) => String(input).includes("/api/admin/v1/users/") ? json({ error: "x" }, 503)
    : fakeMas().pooled(input);
  const client = realMasAuthority(config, { ...quick, pooledFetch: always503, freshFetch: always503 });
  await expect(status(client)).rejects.toMatchObject({ reason: "mas_unavailable", masFailure: { phase: "admin", kind: "http_503", attempt: 2 } });
});

it("callers that joined a failed shared grant retry once themselves, together, instead of inheriting the failure", async () => {
  // The grant endpoint swallows the starter's two attempts (pooled hang, fresh hang); the next request is healthy.
  const mas = fakeMas({ "/oauth2/token": 2 });
  const client = realMasAuthority(config, { ...quick, freshFetch: mas.fresh });
  const settled = await Promise.allSettled([status(client), status(client), status(client)]);
  // The starter already used its repeat inside the transport and says so; the two followers did not inherit its failure.
  expect(settled.map((r) => r.status === "fulfilled" ? r.value : "rejected")).toEqual(["rejected", "active", "active"]);
  expect((settled[0] as PromiseRejectedResult).reason).toMatchObject({ reason: "mas_unavailable", masFailure: { phase: "token", kind: "timeout", attempt: 2 } });
  // 2 attempts by the starter + ONE coalesced repeat for both followers (not one each).
  expect(mas.count("/oauth2/token")).toBe(3);
  expect(mas.count("/oauth2/token", "fresh")).toBe(2);
  const reads = mas.requests.filter((r) => r.path.startsWith("/api/admin/v1/users/"));
  expect(reads).toHaveLength(2);
  expect(new Set(reads.map((r) => r.authorization))).toEqual(new Set(["Bearer test-admin-token-1"]));
});

it("followers whose own repeat also fails give up after exactly that one repeat, and the failure is never cached", async () => {
  const mas = fakeMas({ "/oauth2/token": 4 }); // starter: 2 attempts; the followers' shared repeat: 2 attempts
  const client = realMasAuthority(config, { ...quick, freshFetch: mas.fresh });
  const settled = await Promise.allSettled([status(client), status(client), status(client)]);
  expect(settled.map((r) => r.status)).toEqual(["rejected", "rejected", "rejected"]);
  for (const r of settled) expect((r as PromiseRejectedResult).reason).toMatchObject({ status: 503, reason: "mas_unavailable",
    masFailure: { phase: "token", kind: "timeout", attempt: 2 } });
  expect(mas.count("/oauth2/token")).toBe(4); // no follower made a further try of its own
  // MAS is back: the next caller is not handed the old failed promise.
  expect(await status(client)).toBe("active");
  expect(mas.count("/oauth2/token")).toBe(5);
});

it("callers that joined a failed shared discovery retry once themselves; a failed discovery is not cached", async () => {
  const mas = fakeMas({ "/.well-known/openid-configuration": 2 });
  const client = realMasAuthority(config, { ...quick, freshFetch: mas.fresh });
  const settled = await Promise.allSettled([status(client), status(client)]);
  expect(settled.map((r) => r.status)).toEqual(["rejected", "fulfilled"]);
  // Starter: 2 (operator discovery), then one repeat by the follower. A cached failure would have made the follower throw.
  expect(mas.count("/.well-known/openid-configuration")).toBe(3);
  expect(await status(client)).toBe("active");
});

it("a cold operation never runs past its budget, however many phases hang (the Mac's lease call has 10 s)", async () => {
  const mas = fakeMas({ "/.well-known/openid-configuration": 99, "/oauth2/token": 99, "/api/admin/v1/users/MASAGENT": 99 });
  const client = realMasAuthority(config, { attemptTimeoutMs: 400, readRetryDelayMs: 5, operationBudgetMs: 1_000, freshFetch: mas.fresh });
  const started = Date.now();
  await expect(status(client)).rejects.toMatchObject({ status: 503, reason: "mas_unavailable", masFailure: { phase: "discovery", kind: "timeout" } });
  // 400 + 5 + 400 = 805 ms spent; 195 ms left is under the 500 ms an attempt needs, so nothing else starts.
  expect(Date.now() - started).toBeLessThan(1_000);
  expect(mas.requests).toHaveLength(2);
});

// --- Route level: the line, the body and the status the Macs and the phone see ------------------------

async function route(extraEnv: Record<string, string> = {}) {
  for (const [name, value] of Object.entries({ DOMAIN_ENABLED: "true", ISSUER: issuer, NATIVE_CLIENT_ID: "native",
    INTROSPECTION_CLIENT_ID: "reader", INTROSPECTION_CLIENT_SECRET: "test-reader", OPERATOR_CLIENT_ID: "operator",
    OPERATOR_CLIENT_SECRET: "test-operator", ADMIN_BASE_URL: "https://admin.example/", CLOUD_ENABLED: "true", ...extraEnv }))
    vi.stubEnv(`ATUM_MATRIX_${name}`, value);
  state.client.mockReturnValue({ schema: () => ({ rpc: state.rpc }) });
  state.rpc.mockImplementation(async (name: string) => {
    const answers: Record<string, unknown> = { matrix_identity_handle:{...owner,handle:{handle:'retry_person',generation:1}}, matrix_resolve_principal: owner, matrix_executor_mas_binding: validBinding,
      matrix_executor_lease: { held: true },
      cloud_controller_mas_binding: { ...validBinding, kind: "cloud", ownerPrincipal: owner.principal, ownerMasUser: "MASOWNER" } };
    return name in answers ? { data: answers[name], error: null } : { data: null, error: { message: "unexpected" } };
  });
  return await import("../matrix-domain-server");
}
const leaseRequest = () => new Request("https://api.example/api/matrix/v1/local-hermes/lease", {
  method: "POST", headers: { authorization: "Bearer test-only-bearer", "content-type": "application/json" },
  body: JSON.stringify({ operation: "acquire", executorId }) });
const controllerRequest = () => new Request("https://api.example/api/matrix/v1/cloud/controller/lease", {
  method: "POST", headers: { authorization: `Bearer ${"c".repeat(43)}`, "x-atum-controller": controllerId, "content-type": "application/json" },
  body: JSON.stringify({ executorId, protocol: 3, operation: "acquire" }) });
function realClientsWith(mas: ReturnType<typeof fakeMas>) {
  state.masAuthority.mockImplementation((c: MatrixAuthorityConfig) => realMasAuthority(c, { ...quick, freshFetch: mas.fresh }));
}

it("a lease whose introspection hangs once is answered 200 and writes no 503 line", async () => {
  const mas = fakeMas({ "/oauth2/introspect": 1 }); realClientsWith(mas);
  const { handleMatrixDomain } = await route();
  const response = await handleMatrixDomain(leaseRequest(), "lease");
  expect(response.status).toBe(200);
  expect(mas503()).toHaveLength(0);
  expect(lines()).toContain("atum_mas_retry phase=introspect kind=timeout");
});

it("a lease whose introspection hangs twice is a 503 mas_unavailable inside the budget, and its line names phase, kind and attempt", async () => {
  const mas = fakeMas({ "/oauth2/introspect": 2 }); realClientsWith(mas);
  const { handleMatrixDomain } = await route();
  const started = Date.now();
  const response = await handleMatrixDomain(leaseRequest(), "lease");
  expect(Date.now() - started).toBeLessThan(1_000);
  expect(response.status).toBe(503);
  expect(await response.json()).toEqual({ error: "matrix_503", details: { reason: "mas_unavailable" } });
  expect(mas503()).toHaveLength(1);
  expect(mas503()[0]).toMatch(/^atum_matrix_503 route=lease reason=mas_unavailable ms=\d+ phase=introspect kind=timeout attempt=2$/);
  expect(lines().join("\n")).not.toMatch(/test-only-bearer|MASAGENT|17200000|subject|test-reader|test-operator/);
});

it("the cloud controller turns the same failure into a Response, and its line still names the phase", async () => {
  const mas = fakeMas({ "/api/admin/v1/users/MASOWNER": 2 }); realClientsWith(mas);
  const { handleMatrixCloudController } = await route();
  const response = await handleMatrixCloudController(controllerRequest(), ["lease"]);
  expect(response.status).toBe(503);
  expect(mas503()).toHaveLength(1);
  expect(mas503()[0]).toMatch(/^atum_matrix_503 route=controller\/lease reason=mas_unavailable ms=\d+ phase=admin kind=timeout attempt=2$/);
});

it("the cloud controller survives one hung admin read without a 503", async () => {
  const mas = fakeMas({ "/api/admin/v1/users/MASOWNER": 1 }); realClientsWith(mas);
  const { handleMatrixCloudController } = await route();
  const response = await handleMatrixCloudController(controllerRequest(), ["lease"]);
  expect(response.status).not.toBe(503);
  expect(mas503()).toHaveLength(0);
});

it("a 503 that is not MAS's carries no phase, even after an earlier MAS retry in the same process", async () => {
  const mas = fakeMas({ "/oauth2/introspect": 1 }); realClientsWith(mas);
  const { handleMatrixDomain } = await route();
  state.rpc.mockImplementation(async () => ({ data: null, error: { code: "57014", message: "timeout" } }));
  const response = await handleMatrixDomain(leaseRequest(), "lease");
  expect(response.status).toBe(503);
  expect(mas503()[0]).toMatch(/^atum_matrix_503 route=lease reason=store_unavailable ms=\d+$/);
});

// --- The fresh-connection transport, on real sockets ------------------------------------------------------

async function withServer<T>(handler: http.RequestListener, run: (url: string, sockets: Set<unknown>) => Promise<T>): Promise<T> {
  const sockets = new Set<unknown>();
  const server = http.createServer(handler);
  server.on("connection", (socket) => sockets.add(socket));
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  try { return await run(`http://127.0.0.1:${(server.address() as AddressInfo).port}`, sockets); }
  finally { server.closeAllConnections(); await new Promise((resolve) => server.close(resolve)); }
}

it("freshConnectionFetch opens a socket per request and asks for it to be closed", async () => {
  const seen: Array<string | undefined> = [];
  await withServer((req, res) => { seen.push(req.headers.connection); res.setHeader("content-type", "application/json"); res.end('{"ok":true}'); },
    async (url, sockets) => {
      for (let i = 0; i < 3; i++) expect(await (await freshConnectionFetch(`${url}/x`, { headers: { authorization: "Bearer t" } })).json()).toEqual({ ok: true });
      expect(sockets.size).toBe(3);
    });
  expect(seen).toEqual(["close", "close", "close"]);
});

it("freshConnectionFetch sends a form or string body, reads status and headers, and handles a bodiless answer", async () => {
  let received = "", contentType: string | undefined;
  await withServer((req, res) => {
    if (req.url === "/empty") { res.statusCode = 204; res.end(); return; }
    contentType = req.headers["content-type"]; const chunks: Buffer[] = [];
    req.on("data", (chunk) => chunks.push(chunk)); req.on("end", () => { received = Buffer.concat(chunks).toString(); res.statusCode = 201; res.setHeader("x-reply", "yes"); res.end("done"); });
  }, async (url) => {
    const form = await freshConnectionFetch(`${url}/token`, { method: "POST", body: new URLSearchParams({ grant_type: "client_credentials" }) });
    expect([form.status, form.headers.get("x-reply"), await form.text()]).toEqual([201, "yes", "done"]);
    expect(received).toBe("grant_type=client_credentials");
    expect(contentType).toContain("application/x-www-form-urlencoded");
    const empty = await freshConnectionFetch(`${url}/empty`);
    expect([empty.status, empty.body]).toEqual([204, null]);
  });
});

it("freshConnectionFetch gives up when its signal aborts, and refuses a redirect it was told to refuse", async () => {
  await withServer((req, res) => { if (req.url === "/redirect") { res.statusCode = 302; res.setHeader("location", "/x"); res.end(); } /* else: never answers */ },
    async (url) => {
      await expect(freshConnectionFetch(`${url}/hang`, { signal: AbortSignal.timeout(50) })).rejects.toMatchObject({ code: "ABORT_ERR" });
      await expect(freshConnectionFetch(`${url}/redirect`, { redirect: "error" })).rejects.toThrow(/redirect/);
      expect((await freshConnectionFetch(`${url}/redirect`, { redirect: "manual" })).status).toBe(302);
    });
  await expect(freshConnectionFetch("ftp://example.com/")).rejects.toThrow(/protocol/);
});
