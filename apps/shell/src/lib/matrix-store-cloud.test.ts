import assert from "node:assert/strict";
import { test } from "node:test";
import {
  assistantHasPaidContent,
  storeCloudAdmission,
} from "./matrix-store.ts";
import { verifyStoreAssertion } from "@atum/store-contract/service-assertion";
import { MatrixAuthorityError } from "./matrix-authority.ts";
const principal = "10000000-0000-4000-8000-000000000001",
  assistantId = "10000000-0000-4000-8000-000000000002";
const invocation = {
  conversationId: "!cloud:synthetic.test",
  executorId: "10000000-0000-4000-8000-000000000003",
  invocationId: "10000000-0000-4000-8000-000000000004",
};
const taskId = "10000000-0000-4000-8000-000000000005";
const owner = { principal, issuer: "https://mas.test", subject: "synthetic" };
const key = "paid-content-test-key-000000000000";
function fake(paid: boolean, flag?: string, binding = true) {
  const calls: string[] = [];
  const rpc = async (name: string, args: any) => {
    calls.push(name);
    if (name === "matrix_read_agent_definition") {
      assert.deepEqual(args, { p_owner: principal, p_assistant: assistantId });
      return { assistant: { id: assistantId } };
    }
    assert.deepEqual(args, {
      p_owner: principal,
      p_assistant: assistantId,
      p_executor: invocation.executorId,
      p_room: invocation.conversationId,
      p_lease: null,
      p_invocation: invocation.invocationId,
    });
    if (!binding) throw new MatrixAuthorityError(403);
    return {
      assistantId,
      executorId: invocation.executorId,
      conversationId: invocation.conversationId,
    };
  };
  const options = {
    env: flag ? { ATUM_STORE_CLOUD_DELIVERY: flag } : {},
    config: () => ({ origin: "https://market.test", key }),
    transport: (async (url: any, opts: any) => {
      const path = new URL(String(url)).pathname;
      calls.push(path);
      assert.deepEqual(
        verifyStoreAssertion(
          new Headers(opts.headers).get("X-Atum-Store-Assertion")!,
          { method: opts.method, path, body: opts.body ?? "" },
          key,
        ),
        { principal, assistantId },
      );
      if (path === "/atum-store/paid-content")
        return Response.json({ hasPaidContent: paid });
      assert.equal(path, "/atum-store/tasks");
      assert.deepEqual(JSON.parse(opts.body), {
        assistantId,
        conversationId: invocation.conversationId,
      });
      return Response.json({ taskId });
    }) as typeof fetch,
  };
  return { rpc, options, calls };
}
test("paid assistants stay Mac-only by default/off, on alone has no binding, unentitled unchanged", async () => {
  for (const flag of [undefined, "false", "TRUE", "1"]) {
    const f = fake(true, flag);
    assert.deepEqual(
      await storeCloudAdmission(
        owner,
        assistantId,
        f.rpc,
        invocation,
        f.options,
      ),
      { mode: "mac_only", reason: "paid_content" },
    );
    assert.equal(f.calls.includes("matrix_store_model_binding"), false);
  }
  const on = fake(true, "true");
  assert.deepEqual(
    await storeCloudAdmission(
      owner,
      assistantId,
      on.rpc,
      undefined,
      on.options,
    ),
    { mode: "mac_only", reason: "binding_unavailable" },
  );
  const free = fake(false, "true");
  assert.deepEqual(
    await storeCloudAdmission(
      owner,
      assistantId,
      free.rpc,
      invocation,
      free.options,
    ),
    { mode: "unaffected" },
  );
  assert.equal(free.calls.includes("matrix_store_model_binding"), false);
});
test("fake controller obtains a live scoped binding each turn; no supplied taskId can bypass the RPC", async () => {
  const f = fake(true, "true");
  for (let turn = 0; turn < 2; turn++) {
    const result = await storeCloudAdmission(
      owner,
      assistantId,
      f.rpc,
      {
        ...invocation,
        taskId: "forged",
        principal: "foreign",
        assistantId: "foreign",
      } as any,
      f.options,
    );
    assert.deepEqual(result, {
      mode: "cloud",
      binding: { ...invocation, principal, assistantId, taskId },
      headers: {
        "X-Atum-Store-Task": taskId,
        "X-Atum-Store-Assistant": assistantId,
        "X-Atum-Store-Executor": invocation.executorId,
        "X-Atum-Store-Conversation": invocation.conversationId,
        "X-Atum-Store-Invocation": invocation.invocationId,
      },
    });
  }
  assert.equal(
    f.calls.filter((v) => v === "matrix_store_model_binding").length,
    2,
  );
});
test("denied, mismatched, malformed or unavailable binding never admits an entitled turn", async () => {
  const denied = fake(true, "true", false);
  assert.equal(
    (
      await storeCloudAdmission(
        owner,
        assistantId,
        denied.rpc,
        invocation,
        denied.options,
      )
    ).mode,
    "mac_only",
  );
  for (const changed of [
    { invocationId: "bad" },
    { executorId: "bad" },
    { conversationId: "bad" },
  ]) {
    const f = fake(true, "true");
    assert.equal(
      (
        await storeCloudAdmission(
          owner,
          assistantId,
          f.rpc,
          { ...invocation, ...changed },
          f.options,
        )
      ).mode,
      "mac_only",
    );
    assert.equal(f.calls.includes("matrix_store_model_binding"), false);
  }
  const f = fake(true, "true");
  const wrong = async (name: string, args: any) =>
    name === "matrix_store_model_binding"
      ? {
          assistantId: principal,
          executorId: invocation.executorId,
          conversationId: invocation.conversationId,
        }
      : f.rpc(name, args);
  assert.equal(
    (
      await storeCloudAdmission(
        owner,
        assistantId,
        wrong,
        invocation,
        f.options,
      )
    ).mode,
    "mac_only",
  );
  for (const value of [{ taskId: "bad" }, {}]) {
    const transport = async (url: any, opts: any) =>
      String(url).endsWith("/tasks")
        ? Response.json(value)
        : f.options.transport(url, opts);
    assert.equal(
      (
        await storeCloudAdmission(owner, assistantId, f.rpc, invocation, {
          ...f.options,
          transport,
        })
      ).mode,
      "mac_only",
    );
  }
});
test("paid-content denial/read failure is never treated as an unentitled assistant", async () => {
  const f = fake(true);
  for (const value of [
    {},
    { hasPaidContent: "false" },
    { hasPaidContent: false, extra: true },
  ])
    await assert.rejects(
      assistantHasPaidContent(owner, assistantId, f.rpc, {
        ...f.options,
        transport: async () => Response.json(value),
      }),
    );
  await assert.rejects(
    storeCloudAdmission(owner, assistantId, f.rpc, invocation, {
      ...f.options,
      transport: async () => {
        throw new Error("offline");
      },
    }),
  );
  await assert.rejects(
    assistantHasPaidContent(
      owner,
      assistantId,
      async () => ({ assistant: { id: principal } }),
      f.options,
    ),
    (e: any) => e.status === 403,
  );
  await assert.rejects(
    assistantHasPaidContent(owner, assistantId, f.rpc, {
      ...f.options,
      config: () => null,
    }),
    (e: any) => e.status === 503,
  );
});
