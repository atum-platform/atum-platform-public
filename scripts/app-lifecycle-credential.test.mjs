import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, statSync } from "node:fs";
import { resolve } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import {
  buildLifecycleCredentialCreateSql,
  buildLifecycleCredentialRevokeSql,
  buildLifecycleSsmParameterName,
  createAwsCliSsmClient,
  createLifecycleCredential,
  revokeLifecycleCredential,
  runLifecycleCredentialCli,
  sha256Hex,
} from "./app-lifecycle-credential.mjs";
import { sanitizeSecretText } from "./app-promote.mjs";

const REPO_ROOT = resolve(fileURLToPath(new URL("..", import.meta.url)));
const DB_URL = "postgresql://operator_alice:supersecret@127.0.0.1:55322/postgres";
const FIXED_UUID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
const FIXED_BYTES = Buffer.alloc(32, 0x42);

test("buildLifecycleSsmParameterName strictly validates environment and credential ID", () => {
  assert.equal(
    buildLifecycleSsmParameterName("prod", FIXED_UUID.toUpperCase()),
    `/atum/prod/app-lifecycle/${FIXED_UUID}`,
  );
  assert.throws(() => buildLifecycleSsmParameterName("../prod", FIXED_UUID), /invalid_ssm_environment/);
  assert.throws(() => buildLifecycleSsmParameterName("prod/sub", FIXED_UUID), /invalid_ssm_environment/);
  assert.throws(() => buildLifecycleSsmParameterName("prod", "not-a-uuid"), /invalid_credential_id/);
});

test("createAwsCliSsmClient writes SecureString via mode-0600 file (never argv), cleans up temp dir, and redacts errors", async () => {
  const secretValue = FIXED_BYTES.toString("base64url");
  const paramName = `/atum/prod/app-lifecycle/${FIXED_UUID}`;
  let capturedFilePath = null;
  let capturedPayload = null;
  let capturedFileMode = null;

  const ssm = createAwsCliSsmClient({
    region: "ap-southeast-1",
    sanitizeSecretText,
    execFileSyncImpl: (cmd, args) => {
      assert.equal(cmd, "aws");
      // Secret MUST NEVER appear in argv.
      assert.equal(args.join(" ").includes(secretValue), false);
      const cliInputArg = args.find((a) => a.startsWith("file://"));
      assert.ok(cliInputArg);
      capturedFilePath = cliInputArg.slice("file://".length);
      capturedFileMode = statSync(capturedFilePath).mode & 0o777;
      capturedPayload = JSON.parse(readFileSync(capturedFilePath, "utf8"));
      return "{}";
    },
  });

  await ssm.putParameter({
    name: paramName,
    value: secretValue,
    kmsKeyId: "alias/aws/ssm",
  });

  assert.equal(capturedFileMode, 0o600);
  assert.deepEqual(capturedPayload, {
    Name: paramName,
    Value: secretValue,
    Type: "SecureString",
    Overwrite: false,
    KeyId: "alias/aws/ssm",
  });
  // Temp file & directory must be cleaned up after execution.
  assert.equal(existsSync(capturedFilePath), false);

  // Errors must redact the secret value.
  const failingSsm = createAwsCliSsmClient({
    region: "ap-southeast-1",
    sanitizeSecretText,
    execFileSyncImpl: () => {
      const err = new Error(`put failed for ${secretValue}`);
      err.stderr = `ValidationException: value=${secretValue}`;
      throw err;
    },
  });
  await assert.rejects(
    () => failingSsm.putParameter({ name: paramName, value: secretValue }),
    (error) => {
      assert.match(error.message, /ssm_put_parameter_failed/);
      assert.equal(error.message.includes(secretValue), false);
      return true;
    },
  );
});

test("createLifecycleCredential writes SSM SecureString, inserts DB hash row, and prints bearer once", async () => {
  const ssmStore = new Map();
  const psqlCalls = [];

  const result = await createLifecycleCredential({
    slug: "acme",
    dbUrl: DB_URL,
    environment: "nonprod",
    region: "ap-southeast-1",
    operatorLabel: "alice@atum",
    randomBytesImpl: () => FIXED_BYTES,
    randomUuidImpl: () => FIXED_UUID,
    sanitizeSecretText,
    ssmClient: {
      putParameter: async ({ name, value }) => {
        ssmStore.set(name, value);
      },
      deleteParameter: async ({ name }) => {
        ssmStore.delete(name);
        return { deleted: true, alreadyAbsent: false };
      },
    },
    runPsqlImpl: (call) => {
      psqlCalls.push(call);
      return JSON.stringify({
        credential_id: FIXED_UUID,
        app_id: "00000000-0000-4000-8000-000000000010",
        app_slug: "acme",
        direction: "platform_to_app",
        scopes: ["lifecycle.deliver"],
        secret_hash: sha256Hex(FIXED_BYTES.toString("base64url")),
        not_before: "2026-12-14T10:00:00Z",
        expires_at: null,
        created_at: "2026-12-14T10:00:00Z",
        authenticated_actor: "operator_alice",
        operator_label: "alice@atum",
      });
    },
  });

  const expectedBearer = FIXED_BYTES.toString("base64url");
  assert.equal(expectedBearer.length, 43);
  assert.equal(result.bearer, expectedBearer);
  assert.equal(result.credential_id, FIXED_UUID);
  assert.equal(result.direction, "platform_to_app");
  assert.deepEqual(result.scopes, ["lifecycle.deliver"]);
  assert.equal(result.secret_hash, sha256Hex(expectedBearer));
  assert.equal(result.ssm_parameter_name, `/atum/nonprod/app-lifecycle/${FIXED_UUID}`);
  assert.equal(result.authenticated_actor, "operator_alice");
  assert.equal(result.operator_label, "alice@atum");
  assert.equal(ssmStore.get(`/atum/nonprod/app-lifecycle/${FIXED_UUID}`), expectedBearer);

  // DB call receives only the SHA-256 hash, NEVER the raw bearer.
  assert.equal(psqlCalls.length, 1);
  assert.equal(psqlCalls[0].args.join(" ").includes(expectedBearer), false);
  assert.equal(psqlCalls[0].args.includes(`secret_hash=${sha256Hex(expectedBearer)}`), true);
  assert.match(psqlCalls[0].input, /session_user/);
  assert.match(psqlCalls[0].input, /FOR UPDATE/);
});

test("createLifecycleCredential rolls back SSM parameter and scrubs bearer when DB insert fails", async () => {
  const ssmStore = new Map();
  const deleted = [];
  const expectedBearer = FIXED_BYTES.toString("base64url");

  await assert.rejects(
    () => createLifecycleCredential({
      slug: "missing-app",
      dbUrl: DB_URL,
      environment: "prod",
      region: "ap-southeast-1",
      randomBytesImpl: () => FIXED_BYTES,
      randomUuidImpl: () => FIXED_UUID,
      sanitizeSecretText,
      ssmClient: {
        putParameter: async ({ name, value }) => {
          ssmStore.set(name, value);
        },
        deleteParameter: async ({ name }) => {
          deleted.push(name);
          ssmStore.delete(name);
          return { deleted: true, alreadyAbsent: false };
        },
      },
      runPsqlImpl: () => {
        throw new Error(`refused:app_missing: app slug missing-app not found (leaked=${expectedBearer})`);
      },
    }),
    (error) => {
      assert.match(error.message, /ssm parameter rolled back/);
      assert.match(error.message, /refused:app_missing/);
      assert.equal(error.message.includes(expectedBearer), false);
      return true;
    },
  );

  assert.deepEqual(deleted, [`/atum/prod/app-lifecycle/${FIXED_UUID}`]);
  assert.equal(ssmStore.size, 0);
});

test("revokeLifecycleCredential refuses with refused:credential_still_required and all 3 counts without touching SSM", async () => {
  const ssmDeleted = [];

  await assert.rejects(
    () => revokeLifecycleCredential({
      credentialId: FIXED_UUID,
      dbUrl: DB_URL,
      environment: "prod",
      region: "ap-southeast-1",
      sanitizeSecretText,
      ssmClient: {
        deleteParameter: async ({ name }) => {
          ssmDeleted.push(name);
          return { deleted: true, alreadyAbsent: false };
        },
      },
      runPsqlImpl: () => {
        throw new Error(
          `ERROR:  refused:credential_still_required: credential ${FIXED_UUID} still required (active_or_provisional_links=2, undelivered_or_requeueable_envelopes=1, rollback_targets=1)`,
        );
      },
    }),
    (error) => {
      assert.match(error.message, /refused:credential_still_required/);
      assert.match(error.message, /active_or_provisional_links=2/);
      assert.match(error.message, /undelivered_or_requeueable_envelopes=1/);
      assert.match(error.message, /rollback_targets=1/);
      return true;
    },
  );

  assert.deepEqual(ssmDeleted, []);
});

test("revokeLifecycleCredential revokes DB row and deletes SSM parameter only when all three counts are 0", async () => {
  const ssmStore = new Map([[`/atum/prod/app-lifecycle/${FIXED_UUID}`, "old-bearer"]]);

  const result = await revokeLifecycleCredential({
    credentialId: FIXED_UUID,
    dbUrl: DB_URL,
    environment: "prod",
    region: "ap-southeast-1",
    operatorLabel: "alice@atum",
    sanitizeSecretText,
    ssmClient: {
      deleteParameter: async ({ name }) => {
        const existed = ssmStore.delete(name);
        return { deleted: existed, alreadyAbsent: !existed };
      },
    },
    runPsqlImpl: () => JSON.stringify({
      status: "revoked",
      credential_id: FIXED_UUID,
      app_id: "00000000-0000-4000-8000-000000000010",
      app_slug: "acme",
      revoked_at: "2026-12-14T11:00:00Z",
      already_revoked: false,
      retention_counts: {
        active_or_provisional_links: 0,
        undelivered_or_requeueable_envelopes: 0,
        rollback_targets: 0,
      },
      authenticated_actor: "operator_alice",
      operator_label: "alice@atum",
    }),
  });

  assert.equal(result.status, "revoked");
  assert.deepEqual(result.retention_counts, {
    active_or_provisional_links: 0,
    undelivered_or_requeueable_envelopes: 0,
    rollback_targets: 0,
  });
  assert.equal(result.ssm_deleted, true);
  assert.equal(result.authenticated_actor, "operator_alice");
  assert.equal(ssmStore.size, 0);

  // Idempotent retry when already revoked and SSM parameter already absent succeeds cleanly.
  const retry = await revokeLifecycleCredential({
    credentialId: FIXED_UUID,
    dbUrl: DB_URL,
    environment: "prod",
    region: "ap-southeast-1",
    sanitizeSecretText,
    ssmClient: {
      deleteParameter: async ({ name }) => {
        const existed = ssmStore.delete(name);
        return { deleted: existed, alreadyAbsent: !existed };
      },
    },
    runPsqlImpl: () => JSON.stringify({
      status: "revoked",
      credential_id: FIXED_UUID,
      app_id: "00000000-0000-4000-8000-000000000010",
      app_slug: "acme",
      revoked_at: "2026-12-14T11:00:00Z",
      already_revoked: true,
      retention_counts: {
        active_or_provisional_links: 0,
        undelivered_or_requeueable_envelopes: 0,
        rollback_targets: 0,
      },
      authenticated_actor: "operator_alice",
      operator_label: null,
    }),
  });
  assert.equal(retry.already_revoked, true);
  assert.equal(retry.ssm_already_absent, true);
});

test("SQL templates lock atum.apps FOR UPDATE, enforce all three retention counts, and capture session_user", () => {
  const createSql = buildLifecycleCredentialCreateSql();
  assert.match(createSql, /SELECT \* INTO v_app FROM atum\.apps WHERE slug = v_slug FOR UPDATE;/);
  assert.match(createSql, /'platform_to_app'/);
  assert.match(createSql, /ARRAY\['lifecycle\.deliver'\]::text\[\]/);
  assert.match(createSql, /SET LOCAL app_lifecycle\.slug = :'slug';/);
  assert.match(createSql, /v_actor text := session_user;/);

  const revokeSql = buildLifecycleCredentialRevokeSql();
  assert.match(revokeSql, /SELECT \* INTO v_app FROM atum\.apps WHERE id = v_cred\.app_id FOR UPDATE;/);
  assert.match(revokeSql, /SELECT \* INTO v_cred FROM atum\.app_service_credentials WHERE id = v_cred_id FOR UPDATE;/);
  assert.match(revokeSql, /l\.authority_state IN \('active', 'provisional'\)/);
  assert.match(revokeSql, /o\.delivered_at IS NULL[\s\S]*o\.dead_lettered_at IS NULL[\s\S]*o\.last_error_code = 'payload_schema_invalid'/);
  assert.match(revokeSql, /v\.id = v_app\.active_version_id[\s\S]*v\.status IN \('draft', 'approved'\)/);
  assert.match(revokeSql, /refused:credential_still_required/);
  assert.match(revokeSql, /SET LOCAL app_lifecycle\.credential_id = :'credential_id';/);
  assert.match(revokeSql, /SET revoked_at = now\(\)/);
  assert.match(revokeSql, /v_actor text := session_user;/);
});

test("runLifecycleCredentialCli dispatches create/revoke and app-promote --help documents lifecycle-credential", async () => {
  const outputs = [];
  const ssmStore = new Map();

  await runLifecycleCredentialCli({
    positionals: ["create", "acme"],
    flags: { "db-url": DB_URL, env: "nonprod", json: true },
    runPsqlImpl: ({ args }) => {
      const idArg = args.find((a) => a.startsWith("credential_id="));
      const hashArg = args.find((a) => a.startsWith("secret_hash="));
      return JSON.stringify({
        credential_id: idArg.slice("credential_id=".length),
        app_id: "00000000-0000-4000-8000-000000000010",
        app_slug: "acme",
        direction: "platform_to_app",
        scopes: ["lifecycle.deliver"],
        secret_hash: hashArg.slice("secret_hash=".length),
        authenticated_actor: "operator_alice",
        operator_label: null,
      });
    },
    ssmClient: {
      putParameter: async ({ name, value }) => { ssmStore.set(name, value); },
      deleteParameter: async ({ name }) => ({ deleted: ssmStore.delete(name), alreadyAbsent: false }),
    },
    sanitizeSecretText,
    stdout: (line) => outputs.push(line),
  });

  const created = JSON.parse(outputs[0]);
  assert.equal(created.app_slug, "acme");
  assert.equal(created.bearer.length, 43);
  assert.equal(ssmStore.get(created.ssm_parameter_name), created.bearer);

  const helpOut = execFileSync(
    process.execPath,
    ["--conditions=react-server", "--experimental-strip-types", resolve(REPO_ROOT, "scripts/app-promote.mjs"), "--help"],
    { encoding: "utf8" },
  );
  assert.match(helpOut, /lifecycle-credential create <slug>/);
  assert.match(helpOut, /lifecycle-credential revoke <credential-id>/);
});

test("ambiguous create acknowledgement preserves the sole parameter and identifies the row for recovery", async () => {
  for (const runPsqlImpl of [
    () => { throw Object.assign(new Error("connection lost"), { psqlStatus: 2 }); },
    () => "unexpected output",
    () => "{}",
  ]) {
    let deletes = 0;
    await assert.rejects(createLifecycleCredential({
      slug: "acme", dbUrl: DB_URL, randomUuidImpl: () => FIXED_UUID, runPsqlImpl,
      ssmClient: { async putParameter() {}, async deleteParameter() { deletes++; } },
    }), new RegExp(`create_unconfirmed:.*${FIXED_UUID}`));
    assert.equal(deletes, 0);
  }
});

test("revocation requires the matching SQL receipt and reports a retryable partial SSM failure", async () => {
  let deletes = 0;
  const revoke = (result) => revokeLifecycleCredential({
    credentialId: FIXED_UUID, dbUrl: DB_URL, environment: "nonprod",
    runPsqlImpl: () => JSON.stringify(result),
    ssmClient: { async deleteParameter() { deletes++; throw new Error("unavailable"); } },
  });
  await assert.rejects(revoke({}), /revoke_unconfirmed/);
  assert.equal(deletes, 0);
  await assert.rejects(revoke({
    status: "revoked", credential_id: FIXED_UUID, revoked_at: "2026-12-14T11:00:00Z",
    retention_counts: { active_or_provisional_links: 0, undelivered_or_requeueable_envelopes: 0, rollback_targets: 0 },
  }), new RegExp(`revoked_ssm_delete_failed: retry revoke ${FIXED_UUID} --env nonprod`));
  assert.equal(deletes, 1);
});

test("unsupported dry-run and missing flag values cannot start a real operation", async () => {
  for (const flags of [{ "dry-run": true }, { env: true }, { region: "" }]) {
    await assert.rejects(runLifecycleCredentialCli({
      positionals: ["revoke", FIXED_UUID], flags, env: { DATABASE_URL: DB_URL },
      runPsqlImpl: () => assert.fail("unexpected database call"),
    }), /invalid_lifecycle_credential_arguments/);
  }
});
