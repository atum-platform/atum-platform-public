import assert from "node:assert/strict";
import test from "node:test";

import { identityEnsureErrorMessage, parseIdentityEnsureError } from "./identity-ensure-errors.ts";

const copy = {
  identifierConflict: "conflict",
  identifierInvalid: "invalid",
  identifierUnverified: "unverified",
  membershipSuspended: "suspended",
  membershipDeleted: "deleted",
  membershipUnavailable: "unavailable",
  sessionExpired: "expired",
};

test("keeps only the stable identity error vocabulary", () => {
  assert.equal(parseIdentityEnsureError("identifier_conflict"), "identifier_conflict");
  assert.equal(parseIdentityEnsureError("provider secret detail"), "membership_sync_failed");
  assert.equal(parseIdentityEnsureError(null), "membership_sync_failed");
});

test("maps lifecycle errors to explicit recovery copy", () => {
  assert.equal(identityEnsureErrorMessage("identifier_invalid", copy), "invalid");
  assert.equal(identityEnsureErrorMessage("membership_suspended", copy), "suspended");
  assert.equal(identityEnsureErrorMessage("membership_configuration_missing", copy), "unavailable");
  assert.equal(identityEnsureErrorMessage("unauthorized", copy), "expired");
});
