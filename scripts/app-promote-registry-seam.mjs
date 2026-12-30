#!/usr/bin/env node
/**
 * Native PostgreSQL 17 proof for Wave B, slices B5 and B9: `app-promote` against the registry
 * (`0651` and `0652`). Invoked by `scripts/test-app-promote-native.sh` against a pristine migrated
 * database that no other seam has written to, with a second pristine database as the
 * template for the plan-specific local sequence.
 *
 * Every app here has no bundled registration entry: its document, source draft, evidence
 * record, approvals and receipts exist only in the registry. No fixture inserts an
 * `app_versions` row. The command line is driven as an operator drives it; the library is
 * called directly only for the forged and interrupted cases an operator cannot produce.
 *
 * No Docker, remote service, account, credential or provider call is used. The readiness
 * and catalog routes are a loopback server in this process.
 */
import assert from "node:assert/strict";
import { firstInputsFor } from "./app-seam-first-inputs.mjs";
import { execFileSync, spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { createServer as createHttpServer } from "node:http";
import { existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";

import { AppRegistrationSchema, appRegistrationDigest } from "../apps/shell/src/lib/app-registration.ts";
import { APP_REGISTRATION_APPROVAL_PROFILE } from "../apps/shell/src/lib/app-registry-statement.ts";
import {
  DEFAULT_APPROVALS_PATH,
  DEFAULT_FIRST_SQL_BODY_PATH,
  DEFAULT_REGISTRATIONS_PATH,
  DEFAULT_SQL_BODY_PATH,
  createLifecycleCredential,
  runPsql,
  sanitizeSecretText,
  buildFirstActivationPlan,
  buildPromotionPlan,
  fileSha256Hex,
  runBoundSql,
  runReadback,
  sha256Hex,
} from "./app-promote.mjs";
import {
  buildApprovalStatement,
  buildSidecar,
  declarationsDigest,
  loadSigningKey,
  loadTrustConfig,
  localRegistryMaterial,
  localRehearsalTrust,
  openBotApp,
  planSuccessorTuple,
  publishIcon,
  readRegistryVersion,
  readSidecar,
  resolveRegistryExecution,
  signApprovalStatement,
  stageIconPrivately,
  tupleFromVersionRead,
  verifyApprovalLocally,
} from "./app-promote-registry.mjs";

const REPO_ROOT = resolve(fileURLToPath(new URL("..", import.meta.url)));
const TOOL = resolve(REPO_ROOT, "scripts/app-promote.mjs");
const REGISTRATION_TOOL = resolve(REPO_ROOT, "scripts/app-registration.mjs");

function getArg(name) {
  const index = process.argv.indexOf(name);
  return index !== -1 ? process.argv[index + 1] : null;
}

const DB_URL = getArg("--db-url");
const TEMPLATE_DB_URL = getArg("--local-template-db-url");
if (!DB_URL || !TEMPLATE_DB_URL) {
  throw new Error("usage: app-promote-registry-seam.mjs --db-url <postgres-url> --local-template-db-url <postgres-url>");
}

for (const target of [DB_URL, TEMPLATE_DB_URL]) {
  if (!["127.0.0.1", "localhost", "[::1]"].includes(new URL(target).hostname)) {
    throw new Error("Registry seam requires disposable loopback databases");
  }
}

function psqlBin() {
  const directory = process.env.PG_BIN ?? process.env.POSTGRES17_BIN;
  return directory ? resolve(directory, "psql") : "psql";
}

function sql(query, dbUrl = DB_URL) {
  return execFileSync(psqlBin(), ["-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1", dbUrl], {
    input: query,
    encoding: "utf8",
    stdio: ["pipe", "pipe", "pipe"],
  }).trim();
}

const ENVIRONMENT = "atum-nonprod";
const PROJECT = "b5-native";
const LABEL = "b5 native seam";
const CATALOG_TOKEN = "b5-catalog-probe";
const ADMIN_SESSION = "atum_admin_session=b5-native-seam";

const BIRCH = {
  slug: "birch",
  name: "Birch",
  appId: "99990000-0000-4000-8000-000000000001",
  draftId: "99990000-0000-4000-8000-000000000101",
  versionId: "99990000-0000-4000-8000-000000000102",
  successorId: "99990000-0000-4000-8000-000000000103",
  credentialId: "99990000-0000-4000-8000-000000000201",
  principalId: "99990000-0000-4000-8000-000000000301",
  rosterOrder: 21,
  secret: "1",
};
const MOSS = {
  slug: "moss",
  name: "Moss",
  appId: "99990000-0000-4000-8000-000000000002",
  draftId: "99990000-0000-4000-8000-000000000111",
  versionId: "99990000-0000-4000-8000-000000000112",
  credentialId: "99990000-0000-4000-8000-000000000211",
  principalId: "99990000-0000-4000-8000-000000000311",
  rosterOrder: 22,
  secret: "2",
};

function registrationFor(app, subtitle = `${app.name} assistant`) {
  return AppRegistrationSchema.parse({
    appId: app.appId,
    specialist: {
      id: app.slug,
      name: app.name,
      subtitle: { vi: `Trợ lý ${app.name}`, en: subtitle },
      status: "live",
      accent: "#2D8A6B",
      verified: true,
      rosterOrder: app.rosterOrder,
      avatar: null,
      protocolCapabilities: ["response.streaming"],
      sharedMemoryCategories: [],
    },
    artifactAccess: "linked_subject",
    ordinaryProfile: "atum.turn-memory/2",
    memoryContext: "not_supplied",
    connection: { authorizeUrl: `https://${app.slug}.example.com/atum/connect` },
    surface: {
      web_origin: `https://${app.slug}.example.com`,
      panel_menu: [{ id: "chat", label_vi: "Chat", label_en: "Chat", icon: "chat-circle", path: "/chat" }],
      composer_actions: [],
      ios_non_commerce_route_ids: ["chat"],
    },
  });
}

/** What provisioning leaves before a first activation. It never inserts an app or a version. */
function provisionPrerequisites(app) {
  const upper = app.slug.toUpperCase();
  sql(`
    INSERT INTO atum.app_service_credentials (id, app_id, direction, secret_hash, scopes, not_before)
    VALUES ('${app.credentialId}', '${app.appId}', 'platform_to_app', '${app.secret.repeat(64)}',
      ARRAY['lifecycle.deliver']::text[], clock_timestamp() - interval '1 hour');
    INSERT INTO atum.principals (id, kind, state) VALUES ('${app.principalId}', 'app', 'active');
    INSERT INTO atum_private.app_bots (
      app_id, slug, principal, issuer, mas_user, matrix_user, handle, display_name,
      avatar_path, avatar_sha256, guest_enabled, direct_profile, group_profile,
      groups_enabled, retrieval_enabled, disclosure_version, open_route, purchase_route, state
    ) VALUES (
      '${app.appId}', '${app.slug}', '${app.principalId}',
      'https://auth.example.test/', 'bot_${app.slug}', '@app-${app.slug}:example.test',
      '${app.slug}_bot', '${app.name}', '/specialists/${app.slug}.png', '${app.secret.repeat(64)}',
      true, 'atum.turn-memory/2', 'atum.turn-room/1',
      false, false, 1, 'chat', 'chat', 'paused'
    );
    INSERT INTO atum_private.app_bot_devices (
      app_id, generation, device_id, ed25519, curve25519, published_at, retired_at
    ) VALUES (
      '${app.appId}', 1, 'ATUM_APP_BOT_${upper}_1', '${app.secret.repeat(43)}', '${"Z".repeat(42)}${app.secret}',
      clock_timestamp() - interval '10 minutes', NULL
    );
  `);
}

function firstPlanFor(app, registration, evidence) {
  const readback = runReadback({
    dbUrl: DB_URL,
    appId: app.appId,
    slug: app.slug,
    draftVersionId: app.draftId,
    successorVersionId: app.versionId,
    includeFirstContext: true,
  });
  return buildFirstActivationPlan({
    slug: app.slug,
    currentRegistration: registration,
    candidateRegistration: registration,
    readback,
    sourceDraftId: app.draftId,
    ...firstInputsFor(app, evidence),
    tag: "first",
    dateYyyymmdd: "20261214",
    successorVersionId: app.versionId,
    sqlBodySha256: fileSha256Hex(DEFAULT_FIRST_SQL_BODY_PATH),
  }).plan;
}

// --- registry state, read directly ---------------------------------------------------

function approvals(appId) {
  return JSON.parse(sql(`
    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'approval_id', approval_id, 'operation_id', operation_id, 'app_version_id', app_version_id,
      'generation', generation, 'supersedes', supersedes, 'key_id', key_id, 'signer', signer,
      'statement_sha256', statement_sha256, 'authenticated_actor', authenticated_actor,
      'operator_label', operator_label) ORDER BY generation), '[]'::jsonb)
    FROM atum_private.app_registration_approvals WHERE app_id = '${appId}';`));
}

function records(appId, kind = null) {
  return JSON.parse(sql(`
    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id', id, 'kind', kind, 'operation_id', operation_id, 'plan_sha256', plan_sha256, 'body', body)
      ORDER BY created_at, id), '[]'::jsonb)
    FROM atum_private.app_promotion_records
    WHERE app_id = '${appId}'${kind ? ` AND kind = '${kind}'` : ""};`));
}

function pin(appId) {
  return sql(`SELECT status || '|' || coalesce(active_version_id::text, 'NULL') FROM atum.apps WHERE id = '${appId}';`);
}

function registryCounts() {
  return sql(`SELECT (SELECT count(*) FROM atum_private.app_registration_approvals) || '|' ||
    (SELECT count(*) FROM atum_private.app_promotion_records) || '|' ||
    (SELECT count(*) FROM atum_private.app_registration_approval_withdrawals);`);
}

// --- the command line, asynchronously, so this process can serve the loopback routes ----

function cli(args, { env = {}, script = TOOL } = {}) {
  return new Promise((resolveRun, rejectRun) => {
    const child = spawn(
      process.execPath,
      ["--conditions=react-server", "--experimental-strip-types", script, ...args],
      { cwd: REPO_ROOT, env: { ...process.env, ...env }, stdio: ["ignore", "pipe", "pipe"] },
    );
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk) => { stdout += chunk.toString("utf8"); });
    child.stderr.on("data", (chunk) => { stderr += chunk.toString("utf8"); });
    child.on("error", rejectRun);
    child.on("close", (status) => resolveRun({ status, stdout, stderr }));
  });
}

async function ok(args, options) {
  const run = await cli(args, options);
  assert.equal(run.status, 0, `app-promote ${args.slice(0, 2).join(" ")} exited ${run.status}: ${run.stderr || run.stdout}`);
  return JSON.parse(run.stdout);
}

async function refused(args, pattern, options) {
  const run = await cli(args, options);
  assert.notEqual(run.status, 0, `app-promote ${args.slice(0, 2).join(" ")} was expected to refuse: ${run.stdout}`);
  assert.match(`${run.stderr}\n${run.stdout}`, pattern);
  return run;
}

// The same signed, executor-only transitions as B5 with a disposable signing key.
// Use the real enrollment, device publication and inactive provisioning RPCs.
async function botApiSeam(scratch) {
  const host = randomUUID();
  const instance = randomUUID();
  const db = ["--db-url", DB_URL];
  const trust = join(scratch, "local-trust.json");
  writeFileSync(trust, JSON.stringify(localRehearsalTrust()));
  sql(`select atum.app_bot_host_add('seam','${host}',repeat('b',64))`);
  const run = (plan, expectTransition, extra = {}) => {
    const planSha256 = sha256Hex(JSON.stringify(plan));
    const registry = localRegistryMaterial({ dbUrl: DB_URL, plan, planSha256, expectTransition, runBound: runBoundSql });
    return runBoundSql({ dbUrl: DB_URL, plan, planSha256, expectTransition, registry, mode: "commit", ...extra }).result;
  };
  for (const linking of [false, true]) {
    const slug = linking ? "cedar" : "spruce";
    const app = { slug, name: linking ? "Cedar" : "Spruce", appId: randomUUID(), draftId: randomUUID(),
      versionId: randomUUID(), credentialId: randomUUID(), rosterOrder: 31 };
    const id = app.appId;
    const bot = `'${id}'`;
    const registration = registrationFor(app);
    if (!linking) registration.connection = null;
    const path = join(scratch, slug + ".json");
    writeFileSync(path, JSON.stringify(registration));
    const device = "ATUM_APP_BOT_" + slug.toUpperCase() + "_1";
    const epoch = `(select config_epoch from atum_private.bot_api_apps where app_id=${bot})`;
    const webhook = `select atum.bot_api_webhook_set(${bot},${epoch},'https://${slug}.example.com/hook','test_secret',array['message'])`;
    const state = () => sql(`select state from atum_private.app_bots where app_id=${bot}`);
    const paused = () => sql(`select paused_at is not null from atum_private.bot_api_webhooks where app_id=${bot}`);
    const admit = event => sql(`select atum.bot_api_ingress_admit(${bot},'client_sync','!room','${event}','message','!room',
      '{"kind":"text","sender_principal_ref":"@member:example.test","timestamp":1792994400,"text":"hello"}')`);
    const reserve = n => sql(`select atum.bot_api_outbound_reserve(${bot},${bot},${n},'!room','sendMessage',
      '{"text":"hello"}',repeat('d',64),'key${n}',1)->>'outbound_id'`);
    const claim = () => JSON.parse(sql(`select atum.bot_api_outbound_claim(${bot},'new-host')`));
    const lease = row => JSON.parse(sql(`select atum.bot_api_outbound_lease(${bot},'${row}','old-host')`));
    const deliveries = () => JSON.parse(sql(`select atum.bot_api_webhook_claim(${bot},'new-host')`));
    sql(`select atum.app_registry_reserve('seam',${bot},'${slug}','${app.name}');
      select atum.app_bot_enroll('seam',${bot},'/specialists/${slug}.png',repeat('c',64),1,'chat',true);
      select atum.app_bot_provision('seam','${slug}','https://auth.example.test/','BOT${slug.toUpperCase()}');
      select atum.app_bot_lease('${host}',repeat('b',64),'${slug}','${instance}','acquire');
      select atum.app_bot_device_publish('${host}',repeat('b',64),'${slug}','${instance}',1,'${device}',repeat('A',43),repeat('B',43));
      set role atum_app_registry_authority;
      select atum.bot_api_app_provision('seam',${bot}); reset role;
      select atum.roster_policy_set('seam',gen_random_uuid(),'app','${id}','internal',false,31,'coming_soon','closed');`);
    assert.throws(() => sql(webhook), /bot_api_webhook_url_denied/u);
    const config = firstInputsFor(app, { config_digest: "6".repeat(64), evidence_digest: "7".repeat(64),
      evidence_record: "docs/operations/app-registration.md" });
    config.transport = "bot_api";
    config.bot.matrix_user = `@app-${slug}:atumplatform.com`;
    config.grants.bot_state = "paused";
    config.grants.roster.state = "coming_soon";
    config.prior.roster = config.restored.roster = [{ audience: "internal", roster_default: false, roster_order: 31, roster_state: "coming_soon" }];
    config.open = { bot_state: "active", launch_policy: "active_member",
      eligibility: { enabled: true, cohort_gated: false, reason: "reviewed grant" }, roster: { state: "available", default: true } };
    let claimId;
    if (linking) {
      // Exercise the real hash-row writer with an in-memory SSM stand-in.
      await createLifecycleCredential({ slug, dbUrl: DB_URL, operatorLabel: "b9-seam", environment: "nonprod", runPsqlImpl: runPsql,
        sanitizeSecretText, randomUuidImpl: () => app.credentialId,
        ssmClient: { async putParameter() {}, async deleteParameter() {} } });
      const credential = await ok(["claim-credential", "create", slug, ...db]);
      claimId = credential.credential_id;
      assert.equal(Buffer.from(credential.bearer, "base64url").length, 32);
      assert.equal(sql(`select secret_hash from atum.app_service_credentials where id='${claimId}'`), sha256Hex(credential.bearer));
      assert.equal(credential.authenticated_actor, sql("select session_user"));
      config.credentials.push({ id: claimId, direction: "app_to_platform", scopes: ["identity.claim.create"] });
    } else {
      config.credentials = [];
      config.expected.lifecycle = null;
    }
    const staged = await ok(["stage", slug, "--registration-file", path, "--draft-id", app.draftId, "--version", slug+"-v0+draft",
      "--runtime-base-url", `https://${slug}.example.com`, "--config-sha", "5".repeat(64), ...db]);
    assert.equal(staged.checklist.length, 9);
    const inputs = { slug, currentRegistration: registration, candidateRegistration: registration, ...config,
      sourceDraftId: app.draftId, successorVersionId: app.versionId, sqlBodySha256: fileSha256Hex(DEFAULT_FIRST_SQL_BODY_PATH),
      readback: runReadback({ dbUrl: DB_URL, appId: id, slug, draftVersionId: app.draftId,
        successorVersionId: app.versionId, includeFirstContext: true }) };
    if (linking) {
      assert.throws(() => buildFirstActivationPlan({ ...inputs, credentials: config.credentials.slice(0, 1) }), /credential_inventory/u);
      const over = structuredClone(config.credentials);
      over[1].scopes.push("messages.write");
      assert.throws(() => buildFirstActivationPlan({ ...inputs, credentials: over }), /credential_inventory/u);
    }
    const { plan } = buildFirstActivationPlan(inputs);
    const planPath = join(scratch, slug + ".plan.json");
    writeFileSync(planPath, JSON.stringify(plan));
    run(plan, "first_activate");
    assert.equal(state(), "paused");
    assert.throws(() => admit("closed"), /bot_disabled/u);
    const open = (status = 403) => openBotApp({ dbUrl: DB_URL, planPath, slug, request: async (endpoint, init) => {
      assert.equal(endpoint.href, `https://${slug}.example.com/hook`);
      assert.equal(init.method, "POST");
      assert.notEqual(init.headers["X-Telegram-Bot-Api-Secret-Token"], "test_secret");
      assert.equal(init.body, "{}");
      return new Response(null, { status });
    } });
    await assert.rejects(open(), /webhook_not_ready/u);
    run(plan, "first_rollback");
    run(plan, "first_reactivate");
    assert.equal(state(), "paused");
    sql(webhook);
    sql(`select atum.bot_api_operator_pause(${bot},'operator')`);
    run(plan, "first_rollback");
    run(plan, "first_reactivate");
    assert.equal(paused(), "t");
    assert.equal(state(), "paused");
    await assert.rejects(open(), /webhook_not_ready/u);
    sql(webhook);
    await assert.rejects(open(200), /webhook_probe_failed/u);
    await assert.rejects(open(), /used_token_required/u);
    const key = linking ? "CEDARKEY1234" : "SPRUCEKEY123";
    sql(`select atum.bot_api_token_put(${bot},'${key}','${sha256Hex(key)}');
      select atum.bot_api_token_authenticate('${key}','${sha256Hex(key)}');`);
    const wrong = `update atum_private.bot_api_webhooks set url='https://other.example.com/hook' where app_id=${bot}`;
    sql(wrong);
    await assert.rejects(open(), /webhook_host_not_permitted_by_target/u);
    sql(webhook);
    await open();
    assert.equal(state(), "active");
    admit("$one");
    const early = reserve(701);
    const later = reserve(702);
    await ok(["pause", slug, ...db]);
    assert.throws(() => lease(early), /bot_api_not_reservable/u);
    assert.deepEqual(claim(), []);
    assert.deepEqual(deliveries(), []);
    assert.equal(JSON.parse(admit("$one")).duplicate, true);
    assert.throws(() => admit("$fresh"), /bot_disabled/u);
    assert.throws(() => reserve(703), /bot_disabled/u);
    await ok(["resume", slug, ...db]);
    assert.equal(lease(early).outbound_id, early);
    assert.deepEqual(claim().map(r => r.outbound_id), [later]);
    for (const alreadyPaused of [false, true]) {
      if (alreadyPaused) sql(`select atum.bot_api_operator_pause(${bot},'operator')`);
      run(plan, "first_rollback");
      const stop = records(id,"stop").at(-1).body;
      assert.equal(stop.opened_before_rollback, true);
      assert.equal(stop.prior_bot_state, "active");
      assert.equal(stop.webhook_paused_by_rollback, !alreadyPaused);
      assert.equal(paused(), "t");
      run(plan, "first_reactivate");
      assert.equal(state(), "active");
      assert.equal(sql(`select launch_policy from atum.apps where id=${bot}`), "active_member");
      assert.equal(paused(), alreadyPaused ? "t" : "f");
      assert.equal(sql(`select state from atum_private.bot_api_deliveries where app_id=${bot}`), alreadyPaused ? "paused" : "retry");
    }
    sql(`select atum.bot_api_operator_resume(${bot},'operator')`);
    console.log("B9_CLOSED_OPEN_BOTH_ROLLBACK_CYCLES_AND_LEASES_OK linking=" + linking);
    if (!linking) {
      const current = approvals(id)[0].approval_id;
      await ok(["withdraw",current,"--reason","suspend service","--pause",...db]);
      assert.equal(state(), "paused");
      await refused(["resume",slug,...db], /approval_withdrawn/u);
      continue;
    }

    const next = registrationFor(app, "Second edition");
    writeFileSync(path, JSON.stringify(next));
    await ok(["document", "put", slug, "--registration-file", path, ...db]);
    const { plan: successor } = buildPromotionPlan({ slug, currentRegistration: registration, candidateRegistration: next,
      readback: runReadback({ dbUrl: DB_URL, appId: id, slug }), tag: "second", launchMode: "absent", noPanel: true,
      providerUnchanged: true, evidenceRecord: "docs/operations/app-registration.md", sqlBodySha256: fileSha256Hex(DEFAULT_SQL_BODY_PATH) });
    const successorPath = join(scratch, "successor.json");
    writeFileSync(successorPath, JSON.stringify(successor));
    run(successor, "promote_insert");
    const approval = approvals(id).at(-1);
    const withdraw = ["withdraw", approval.approval_id, "--reason", "switch version", ...db];
    const repin = [...withdraw, "--repin", successorPath, "--trust", trust, "--operation", randomUUID()];
    await refused(withdraw, /withdraw_requires_pause_or_repin/u);
    const queue = () => sql(`select jsonb_build_array(${epoch},(select jsonb_agg(array[update_id::text,state] order by update_id)
      from atum_private.bot_api_deliveries where app_id=${bot}),(select jsonb_agg(array[id::text,state] order by id)
      from atum_private.bot_api_outbound where app_id=${bot}))`);
    const queued = [reserve(704)];
    admit("$two");
    sql(wrong);
    assert.throws(() => run(successor, "rollback_repin"), /webhook_host_not_permitted_by_target/u);
    await refused(repin, /webhook_host_not_permitted_by_target/u);
    sql(webhook);
    const before = queue();
    run(successor, "rollback_repin");
    assert.equal(queue(), before);
    admit("$three");
    run(successor, "promote_repin");
    queued.push(reserve(705));
    const across = queue();
    const repinned = await ok(repin);
    assert.deepEqual(await ok(repin), repinned);
    assert.equal(queue(), across);
    assert.equal(pin(id), "active|" + app.versionId);
    admit("$four");
    assert.deepEqual(claim().map(r => r.outbound_id), queued);
    assert.deepEqual(claim(), []);
    // One outstanding delivery per chat. Complete each head before advancing.
    for (const expected of [1, 2, 3, 4]) {
      const rows = deliveries();
      assert.deepEqual(rows.map(r => r.update_id), [expected]);
      const row = rows[0];
      sql(`select atum.bot_api_webhook_complete(${bot},'${row.delivery_id}','new-host',
        ${row.lease_fence},${row.config_epoch},'accepted',null,null,200)`);
    }
    assert.deepEqual(deliveries(), []);
    console.log("B9_REPIN_WITHDRAW_AND_QUEUES_OK");

    // Restore the withdrawn successor with a new signed generation. Terminal
    // revoke must now withdraw two versions and preserve the first withdrawal.
    const keyPath = join(scratch, "reapprove.pem");
    const publicKey = (await ok(["keys","generate","--key-id","b9","--out",keyPath])).key;
    const reviewTrust = join(scratch, "reapprove-trust.json");
    writeFileSync(reviewTrust, JSON.stringify({ ...localRehearsalTrust(),
      keys: [{ key_id: "b9", public_key: publicKey.public_key, state: "signing" }] }));
    const read = readRegistryVersion({ dbUrl: DB_URL, versionId: successor.successor.version_id });
    const statement = buildApprovalStatement({ environment: "atum-nonprod", project: "local-rehearsal",
      keyId: "b9", signer: "seam-reviewer", origin: "operator", tuple: tupleFromVersionRead(read),
      generation: 3, supersedes: approval.approval_id, reviewDigest: sha256Hex(JSON.stringify(successor)) });
    const approvalPath = join(scratch, "reapprove.json");
    const signature = signApprovalStatement(statement, loadSigningKey(keyPath));
    writeFileSync(approvalPath, JSON.stringify(buildSidecar({ statement, signature, planSha256: sha256Hex(JSON.stringify(successor)) })));
    const resign = ["resign", successorPath, "--approval", approvalPath, "--trust", reviewTrust, ...db];
    await ok(resign);
    await ok(["claim-credential","revoke",slug,"--credential-id",claimId,...db]);
    assert.equal(sql(`select revoked_at is not null from atum.app_service_credentials where id='${claimId}'`), "t");
    const op = randomUUID();
    const revoke = ["revoke",slug,"--operation",op,...db];
    await refused(revoke, /confirm_slug/u);
    revoke.push("--confirm",slug);
    await refused(revoke, /undelivered_lifecycle/u);
    revoke.push("--accept-undelivered-lifecycle","0");
    const receipt = (await ok(revoke)).receipt;
    assert.deepEqual((await ok(revoke)).receipt, receipt);
    assert.equal(records(id,"stop").filter(r => r.operation_id === op).length, 1);
    assert.equal(sql(`select count(*) from atum_private.app_registration_approvals a
      left join atum_private.app_registration_approval_withdrawals w using(approval_id)
      where a.app_id=${bot} and w.approval_id is null`), "0");
    await assert.rejects(open(), /app_revoked/u);
    await refused(["resume",slug,...db], /app_revoked/u);
    await refused(resign, /app_revoked/u);
    assert.equal(sql(`select count(*) from atum_private.app_registration_approval_withdrawals where operation_id='${op}'`), "2");
    assert.throws(() => run(plan,"first_reactivate"), /app_revoked/u);
    assert.throws(() => run(successor,"promote_repin"), /app_revoked/u);
    assert.throws(() => sql(`select atum.bot_api_app_provision('seam',${bot})`), /app_revoked/u);
    sql(`select atum.bot_api_token_put(${bot},'REVOKED12345',repeat('f3',32))`);
    assert.throws(() => sql("select atum.bot_api_token_authenticate('REVOKED12345',repeat('f3',32))"), /bot_api_unauthorized/u);
    console.log("B9_REVOKE_TERMINAL_AND_IDEMPOTENT_OK");
  }
}

async function main() {
  assert.equal(sql("SELECT current_setting('server_version_num')::integer / 10000;"), "17");
  assert.equal(sql("SELECT count(*) FROM atum_private.app_registration_approvals;"), "0");
  const scratch = mkdtempSync(join(tmpdir(), "atum-b5-registry-seam-"));
  assert.ok(!resolve(scratch).startsWith(`${REPO_ROOT}${sep}`));

  // The serving deployment and its catalog, as the tool reads them.
  const serving = { readiness: null, catalog: [], readinessRequests: 0 };
  const server = createHttpServer((request, response) => {
    const send = (status, body) => {
      response.writeHead(status, { "Content-Type": "application/json" });
      response.end(JSON.stringify(body));
    };
    if (request.url === "/api/admin/apps/registry/readiness") {
      serving.readinessRequests += 1;
      if (request.headers.cookie !== ADMIN_SESSION) return send(401, { error: "unauthorized" });
      return send(serving.readiness.ready ? 200 : 503, serving.readiness);
    }
    if (request.url === "/api/apps") {
      if (request.headers.authorization !== `Bearer ${CATALOG_TOKEN}`) return send(401, { error: "unauthorized" });
      return send(200, { apps: serving.catalog });
    }
    return send(404, { error: "not_found" });
  });
  await new Promise((listening) => server.listen(0, "127.0.0.1", listening));
  const origin = `http://127.0.0.1:${server.address().port}`;
  const servingEnv = { ATUM_CATALOG_AUTH_TOKEN: CATALOG_TOKEN, ATUM_REGISTRY_READINESS_AUTH: ADMIN_SESSION };
  const servingFlags = ["--shell-domain", origin, "--catalog-url", `${origin}/api/apps`];

  try {
    // =====================================================================================
    // Keys: only the public half is ever printed
    // =====================================================================================
    const keyA = join(scratch, "b5-a.pem");
    const keyB = join(scratch, "b5-b.pem");
    const generatedA = await cli(["keys", "generate", "--key-id", "b5-a", "--out", keyA]);
    assert.equal(generatedA.status, 0, generatedA.stderr);
    assert.doesNotMatch(generatedA.stdout + generatedA.stderr, /PRIVATE KEY/u);
    assert.equal(statSync(keyA).mode & 0o777, 0o600);
    const publicA = JSON.parse(generatedA.stdout).key;
    assert.deepEqual(Object.keys(publicA).sort(), ["key_id", "public_key", "state"]);
    const publicB = (await ok(["keys", "generate", "--key-id", "b5-b", "--out", keyB])).key;
    await refused(["keys", "generate", "--key-id", "b5-a", "--out", keyA], /keys_output_exists/u);
    await refused(
      ["keys", "generate", "--key-id", "b5-c", "--out", join(REPO_ROOT, "scripts", "b5-c.pem")],
      /keys_output_in_repository/u,
    );
    assert.equal(existsSync(join(REPO_ROOT, "scripts", "b5-c.pem")), false);

    const trustFile = (name, keys) => {
      const path = join(scratch, name);
      writeFileSync(path, JSON.stringify({
        profile: "atum.app-registry-trust/1",
        environment: ENVIRONMENT,
        project: PROJECT,
        keys: keys.map((key) => ({ key_id: key.key_id, public_key: key.public_key, state: "signing" })),
        revoked_approvals: [],
      }));
      return path;
    };
    const trustAB = trustFile("trust-ab.json", [publicA, publicB]);
    const trustB = trustFile("trust-b.json", [publicB]);
    const readinessFor = (trustPath, overrides = {}) => {
      const trust = loadTrustConfig({ path: trustPath });
      return {
        ready: true,
        reason: null,
        mode: "enforce",
        environment: trust.config.environment,
        project: trust.config.project,
        trust_generation: trust.generation,
        key_ids: trust.config.keys.map((key) => key.key_id),
        signing_key_ids: trust.config.keys.map((key) => key.key_id),
        legacy_allowlist_not_after: null,
        build_commit: "b5-native-seam",
        statement_profile: APP_REGISTRATION_APPROVAL_PROFILE,
        ...overrides,
      };
    };
    const signFlags = (keyFile, keyId, signer) => [
      "--key-file", keyFile, "--key-id", keyId, "--signer", signer,
      "--environment", ENVIRONMENT, "--project", PROJECT,
    ];
    console.log("B5_KEYS_GENERATE_PUBLIC_ONLY_OK");

    // =====================================================================================
    // Reserve under an authority-only login: the grant matrix, and who the audit row names
    // =====================================================================================
    sql(`
      CREATE ROLE b5_operator LOGIN NOINHERIT;
      GRANT atum_app_registry_authority TO b5_operator WITH SET TRUE, INHERIT FALSE;
    `);
    const operatorUrl = new URL(DB_URL);
    operatorUrl.username = "b5_operator";
    const reserved = await ok([
      "reserve", BIRCH.slug, "--app-id", BIRCH.appId, "--display-name", BIRCH.name,
      "--operator-label", LABEL, "--db-url", operatorUrl.toString(),
    ]);
    assert.deepEqual(reserved.reservation, {
      app_id: BIRCH.appId, slug: "birch", status: "disabled", active_version_id: null, replayed: false,
    });
    assert.equal(
      sql(`SELECT authenticated_actor || '|' || operator_label FROM atum_private.app_registry_actions
           WHERE app_id = '${BIRCH.appId}' AND action = 'app_reserve';`),
      `b5_operator|${LABEL}`,
    );
    assert.equal((await ok([
      "reserve", BIRCH.slug, "--app-id", BIRCH.appId, "--display-name", BIRCH.name, "--db-url", DB_URL,
    ])).reservation.replayed, true);
    await refused(
      ["reserve", "birch", "--app-id", MOSS.appId, "--display-name", "Other", "--db-url", DB_URL],
      /refused:reservation_conflict/u,
    );
    // The authority role cannot bind an approval: that is the executor's alone.
    assert.throws(
      () => sql(`SELECT atum.app_registry_approval_bind(NULL, gen_random_uuid(), '{}', '${"A".repeat(86)}');`, operatorUrl.toString()),
      /permission denied|app_registry_executor_required/u,
    );
    console.log("B5_RESERVE_AUTHORITY_LOGIN_AND_AUDIT_IDENTITY_OK");

    // =====================================================================================
    // Stage: document, source draft and private icon, and nothing served
    // =====================================================================================
    provisionPrerequisites(BIRCH);
    const birchReg = registrationFor(BIRCH);
    const preview = await stageIconPrivately({
      slug: "birch", sourcePath: resolve(REPO_ROOT, "apps/shell/public/specialists/andy-bot.png"),
      stagingDir: join(scratch, "preview"),
    });
    birchReg.specialist.avatarSrc = preview.avatar_src;
    const birchDigest = appRegistrationDigest(birchReg);
    const birchRegFile = join(scratch, "birch.registration.json");
    writeFileSync(birchRegFile, `${JSON.stringify([birchReg], null, 2)}\n`);
    const stagingDir = join(scratch, "staging");
    const lookAssetsBefore = sql("SELECT count(*) FROM atum.look_assets;");
    const lookVersionsBefore = sql("SELECT count(*) FROM atum.look_pack_versions;");
    assert.equal(sql(`SELECT count(*) FROM atum.app_versions WHERE app_id = '${BIRCH.appId}';`), "0");
    const stageArgs = [
      "stage", "birch", "--registration-file", birchRegFile, "--draft-id", BIRCH.draftId,
      "--version", "birch-v0+draft", "--runtime-base-url", "https://birch.example.com",
      "--config-sha", "5".repeat(64),
      "--icon", resolve(REPO_ROOT, "apps/shell/public/specialists/andy-bot.png"),
      "--staging-dir", stagingDir, "--operator-label", LABEL, "--db-url", DB_URL,
    ];
    const staged = await ok(stageArgs);
    assert.equal(staged.manifest_digest, birchDigest);
    assert.equal(staged.published, false);
    assert.deepEqual(staged.look, { staged: false, published: false });
    assert.equal(staged.source_draft.replayed, false);
    assert.equal(staged.look_pointer.current_version, null);
    assert.equal(staged.icon.published, false);
    assert.ok(staged.icon.file.startsWith(`${resolve(stagingDir)}${sep}`) || staged.icon.file.includes("staging"));
    assert.equal(statSync(staged.icon.file).mode & 0o777, 0o600);
    assert.equal(sha256Hex(readFileSync(staged.icon.file)), staged.icon.sha256);
    // The draft exists, created by `app_registry_draft_put` and by nothing else.
    assert.equal(
      sql(`SELECT status || '|' || conformance_status || '|' || manifest_digest FROM atum.app_versions WHERE id = '${BIRCH.draftId}';`),
      `draft|untested|${birchDigest}`,
    );
    assert.equal(
      sql(`SELECT count(*) FROM atum_private.app_registry_actions WHERE app_id = '${BIRCH.appId}' AND action = 'draft_put';`),
      "1",
    );
    assert.equal(sql(`SELECT count(*) FROM atum.app_versions WHERE app_id = '${BIRCH.appId}';`), "1");
    // Staging registers no asset and submits no pack: a registered asset is a served asset.
    assert.equal(sql("SELECT count(*) FROM atum.look_assets;"), lookAssetsBefore);
    assert.equal(sql("SELECT count(*) FROM atum.look_pack_versions;"), lookVersionsBefore);
    assert.equal(sql(`SELECT count(*) FROM atum.look_assets WHERE sha256 = '${staged.icon.sha256}';`), "0");
    assert.equal(records(BIRCH.appId, "look_pointer").length, 1);
    assert.equal((await ok(stageArgs)).source_draft.replayed, true);
    await refused(
      [...stageArgs.slice(0, 4), "--draft-id", BIRCH.draftId, "--version", "birch-v0+other",
        "--runtime-base-url", "https://birch.example.com", "--config-sha", "5".repeat(64), "--db-url", DB_URL],
      /refused:draft_conflict/u,
    );
    await refused(
      ["stage", "birch", "--registration-file", birchRegFile, "--draft-id", randomUUID(), "--version", "birch-v0+public",
        "--runtime-base-url", "https://birch.example.com", "--config-sha", "5".repeat(64),
        "--icon", resolve(REPO_ROOT, "apps/shell/public/specialists/andy-bot.png"),
        "--staging-dir", resolve(REPO_ROOT, "apps/shell/public/specialists/b5-staging"), "--db-url", DB_URL],
      /refused:staging_dir_public/u,
    );
    assert.equal(existsSync(resolve(REPO_ROOT, "apps/shell/public/specialists/b5-staging")), false);
    const storedDocument = await ok(["document", "get", birchDigest, "--db-url", DB_URL]);
    assert.equal(storedDocument.app_id, BIRCH.appId);
    assert.equal(storedDocument.document.specialist.id, "birch");
    console.log("B5_STAGE_DRAFT_PUT_PRIVATE_ICON_NOTHING_SERVED_OK");

    // =====================================================================================
    // Evidence in the registry, the plan that cites it, and the unsigned rehearsal
    // =====================================================================================
    const evidenceFile = join(scratch, "birch.evidence.md");
    writeFileSync(evidenceFile, "# Birch attestation\n\nConformance run b5-native: passed.\n");
    const evidence = await ok([
      "evidence", "put", "birch", "--app-id", BIRCH.appId, "--record-file", evidenceFile,
      "--operator-label", LABEL, "--db-url", DB_URL,
    ]);
    assert.equal(evidence.evidence_digest, sha256Hex(readFileSync(evidenceFile)));
    assert.equal(evidence.evidence_record, `registry-evidence:${evidence.evidence_digest}`);

    assert.throws(
      () => firstPlanFor(BIRCH, birchReg, {
        config_digest: "6".repeat(64),
        evidence_digest: "7".repeat(64),
        evidence_record: evidence.evidence_record,
      }),
      /evidence/u,
    );
    // `plan` reads the staged draft's document from the registry: birch has no bundled entry,
    // and no repository file is written for it.
    const birchEvidence = {
      config_digest: "6".repeat(64),
      evidence_digest: evidence.evidence_digest,
      evidence_record: evidence.evidence_record,
    };
    const repoFilesBefore = [DEFAULT_REGISTRATIONS_PATH, DEFAULT_APPROVALS_PATH].map((path) => sha256Hex(readFileSync(path)));
    const firstConfigPath = join(scratch, "birch-first.config.json");
    writeFileSync(firstConfigPath, JSON.stringify({ source_draft_id: BIRCH.draftId, ...firstInputsFor(BIRCH, birchEvidence) }));
    const planPath = join(scratch, "birch-first.plan.json");
    const planArgs = [
      "plan", "birch", "--first", "--first-config", firstConfigPath, "--tag", "first", "--date", "20261214",
      "--successor-id", BIRCH.versionId, "--out", planPath, "--operator-label", LABEL, "--db-url", DB_URL,
    ];
    await refused(["plan", "birch", "--first", "--first-config", firstConfigPath, "--out", planPath], /unknown_app/u, { env: { DATABASE_URL: "" } });
    const planned = await ok(planArgs);
    assert.equal(planned.registry_plan_record.recorded, true);
    assert.deepEqual(planned.registry_documents, { candidate: birchDigest });
    assert.deepEqual({ kind: planned.evidence_reference.kind, resolved: planned.evidence_reference.resolved }, { kind: "registry", resolved: true });
    const planText = readFileSync(planPath, "utf8");
    const planSha = sha256Hex(planText);
    assert.equal(planned.plan_sha256, planSha);
    const birchPlan = JSON.parse(planText);
    assert.deepEqual(birchPlan, firstPlanFor(BIRCH, birchReg, birchEvidence));
    assert.deepEqual(
      [DEFAULT_REGISTRATIONS_PATH, DEFAULT_APPROVALS_PATH].map((path) => sha256Hex(readFileSync(path))),
      repoFilesBefore,
    );
    await refused(planArgs, /plan_exists_immutable/u);
    const rehearsalPath = join(scratch, "birch-first.rehearsal.json");
    const receiptPath = join(scratch, "birch-first.receipt.json");
    const journalPath = join(scratch, "birch-first.operations.json");
    const sidecarPath = join(scratch, "birch-first.approval.json");
    const confirm = `birch@${birchDigest.slice(0, 12)}`;
    const rehearse = (op, extra = []) => [
      "rehearse", planPath, "--op", op, "--db-url", DB_URL, "--local-template-db-url", TEMPLATE_DB_URL,
      "--out", rehearsalPath, "--operator-label", LABEL, ...extra,
    ];
    const activate = (extra = []) => [
      "activate", planPath, "--confirm", confirm, "--db-url", DB_URL, "--receipt", receiptPath,
      "--rehearsal", rehearsalPath, "--operator-label", LABEL, ...servingFlags, ...extra,
    ];

    // A plan whose reference names no stored record does not rehearse.
    const strayPlan = firstPlanFor(BIRCH, birchReg, {
      config_digest: "6".repeat(64),
      evidence_digest: "7".repeat(64),
      evidence_record: `registry-evidence:${"7".repeat(64)}`,
    });
    const strayPath = join(scratch, "birch-stray.plan.json");
    writeFileSync(strayPath, `${JSON.stringify(strayPlan, null, 2)}\n`);
    await refused(
      ["rehearse", strayPath, "--op", "activate", "--db-url", DB_URL, "--local-template-db-url", TEMPLATE_DB_URL],
      /evidence_reference_unresolved/u,
    );

    const unsigned = (await ok(rehearse("activate"))).rehearsal;
    assert.equal(unsigned.transition, "first_activate");
    assert.equal(unsigned.plan_sha256, planSha);
    assert.equal(unsigned.registry.signed, false);
    assert.equal(unsigned.production_result.registry.signed, false);
    assert.equal(unsigned.production_result.registry.declarations.app_version_id, BIRCH.versionId);
    assert.equal(unsigned.registry.next_generation, 1);
    assert.equal(unsigned.registry.successor_approval_id, null);
    assert.deepEqual(
      { kind: unsigned.registry.evidence_reference.kind, resolved: unsigned.registry.evidence_reference.resolved },
      { kind: "registry", resolved: true },
    );
    assert.deepEqual(unsigned.rollback_tree_check, { passed: true, registry_only: true, plan_sha256: planSha });
    assert.equal(unsigned.rollback_proof.final_command_tag, "ROLLBACK");
    assert.equal(unsigned.rollback_proof.fresh_connection_fingerprint_equal, true);
    assert.equal(unsigned.rollback_proof.successor_absent_on_insert, true);
    assert.equal(unsigned.local_sequence.passed, true);
    assert.deepEqual(unsigned.local_sequence.transitions, [
      "first_activate", "already_first_activated", "first_rollback", "already_first_rolled_back", "first_reactivate",
    ]);
    assert.equal(records(BIRCH.appId, "plan").length, 1);
    assert.equal(records(BIRCH.appId, "plan")[0].plan_sha256, planSha);
    assert.equal(records(BIRCH.appId, "plan")[0].body.source_draft_id, BIRCH.draftId);
    assert.equal(records(BIRCH.appId, "rehearsal")[0].body.signed, false);

    // The same unsigned run cannot be committed, by the tool or around it.
    assert.throws(
      () => runBoundSql({ dbUrl: DB_URL, plan: birchPlan, expectTransition: "first_activate", mode: "commit", planSha256: planSha, registry: null }),
      /unsigned_plan_cannot_commit/u,
    );
    await refused(activate(["--trust", trustAB]), /approval_required/u, { env: servingEnv });
    assert.equal(approvals(BIRCH.appId).length, 0);
    assert.equal(records(BIRCH.appId, "receipt").length, 0);
    assert.equal(records(BIRCH.appId, "unsigned_rehearsal").length, 0);
    assert.equal(pin(BIRCH.appId), "disabled|NULL");
    assert.equal(sql(`SELECT count(*) FROM atum.app_versions WHERE app_id = '${BIRCH.appId}';`), "1");
    console.log("B5_UNSIGNED_REHEARSAL_PASSES_AND_CANNOT_COMMIT_OK");

    // =====================================================================================
    // Sign: offline, beside the plan, and the plan is never written
    // =====================================================================================
    const planBytesBefore = readFileSync(planPath);
    const planStatBefore = statSync(planPath);
    await refused(
      ["sign", planPath, ...signFlags(keyA, "b5-a", "ops-ada"), "--reviewer", "ops-ada"],
      /refused:signer_is_reviewer/u,
    );
    await refused(["sign", planPath, ...signFlags(keyA, "b5-a", "ops-ada")], /refused:icon_required/u);
    const signed = await ok(["sign", planPath, "--icon-file", staged.icon.file, ...signFlags(keyA, "b5-a", "ops-ada"), "--reviewer", "ops-lin"]);
    assert.equal(signed.sidecar_path, sidecarPath);
    assert.equal(signed.plan_sha256, planSha);
    assert.equal(signed.statement.generation, 1);
    assert.equal(signed.statement.supersedes, null);
    assert.equal(signed.statement.review_digest, planSha);
    assert.equal(signed.statement.app_version_id, BIRCH.versionId);
    assert.equal(signed.statement.manifest_digest, birchDigest);
    assert.equal(signed.statement.declarations_digest, declarationsDigest(unsigned.production_result.registry.declarations));
    assert.ok(readFileSync(planPath).equals(planBytesBefore));
    assert.equal(sha256Hex(readFileSync(planPath)), planSha);
    assert.equal(statSync(planPath).mtimeMs, planStatBefore.mtimeMs);
    assert.equal(statSync(planPath).ino, planStatBefore.ino);
    const sidecar = readSidecar(sidecarPath);
    assert.equal(sidecar.plan_sha256, planSha);
    assert.doesNotMatch(readFileSync(sidecarPath, "utf8"), /PRIVATE KEY/u);
    assert.equal(approvals(BIRCH.appId).length, 0);
    console.log("B5_SIGN_OFFLINE_PLAN_BYTES_AND_HASH_IDENTICAL_OK");

    const iconApproval = { dbUrl: DB_URL, appId: BIRCH.appId, slug: "birch", sidecarPath,
      trust: loadTrustConfig({ path: trustAB }).config, iconFile: staged.icon.file, operatorLabel: LABEL };
    await assert.rejects(publishIcon({ ...iconApproval, upload: assert.fail }), /refused:icon_rehearsal_required/u);

    // The signed rehearsal binds inside the rolled-back transaction and leaves no approval.
    await refused(rehearse("activate", ["--trust", trustB]), /approval_refused:registry_key_unknown/u);
    const signedRehearsal = (await ok(rehearse("activate", ["--trust", trustAB]))).rehearsal;
    assert.equal(signedRehearsal.registry.signed, true);
    assert.equal(signedRehearsal.registry.approval_key_id, "b5-a");
    assert.equal(signedRehearsal.production_result.registry.signed, true);
    assert.equal(approvals(BIRCH.appId).length, 0);
    assert.equal(records(BIRCH.appId, "receipt").length, 0);

    // =====================================================================================
    // Failure before commit, and a chain that moved: no approval row survives either
    // =====================================================================================
    const signingKeyA = loadSigningKey(keyA);
    const birchTuple = planSuccessorTuple(birchPlan, signed.statement.declarations_digest);
    const forge = (fields) => {
      const statement = buildApprovalStatement({
        environment: ENVIRONMENT, project: PROJECT, keyId: "b5-a", signer: "ops-ada", origin: "operator",
        tuple: birchTuple, generation: 1, supersedes: null, reviewDigest: planSha, ...fields,
      });
      return { operationId: randomUUID(), operatorLabel: LABEL, statement, signature: signApprovalStatement(statement, signingKeyA) };
    };
    const attempt = (registry, mode) => runBoundSql({
      dbUrl: DB_URL, plan: birchPlan, expectTransition: "first_activate", mode, planSha256: planSha, registry,
    });
    // An operator statement that reviews some other plan: the approval binds, the pin moves, then
    // the receipt append refuses the operation, and the transaction takes all of it back.
    assert.throws(
      () => attempt(forge({ reviewDigest: "9".repeat(64) }), "commit"),
      /refused:operation_conflict[\s\S]*app_promotion_record_append/u,
    );
    assert.equal(approvals(BIRCH.appId).length, 0);
    assert.equal(pin(BIRCH.appId), "disabled|NULL");
    // Predecessor drift: a statement signed against a chain that is no longer the chain.
    assert.throws(() => attempt(forge({ generation: 2 }), "commit"), /refused:approval_generation/u);
    assert.throws(() => attempt(forge({ supersedes: randomUUID() }), "commit"), /refused:approval_supersedes/u);
    assert.throws(
      () => attempt(forge({ tuple: { ...birchTuple, config_digest: "8".repeat(64) } }), "commit"),
      /refused:approval_mismatch:config_digest/u,
    );
    // The declarations digest is the one field SQL cannot recompute. The tool compares it with
    // the unsigned plan before executing the signed rollback pass.
    const forgedDeclarations = forge({ tuple: { ...birchTuple, declarations_digest: "8".repeat(64) } });
    const forgedSidecarPath = join(scratch, "birch-first.forged.approval.json");
    writeFileSync(forgedSidecarPath, JSON.stringify(buildSidecar({
      planSha256: planSha, statement: forgedDeclarations.statement, signature: forgedDeclarations.signature,
    })));
    await refused(
      rehearse("activate", ["--approval", forgedSidecarPath, "--trust", trustAB, "--sql-readback", join(scratch, "must-not-read.sql"),
        "--out", join(scratch, "birch-first.forged.rehearsal.json")]),
      /approval_refused:registry_statement_mismatch:tuple_mismatch:declarations_digest/u,
    );
    assert.equal(existsSync(join(scratch, "birch-first.forged.rehearsal.json")), false);
    assert.equal(approvals(BIRCH.appId).length, 0);
    assert.equal(records(BIRCH.appId, "receipt").length, 0);
    assert.equal(sql(`SELECT count(*) FROM atum.app_versions WHERE app_id = '${BIRCH.appId}';`), "1");
    // The tool refuses the same statements before any transaction: its local check sees them first.
    assert.throws(
      () => resolveRegistryExecution({
        dbUrl: DB_URL, plan: birchPlan, planSha256: planSha, transition: "first_activate", operationId: randomUUID(),
        sidecar: { ...sidecar, ...forge({ reviewDigest: "9".repeat(64) }) },
        trust: loadTrustConfig({ path: trustAB }).config,
      }),
      /review_digest/u,
    );
    console.log("B5_FAILURE_BEFORE_COMMIT_AND_PREDECESSOR_DRIFT_LEAVE_ZERO_APPROVALS_OK");

    // =====================================================================================
    // First activation of an app with no bundled entry: readiness, then the bind
    // =====================================================================================
    serving.catalog = [{
      app: "birch", app_id: BIRCH.appId, app_version_id: BIRCH.versionId, manifest_digest: birchDigest, availability: "available",
    }];
    serving.readiness = readinessFor(trustAB);
    await refused(activate(["--trust", trustAB]), /refused:icon_not_published/u, { env: servingEnv });
    await assert.rejects(publishIcon({ ...iconApproval, iconFile: birchRegFile, upload: assert.fail }), /refused:icon_digest_mismatch/u);
    // Publication is its own step, after review: the store write, then asset and approval together.
    // The store write is a stand-in here; the upload to Supabase Storage is not exercised natively.
    const uploads = [];
    const publication = await publishIcon({
      ...iconApproval,
      upload: async ({ sha256, bytes, mime }) => { uploads.push([sha256, bytes.byteLength, mime]); },
    });
    assert.deepEqual(uploads, [[staged.icon.sha256, staged.icon.bytes, "image/png"]]);
    assert.equal(publication.approved.approved, true);
    assert.deepEqual(publication.look_assets_exist.map((asset) => [asset.sha256, asset.approvals]), [
      [staged.icon.sha256, [{ publisher_kind: "app", app_id: BIRCH.appId }]],
    ]);
    assert.equal(
      sql(`SELECT authenticated_actor || '|' || operator_label FROM atum_private.app_registry_actions
           WHERE app_id = '${BIRCH.appId}' AND action = 'icon_approve';`),
      `postgres|${LABEL}`,
    );
    const republished = await publishIcon({
      ...iconApproval, operationId: publication.operation_id,
      upload: async () => {},
    });
    assert.equal(republished.approved.replayed, true);
    console.log("B5_PUBLISH_ICON_APPROVES_ASSET_AFTER_STAGING_OK");

    serving.readiness = readinessFor(trustAB, { mode: "shadow" });
    await refused(activate(["--trust", trustAB]), /registry_readiness_refused: mode: serving shadow/u, { env: servingEnv });
    serving.readiness = readinessFor(trustB);
    await refused(activate(["--trust", trustAB]), /registry_readiness_refused: key_id: b5-a is not trusted/u, { env: servingEnv });
    serving.readiness = readinessFor(trustAB, { project: "another-project" });
    await refused(activate(["--trust", trustAB]), /registry_readiness_refused: project/u, { env: servingEnv });
    serving.readiness = readinessFor(trustAB);
    await refused(activate(["--trust", trustAB]), /registry_readiness_auth_missing/u, { env: { ATUM_CATALOG_AUTH_TOKEN: CATALOG_TOKEN } });
    assert.equal(approvals(BIRCH.appId).length, 0);
    assert.equal(pin(BIRCH.appId), "disabled|NULL");

    const activated = await ok(activate(["--trust", trustAB]), { env: servingEnv });
    assert.equal(activated.ok, true);
    assert.equal(activated.live_verified, true);
    assert.equal(activated.entry.transition, "first_activate");
    assert.equal(activated.entry.written, true);
    assert.equal(activated.entry.shell_proof.kind, "registry_readiness");
    assert.equal(activated.entry.result.registry.signed, true);
    const op1 = activated.operation_id;
    assert.equal(pin(BIRCH.appId), `active|${BIRCH.versionId}`);
    const generation1 = approvals(BIRCH.appId);
    assert.equal(generation1.length, 1);
    assert.deepEqual(
      { generation: generation1[0].generation, key: generation1[0].key_id, version: generation1[0].app_version_id,
        operation: generation1[0].operation_id, sha: generation1[0].statement_sha256, supersedes: generation1[0].supersedes },
      { generation: 1, key: "b5-a", version: BIRCH.versionId, operation: op1, sha: sidecar.statement_sha256, supersedes: null },
    );
    const receipt1 = records(BIRCH.appId, "receipt");
    assert.equal(receipt1.length, 1);
    assert.equal(receipt1[0].operation_id, op1);
    assert.equal(receipt1[0].plan_sha256, planSha);
    assert.deepEqual(
      { from: receipt1[0].body.from_state, to: receipt1[0].body.to_state, approval: receipt1[0].body.approval_id },
      { from: "absent", to: "live", approval: generation1[0].approval_id },
    );
    assert.equal(records(BIRCH.appId, "unsigned_rehearsal").length, 0);
    const journal1 = JSON.parse(readFileSync(journalPath, "utf8"));
    assert.equal(journal1.plan_sha256, planSha);
    assert.deepEqual(journal1.operations.map((entry) => [entry.operation_id, entry.verb, entry.committed]), [[op1, "apply", true]]);
    // The version came from the staged draft through the body, with no fixture row.
    assert.equal(
      sql(`SELECT string_agg(status, ',' ORDER BY id) FROM atum.app_versions WHERE app_id = '${BIRCH.appId}';`),
      "draft,approved",
    );
    console.log("B5_FIRST_ACTIVATION_STAGED_DRAFT_READINESS_AND_BIND_OK");

    // =====================================================================================
    // Recovery 1: lost acknowledgement. A re-sign in between changes nothing a retry does.
    // =====================================================================================
    const sidecar2 = join(scratch, "birch-first.gen2.approval.json");
    const resigned2 = await ok([
      "sign", planPath, ...signFlags(keyA, "b5-a", "ops-ada"), "--db-url", DB_URL, "--out", sidecar2,
    ]);
    assert.equal(resigned2.statement.generation, 2);
    assert.equal(resigned2.statement.supersedes, generation1[0].approval_id);
    assert.ok(readFileSync(planPath).equals(planBytesBefore));
    const bound2 = (await ok([
      "resign", planPath, "--approval", sidecar2, "--trust", trustAB, "--operator-label", LABEL, "--db-url", DB_URL,
    ])).approval;
    assert.deepEqual(
      { generation: bound2.generation, supersedes: bound2.supersedes, replayed: bound2.replayed, moved: bound2.pin_moved, pin: bound2.active_version_id },
      { generation: 2, supersedes: generation1[0].approval_id, replayed: false, moved: false, pin: BIRCH.versionId },
    );
    assert.equal((await ok([
      "resign", planPath, "--approval", sidecar2, "--trust", trustAB, "--db-url", DB_URL,
    ])).approval.replayed, true);
    assert.equal(approvals(BIRCH.appId).length, 2);

    rmSync(receiptPath);
    const countsBeforeReplay = registryCounts();
    // The replay passes no trust and finds the first, now superseded, sidecar beside the plan.
    const journalBefore = readFileSync(journalPath);
    const replay = await ok(activate(["--sql-readback", join(scratch, "must-not-read.sql"), "--look", "must-not-publish"]));
    assert.equal(replay.operation_id, op1);
    assert.equal(replay.registry_receipt.id, receipt1[0].id);
    assert.equal(replay.registry_receipt.operation_id, op1);
    assert.equal(replay.entry, undefined);
    assert.equal(replay.live_verified, null);
    assert.equal(existsSync(receiptPath), false);
    assert.deepEqual(readFileSync(journalPath), journalBefore);
    assert.equal(registryCounts(), countsBeforeReplay);
    assert.equal(pin(BIRCH.appId), `active|${BIRCH.versionId}`);
    console.log("B5_RECOVERY_LOST_ACK_RETURNS_RECORDED_RECEIPT_WRITES_NOTHING_OK");

    // =====================================================================================
    // Recovery 4: the same operation id with a different plan
    // =====================================================================================
    const otherPlanPath = join(scratch, "birch-other.plan.json");
    const otherPlanText = JSON.stringify(birchPlan);
    writeFileSync(otherPlanPath, otherPlanText);
    const conflict = await refused(
      ["activate", otherPlanPath, "--confirm", confirm, "--db-url", DB_URL, "--operation", op1, ...servingFlags],
      /refused:operation_conflict/u,
      { env: servingEnv },
    );
    assert.doesNotMatch(conflict.stdout, /"ok": true/u);
    assert.throws(
      () => runBoundSql({
        dbUrl: DB_URL, plan: birchPlan, expectTransition: "first_rollback", mode: "rollback",
        planSha256: sha256Hex(otherPlanText), registry: { operationId: op1, operatorLabel: LABEL },
      }),
      /refused:operation_conflict/u,
    );
    assert.equal(registryCounts(), countsBeforeReplay);
    console.log("B5_RECOVERY_SAME_OPERATION_DIFFERENT_PLAN_CONFLICT_OK");

    // =====================================================================================
    // Rollback of an app with no bundled entry (F-4)
    // =====================================================================================
    const rollbackRehearsal = (await ok(rehearse("rollback", ["--trust", trustAB]))).rehearsal;
    assert.equal(rollbackRehearsal.transition, "first_rollback");
    assert.equal(rollbackRehearsal.rollback_tree_check.registry_only, true);
    const rollback = (extra = []) => [
      "rollback", planPath, "--confirm", confirm, "--db-url", DB_URL, "--receipt", receiptPath,
      "--rehearsal", rehearsalPath, "--operator-label", LABEL, ...servingFlags, ...extra,
    ];
    serving.catalog = [];
    const readinessBeforeRollback = serving.readinessRequests;
    const rolledBack = await ok(rollback(), { env: servingEnv });
    assert.equal(rolledBack.entry.transition, "first_rollback");
    assert.equal(rolledBack.entry.written, true);
    assert.deepEqual(rolledBack.entry.shell_proof, { registry_only: true, readiness: "not_required" });
    assert.equal(serving.readinessRequests, readinessBeforeRollback);
    const op2 = rolledBack.operation_id;
    assert.notEqual(op2, op1);
    assert.equal(pin(BIRCH.appId), "disabled|NULL");
    const receipt2 = records(BIRCH.appId, "receipt").at(-1);
    assert.deepEqual(
      { operation: receipt2.operation_id, from: receipt2.body.from_state, to: receipt2.body.to_state, plan: receipt2.plan_sha256 },
      { operation: op2, from: "live", to: "rolled_back", plan: planSha },
    );
    console.log("B5_ROLLBACK_APP_WITH_NO_BUNDLED_ENTRY_OK");

    // =====================================================================================
    // Recovery 3: a reactivation that reuses the original operation id
    // =====================================================================================
    serving.catalog = [{
      app: "birch", app_id: BIRCH.appId, app_version_id: BIRCH.versionId, manifest_digest: birchDigest, availability: "available",
    }];
    const countsBeforeReuse = registryCounts();
    await refused(activate(["--approval", sidecar2, "--trust", trustAB]), /refused:operation_reused/u, { env: servingEnv });
    assert.throws(
      () => runBoundSql({
        dbUrl: DB_URL, plan: birchPlan, expectTransition: "first_reactivate", mode: "commit", planSha256: planSha,
        registry: { operationId: op1, operatorLabel: LABEL, currentSha256: readSidecar(sidecar2).statement_sha256 },
      }),
      /refused:operation_reused/u,
    );
    await refused(
      rollback(["--new-operation"]),
      /new_operation_refused: --new-operation starts a new act and needs this plan's last receipt to show live; it shows rolled_back/u,
      { env: servingEnv },
    );
    assert.equal(registryCounts(), countsBeforeReuse);
    assert.equal(pin(BIRCH.appId), "disabled|NULL");
    console.log("B5_RECOVERY_REACTIVATION_REUSING_OPERATION_ID_REFUSED_OK");

    // =====================================================================================
    // Recovery 2: reactivation after the signing key is retired
    // =====================================================================================
    const auditBlocked = await cli(["keys", "audit", "--retiring", "b5-a", "--db-url", DB_URL]);
    assert.equal(auditBlocked.status, 1);
    const blocked = JSON.parse(auditBlocked.stdout);
    assert.equal(blocked.ok, false);
    assert.deepEqual(
      blocked.audit.blocking.map((tuple) => [tuple.slug, tuple.app_version_id, tuple.role, tuple.generation]),
      [["birch", BIRCH.versionId, "rollback", 2]],
    );
    // Key A is gone from the trust configuration. Its sidecar no longer reactivates.
    serving.readiness = readinessFor(trustB);
    await refused(rehearse("activate", ["--approval", sidecar2, "--trust", trustB]), /approval_refused:registry_key_unknown/u);
    assert.throws(
      () => resolveRegistryExecution({
        dbUrl: DB_URL, plan: birchPlan, planSha256: planSha, transition: "first_reactivate", operationId: randomUUID(),
        sidecar: readSidecar(sidecar2), trust: loadTrustConfig({ path: trustB }).config,
      }),
      /approval_refused:registry_key_unknown/u,
    );
    const sidecar3 = join(scratch, "birch-first.gen3.approval.json");
    const signed3 = await ok(["sign", planPath, ...signFlags(keyB, "b5-b", "ops-lin"), "--db-url", DB_URL, "--out", sidecar3]);
    assert.equal(signed3.statement.generation, 3);
    assert.equal(signed3.key_id, "b5-b");
    // A retired key cannot bind a new generation either.
    const stale = join(scratch, "birch-first.stale.approval.json");
    await ok(["sign", planPath, ...signFlags(keyA, "b5-a", "ops-ada"), "--db-url", DB_URL, "--out", stale]);
    await refused(["resign", planPath, "--approval", stale, "--trust", trustB, "--db-url", DB_URL], /approval_refused:registry_key_unknown/u);
    const bound3 = (await ok(["resign", planPath, "--approval", sidecar3, "--trust", trustB, "--db-url", DB_URL])).approval;
    assert.deepEqual({ generation: bound3.generation, key: bound3.key_id, pin: bound3.active_version_id }, { generation: 3, key: "b5-b", pin: null });
    const auditClear = await ok(["keys", "audit", "--retiring", "b5-a", "--db-url", DB_URL]);
    assert.equal(auditClear.audit.removable, true);
    assert.deepEqual(Object.keys(auditClear.audit.by_key), ["b5-b"]);

    const reactivationRehearsal = (await ok(rehearse("activate", ["--approval", sidecar3, "--trust", trustB]))).rehearsal;
    assert.equal(reactivationRehearsal.transition, "first_reactivate");
    assert.equal(reactivationRehearsal.registry.signed, true);
    // The superseded generation is refused even by a deployment that still trusted its key.
    await refused(
      activate(["--new-operation", "--approval", sidecar2, "--trust", trustAB]),
      /refused:approval_not_current/u,
      { env: servingEnv },
    );
    const reactivated = await ok(activate(["--new-operation", "--approval", sidecar3, "--trust", trustB]), { env: servingEnv });
    assert.equal(reactivated.entry.transition, "first_reactivate");
    assert.equal(reactivated.entry.written, true);
    const op3 = reactivated.operation_id;
    assert.ok(op3 !== op1 && op3 !== op2);
    await refused(activate(["--operation", op1]), /refused:operation_reused/u);
    assert.equal(pin(BIRCH.appId), `active|${BIRCH.versionId}`);
    const receipt3 = records(BIRCH.appId, "receipt").at(-1);
    assert.deepEqual(
      { operation: receipt3.operation_id, from: receipt3.body.from_state, to: receipt3.body.to_state, approval: receipt3.body.approval_id },
      { operation: op3, from: "rolled_back", to: "live", approval: bound3.approval_id },
    );
    assert.equal(approvals(BIRCH.appId).length, 3);
    const journal3 = JSON.parse(readFileSync(journalPath, "utf8"));
    assert.deepEqual(
      journal3.operations.map((entry) => [entry.operation_id, entry.verb, entry.committed === true, entry.fresh_for ?? null]),
      [[op1, "apply", true, null], [op2, "rollback", true, null], [op3, "apply", true, "rolled_back"]],
    );
    console.log("B5_RECOVERY_REACTIVATION_AFTER_KEY_RETIREMENT_FRESH_OPERATION_OK");

    // =====================================================================================
    // Withdrawal, and re-approval as a new generation
    // =====================================================================================
    const withdrawn = await ok(["withdraw", bound3.approval_id, "--pause", "--reason", "b5 seam withdrawal", "--operator-label", LABEL, "--db-url", DB_URL]);
    assert.equal(withdrawn.ok, true);
    assert.ok(readRegistryVersion({ dbUrl: DB_URL, versionId: BIRCH.versionId }).approval.withdrawal);
    // A withdrawal moves no pin. Roll back, then try to return on the withdrawn approval.
    assert.equal(pin(BIRCH.appId), `active|${BIRCH.versionId}`);
    const libraryRun = (transition, registry, mode = "commit") => runBoundSql({
      dbUrl: DB_URL, plan: birchPlan, expectTransition: transition, mode, planSha256: planSha, registry,
    });
    libraryRun("first_rollback", { operationId: randomUUID(), operatorLabel: LABEL });
    assert.equal(pin(BIRCH.appId), "disabled|NULL");
    const trustBConfig = loadTrustConfig({ path: trustB }).config;
    const resolveReactivation = (path) => resolveRegistryExecution({
      dbUrl: DB_URL, plan: birchPlan, planSha256: planSha, transition: "first_reactivate",
      operationId: randomUUID(), operatorLabel: LABEL, sidecar: readSidecar(path), trust: trustBConfig,
    });
    assert.throws(() => resolveReactivation(sidecar3), /refused:approval_withdrawn/u);
    assert.throws(
      () => libraryRun("first_reactivate", {
        operationId: randomUUID(), operatorLabel: LABEL, currentSha256: readSidecar(sidecar3).statement_sha256,
      }),
      /refused:approval_withdrawn/u,
    );
    assert.equal(pin(BIRCH.appId), "disabled|NULL");
    const sidecar4 = join(scratch, "birch-first.gen4.approval.json");
    const signed4 = await ok(["sign", planPath, ...signFlags(keyB, "b5-b", "ops-lin"), "--db-url", DB_URL, "--out", sidecar4]);
    assert.deepEqual({ generation: signed4.statement.generation, supersedes: signed4.statement.supersedes }, { generation: 4, supersedes: bound3.approval_id });
    const bound4 = (await ok(["resign", planPath, "--approval", sidecar4, "--trust", trustB, "--db-url", DB_URL])).approval;
    assert.equal(bound4.generation, 4);
    assert.equal(readRegistryVersion({ dbUrl: DB_URL, versionId: BIRCH.versionId }).approval.withdrawal ?? null, null);
    const reapproved = resolveReactivation(sidecar4);
    assert.equal(reapproved.material, "sidecar_current");
    const returned = libraryRun("first_reactivate", reapproved);
    assert.equal(returned.result.written, true);
    assert.equal(returned.result.registry.approval_id, bound4.approval_id);
    assert.equal(pin(BIRCH.appId), `active|${BIRCH.versionId}`);
    console.log("B5_WITHDRAWAL_THEN_REAPPROVAL_AS_NEW_GENERATION_OK");

    // =====================================================================================
    // Successor promotion binds; its rollback re-pins a predecessor with no bundled entry
    // =====================================================================================
    const birchRegV2 = registrationFor(BIRCH, "Birch assistant, second edition");
    const birchDigestV2 = appRegistrationDigest(birchRegV2);
    assert.notEqual(birchDigestV2, birchDigest);
    const birchRegV2File = join(scratch, "birch-v2.registration.json");
    writeFileSync(birchRegV2File, `${JSON.stringify(birchRegV2, null, 2)}\n`);
    const documentV2 = await ok(["document", "put", "birch", "--registration-file", birchRegV2File, "--operator-label", LABEL, "--db-url", DB_URL]);
    assert.equal(documentV2.document.manifest_digest, birchDigestV2);
    const successorPath = join(scratch, "birch-second.plan.json");
    const successorPlanArgs = (digest) => [
      "plan", "birch", "--document", digest, "--tag", "second", "--date", "20261214",
      "--successor-id", BIRCH.successorId, "--launch", "absent", "--no-panel", "--provider-unchanged",
      "--evidence-record", "docs/operations/app-registration.md", "--out", successorPath, "--db-url", DB_URL,
    ];
    await refused(successorPlanArgs("8".repeat(64)), /registry_document_missing/u);
    const plannedSuccessor = await ok(successorPlanArgs(birchDigestV2));
    assert.deepEqual(plannedSuccessor.registry_documents, { current: birchDigest, candidate: birchDigestV2 });
    const successorText = readFileSync(successorPath, "utf8");
    const successorSha = sha256Hex(successorText);
    const successorPlan = JSON.parse(successorText);
    assert.deepEqual(successorPlan, buildPromotionPlan({
      slug: "birch",
      currentRegistration: birchReg,
      candidateRegistration: birchRegV2,
      readback: runReadback({ dbUrl: DB_URL, appId: BIRCH.appId, slug: "birch" }),
      tag: "second",
      dateYyyymmdd: "20261214",
      successorVersionId: BIRCH.successorId,
      launchMode: "absent",
      noPanel: true,
      providerUnchanged: true,
      evidenceRecord: "docs/operations/app-registration.md",
      sqlBodySha256: fileSha256Hex(DEFAULT_SQL_BODY_PATH),
    }).plan);
    assert.deepEqual(
      [DEFAULT_REGISTRATIONS_PATH, DEFAULT_APPROVALS_PATH].map((path) => sha256Hex(readFileSync(path))),
      repoFilesBefore,
    );
    const successorRehearsalPath = join(scratch, "birch-second.rehearsal.json");
    const successorReceiptPath = join(scratch, "birch-second.receipt.json");
    const successorRehearse = (op, extra = []) => [
      "rehearse", successorPath, "--op", op, "--db-url", DB_URL, "--local-template-db-url", TEMPLATE_DB_URL,
      "--out", successorRehearsalPath, "--trust", trustB, ...extra,
    ];
    const unsignedSuccessor = (await ok(successorRehearse("promote"))).rehearsal;
    assert.equal(unsignedSuccessor.transition, "promote_insert");
    assert.equal(unsignedSuccessor.registry.signed, false);
    assert.equal(unsignedSuccessor.registry.next_generation, 5);
    assert.equal(unsignedSuccessor.registry.outgoing_approval_current, true);
    assert.equal(unsignedSuccessor.registry.evidence_reference.kind, "repository");
    assert.equal(unsignedSuccessor.rollback_tree_check.registry_only, true);
    const signedSuccessor = await ok(["sign", successorPath, ...signFlags(keyB, "b5-b", "ops-lin"), "--reviewer", "ops-ada"]);
    assert.deepEqual(
      { generation: signedSuccessor.statement.generation, supersedes: signedSuccessor.statement.supersedes, version: signedSuccessor.statement.app_version_id },
      { generation: 5, supersedes: null, version: BIRCH.successorId },
    );
    assert.equal(sha256Hex(readFileSync(successorPath)), successorSha);
    const confirmV2 = `birch@${birchDigestV2.slice(0, 12)}`;
    serving.catalog = [{
      app: "birch", app_id: BIRCH.appId, app_version_id: BIRCH.successorId, manifest_digest: birchDigestV2, availability: "available",
    }];
    assert.equal((await ok(successorRehearse("promote"))).rehearsal.registry.signed, true);
    const promoted = await ok(
      ["apply", successorPath, "--confirm", confirmV2, "--db-url", DB_URL, "--receipt", successorReceiptPath,
        "--rehearsal", successorRehearsalPath, "--trust", trustB, "--operator-label", LABEL, ...servingFlags],
      { env: servingEnv },
    );
    assert.equal(promoted.entry.transition, "promote_insert");
    assert.equal(promoted.entry.shell_proof.kind, "registry_readiness");
    assert.equal(pin(BIRCH.appId), `active|${BIRCH.successorId}`);
    const generation5 = approvals(BIRCH.appId).at(-1);
    assert.deepEqual(
      { generation: generation5.generation, version: generation5.app_version_id, operation: generation5.operation_id, key: generation5.key_id },
      { generation: 5, version: BIRCH.successorId, operation: promoted.operation_id, key: "b5-b" },
    );
    const successorReceipt = records(BIRCH.appId, "receipt").at(-1);
    assert.deepEqual(
      { plan: successorReceipt.plan_sha256, from: successorReceipt.body.from_state, to: successorReceipt.body.to_state },
      { plan: successorSha, from: "absent", to: "live" },
    );

    // Rollback: the target is the predecessor, whose stored current approval is verified first.
    const successorRollbackRehearsal = (await ok(successorRehearse("rollback"))).rehearsal;
    assert.equal(successorRollbackRehearsal.transition, "rollback_repin");
    assert.equal(successorRollbackRehearsal.registry.signed, true);
    serving.catalog = [{
      app: "birch", app_id: BIRCH.appId, app_version_id: BIRCH.versionId, manifest_digest: birchDigest, availability: "available",
    }];
    const successorRollback = (extra = []) => [
      "rollback", successorPath, "--confirm", confirm, "--db-url", DB_URL, "--receipt", successorReceiptPath,
      "--rehearsal", successorRehearsalPath, "--operator-label", LABEL, ...servingFlags, ...extra,
    ];
    await refused(successorRollback(["--trust", trustFile("trust-a.json", [publicA])]), /approval_refused:registry_key_unknown/u, { env: servingEnv });
    serving.readiness = readinessFor(trustB, { mode: "shadow" });
    await refused(successorRollback(["--trust", trustB]), /registry_readiness_refused: mode: serving shadow/u, { env: servingEnv });
    assert.equal(pin(BIRCH.appId), `active|${BIRCH.successorId}`);
    serving.readiness = readinessFor(trustB);
    const repinned = await ok(successorRollback(["--trust", trustB]), { env: servingEnv });
    assert.equal(repinned.entry.transition, "rollback_repin");
    assert.equal(repinned.entry.written, true);
    assert.equal(repinned.entry.shell_proof.kind, "registry_readiness");
    assert.equal(repinned.entry.result.registry.approval_id, bound4.approval_id);
    assert.equal(pin(BIRCH.appId), `active|${BIRCH.versionId}`);
    const repinReceipt = records(BIRCH.appId, "receipt").at(-1);
    assert.deepEqual(
      { plan: repinReceipt.plan_sha256, from: repinReceipt.body.from_state, to: repinReceipt.body.to_state },
      { plan: successorSha, from: "live", to: "rolled_back" },
    );
    assert.equal(approvals(BIRCH.appId).length, 5);
    console.log("B5_SUCCESSOR_PROMOTION_BIND_AND_REGISTRY_ONLY_ROLLBACK_REPIN_OK");

    // =====================================================================================
    // Backfill: a version promoted before the registry, the reviewed tuples file, two keys
    // =====================================================================================
    sql(`SELECT atum.app_registry_reserve('${LABEL}', '${MOSS.appId}', 'moss', 'Moss');`);
    provisionPrerequisites(MOSS);
    const mossReg = registrationFor(MOSS);
    const mossDigest = appRegistrationDigest(mossReg);
    const mossRegFile = join(scratch, "moss.registration.json");
    writeFileSync(mossRegFile, `${JSON.stringify(mossReg, null, 2)}\n`);
    await ok([
      "stage", "moss", "--registration-file", mossRegFile, "--draft-id", MOSS.draftId, "--version", "moss-v0+draft",
      "--runtime-base-url", "https://moss.example.com", "--config-sha", "5".repeat(64), "--db-url", DB_URL,
    ]);
    const mossPlan = firstPlanFor(MOSS, mossReg, {
      config_digest: "6".repeat(64), evidence_digest: "7".repeat(64), evidence_record: "docs/operations/app-registration.md",
    });
    const mossPlanSha = sha256Hex(JSON.stringify(mossPlan));
    runBoundSql({
      dbUrl: DB_URL, plan: mossPlan, expectTransition: "first_activate", mode: "commit", planSha256: mossPlanSha,
      registry: localRegistryMaterial({
        dbUrl: DB_URL, plan: mossPlan, planSha256: mossPlanSha, expectTransition: "first_activate", runBound: runBoundSql,
      }),
    });
    assert.equal(pin(MOSS.appId), `active|${MOSS.versionId}`);
    // Model a promotion that predates 0651: the version is live and the registry holds no
    // approval and no receipt for it. Only a superuser on this disposable cluster can do this.
    sql(`
      BEGIN;
      SET LOCAL session_replication_role = replica;
      DELETE FROM atum_private.app_promotion_records WHERE app_id = '${MOSS.appId}';
      DELETE FROM atum_private.app_registration_approvals WHERE app_id = '${MOSS.appId}';
      COMMIT;
    `);
    assert.equal(approvals(MOSS.appId).length, 0);
    assert.equal(readRegistryVersion({ dbUrl: DB_URL, versionId: MOSS.versionId }).approval ?? null, null);

    const legacyPath = join(scratch, "legacy-tuples.json");
    const emitted = await ok([
      "legacy-tuples", "--project", PROJECT, "--not-after", "2027-01-31T00:00:00Z", "--out", legacyPath, "--db-url", DB_URL,
    ]);
    assert.equal(emitted.tuples, 2);
    const legacy = JSON.parse(readFileSync(legacyPath, "utf8"));
    assert.equal(legacy.profile, "atum.app-registry-legacy/1");
    assert.deepEqual(legacy.tuples[PROJECT].map((tuple) => [tuple.slug, tuple.app_version_id, tuple.manifest_digest]), [
      ["birch", BIRCH.versionId, birchDigest],
      ["moss", MOSS.versionId, mossDigest],
    ]);
    assert.equal((await ok(["legacy-tuples", "--project", PROJECT, "--check", legacyPath, "--db-url", DB_URL])).differences.length, 0);
    const unreviewedPath = join(scratch, "legacy-tuples.unreviewed.json");
    const unreviewed = structuredClone(legacy);
    unreviewed.tuples[PROJECT][1].declarations_digest = "8".repeat(64);
    writeFileSync(unreviewedPath, JSON.stringify(unreviewed));
    const drifted = await cli(["legacy-tuples", "--project", PROJECT, "--check", unreviewedPath, "--db-url", DB_URL]);
    assert.equal(drifted.status, 1);
    assert.deepEqual(JSON.parse(drifted.stdout).differences, [
      { slug: "moss", app_version_id: MOSS.versionId, difference: "declarations_digest" },
    ]);
    // The committed file carries no invented production tuples.
    const committedLegacy = resolve(REPO_ROOT, "apps/shell/src/lib/app-registry-legacy-tuples.json");
    if (existsSync(committedLegacy)) {
      assert.equal(JSON.stringify(JSON.parse(readFileSync(committedLegacy, "utf8")).tuples).includes(MOSS.versionId), false);
    }

    const backfillFlags = (keyFile, keyId, signer, legacyFile) => [
      "sign", "--version", MOSS.versionId, "--origin", "legacy_backfill", "--db-url", DB_URL,
      ...signFlags(keyFile, keyId, signer), "--legacy-tuples", legacyFile,
    ];
    await refused(
      [...backfillFlags(keyB, "b5-b", "ops-lin", unreviewedPath), "--out", join(scratch, "moss.refused.approval.json")],
      /refused:legacy_tuple_not_reviewed/u,
    );
    assert.equal(existsSync(join(scratch, "moss.refused.approval.json")), false);
    const mossSidecarB = join(scratch, "moss.backfill-b.approval.json");
    const mossSidecarA = join(scratch, "moss.backfill-a.approval.json");
    const backfillB = await ok([...backfillFlags(keyB, "b5-b", "ops-lin", legacyPath), "--out", mossSidecarB]);
    assert.deepEqual(
      { origin: backfillB.statement.origin, review: backfillB.statement.review_digest, generation: backfillB.statement.generation, plan: backfillB.plan_sha256 },
      { origin: "legacy_backfill", review: null, generation: 1, plan: null },
    );
    const backfillA = await ok([...backfillFlags(keyA, "b5-a", "ops-ada", legacyPath), "--out", mossSidecarA]);
    assert.equal(backfillA.statement.generation, 1);
    // `resign` refuses a tuple the reviewed file does not list, before it binds anything.
    await refused(
      ["resign", "--approval", mossSidecarA, "--trust", trustAB, "--legacy-tuples", unreviewedPath, "--db-url", DB_URL],
      /refused:legacy_tuple_not_reviewed/u,
    );
    assert.equal(approvals(MOSS.appId).length, 0);
    const mossBound = (await ok([
      "resign", "--approval", mossSidecarA, "--trust", trustAB, "--legacy-tuples", legacyPath, "--operator-label", LABEL, "--db-url", DB_URL,
    ])).approval;
    assert.deepEqual(
      { generation: mossBound.generation, key: mossBound.key_id, moved: mossBound.pin_moved, pin: mossBound.active_version_id },
      { generation: 1, key: "b5-a", moved: false, pin: MOSS.versionId },
    );
    // Predecessor drift on the backfill path: the other sidecar was signed against the same chain.
    await refused(
      ["resign", "--approval", mossSidecarB, "--trust", trustAB, "--legacy-tuples", legacyPath, "--db-url", DB_URL],
      /refused:approval_generation/u,
    );
    assert.equal(approvals(MOSS.appId).length, 1);
    assert.equal((await ok(["legacy-tuples", "--project", PROJECT, "--check", legacyPath, "--db-url", DB_URL])).differences.length, 0);
    console.log("B5_LEGACY_TUPLES_AND_BACKFILL_RESIGN_REVIEWED_ONLY_OK");

    // Two signing keys are valid at once: each live approval verifies under one trust configuration.
    const trustABConfig = loadTrustConfig({ path: trustAB }).config;
    for (const [versionId, keyId] of [[BIRCH.versionId, "b5-b"], [MOSS.versionId, "b5-a"]]) {
      const read = readRegistryVersion({ dbUrl: DB_URL, versionId });
      const verification = verifyApprovalLocally({
        statement: read.approval.statement,
        signature: read.approval.signature,
        trust: trustABConfig,
        expected: tupleFromVersionRead(read),
        row: {
          approval_id: read.approval.approval_id, app_id: read.approval.app_id, app_version_id: read.approval.app_version_id,
          generation: Number(read.approval.generation), supersedes: read.approval.supersedes ?? null,
          manifest_digest: read.approval.manifest_digest, key_id: read.approval.key_id, signer: read.approval.signer,
          statement_sha256: read.approval.statement_sha256,
        },
      });
      assert.equal(verification.statement.key_id, keyId);
    }
    const audit = (await ok(["keys", "audit", "--db-url", DB_URL])).audit;
    assert.deepEqual(Object.keys(audit.by_key).sort(), ["b5-a", "b5-b"]);
    assert.deepEqual(audit.by_key["b5-a"].map((tuple) => [tuple.slug, tuple.role, tuple.generation]), [["moss", "live", 1]]);
    assert.deepEqual(
      audit.by_key["b5-b"].map((tuple) => [tuple.slug, tuple.app_version_id, tuple.role, tuple.generation])
        .sort((left, right) => left[1].localeCompare(right[1])),
      [["birch", BIRCH.versionId, "live", 4], ["birch", BIRCH.successorId, "rollback", 5]],
    );
    const retiringA = await cli(["keys", "audit", "--retiring", "b5-a", "--db-url", DB_URL]);
    assert.equal(retiringA.status, 1);
    assert.deepEqual(JSON.parse(retiringA.stdout).audit.blocking.map((tuple) => tuple.slug), ["moss"]);
    const retiringB = await cli(["keys", "audit", "--retiring", "b5-b", "--db-url", DB_URL]);
    assert.equal(retiringB.status, 1);
    assert.equal(JSON.parse(retiringB.stdout).audit.blocking.length, 2);
    console.log("B5_TWO_SIGNING_KEYS_VALID_AT_ONCE_AND_KEYS_AUDIT_OK");

    // =====================================================================================
    // mode-check, and the registry view the read-only aids print
    // =====================================================================================
    serving.readiness = readinessFor(trustAB);
    const modeOk = await ok(
      ["mode-check", "--target", "enforce", "--trust", trustAB, "--key-id", "b5-b", "--shell-domain", origin],
      { env: servingEnv },
    );
    assert.equal(modeOk.ok, true);
    assert.equal(modeOk.readiness.trust_generation, loadTrustConfig({ path: trustAB }).generation);
    const modeStale = await cli(
      ["mode-check", "--target", "enforce", "--trust", trustB, "--shell-domain", origin],
      { env: servingEnv },
    );
    assert.equal(modeStale.status, 1);
    assert.match(JSON.parse(modeStale.stdout).issues.join("\n"), /trust_generation/u);
    serving.readiness = readinessFor(trustAB, { mode: "shadow" });
    const modeShadow = await cli(
      ["mode-check", "--target", "enforce", "--trust", trustAB, "--key-id", "b5-b", "--environment", "atum-prod", "--shell-domain", origin],
      { env: servingEnv },
    );
    assert.equal(modeShadow.status, 1);
    const shadowIssues = JSON.parse(modeShadow.stdout).issues.join("\n");
    assert.match(shadowIssues, /mode: serving shadow, expected enforce/u);
    assert.match(shadowIssues, /environment: serving atum-nonprod, expected atum-prod/u);
    serving.readiness = readinessFor(trustAB, { mode: "off" });
    const modeOff = await cli(["mode-check", "--target", "off", "--shell-domain", origin, "--db-url", DB_URL], { env: servingEnv });
    assert.equal(modeOff.status, 1);
    assert.deepEqual(JSON.parse(modeOff.stdout).unbundled.map((entry) => entry.slug), ["birch", "moss"]);
    await refused(["mode-check", "--shell-domain", origin], /registry_readiness_auth_missing/u);
    await refused(["mode-check", "--shell-domain", origin], /registry_readiness_refused: the readiness route answered 401/u, {
      env: { ATUM_REGISTRY_READINESS_AUTH: "atum_admin_session=someone-else" },
    });

    const status = await ok(["status", "birch", "--db-url", DB_URL]);
    assert.equal(status[0].slug, "birch");
    assert.equal(status[0].bundled, false);
    assert.deepEqual(
      status[0].registry.versions.filter((version) => version.approval)
        .map((version) => [version.app_version_id, version.live, version.approval.generation, version.approval.key_id])
        .sort((left, right) => left[0].localeCompare(right[0])),
      [[BIRCH.versionId, true, 4, "b5-b"], [BIRCH.successorId, false, 5, "b5-b"]],
    );
    const inspection = await cli(["birch", "--db-url", DB_URL, "--trust", trustAB], { script: REGISTRATION_TOOL });
    assert.equal(inspection.status, 0, inspection.stderr);
    const inspected = JSON.parse(inspection.stdout.trim().split("\n").at(-1));
    assert.equal(inspected.app, "birch");
    assert.equal(inspected.bundled, false);
    const liveVersion = inspected.registry.versions.find((version) => version.live);
    assert.deepEqual(
      { id: liveVersion.app_version_id, digest: liveVersion.manifest_digest, stored: liveVersion.document_stored, verified: liveVersion.approval.verified },
      { id: BIRCH.versionId, digest: birchDigest, stored: true, verified: true },
    );
    const inspectionB = await cli(["moss", "--db-url", DB_URL, "--trust", trustB], { script: REGISTRATION_TOOL });
    assert.equal(inspectionB.status, 0, inspectionB.stderr);
    const mossInspected = JSON.parse(inspectionB.stdout.trim().split("\n").at(-1)).registry.versions.find((version) => version.live);
    assert.equal(mossInspected.approval.verified, false);
    assert.match(mossInspected.approval.reason, /registry_key_unknown/u);
    console.log("B5_MODE_CHECK_STATUS_AND_REGISTRATION_INSPECTION_OK");

    // Only the reviewed icon was published.
    assert.equal(Number(sql("SELECT count(*) FROM atum.look_assets;")), Number(lookAssetsBefore) + 1);
    assert.equal(sql(`SELECT count(*) FROM atum_private.app_promotion_records WHERE body::text ~* 'private key';`), "0");

    await botApiSeam(scratch);
    console.log("APP_PROMOTE_REGISTRY_SEAM_ALL_OK");
  } finally {
    await new Promise((closed) => server.close(closed));
    rmSync(scratch, { recursive: true, force: true });
  }
}

if (process.argv.includes("--b9-only")) {
  const dir = mkdtempSync(join(tmpdir(), "atum-b9-"));
  try { await botApiSeam(dir); } finally { rmSync(dir, { recursive: true, force: true }); }
} else await main();
