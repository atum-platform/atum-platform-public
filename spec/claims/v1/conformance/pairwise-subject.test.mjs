import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";

const root = new URL("../", import.meta.url);
const schema = JSON.parse(await readFile(new URL("claims.schema.json", root), "utf8"));
const vectors = JSON.parse(await readFile(new URL("conformance/vectors.json", root), "utf8"));

function eventVector(name) {
  return vectors.vectors.find((candidate) => candidate.name === name)?.value;
}

test("the exact lifecycle fixture carries the database pairwise-subject form", () => {
  const pattern = new RegExp(schema.$defs.PairwiseSubject.pattern, "u");
  const valid = eventVector("claim redeemed event valid");
  const legacy = eventVector("claim redeemed event rejects legacy UUID pairwise subject");

  assert.equal(valid?.data?.pairwise_subject, `ps_${"A".repeat(43)}`);
  assert.equal(pattern.test(valid.data.pairwise_subject), true);
  assert.equal(pattern.test(legacy.data.pairwise_subject), false);
  assert.equal(pattern.test("ps_short"), false);
});
