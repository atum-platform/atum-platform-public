import assert from "node:assert/strict";
import test from "node:test";

import { allowanceIdentityFromMas } from "./matrix-allowance-identity.ts";

const key = Buffer.alloc(32, 7).toString("base64url");
const page = (data: unknown[]) => ({ data, links: { self: "/", next: null } });
const resource = (type: string, id: string, attributes: Record<string, unknown>) => ({ type, id, attributes });

test("a Google subject is the stable allowance identity and raw provider data is not returned", () => {
  const result = allowanceIdentityFromMas("MASUSER", page([
    resource("upstream-oauth-link", "link", { user_id: "MASUSER", provider_id: "google", subject: "google-subject" }),
  ]), page([
    resource("upstream-oauth-provider", "google", { issuer: "https://accounts.google.com" }),
  ]), page([
    resource("user-email", "email", { user_id: "MASUSER", email: "Person@Example.test" }),
  ]), key);
  assert.equal(result.kind, "google");
  assert.match(result.fingerprint, /^\\x[0-9a-f]{64}$/u);
  assert.doesNotMatch(JSON.stringify(result), /google-subject|Person@Example/u);
});

test("a verified MAS email is the fallback and normalizes across accounts", () => {
  const one = allowanceIdentityFromMas("A", page([]), page([]), page([
    resource("user-email", "email-a", { user_id: "A", email: " Person@Example.test " }),
  ]), key);
  const two = allowanceIdentityFromMas("B", page([]), page([]), page([
    resource("user-email", "email-b", { user_id: "B", email: "person@example.test" }),
  ]), key);
  assert.equal(one.kind, "email");
  assert.equal(one.fingerprint, two.fingerprint);
});

test("missing, ambiguous, paginated or malformed identity data fails closed", () => {
  assert.throws(() => allowanceIdentityFromMas("A", page([]), page([]), page([]), key));
  assert.throws(() => allowanceIdentityFromMas("A", page([]), page([]), page([
    resource("user-email", "one", { user_id: "A", email: "one@example.test" }),
    resource("user-email", "two", { user_id: "A", email: "two@example.test" }),
  ]), key));
  assert.throws(() => allowanceIdentityFromMas("A", { data: [], links: { next: "/more" } }, page([]), page([]), key));
  assert.throws(() => allowanceIdentityFromMas("A", page([]), page([]), page([
    resource("user-email", "email", { user_id: "A", email: "not-an-email" }),
  ]), key));
  assert.throws(() => allowanceIdentityFromMas("A", page([]), page([]), page([
    resource("user-email", "email", { user_id: "A", email: "a@example.test" }),
  ]), "bad-key"));
});
