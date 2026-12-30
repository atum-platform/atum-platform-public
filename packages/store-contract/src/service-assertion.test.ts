import { test } from "node:test";
import assert from "node:assert/strict";
import {
  signStoreAssertion,
  verifyStoreAssertion,
} from "./service-assertion.ts";
const key = "test-only-store-service-key-32-bytes";
const owner = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const agent = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const request = {
  method: "POST",
  path: "/atum-store/purchases",
  body: '{"offerVersion":1}',
};
test("assertion binds exact bytes, route, method, owner and validated target", () => {
  const token = signStoreAssertion(
    { ...request, principal: owner, assistantId: agent },
    key,
    { now: 100000 },
  );
  assert.deepEqual(verifyStoreAssertion(token, request, key, { now: 110000 }), {
    principal: owner,
    assistantId: agent,
  });
  for (const changed of [
    { ...request, body: '{"offerVersion":2}' },
    { ...request, body: '{ "offerVersion":1}' },
    { ...request, path: "/atum-store/tasks" },
    { ...request, method: "GET" },
  ])
    assert.throws(() =>
      verifyStoreAssertion(token, changed, key, { now: 110000 }),
    );
  assert.throws(() =>
    verifyStoreAssertion(token, request, key + "other", { now: 110000 }),
  );
});
test("expired, future, malformed or wrong-scope assertions grant nothing", () => {
  const token = signStoreAssertion(
    { ...request, principal: owner, assistantId: null },
    key,
    { now: 100000 },
  );
  assert.throws(() =>
    verifyStoreAssertion(token, request, key, { now: 130000 }),
  );
  assert.throws(() =>
    verifyStoreAssertion(token, request, key, { now: 94000 }),
  );
  assert.throws(() =>
    verifyStoreAssertion(token + "x", request, key, { now: 100000 }),
  );
  assert.throws(() =>
    signStoreAssertion(
      {
        ...request,
        path: "/admin/orders",
        principal: owner,
        assistantId: null,
      },
      key,
    ),
  );
  assert.throws(() =>
    signStoreAssertion(
      { ...request, principal: "customer_any", assistantId: null },
      key,
    ),
  );
  assert.throws(() =>
    signStoreAssertion(
      { ...request, principal: owner, assistantId: null },
      "short",
    ),
  );
});
