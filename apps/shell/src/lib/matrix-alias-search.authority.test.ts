import assert from "node:assert/strict";
import { test } from "node:test";
import { matrixDomainHandler, type Rpc } from "./matrix-authority.ts";
import { matrixAliasDirectory, matrixAliasRpcError } from "./matrix-alias-directory.ts";
import { matrixPeopleSearch } from "./matrix-people-search.ts";

// Real domain handler and exact-email adapter. MAS and the rate-limit store are fakes.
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
    async userByEmail() { return { matrixUser: POON }; },
    async userDiscoveryEnabled() { return true; },
    async synapseUserAccountData() { return {}; },
    async userMatrixId() { return ANN.matrixUser; },
  };
  const handle = matrixDomainHandler({ issuer, nativeClientId: "native" }, mas as never, rpc,
    undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
    matrixAliasDirectory(rpc, { peopleSearch: matrixPeopleSearch({ mas: mas as never, consume: async () => ({ allowed: !options.limited, retryAfterSeconds: 42 }) }) }));
  return { calls, synapse, handle };
}
const resource = { kind: "alias", action: "search" } as const;
const post = (body: unknown, headers: Record<string, string> = {}) =>
  new Request("https://api.example/api/matrix/v1/aliases/search", { method: "POST",
    headers: { authorization: `Bearer ${ANN.token}`, "content-type": "application/json", ...headers },
    body: typeof body === "string" ? body : JSON.stringify(body) });


test("exact email POST traverses real domain handler and people-search adapter", async () => {
  const f = fixture();
  const response = await f.handle(post({ email: "person@example.com" }), resource);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { kind: "search", matrixUser: POON });
});
test("search enforces authentication, JSON, method, bounded body and search shape", async () => {
  const f = fixture();
  for (const input of ["invalid", "[]", {}, { email: "UPPER@example.com" }, { email: "person@example.com", owner: ANN.principal }, { email: "x".repeat(5000) }])
    assert.equal((await f.handle(post(input), resource)).status, 400);
  assert.equal((await f.handle(post({ email: "person@example.com" }, { authorization: "" }), resource)).status, 401);
  assert.equal((await f.handle(post({ email: "person@example.com" }, { "content-type": "text/plain" }), resource)).status, 400);
  assert.equal((await f.handle(new Request("https://api.example/api/matrix/v1/aliases/search?email=person@example.com", { headers: { authorization: `Bearer ${ANN.token}` } }), resource)).status, 400);
  assert.equal((await fixture({ limited: true }).handle(post({ email: "person@example.com" }), resource)).status, 429);
});
