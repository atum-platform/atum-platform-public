import assert from "node:assert/strict";
import { test } from "node:test";
import { matrixDomainHandler, type Rpc } from "./matrix-authority.ts";
import { matrixAliasDirectory, matrixAliasRpcError } from "./matrix-alias-directory.ts";
import { matrixAliasContacts } from "./matrix-alias-contacts.ts";

// The batch contact-handle route through the real domain handler: bearer, content type, body
// bound, typed refusals and the shared-room rule. SQL (0405) and Synapse are fakes.
const issuer = "https://mas.example/";
const ANN = { token: "token-ann", subject: "01J9ZQ4X7T3H2K5M8N0P6R1ANN", principal: "17700000-0000-4000-8000-0000000000a1",
  matrixUser: "@user-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa:atum.example" };
const POON = "@user-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb:atum.example";
const STRANGER = "@user-cccccccccccccccccccccccccccccccc:atum.example";

function fixture(options: { limited?: boolean } = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const synapse: string[] = [];
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "matrix_resolve_principal") return { issuer: args.p_issuer, subject: ANN.subject, principal: ANN.principal };
    if (name === "matrix_human_user_recorded") return true;
    if (name === "alias_directory_contacts") {
      if (options.limited) throw matrixAliasRpcError({ code: "PT429", message: "alias_rate_limited", details: "42" });
      const handles: Record<string, string> = { [POON]: "poon", [STRANGER]: "stranger" };
      return { caller: ANN.matrixUser, contacts: (args.p_matrix_users as string[]).map(matrixUser =>
        ({ matrixUser, handle: handles[matrixUser] ?? null, linked: false })) };
    }
    throw new Error(`unexpected ${name}`);
  };
  const rooms: Record<string, string[]> = {
    [ANN.matrixUser]: ["!shared:atum.example"], [POON]: ["!shared:atum.example"], [STRANGER]: ["!elsewhere:atum.example"] };
  const mas = {
    async introspect(token: string) {
      return { active: token === ANN.token, sub: ANN.subject, client_id: "native", token_type: "access_token",
        scope: "openid", nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 3600 };
    },
    async synapseJoinedRooms(user: string) { synapse.push(user); return rooms[user] ?? []; },
    async userDiscoveryEnabled(user:string) { return user!==STRANGER; },
    async userMatrixId() { return ANN.matrixUser; },
  };
  const handle = matrixDomainHandler({ issuer, nativeClientId: "native" }, mas as never, rpc,
    undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
    matrixAliasDirectory(rpc, { contacts: matrixAliasContacts({ rpc, mas: mas as never }) }));
  return { calls, synapse, handle };
}
const resource = { kind: "alias", action: "contacts" } as const;
const post = (body: unknown, headers: Record<string, string> = {}) =>
  new Request("https://api.example/api/matrix/v1/aliases/contacts", { method: "POST",
    headers: { authorization: `Bearer ${ANN.token}`, "content-type": "application/json", ...headers },
    body: typeof body === "string" ? body : JSON.stringify(body) });

test("a shared-room contact shows their handle, a stranger's is null, and the answer carries nothing else", async () => {
  const f = fixture();
  const response = await f.handle(post({ matrixUsers: [POON, STRANGER] }), resource);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.deepEqual(await response.json(), { contacts: [{ matrixUser: POON, handle: "poon" }, { matrixUser: STRANGER, handle: null }] });
  assert.deepEqual(f.calls.find(call => call.name === "alias_directory_contacts")?.args,
    { p_owner: ANN.principal, p_matrix_users: [POON, STRANGER] });
});

test("the route takes a bearer-only JSON POST: no cookie, no Origin, no principal header, no GET, no other type", async () => {
  const f = fixture();
  for (const request of [
    post({ matrixUsers: [POON] }, { cookie: "sb=1" }),
    post({ matrixUsers: [POON] }, { origin: "https://evil.example" }),
    post({ matrixUsers: [POON] }, { "x-atum-principal": ANN.principal }),
  ]) assert.equal((await f.handle(request, resource)).status, 403);
  assert.equal((await f.handle(post({ matrixUsers: [POON] }, { "content-type": "text/plain" }), resource)).status, 400);
  assert.equal((await f.handle(new Request("https://api.example/api/matrix/v1/aliases/contacts?matrixUsers=" + encodeURIComponent(POON),
    { headers: { authorization: `Bearer ${ANN.token}` } }), resource)).status, 400);
  assert.equal((await f.handle(new Request("https://api.example/api/matrix/v1/aliases/contacts", { method: "POST",
    headers: { "content-type": "application/json" }, body: "{}" }), resource)).status, 401);
  assert.equal(f.calls.filter(call => call.name === "alias_directory_contacts").length, 0);
  assert.equal(f.synapse.length, 0);
});

test("malformed, duplicate, unbounded and oversized bodies are 400 and read nothing", async () => {
  const f = fixture();
  const many = Array.from({ length: 51 }, (_, n) => `@user-${n.toString(16).padStart(32, "0")}:atum.example`);
  for (const body of ["not json", "[]", { matrixUsers: [] }, { matrixUsers: many }, { matrixUsers: [POON, POON] },
    { matrixUsers: ["@Poon:atum.example"] }, { matrixUsers: [POON], owner: ANN.principal },
    JSON.stringify({ matrixUsers: [POON], padding: "x".repeat(17_000) })])
    assert.equal((await f.handle(post(body), resource)).status, 400, JSON.stringify(body).slice(0, 60));
  assert.equal(f.calls.filter(call => call.name === "alias_directory_contacts").length, 0);
  assert.equal(f.synapse.length, 0);
});

test("a spent budget is 429 with Retry-After, never an empty answer", async () => {
  const f = fixture({ limited: true });
  const response = await f.handle(post({ matrixUsers: [POON] }), resource);
  assert.equal(response.status, 429);
  assert.equal(response.headers.get("retry-after"), "42");
  assert.deepEqual(await response.json(), { error: "matrix_429" });
});

test("an unconfigured route is 503, not an empty answer", async () => {
  const rpc: Rpc = async (name, args) => {
    if (name === "matrix_resolve_principal") return { issuer: args.p_issuer, subject: ANN.subject, principal: ANN.principal };
    if (name === "matrix_human_user_recorded") return true;
    throw new Error(`unexpected ${name}`);
  };
  const mas = { async introspect() { return { active: true, sub: ANN.subject, client_id: "native", token_type: "access_token",
    scope: "openid", nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 3600 }; } };
  const handle = matrixDomainHandler({ issuer, nativeClientId: "native" }, mas as never, rpc,
    undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
    matrixAliasDirectory(rpc));
  const response = await handle(post({ matrixUsers: [POON] }), resource);
  assert.equal(response.status, 503);
});

test('explicit contacts/2 crosses the authenticated HTTP boundary while the SQL seam is still legacy',async()=>{
  const f=fixture();
  const response=await f.handle(post({schemaVersion:2,matrixUsers:[POON,STRANGER]}),resource);
  assert.equal(response.status,200);
  assert.deepEqual(await response.json(),{schemaVersion:2,revision:0,contacts:[
    {matrixUser:POON,status:'resolved',handle:'poon',generation:1},
    {matrixUser:STRANGER,status:'unknown',handle:null,generation:null},
  ]});
});
