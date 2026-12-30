import { describe, it } from "node:test";
import assert from "node:assert/strict";

import { launchAuthorityConfig } from "./launch-config.js";

const completeEnvironment = {
  ATUM_LAUNCH_AUTHORITY_DATABASE_URL: "postgresql://launch@example.invalid/postgres",
  ATUM_LAUNCH_SIGNING_KEY_ID: "launch-2026-09-v1",
  ATUM_LAUNCH_SIGNING_PRIVATE_KEY: "A".repeat(43),
};

describe("launch authority configuration", () => {
  it("requires only the launch trust boundary and polls at 30000 ms by default", () => {
    assert.deepEqual(launchAuthorityConfig(completeEnvironment), {
      databaseUrl: completeEnvironment.ATUM_LAUNCH_AUTHORITY_DATABASE_URL,
      keyId: completeEnvironment.ATUM_LAUNCH_SIGNING_KEY_ID,
      privateKeySeed: completeEnvironment.ATUM_LAUNCH_SIGNING_PRIVATE_KEY,
      pollMilliseconds: 30_000,
    });
  });

  it("ignores lifecycle settings entirely", () => {
    assert.throws(
      () => launchAuthorityConfig({
        ATUM_LIFECYCLE_AUTHORITY_DATABASE_URL: "postgresql://lifecycle@example.invalid/postgres",
        ATUM_LIFECYCLE_SIGNING_KEY_ID: "lifecycle-2026-08-v1",
        ATUM_LIFECYCLE_SIGNING_PRIVATE_KEY: "A".repeat(43),
      }),
      /ATUM_LAUNCH_AUTHORITY_DATABASE_URL_required/,
    );
  });

  it("fails closed when any launch secret is absent", () => {
    assert.throws(() => launchAuthorityConfig({}), /ATUM_LAUNCH_AUTHORITY_DATABASE_URL_required/);
    assert.throws(
      () => launchAuthorityConfig({
        ATUM_LAUNCH_AUTHORITY_DATABASE_URL: completeEnvironment.ATUM_LAUNCH_AUTHORITY_DATABASE_URL,
      }),
      /ATUM_LAUNCH_SIGNING_KEY_ID_required/,
    );
    assert.throws(
      () => launchAuthorityConfig({
        ATUM_LAUNCH_AUTHORITY_DATABASE_URL: completeEnvironment.ATUM_LAUNCH_AUTHORITY_DATABASE_URL,
        ATUM_LAUNCH_SIGNING_KEY_ID: completeEnvironment.ATUM_LAUNCH_SIGNING_KEY_ID,
      }),
      /ATUM_LAUNCH_SIGNING_PRIVATE_KEY_required/,
    );
  });

  it("rejects malformed database URLs without retaining the credential", () => {
    const secret = "do-not-log-this";
    assert.throws(
      () => launchAuthorityConfig({
        ...completeEnvironment,
        ATUM_LAUNCH_AUTHORITY_DATABASE_URL: `postgresql://launch:${secret}@example.invalid:54x32/postgres`,
      }),
      (error: unknown) => error instanceof Error
        && error.message === "invalid_launch_database_url"
        && !JSON.stringify(error).includes(secret),
    );
  });

  it("rejects polling intervals outside the operational envelope", () => {
    for (const value of ["49", "60001", "1.5", "not-a-number"]) {
      assert.throws(
        () => launchAuthorityConfig({ ...completeEnvironment, ATUM_LAUNCH_AUTHORITY_POLL_MS: value }),
        /ATUM_LAUNCH_AUTHORITY_POLL_MS_invalid/,
      );
    }
    assert.equal(launchAuthorityConfig({ ...completeEnvironment, ATUM_LAUNCH_AUTHORITY_POLL_MS: "1000" }).pollMilliseconds, 1000);
    assert.equal(launchAuthorityConfig({ ...completeEnvironment, ATUM_LAUNCH_AUTHORITY_POLL_MS: "60000" }).pollMilliseconds, 60_000);
  });
});
