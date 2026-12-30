import assert from "node:assert/strict";
import test from "node:test";
import { isAuthorizedCronRequest } from "./cron-auth.ts";

test("cron bearer authorization fails closed and compares the complete secret", () => {
  const request = (authorization?: string) => new Request(
    "http://localhost/api/cron/test",
    authorization ? { headers: { authorization } } : {},
  );

  assert.equal(isAuthorizedCronRequest(request(), "secret"), false);
  assert.equal(isAuthorizedCronRequest(request("Bearer secret"), undefined), false);
  assert.equal(isAuthorizedCronRequest(request("Basic secret"), "secret"), false);
  assert.equal(isAuthorizedCronRequest(request("Bearer secre"), "secret"), false);
  assert.equal(isAuthorizedCronRequest(request("Bearer secret"), "secret"), true);
});
