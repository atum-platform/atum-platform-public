import assert from "node:assert/strict";
import { UnauthorizedError } from "@payos/node";
import { test, vi } from "vitest";
vi.mock("server-only", () => ({}));
import { MatrixAuthorityError } from "../matrix-authority.ts";
import {
  matrixCompanyProtonCheckout,
  matrixProtonCheckout,
  matrixProtonCheckoutConfig,
  matrixProtonDatabase,
} from "../matrix-proton-checkout.ts";

const owner = {
  issuer: "https://mas.test/",
  subject: "human",
  principal: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
};
const order = {
  id: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
  package_id: "protons-100k",
  amount_vnd: 95000,
  paid_protons: 95000000000,
  bonus_protons: 5000000000,
  total_protons: 100000000000,
  order_code: 9000000000,
  status: "creating" as const,
  checkout_url: null,
  created_at: "2026-10-03T00:00:00Z",
  paid_at: null,
};
const key = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
const payment = {
  id: "payos_native_1",
  orderCode: order.order_code,
  amount: order.amount_vnd,
  amountPaid: 0,
  amountRemaining: order.amount_vnd,
  status: "PENDING",
};
const client: any = {
  paymentRequests: {
    create: async () => {
      throw new Error("must not create");
    },
    get: async () => payment,
  },
  webhooks: {},
};

async function denied(work: Promise<unknown>, status: number) {
  await assert.rejects(
    work,
    (error: any) =>
      error instanceof MatrixAuthorityError && error.status === status,
  );
}

test("catalog projects fixed micro-Proton packs and closes when credentials or return origin are absent", async () => {
  const answer = {
    packs: [
      {
        id: "protons-100k",
        amount_vnd: 95000,
        paid_micro_protons: 95000000000,
        bonus_micro_protons: 5000000000,
        total_micro_protons: 100000000000,
      },
    ],
    checkout_open: true,
  };
  const enabled = matrixProtonCheckout(
    async () => answer,
    () => ({ checkoutOrigin: "https://checkout.atum.test" }),
    () => client,
  );
  assert.deepEqual(
    await enabled(
      owner,
      new Request("https://api.test/api/matrix/v1/store/topups"),
      { kind: "proton-checkout", action: "catalog" },
    ),
    {
      packs: [
        {
          id: "protons-100k",
          amountVnd: 95000,
          paidMicroProtons: 95000000000,
          bonusMicroProtons: 5000000000,
          totalMicroProtons: 100000000000,
        },
      ],
      checkoutOpen: true,
    },
  );
  const closed = matrixProtonCheckout(
    async () => answer,
    () => null,
    () => null,
  );
  assert.equal(
    (
      (await closed(
        owner,
        new Request("https://api.test/api/matrix/v1/store/topups"),
        { kind: "proton-checkout", action: "catalog" },
      )) as any
    ).checkoutOpen,
    false,
  );
});

test("POST requires the header key to exactly match the durable request key before any provider or RPC call", async () => {
  let calls = 0;
  const domain = matrixProtonCheckout(
    async () => {
      calls++;
      return order;
    },
    () => ({ checkoutOrigin: "https://checkout.atum.test" }),
    () => client,
  );
  await denied(
    domain(
      owner,
      new Request("https://api.test/api/matrix/v1/store/topups", {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "idempotency-key": order.id,
        },
        body: JSON.stringify({ packId: "protons-100k", idempotencyKey: key }),
      }),
      { kind: "proton-checkout", action: "create" },
    ),
    400,
  );
  assert.equal(calls, 0);
});

test("create uses the principal-owned RPCs and reconciles only the same provider code", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const pending = {
    ...order,
    status: "pending" as const,
    checkout_url: `https://pay.payos.vn/web/${payment.id}`,
  };
  const domain = matrixProtonCheckout(
    async (name, args) => {
      calls.push({ name, args });
      if (name === "matrix_proton_topup_create") return order;
      if (name === "matrix_proton_topup_claim_creation")
        return { claimed: false, order };
      if (name === "matrix_proton_topup_record_payment") return pending;
      throw new Error(name);
    },
    () => ({ checkoutOrigin: "https://checkout.atum.test" }),
    () => client,
  );
  const result = await domain(
    owner,
    new Request("https://api.test/api/matrix/v1/store/topups", {
      method: "POST",
      headers: { "content-type": "application/json", "idempotency-key": key },
      body: JSON.stringify({ packId: "protons-100k", idempotencyKey: key }),
    }),
    { kind: "proton-checkout", action: "create" },
  );
  assert.deepEqual(result, { order: pending, reconciliation_pending: false });
  assert.deepEqual(calls, [
    {
      name: "matrix_proton_topup_create",
      args: {
        p_owner: owner.principal,
        p_pack_id: "protons-100k",
        p_idempotency_key: key,
        p_checkout_origin: "https://checkout.atum.test",
      },
    },
    {
      name: "matrix_proton_topup_claim_creation",
      args: { p_order_id: order.id },
    },
    {
      name: "matrix_proton_topup_record_payment",
      args: {
        p_order_code: order.order_code,
        p_provider_id: payment.id,
        p_amount_vnd: order.amount_vnd,
        p_status: "pending",
        p_checkout_url: `https://pay.payos.vn/web/${payment.id}`,
      },
    },
  ]);
});

test("GET without a configured PayOS client only returns a pending order; it never invokes a credit RPC", async () => {
  const calls: string[] = [];
  const domain = matrixProtonCheckout(
    async (name) => {
      calls.push(name);
      return order;
    },
    () => null,
    () => null,
  );
  assert.deepEqual(
    await domain(
      owner,
      new Request(`https://api.test/api/matrix/v1/store/topups/${order.id}`),
      { kind: "proton-checkout", action: "order", id: order.id },
    ),
    { order, reconciliation_pending: true },
  );
  assert.deepEqual(calls, ["matrix_proton_topup_order"]);
});

test("the PayOS adapter remaps every legacy flow RPC to its Matrix-native service-only counterpart", async () => {
  const calls: string[] = [];
  const database = matrixProtonDatabase(async (name) => {
    calls.push(name);
    return { ok: true };
  });
  await database.rpc("claim_proton_order_creation", {});
  await database.rpc("record_proton_creation_rejection", {});
  await database.rpc("record_proton_payment_details", {});
  await database.rpc("record_proton_payment", {});
  assert.deepEqual(calls, [
    "matrix_proton_topup_claim_creation",
    "matrix_proton_topup_record_creation_rejection",
    "matrix_proton_topup_record_payment_details",
    "matrix_proton_topup_record_payment",
  ]);
});

test("the checkout return origin is fail closed", () => {
  assert.equal(matrixProtonCheckoutConfig({}), null);
  for (const value of [
    "http://checkout.atum.test",
    "https://checkout.atum.test/path",
    "https://u:p@checkout.atum.test",
  ])
    assert.throws(
      () => matrixProtonCheckoutConfig({ ATUM_MATRIX_CHECKOUT_ORIGIN: value }),
      MatrixAuthorityError,
    );
  assert.deepEqual(
    matrixProtonCheckoutConfig({
      ATUM_MATRIX_CHECKOUT_ORIGIN: "https://checkout.atum.test",
    }),
    { checkoutOrigin: "https://checkout.atum.test" },
  );
});

test("company checkout reuses the claimed PayOS create/reconcile path without a second SQL claim", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const pending = {
    ...order,
    status: "pending" as const,
    checkout_url: `https://pay.payos.vn/web/${payment.id}`,
  };
  const create = vi.fn().mockResolvedValue({
    bin: "970422",
    accountNumber: "VQRQ00012345",
    accountName: "ATUM TEST",
    amount: order.amount_vnd,
    description: "ATUM",
    orderCode: order.order_code,
    currency: "VND",
    paymentLinkId: payment.id,
    status: "PENDING",
    expiredAt: Math.floor(Date.now() / 1000) + 1800,
    checkoutUrl: `https://pay.payos.vn/web/${payment.id}`,
    qrCode: "00020101021238570010A000000727",
  });
  const get = vi.fn().mockResolvedValue(payment);
  const adapter = matrixCompanyProtonCheckout(
    async (name, args) => {
      calls.push({ name, args });
      if (name === "matrix_proton_topup_record_payment_details") return order;
      if (name === "matrix_proton_topup_record_payment") return pending;
      throw new Error(name);
    },
    () => ({ paymentRequests: { create, get } } as any),
  );
  assert.ok(adapter);
  const result = await adapter.synchronize({
    order: {
      orderId: order.id,
      orderCode: order.order_code,
      amountVnd: order.amount_vnd,
      state: "creating",
      lifecycleState: "pending",
      checkoutOrigin: "https://checkout.atum.test",
      creationExpiresAt: new Date(Date.now() + 1_800_000).toISOString(),
    },
    allowCreate: true,
  });
  assert.deepEqual(result, {
    kind: "verified_payment",
    providerId: payment.id,
    amountVnd: order.amount_vnd,
    state: "pending",
    checkoutUrl: pending.checkout_url,
  });
  assert.equal(create.mock.calls.length, 1);
  assert.equal(get.mock.calls.length, 1);
  assert.deepEqual(calls.map(call => call.name), [
    "matrix_proton_topup_record_payment_details",
    "matrix_proton_topup_record_payment",
  ]);
  assert.ok(!calls.some(call => call.name.includes("claim")));
});

test("company polling reconciles the persisted PayOS code without creating again", async () => {
  const create = vi.fn();
  const get = vi.fn().mockResolvedValue(payment);
  const rpc = vi.fn(async (name: string) => {
    if (name === "matrix_proton_topup_record_payment")
      return { ...order, status: "pending", checkout_url: `https://pay.payos.vn/web/${payment.id}` };
    throw new Error(name);
  });
  const adapter = matrixCompanyProtonCheckout(
    rpc,
    () => ({ paymentRequests: { create, get } } as any),
  );
  assert.ok(adapter);
  assert.deepEqual(
    await adapter.synchronize({
      order: {
        orderId: order.id,
        orderCode: order.order_code,
        amountVnd: order.amount_vnd,
        state: "pending",
        lifecycleState: "pending",
        checkoutOrigin: "https://checkout.atum.test",
      },
      allowCreate: false,
    }),
    {
      kind: "verified_payment",
      providerId: payment.id,
      amountVnd: order.amount_vnd,
      state: "pending",
      checkoutUrl: `https://pay.payos.vn/web/${payment.id}`,
    },
  );
  assert.equal(create.mock.calls.length, 0);
  assert.equal(get.mock.calls.length, 1);
});

test("company checkout exposes only explicit PayOS authorization refusal as creation rejection", async () => {
  const create = vi.fn().mockRejectedValue(
    new UnauthorizedError(401, {}, "unauthorized", new Headers()),
  );
  const get = vi.fn();
  const rpc = vi.fn();
  const adapter = matrixCompanyProtonCheckout(
    rpc,
    () => ({ paymentRequests: { create, get } } as any),
  );
  assert.ok(adapter);
  assert.deepEqual(
    await adapter.synchronize({
      order: {
        orderId: order.id,
        orderCode: order.order_code,
        amountVnd: order.amount_vnd,
        state: "creating",
        lifecycleState: "pending",
        checkoutOrigin: "https://checkout.atum.test",
        creationExpiresAt: new Date(Date.now() + 1_800_000).toISOString(),
      },
      allowCreate: true,
    }),
    { kind: "creation_rejected", reason: "provider_unauthorized" },
  );
  assert.equal(get.mock.calls.length, 0);
  assert.equal(rpc.mock.calls.length, 0);
});
