import assert from "node:assert/strict";
import { test } from "node:test";
import { readFileSync } from "node:fs";
import { matrixStore } from "./matrix-store.ts";
import { MatrixAuthorityError } from "./matrix-authority.ts";
import { verifyStoreAssertion } from "@atum/store-contract/service-assertion";
const principal = "10000000-0000-4000-8000-000000000006",
  assistantId = "10000000-0000-4000-8000-000000000005",
  agent = "10000000-0000-4000-8000-000000000004";
const owner = { principal, issuer: "https://mas.test", subject: "synthetic" };
const key = "store-golden-test-key-000000000000";
const data = (name: string) =>
  readFileSync(new URL(`./fixtures/${name}`, import.meta.url), "utf8");
const fixture = JSON.parse(data("store-v0183-input.json"));
const rpc = async () => {
  throw new Error("legacy Store requests must not read ownership RPCs");
};
function request(action: string, declaration?: string) {
  return new Request(`https://shell.test/api/matrix/v1/store/${action}`, {
    headers:
      declaration === undefined
        ? {}
        : { "Atum-Store-Capabilities": declaration },
  });
}
test("absent/malformed/unknown declarations keep every non-gift 0.18.3 byte while durable Marketplace gifts replace synthetic projection", async () => {
  const durableGift = {
    id: "10000000-0000-4000-8000-000000000099",
    itemId: "pet/cookie",
    kind: "pet",
    state: "active",
    assistantId: null,
    delivery: "bundled",
    grantedAt: "2026-10-07T00:00:00.000Z",
    subscription: null,
    source: "gift",
  };
  const handler = matrixStore(
    rpc,
    () => ({ origin: "https://market.test", key }),
    async (url) => Response.json(String(url).endsWith("/catalog")
      ? fixture.catalog
      : { entitlements: [fixture.entitlements.entitlements[0], durableGift] }),
    // The frozen 0.18.3 bytes include its hire listing; hires are operator-enabled here.
    () => true,
  );
  for (const declaration of [
    undefined,
    "skills.hub.1, INVALID",
    "future.feature.1",
    "",
  ]) {
    const catalog = await handler(owner, request("catalog", declaration), { kind: "store", action: "catalog" });
    assert.deepEqual(catalog, JSON.parse(data("store-v0183-output.json")).catalog);
    const result: any = await handler(owner, request("entitlements", declaration), { kind: "store", action: "entitlements" });
    const baseline = JSON.parse(data("store-v0183-output.json")).entitlements.entitlements;
    const nonGifts = baseline.filter((row: any) => row.itemId !== "pet/cookie" && row.itemId !== "pet/gigi");
    assert.deepEqual(result.entitlements.filter((row: any) => row.kind !== "pet"), nonGifts);
    // These are the intentional durable-grant differences from the frozen synthetic-gift output:
    // Marketplace owns the real UUID/timestamp and legacy clients never receive the source tag.
    const durable = result.entitlements.find((row: any) => row.itemId === "pet/cookie");
    assert.deepEqual(durable, (({ source: _source, ...row }) => row)(durableGift));
  }
});
test("gated rows are hidden before validation, the same valid row is visible with its token, requires never leaks", async () => {
  const item = fixture.catalog.items[0];
  const gated = {
    ...item,
    requires: ["pets.art.2"],
    privateInstructions: "PRIVATE_CANARY",
  };
  const handler = matrixStore(
    rpc,
    () => ({ origin: "https://market.test", key }),
    async () => Response.json({ items: [gated] }),
  );
  for (const header of [undefined, "skills.hub.1", "pets.art.2, INVALID"])
    assert.deepEqual(
      await handler(owner, request("catalog", header), {
        kind: "store",
        action: "catalog",
      }),
      { items: [] },
    );
  assert.deepEqual(
    await handler(owner, request("catalog", "pets.art.2"), {
      kind: "store",
      action: "catalog",
    }),
    { items: [item] },
  );
  const future = matrixStore(
    rpc,
    () => ({ origin: "https://market.test", key }),
    async () =>
      Response.json({
        items: [
          { ...gated, kind: "future", offer: { delivery: "install" } },
          item,
        ],
      }),
  );
  assert.deepEqual(
    await future(owner, request("catalog"), {
      kind: "store",
      action: "catalog",
    }),
    { items: [item] },
  );
});
test("a free official Hub skill is visible only to skills.hub.1 clients and preserves its install request", async () => {
  const item = {
    ...fixture.catalog.items[0],
    itemId: "skill/official/creative/concept-diagrams",
    kind: "skill",
    offer: null,
    requires: ["skills.hub.1"],
    install: { source: "hermes_hub", id: "official/creative/concept-diagrams" },
  };
  const handler = matrixStore(
    rpc,
    () => ({ origin: "https://market.test", key }),
    async () => Response.json({ items: [item] }),
  );
  assert.deepEqual(
    await handler(owner, request("catalog"), { kind: "store", action: "catalog" }),
    { items: [] },
  );
  const { requires: _requires, ...projected } = item;
  assert.deepEqual(
    await handler(owner, request("catalog", "skills.hub.1"), { kind: "store", action: "catalog" }),
    { items: [projected] },
  );
});
test("future install and assistant-scoped pet entitlements cannot blank a legacy list", async () => {
  const handler = matrixStore(
    async () => [],
    () => ({ origin: "https://market.test", key }),
    async () =>
      Response.json({
        entitlements: [
          ...fixture.entitlements.entitlements,
          { kind: "pet", assistantId, delivery: "bundled" },
          { delivery: "install" },
          { delivery: "hub" },
        ],
      }),
  );
  const value = await handler(owner, request("entitlements"), {
    kind: "store",
    action: "entitlements",
  });
  const baseline = JSON.parse(data("store-v0183-output.json")).entitlements
    .entitlements;
  assert.deepEqual(value, {
    entitlements: baseline.slice(0, fixture.entitlements.entitlements.length),
  });
});
test("unknown Marketplace source metadata remains legacy-opaque but fails closed for ownership clients", async () => {
  const unknown = { ...fixture.entitlements.entitlements[1], source: "future_grant" };
  const handler = matrixStore(
    async () => { throw new Error("entitlement projection has no RPC dependency"); },
    () => ({ origin: "https://market.test", key }),
    async () => Response.json({ entitlements: [unknown] }),
  );
  const legacy: any = await handler(owner, request("entitlements"), { kind: "store", action: "entitlements" });
  assert.equal(legacy.entitlements[0].source, undefined);
  await assert.rejects(
    handler(owner, request("entitlements", "store.ownership.1"), { kind: "store", action: "entitlements" }),
    (e: any) => e instanceof MatrixAuthorityError && e.status === 503,
  );
});
test("malformed internal requires fails closed instead of making a paid item ungated", async () => {
  const handler = matrixStore(
    rpc,
    () => ({ origin: "https://market.test", key }),
    async () =>
      Response.json({
        items: [{ ...fixture.catalog.items[0], requires: null }],
      }),
  );
  await assert.rejects(
    handler(owner, request("catalog"), { kind: "store", action: "catalog" }),
    (e: any) => e instanceof MatrixAuthorityError && e.status === 503,
  );
});
test("Shell signs canonical caps on all transport requests and records only none/declared telemetry", async (t) => {
  const logs: string[] = [];
  t.mock.method(console, "info", (message: string) => {
    logs.push(message);
  });
  for (const header of [
    undefined,
    "store.ownership.1, skills.hub.1, skills.hub.1, future.feature.1",
  ]) {
    const handler = matrixStore(
      async () => [],
      () => ({ origin: "https://market.test", key }),
      async (url, options) => {
        const path = new URL(String(url)).pathname;
        const identity = verifyStoreAssertion(
          new Headers(options?.headers).get("X-Atum-Store-Assertion")!,
          { path, method: "GET", body: "" },
          key,
        );
        assert.deepEqual(identity, {
          principal,
          assistantId: null,
          ...(header ? { caps: ["skills.hub.1", "store.ownership.1"] } : {}),
        });
        assert.equal(
          new Headers(options?.headers).get("Atum-Store-Capabilities"),
          null,
        );
        return Response.json(path === "/atum-store/entitlements" ? { entitlements: [] } : { items: [] });
      },
    );
    await handler(owner, request("catalog", header), {
      kind: "store",
      action: "catalog",
    });
  }
  assert.deepEqual(logs, [
    "store_request caps=none",
    "store_request caps=declared",
  ]);
});
