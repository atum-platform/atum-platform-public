import assert from "node:assert/strict";
import { test } from "node:test";
import { matrixStore, matrixStoreConfig } from "./matrix-store.ts";
import {
  MatrixAuthorityError,
  matrixDomainHandler,
  type MasAuthority,
} from "./matrix-authority.ts";
import { verifyStoreAssertion } from "@atum/store-contract/service-assertion";
const principal = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
  assistantId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
  offerId = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
const owner = { issuer: "https://mas.test/", subject: "human", principal };
const key = "test-only-store-service-key-32-bytes";
const input = {
  offerId,
  offerVersion: 1,
  assistantId,
  idempotencyKey: "dddddddd-dddd-4ddd-8ddd-dddddddddddd",
};
const offer = {
  id: offerId,
  version: 1,
  priceMicroProtons: 19000000001,
  scope: "agent",
  billingInterval: "one_time",
  delivery: "cloud",
};
const item = {
  itemId: "skill/launch",
  kind: "skill",
  title: { vi: "Kỹ năng" },
  summary: { vi: "Tóm tắt" },
  description: { vi: "Mô tả" },
  tryPrompt: { vi: "Thử" },
  needs: [],
  glyph: "✦",
  accent: "#204060",
  featured: true,
  sortOrder: 0,
  offer,
};
function req(body = JSON.stringify(input), extra: Record<string, string> = {}) {
  return new Request("https://api.test/api/matrix/v1/store/purchases", {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "Idempotency-Key": input.idempotencyKey,
      ...extra,
    },
    body,
  });
}
async function denied(work: Promise<unknown>, status: number) {
  await assert.rejects(
    work,
    (e: any) => e instanceof MatrixAuthorityError && e.status === status,
  );
}
test("Shell verifies active agent ownership then signs the exact private request, without forwarding credentials", async () => {
  const calls: any[] = [];
  let forwarded: { headers: Headers; body: string } | undefined;
  const handler = matrixStore(
    async (name, args) => {
      calls.push({ name, args });
      return {
        assistant: { id: assistantId },
        definition: { secret: "PRIVATE_CANARY" },
      };
    },
    () => ({ origin: "https://market.test", key }),
    async (url, options) => {
      // The gift guard reads the catalog first (a skill: nothing more to check).
      if (url === "https://market.test/atum-store/catalog")
        return Response.json({ items: [item] });
      assert.equal(url, "https://market.test/atum-store/purchases");
      const headers = new Headers(options?.headers);
      assert.equal(headers.get("authorization"), null);
      assert.equal(headers.get("cookie"), null);
      assert.deepEqual(
        verifyStoreAssertion(
          headers.get("x-atum-store-assertion")!,
          {
            method: "POST",
            path: "/atum-store/purchases",
            body: options!.body as string,
          },
          key,
        ),
        { principal, assistantId },
      );
      assert.equal((options!.body as string).includes("PRIVATE_CANARY"), false);
      forwarded = { headers, body: options!.body as string };
      return Response.json({
        outcome: "refused",
        code: "insufficient_protons",
        privateInstructions: "PRIVATE_CANARY",
      });
    },
  );
  assert.deepEqual(
    await handler(owner, req(), { kind: "store", action: "purchases" }),
    { outcome: "refused", code: "insufficient_protons" },
  );
  // The Marketplace refuses a purchase (400 invalid_request) unless its Idempotency-Key
  // header equals the body's idempotencyKey (services/marketplace/packages/api/src/api/
  // atum-store/purchases/route.ts), so the Shell forwards the key it checked.
  assert.ok(forwarded);
  assert.equal(
    forwarded.headers.get("idempotency-key"),
    JSON.parse(forwarded.body).idempotencyKey,
  );
  assert.equal(forwarded.headers.get("idempotency-key"), input.idempotencyKey);
  assert.deepEqual(calls, [
    {
      name: "matrix_read_agent_definition",
      args: { p_owner: principal, p_assistant: assistantId },
    },
  ]);
});
test("catalog projection retains exact micro units and never emits protected bodies/provider metadata", async () => {
  const handler = matrixStore(
    async () => {},
    () => ({ origin: "https://market.test", key }),
    async () =>
      Response.json({
        items: [
          {
            ...item,
            privateInstructions: "PRIVATE_CANARY",
            metadata: { secret: "PRIVATE_CANARY" },
          },
        ],
      }),
  );
  const value = await handler(
    owner,
    new Request("https://api.test/api/matrix/v1/store/catalog"),
    { kind: "store", action: "catalog" },
  );
  assert.deepEqual(value, { items: [item] });
  assert.equal(JSON.stringify(value).includes("PRIVATE_CANARY"), false);
});
test("a foreign or inactive target cannot reach the provider", async () => {
  let sent = false;
  const handler = matrixStore(
    async () => {
      throw new MatrixAuthorityError(403);
    },
    () => ({ origin: "https://market.test", key }),
    async () => {
      sent = true;
      return Response.json({});
    },
  );
  await denied(
    handler(owner, req(), { kind: "store", action: "purchases" }),
    403,
  );
  assert.equal(sent, false);
});
test("principal-selection, mismatched keys, GET bodies and unknown fields fail before privileged calls", async () => {
  let called = false;
  const handler = matrixStore(
    async () => {
      called = true;
    },
    () => ({ origin: "https://market.test", key }),
    async () => {
      called = true;
      return Response.json({});
    },
  );
  for (const body of [
    { ...input, principal },
    { ...input, customer_id: "cust_1" },
    { ...input, offerVersion: 1.5 },
  ])
    await denied(
      handler(owner, req(JSON.stringify(body)), {
        kind: "store",
        action: "purchases",
      }),
      400,
    );
  await denied(
    handler(owner, req(undefined, { "Idempotency-Key": offerId }), {
      kind: "store",
      action: "purchases",
    }),
    400,
  );
  await denied(
    handler(
      owner,
      new Request(
        "https://api.test/api/matrix/v1/store/catalog?principal=" + principal,
      ),
      { kind: "store", action: "catalog" },
    ),
    400,
  );
  await denied(
    handler(owner, req("{}"), { kind: "store", action: "catalog" }),
    400,
  );
  assert.equal(called, false);
});
test("inactive provider is an explicit unavailable purchase outcome and never touches ownership or payment", async () => {
  const handler = matrixStore(
    async () => {
      throw new Error("must not call");
    },
    () => null,
    async () => {
      throw new Error("must not call");
    },
  );
  assert.deepEqual(
    await handler(owner, req(), { kind: "store", action: "purchases" }),
    { outcome: "refused", code: "feature_unavailable" },
  );
  await denied(
    handler(
      owner,
      new Request("https://api.test/api/matrix/v1/store/catalog"),
      { kind: "store", action: "catalog" },
    ),
    503,
  );
});
test("only fresh native MAS identity mounts Store; browser Origin and inactive tokens cannot reach it", async () => {
  let calls = 0;
  let active = true;
  const mas = {
    introspect: async () => ({
      active,
      client_id: "native",
      token_type: "access_token",
      sub: "human",
      scope: "openid",
      nbf: 0,
      exp: Date.now() / 1000 + 100,
    }),
    session: async () => {},
    agentUser: async () => ({ id: "x", matrixUser: "@x:test" }),
    userStatus: async () => "active",
  } as MasAuthority;
  const handler = matrixDomainHandler(
    { issuer: owner.issuer, nativeClientId: "native" },
    mas,
    async () => owner,
    undefined,
    undefined,
    undefined,
    undefined,
    undefined,
    undefined,
    undefined,
    undefined,
    async (actual) => {
      calls++;
      assert.deepEqual(actual, owner);
      return { items: [] };
    },
  );
  const read = (headers: Record<string, string> = {}) =>
    handler(
      new Request("https://api.test/api/matrix/v1/store/catalog", {
        headers: { Authorization: "Bearer native-token", ...headers },
      }),
      { kind: "store", action: "catalog" },
    );
  assert.equal((await read()).status, 200);
  assert.equal(calls, 1);
  assert.equal((await read({ Origin: "https://attacker.test" })).status, 403);
  active = false;
  assert.equal((await read()).status, 401);
  assert.equal(calls, 1);
});
test("configured service origin and key are fail closed", () => {
  assert.equal(matrixStoreConfig({}), null);
  for (const origin of [
    "http://market.test/",
    "https://market.test/admin",
    "https://user:pass@market.test/",
    "https://market.test/?principal=x",
  ])
    assert.throws(() =>
      matrixStoreConfig({
        ATUM_STORE_MATRIX_ENABLED: "true",
        ATUM_STORE_API_ORIGIN: origin,
        ATUM_STORE_SERVICE_KEY: key,
      }),
    );
  assert.deepEqual(
    matrixStoreConfig({
      ATUM_STORE_MATRIX_ENABLED: "true",
      ATUM_STORE_API_ORIGIN: "https://market.test/",
      ATUM_STORE_SERVICE_KEY: key,
    }),
    { origin: "https://market.test", key },
  );
});
