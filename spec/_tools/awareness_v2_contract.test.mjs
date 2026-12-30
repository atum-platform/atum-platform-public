import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

const readJson = (path) => JSON.parse(readFileSync(path, "utf8"));
const v1 = readJson("spec/awareness/v1/contract.json");
const v2 = readJson("spec/awareness/v2/contract.json");
const v1Pin = readFileSync("spec/awareness/v1/PINNED-SHA256", "utf8").trim();

test("awareness v2 cross-pins immutable v1 and allocates the next major profile", () => {
  assert.equal(v1Pin, "a692ba44c8362c3e9d5227f37d60eb67595f070d6b4e0d84cd8a5d1f10e48c2b");
  assert.deepEqual(v2.base, { contract: "atum.awareness/1", path: "spec/awareness/v1", sha256: v1Pin });
  assert.equal(v2.contract_id, "atum.awareness");
  assert.equal(v2.version, 2);
  assert.equal(v2.protocol_release, "0.7.58");
});

test("awareness v2 preserves v1 managed envelopes, citations and cited fixture bytes", () => {
  assert.deepEqual(v2.messages["envelope.managed.v1"].schema, v1.messages["envelope.managed"].schema);
  assert.deepEqual(v2.messages["retrieval.response.v1"].schema, v1.messages["retrieval.response"].schema);
  assert.deepEqual(v2.types.citation, v1.types.citation);
  assert.deepEqual(v2.types.source_ref, v1.types.source_ref);
  assert.deepEqual(v2.types.object_ref, v1.types.object_ref);
  assert.deepEqual(
    readFileSync("spec/awareness/v2/fixtures/legacy-envelope.managed.json"),
    readFileSync("spec/awareness/v1/fixtures/envelope-human-group-message.managed.json"),
  );
  assert.deepEqual(
    readFileSync("spec/awareness/v2/fixtures/legacy-retrieval.response.json"),
    readFileSync("spec/awareness/v1/fixtures/retrieval-private-response.json"),
  );
});

test("awareness v2 freezes the full authority, privacy and lineage surface", () => {
  assert.deepEqual(Object.keys(v2.types.control_snapshot.required), [
    "state", "revision", "policyGeneration", "keyGeneration", "serviceGeneration",
  ]);
  assert.deepEqual(v2.types.control_snapshot.required.state.enum, ["on", "off", "forgotten"]);
  assert.equal(v2.state_machines.memory_control.terminal.includes("forgotten"), true);
  assert.equal(v2.state_machines.memory_control.transitions.some(([from]) => from === "forgotten"), false);
  assert.deepEqual(v2.types.evidence_lineage.anyOf.map((branch) => branch.required.kind.const), ["personal", "company"]);
  assert.equal(v2.types.embedding_policy.anyOf[1].required.meterContract.const, "atum.brain-embedding-meter/2");
  assert.equal(v2.types.embedding_policy.anyOf[1].required.fallback.const, "keyword");
  assert.equal(v2.types.purge_receipt.anyOf.at(-1).required.physicalPurge.const, "verified");
  assert.equal(v2.types.purge_receipt.anyOf.slice(0, -1).every((branch) => branch.required.physicalPurge.const === "not_proven"), true);
});
