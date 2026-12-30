import { test } from "node:test";
import assert from "node:assert/strict";

import {
  agentServiceStatusResult,
  matrixAgentServiceStatus,
} from "./agent-service-status.ts";

const owner = {
  issuer: "https://issuer.test/",
  subject: "owner",
  principal: "21600000-0000-4000-8000-000000000001",
};
const agent = "21600000-0000-4000-8000-000000000002";
const value = (state: "working" | "server_down" | "refused") => ({
  profile: "atum.agent-service-status/1",
  agentPrincipal: agent,
  state,
  asOf: 20,
  ...(state === "server_down" ? { serverDownSince: 10 } : {}),
  ...(state === "refused" ? { reason: "upgrade_required" } : {}),
});

test("the status parser accepts exactly the three Step B states", () => {
  for (const state of ["working", "server_down", "refused"] as const)
    assert.deepEqual(
      agentServiceStatusResult(value(state), agent),
      value(state),
    );
  assert.deepEqual(
    agentServiceStatusResult({ ...value("working"), presentSince: 10 }, agent),
    { ...value("working"), presentSince: 10 },
  );
  assert.throws(() =>
    agentServiceStatusResult(
      { ...value("working"), serverDownSince: 10 },
      agent,
    ),
  );
  assert.throws(() =>
    agentServiceStatusResult(
      { ...value("server_down"), serverDownSince: 21 },
      agent,
    ),
  );
  assert.throws(() =>
    agentServiceStatusResult(
      { ...value("refused"), reason: "private text" },
      agent,
    ),
  );
  assert.throws(() =>
    agentServiceStatusResult(
      { ...value("working"), agentPrincipal: owner.principal },
      agent,
    ),
  );
});

test("the owner GET reads only their named agent through the service RPC", async () => {
  const calls: unknown[] = [];
  const handle = matrixAgentServiceStatus(
    async (name, args) => {
      calls.push({ name, args });
      return value("working");
    },
    { open: () => true },
  );
  const response = await handle(
    owner,
    new Request(
      `https://api.test/api/matrix/v1/agents/${agent}/service-status`,
      {
        headers: { Authorization: "Bearer x" },
      },
    ),
    agent,
  );
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), value("working"));
  assert.deepEqual(calls, [
    {
      name: "agent_service_status",
      args: { p_owner: owner.principal, p_agent: agent },
    },
  ]);
});

test("the status route refuses a closed cohort, malformed agent, query, or non-GET", async () => {
  const rpc = async () => value("working");
  const closed = matrixAgentServiceStatus(rpc, { open: () => false });
  assert.equal(
    (await closed(owner, new Request(`https://api.test/x`), agent)).status,
    503,
  );
  const open = matrixAgentServiceStatus(rpc, { open: () => true });
  assert.equal(
    (await open(owner, new Request(`https://api.test/x?q=1`), agent)).status,
    400,
  );
  assert.equal(
    (
      await open(
        owner,
        new Request(`https://api.test/x`, { method: "POST" }),
        agent,
      )
    ).status,
    400,
  );
  assert.equal(
    (await open(owner, new Request(`https://api.test/x`), "bad")).status,
    400,
  );
});
