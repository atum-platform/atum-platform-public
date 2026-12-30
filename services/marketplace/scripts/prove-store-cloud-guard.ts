/** Fake controller seam over the real Marketplace schema, service, signed routes and Shell. */
import assert from "node:assert/strict";
import { Pool } from "pg";
import { AtumStoreRepository } from "../packages/api/src/modules/atum-store/repository";
import { AtumStoreService } from "../packages/api/src/modules/atum-store/service";
import { assistantPaidContent } from "../packages/api/src/modules/atum-store/paid-content";
import { GET as paidRead } from "../packages/api/src/api/atum-store/paid-content/route";
import { POST as tasks } from "../packages/api/src/api/atum-store/tasks/route";
import { storeCloudAdmission } from "../../../apps/shell/src/lib/matrix-store.ts";
import { MatrixAuthorityError } from "../../../apps/shell/src/lib/matrix-authority.ts";

async function main() {
  const dsn = process.env.ATUM_STORE_TEST_DSN;
  if (!dsn) throw new Error("ATUM_STORE_TEST_DSN is required");
  const pool = new Pool({ connectionString: dsn }),
    repo = new AtumStoreRepository(dsn);
  const principal = "5ea7a6e0-0000-4000-8000-0000000000a1",
    assistantId = "5ea7a6e0-0000-4000-8000-0000000000a3";
  const emptyAssistant = "5ea7a6e0-0000-4000-8000-0000000000a9";
  const key = "cloud-guard-test-key-0000000000000";
  const oldKey = process.env.ATUM_STORE_SERVICE_KEY;
  process.env.ATUM_STORE_SERVICE_KEY = key;
  try {
    assert.equal(
      await assistantPaidContent(pool, principal, assistantId),
      true,
    ); // Actually settled by the previous proof.
    assert.equal(
      await assistantPaidContent(pool, principal, emptyAssistant),
      false,
    );
    assert.equal(
      await assistantPaidContent(pool, emptyAssistant, assistantId),
      false,
    );
    const ids = (
      await pool.query(
        "select e.id, e.purchase_id from atum_store.entitlement e where e.principal=$1 and e.assistant_id=$2",
        [principal, assistantId],
      )
    ).rows[0];
    assert.ok(ids);
    const cases: [string, string, boolean][] = [
      [
        "account-wide content",
        "update atum_store.entitlement set assistant_id=null where id=$1",
        true,
      ],
      [
        "revoked",
        "update atum_store.entitlement set state='revoked' where id=$1",
        false,
      ],
      [
        "pet",
        "update atum_store.entitlement set kind='pet' where id=$1",
        false,
      ],
      [
        "cancelled, paid through",
        "update atum_store.entitlement set subscription_state='cancelled',renew_at=now()+interval '1 hour' where id=$1",
        true,
      ],
      [
        "cancelled, expired",
        "update atum_store.entitlement set subscription_state='cancelled',renew_at=now()-interval '1 hour' where id=$1",
        false,
      ],
      [
        "active, expired",
        "update atum_store.entitlement set subscription_state='active',renew_at=now()-interval '1 hour' where id=$1",
        false,
      ],
      [
        "lapsed",
        "update atum_store.entitlement set subscription_state='lapsed',renew_at=now()+interval '1 hour' where id=$1",
        false,
      ],
      [
        "free",
        "update atum_store.purchase set amount_micro_protons=0 where id=$1",
        false,
      ],
      [
        "unsettled",
        "update atum_store.purchase set ledger_settled=false where id=$1",
        false,
      ],
      [
        "reversed",
        "update atum_store.purchase set reversal_reason='test' where id=$1",
        false,
      ],
      [
        "pending",
        "update atum_store.purchase set state='delivery_pending' where id=$1",
        false,
      ],
    ];
    const client = await pool.connect();
    try {
      for (const [label, sql, expected] of cases) {
        await client.query("BEGIN");
        try {
          await client.query(sql, [
            sql.includes("update atum_store.purchase ")
              ? ids.purchase_id
              : ids.id,
          ]);
          assert.equal(
            await assistantPaidContent(client, principal, assistantId),
            expected,
            label,
          );
          if (label === "account-wide content")
            assert.equal(
              await assistantPaidContent(client, principal, emptyAssistant),
              true,
            );
        } finally {
          await client.query("ROLLBACK");
        }
      }
    } finally {
      client.release();
    }
    const owner = {
      principal,
      issuer: "https://mas.synthetic.test",
      subject: "synthetic",
    };
    const invocation = {
      conversationId: "!guard:synthetic.test",
      executorId: "5ea7a6e0-0000-4000-8000-0000000000c1",
      invocationId: "5ea7a6e0-0000-4000-8000-0000000000c2",
    };
    const service = new AtumStoreService({}, { repo });
    const seen: string[] = [];
    let admitted = true;
    const rpc = async (name: string, args: any) => {
      seen.push(name);
      assert.equal(args.p_owner, principal);
      if (name === "matrix_read_agent_definition") {
        assert.ok([assistantId, emptyAssistant].includes(args.p_assistant));
        return { assistant: { id: args.p_assistant } };
      }
      assert.deepEqual(args, {
        p_owner: principal,
        p_assistant: assistantId,
        p_executor: invocation.executorId,
        p_room: invocation.conversationId,
        p_lease: null,
        p_invocation: invocation.invocationId,
      });
      if (!admitted) throw new MatrixAuthorityError(403);
      return {
        assistantId,
        executorId: invocation.executorId,
        conversationId: invocation.conversationId,
      };
    };
    const transport: typeof fetch = async (url, opts) => {
      const path = new URL(String(url)).pathname;
      seen.push(path);
      const request: any = {
        method: opts!.method,
        path,
        query: {},
        rawBody: opts!.body ?? "",
        body: opts!.body ? JSON.parse(String(opts!.body)) : undefined,
        headers: Object.fromEntries(new Headers(opts!.headers)),
        scope: { resolve: () => service },
      };
      const res: any = { statusCode: 200, payload: undefined };
      res.status = (n: number) => {
        res.statusCode = n;
        return res;
      };
      res.json = (v: unknown) => {
        res.payload = v;
        return res;
      };
      if (path === "/atum-store/paid-content") await paidRead(request, res);
      else {
        assert.equal(path, "/atum-store/tasks");
        await tasks(request, res);
      }
      return Response.json(res.payload, { status: res.statusCode });
    };
    const options = {
      config: () => ({ origin: "https://market.synthetic.test", key }),
      transport,
      env: {},
    };
    assert.equal(
      (await storeCloudAdmission(owner, assistantId, rpc, invocation, options))
        .mode,
      "mac_only",
    );
    assert.equal(seen.includes("matrix_store_model_binding"), false);
    const enabled = { ...options, env: { ATUM_STORE_CLOUD_DELIVERY: "true" } };
    assert.equal(
      (await storeCloudAdmission(owner, assistantId, rpc, undefined, enabled))
        .mode,
      "mac_only",
    );
    assert.equal(
      (
        await storeCloudAdmission(
          owner,
          emptyAssistant,
          rpc,
          invocation,
          enabled,
        )
      ).mode,
      "unaffected",
    );
    const result = await storeCloudAdmission(
      owner,
      assistantId,
      rpc,
      invocation,
      enabled,
    );
    assert.equal(result.mode, "cloud");
    if (result.mode !== "cloud") throw new Error("binding not obtained");
    assert.deepEqual(result.binding, {
      ...invocation,
      principal,
      assistantId,
      taskId: result.binding.taskId,
    });
    assert.equal(
      result.headers["X-Atum-Store-Invocation"],
      invocation.invocationId,
    );
    const pin = (
      await pool.query(
        "select * from atum_store.conversation_pin where task_id=$1",
        [result.binding.taskId],
      )
    ).rows[0];
    assert.equal(pin.principal, principal);
    assert.equal(pin.assistant_id, assistantId);
    assert.equal(pin.conversation_id, invocation.conversationId);
    // Fake controller/broker transport records the complete binding, no real cloud/model call.
    const brokerHeaders = new Headers(result.headers);
    assert.equal(brokerHeaders.get("X-Atum-Store-Task"), pin.task_id);
    admitted = false;
    assert.equal(
      (
        await storeCloudAdmission(
          owner,
          assistantId,
          rpc,
          { ...invocation, taskId: pin.task_id } as any,
          enabled,
        )
      ).mode,
      "mac_only",
    );
    const count = seen.filter(
      (name) => name === "matrix_store_model_binding",
    ).length;
    assert.equal(count, 2); // Every admitted attempt rechecks live scope; no cached/caller evidence.
    console.log(
      "Store cloud guard PostgreSQL + fake controller proof passed (11 eligibility states; signed read/tasks; scoped binding; no H2/activation claim)",
    );
  } finally {
    if (oldKey === undefined) delete process.env.ATUM_STORE_SERVICE_KEY;
    else process.env.ATUM_STORE_SERVICE_KEY = oldKey;
    await repo.close();
    await pool.end();
  }
}
void main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
