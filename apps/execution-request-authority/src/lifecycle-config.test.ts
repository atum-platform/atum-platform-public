import { describe, it } from "node:test";
import assert from "node:assert/strict";

import { lifecycleAuthorityConfig } from "./lifecycle-config.js";

const completeEnvironment = {
  ATUM_LIFECYCLE_AUTHORITY_DATABASE_URL: "postgresql://lifecycle@example.invalid/postgres",
  ATUM_LIFECYCLE_SIGNING_KEY_ID: "lifecycle-2026-08-v1",
  ATUM_LIFECYCLE_SIGNING_PRIVATE_KEY: "A".repeat(43),
};

describe("lifecycle authority configuration", () => {
  it("requires only the lifecycle trust boundary", () => {
    assert.deepEqual(lifecycleAuthorityConfig(completeEnvironment), {
      databaseUrl: completeEnvironment.ATUM_LIFECYCLE_AUTHORITY_DATABASE_URL,
      keyId: completeEnvironment.ATUM_LIFECYCLE_SIGNING_KEY_ID,
      privateKeySeed: completeEnvironment.ATUM_LIFECYCLE_SIGNING_PRIVATE_KEY,
      pollMilliseconds: 30_000,
    });
  });

  it("fails closed when any lifecycle secret is absent", () => {
    assert.throws(
      () => lifecycleAuthorityConfig({}),
      /ATUM_LIFECYCLE_AUTHORITY_DATABASE_URL_required/,
    );
    assert.throws(
      () => lifecycleAuthorityConfig({
        ATUM_LIFECYCLE_AUTHORITY_DATABASE_URL: completeEnvironment.ATUM_LIFECYCLE_AUTHORITY_DATABASE_URL,
      }),
      /ATUM_LIFECYCLE_SIGNING_KEY_ID_required/,
    );
    assert.throws(
      () => lifecycleAuthorityConfig({
        ATUM_LIFECYCLE_AUTHORITY_DATABASE_URL: completeEnvironment.ATUM_LIFECYCLE_AUTHORITY_DATABASE_URL,
        ATUM_LIFECYCLE_SIGNING_KEY_ID: completeEnvironment.ATUM_LIFECYCLE_SIGNING_KEY_ID,
      }),
      /ATUM_LIFECYCLE_SIGNING_PRIVATE_KEY_required/,
    );
  });

  it("rejects malformed database URLs without retaining the credential", () => {
    const secret = "do-not-log-this";
    assert.throws(
      () => lifecycleAuthorityConfig({
        ...completeEnvironment,
        ATUM_LIFECYCLE_AUTHORITY_DATABASE_URL:
          `postgresql://lifecycle:${secret}@example.invalid:54x32/postgres`,
      }),
      (error: unknown) => error instanceof Error
        && error.message === "invalid_lifecycle_database_url"
        && !JSON.stringify(error).includes(secret),
    );
  });

  it("rejects polling intervals outside the operational envelope", () => {
    for (const value of ["49", "60001", "1.5", "not-a-number"]) {
      assert.throws(
        () => lifecycleAuthorityConfig({ ...completeEnvironment, ATUM_LIFECYCLE_AUTHORITY_POLL_MS: value }),
        /ATUM_LIFECYCLE_AUTHORITY_POLL_MS_invalid/,
      );
    }
    assert.equal(lifecycleAuthorityConfig({ ...completeEnvironment, ATUM_LIFECYCLE_AUTHORITY_POLL_MS: "1000" }).pollMilliseconds, 1000);
    assert.equal(lifecycleAuthorityConfig({ ...completeEnvironment, ATUM_LIFECYCLE_AUTHORITY_POLL_MS: "60000" }).pollMilliseconds, 60_000);
  });
});
