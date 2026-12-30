import assert from "node:assert/strict";
import { test } from "node:test";
import { MatrixAuthorityError, matrixDomainHandler, type MatrixResource, type Rpc } from "./matrix-authority.ts";
import { matrixWallet } from "./matrix-wallet.ts";

const native = { issuer: "https://mas.example/", nativeClientId: "native" };
const browser = { clientId: "browser-domain", origins: ["https://web.atum.test"] };
const A = { issuer: native.issuer, subject: "MAS-A", principal: "15100000-0000-4000-8000-0000000000a1" };
const B = { issuer: native.issuer, subject: "MAS-B", principal: "15100000-0000-4000-8000-0000000000b1" };
const agentPrincipal = "15100000-0000-4000-8000-0000000000a2";
const claims = (client = browser.clientId, subject = A.subject) => ({ active: true, client_id: client,
  token_type: "access_token", scope: "openid", sub: subject, nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 300 });
const request = (method = "GET", path = "/me", patch: Record<string, string> = {}, body?: unknown) =>
  new Request(`https://api.example/api/matrix/web/v1${path}`, { method,
    headers: { origin: browser.origins[0]!, authorization: "Bearer test-only", ...patch,
      ...(body === undefined ? {} : { "content-type": "application/json" }) },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }) });

function fixture(options: { token?: unknown; native?: boolean; suspended?: boolean; failure?: MatrixAuthorityError; masFailure?: boolean } = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (options.failure) throw options.failure;
    if (name === "matrix_resolve_principal") {
      if (options.suspended) throw new MatrixAuthorityError(403);
      const owner = [A, B].find(value => value.issuer === args.p_issuer && value.subject === args.p_subject);
      if (!owner) throw new MatrixAuthorityError(403);
      return owner;
    }
    if (name === "matrix_wallet") {
      const amount = args.p_owner === A.principal ? 50_000_000_000 : 10_000_000_000;
      return { unit: "micro_proton", checkout_open: false, allowance: null,
        balances: { available: amount, promo: amount, paid: 0, earned: 0, held: 0 } };
    }
    if (name === "matrix_wallet_history") return [];
    if (name === "matrix_agent_provision_begin") return { state: "bound", agentPrincipal, matrixUser: "@agent:example" };
    if (name === "matrix_starter_grant") return { state: "granted", amount: 50_000_000_000 };
    throw new Error(`unexpected provider ${name}`);
  };
  const mas = {
    async introspect() { calls.push({ name: "introspect", args: {} });
      if (options.masFailure) throw Error("private provider detail");
      return options.token ?? claims(options.native ? native.nativeClientId : browser.clientId); },
    async session() { throw Error("browser is never an executor"); },
    async userStatus() { throw Error("no executor admission"); },
    async agentUser() { throw Error("bound fixture must replay existing assistant"); },
  };
  const handle = matrixDomainHandler(native, mas, rpc, undefined, undefined, undefined,
    async owner => { calls.push({ name: "agents", args: { owner: owner.principal } }); return [{ agentPrincipal }]; },
    undefined, matrixWallet(rpc), options.native ? undefined : browser);
  return { calls, handle };
}
function cors(response: Response) {
  assert.equal(response.headers.get("access-control-allow-origin"), browser.origins[0]);
  assert.equal(response.headers.get("vary"), "Origin");
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.equal(response.headers.get("x-content-type-options"), "nosniff");
  assert.equal(response.headers.get("referrer-policy"), "no-referrer");
  assert.equal(response.headers.get("access-control-allow-credentials"), null);
  assert.equal(response.headers.get("set-cookie"), null);
}

test("native and browser domain grants resolve the same person and wallet; another person stays separate", async () => {
  for (const who of [A, B]) {
    const web = fixture({ token: claims(browser.clientId, who.subject) });
    const mac = fixture({ native: true, token: claims(native.nativeClientId, who.subject) });
    const webResult = await web.handle(request("GET", "/wallet", { cookie: "legacy=untrusted", "x-atum-principal": who === A ? B.principal : A.principal }), "wallet");
    const macResult = await mac.handle(new Request("https://api.example/api/matrix/v1/wallet", { headers: { authorization: "Bearer native-test" } }), "wallet");
    assert.equal(webResult.status, 200); assert.equal(macResult.status, 200); cors(webResult);
    assert.deepEqual(await webResult.json(), await macResult.json());
    assert.deepEqual(web.calls.slice(1), [
      { name: "matrix_resolve_principal", args: { p_issuer: who.issuer, p_subject: who.subject } },
      { name: "matrix_wallet", args: { p_owner: who.principal } },
    ]);
  }
});

test("missing or foreign Origin refuses before introspection, with Vary but no CORS", async () => {
  for (const origin of [undefined, "null", "https://evil.atum.test", `${browser.origins[0]}/`, `${browser.origins[0]} https://evil.test`]) {
    const f = fixture(); const req = request();
    if (origin === undefined) req.headers.delete("origin"); else req.headers.set("origin", origin);
    const response = await f.handle(req, "me");
    assert.equal(response.status, 403); assert.deepEqual(f.calls, []);
    assert.equal(response.headers.get("vary"), "Origin");
    assert.equal(response.headers.get("access-control-allow-origin"), null);
  }
});

test("browser Matrix/native/Drive/operator grants and malformed introspection never resolve a principal", async () => {
  const good = claims();
  for (const patch of [{ client_id: "browser-matrix" }, { client_id: "native" }, { client_id: "drive" },
    { client_id: "operator" }, { active: false }, { token_type: "id_token" }, { scope: "openid urn:matrix:client:api:*" },
    { scope: "openid " }, { exp: Date.now() / 1000 - 1 }, { nbf: Date.now() / 1000 + 60 }, { iss: "https://other.example/" },
    { sub: "" }, { exp: undefined }, { nbf: undefined }]) {
    const f = fixture({ token: { ...good, ...patch } }); const result = await f.handle(request(), "me");
    assert.equal(result.status, 401, JSON.stringify(patch)); cors(result);
    assert.deepEqual(f.calls.map(call => call.name), ["introspect"]);
  }
  const withoutIssuer = fixture();
  const result = await withoutIssuer.handle(request(), "me");
  assert.equal(result.status, 200);
  assert.deepEqual(await result.json(), A);
  assert.deepEqual(withoutIssuer.calls.map(call => call.name), ["introspect", "matrix_resolve_principal"]);
});

test("cookies cannot authenticate a browser; native Origin refusal and client binding remain unchanged", async () => {
  const f = fixture(); const req = request(); req.headers.delete("authorization"); req.headers.set("cookie", "access_token=forged");
  const result = await f.handle(req, "me"); assert.equal(result.status, 401); cors(result); assert.deepEqual(f.calls, []);
  const mac = fixture({ native: true }); assert.equal((await mac.handle(request(), "me")).status, 403); assert.deepEqual(mac.calls, []);
  const wrong = fixture({ native: true, token: claims() });
  assert.equal((await wrong.handle(new Request("https://api.example/api/matrix/v1/me", { headers: { authorization: "Bearer test" } }), "me")).status, 401);
});

test("the browser cannot enroll, invoke, lease, mutate agents or use native app surfaces", async () => {
  const forbidden: Array<[MatrixResource, string]> = [["executor", "POST"], ["invocation", "POST"], ["lease", "POST"],
    ["agent-identity", "POST"], ["agents", "POST"], ["wallet", "POST"], ["assistant", "GET"], ["apps", "GET"],
    [{ kind: "agent", id: agentPrincipal, action: "retire" }, "DELETE"],
    [{ kind: "agent", id: agentPrincipal, action: "definition" }, "GET"]];
  for (const [resource, method] of forbidden) {
    const f = fixture(); const result = await f.handle(request(method), resource);
    assert.equal(result.status, 404); cors(result); assert.deepEqual(f.calls, []);
  }
});

test("bootstrap is the existing idempotent assistant operation, never a caller-selected principal", async () => {
  const f = fixture(); const first = await f.handle(request("POST", "/assistant", {}, {}), "assistant");
  const again = await f.handle(request("POST", "/assistant", {}, {}), "assistant");
  assert.equal(first.status, 200); cors(first); assert.deepEqual(await first.json(), await again.json());
  assert.ok(f.calls.filter(call => call.name.startsWith("matrix_agent_") || call.name === "matrix_starter_grant").every(call => call.args.p_owner === A.principal));
  const forged = fixture(); assert.equal((await forged.handle(request("POST", "/assistant", {}, { owner: B.principal }), "assistant")).status, 400);
  assert.ok(!forged.calls.some(call => call.name === "matrix_agent_provision_begin"));
  const agents = fixture(); const listed = await agents.handle(request("GET", "/agents"), "agents");
  assert.equal(listed.status, 200); cors(listed); assert.deepEqual(agents.calls.at(-1)?.args, { owner: A.principal });
});

test("provider refusal, suspended owner and per-owner bounds remain typed CORS errors, never empty results", async () => {
  for (const [options, status] of [[{ masFailure: true }, 503], [{ suspended: true }, 403],
    [{ failure: new MatrixAuthorityError(429, undefined, 42) }, 429]] as const) {
    const result = await fixture(options).handle(request(), "me");
    assert.equal(result.status, status); cors(result); assert.deepEqual(await result.json(), { error: `matrix_${status}` });
    if (status === 429) assert.equal(result.headers.get("retry-after"), "42");
  }
  const f = fixture(); const rejected = await f.handle(request("GET", `/wallet?principal=${B.principal}`), "wallet");
  assert.equal(rejected.status, 400); cors(rejected); assert.ok(!f.calls.some(call => call.name === "matrix_wallet"));
});
