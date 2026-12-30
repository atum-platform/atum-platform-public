import { test } from "node:test";
import assert from "node:assert/strict";
import { cloudEnabled, cloudOpenFor, cloudReaderOpenFor } from "./cloud-access.ts";

const owner = "3f9a1c7e-5b2d-4e8f-9a1b-2c3d4e5f6a7b";
const other = "9b2d4e6f-8a1c-4b3d-8e5f-7a9b1c3d5e7f";

test("the cloud is open for every owner once the global flag is on, whatever the allowlist says", () => {
  for (const owners of [undefined, "", owner, `${owner},not-a-uuid`]) {
    const env = { ATUM_MATRIX_CLOUD_ENABLED: "true", ATUM_MATRIX_CLOUD_OWNERS: owners };
    assert.equal(cloudOpenFor(env, owner), true, String(owners));
    assert.equal(cloudOpenFor(env, other), true, String(owners));
  }
  assert.equal(cloudEnabled({ ATUM_MATRIX_CLOUD_ENABLED: "true" }), true);
});

test("the global flag is the cloud's kill switch for every owner, the owner reader included", () => {
  for (const flag of [undefined, "", "false", "1", "TRUE"]) {
    const env = { ATUM_MATRIX_CLOUD_ENABLED: flag, ATUM_MATRIX_CLOUD_OWNERS: owner };
    assert.equal(cloudOpenFor(env, owner), false, String(flag));
    assert.equal(cloudReaderOpenFor(env, owner), false, String(flag));
    assert.equal(cloudReaderOpenFor(env, other), false, String(flag));
  }
});

test("the owner reader is open for every owner once the flag is on: no allowlist is read (cloud-owner-reader 1.1)", () => {
  for (const owners of [undefined, "", owner, `${owner},not-a-uuid`, " , "]) {
    const env = { ATUM_MATRIX_CLOUD_ENABLED: "true", ATUM_MATRIX_CLOUD_OWNERS: owners };
    assert.equal(cloudReaderOpenFor(env, owner), true, String(owners));
    assert.equal(cloudReaderOpenFor(env, other), true, String(owners));
  }
});
