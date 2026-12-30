import assert from "node:assert/strict";
import { test } from "node:test";
import { matrixDeviceServices } from "./device-services.ts";
import { domainRpcError, type RpcErrorShape } from "./domain-rpc-error.ts";

const owner = "06730000-0000-4000-8000-000000000001";
const mac = (n: number) => `06730000-0000-4000-8000-${String(n).padStart(12, "0")}`;
const read = { operation: "work_relay_priority_read" };
const set = { operation: "work_relay_priority_set", expectedRevision: 3, deviceOrder: [mac(20), mac(10)] };

function route(answer: unknown, sqlError?: RpcErrorShape) {
  const calls: { name: string; args: unknown }[] = [];
  const handle = matrixDeviceServices(async (name, args) => {
    calls.push({ name, args });
    if (sqlError) throw domainRpcError(name, sqlError);
    return answer;
  }, { open: () => true, mas: () => { throw new Error("unexpected MAS"); } });
  const post = async (body: unknown) => {
    const response = await handle({ principal: owner, issuer: "https://auth.test/", subject: "owner" },
      new Request("https://api.test/api/matrix/v1/device-services", {
        method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body),
      }), "device-services");
    return { status: response.status, body: await response.json() };
  };
  return { post, calls };
}

test("reads and writes the signed-in owner's order and nothing the client names", async () => {
  const saved = { revision: 3, deviceOrder: [mac(10)] };
  const r = route(saved);
  assert.deepEqual(await r.post(read), { status: 200, body: saved });
  assert.deepEqual(r.calls, [{ name: "work_relay_priority_read", args: { p_owner: owner } }]);
  const w = route({ revision: 4, deviceOrder: set.deviceOrder });
  assert.deepEqual(await w.post(set), { status: 200, body: { revision: 4, deviceOrder: set.deviceOrder } });
  assert.deepEqual(w.calls, [{ name: "work_relay_priority_set",
    args: { p_owner: owner, p_input: { expectedRevision: 3, deviceOrder: set.deviceOrder } } }]);
  assert.equal((await route({ revision: 0, deviceOrder: [] }).post(read)).status, 200);
  assert.equal((await route({ revision: 4, deviceOrder: [] }).post({ ...set, deviceOrder: [] })).status, 200);
});

test("refuses every other key and any order that is not 0 to 16 unique canonical ids, before SQL", async () => {
  const seventeen = Array.from({ length: 17 }, (_, i) => mac(i + 1));
  const r = route(null);
  for (const body of [
    { ...read, owner }, { ...read, p_owner: owner }, { ...set, owner }, { ...set, updatedAt: 1 },
    { operation: set.operation, deviceOrder: [] }, { operation: set.operation, expectedRevision: 0 },
    ...[-1, 1.5, "3", null, Number.MAX_SAFE_INTEGER + 1].map(expectedRevision => ({ ...set, expectedRevision })),
    ...[null, mac(1), [mac(1), mac(1)], ["not-a-uuid"], ["ABCDEF00-0000-4000-8000-000000000001"], [null], seventeen]
      .map(deviceOrder => ({ ...set, deviceOrder })),
  ]) assert.equal((await r.post(body)).status, 400, JSON.stringify(body));
  assert.deepEqual(r.calls, []);
  assert.equal((await route({ revision: 4, deviceOrder: seventeen.slice(1) }).post({ ...set, deviceOrder: seventeen.slice(1) })).status, 200);
});

test("keeps a conflict, a denial and an outage apart, and none of them reads as Automatic", async () => {
  for (const [error, status, body] of [
    [{ code: "PT409", message: "matrix_conflict", details: "selection_revision" }, 409, { error: "matrix_409", details: { reason: "matrix_conflict" } }],
    [{ code: "P0001", message: "matrix_invalid", details: "invalid" }, 400, { error: "matrix_400", details: { reason: "invalid" } }],
    [{ code: "P0001", message: "matrix_denied", details: mac(7) }, 403, { error: "matrix_403" }],
    [{ code: "P0001", message: "matrix_not_found", details: mac(7) }, 403, { error: "matrix_403" }],
    [{ code: "42501", message: "permission denied for function work_relay_priority_set" }, 503, { error: "matrix_503", details: { reason: "unavailable" } }],
    [{ code: "57014", message: "canceling statement" }, 503, { error: "matrix_503", details: { reason: "unavailable" } }],
  ] as const) for (const request of [read, set]) assert.deepEqual(await route(null, error).post(request), { status, body });
  for (const answer of [null, {}, [], { revision: 0, deviceOrder: [mac(1)] }, { revision: 1 }, { revision: 1, deviceOrder: null },
    { revision: 1, deviceOrder: [mac(1), mac(1)] }, { revision: 1, deviceOrder: [], owner }]) {
    assert.equal((await route(answer).post(read)).status, 503, JSON.stringify(answer));
  }
  for (const answer of [{ revision: 9, deviceOrder: set.deviceOrder }, { revision: 4, deviceOrder: [...set.deviceOrder].reverse() }]) {
    assert.equal((await route(answer).post(set)).status, 503);
  }
});
