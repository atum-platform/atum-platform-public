import assert from "node:assert/strict";
import { test } from "node:test";
import { listAgentSources, matrixAgentSources, type AgentSourceRegistration } from "./agent-sources.ts";
import type { DomainIdentity, Rpc } from "./matrix-authority.ts";

const owner: DomainIdentity = {
  issuer: "https://mas.test/",
  subject: "OWNER",
  principal: "34200000-0000-4000-8000-000000000001",
};
const agent = "34200000-0000-4000-8000-000000000002";
const assistant = "34200000-0000-4000-8000-000000000005";
const appId = "00000000-0000-4000-8000-000000000002";
const macDevice = "34200000-0000-4000-8000-000000000003";

function authorities(options: { google?: "available" | "not_configured"; appId?: string; slug?: string;
  gateRevision?: number; gates?: Partial<Record<"google" | "folders" | "messages" | "browser" | "location" | "team_spaces", boolean>> } = {}) {
  const application = options.appId ?? appId;
  return {
    profile: "atum.agent-source-authorities/1",
    ownerPrincipal: owner.principal,
    agentPrincipal: agent,
    gateRevision: options.gateRevision ?? 0,
    gates: { google: true, folders: true, messages: true, browser: true, location: true, team_spaces: true,
      ...options.gates },
    authorities: [
      { resolver: "google_owner", availability: options.google ?? "available",
        connectionRef: `google:${owner.principal}`, scopeRef: `google:${owner.principal}`,
        authorityRevision: options.google === "not_configured" ? 0 : 9 },
      { resolver: "matrix_owner", availability: "available",
        connectionRef: `matrix:${owner.principal}`, scopeRef: `matrix-owner:${owner.principal}`, authorityRevision: 1 },
      { resolver: "conversation", availability: "available",
        connectionRef: `matrix:${owner.principal}`, scopeRef: "matrix-room:" + "a".repeat(64), authorityRevision: 7 },
      { resolver: "agent_home", availability: "available",
        connectionRef: "home:34200000-0000-4000-8000-000000000004",
        scopeRef: "home:34200000-0000-4000-8000-000000000004", authorityRevision: 4 },
      { resolver: "mac_home", availability: "available", deviceServiceId: macDevice,
        connectionRef: `device:${macDevice}`,
        scopeRef: "home:34200000-0000-4000-8000-000000000004", authorityRevision: 12 },
      { resolver: "matrix_owner_room", integrationRef: options.slug ?? "moon", appId: application,
        roomId: "!moon:matrix.test", botUserId: "@app-moon:matrix.test", availability: "available",
        connectionRef: `matrix:${owner.principal}`, scopeRef: "matrix-room:" + "b".repeat(64), authorityRevision: 11 },
    ],
  };
}

const sourceTemplate = {
  id: "chat", kind: "matrix.bot-room", optOutGate: "team_spaces" as const, revision: 1,
  readCapabilities: [{ operationRef: "matrix.read_scoped_room", backgroundSafe: true }],
  scan: { operationRef: "matrix.read_scoped_room", cursorSemantics: "opaque-v1" as const },
  provenanceTags: ["app-declared", "matrix-derived"], policyTags: ["owner-only"],
};
const moonRegistration: AgentSourceRegistration = {
  appId, specialist: { id: "moon" }, agentSources: [sourceTemplate],
};

function deps(value: unknown, registrations: () => AgentSourceRegistration[] = () => [moonRegistration], room = true) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc: Rpc = async (name, args) => { calls.push({ name, args }); return value; };
  return { calls, value: { rpc, registrations, now: () => 1_793_242_800_000,
    verifyAppRoom: async () => room } };
}

test("live grants project built-ins, exact Mac descriptors and Moon ON by default without enrollment", async () => {
  const fixture = deps(authorities());
  const projected = await listAgentSources(fixture.value, owner, agent);
  assert.deepEqual(projected.access.sources.map(source => source.descriptor.id), [
    `app:${appId}:chat`, "atum_chats", "conversation", "google_calendar", "google_drive", "google_mail",
    "mac_browser_history", "mac_files", "mac_location", "mac_messages", "memory",
  ]);
  assert.ok(projected.access.sources.every(source => source.availability === "available"));
  assert.deepEqual(projected.admission.sources.map(source => source.descriptor.id),
    projected.access.sources.map(source => source.descriptor.id));
  assert.deepEqual(fixture.calls, [{ name: "agent_source_authority_snapshot",
    args: { p_owner: owner.principal, p_agent: agent } }]);
  assert.ok(!JSON.stringify(fixture.calls).match(/enroll|enable|consent/u));
});

test("native admission is owning-Mac-only and existing gate data removes a disabled descriptor", async () => {
  const fixture = deps(authorities());
  const native = await listAgentSources(fixture.value, owner, agent, {
    kind: "native",
    deviceServiceId: macDevice,
    gateEnabled: gate => gate !== "messages",
  });
  const nativeMac = native.admission.sources.filter(source => source.descriptor.id.startsWith("mac_"));
  assert.deepEqual(nativeMac.map(source => [source.descriptor.id, source.descriptor.kind,
    source.descriptor.scan?.operationRef]), [
    ["mac_browser_history", "mac.browser-history", "mac.list_browser_history"],
    ["mac_files", "mac.files", "mac.list_recent_files"],
    ["mac_location", "mac.location", "mac.read_city_location"],
  ]);
  const disabled = native.access.sources.find(source => source.descriptor.id === "mac_messages")!;
  assert.equal(disabled.availability, "not_authorized");
  assert.equal(disabled.binding, null);

  const cloud = await listAgentSources(fixture.value, owner, agent, { kind: "cloud" });
  const cloudMac = cloud.access.sources.filter(source => source.descriptor.id.startsWith("mac_"));
  assert.ok(cloudMac.every(source => source.availability === "available"
    && source.backgroundEligibility === "operation_unresolved" && source.binding !== null));
  assert.ok(!cloud.admission.sources.some(source => source.descriptor.id.startsWith("mac_")));

  const otherMac = await listAgentSources(fixture.value, owner, agent, {
    kind: "native",
    deviceServiceId: "34200000-0000-4000-8000-000000000099",
  });
  assert.ok(!otherMac.admission.sources.some(source => source.descriptor.id.startsWith("mac_")));
});

test("cloud admission applies live Google and Team Space gates to built-ins and app rooms", async () => {
  const offAuthority = authorities({ gateRevision: 4, gates: { google: false, team_spaces: false } });
  const off = await listAgentSources(deps(offAuthority).value, owner, agent, { kind: "cloud" });
  for (const id of ["google_mail", "google_calendar", "google_drive", "atum_chats", `app:${appId}:chat`]) {
    const entry = off.access.sources.find(source => source.descriptor.id === id)!;
    assert.equal(entry.availability, "not_authorized", id);
    assert.equal(entry.binding, null, id);
    assert.ok(!off.admission.sources.some(source => source.descriptor.id === id), id);
  }
  const ownerOff = await listAgentSources(deps(offAuthority).value, owner, agent);
  assert.ok(!ownerOff.admission.sources.some(source => ["google_mail", "google_calendar", "google_drive",
    "atum_chats", `app:${appId}:chat`].includes(source.descriptor.id)),
  "owner discovery applies the same live gates");

  const on = await listAgentSources(deps(authorities({ gateRevision: 5 })).value, owner, agent, { kind: "cloud" });
  for (const id of ["google_mail", "google_calendar", "google_drive", "atum_chats", `app:${appId}:chat`]) {
    assert.ok(on.admission.sources.some(source => source.descriptor.id === id), id);
  }
  assert.notEqual(on.admission.snapshotDigest, off.admission.snapshotDigest);
  assert.notEqual(on.admission.sources.find(source => source.descriptor.id === "google_mail")!.binding.authorityRevision,
    (await listAgentSources(deps(authorities({ gateRevision: 3 })).value, owner, agent, { kind: "cloud" }))
      .admission.sources.find(source => source.descriptor.id === "google_mail")!.binding.authorityRevision,
    "gate revision participates in the binding fence");
});

test("disconnected Google stays discoverable but cannot enter the admitted snapshot", async () => {
  const projected = await listAgentSources(deps(authorities({ google: "not_configured" })).value, owner, agent);
  const google = projected.access.sources.filter(source => source.descriptor.id.startsWith("google_"));
  assert.equal(google.length, 3);
  assert.ok(google.every(source => source.availability === "not_configured" && source.binding === null));
  assert.ok(!projected.admission.sources.some(source => source.descriptor.id.startsWith("google_")));
});

test("a room departure removes app-room admission without hiding the descriptor", async () => {
  const projected = await listAgentSources(deps(authorities(), () => [moonRegistration], false).value, owner, agent);
  const moon = projected.access.sources.find(source => source.descriptor.id === `app:${appId}:chat`)!;
  assert.equal(moon.availability, "not_authorized");
  assert.equal(moon.binding, null);
  assert.ok(!projected.admission.sources.some(source => source.descriptor.id === moon.descriptor.id));
});

test("an approved previously unknown app needs only registration data on the generic room resolver", async () => {
  const unknownId = "34200000-0000-4000-8000-000000000099";
  const registration: AgentSourceRegistration = {
    appId: unknownId, specialist: { id: "future_app_342" }, agentSources: [sourceTemplate],
  };
  const projected = await listAgentSources(deps(authorities({ appId: unknownId, slug: "future_app_342" }),
    () => [registration]).value, owner, agent);
  assert.ok(projected.admission.sources.some(source => source.descriptor.id === `app:${unknownId}:chat`));
  assert.equal(projected.admission.sources.find(source => source.descriptor.id === `app:${unknownId}:chat`)!
    .descriptor.scan?.operationRef, "matrix.read_scoped_room");
  const disabled = await listAgentSources(deps(authorities({ appId: unknownId, slug: "future_app_342",
    gateRevision: 2, gates: { team_spaces: false } }), () => [registration]).value, owner, agent, { kind: "cloud" });
  assert.ok(!disabled.admission.sources.some(source => source.descriptor.id === `app:${unknownId}:chat`));
});

test("the owner source route resolves the distinct assistant ID before projecting principal authority", async () => {
  const fixture = deps(authorities());
  const rpc: Rpc = async (name, args) => name === "matrix_agents_projection"
    ? [{ id: assistant, principal: agent, status: "active" }]
    : fixture.value.rpc(name, args);
  const handle = matrixAgentSources({ ...fixture.value, rpc });
  const response = await handle(owner, new Request(`https://api.test/api/matrix/v1/agents/${assistant}/sources`),
    { kind: "agent", id: assistant, action: "sources" });
  assert.equal(response.status, 200);
  assert.equal((await response.json() as { profile: string }).profile, "atum.agent-sources/1");
  assert.deepEqual(fixture.calls, [{ name: "agent_source_authority_snapshot",
    args: { p_owner: owner.principal, p_agent: agent } }]);
  await assert.rejects(() => handle(owner, new Request(`https://api.test/api/matrix/v1/agents/${assistant}/sources?owner=x`),
    { kind: "agent", id: assistant, action: "sources" }));
});

test("the separate owner gate transport reads and CAS-writes the complete live snapshot", async () => {
  const gates = { google: false, folders: true, messages: false, browser: true, location: true, team_spaces: false };
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "matrix_agents_projection") return [{ id: assistant, principal: agent, status: "active" }];
    return { profile: "atum.agent-source-gates/1", revision: name.endsWith("write") ? 8 : 7, gates };
  };
  const handle = matrixAgentSources({ rpc, registrations: () => [moonRegistration],
    verifyAppRoom: async () => true });
  const resource = { kind: "agent", id: assistant, action: "source-gates" } as const;
  const read = await handle(owner, new Request(`https://api.test/api/matrix/v1/agents/${assistant}/source-gates`), resource);
  assert.equal(read.status, 200);
  assert.deepEqual(await read.json(), { profile: "atum.agent-source-gates/1", revision: 7, gates });
  const input = { profile: "atum.agent-source-gates/1", requestId: "34200000-0000-4000-8000-000000000077",
    expectedRevision: 7, gates };
  const written = await handle(owner, new Request(`https://api.test/api/matrix/v1/agents/${assistant}/source-gates`, {
    method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify(input),
  }), resource);
  assert.equal((await written.json() as { revision: number }).revision, 8);
  assert.deepEqual(calls, [
    { name: "matrix_agents_projection", args: { p_owner: owner.principal } },
    { name: "agent_source_gates_read", args: { p_owner: owner.principal, p_agent: agent } },
    { name: "matrix_agents_projection", args: { p_owner: owner.principal } },
    { name: "agent_source_gates_write", args: { p_owner: owner.principal, p_agent: agent, p_input: input } },
  ]);

  const conflictHandle = matrixAgentSources({
    rpc: async name => name === "matrix_agents_projection"
      ? [{ id: assistant, principal: agent, status: "active" }]
      : ({ profile: "atum.agent-source-gates/1", error: "revision_conflict",
          current: { profile: "atum.agent-source-gates/1", revision: 8, gates } }),
    registrations: () => [moonRegistration], verifyAppRoom: async () => true,
  });
  const conflict = await conflictHandle(owner,
    new Request(`https://api.test/api/matrix/v1/agents/${assistant}/source-gates`, {
      method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ ...input, expectedRevision: 7 }),
    }), resource);
  assert.equal(conflict.status, 409);
  assert.equal((await conflict.json() as { current: { revision: number } }).current.revision, 8);
});

test("the source-gate route denies another owner's and retired assistant IDs before gate access", async () => {
  const retired = "34200000-0000-4000-8000-000000000006";
  const foreign = "34200000-0000-4000-8000-000000000007";
  const gateCalls: string[] = [];
  const handle = matrixAgentSources({
    rpc: async name => {
      if (name === "matrix_agents_projection") {
        return [{ id: assistant, principal: agent, status: "active", retired_agents: [
          { id: retired, principal: "34200000-0000-4000-8000-000000000008", status: "retired" },
        ] }];
      }
      gateCalls.push(name);
      return { profile: "atum.agent-source-gates/1", revision: 0,
        gates: { google: true, folders: true, messages: true, browser: true, location: true, team_spaces: true } };
    },
    registrations: () => [moonRegistration],
    verifyAppRoom: async () => true,
  });

  const write = { profile: "atum.agent-source-gates/1", requestId: "34200000-0000-4000-8000-000000000078",
    expectedRevision: 0,
    gates: { google: true, folders: true, messages: true, browser: true, location: true, team_spaces: true } };
  for (const id of [foreign, retired, agent, "34200000-0000-4000-8000-000000000099"]) {
    await assert.rejects(
      () => handle(owner, new Request(`https://api.test/api/matrix/v1/agents/${id}/sources`),
        { kind: "agent", id, action: "sources" }),
      (error: unknown) => error instanceof Error && "status" in error && error.status === 403,
    );
    for (const request of [
      new Request(`https://api.test/api/matrix/v1/agents/${id}/source-gates`),
      new Request(`https://api.test/api/matrix/v1/agents/${id}/source-gates`, {
        method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify(write),
      }),
    ]) {
      await assert.rejects(
        () => handle(owner, request, { kind: "agent", id, action: "source-gates" }),
        (error: unknown) => error instanceof Error && "status" in error && error.status === 403,
        `${request.method} ${id}`,
      );
    }
  }
  assert.deepEqual(gateCalls, []);
});

test("v2 source gate modes use the real owner-scoped handler and preserve v1 GET", async () => {
  const gates = { google: true, folders: true, messages: false, browser: true, location: true, team_spaces: true };
  const resource = { kind: "agent", id: assistant, action: "source-gates" } as const;
  for (const mode of ["set", "narrow"] as const) {
    const input = { profile: "atum.agent-source-gates/2", mode, expectedRevision: 3, gates,
      requestId: "04270000-0000-4000-8000-000000000001",
      ...(mode === "narrow" ? { mergeId: "04270000-0000-4000-8000-000000000002" } : {}) };
    for (const conflict of [false, true]) {
      const handle = matrixAgentSources({ registrations: () => [], verifyAppRoom: async () => true,
        rpc: async (name, args) => {
          if (name === "matrix_agents_projection") {
            assert.equal(args.p_owner, owner.principal);
            return [{ id: assistant, principal: agent, status: "active" }];
          }
          assert.equal(name, "agent_source_gates_write");
          assert.deepEqual(args, { p_owner: owner.principal, p_agent: agent, p_input: input });
          const snapshot = { profile: input.profile, revision: 4, gates };
          return conflict ? { profile: input.profile, error: "revision_conflict", current: snapshot } : snapshot;
        } });
      const response = await handle(owner, new Request("https://api.test/gates", {
        method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify(input),
      }), resource);
      assert.equal(response.status, conflict ? 409 : 200);
      assert.equal((await response.json()).profile, input.profile);
    }
  }
  for (const extra of [{ mode: "set", mergeId: "04270000-0000-4000-8000-000000000002" },
    { mode: "seed" }, { mode: "narrow", authority: "account" }]) {
    let called = false;
    const handle = matrixAgentSources({ registrations: () => [], verifyAppRoom: async () => true,
      rpc: async () => { called = true; return null; } });
    await assert.rejects(() => handle(owner, new Request("https://api.test/gates", { method: "PUT", headers: { "content-type": "application/json" },
      body: JSON.stringify({ profile: "atum.agent-source-gates/2", requestId: "04270000-0000-4000-8000-000000000001",
        expectedRevision: 0, gates, ...extra }) }), resource), { status: 400 });
    assert.equal(called, false);
  }
});

test("v2 gate handler fails closed on an unavailable or wrong-profile store", async () => {
  const input = { profile: "atum.agent-source-gates/2", mode: "set", expectedRevision: 0,
    requestId: "04270000-0000-4000-8000-000000000001",
    gates: { google: true, folders: true, messages: true, browser: true, location: true, team_spaces: true } };
  const handle = matrixAgentSources({ registrations: () => [], verifyAppRoom: async () => true,
    rpc: async name => name === "matrix_agents_projection"
      ? [{ id: assistant, principal: agent, status: "active" }]
      : { profile: "atum.agent-source-gates/1", revision: 0, gates: input.gates } });
  await assert.rejects(() => handle(owner, new Request("https://api.test/gates", { method: "PUT", headers: { "content-type": "application/json" },
    body: JSON.stringify(input) }), { kind: "agent", id: assistant, action: "source-gates" }), { status: 503 });
});

test("v2 gate read exposes per-source device facts only on explicit negotiation", async () => {
  const gateMap = { google: true, folders: true, messages: false, browser: true, location: true, team_spaces: true };
  const narrowingDevices = { google: [], folders: [], messages: [{ deviceId: null,
    deviceServiceId: null, deviceName: null, narrowedAt: 1_800_000_000_000 }], browser: [], location: [], team_spaces: [] };
  const snapshot = { profile: "atum.agent-source-gates/2", authority: "account", revision: 4, gates: gateMap, narrowingDevices };
  const calls: string[] = [];
  const handle = matrixAgentSources({ registrations: () => [], verifyAppRoom: async () => true,
    rpc: async name => {
      calls.push(name);
      return name === "matrix_agents_projection" ? [{ id: assistant, principal: agent, status: "active" }] : snapshot;
    } });
  const response = await handle(owner, new Request("https://api.test/gates", {
    headers: { "Atum-Source-Gates-Profile": "2" },
  }), { kind: "agent", id: assistant, action: "source-gates" });
  assert.deepEqual(await response.json(), snapshot);
  assert.deepEqual(calls, ["matrix_agents_projection", "agent_source_gates_read_v2"]);
});
