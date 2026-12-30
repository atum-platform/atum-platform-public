import assert from "node:assert/strict";
import test from "node:test";

import { additiveProblems, widens } from "./additivity.mjs";

test("schema bounds may widen but never narrow", () => {
  assert.equal(widens({ type: "string", min: 1, max: 16 }, { type: "string", min: 0, max: 64 }), true);
  assert.equal(widens({ type: "array", items: { type: "integer", min: 1, max: 9 }, max: 16 },
    { type: "array", items: { type: "integer", min: 0, max: 10 }, max: 64 }), true);
  assert.equal(widens({ type: "string", min: 1, max: 16 }, { type: "string", min: 2, max: 16 }), false);
  assert.equal(widens({ type: "array", items: { type: "boolean" }, max: 16 },
    { type: "array", items: { type: "boolean" }, max: 15 }), false);
  assert.equal(widens({ type: "string" }, { type: "string", max: 64 }), false);
});

test("an additive minor may add an envelope branch and widen a profile literal", () => {
  const signed = { ref: "owner_client_meta_v24" };
  assert.equal(widens(signed, { anyOf: [signed, { ref: "owner_bearer_meta_v25" }] }), true);
  assert.equal(widens(
    { const: "atum.agent-home/2.4" },
    { enum: ["atum.agent-home/2.4", "atum.agent-home/2.5"] },
  ), true);
  assert.equal(widens(
    { const: "atum.agent-home/2.4" },
    { enum: ["atum.agent-home/2.5"] },
  ), false);
});

test("only named byte ceilings are monotonic scalar parameters", () => {
  const base = { parameters: { home_max_bytes: 536_870_912, outbox_body_max_bytes: 262_144, claim_ms: 120_000 } };
  assert.deepEqual(additiveProblems(base, { parameters: {
    home_max_bytes: 2_147_483_648, outbox_body_max_bytes: 2_097_152, claim_ms: 120_000,
  } }), []);
  assert.deepEqual(additiveProblems(base, { parameters: {
    home_max_bytes: 536_870_912, outbox_body_max_bytes: 131_072, claim_ms: 120_000,
  } }),
    ["parameter outbox_body_max_bytes changed"]);
  assert.deepEqual(additiveProblems(base, { parameters: {
    home_max_bytes: 536_870_912, outbox_body_max_bytes: 262_144, claim_ms: 180_000,
  } }),
    ["parameter claim_ms changed"]);
  assert.deepEqual(additiveProblems(base, { parameters: {
    home_max_bytes: 268_435_456, outbox_body_max_bytes: 262_144, claim_ms: 120_000,
  } }), ["parameter home_max_bytes changed"]);
});

test("the hydration byte cap may only widen", () => {
  const base = { hydration: { root: "HERMES_HOME", caps: { bytes: 536_870_912, files: 20_000 } } };
  assert.deepEqual(additiveProblems(base, { hydration: {
    root: "HERMES_HOME", caps: { bytes: 2_147_483_648, files: 20_000 },
  } }), []);
  assert.deepEqual(additiveProblems(base, { hydration: {
    root: "HERMES_HOME", caps: { bytes: 2_147_483_648, files: 40_000 },
  } }), ["hydration changed"]);
});

test("structured signer sets compare by value across parsed additive packs", () => {
  const base = {
    signing: {
      domain: "atum.device-service.v3\\0",
      signers: { "checkpoint.commit": ["cloud_workload"] },
    },
  };
  const carried = JSON.parse(JSON.stringify(base));
  assert.deepEqual(additiveProblems(base, carried), []);
  assert.deepEqual(additiveProblems(base, {
    signing: {
      domain: base.signing.domain,
      signers: { "checkpoint.commit": ["mac_executor"] },
    },
  }), ["signer of checkpoint.commit changed"]);
});
