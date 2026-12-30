import assert from "node:assert/strict";
import { test } from "node:test";
import { readFileSync } from "node:fs";
import { createHmac } from "node:crypto";
import {
  parseStoreCapabilities,
  satisfiesStoreRequirements,
  STORE_CAPABILITIES,
} from "./capabilities.ts";
import {
  signStoreAssertion,
  verifyStoreAssertion,
} from "./service-assertion.ts";
import {
  signStoreAssertion as mirrorSign,
  verifyStoreAssertion as mirrorVerify,
} from "../../../services/marketplace/packages/api/src/modules/atum-store/service-assertion.ts";
import {
  parseStoreCapabilities as mirrorParse,
  satisfiesStoreRequirements as mirrorRequirements,
} from "../../../services/marketplace/packages/api/src/modules/atum-store/capabilities.ts";
const data = (file: string) =>
  JSON.parse(
    readFileSync(
      new URL(`../../../spec/store/v1.1/${file}`, import.meta.url),
      "utf8",
    ),
  );
for (const name of [
  "absent",
  "empty",
  "valid",
  "duplicate",
  "unknown",
  "malformed",
  "too-long",
  "too-many",
]) {
  test(`real header parser satisfies frozen ${name} fixture`, () => {
    const f = data(`fixtures/capabilities-${name}.json`);
    for (const parse of [parseStoreCapabilities, mirrorParse])
      assert.deepEqual(parse(f.header), f.effective);
  });
}
test("parser counts duplicates before dedup, validates unknowns before dropping, and bounds UTF-8 bytes", () => {
  assert.deepEqual(parseStoreCapabilities(Array(17).fill("a.1").join(",")), []);
  assert.deepEqual(parseStoreCapabilities("skills.hub.1, wrong!"), []);
  assert.deepEqual(parseStoreCapabilities("skills.hub.1, future.feature.1"), [
    "skills.hub.1",
  ]);
  assert.deepEqual(
    parseStoreCapabilities(" skills.hub.1 , skills.prefix.1, skills.hub.1 "),
    ["skills.hub.1", "skills.prefix.1"],
  );
  assert.deepEqual(
    parseStoreCapabilities("a".repeat(241) + ".1,skills.hub.1"),
    ["skills.hub.1"],
  ); // 256 bytes
  assert.deepEqual(
    parseStoreCapabilities("a".repeat(242) + ".1,skills.hub.1"),
    [],
  );
  assert.deepEqual(
    STORE_CAPABILITIES,
    data("contract.json").capability_catalogue,
  );
});
test("requires is internal, all tokens are required and malformed storage fails closed", () => {
  assert.equal(mirrorRequirements(["pets.art.2"]), false);
  assert.equal(mirrorRequirements(["pets.art.2"], ["pets.art.2"]), true);
  assert.equal(satisfiesStoreRequirements(undefined), true);
  assert.equal(satisfiesStoreRequirements([]), true);
  assert.equal(satisfiesStoreRequirements(["pets.art.2"]), false);
  assert.equal(
    satisfiesStoreRequirements(["pets.art.2", "skills.hub.1"], ["pets.art.2"]),
    false,
  );
  assert.equal(
    satisfiesStoreRequirements(["pets.art.2"], ["pets.art.2"]),
    true,
  );
  for (const bad of [
    null,
    "pets.art.2",
    ["INVALID"],
    [null],
    Array(17).fill("a.1"),
  ])
    assert.throws(() => satisfiesStoreRequirements(bad));
});
const key = "store-contract-synthetic-test-key-0000";
const f = data("fixtures/assertion-nine-claims.json");
const binding = { method: f.method, path: f.path, body: "" };
const identity = { principal: f.principal, assistantId: f.assistantId };
const now = f.issuedAt * 1000;
function signed(claims: any) {
  const payload = Buffer.from(JSON.stringify(claims)).toString("base64url");
  return `${payload}.${createHmac("sha256", key).update(payload).digest("base64url")}`;
}
test("package and Marketplace implementations verify each other's eight/nine real-byte assertions", () => {
  for (const caps of [undefined, f.caps, ["future.feature.1"]]) {
    const input = { ...binding, ...identity, ...(caps ? { caps } : {}) };
    const a = signStoreAssertion(input, key, { now }),
      b = mirrorSign(input, key, { now });
    assert.equal(a, b);
    for (const verify of [verifyStoreAssertion, mirrorVerify]) {
      assert.deepEqual(verify(a, binding, key, { now }), {
        ...identity,
        ...(caps ? { caps } : {}),
      });
      assert.deepEqual(verify(b, binding, key, { now }), {
        ...identity,
        ...(caps ? { caps } : {}),
      });
    }
  }
  const token = signStoreAssertion(
    { ...binding, ...identity, caps: f.caps },
    key,
    { now },
  );
  assert.deepEqual(
    JSON.parse(Buffer.from(token.split(".")[0], "base64url").toString()),
    f,
  );
  const tampered =
    Buffer.from(JSON.stringify({ ...f, caps: ["pets.art.2"] })).toString(
      "base64url",
    ) +
    "." +
    token.split(".")[1];
  for (const verify of [verifyStoreAssertion, mirrorVerify])
    assert.throws(() => verify(tampered, binding, key, { now }));
});
test("even a signed declaration denies noncanonical caps and extra claims in both copies", () => {
  for (const caps of [
    [],
    null,
    "pets.art.2",
    ["INVALID"],
    ["skills.hub.1", "skills.hub.1"],
    ["store.ownership.1", "skills.hub.1"],
    Array(17).fill("a.1"),
    ["a".repeat(256) + ".1"],
  ]) {
    for (const sign of [signStoreAssertion, mirrorSign])
      assert.throws(() =>
        sign({ ...binding, ...identity, caps }, key, { now }),
      );
    for (const verify of [verifyStoreAssertion, mirrorVerify])
      assert.throws(() =>
        verify(signed({ ...f, caps }), binding, key, { now }),
      );
  }
  for (const verify of [verifyStoreAssertion, mirrorVerify])
    assert.throws(() =>
      verify(signed({ ...f, admin: true }), binding, key, { now }),
    );
});
