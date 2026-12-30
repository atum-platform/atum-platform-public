import assert from "node:assert/strict";
import { test, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { MatrixAuthorityError } from "../matrix-authority.ts";
import {
  companyAIFundingHandlers,
  companyAIFundingRoute,
  type CompanyTopUpAdapter,
  type CompanyTopUpAdapterResult,
} from "../company-ai-funding.ts";

const actor = "76000000-0000-4000-8000-000000000099";
const companyId = "76000000-0000-4000-8000-000000000001";
const requestId = "76000000-0000-4000-8000-000000000002";
const orderId = "76000000-0000-4000-8000-000000000004";
const checkoutOrigin = "https://checkout.atum.test";

const wallet = {
  schemaVersion: 2 as const,
  companyId,
  unit: "micro_proton" as const,
  balances: {
    paid: 500_000_000_000,
    earned: 0,
    promo: 5_000_000_000,
    held: 20_000_000_000,
    available: 485_000_000_000,
  },
  checkoutOpen: true,
  canTopUp: true,
  aiEnabled: true,
  policyRevision: 1,
};
const packs = {
  schemaVersion: 2 as const,
  companyId,
  packs: [
    {
      schemaVersion: 2 as const,
      packId: "protons-100k",
      protons: 100_000,
      paidMicroProtons: 95_000_000_000,
      promoMicroProtons: 5_000_000_000,
      totalMicroProtons: 100_000_000_000,
      amountVnd: 95_000,
    },
  ],
};
const creatingOrder = {
  schemaVersion: 2 as const,
  companyId,
  orderId,
  packId: "protons-100k",
  protons: 100_000,
  state: "creating" as const,
  credited: false,
};
const adapterOrder = {
  orderId,
  orderCode: 9_000_000_001,
  amountVnd: 95_000,
  state: "creating" as const,
  lifecycleState: "pending" as const,
  checkoutOrigin,
};
const envelope = {
  order: creatingOrder,
  adapter: adapterOrder,
};

async function denied(work: Promise<unknown>, status: number) {
  await assert.rejects(
    work,
    (error: unknown) =>
      error instanceof MatrixAuthorityError && error.status === status,
  );
}

function fakeAdapter(
  result: CompanyTopUpAdapterResult | (() => Promise<CompanyTopUpAdapterResult>),
) {
  const calls: unknown[] = [];
  const adapter: CompanyTopUpAdapter = {
    async synchronize(input) {
      calls.push(input);
      return typeof result === "function" ? result() : result;
    },
  };
  return { adapter, calls };
}

test("wallet and packs carry only the closed MAS actor/company RPC authority", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const f = fakeAdapter({ kind: "unknown" });
  const handlers = companyAIFundingHandlers({
    actorPrincipal: actor,
    checkoutOrigin,
    topUpAdapter: f.adapter,
    rpc: async (name, args) => {
      calls.push({ name, args });
      return name === "company_wallet_v2" ? wallet : packs;
    },
  });
  assert.deepEqual(await handlers.wallet(companyId), wallet);
  assert.deepEqual(await handlers.packs(companyId), packs);
  assert.deepEqual(calls, [
    {
      name: "company_wallet_v2",
      args: { p_actor: actor, p_company: companyId },
    },
    {
      name: "company_proton_topup_catalog",
      args: { p_actor: actor, p_company: companyId },
    },
  ]);
});

test("wallet checkout closes locally when no provider adapter is wired", async () => {
  const handlers = companyAIFundingHandlers({
    actorPrincipal: actor,
    checkoutOrigin,
    topUpAdapter: null,
    rpc: async () => wallet,
  });
  assert.deepEqual(await handlers.wallet(companyId), {
    ...wallet,
    checkoutOpen: false,
    canTopUp: false,
  });
});

test("createOrder persists immutable server authority, claims once and records only a verified adapter result", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const pending = {
    ...creatingOrder,
    state: "pending" as const,
    checkoutUrl: "https://pay.payos.vn/web/company_pay_1",
  };
  const f = fakeAdapter({
    kind: "verified_payment",
    providerId: "company_pay_1",
    amountVnd: 95_000,
    state: "pending",
    checkoutUrl: pending.checkoutUrl,
  });
  const handlers = companyAIFundingHandlers({
    actorPrincipal: actor,
    checkoutOrigin,
    topUpAdapter: f.adapter,
    rpc: async (name, args) => {
      calls.push({ name, args });
      if (name === "company_proton_topup_owner_authorize") return true;
      if (name === "company_proton_topup_create") return envelope;
      if (name === "company_proton_topup_claim_creation")
        return {
          ...envelope,
          claimed: true,
          adapter: {
            ...adapterOrder,
            creationExpiresAt: "2026-10-27T05:00:00.000Z",
          },
        };
      if (name === "company_proton_topup_record_payment")
        return {
          order: pending,
          adapter: {
            ...adapterOrder,
            state: "pending",
            providerId: "company_pay_1",
            checkoutUrl: pending.checkoutUrl,
          },
        };
      throw new Error(name);
    },
  });
  assert.deepEqual(
    await handlers.createOrder(companyId, {
      schemaVersion: 2,
      requestId,
      packId: "protons-100k",
    }),
    pending,
  );
  assert.deepEqual(calls, [
    {
      name: "company_proton_topup_owner_authorize",
      args: { p_actor: actor, p_company: companyId },
    },
    {
      name: "company_proton_topup_create",
      args: {
        p_actor: actor,
        p_company: companyId,
        p_input: {
          schemaVersion: 2,
          requestId,
          packId: "protons-100k",
        },
        p_checkout_origin: checkoutOrigin,
      },
    },
    {
      name: "company_proton_topup_claim_creation",
      args: { p_order: orderId },
    },
    {
      name: "company_proton_topup_record_payment",
      args: {
        p_order_code: adapterOrder.orderCode,
        p_provider_id: "company_pay_1",
        p_amount_vnd: 95_000,
        p_status: "pending",
        p_checkout_url: pending.checkoutUrl,
      },
    },
  ]);
  assert.deepEqual(f.calls, [
    {
      order: {
        ...adapterOrder,
        creationExpiresAt: "2026-10-27T05:00:00.000Z",
      },
      allowCreate: true,
    },
  ]);
});

test("caller-owned payer, price and company fields are rejected before persistence", async () => {
  let calls = 0;
  const f = fakeAdapter({ kind: "unknown" });
  const handlers = companyAIFundingHandlers({
    actorPrincipal: actor,
    checkoutOrigin,
    topUpAdapter: f.adapter,
    rpc: async () => {
      calls++;
      return envelope;
    },
  });
  for (const input of [
    { schemaVersion: 2, requestId, packId: "protons-100k", payer: actor },
    { schemaVersion: 2, requestId, packId: "protons-100k", companyId },
    { schemaVersion: 2, requestId, packId: "protons-100k", amountVnd: 1 },
    {
      schemaVersion: 2,
      requestId: "A6000000-0000-4000-8000-000000000002",
      packId: "protons-100k",
    },
  ]) {
    await denied(handlers.createOrder(companyId, input as never), 400);
  }
  await denied(handlers.order(companyId, "not-an-order"), 400);
  assert.equal(calls, 0);
});

test("an unavailable adapter preserves the durable creating order for exact retry", async () => {
  const f = fakeAdapter(async () => {
    throw new Error("transport outcome unknown");
  });
  const calls: string[] = [];
  const handlers = companyAIFundingHandlers({
    actorPrincipal: actor,
    checkoutOrigin,
    topUpAdapter: f.adapter,
    rpc: async (name) => {
      calls.push(name);
      if (name === "company_proton_topup_owner_authorize") return true;
      if (name === "company_proton_topup_create") return envelope;
      if (name === "company_proton_topup_claim_creation")
        return { ...envelope, claimed: true };
      throw new Error("must not record an unknown payment");
    },
  });
  assert.deepEqual(
    await handlers.createOrder(companyId, {
      schemaVersion: 2,
      requestId,
      packId: "protons-100k",
    }),
    creatingOrder,
  );
  assert.deepEqual(calls, [
    "company_proton_topup_owner_authorize",
    "company_proton_topup_create",
    "company_proton_topup_claim_creation",
  ]);
});

test("only an explicit adapter rejection closes a claimed creation", async () => {
  const f = fakeAdapter({
    kind: "creation_rejected",
    reason: "provider_forbidden",
  });
  const cancelled = { ...creatingOrder, state: "cancelled" as const };
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const handlers = companyAIFundingHandlers({
    actorPrincipal: actor,
    checkoutOrigin,
    topUpAdapter: f.adapter,
    rpc: async (name, args) => {
      calls.push({ name, args });
      if (name === "company_proton_topup_owner_authorize") return true;
      if (name === "company_proton_topup_create") return envelope;
      if (name === "company_proton_topup_claim_creation")
        return { ...envelope, claimed: true };
      return {
        order: cancelled,
        adapter: {
          ...adapterOrder,
          state: "cancelled",
          lifecycleState: "failed",
        },
      };
    },
  });
  assert.deepEqual(
    await handlers.createOrder(companyId, {
      schemaVersion: 2,
      requestId,
      packId: "protons-100k",
    }),
    cancelled,
  );
  assert.deepEqual(calls.at(-1), {
    name: "company_proton_topup_record_creation_rejection",
    args: { p_order: orderId, p_reason: "provider_forbidden" },
  });
});

test("order reads may reconcile but never authorize a new provider order", async () => {
  const f = fakeAdapter({ kind: "unknown" });
  const handlers = companyAIFundingHandlers({
    actorPrincipal: actor,
    checkoutOrigin,
    topUpAdapter: f.adapter,
    rpc: async () => envelope,
  });
  assert.deepEqual(await handlers.order(companyId, orderId), creatingOrder);
  assert.deepEqual(f.calls, [
    { order: adapterOrder, allowCreate: false },
  ]);
});

test("invalid adapter money or checkout authority is never recorded", async () => {
  for (const result of [
    {
      kind: "verified_payment",
      providerId: "company_pay_1",
      amountVnd: 1,
      state: "paid",
    },
    {
      kind: "verified_payment",
      providerId: "company_pay_1",
      amountVnd: 95_000,
      state: "pending",
      checkoutUrl: "https://evil.invalid/pay",
    },
  ] as CompanyTopUpAdapterResult[]) {
    const f = fakeAdapter(result);
    let records = 0;
    const handlers = companyAIFundingHandlers({
      actorPrincipal: actor,
      checkoutOrigin,
      topUpAdapter: f.adapter,
      rpc: async (name) => {
        if (name === "company_proton_topup_order") return envelope;
        records++;
        return envelope;
      },
    });
    await denied(handlers.order(companyId, orderId), 503);
    assert.equal(records, 0);
  }
});

test("closed protocol responses reject leaked operational fields", async () => {
  const handlers = companyAIFundingHandlers({
    actorPrincipal: actor,
    checkoutOrigin: null,
    rpc: async () => ({ ...wallet, ledgerId: orderId }),
  });
  await denied(handlers.wallet(companyId), 503);
});

test("the native route returns the frozen 403 for members on wallet, packs and both order paths", async () => {
  const handlers = () =>
    companyAIFundingHandlers({
      actorPrincipal: actor,
      checkoutOrigin: null,
      topUpAdapter: null,
      rpc: async () => {
        throw new MatrixAuthorityError(403);
      },
    });
  const specs = [
    {
      resource: { action: "wallet" as const, companyId },
      request: new Request(`https://api.test/companies/${companyId}/wallet`, {
        headers: { "X-Atum-Company-Funding": "2" },
      }),
    },
    {
      resource: { action: "packs" as const, companyId },
      request: new Request(`https://api.test/companies/${companyId}/wallet/packs`, {
        headers: { "X-Atum-Company-Funding": "2" },
      }),
    },
    {
      resource: { action: "create-order" as const, companyId },
      request: new Request(`https://api.test/companies/${companyId}/wallet/orders`, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "X-Atum-Company-Funding": "2",
        },
        body: JSON.stringify({ schemaVersion: 2, requestId, packId: "protons-100k" }),
      }),
    },
    {
      resource: { action: "order" as const, companyId, orderId },
      request: new Request(`https://api.test/companies/${companyId}/wallet/orders/${orderId}`, {
        headers: { "X-Atum-Company-Funding": "2" },
      }),
    },
  ];
  for (const spec of specs) {
    const response = await companyAIFundingRoute(spec.request, spec.resource, handlers);
    assert.equal(response.status, 403);
    assert.deepEqual(await response.json(), { schemaVersion: 2, error: { code: "denied" } });
  }
});
