import assert from "node:assert/strict";
import { test } from "node:test";
import { matrixDomainHandler, MatrixAuthorityError, type Rpc } from "./matrix-authority.ts";
import { matrixAliasDirectory } from "./matrix-alias-directory.ts";

// Two people as MAS and SQL know them. Their Matrix IDs exist only in MAS.
const issuer = "https://mas.example/";
const people = {
  "token-ann": { subject: "01J9ZQ4X7T3H2K5M8N0P6R1ANN", principal: "17700000-0000-4000-8000-0000000000a1",
    matrixUser: "@user-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa:atum.example" },
  "token-bob": { subject: "01J9ZQ4X7T3H2K5M8N0P6R1BOB", principal: "17700000-0000-4000-8000-0000000000b1",
    matrixUser: "@bob:atum.example" },
} as const;
const bySubject = new Map<string, (typeof people)[keyof typeof people]>(Object.values(people).map(person => [person.subject, person]));
const handles: Record<string, string> = { ann: people["token-ann"].principal, bob: people["token-bob"].principal };

function fixture(options: { masDown?: boolean; recordDown?: boolean; withoutMatrixId?: boolean; directoryLimited?: boolean;
  appWorkspace?: Parameters<typeof matrixDomainHandler>[4] } = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const recorded = new Map<string, string>();
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "matrix_resolve_principal") {
      const person = bySubject.get(args.p_subject as string)!;
      return { issuer: args.p_issuer, subject: person.subject, principal: person.principal };
    }
    if (name === "roster_policy_effective") return { audience: "public", entries: [] };
    if (name === "matrix_human_user_recorded") return recorded.has(args.p_owner as string);
    if (name === "matrix_human_user_record") {
      if (options.recordDown) throw new MatrixAuthorityError(503);
      recorded.set(args.p_owner as string, args.p_matrix_user as string);
      return { matrixUser: args.p_matrix_user, replayed: false };
    }
    // The 0177 lookup as SQL answers it: a person's matrixUser is their recorded ID, within
    // the caller's lookup budget (a spent one is PT429 with the seconds to wait).
    if (name === "alias_directory_lookup") {
      if (options.directoryLimited) throw new MatrixAuthorityError(429, undefined, 37);
      const principal = handles[args.p_handle as string];
      return principal
        ? { handle: args.p_handle, state: "assigned", principal, kind: "human", generation: 1, matrixUser: recorded.get(principal) ?? null }
        : { handle: args.p_handle, state: "available" };
    }
    if (name === "alias_of") return { handle: "bob", generation: 1 };
    if (name === "alias_directory_check") return { handle: args.p_handle, available: true, code: null };
    if (name === "alias_claim") return { handle: args.p_handle, state: "assigned", principal: args.p_target, generation: 1 };
    if (name === "matrix_agent_provision_begin")
      return { state: "bound", agentPrincipal: "17700000-0000-4000-8000-0000000000c1", matrixUser: "@agent-cccccccccccccccccccc:atum.example" };
    if (name === "matrix_starter_grant") return { state: "deferred" };
    throw new Error(`unexpected ${name}`);
  };
  const mas = {
    async introspect(token: string) {
      const person = people[token as keyof typeof people];
      return { active: Boolean(person), sub: person?.subject, client_id: "native", token_type: "access_token",
        scope: "openid", nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 3600 };
    },
    ...(options.withoutMatrixId ? {} : {
      async userMatrixId(binding: { issuer: string; masUser: string }) {
        calls.push({ name: "userMatrixId", args: binding });
        if (options.masDown || binding.issuer !== issuer) throw new MatrixAuthorityError(503);
        return bySubject.get(binding.masUser)!.matrixUser;
      },
    }),
  };
  const reports: Array<{ event: string; fields: unknown }> = [];
  const handle = matrixDomainHandler({ issuer, nativeClientId: "native" }, mas as never, rpc,
    undefined, options.appWorkspace, undefined, undefined, (event, fields) => { reports.push({ event, fields }); },
    undefined, undefined, undefined, undefined, undefined, undefined, matrixAliasDirectory(rpc));
  return { calls, recorded, reports, handle };
}

const get = (path: string, token: string) =>
  new Request(`https://api.example/api/matrix/v1${path}`, { headers: { authorization: `Bearer ${token}` } });
const lookup = (handle: string, token: string) => get(`/aliases/lookup?handle=${handle}`, token);
const recordCalls = (calls: Array<{ name: string; args: Record<string, unknown> }>) =>
  calls.filter(call => call.name === "matrix_human_user_record").map(call => call.args);

test("a person found by @handle can be messaged once their own ID is recorded", async () => {
  const f = fixture();
  const before = await f.handle(lookup("bob", "token-ann"), { kind: "alias", action: "lookup" });
  assert.equal(before.status, 200);
  assert.equal((await before.json()).matrixUser, null, "Bob has not used Atum since; nothing to message yet");

  // Bob opens his handle settings (or signs in): his own ID is recorded from MAS.
  assert.equal((await f.handle(get("/aliases/current", "token-bob"), { kind: "alias", action: "current" })).status, 200);

  const after = await f.handle(lookup("bob", "token-ann"), { kind: "alias", action: "lookup" });
  assert.deepEqual(await after.json(), { handle: "bob", state: "assigned", principal: people["token-bob"].principal,
    kind: "human", generation: 1, matrixUser: people["token-bob"].matrixUser });
  // Ann's own searches recorded Ann.
  const annLookup = await f.handle(lookup("ann", "token-bob"), { kind: "alias", action: "lookup" });
  assert.equal((await annLookup.json()).matrixUser, people["token-ann"].matrixUser);
});

test("only the MAS-resolved caller's own identity is ever recorded, with MAS's value", async () => {
  const f = fixture();
  await f.handle(lookup("bob", "token-ann"), { kind: "alias", action: "lookup" });
  assert.deepEqual(recordCalls(f.calls), [{ p_owner: people["token-ann"].principal, p_issuer: issuer,
    p_mas_user: people["token-ann"].subject, p_matrix_user: people["token-ann"].matrixUser }]);
  assert.deepEqual(f.calls.filter(call => call.name === "userMatrixId").map(call => call.args),
    [{ issuer, masUser: people["token-ann"].subject }], "looking someone up never reads their MAS account");

  // A client has no way to name a Matrix ID or another person: authority-shaped input is refused.
  const forged = await f.handle(get(`/aliases/lookup?handle=bob&matrixUser=${encodeURIComponent("@evil:x")}`, "token-ann"),
    { kind: "alias", action: "lookup" });
  assert.equal(forged.status, 400);
  assert.equal(recordCalls(f.calls).length, 1);
});

test("every directory action and first sign-in record the person; other routes do not", async () => {
  for (const [request, resource] of [
    [get("/aliases/check?handle=bobby", "token-bob"), { kind: "alias", action: "check" }],
    [get("/aliases/current", "token-bob"), { kind: "alias", action: "current" }],
    [new Request("https://api.example/api/matrix/v1/aliases/claim", { method: "POST",
      headers: { authorization: "Bearer token-bob", "content-type": "application/json" },
      body: JSON.stringify({ handle: "bobby", requestId: "17700000-0000-4000-8000-0000000000d1" }) }), { kind: "alias", action: "claim" }],
    [new Request("https://api.example/api/matrix/v1/assistant", { method: "POST",
      headers: { authorization: "Bearer token-bob", "content-type": "application/json" }, body: "{}" }), "assistant"],
  ] as const) {
    const f = fixture();
    const response = await f.handle(request, resource);
    assert.equal(response.status, 200, JSON.stringify(resource));
    assert.deepEqual(f.recorded, new Map([[people["token-bob"].principal, people["token-bob"].matrixUser]]), JSON.stringify(resource));
  }
  const f = fixture();
  const me = await f.handle(get("/me", "token-bob"), "me");
  assert.equal(me.status, 200);
  assert.deepEqual(f.calls.map(call => call.name), ["matrix_resolve_principal", "roster_policy_effective"]);
  assert.equal(f.recorded.size, 0);
});

test("a MAS or database problem never changes what the person gets back", async () => {
  for (const options of [{ masDown: true }, { recordDown: true }, { withoutMatrixId: true }]) {
    const f = fixture(options);
    const response = await f.handle(lookup("ann", "token-bob"), { kind: "alias", action: "lookup" });
    assert.equal(response.status, 200, JSON.stringify(options));
    assert.deepEqual(await response.json(), { handle: "ann", state: "assigned", principal: people["token-ann"].principal,
      kind: "human", generation: 1, matrixUser: null });
    assert.equal(f.recorded.size, 0);
    if (!options.withoutMatrixId) assert.deepEqual(f.reports, [{ event: "atum_matrix_human_user_unrecorded",
      fields: { reason: options.masDown ? "mas_unavailable" : "record_refused" } }], "a fixed reason, never who");
    const provisioned = await f.handle(new Request("https://api.example/api/matrix/v1/assistant", { method: "POST",
      headers: { authorization: "Bearer token-ann", "content-type": "application/json" }, body: "{}" }), "assistant");
    assert.equal(provisioned.status, 200, JSON.stringify(options));
    assert.equal((await provisioned.json()).agentPrincipal, "17700000-0000-4000-8000-0000000000c1");
  }
});

test("a malformed directory request is refused before anything is read for the caller's ID", async () => {
  for (const [request, resource] of [
    [get("/aliases/lookup?handle=bob&assistantId=17700000-0000-4000-8000-0000000000c1", "token-ann"), { kind: "alias", action: "lookup" }],
    [get(`/aliases/check?handle=${"b".repeat(34)}`, "token-ann"), { kind: "alias", action: "check" }],
    [get("/aliases/current?owner=17700000-0000-4000-8000-0000000000b1", "token-ann"), { kind: "alias", action: "current" }],
    [new Request("https://api.example/api/matrix/v1/aliases/claim", { method: "POST",
      headers: { authorization: "Bearer token-ann", "content-type": "application/json" },
      body: JSON.stringify({ handle: "annie", requestId: "not-a-uuid" }) }), { kind: "alias", action: "claim" }],
  ] as const) {
    const f = fixture();
    const response = await f.handle(request, resource);
    assert.equal(response.status, 400, JSON.stringify(resource));
    assert.deepEqual(f.calls.map(call => call.name), ["matrix_resolve_principal"],
      `${resource.action}: no SQL state read, no MAS read, no record`);
  }
});

test("a spent lookup budget answers 429 with Retry-After, and the caller is still recorded", async () => {
  const f = fixture({ directoryLimited: true });
  const response = await f.handle(lookup("bob", "token-ann"), { kind: "alias", action: "lookup" });
  assert.equal(response.status, 429);
  assert.equal(response.headers.get("retry-after"), "37");
  assert.deepEqual(await response.json(), { error: "matrix_429" }, "nothing about the handle is revealed");
  assert.deepEqual(f.recorded, new Map([[people["token-ann"].principal, people["token-ann"].matrixUser]]));
});

test("opening a panel or launching an app records the person BEFORE the workspace runs; other app routes do not record", async () => {
  for (const [path, method, action, recordsFirst] of [
    ["/apps/moon/panel-link", "POST", "panel-link", true],
    ["/apps/moon/panel-link", "GET", "panel-link", true],
    ["/apps/moon/launch", "POST", "launch", true],
    ["/apps/moon/manifest", "GET", "manifest", false],
  ] as const) {
    let recordedWhenWorkspaceRan: boolean | null = null;
    let holder: ReturnType<typeof fixture> | undefined;
    const f = fixture({ appWorkspace: (async (owner: { principal: string }) => {
      // The workspace is where the SQL issue/status runs: the mapping must already exist by then.
      recordedWhenWorkspaceRan = holder!.recorded.has(owner.principal);
      holder!.calls.push({ name: "workspace", args: {} });
      return { ok: true };
    }) as never });
    holder = f;
    const request = method === "GET" ? get(path, "token-bob")
      : new Request(`https://api.example/api/matrix/v1${path}`, { method, headers: { authorization: "Bearer token-bob", "content-type": "application/json" }, body: "{}" });
    const response = await f.handle(request, { kind: "app", slug: "moon", action } as never);
    const label = `${method} ${path}`;
    assert.equal(response.status, 200, label);
    const order = f.calls.map(call => call.name);
    assert.ok(order.includes("workspace"), label);
    if (recordsFirst) {
      assert.equal(recordedWhenWorkspaceRan, true, `${label}: recorded before the workspace ran`);
      assert.ok(order.indexOf("matrix_human_user_record") >= 0 && order.indexOf("matrix_human_user_record") < order.indexOf("workspace"), `${label}: ${order.join(",")}`);
      assert.equal(f.recorded.get(people["token-bob"].principal), people["token-bob"].matrixUser, label);
    } else {
      assert.equal(recordedWhenWorkspaceRan, false, label);
      assert.equal(f.recorded.size, 0, label);
    }
  }
  // A MAS outage never blocks the workspace call or changes its answer here; the 503-vs-403 mapping of the SQL refusal that
  // follows is asserted through the real workspace in __tests__/matrix-app-workspace.test.ts.
  const down = fixture({ masDown: true, appWorkspace: (async () => ({ ok: true })) as never });
  const response = await down.handle(new Request("https://api.example/api/matrix/v1/apps/moon/panel-link", { method: "POST",
    headers: { authorization: "Bearer token-bob", "content-type": "application/json" }, body: "{}" }), { kind: "app", slug: "moon", action: "panel-link" } as never);
  assert.equal(response.status, 200);
  assert.equal(down.recorded.size, 0);
});
