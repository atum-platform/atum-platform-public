import assert from "node:assert/strict";
import { test } from "node:test";
import {
  signStoreAssertion,
  verifyStoreAssertion,
} from "./service-assertion.ts";
import {
  signStoreAssertion as mirrorSign,
  verifyStoreAssertion as mirrorVerify,
} from "../../../services/marketplace/packages/api/src/modules/atum-store/service-assertion.ts";
test("both verifiers bind paid-content reads to the exact path and signed principal/assistant with legacy or caps claims", () => {
  const key = "paid-content-test-key-000000000000";
  const binding = { method: "GET", path: "/atum-store/paid-content", body: "" };
  const identity = {
    principal: "10000000-0000-4000-8000-000000000001",
    assistantId: "10000000-0000-4000-8000-000000000002",
  };
  for (const caps of [undefined, ["skills.prefix.1"]]) {
    const input = { ...binding, ...identity, ...(caps ? { caps } : {}) };
    const a = signStoreAssertion(input, key),
      b = mirrorSign(input, key);
    // Fixed timestamps avoid a boundary between the independent copies.
    const fixedA = signStoreAssertion(input, key, { now: 100000 }),
      fixedB = mirrorSign(input, key, { now: 100000 });
    assert.equal(fixedA, fixedB);
    for (const verify of [verifyStoreAssertion, mirrorVerify]) {
      for (const token of [a, b])
        assert.deepEqual(verify(token, binding, key), {
          ...identity,
          ...(caps ? { caps } : {}),
        });
      assert.throws(() =>
        verify(a, { ...binding, path: "/atum-store/catalog" }, key),
      );
      assert.throws(() =>
        verify(
          a,
          { ...binding, path: "/atum-store/paid-content?principal=foreign" },
          key,
        ),
      );
    }
  }
});
