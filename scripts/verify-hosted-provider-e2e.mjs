import assert from "node:assert/strict";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { execFileSync } from "node:child_process";
import { createRequire } from "node:module";
import path from "node:path";
import { fileURLToPath } from "node:url";

const repositoryRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const shellRequire = createRequire(path.join(repositoryRoot, "apps/shell/package.json"));
const { createClient } = shellRequire("@supabase/supabase-js");
const { chromium } = shellRequire("@playwright/test");

const projectRef = process.env.ATUM_E2E_PROJECT_REF ?? "";
const expectedProjectName = process.env.ATUM_E2E_EXPECTED_PROJECT_NAME ?? "";
const forbiddenProjectRef = process.env.ATUM_E2E_FORBIDDEN_PROJECT_REF ?? "";
const baseUrl = new URL(process.env.ATUM_E2E_BASE_URL ?? "http://127.0.0.1:3010");

assert.match(projectRef, /^[a-z]{20}$/, "ATUM_E2E_PROJECT_REF must be an exact Supabase ref");
assert.equal(expectedProjectName, "atum-dev-isolated", "hosted E2E is restricted to atum-dev-isolated");
assert.notEqual(projectRef, forbiddenProjectRef, "hosted E2E target matches the forbidden production ref");
assert.ok(["127.0.0.1", "localhost"].includes(baseUrl.hostname), "hosted E2E shell must run locally");

function supabaseJson(args) {
  return JSON.parse(execFileSync("supabase", [...args, "--output", "json"], {
    cwd: repositoryRoot,
    encoding: "utf8",
    stdio: ["ignore", "pipe", "ignore"],
  }));
}

const projects = supabaseJson(["projects", "list"]);
const targetProject = projects.find((project) => project.id === projectRef);
assert.equal(targetProject?.name, expectedProjectName, "Supabase target name/ref mismatch");
assert.equal(targetProject?.status, "ACTIVE_HEALTHY", "Supabase target is not healthy");

const keys = supabaseJson(["projects", "api-keys", "--project-ref", projectRef]);
const anonKey = keys.find((key) => key.name === "anon" && key.type === "legacy")?.api_key;
const serviceRoleKey = keys.find((key) => key.name === "service_role" && key.type === "legacy")?.api_key;
assert.ok(anonKey && serviceRoleKey, "required nonproduction API keys are unavailable");

const supabaseUrl = `https://${projectRef}.supabase.co`;
const service = createClient(supabaseUrl, serviceRoleKey, {
  auth: { autoRefreshToken: false, persistSession: false },
});
const atum = service.schema("atum");
const syntheticUsers = [
  { email: "atum-alice@example.test", password: "Atum-test-alice-2026!", handle: "atum-alice", name: "Atum Alice" },
  { email: "atum-bob@example.test", password: "Atum-test-bob-2026!", handle: "atum-bob", name: "Atum Bob" },
];
const allowedEmails = new Set(syntheticUsers.map((user) => user.email));

async function listAllUsers() {
  const users = [];
  for (let page = 1; page <= 20; page += 1) {
    const { data, error } = await service.auth.admin.listUsers({ page, perPage: 100 });
    if (error) throw error;
    users.push(...data.users);
    if (data.users.length < 100) return users;
  }
  throw new Error("nonproduction auth user inventory exceeds probe bound");
}

async function ensureSyntheticUser(spec) {
  const existing = (await listAllUsers()).find((user) => user.email === spec.email);
  if (existing) {
    const { data, error } = await service.auth.admin.updateUserById(existing.id, {
      password: spec.password,
      email_confirm: true,
      user_metadata: { display_name: spec.name },
    });
    if (error) throw error;
    return data.user;
  }
  const { data, error } = await service.auth.admin.createUser({
    email: spec.email,
    password: spec.password,
    email_confirm: true,
    user_metadata: { display_name: spec.name },
  });
  if (error) throw error;
  return data.user;
}

function assertIdentityFree(value) {
  const forbiddenKeys = new Set([
    "user_id", "sender_id", "participant_id", "email", "phone", "metadata", "payload",
  ]);
  const visit = (candidate) => {
    if (!candidate || typeof candidate !== "object") return;
    if (Array.isArray(candidate)) return candidate.forEach(visit);
    for (const [key, nested] of Object.entries(candidate)) {
      assert.ok(!forbiddenKeys.has(key), `identity-bearing key escaped: ${key}`);
      visit(nested);
    }
  };
  visit(value);
}

async function waitForChannel(channel, accepted = new Set(["SUBSCRIBED"]), timeoutMs = 8_000) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("Realtime subscription timed out")), timeoutMs);
    channel.subscribe((status) => {
      if (accepted.has(status)) {
        clearTimeout(timer);
        resolve(status);
      } else if (status === "CHANNEL_ERROR" || status === "TIMED_OUT") {
        clearTimeout(timer);
        reject(new Error(`Realtime subscription failed: ${status}`));
      }
    });
  });
}

async function waitForEvent(register, timeoutMs = 8_000) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("Realtime event timed out")), timeoutMs);
    register((event) => {
      clearTimeout(timer);
      resolve(event);
    });
  });
}

async function pageJson(page, pathname, init = {}) {
  return page.evaluate(async ({ pathname, init }) => {
    const response = await fetch(pathname, init);
    return { status: response.status, body: await response.json() };
  }, { pathname, init });
}

async function login(page, spec) {
  const authClient = createClient(supabaseUrl, anonKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data, error } = await authClient.auth.signInWithPassword(spec);
  if (error) throw error;
  assert.ok(data.session, "password sign-in returned no session");
  const cookieValue = `base64-${Buffer.from(JSON.stringify(data.session)).toString("base64url")}`;
  await page.context().addCookies([{
    name: `sb-${projectRef}-auth-token`,
    value: cookieValue,
    url: baseUrl.origin,
    httpOnly: false,
    secure: false,
    sameSite: "Lax",
  }]);
  const identity = await page.request.post(new URL("/api/identity/ensure", baseUrl).toString());
  assert.equal(identity.status(), 200, await identity.text());
  await page.goto(baseUrl.toString(), { waitUntil: "domcontentloaded" });
}

let credentialId = null;
let browser = null;
let completed = false;
const realtimeClients = [];
try {
  const existingUsers = await listAllUsers();
  const unexpected = existingUsers.filter((user) => !allowedEmails.has(user.email ?? ""));
  assert.equal(unexpected.length, 0, "non-synthetic auth users exist on the isolated target");

  const [alice, bob] = await Promise.all(syntheticUsers.map(ensureSyntheticUser));
  const { error: handleError } = await atum.from("handles").upsert([
    { user_id: alice.id, handle: syntheticUsers[0].handle, display_name: syntheticUsers[0].name },
    { user_id: bob.id, handle: syntheticUsers[1].handle, display_name: syntheticUsers[1].name },
  ]);
  if (handleError) throw handleError;

  const { data: moonApp, error: moonError } = await atum.from("apps").select("id").eq("slug", "moon").single();
  if (moonError) throw moonError;
  const { error: interestError } = await atum.from("specialist_interest").upsert([
    { user_id: alice.id, specialist: "moon" },
    { user_id: bob.id, specialist: "moon" },
  ], { onConflict: "user_id,specialist", ignoreDuplicates: true });
  if (interestError) throw interestError;
  const providerToken = randomBytes(32).toString("base64url");
  const providerHash = createHash("sha256").update(providerToken).digest("hex");
  credentialId = randomUUID();
  const { error: credentialError } = await atum.from("app_service_credentials").insert({
    id: credentialId,
    app_id: moonApp.id,
    direction: "app_to_platform",
    secret_hash: providerHash,
    scopes: ["conversations.write"],
  });
  if (credentialError) throw credentialError;

  const { error: settingsError } = await atum.from("conversation_provider_settings")
    .update({ enabled: true }).eq("singleton", true);
  if (settingsError) throw settingsError;
  const { error: policyError } = await atum.from("conversation_provider_policies")
    .update({ status: "enabled" }).eq("app_id", moonApp.id).eq("policy_id", "anonymous.match.v1");
  if (policyError) throw policyError;

  const externalId = `pr42-${randomUUID()}`;
  const idempotencyKey = `pr42:${externalId}`;
  const providerRequest = {
    protocol: 0,
    idempotency_key: idempotencyKey,
    external_ref: { type: "match.mutual", id: externalId },
    participants: [{ user_id: alice.id }, { user_id: bob.id }],
    mode: "anonymous",
    policy_id: "anonymous.match.v1",
    metadata: { occurred_at: new Date().toISOString() },
  };
  const providerHeaders = { authorization: `Bearer ${providerToken}`, "content-type": "application/json" };
  const createdResponse = await fetch(new URL("/api/platform/conversations", baseUrl), {
    method: "POST", headers: providerHeaders, body: JSON.stringify(providerRequest),
  });
  const createdText = await createdResponse.text();
  assert.equal(createdResponse.status, 201, createdText);
  const created = JSON.parse(createdText);
  assert.equal(created.replayed, false);
  assert.equal("deep_link" in created, false);
  const conversationId = created.conversation_id;

  const replayResponse = await fetch(new URL("/api/platform/conversations", baseUrl), {
    method: "POST", headers: providerHeaders, body: JSON.stringify(providerRequest),
  });
  const replayText = await replayResponse.text();
  assert.equal(replayResponse.status, 200, replayText);
  const replay = JSON.parse(replayText);
  assert.equal(replay.conversation_id, conversationId);
  assert.equal(replay.replayed, true);

  const conflictResponse = await fetch(new URL("/api/platform/conversations", baseUrl), {
    method: "POST",
    headers: providerHeaders,
    body: JSON.stringify({
      ...providerRequest,
      external_ref: { ...providerRequest.external_ref, id: `${externalId}-conflict` },
    }),
  });
  assert.equal(conflictResponse.status, 409);
  assert.equal((await conflictResponse.json()).error.code, "idempotency_conflict");

  browser = await chromium.launch({ headless: true });
  const [aliceContext, bobContext] = await Promise.all([browser.newContext(), browser.newContext()]);
  const [alicePage, bobPage] = await Promise.all([aliceContext.newPage(), bobContext.newPage()]);
  await Promise.all([login(alicePage, syntheticUsers[0]), login(bobPage, syntheticUsers[1])]);

  for (const page of [alicePage, bobPage]) {
    const roster = await pageJson(page, "/api/conversations");
    assert.equal(roster.status, 200);
    assert.ok(roster.body.conversations.some((conversation) => conversation.id === conversationId));
    assertIdentityFree(roster.body);
  }

  const aliceClient = createClient(supabaseUrl, anonKey, { auth: { persistSession: false, autoRefreshToken: false } });
  const bobClient = createClient(supabaseUrl, anonKey, { auth: { persistSession: false, autoRefreshToken: false } });
  realtimeClients.push(aliceClient, bobClient);
  const aliceSession = await aliceClient.auth.signInWithPassword(syntheticUsers[0]);
  const bobSession = await bobClient.auth.signInWithPassword(syntheticUsers[1]);
  if (aliceSession.error) throw aliceSession.error;
  if (bobSession.error) throw bobSession.error;

  for (const client of [aliceClient, bobClient]) {
    const [rawMessages, rawParticipants] = await Promise.all([
      client.schema("atum").from("messages").select("id").eq("conversation_id", conversationId),
      client.schema("atum").from("conversation_participants").select("id").eq("conversation_id", conversationId),
    ]);
    if (rawMessages.error) throw rawMessages.error;
    if (rawParticipants.error) throw rawParticipants.error;
    assert.deepEqual(rawMessages.data, []);
    assert.deepEqual(rawParticipants.data, []);
  }

  const anonymousTopic = `conversation:${conversationId}:anonymous`;
  let resolveSanitized;
  const sanitizedPromise = waitForEvent((resolve) => { resolveSanitized = resolve; });
  const anonymousChannel = aliceClient.channel(anonymousTopic, { config: { private: true } })
    .on("broadcast", { event: "message_created" }, (event) => resolveSanitized(event));
  await waitForChannel(anonymousChannel);
  const rawProbeEvents = [];
  const rawProbe = aliceClient.channel(`raw-probe-${randomUUID()}`)
    .on("postgres_changes", {
      event: "INSERT", schema: "atum", table: "messages", filter: `conversation_id=eq.${conversationId}`,
    }, (event) => rawProbeEvents.push(event));
  await waitForChannel(rawProbe);

  const firstMessageId = randomUUID();
  const sent = await pageJson(bobPage, "/api/messages", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ conversation_id: conversationId, client_message_id: firstMessageId, content: "Hosted PR42 acceptance" }),
  });
  assert.equal(sent.status, 201);
  assertIdentityFree(sent.body);
  const sanitizedEvent = await sanitizedPromise;
  const sanitizedPayload = sanitizedEvent.payload ?? sanitizedEvent;
  assert.equal(sanitizedPayload.conversation_id, conversationId);
  assert.ok(["p1", "p2"].includes(sanitizedPayload.sender_key));
  assertIdentityFree(sanitizedPayload);
  await new Promise((resolve) => setTimeout(resolve, 1_200));
  assert.equal(rawProbeEvents.length, 0, "raw postgres_changes exposed an anonymous message");

  const history = await pageJson(alicePage, `/api/messages?conversation_id=${conversationId}&limit=50`);
  assert.equal(history.status, 200);
  assert.equal(history.body.messages.length, 1);
  assertIdentityFree(history.body);

  let resolveSafety;
  const safetyPromise = waitForEvent((resolve) => { resolveSafety = resolve; });
  const safetyChannel = aliceClient.channel(`conversation:${conversationId}:safety`, { config: { private: true } })
    .on("broadcast", { event: "safety_changed" }, (event) => resolveSafety(event));
  await waitForChannel(safetyChannel);
  const blocked = await pageJson(alicePage, `/api/conversations/${conversationId}/safety`, {
    method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ action: "block", blocked: true }),
  });
  assert.equal(blocked.status, 200);
  const safetyEvent = await safetyPromise;
  assert.equal((safetyEvent.payload ?? safetyEvent).conversation_id, conversationId);

  const blockedSend = await pageJson(bobPage, "/api/messages", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ conversation_id: conversationId, client_message_id: randomUUID(), content: "blocked send" }),
  });
  assert.equal(blockedSend.status, 403);
  assert.equal(blockedSend.body.error, "cannot_send");

  const reportId = randomUUID();
  const reportBody = {
    action: "report", client_report_id: reportId, reason: "other",
    note: "Hosted PR42 acceptance", message_id: firstMessageId, auto_block: true,
  };
  const report = await pageJson(alicePage, `/api/conversations/${conversationId}/safety`, {
    method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(reportBody),
  });
  assert.equal(report.status, 201);
  const reportReplay = await pageJson(alicePage, `/api/conversations/${conversationId}/safety`, {
    method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(reportBody),
  });
  assert.equal(reportReplay.status, 201);
  assert.equal(reportReplay.body.report_id, report.body.report_id);
  const reportConflict = await pageJson(alicePage, `/api/conversations/${conversationId}/safety`, {
    method: "POST", headers: { "content-type": "application/json" },
    body: JSON.stringify({ ...reportBody, reason: "spam" }),
  });
  assert.equal(reportConflict.status, 409);

  completed = true;
} finally {
  await atum.from("conversation_provider_policies").update({ status: "disabled" }).eq("policy_id", "anonymous.match.v1");
  await atum.from("conversation_provider_settings").update({ enabled: false }).eq("singleton", true);
  if (credentialId) {
    await atum.from("app_service_credentials").update({ revoked_at: new Date().toISOString() }).eq("id", credentialId);
  }
  await Promise.all(realtimeClients.map((client) => client.removeAllChannels().catch(() => null)));
  if (browser) await browser.close();
}

if (completed) {
  process.stdout.write("HOSTED_PROVIDER_E2E_OK users=2 rooms=1 messages=1 raw_events=0 gates=restored\n");
}
