import assert from "node:assert/strict";
import { test } from "node:test";
import { MatrixAuthorityError } from "./matrix-authority.ts";
import { matrixStore } from "./matrix-store.ts";
import {
  GIFTABLE_PETS,
  giftEntitlementId,
  isGiftEntitlementId,
  uuidV5,
} from "./matrix-store-gifts.ts";

const principal = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const other = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee";
const offerId = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
const grantedId = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
const owner = { issuer: "https://mas.test/", subject: "human", principal };
const config = () => ({
  origin: "https://market.test",
  key: "test-only-store-service-key-32-bytes",
});

const catalog = {
  items: [{
    itemId: "pet/gigi", kind: "pet", title: { vi: "Gigi" }, summary: { vi: "x" },
    description: { vi: "x" }, tryPrompt: { vi: "x" }, needs: [], glyph: "x",
    accent: "#204060", featured: false, sortOrder: 0,
    offer: { id: offerId, version: 1, priceMicroProtons: 90_000_000_000,
      scope: "account", billingInterval: "one_time", delivery: "bundled" },
  }],
};

function grant(source?: "purchase" | "gift" | "compensation" | "promo") {
  return {
    id: grantedId, itemId: "pet/gigi", kind: "pet", state: "active",
    assistantId: null, delivery: "bundled", grantedAt: "2026-10-07T01:02:03.000Z",
    subscription: null, ...(source === undefined ? {} : { source }),
  };
}
function request(action: "catalog" | "entitlements", ownership = false) {
  return new Request(`https://api.test/api/matrix/v1/store/${action}`, {
    headers: ownership ? { "Atum-Store-Capabilities": "store.ownership.1" } : {},
  });
}
function purchase(ownership = false) {
  const idempotencyKey = "ffffffff-ffff-4fff-8fff-ffffffffffff";
  return new Request("https://api.test/api/matrix/v1/store/purchases", {
    method: "POST",
    headers: { "Content-Type": "application/json", "Idempotency-Key": idempotencyKey,
      ...(ownership ? { "Atum-Store-Capabilities": "store.ownership.1" } : {}) },
    body: JSON.stringify({ offerId, offerVersion: 1, idempotencyKey }),
  });
}
function cancel(id: string, ownership = false) {
  return new Request(`https://api.test/api/matrix/v1/store/entitlements/${id}/cancel`, {
    method: "POST",
    headers: { "Content-Type": "application/json",
      ...(ownership ? { "Atum-Store-Capabilities": "store.ownership.1" } : {}) },
    body: "{}",
  });
}
function market(entitlements = [grant("gift")], purchaseResult: unknown = {
  outcome: "already_owned", purchase: null, entitlement: grant("gift"),
}) {
  const sent: Array<{ method: string; path: string }> = [];
  const transport = (async (url: string, init: RequestInit) => {
    const path = new URL(url).pathname;
    sent.push({ method: init.method!, path });
    if (path === "/atum-store/catalog") return Response.json(catalog);
    if (path === "/atum-store/entitlements") return Response.json({ entitlements });
    if (path === "/atum-store/purchases") return Response.json(purchaseResult);
    if (path.endsWith("/cancel")) return Response.json({
      id: grantedId, itemId: "agent/research", kind: "agent", state: "active",
      assistantId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", delivery: "cloud",
      grantedAt: "2026-10-07T01:02:03.000Z", source: "gift",
      subscription: { state: "cancelled", renewAt: "2026-11-07T01:02:03.000Z", priceMicroProtons: 1, offerVersion: 1 },
    });
    throw new Error(`unexpected ${path}`);
  }) as typeof fetch;
  return { transport, sent };
}
const noRpc = async () => { throw new Error("Store ownership must come from Marketplace, never an RPC"); };
async function status(work: Promise<unknown>, expected: number) {
  await assert.rejects(work, (error: any) => error instanceof MatrixAuthorityError && error.status === expected);
}

test("historical synthetic gift IDs remain principal-bound RFC 4122 v5 cancel tombstones", () => {
  assert.equal(uuidV5("6ba7b810-9dad-11d1-80b4-00c04fd430c8", "www.example.com"), "2ed6657d-e927-568b-95e1-2665a8aea6a2");
  const gigi = giftEntitlementId(principal, "gigi");
  assert.equal(gigi, uuidV5(principal, "gift:pet/gigi"));
  assert.equal(giftEntitlementId(principal.toUpperCase(), "gigi"), gigi);
  assert.notEqual(giftEntitlementId(other, "gigi"), gigi);
  assert.equal(isGiftEntitlementId(principal, gigi.toUpperCase()), true);
  assert.equal(isGiftEntitlementId(other, gigi), false);
  assert.equal(isGiftEntitlementId(principal, grantedId), false);
});

test("durable Marketplace gift grants keep their real identity and time; source is capability-gated", async () => {
  for (const ownership of [false, true]) {
    const upstream = grant("gift");
    const value: any = await matrixStore(noRpc, config, market([upstream]).transport)(owner, request("entitlements", ownership), {
      kind: "store", action: "entitlements",
    });
    assert.equal(value.entitlements.length, 1);
    assert.equal(value.entitlements[0].id, grantedId);
    assert.equal(value.entitlements[0].grantedAt, upstream.grantedAt);
    assert.equal(isGiftEntitlementId(principal, value.entitlements[0].id), false);
    assert.equal(value.entitlements[0].source, ownership ? "gift" : undefined);
  }
});

test("ownership-capable entitlement clients receive each durable grant source and normalize absent source", async () => {
  for (const source of [undefined, "purchase", "gift", "compensation", "promo"] as const) {
    const value: any = await matrixStore(noRpc, config, market([grant(source)]).transport)(owner, request("entitlements", true), {
      kind: "store", action: "entitlements",
    });
    assert.equal(value.entitlements[0].source, source ?? "purchase");
  }
});

test("pet purchases are Marketplace authority: a real already_owned result passes through without gift RPC reads", async () => {
  for (const ownership of [false, true]) {
    const m = market();
    const result: any = await matrixStore(noRpc, config, m.transport)(owner, purchase(ownership), {
      kind: "store", action: "purchases",
    });
    assert.equal(result.outcome, "already_owned");
    assert.equal(result.entitlement.id, grantedId);
    assert.equal(result.entitlement.source, ownership ? "gift" : undefined);
    assert.deepEqual(m.sent, [
      { method: "GET", path: "/atum-store/catalog" },
      { method: "POST", path: "/atum-store/purchases" },
    ]);
  }
});

test("cached synthetic gift cancel IDs are refused locally while actual Marketplace IDs are forwarded", async () => {
  const m = market();
  const store = matrixStore(noRpc, config, m.transport);
  for (const slug of GIFTABLE_PETS)
    await status(store(owner, cancel(giftEntitlementId(principal, slug)), {
      kind: "store", action: "cancel", id: giftEntitlementId(principal, slug),
    }), 409);
  assert.deepEqual(m.sent, []);

  const value: any = await store(owner, cancel(grantedId, true), {
    kind: "store", action: "cancel", id: grantedId,
  });
  assert.equal(value.id, grantedId);
  assert.equal(value.source, "gift");
  assert.deepEqual(m.sent, [{ method: "POST", path: `/atum-store/entitlements/${grantedId}/cancel` }]);
});

test("source-aware purchase and recovery retain result correlations and omit source for legacy clients", async () => {
  const purchaseId = "99999999-9999-4999-8999-999999999999";
  const receipt = { outcome: "purchased", entitlement: grant("promo"), purchase: {
    id: purchaseId, state: "completed", itemId: "pet/gigi", offerId, offerVersion: 1,
    idempotencyKey: "ffffffff-ffff-4fff-8fff-ffffffffffff", assistantId: null,
    amountMicroProtons: 90_000_000_000, createdAt: "2026-10-07T01:02:03.000Z",
  } };
  for (const ownership of [false, true]) {
    const result: any = await matrixStore(noRpc, config, market([], receipt).transport)(owner, purchase(ownership), {
      kind: "store", action: "purchases",
    });
    assert.equal(result.entitlement.source, ownership ? "promo" : undefined);
    const recovered: any = await matrixStore(noRpc, config, async () => Response.json(receipt))(
      owner, new Request(`https://api.test/api/matrix/v1/store/purchases/${purchaseId}`, {
        headers: ownership ? { "Atum-Store-Capabilities": "store.ownership.1" } : {},
      }), { kind: "store", action: "purchase", id: purchaseId },
    );
    assert.equal(recovered.entitlement.source, ownership ? "promo" : undefined);
  }
  await status(matrixStore(noRpc, config, market([], {
    ...receipt, purchase: { ...receipt.purchase, idempotencyKey: purchaseId },
  }).transport)(owner, purchase(true), { kind: "store", action: "purchases" }), 503);
});
