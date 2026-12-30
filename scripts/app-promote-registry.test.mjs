// Unit tests for `app-promote` against the registry (Plug-and-Play Wave B, B5).
//
//   node --conditions=react-server --experimental-strip-types --test scripts/app-promote-registry.test.mjs
//
// No database: registry reads are answered by a stub in place of psql. The PostgreSQL 17
// proof of the same paths is scripts/test-app-promote-native.sh.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash, createPrivateKey, randomUUID } from "node:crypto";
import { chmodSync, existsSync, mkdtempSync, readFileSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test, { after } from "node:test";
import { fileURLToPath } from "node:url";

import { AppRegistrationSchema, appRegistrationDigest } from "../apps/shell/src/lib/app-registration.ts";
import {
  APPROVAL_SIDECAR_PROFILE,
  REGISTRY_EVIDENCE_RE,
  REGISTRY_SUBCOMMANDS,
  assertRegistryEvidenceReference,
  auditSigningKeys,
  buildApprovalStatement,
  buildSidecar,
  canonicalRegistrationDocument,
  claimOperation,
  declarationsDigest,
  generateSigningKey,
  loadSigningKey,
  markOperationCommitted,
  planReceiptState,
  planSuccessorTuple,
  prepareRegistryOperation,
  publicKeyText,
  readOperationJournal,
  readSidecar,
  readinessIssues,
  readinessUrlFor,
  registryExecutionVariables,
  registryQuery,
  requireRegistryReadiness,
  resolveRegistryExecution,
  signApprovalStatement,
  signPlanApproval,
  verifyApprovalLocally,
} from "./app-promote-registry.mjs";

const REPO_ROOT = resolve(fileURLToPath(new URL("..", import.meta.url)));
const sha256 = (value) => createHash("sha256").update(value).digest("hex");
const vectors = JSON.parse(readFileSync(
  resolve(REPO_ROOT, "apps/shell/src/lib/__fixtures__/app-registry-statement/vectors.json"),
  "utf8",
));

const scratch = mkdtempSync(join(tmpdir(), "atum-app-promote-registry-"));
after(() => {
  execFileSync("python3", ["-c", "import shutil, sys; shutil.rmtree(sys.argv[1], ignore_errors=True)", scratch]);
});

function privateKeyFromSeed(seedHex) {
  return createPrivateKey({
    key: Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), Buffer.from(seedHex, "hex")]),
    format: "der",
    type: "pkcs8",
  });
}

function writeKeyFile(name, key, mode = 0o600) {
  const path = join(scratch, name);
  writeFileSync(path, key.export({ type: "pkcs8", format: "pem" }), { mode });
  chmodSync(path, mode);
  return path;
}

const keyA = privateKeyFromSeed(vectors.signing.keys.a.seed_hex);
const keyB = privateKeyFromSeed(vectors.signing.keys.b.seed_hex);
const vectorTrust = JSON.parse(vectors.trust.text);

/** A stub psql: answers each registry call from `answers`, in order, and records every script. */
function stubPsql(answers) {
  const scripts = [];
  const impl = (_bin, _args, options) => {
    scripts.push(options.input);
    if (answers.length === 0) throw new Error("unexpected registry call");
    const answer = answers.shift();
    if (answer instanceof Error) throw Object.assign(answer, { stderr: answer.message, status: 3 });
    return `__ATUM_REGISTRY__=${JSON.stringify(answer)}\n`;
  };
  return { impl, scripts };
}
const neverPsql = () => {
  throw new Error("a registry call was made where none is allowed");
};
const DB_URL = "postgresql://postgres@127.0.0.1:5/postgres";

const DECLARATIONS = vectors.declarations[0].input;
const APP_ID = "0b000000-0000-4000-8000-000000000001";
const VERSION_ID = "0c000000-0000-4000-8000-000000000009";

function fakePlan() {
  return {
    profile: "atum.app-promotion-plan/1",
    kind: "successor",
    app: { id: APP_ID, slug: "vectorapp" },
    outgoing: { version_id: "0c000000-0000-4000-8000-000000000001", manifest_digest: "1".repeat(64) },
    successor: {
      version_id: VERSION_ID,
      manifest_digest: "2".repeat(64),
      label: "v2",
      provider_build: { changed: true, config_digest: "3".repeat(64), evidence_digest: "4".repeat(64), evidence_record: `registry-evidence:${"4".repeat(64)}` },
    },
    expected: {
      ...DECLARATIONS,
      app_version_id: VERSION_ID,
      launch: { state: "enabled", ...DECLARATIONS.launch },
      version: {
        id: VERSION_ID,
        runtime_kind: "remote",
        runtime_base_url: "https://vectorapp.example/atum",
        protocol_version: 0,
        manifest_digest: "2".repeat(64),
        config_digest: "3".repeat(64),
        conformance_evidence_digest: "4".repeat(64),
      },
    },
    sql_body_sha256: "5".repeat(64),
  };
}

function writePlanAndRehearsal(name = "vectorapp") {
  // Each fixture is its own plan: a distinct label gives distinct bytes and a distinct hash.
  const plan = fakePlan();
  plan.successor.label = `v2-${randomUUID()}`;
  const planPath = join(scratch, `${name}-${randomUUID()}.plan.json`);
  const planText = `${JSON.stringify(plan, null, 2)}\n`;
  writeFileSync(planPath, planText);
  const rehearsalPath = planPath.replace(/\.plan\.json$/u, ".rehearsal.json");
  writeFileSync(rehearsalPath, JSON.stringify({
    plan_sha256: sha256(planText),
    transition: "promote_insert",
    production_result: { registry: { signed: false, declarations: { ...DECLARATIONS, app_version_id: VERSION_ID } } },
    registry: { next_generation: 2, successor_approval_id: null },
  }));
  return { plan, planPath, planText, rehearsalPath, planSha256: sha256(planText) };
}

function signFixture(fixture, { keyFile, keyId = "reg-vector-a", ...rest } = {}) {
  return signPlanApproval({
    planPath: fixture.planPath,
    rehearsalPath: fixture.rehearsalPath,
    keyFile: keyFile ?? writeKeyFile(`${randomUUID()}.pem`, keyA),
    keyId,
    signer: "vector-signer",
    environment: vectorTrust.environment,
    project: vectorTrust.project,
    ...rest,
  });
}

test("B0 vectors: the tool signs and verifies exactly what the Shell verifies", () => {
  for (const vector of vectors.cases) {
    const input = {
      statement: vector.statement,
      signature: vector.signature,
      trust: vector.trust ? JSON.parse(vector.trust.text ?? JSON.stringify(vector.trust)) : vectorTrust,
      expected: vector.expected,
      ...(vector.row === null ? {} : { row: vector.row }),
    };
    if (vector.expect.ok) {
      assert.equal(verifyApprovalLocally(input).ok, true, vector.name);
      // Ed25519 is deterministic: the tool's signature over the statement is the vector's.
      const key = vector.signing.key === "a" ? keyA : keyB;
      assert.equal(signApprovalStatement(vector.statement, key), vector.signature, vector.name);
    } else {
      assert.throws(
        () => verifyApprovalLocally(input),
        new RegExp(`^Error: approval_refused:${vector.expect.reason}:${vector.expect.detail}$`, "u"),
        vector.name,
      );
    }
  }
  for (const vector of vectors.declarations) {
    assert.equal(declarationsDigest(vector.input), vector.digest, vector.name);
  }
  assert.equal(publicKeyText(keyA), vectors.signing.keys.a.public_key);
});

test("the stored document is the public projection: agentSources removed, digest equal to appRegistrationDigest", () => {
  const registrations = JSON.parse(readFileSync(resolve(REPO_ROOT, "apps/shell/src/lib/app-registrations.json"), "utf8"));
  assert.ok(registrations.length > 0);
  for (const raw of registrations) {
    const { document, digest } = canonicalRegistrationDocument(raw);
    assert.equal(digest, appRegistrationDigest(AppRegistrationSchema.parse(raw)));
    assert.equal(sha256(document), digest);
    assert.equal(Object.hasOwn(JSON.parse(document), "agentSources"), false);
  }
});

test("sign: the unsigned plan's bytes and SHA-256 are identical before and after, and the sidecar carries the signature", () => {
  const fixture = writePlanAndRehearsal();
  const before = readFileSync(fixture.planPath);
  const beforeStat = statSync(fixture.planPath);
  const signed = signFixture(fixture, { reviewer: "second-person" });
  const afterBytes = readFileSync(fixture.planPath);
  assert.equal(afterBytes.equals(before), true, "plan bytes changed");
  assert.equal(sha256(afterBytes), fixture.planSha256);
  assert.equal(statSync(fixture.planPath).mtimeMs, beforeStat.mtimeMs, "plan file was rewritten");
  assert.equal(JSON.stringify(JSON.parse(afterBytes)).includes("signature"), false);

  assert.equal(signed.sidecarPath, fixture.planPath.replace(/\.plan\.json$/u, ".approval.json"));
  const sidecar = readSidecar(signed.sidecarPath);
  assert.equal(sidecar.profile, APPROVAL_SIDECAR_PROFILE);
  assert.equal(sidecar.plan_sha256, fixture.planSha256);
  const statement = JSON.parse(sidecar.statement);
  assert.equal(statement.origin, "operator");
  assert.equal(statement.review_digest, fixture.planSha256);
  assert.equal(statement.generation, 2);
  assert.equal(statement.supersedes, null);
  assert.equal(statement.app_version_id, VERSION_ID);
  assert.equal(statement.declarations_digest, declarationsDigest({ ...DECLARATIONS, app_version_id: VERSION_ID }));
  assert.equal(
    verifyApprovalLocally({
      statement: sidecar.statement,
      signature: sidecar.signature,
      trust: vectorTrust,
      expected: planSuccessorTuple(fixture.plan, statement.declarations_digest),
    }).ok,
    true,
  );
});

test("sign refuses: no unsigned rehearsal of this plan, a rehearsal of other bytes, signer equal to reviewer, a readable key", () => {
  const fixture = writePlanAndRehearsal();
  assert.throws(() => signFixture(fixture, { reviewer: "vector-signer" }), /refused:signer_is_reviewer/u);

  const other = writePlanAndRehearsal();
  assert.throws(
    () => signFixture({ ...fixture, rehearsalPath: other.rehearsalPath }),
    /sign_rehearsal_required/u,
  );
  writeFileSync(fixture.rehearsalPath, JSON.stringify({
    plan_sha256: fixture.planSha256,
    transition: "rollback_repin",
    production_result: { registry: { declarations: { ...DECLARATIONS, app_version_id: VERSION_ID } } },
  }));
  assert.throws(() => signFixture(fixture), /sign_rehearsal_required/u);

  const loose = writePlanAndRehearsal();
  assert.throws(
    () => signFixture(loose, { keyFile: writeKeyFile("group-readable.pem", keyA, 0o640) }),
    /signing_key_permissions/u,
  );
  assert.throws(
    () => signFixture(loose, { outPath: loose.planPath }),
    /refused:sidecar_is_plan/u,
  );
  assert.equal(readFileSync(loose.planPath, "utf8"), loose.planText);
});

test("sign rejects aliased outputs and declarations that disagree with the plan", () => {
  const fixture = writePlanAndRehearsal();
  const alias = join(scratch, randomUUID());
  symlinkSync(scratch, alias, "dir");
  assert.throws(() => signFixture(fixture, { outPath: fixture.planPath.replace(scratch, alias) }), /sidecar_is_plan/u);
  assert.equal(readFileSync(fixture.planPath, "utf8"), fixture.planText);
  const keyFile = writeKeyFile(`${randomUUID()}.pem`, keyA);
  assert.throws(() => signFixture(fixture, { keyFile, outPath: keyFile }), /sidecar_is_key/u);
  const rehearsal = JSON.parse(readFileSync(fixture.rehearsalPath));
  rehearsal.production_result.registry.declarations.panel = null;
  writeFileSync(fixture.rehearsalPath, JSON.stringify(rehearsal));
  assert.throws(() => signFixture(fixture), /tuple_mismatch:declarations_digest/u);
});

test("keys audit groups even key ids that name Object prototype properties", () => {
  const stub = stubPsql([[{
    app: { slug: "vectorapp", id: APP_ID }, version: { id: VERSION_ID },
    live: true, approval: { key_id: "constructor", generation: 1 },
  }]]);
  const result = auditSigningKeys({ dbUrl: DB_URL, retiring: "constructor", execFileSyncImpl: stub.impl });
  assert.equal(result.removable, false);
  assert.equal(result.by_key.constructor[0].app_version_id, VERSION_ID);
});

test("keys generate: mode 0600, never inside the repository, never overwriting, and no private key in the result or on stdout", () => {
  const out = join(scratch, "generated.key.pem");
  const key = generateSigningKey({ keyId: "reg-2026-12", outPath: out });
  assert.deepEqual(Object.keys(key).sort(), ["key_id", "public_key", "state"]);
  assert.equal(statSync(out).mode & 0o777, 0o600);
  assert.equal(publicKeyText(loadSigningKey(out)), key.public_key);
  assert.match(key.public_key, /^[A-Za-z0-9_-]{43}$/u);
  assert.throws(() => generateSigningKey({ keyId: "reg-2026-12", outPath: out }), /refused:keys_output_exists/u);
  assert.throws(
    () => generateSigningKey({ keyId: "reg-2026-12", outPath: resolve(REPO_ROOT, "docs/should-never-exist.pem") }),
    /refused:keys_output_in_repository/u,
  );
  assert.throws(() => generateSigningKey({ keyId: "reg 2026", outPath: join(scratch, "x.pem") }), /--key-id/u);

  const cliOut = join(scratch, "cli.key.pem");
  const stdout = execFileSync(process.execPath, [
    "--conditions=react-server", "--experimental-strip-types", resolve(REPO_ROOT, "scripts/app-promote.mjs"),
    "keys", "generate", "--key-id", "reg-cli", "--out", cliOut,
  ], { encoding: "utf8", cwd: REPO_ROOT });
  const printed = JSON.parse(stdout);
  assert.equal(printed.ok, true);
  assert.deepEqual(Object.keys(printed.key).sort(), ["key_id", "public_key", "state"]);
  assert.equal(/PRIVATE KEY/u.test(stdout), false);
  const privatePem = readFileSync(cliOut, "utf8");
  assert.match(privatePem, /BEGIN PRIVATE KEY/u);
  assert.equal(stdout.includes(privatePem.split("\n")[1]), false, "private key material reached stdout");
  assert.equal(statSync(cliOut).mode & 0o777, 0o600);
});

test("an insert verifies the sidecar before any database call: plan hash, signature, key state, review digest", () => {
  const fixture = writePlanAndRehearsal();
  const signed = signFixture(fixture);
  const args = {
    dbUrl: DB_URL,
    plan: fixture.plan,
    planSha256: fixture.planSha256,
    transition: "promote_insert",
    operationId: randomUUID(),
    sidecar: readSidecar(signed.sidecarPath),
    trust: vectorTrust,
    execFileSyncImpl: neverPsql,
  };
  const material = resolveRegistryExecution(args);
  assert.equal(material.material, "bind");
  assert.equal(material.keyId, "reg-vector-a");
  assert.equal(material.statement, args.sidecar.statement);

  // The sidecar signs other plan bytes.
  assert.throws(
    () => resolveRegistryExecution({ ...args, planSha256: "9".repeat(64) }),
    /approval_plan_mismatch/u,
  );
  // No sidecar at all.
  assert.throws(() => resolveRegistryExecution({ ...args, sidecar: null }), /approval_required/u);
  // A flipped signature.
  const flipped = `${args.sidecar.signature.slice(0, 10)}${args.sidecar.signature[10] === "A" ? "B" : "A"}${args.sidecar.signature.slice(11)}`;
  assert.throws(
    () => resolveRegistryExecution({ ...args, sidecar: { ...args.sidecar, signature: flipped } }),
    /approval_refused:registry_signature_invalid:signature_mismatch/u,
  );
  // A key this deployment does not trust, and a key that may only verify.
  assert.throws(
    () => resolveRegistryExecution({ ...args, trust: { ...vectorTrust, keys: vectorTrust.keys.filter((key) => key.key_id !== "reg-vector-a") } }),
    /approval_refused:registry_key_unknown:key_unknown/u,
  );
  assert.throws(
    () => resolveRegistryExecution({
      ...args,
      trust: { ...vectorTrust, keys: vectorTrust.keys.map((key) => ({ ...key, state: "verify_only" })) },
    }),
    /key_verify_only/u,
  );
  // The plan changed under the same signature: a tuple field no longer matches.
  assert.throws(
    () => resolveRegistryExecution({
      ...args,
      plan: { ...fixture.plan, expected: { ...fixture.plan.expected, version: { ...fixture.plan.expected.version, runtime_base_url: "https://elsewhere.example/atum" } } },
    }),
    /approval_refused:registry_statement_mismatch:tuple_mismatch:runtime_base_url/u,
  );
  // The declarations the unsigned rehearsal reported are not the ones the statement approves.
  assert.throws(
    () => resolveRegistryExecution({ ...args, plan: { ...fixture.plan, expected: { ...fixture.plan.expected, panel: null } } }),
    /tuple_mismatch:declarations_digest/u,
  );
  assert.throws(
    () => resolveRegistryExecution({ ...args, expectedDeclarationsDigest: "8".repeat(64) }),
    /tuple_mismatch:declarations_digest/u,
  );
  // Another environment's trust configuration.
  assert.throws(
    () => resolveRegistryExecution({ ...args, trust: { ...vectorTrust, environment: "atum-nonprod" } }),
    /environment_mismatch/u,
  );
  // Retry and no-op transitions resolve nothing and read nothing.
  for (const transition of ["already_promoted", "already_rolled_back", "already_first_activated", "already_first_rolled_back", "not_applied"]) {
    assert.equal(resolveRegistryExecution({ ...args, transition, sidecar: null, trust: null }), null);
  }
  assert.deepEqual(
    resolveRegistryExecution({ ...args, transition: "first_rollback", sidecar: null, trust: null }).material,
    "operation",
  );
});

test("reactivation and rollback require the stored current generation, verified locally against the trust configuration", () => {
  const fixture = writePlanAndRehearsal();
  const sidecar = readSidecar(signFixture(fixture).sidecarPath);
  const statement = JSON.parse(sidecar.statement);
  const read = (approval) => ({
    app: { id: APP_ID, slug: "vectorapp", status: "active", active_version_id: null },
    version: {
      id: VERSION_ID, manifest_digest: "2".repeat(64), runtime_kind: "remote",
      runtime_base_url: "https://vectorapp.example/atum", protocol_version: 0,
      config_digest: "3".repeat(64), conformance_evidence_digest: "4".repeat(64),
    },
    declarations: { ...DECLARATIONS, app_version_id: VERSION_ID },
    approval,
  });
  const stored = {
    approval_id: statement.approval_id, app_id: APP_ID, app_version_id: VERSION_ID, generation: 2,
    supersedes: null, manifest_digest: "2".repeat(64), key_id: "reg-vector-a", signer: "vector-signer",
    statement: sidecar.statement, statement_sha256: sidecar.statement_sha256, signature: sidecar.signature,
    withdrawal: null,
  };
  const args = {
    dbUrl: DB_URL, plan: fixture.plan, planSha256: fixture.planSha256, transition: "promote_repin",
    operationId: randomUUID(), sidecar, trust: vectorTrust,
  };

  const ok = stubPsql([read(stored)]);
  const material = resolveRegistryExecution({ ...args, execFileSyncImpl: ok.impl });
  assert.equal(material.material, "sidecar_current");
  assert.equal(material.currentSha256, sidecar.statement_sha256);
  assert.equal(material.statement, undefined, "a reactivation binds nothing");
  assert.match(ok.scripts[0], /BEGIN READ ONLY;/u);

  // The key that signed the stored generation has been retired.
  assert.throws(
    () => resolveRegistryExecution({
      ...args,
      trust: { ...vectorTrust, keys: vectorTrust.keys.filter((key) => key.key_id !== "reg-vector-a") },
      execFileSyncImpl: stubPsql([read(stored)]).impl,
    }),
    /approval_refused:registry_key_unknown:key_unknown/u,
  );
  // The version was re-signed: the old sidecar is no longer its current generation.
  assert.throws(
    () => resolveRegistryExecution({
      ...args,
      sidecar: { ...sidecar, statement_sha256: "7".repeat(64) },
      execFileSyncImpl: stubPsql([read(stored)]).impl,
    }),
    /refused:approval_not_current/u,
  );
  assert.throws(
    () => resolveRegistryExecution({
      ...args,
      execFileSyncImpl: stubPsql([read({ ...stored, withdrawal: { reason: "incident" } })]).impl,
    }),
    /refused:approval_withdrawn/u,
  );
  assert.throws(
    () => resolveRegistryExecution({ ...args, execFileSyncImpl: stubPsql([read(null)]).impl }),
    /refused:approval_missing/u,
  );
  // A stored row that no longer equals its signed statement.
  assert.throws(
    () => resolveRegistryExecution({
      ...args,
      execFileSyncImpl: stubPsql([read({ ...stored, generation: 3 })]).impl,
    }),
    /row_mismatch:generation/u,
  );
});

test("the operation journal: one id per verb, reused on retry, and --new-operation only from the verb's starting state", () => {
  const journalPath = join(scratch, `${randomUUID()}.operations.json`);
  const planSha256 = "a".repeat(64);
  const first = claimOperation({ journalPath, planSha256, verb: "apply", receiptState: "absent" });
  assert.equal(first.minted, true);
  assert.equal(statSync(journalPath).mode & 0o777, 0o600);
  const retry = claimOperation({ journalPath, planSha256, verb: "apply", receiptState: "absent" });
  assert.deepEqual([retry.operationId, retry.minted], [first.operationId, false]);
  // A rollback is its own act with its own id.
  const rollback = claimOperation({ journalPath, planSha256, verb: "rollback", receiptState: "live" });
  assert.notEqual(rollback.operationId, first.operationId);

  // Still live: a new apply operation is refused. After the rollback it is granted.
  assert.throws(
    () => claimOperation({ journalPath, planSha256, verb: "apply", newOperation: true, receiptState: "live" }),
    /new_operation_refused/u,
  );
  assert.throws(
    () => claimOperation({ journalPath, planSha256, verb: "apply", newOperation: true, receiptState: "absent" }),
    /new_operation_refused/u,
  );
  markOperationCommitted({ journalPath, planSha256, operationId: first.operationId, receiptId: randomUUID() });
  const fresh = claimOperation({ journalPath, planSha256, verb: "apply", newOperation: true, receiptState: "rolled_back" });
  assert.equal(fresh.minted, true);
  assert.notEqual(fresh.operationId, first.operationId);
  // An interrupted attempt with --new-operation keeps its fresh id.
  const again = claimOperation({ journalPath, planSha256, verb: "apply", newOperation: true, receiptState: "rolled_back" });
  assert.equal(again.operationId, fresh.operationId);
  // Without the flag, the verb's last id is the one replayed.
  assert.equal(claimOperation({ journalPath, planSha256, verb: "apply", receiptState: "rolled_back" }).operationId, fresh.operationId);

  const journal = readOperationJournal(journalPath, planSha256);
  assert.equal(journal.operations.length, 3);
  assert.equal(journal.operations[0].committed, true);
  // The journal belongs to one plan's bytes.
  assert.throws(() => readOperationJournal(journalPath, "b".repeat(64)), /operation_journal_plan_mismatch/u);
  assert.throws(
    () => claimOperation({ journalPath, planSha256, verb: "apply", explicitOperationId: "not-a-uuid" }),
    /--operation must be a uuid/u,
  );

  assert.equal(planReceiptState([], planSha256), "absent");
  assert.equal(planReceiptState([
    { kind: "receipt", plan_sha256: planSha256, body: { to_state: "live" } },
    { kind: "receipt", plan_sha256: "c".repeat(64), body: { to_state: "rolled_back" } },
    { kind: "rehearsal", plan_sha256: planSha256, body: {} },
  ], planSha256), "live");
});

test("a committed operation id returns its recorded receipt: no sidecar is read and no approval is compared", () => {
  const fixture = writePlanAndRehearsal();
  const journalPath = join(scratch, `${randomUUID()}.operations.json`);
  const operationId = randomUUID();
  const receipt = {
    id: randomUUID(), kind: "receipt", app_id: APP_ID, operation_id: operationId, plan_sha256: fixture.planSha256,
    body: { from_state: "absent", to_state: "live", transition: "promote_insert" },
  };
  // Records, then the receipt lookup. Nothing else: no version read, no trust, no sidecar.
  const stub = stubPsql([[receipt], receipt]);
  const prepared = prepareRegistryOperation({
    dbUrl: DB_URL, plan: fixture.plan, planSha256: fixture.planSha256, verb: "apply",
    transition: "promote_insert", journalPath, explicitOperationId: operationId,
    approvalPath: join(scratch, "does-not-exist.approval.json"), trustPath: join(scratch, "does-not-exist.trust.json"),
    env: {}, execFileSyncImpl: stub.impl,
  });
  assert.deepEqual(prepared.recorded, receipt);
  assert.equal(prepared.registry, null);
  assert.equal(prepared.superseded, false);
  assert.equal(stub.scripts.length, 2);
  assert.equal(stub.scripts.every((script) => script.includes("BEGIN READ ONLY;")), true);
  assert.equal(existsSync(journalPath), false, "explicit replay must not create a journal");

  // The same id with a different plan is a conflict, decided before any transaction.
  const other = writePlanAndRehearsal();
  assert.throws(
    () => prepareRegistryOperation({
      dbUrl: DB_URL, plan: other.plan, planSha256: other.planSha256, verb: "apply", transition: "promote_insert",
      journalPath: join(scratch, `${randomUUID()}.operations.json`), explicitOperationId: operationId,
      env: {}, execFileSyncImpl: stubPsql([[], receipt]).impl,
    }),
    /refused:operation_conflict/u,
  );

  // A rolled-back plan replaying its original apply id: reported as superseded, still not reapplied.
  const rolledBack = { ...receipt, id: randomUUID(), operation_id: randomUUID(), body: { from_state: "live", to_state: "rolled_back" } };
  const superseded = prepareRegistryOperation({
    dbUrl: DB_URL, plan: fixture.plan, planSha256: fixture.planSha256, verb: "apply", transition: "promote_repin",
    journalPath, explicitOperationId: operationId, env: {}, execFileSyncImpl: stubPsql([[receipt, rolledBack], receipt]).impl,
  });
  assert.equal(superseded.recorded.id, receipt.id);
  assert.equal(superseded.superseded, true);
  assert.equal(superseded.receiptState, "rolled_back");
});

test("registry values reach SQL as hex-decoded literals and psql variables, never as spliced text", () => {
  const hostile = "x'); DROP TABLE atum.apps; --";
  const stub = stubPsql([{ ok: true }]);
  registryQuery({
    dbUrl: DB_URL,
    authority: true,
    expression: `atum.app_registry_reserve(convert_from(decode('${Buffer.from(hostile).toString("hex")}','hex'),'UTF8'), null, null, null)`,
    execFileSyncImpl: stub.impl,
  });
  assert.equal(stub.scripts[0].includes(hostile), false);
  assert.match(stub.scripts[0], /SET LOCAL ROLE atum_app_registry_authority;/u);

  const planSha256 = "a".repeat(64);
  assert.deepEqual(registryExecutionVariables({ planSha256 }), [
    `plan_sha256=${planSha256}`, "operation_id=", "operator_label=", "approval_statement=",
    "approval_signature=", "withdrawal=", "approval_current_sha256=",
  ]);
  const operationId = randomUUID();
  assert.deepEqual(
    registryExecutionVariables({ planSha256, registry: { operationId, operatorLabel: "ops", statement: "{}", signature: "sig", currentSha256: "b".repeat(64) } }),
    [`plan_sha256=${planSha256}`, `operation_id=${operationId}`, "operator_label=ops", "approval_statement={}", "approval_signature=sig", "withdrawal=", `approval_current_sha256=${"b".repeat(64)}`],
  );
  assert.throws(() => registryExecutionVariables({ planSha256: "short" }), /planSha256/u);
  assert.throws(() => registryExecutionVariables({ planSha256, registry: { operationId: "'; --" } }), /operation id/u);
  assert.throws(() => registryExecutionVariables({ planSha256, registry: { currentSha256: "nope" } }), /current approval digest/u);
});

test("registry-evidence references resolve to this app's retained record, by digest equality", () => {
  const record = JSON.stringify({ local_conformance: { result: "passed" } });
  const digest = sha256(record);
  assert.equal(REGISTRY_EVIDENCE_RE.test(`registry-evidence:${digest}`), true);
  assert.equal(REGISTRY_EVIDENCE_RE.test(`registry-evidence:${digest.toUpperCase()}`), false);
  const plan = fakePlan();
  plan.successor.provider_build.evidence_digest = digest;
  plan.successor.provider_build.evidence_record = `registry-evidence:${digest}`;

  const stored = { evidence_digest: digest, app_id: APP_ID, record };
  assert.deepEqual(
    assertRegistryEvidenceReference({ dbUrl: DB_URL, plan, execFileSyncImpl: stubPsql([stored]).impl }),
    { reference: `registry-evidence:${digest}`, kind: "registry", resolved: true, evidence_digest: digest, bytes: Buffer.byteLength(record) },
  );
  // Absent, another app's, or bytes that do not hash to the address.
  assert.throws(
    () => assertRegistryEvidenceReference({ dbUrl: DB_URL, plan, execFileSyncImpl: stubPsql([null]).impl }),
    /refused:evidence_reference_unresolved/u,
  );
  assert.throws(
    () => assertRegistryEvidenceReference({ dbUrl: DB_URL, plan, execFileSyncImpl: stubPsql([{ ...stored, app_id: randomUUID() }]).impl }),
    /another app/u,
  );
  assert.throws(
    () => assertRegistryEvidenceReference({ dbUrl: DB_URL, plan, execFileSyncImpl: stubPsql([{ ...stored, record: `${record} ` }]).impl }),
    /refused:evidence_reference_unresolved/u,
  );
  // The reference names a digest other than evidence_digest: refused without a read.
  const mismatched = fakePlan();
  mismatched.successor.provider_build.evidence_record = `registry-evidence:${"6".repeat(64)}`;
  assert.throws(
    () => assertRegistryEvidenceReference({ dbUrl: DB_URL, plan: mismatched, execFileSyncImpl: neverPsql }),
    /refused:evidence_reference_mismatch/u,
  );
  // A repository path is left to the repository and needs no read.
  const repository = fakePlan();
  repository.successor.provider_build.evidence_record = "docs/operations/promotions/evidence.md";
  assert.deepEqual(
    assertRegistryEvidenceReference({ dbUrl: DB_URL, plan: repository, execFileSyncImpl: neverPsql }),
    { reference: "docs/operations/promotions/evidence.md", kind: "repository", resolved: false },
  );
});

test("readiness: a version with no bundled entry needs enforce, a trusted key, and the same environment and project", async () => {
  const ready = {
    ready: true, reason: null, mode: "enforce", environment: "atum-prod", project: "vectorprojectref01",
    trust_generation: vectors.trust.generation, key_ids: ["reg-vector-a", "reg-vector-b"], signing_key_ids: ["reg-vector-a"],
    legacy_allowlist_not_after: "2027-03-01T00:00:00Z", build_commit: "0".repeat(40),
    statement_profile: "atum.app-registration-approval/1",
  };
  const expected = { keyId: "reg-vector-a", environment: "atum-prod", project: "vectorprojectref01" };
  const url = readinessUrlFor({ shellDomain: "api.atumplatform.com" });
  assert.equal(url, "https://api.atumplatform.com/api/admin/apps/registry/readiness");
  const seen = [];
  const fetchOf = (body, status = 200) => async (requested, init) => {
    seen.push({ requested, init });
    return { status, json: async () => body };
  };

  const proof = await requireRegistryReadiness({ url, authValue: "sb-session=opaque", authHeader: "cookie", expected, fetchImpl: fetchOf(ready) });
  assert.equal(proof.kind, "registry_readiness");
  assert.equal(proof.mode, "enforce");
  assert.equal(seen[0].init.headers.Cookie, "sb-session=opaque");
  assert.equal(seen[0].init.redirect, "manual");
  assert.equal(JSON.stringify(proof).includes("opaque"), false);
  await assert.rejects(
    requireRegistryReadiness({ url, authValue: "c", expected, fetchImpl: fetchOf(ready, 503) }),
    /not_ready:http_503/u,
  );

  for (const [change, pattern] of [
    [{ mode: "shadow" }, /mode: serving shadow, expected enforce/u],
    [{ mode: "off" }, /mode: serving off/u],
    [{ key_ids: ["reg-vector-b"] }, /key_id: reg-vector-a is not trusted/u],
    [{ environment: "atum-nonprod" }, /environment: serving atum-nonprod/u],
    [{ project: "another-project" }, /project: serving another-project/u],
    [{ ready: false, reason: "registry_trust_config_invalid" }, /not_ready:registry_trust_config_invalid/u],
  ]) {
    await assert.rejects(
      requireRegistryReadiness({ url, authValue: "c", authHeader: "cookie", expected, fetchImpl: fetchOf({ ...ready, ...change }, change.ready === false ? 503 : 200) }),
      pattern,
    );
  }
  // Not an admin session, no credential, an unreachable route, and a body that is not readiness.
  await assert.rejects(
    requireRegistryReadiness({ url, authValue: "c", authHeader: "cookie", expected, fetchImpl: fetchOf({ error: "not_found" }, 404) }),
    /registry_readiness_refused: the readiness route answered 404/u,
  );
  await assert.rejects(
    requireRegistryReadiness({ url, authValue: null, authHeader: "cookie", expected, fetchImpl: fetchOf(ready) }),
    /registry_readiness_auth_missing/u,
  );
  await assert.rejects(
    requireRegistryReadiness({ url, authValue: "c", authHeader: "cookie", expected, fetchImpl: async () => { throw new Error("ECONNREFUSED"); } }),
    /registry_readiness_unreachable/u,
  );
  await assert.rejects(
    requireRegistryReadiness({ url, authValue: "c", authHeader: "cookie", expected, fetchImpl: fetchOf({ apps: [] }) }),
    /registry_readiness_invalid/u,
  );

  assert.deepEqual(readinessIssues(ready, { mode: "enforce", trustGeneration: vectors.trust.generation }), []);
  assert.equal(readinessIssues(ready, { trustGeneration: "f".repeat(64) }).length, 1);
  assert.throws(() => readinessUrlFor({ url: "http://api.atumplatform.com/api/admin/apps/registry/readiness", shellDomain: "x" }), /must be https/u);
  assert.throws(() => readinessUrlFor({ url: "https://api.atumplatform.com/api/other", shellDomain: "x" }), /must end in/u);
  assert.throws(() => readinessUrlFor({ url, shellDomain: "elsewhere.example" }), /serving Shell origin/u);
  assert.equal(
    readinessUrlFor({ url: "http://127.0.0.1:4010/api/admin/apps/registry/readiness", shellDomain: "http://127.0.0.1:4010" }),
    "http://127.0.0.1:4010/api/admin/apps/registry/readiness",
  );
});

test("statements and sidecars: a legacy backfill has no review digest, and a malformed sidecar is refused", () => {
  const tuple = vectors.cases[0].expected;
  const backfill = buildApprovalStatement({
    environment: "atum-prod", project: "vectorprojectref01", keyId: "reg-vector-a", signer: "vector-signer",
    origin: "legacy_backfill", tuple, generation: 1, reviewDigest: null,
    issuedAt: new Date("2026-12-14T01:02:03.456Z"),
  });
  const parsed = JSON.parse(backfill);
  assert.equal(parsed.review_digest, null);
  assert.equal(parsed.issued_at, "2026-12-14T01:02:03Z");
  assert.throws(
    () => buildApprovalStatement({
      environment: "atum-prod", project: "vectorprojectref01", keyId: "reg-vector-a", signer: "vector-signer",
      origin: "operator", tuple, generation: 1, reviewDigest: null,
    }),
    /approval_statement_invalid: review_digest/u,
  );
  assert.throws(
    () => buildApprovalStatement({
      environment: "production", project: "vectorprojectref01", keyId: "reg-vector-a", signer: "vector-signer",
      origin: "legacy_backfill", tuple, generation: 1,
    }),
    /approval_statement_invalid: environment/u,
  );

  const sidecar = buildSidecar({ statement: backfill, signature: signApprovalStatement(backfill, keyA) });
  assert.equal(sidecar.plan_sha256, null);
  const path = join(scratch, "backfill.approval.json");
  writeFileSync(path, JSON.stringify(sidecar));
  assert.deepEqual(readSidecar(path), sidecar);
  writeFileSync(path, JSON.stringify({ ...sidecar, key_id: "other" }));
  assert.throws(() => readSidecar(path), /approval_sidecar_invalid: key_id/u);
  writeFileSync(path, JSON.stringify({ ...sidecar, statement_sha256: "0".repeat(64) }));
  assert.throws(() => readSidecar(path), /approval_sidecar_invalid: statement_sha256/u);
  writeFileSync(path, JSON.stringify({ ...sidecar, extra: true }));
  assert.throws(() => readSidecar(path), /approval_sidecar_invalid/u);
  writeFileSync(path, "{not json");
  assert.throws(() => readSidecar(path), /approval_sidecar_invalid/u);

  assert.deepEqual([...REGISTRY_SUBCOMMANDS].sort(), [
    "attest-bundle", "attest-evidence", "claim-credential", "document", "evidence", "keys", "legacy-tuples", "mode-check", "open", "pause", "publish-assets",
    "reserve", "resign", "resume", "revoke", "sign", "stage", "withdraw",
  ]);
});

test("B9 probe requires guarded HTTPS and a wrong-secret refusal without an update", async () => {
  const { probeBotWebhook } = await import("./app-promote-registry.mjs");
  const endpoint = "https://example.com/hook";
  const check = status => probeBotWebhook(endpoint, async (url, init) => {
    assert.equal(url.href, endpoint);
    assert.equal(init.method, "POST");
    assert.equal(init.body, "{}");
    assert.equal(init.headers["X-Telegram-Bot-Api-Secret-Token"].length, 43);
    return new Response(null, { status });
  });
  for (const status of [401, 403]) await check(status);
  for (const status of [200, 302, 404, 500]) await assert.rejects(check(status), /webhook_probe_failed/u);
  for (const url of ["http://example.com/hook", "https://localhost/hook", "https://127.0.0.1/hook"]) {
    await assert.rejects(probeBotWebhook(url), /webhook_probe_failed/u);
  }
});
