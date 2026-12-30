import assert from "node:assert/strict";
import { test } from "node:test";

import { matrixAgentLifecycle } from "./matrix-agent-lifecycle.ts";
import type { MasAuthority, Rpc } from "./matrix-authority.ts";

const owner = { issuer: "https://mas.test/", subject: "OWNER", principal: "23200000-0000-4000-8000-000000000001" };
const requestId = "23200000-0000-4000-8000-000000000002";
const assistantId = "23200000-0000-4000-8000-000000000003";
const agentPrincipal = "23200000-0000-4000-8000-000000000004";
const enrollmentId = "23200000-0000-4000-8000-000000000005";
const matrixUser = "@agent-23200000000000000000:test";

function fixture(options: { malformedReady?: boolean } = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  let bound = false;
  let enrolled = false;
  let definition = false;
  let trusted = false;
  let answering: "local" | "cloud" = "local";
  const lifecycleRecord = () => ({
    requestId,
    displayName: "Alfred",
    ownerDevice: "OWNER_DEVICE",
    disclosureVersion: 1,
    ...(bound ? { agentPrincipal, assistantId } : {}),
    ...(enrolled ? { enrollmentId } : {}),
  });
  const rpc: Rpc = async (name, args) => {
    if (name === "agent_home_cloud_only_status") return { enabled: false };
    calls.push({ name, args });
    if (name === "mobile_agent_lifecycle_capability") {
      return { profile: "atum.agent-lifecycle/1", available: true, disclosureVersion: 1 };
    }
    if (name === "matrix_agent_create_begin") {
      return bound
        ? { state: "bound", agent: { id: assistantId, principal: agentPrincipal, matrixUser } }
        : { state: "create", username: "agent-23200000000000000000", displayName: "Alfred" };
    }
    if (name === "mobile_agent_lifecycle_begin" || name === "mobile_agent_lifecycle_resume") {
      return lifecycleRecord();
    }
    if (name === "matrix_agent_create_finish") {
      bound = true;
      return { state: "bound", agent: { id: assistantId, principal: agentPrincipal, matrixUser } };
    }
    if (name === "mobile_agent_lifecycle_bind_agent") {
      bound = true;
      return lifecycleRecord();
    }
    if (name === "matrix_read_agent_definition") {
      return {
        assistant: { id: assistantId, principal: agentPrincipal, avatar: "" },
        definition: definition ? { schema_version: 1 } : null,
        definition_revision: definition ? 1 : 0,
        identity_revision: 1,
      };
    }
    if (name === "matrix_write_agent_definition") {
      definition = true;
      return { definition: args.new_definition, definition_revision: 1 };
    }
    if (name === "cloud_enrollment_create") {
      enrolled = true;
      return { enrollment: { enrollmentId, kind: "cloud", agentPrincipal } };
    }
    if (name === "mobile_agent_lifecycle_bind_enrollment") {
      enrolled = true;
      return lifecycleRecord();
    }
    if (name === "mobile_agent_lifecycle_snapshot") {
      if (options.malformedReady) {
        return {
          profile: "atum.agent-lifecycle/1", requestId, state: "ready",
          assistant: { id: assistantId, principal: agentPrincipal, matrixUser, answering: "cloud" },
          enrollment: {
            enrollmentId, kind: "cloud", agentPrincipal, state: "active", trust: "trusted",
            conversationReady: true,
          },
        };
      }
      return {
        profile: "atum.agent-lifecycle/1",
        requestId,
        state: "creating_room",
        assistant: { id: assistantId, principal: agentPrincipal, matrixUser, answering },
        enrollment: {
          enrollmentId, kind: "cloud", agentPrincipal,
          state: trusted ? "active" : "provisioning",
          trust: trusted ? "trusted" : "pending",
        },
      };
    }
    if (name === "matrix_agent_set_answering_mode") {
      answering = "cloud";
      return { agentPrincipal, mode: "cloud" };
    }
    throw new Error(`unexpected RPC ${name}`);
  };
  let users = 0;
  const mas: MasAuthority = {
    introspect: async () => { throw new Error("unused"); },
    session: async () => { throw new Error("unused"); },
    userStatus: async () => "active",
    agentUser: async () => { users += 1; return { id: "AGENT_MAS", matrixUser }; },
  };
  const lifecycle = matrixAgentLifecycle(rpc, mas, {
    open: () => true,
    store: { env: { ATUM_STORE_CLOUD_DELIVERY: "true" } },
  });
  return { lifecycle, calls, users, userCount: () => users, trust: () => { trusted = true; } };
}

test("begin composes one reserved identity, default definition and cloud enrollment", async () => {
  const f = fixture();
  const result = await f.lifecycle.operation(owner, {
    operation: "begin",
    requestId,
    displayName: "  Alfred  ",
    ownerDevice: "OWNER_DEVICE",
    disclosureVersion: 1,
  });
  assert.deepEqual(result, {
    profile: "atum.agent-lifecycle/1",
    requestId,
    state: "creating_room",
    assistant: { id: assistantId, principal: agentPrincipal, matrixUser, answering: "local" },
    enrollment: { enrollmentId, kind: "cloud", agentPrincipal, state: "provisioning", trust: "pending" },
  });
  assert.equal(f.userCount(), 1);
  assert.equal(f.calls.filter(call => call.name === "matrix_agent_create_begin").length, 1);
  assert.equal(f.calls.find(call => call.name === "matrix_agent_create_begin")?.args.p_name, "Alfred");
  assert.equal((f.calls.find(call => call.name === "mobile_agent_lifecycle_begin")?.args.p_input as { displayName?: unknown }).displayName,
    "Alfred");
  assert.deepEqual(f.calls.filter(call => call.name === "cloud_enrollment_create")[0]?.args.p_input, {
    requestId,
    kind: "cloud",
    agentPrincipal,
    ownerDevice: "OWNER_DEVICE",
    disclosureVersion: 1,
  });
  assert.deepEqual(f.calls.find(call => call.name === "matrix_write_agent_definition")?.args.new_definition, {
    schema_version: 1, soul: "", model_alias: "binh-minh", reasoning: null, skills: [],
  });
});

test("resume uses only the opaque request UUID and does not create another identity", async () => {
  const f = fixture();
  await f.lifecycle.operation(owner, {
    operation: "begin", requestId, displayName: "Alfred", ownerDevice: "OWNER_DEVICE", disclosureVersion: 1,
  });
  const before = f.calls.length;
  await f.lifecycle.operation(owner, { operation: "resume", requestId });
  assert.equal(f.userCount(), 1);
  assert.ok(f.calls.slice(before).some(call => call.name === "mobile_agent_lifecycle_resume"));
  assert.ok(!f.calls.slice(before).some(call => call.name === "cloud_enrollment_create"));
  assert.ok(!f.calls.slice(before).some(call => call.name === "matrix_write_agent_definition"));
});

test("a trusted enrollment is placed in cloud answering before readiness", async () => {
  const f = fixture();
  await f.lifecycle.operation(owner, {
    operation: "begin", requestId, displayName: "Alfred", ownerDevice: "OWNER_DEVICE", disclosureVersion: 1,
  });
  f.trust();
  const result = await f.lifecycle.operation(owner, { operation: "resume", requestId });
  assert.ok(f.calls.some(call => call.name === "matrix_agent_set_answering_mode"
    && call.args.p_agent === agentPrincipal && call.args.p_mode === "cloud"
    && call.args.p_expected === "local"));
  assert.deepEqual(result, {
    profile: "atum.agent-lifecycle/1",
    requestId,
    state: "creating_room",
    assistant: { id: assistantId, principal: agentPrincipal, matrixUser, answering: "cloud" },
    enrollment: { enrollmentId, kind: "cloud", agentPrincipal, state: "active", trust: "trusted" },
  });
});

test("malformed ready snapshots and invalid names fail before unsafe progress", async () => {
  const malformed = fixture({ malformedReady: true });
  await assert.rejects(() => malformed.lifecycle.operation(owner, {
    operation: "begin", requestId, displayName: "Alfred", ownerDevice: "OWNER_DEVICE", disclosureVersion: 1,
  }), (error: unknown) => error instanceof Error && error.message === "matrix_503");

  const invalid = fixture();
  await assert.rejects(() => invalid.lifecycle.operation(owner, {
    operation: "begin", requestId, displayName: "x".repeat(41),
    ownerDevice: "OWNER_DEVICE", disclosureVersion: 1,
  }), (error: unknown) => error instanceof Error && error.message === "matrix_400");
  assert.equal(invalid.calls.length, 0);
});

test("the capability and operation stay closed when cloud admission is off", async () => {
  const f = fixture();
  const closedCalls: string[] = [];
  const closed = matrixAgentLifecycle(async (name, args) => {
    closedCalls.push(name);
    if (name === "mobile_agent_lifecycle_capability") {
      return { profile: "atum.agent-lifecycle/1", available: true, disclosureVersion: 1 };
    }
    return (f.calls.push({ name, args }), null);
  }, {
    introspect: async () => null,
    session: async () => null,
    userStatus: async () => "active",
    agentUser: async () => { throw new Error("must not run"); },
  }, { open: () => false });
  assert.deepEqual(await closed.capability(owner), {
    profile: "atum.agent-lifecycle/1", available: false, reason: "unavailable",
  });
  await assert.rejects(() => closed.operation(owner, { operation: "resume", requestId }),
    (error: unknown) => error instanceof Error && error.message === "matrix_503");
  assert.deepEqual(closedCalls, []);
});

test("an unavailable capability accepts the SQL response with omitted null fields", async () => {
  const unavailable = matrixAgentLifecycle(async name => {
    if (name === "mobile_agent_lifecycle_capability") {
      return { profile: "atum.agent-lifecycle/1", available: false, reason: "not_offered" };
    }
    throw new Error(`unexpected RPC ${name}`);
  }, {
    introspect: async () => null,
    session: async () => null,
    userStatus: async () => "active",
    agentUser: async () => { throw new Error("must not run"); },
  }, { open: () => true });

  assert.deepEqual(await unavailable.capability(owner), {
    profile: "atum.agent-lifecycle/1", available: false, reason: "not_offered",
  });
});
