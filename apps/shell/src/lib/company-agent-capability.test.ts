import assert from "node:assert/strict";
import { test } from "node:test";
import { cloudExecutionAuthority } from "./cloud-execution-authority.ts";
const id = "01590000-0000-4000-8000-000000000001";


test("assignments preserve native advertisement and owner language without admission", async () => {
  const feed = { assignments: [{ ownerPrincipal: id, ownerLanguage: "ja" }], cursor: "c4", pollAfterMs: 5000,
    companyAgentNative: { version: 1 } };
  const calls: string[] = [];
  const authority = cloudExecutionAuthority(async name => { calls.push(name); return feed; });
  assert.deepEqual(await authority.assignments(id, "a".repeat(64), 4), feed);
  assert.deepEqual(calls, ["cloud_controller_assignments"]);
  const absent = { assignments: [], cursor: "c4", pollAfterMs: 5000 };
  assert.deepEqual(await cloudExecutionAuthority(async () => absent).assignments(id, "a".repeat(64)), absent);
});
