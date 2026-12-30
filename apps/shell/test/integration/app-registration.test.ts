// @vitest-environment node
import { execFileSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createServer, type Server } from "node:http";
import { dirname, resolve } from "node:path";
import { Readable } from "node:stream";
import { fileURLToPath } from "node:url";

import { AppBotSchema } from "@atum/protocol";
import { createClient, type SupabaseClient } from "@supabase/supabase-js";
import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

// Reuse the matrix-binding/route.test.ts introspection injection pattern so the
// real Matrix domain route handlers authenticate via the mobile-native-api/v1
// token fact fixtures (the same double matrix-ios-admission.test.ts uses).
const masFetchState = vi.hoisted(() => ({
  fetch: vi.fn<typeof fetch>(),
}));
vi.mock("@/lib/matrix-authority", async (original) => {
  const actual = await original<typeof import("@/lib/matrix-authority")>();
  return {
    ...actual,
    masAuthority: (config: Parameters<typeof actual.masAuthority>[0]) =>
      actual.masAuthority(config, {
        pooledFetch: masFetchState.fetch,
        freshFetch: masFetchState.fetch,
        readRetryDelayMs: 0,
      }),
  };
});

import { registerWorkspaceProvider } from "../e2e/register-provider.ts";

import { GET as catalog } from "@/app/api/desktop/v1/apps/route";
import { GET as connectStatus } from "@/app/api/desktop/v1/apps/[app]/connect/status/route";
import { POST as disconnect } from "@/app/api/identity/apps/[app]/disconnect/route";
import { matrixV1RouteModule } from "@/lib/matrix-v1-test-helper";
const matrixAppConnectionRoute = matrixV1RouteModule("apps/[slug]/connection");
import * as matrixAppDisconnectRoute from "@/app/api/matrix/v1/apps/[slug]/disconnect/route";
const matrixAppBotStatusRoute = matrixV1RouteModule("apps/[slug]/bot");
const matrixAppBotConsentRoute = matrixV1RouteModule("apps/[slug]/bot/consent");
import { appRegistrationDigest, resolveAppRegistration, type AppRegistration } from "@/lib/app-registration";
import { canonicalRoomId } from "@/lib/canonical-room";
import { providerEndpoint, providerFetch } from "@/lib/provider-http";
import { claimAddressedRoomJobs, claimPrivateAdvisorySpecialistJobs, claimSpecialistTurnJob, processAddressedRoomJob, processPrivateAdvisorySpecialistJob, processSpecialistTurnJob } from "@/lib/specialists/dispatch";
import { getSpecialistServiceConfig } from "@/lib/specialists/server";

type SeamEnvironment = { apiUrl: string; anonKey: string; serviceKey: string; databaseUrl: string };
type SyntheticUser = { id: string; token: string };
type AppFixture = { appId: string; versionId: string; slug: string; token: string; registration: AppRegistration };

const enabled = process.env.ATUM_APP_REGISTRATION_SEAM === "1";
const describeSeam = enabled ? describe : describe.skip;

function required(name: string) {
  const value = process.env[name];
  if (!value) throw new Error(`${name}_required`);
  return value;
}

function local(value: string, name: string) {
  const host = new URL(value).hostname;
  if (host !== "127.0.0.1" && host !== "localhost" && host !== "::1") throw new Error(`${name}_must_be_local`);
}

function environment(): SeamEnvironment {
  const result = {
    apiUrl: required("ATUM_APP_REGISTRATION_SEAM_API_URL"),
    anonKey: required("ATUM_APP_REGISTRATION_SEAM_ANON_KEY"),
    serviceKey: required("ATUM_APP_REGISTRATION_SEAM_SERVICE_ROLE_KEY"),
    databaseUrl: required("ATUM_APP_REGISTRATION_SEAM_DATABASE_URL"),
  };
  local(result.apiUrl, "ATUM_APP_REGISTRATION_SEAM_API_URL");
  local(result.databaseUrl, "ATUM_APP_REGISTRATION_SEAM_DATABASE_URL");
  if (!/^\/atum_appreg_[a-f0-9]+$/.test(new URL(result.databaseUrl).pathname)) {
    throw new Error("ATUM_APP_REGISTRATION_SEAM_DATABASE_URL_must_be_disposable_clone");
  }
  return result;
}

function sql(databaseUrl: string, statement: string, variables: Record<string, string>) {
  const args = Object.entries(variables).flatMap(([name, value]) => ["-v", `${name}=${value}`]);
  return execFileSync("psql", [databaseUrl, "-X", "-t", "-A", "-v", "ON_ERROR_STOP=1", ...args], {
    encoding: "utf8", input: statement, stdio: ["pipe", "pipe", "pipe"],
  }).trim();
}

function literal(value: string) {
  return `'${value.replaceAll("'", "''")}'`;
}

async function bounded<T>(label: string, request: PromiseLike<T>): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([
      request,
      new Promise<never>((_, reject) => { timer = setTimeout(() => reject(new Error(`${label}_timed_out`)), 5_000); }),
    ]);
  } finally {
    if (timer) clearTimeout(timer);
  }
}

async function startProvider(expectedTokens: Set<string>) {
  const received: Array<{ path: string; authorization: string | undefined; body: string }> = [];
  const server = createServer(async (request, response) => {
    const chunks: Buffer[] = [];
    for await (const chunk of request) chunks.push(Buffer.from(chunk));
    received.push({ path: request.url ?? "", authorization: request.headers.authorization, body: Buffer.concat(chunks).toString("utf8") });
    if (!expectedTokens.has(request.headers.authorization ?? "")) {
      response.writeHead(401, { "content-type": "text/plain" }).end("unauthorized");
      return;
    }
    const turnId = JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}").turn_id;
    response.writeHead(200, { "content-type": "text/event-stream", "atum-protocol-version": "0" });
    response.end(`event: delta\ndata: {"text":"fixture"}\n\nevent: message.complete\ndata: {"message_id":"${turnId}","text":"fixture"}\n\n`);
  });
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  const address = server.address();
  if (!address || typeof address === "string") throw new Error("fixture_provider_address_missing");
  return {
    url: `http://127.0.0.1:${address.port}`,
    received,
    async close() { await new Promise<void>((resolve) => server.close(() => resolve())); },
    assertCredentials() { expect(received.every(entry => expectedTokens.has(entry.authorization ?? ""))).toBe(true); },
  };
}

async function startShellAdapter(directSlug: string) {
  const server = createServer(async (incoming, outgoing) => {
    try {
      const chunks: Buffer[] = [];
      for await (const chunk of incoming) chunks.push(Buffer.from(chunk));
      const url = `http://127.0.0.1${incoming.url ?? "/"}`;
      const request = new Request(url, {
        headers: incoming.headers as HeadersInit,
        ...(incoming.method ? { method: incoming.method } : {}),
        ...(chunks.length === 0 ? {} : { body: Buffer.concat(chunks) }),
      });
      const path = new URL(url).pathname;
      const matrixAppMatch = /^\/api\/matrix\/v1\/apps\/([^/]+)\/(connection|disconnect|bot|bot\/consent)$/u.exec(path);
      let response: Response;
      if (matrixAppMatch) {
        const [, rawSlug, tail] = matrixAppMatch;
        const context = { params: Promise.resolve({ slug: decodeURIComponent(rawSlug!) }) };
        const routeModule: Record<string, unknown> = tail === "connection" ? matrixAppConnectionRoute
          : tail === "disconnect" ? matrixAppDisconnectRoute
          : tail === "bot" ? matrixAppBotStatusRoute
          : matrixAppBotConsentRoute;
        const method = (incoming.method ?? "GET").toUpperCase();
        const handler = routeModule[method];
        if (typeof handler === "function") {
          response = await (handler as (req: Request, ctx: typeof context) => Promise<Response>)(request, context);
        } else {
          const allow = ["GET", "HEAD", "OPTIONS", "POST", "PUT", "DELETE", "PATCH"]
            .filter((verb) => typeof routeModule[verb] === "function");
          response = new Response(null, { status: 405, headers: { Allow: allow.join(", ") } });
        }
      } else {
        response = path === "/api/desktop/v1/apps" ? await catalog(request)
          : path === `/api/desktop/v1/apps/${directSlug}/connect/status`
            ? await connectStatus(request, { params: Promise.resolve({ app: directSlug }) })
            : path === `/api/identity/apps/${directSlug}/disconnect`
              ? await disconnect(request, { params: Promise.resolve({ app: directSlug }) })
              : new Response("not found", { status: 404 });
      }
      outgoing.writeHead(response.status, Object.fromEntries(response.headers));
      if (response.body) Readable.fromWeb(response.body as import("node:stream/web").ReadableStream).pipe(outgoing);
      else outgoing.end();
    } catch {
      outgoing.writeHead(500).end();
    }
  });
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  const address = server.address();
  if (!address || typeof address === "string") throw new Error("fixture_shell_address_missing");
  return { url: `http://127.0.0.1:${address.port}`, close: () => new Promise<void>((resolve) => server.close(() => resolve())) };
}

function registration(appId: string, slug: string, direct: boolean): AppRegistration {
  return {
    appId,
    specialist: {
      id: slug, name: direct ? "Fixture Direct" : "Fixture Shared", subtitle: null,
      status: "live", accent: null, verified: false, rosterOrder: direct ? 40 : 41, avatar: null,
      protocolCapabilities: ["response.streaming"], sharedMemoryCategories: ["fact"],
    },
    artifactAccess: "linked_subject",
    ordinaryProfile: direct ? "atum.turn-memory/1" : null,
    memoryContext: "not_supplied",
    connection: direct ? { authorizeUrl: "https://fixture.example.test/connect" } : null,
    surface: direct ? { web_origin: "https://fixture.example.test", panel_menu: [], composer_actions: [] } : null,
  };
}

describeSeam("registered app real HTTP seam", () => {
  let env: SeamEnvironment;
  let service: SupabaseClient;
  let user: SyntheticUser;
  let peer: SyntheticUser;
  let direct: AppFixture;
  let shared: AppFixture;
  let provider: Awaited<ReturnType<typeof startProvider>>;
  let shell: Awaited<ReturnType<typeof startShellAdapter>>;

  beforeAll(async () => {
    env = environment();
    vi.stubEnv("NEXT_PUBLIC_SUPABASE_URL", env.apiUrl);
    vi.stubEnv("NEXT_PUBLIC_SUPABASE_ANON_KEY", env.anonKey);
    vi.stubEnv("SUPABASE_SERVICE_ROLE_KEY", env.serviceKey);
    vi.stubEnv("NEXT_PUBLIC_ATUM_DEPLOYMENT_ENV", "test");
    vi.stubEnv("ATUM_ACCOUNT_MEMBERSHIP_ENABLED", "false");
    vi.stubEnv("ATUM_CLOSED_BETA_ENABLED", "false");
    service = createClient(env.apiUrl, env.serviceKey, { auth: { autoRefreshToken: false, persistSession: false } });
    const nonce = randomUUID().replaceAll("-", "").slice(0, 18);
    const directToken = `fixture-direct-${nonce}`;
    const sharedToken = `fixture-shared-${nonce}`;
    provider = await startProvider(new Set([`Bearer ${directToken}`, `Bearer ${sharedToken}`]));
    const directAppId = randomUUID();
    const directSlug = `fixture-direct-${nonce}`;
    direct = { appId: directAppId, versionId: randomUUID(), slug: directSlug, token: directToken,
      registration: registration(directAppId, directSlug, true) };
    const sharedAppId = randomUUID();
    const sharedSlug = `fixture-shared-${nonce}`;
    shared = { appId: sharedAppId, versionId: randomUUID(), slug: sharedSlug, token: sharedToken,
      registration: registration(sharedAppId, sharedSlug, false) };
    vi.stubEnv("ATUM_APP_REGISTRATIONS_JSON", JSON.stringify([direct.registration, shared.registration]));
    vi.stubEnv("ATUM_APP_SERVICE_CREDENTIALS", JSON.stringify({
      [direct.slug]: { platform_to_app: [direct.token] },
      [shared.slug]: { platform_to_app: [shared.token] },
    }));
    sql(env.databaseUrl, `
      insert into atum.apps (id, slug, display_name, verification_tier, status)
      values (:'direct_app'::uuid, :'direct_slug', 'Fixture Direct', 'unverified', 'disabled'),
             (:'shared_app'::uuid, :'shared_slug', 'Fixture Shared', 'unverified', 'disabled');
      insert into atum.app_versions (id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
        manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest)
      values (:'direct_version'::uuid, :'direct_app'::uuid, '1.0.0', 'remote', :'provider_url', 0,
        :'direct_digest', repeat('a', 64), 'approved', 'passed', repeat('b', 64)),
             (:'shared_version'::uuid, :'shared_app'::uuid, '1.0.0', 'remote', :'provider_url', 0,
        :'shared_digest', repeat('c', 64), 'approved', 'passed', repeat('d', 64));
      update atum.apps set active_version_id = :'direct_version'::uuid,
        status = 'active', connection_required = true, launch_policy = 'linked_only',
        room_context_profile = 'atum.turn-room/2', advisory_context_profile = 'atum.turn-advisory/1'
        where id = :'direct_app'::uuid;
      update atum.apps set active_version_id = :'shared_version'::uuid, status = 'active',
        room_context_profile = 'atum.turn-room/2' where id = :'shared_app'::uuid;
      insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
      values (:'direct_app'::uuid, 'platform_to_app', :'direct_secret_hash', array['invoke']),
             (:'shared_app'::uuid, 'platform_to_app', :'shared_secret_hash', array['invoke']);
      insert into atum.app_claim_return_uris (app_id, app_version_id, return_uri)
      values (:'direct_app'::uuid, :'direct_version'::uuid, 'https://fixture.example.test/linked');
      select atum.configure_app_launch_eligibility(:'direct_app'::uuid, true, 'fixture direct turn', true);
    `, {
      direct_app: direct.appId, direct_slug: direct.slug, direct_version: direct.versionId,
      shared_app: shared.appId, shared_slug: shared.slug, shared_version: shared.versionId,
      provider_url: provider.url, direct_digest: appRegistrationDigest(direct.registration), shared_digest: appRegistrationDigest(shared.registration),
      direct_secret_hash: createHash("sha256").update(direct.token).digest("hex"),
      shared_secret_hash: createHash("sha256").update(shared.token).digest("hex"),
    });
    const email = `fixture-registration-${nonce}@example.test`;
    const password = `Fixture-${nonce}`;
    const created = await bounded("fixture_create_user", service.auth.admin.createUser({ email, password, email_confirm: true }));
    if (created.error || !created.data.user) throw created.error ?? new Error("fixture_user_missing");
    const signedIn = await bounded("fixture_sign_in", createClient(env.apiUrl, env.anonKey, { auth: { autoRefreshToken: false, persistSession: false } })
      .auth.signInWithPassword({ email, password }));
    if (signedIn.error || !signedIn.data.session) throw signedIn.error ?? new Error("fixture_sign_in_missing");
    user = { id: created.data.user.id, token: signedIn.data.session.access_token };
    const peerEmail = `fixture-peer-${nonce}@example.test`;
    const peerPassword = `Peer-${nonce}`;
    const peerCreated = await bounded("fixture_create_peer", service.auth.admin.createUser({ email: peerEmail, password: peerPassword, email_confirm: true }));
    if (peerCreated.error || !peerCreated.data.user) throw peerCreated.error ?? new Error("fixture_peer_missing");
    const peerSignedIn = await bounded("fixture_peer_sign_in", createClient(env.apiUrl, env.anonKey, { auth: { autoRefreshToken: false, persistSession: false } })
      .auth.signInWithPassword({ email: peerEmail, password: peerPassword }));
    if (peerSignedIn.error || !peerSignedIn.data.session) throw peerSignedIn.error ?? new Error("fixture_peer_sign_in_missing");
    peer = { id: peerCreated.data.user.id, token: peerSignedIn.data.session.access_token };
    sql(env.databaseUrl, `
      insert into atum.account_memberships (user_id, status, email_verified)
      values (:'user_id'::uuid, 'active', true), (:'peer_id'::uuid, 'active', true);
      insert into atum.handles (user_id, handle, display_name, display_name_customized)
      values (:'user_id'::uuid, 'fixture-owner', 'Fixture owner', true),
             (:'peer_id'::uuid, 'fixture-peer', 'Fixture peer', true);
      update atum_private.private_advisory_runtime_settings set enabled = true;
      select atum.set_app_launch_cohort_member(:'app_id'::uuid, :'user_id'::uuid, true, 'fixture direct turn');
      with claim as (
        select (atum.create_app_claim(:'app_id'::uuid, :'version_id'::uuid, repeat('D', 43),
          'fixture-direct-claim', 600, 'https://fixture.example.test/linked', repeat('1', 64), repeat('2', 64))->>'claim_id')::uuid as id
      ) select atum.redeem_app_claim(id, :'user_id'::uuid, 'fixture-direct-redeem', repeat('3', 64)) from claim;
      update atum.app_claim_lifecycle_outbox set delivered_at = clock_timestamp()
      where app_id = :'app_id'::uuid and delivered_at is null;
    `, { user_id: user.id, peer_id: peer.id, app_id: direct.appId, version_id: direct.versionId });
    shell = await startShellAdapter(direct.slug);
    const inviteToken = randomUUID();
    sql(env.databaseUrl, `insert into atum.invites (inviter_user_id, token, max_uses) values (:'user_id'::uuid, :'token', 1);`, { user_id: user.id, token: inviteToken });
    const { data: acceptance, error: acceptanceError } = await service.schema("atum").rpc("redeem_personal_invite", {
      invite_token: inviteToken, redeemer_id: peer.id,
    });
    if (acceptanceError || acceptance?.[0]?.status !== "redeemed") throw acceptanceError ?? new Error("fixture_invite_redeem_failed");
  }, 30_000);

  afterAll(async () => {
    await shell?.close();
    await provider?.close();
    if (service && user) await service.auth.admin.deleteUser(user.id);
    if (service && peer) await service.auth.admin.deleteUser(peer.id);
  });

  it("serves an approved operator catalog and connection state through real bearer HTTP", async () => {
    expect((await fetch(`${shell.url}/api/desktop/v1/apps`)).status).toBe(401);
    const headers = { authorization: `Bearer ${user.token}` };
    const catalogResponse = await fetch(`${shell.url}/api/desktop/v1/apps`, { headers });
    expect(catalogResponse.status).toBe(200);
    const apps = (await catalogResponse.json() as { apps: Array<{ app: string; icon: unknown; subtitle: unknown; supported_modes: string[] }> }).apps;
    expect(apps.find(app => app.app === direct.slug)).toMatchObject({ icon: null, subtitle: null, supported_modes: ["direct", "private_group", "shared_group"] });
    expect(apps.find(app => app.app === shared.slug)).toMatchObject({ icon: null, subtitle: null, supported_modes: ["shared_group"] });
    expect(apps.find(app => app.app === shared.slug)).not.toHaveProperty("private");
    expect(apps.some(app => app.app === "moon" || app.app === "andy")).toBe(false);
    const connect = await fetch(`${shell.url}/api/desktop/v1/apps/${direct.slug}/connect/status`, { headers });
    expect(connect.status).toBe(200);
    expect(await connect.json()).toMatchObject({ status: "linked", browser_step: "idle" });
  });

  it("binds the approved version and directional credential before consuming provider SSE bytes", async () => {
    const resolved = await getSpecialistServiceConfig(direct.slug, service);
    if (!resolved) {
      const authority = await resolveAppRegistration(direct.slug, service);
      const runtime = await service.schema("atum").rpc("resolve_app_runtime", {
        candidate_secret_hash: createHash("sha256").update(direct.token).digest("hex"),
        expected_app_slug: direct.slug, required_scope: "invoke",
      });
      throw new Error(JSON.stringify({ fixture_runtime_not_resolved: true, authorityStatus: authority.status,
        runtimeError: runtime.error?.code, runtime: runtime.data, nodeEnvironment: process.env.NODE_ENV }));
    }
    expect(resolved).toMatchObject({ kind: "remote", appId: direct.appId, appVersionId: direct.versionId, token: direct.token });
    if (!resolved || resolved.kind !== "remote") throw new Error("fixture_runtime_not_resolved");
    const response = await providerFetch(providerEndpoint(resolved.baseUrl, "/api/atum/turn"), {
      method: "POST",
      headers: { authorization: `Bearer ${resolved.token}`, "content-type": "application/json", "atum-protocol-version": "0" },
      body: JSON.stringify({ profile: "atum.turn/1", fixture: true }),
      signal: AbortSignal.timeout(2_000),
    });
    expect(response.headers.get("atum-protocol-version")).toBe("0");
    expect(await response.text()).toContain("message.complete");
    expect(provider.received.at(-1)).toMatchObject({ path: "/api/atum/turn", authorization: `Bearer ${direct.token}` });
    provider.assertCredentials();
    const rejected = await providerFetch(providerEndpoint(resolved.baseUrl, "/api/atum/turn"), {
      method: "POST", headers: { authorization: "Bearer fixture-wrong-token", "content-type": "application/json" },
      body: JSON.stringify({ profile: "atum.turn/1", fixture: "wrong-token" }), signal: AbortSignal.timeout(2_000),
    });
    expect(rejected.status).toBe(401);
    expect(await rejected.text()).toBe("unauthorized");
  });

  it("redeems a real claim and completes one linked direct turn through the provider", async () => {
    const conversationId = randomUUID();
    const messageId = randomUUID();
    sql(env.databaseUrl, `
      insert into atum.conversations (id, user_id, specialist, kind)
      values (:'conversation_id'::uuid, :'user_id'::uuid, :'specialist', 'specialist');
      insert into atum.conversation_participants (conversation_id, participant_type, user_id, specialist, display_name)
      values (:'conversation_id'::uuid, 'user', :'user_id'::uuid, null, 'Fixture owner'),
             (:'conversation_id'::uuid, 'specialist', null, :'specialist', 'Fixture Direct');
      insert into atum.messages (id, conversation_id, sender_type, sender_id, content, metadata)
      values (:'message_id'::uuid, :'conversation_id'::uuid, 'user', :'user_id', 'Complete my linked fixture turn', '{"locale":"en"}'::jsonb);
    `, { conversation_id: conversationId, message_id: messageId, user_id: user.id, specialist: direct.slug });
    const job = await claimSpecialistTurnJob(service, messageId, direct.slug);
    expect(job).not.toBeNull();
    if (!job) throw new Error("fixture_direct_job_missing");
    expect(job.invocation_app_version_id).toBe(direct.versionId);
    expect(await processSpecialistTurnJob(service, job)).toBe("completed");
    const providerCallsAfterCompletion = provider.received.length;
    expect(await claimSpecialistTurnJob(service, messageId, direct.slug)).toBeNull();
    expect(provider.received).toHaveLength(providerCallsAfterCompletion);
    const replies = sql(env.databaseUrl, `
      select count(*) from atum.messages
      where conversation_id = :'conversation_id'::uuid and sender_type = 'specialist'
        and sender_id = :'specialist' and metadata ->> 'turn_id' = :'message_id';
    `, { conversation_id: conversationId, specialist: direct.slug, message_id: messageId });
    expect(replies).toBe("1");
    const request = JSON.parse(provider.received.at(-1)?.body ?? "{}") as { profile?: string; subject?: { subject_id?: string; installation_id?: string } };
    expect(request).toMatchObject({ profile: "atum.turn-memory/1" });
    expect(request.subject?.subject_id).toMatch(/^ps_[A-Za-z0-9_-]{43}$/);
    expect(request.subject?.installation_id).toMatch(/^[0-9a-f-]{36}$/i);
  });

  it("processes a linked private advisory turn and fences a withdrawn version before HTTP", async () => {
    const { data: created, error: createError } = await service.schema("atum").rpc("create_private_advisory_conversation", {
      actor_user_id: user.id, requested_title: "Fixture private", requested_advisors: [{ target: { type: "specialist", id: direct.slug } }], client_operation_id: randomUUID(),
    });
    if (createError || !created?.conversation_id) throw createError ?? new Error("fixture_private_room_missing");
    const conversationId = created.conversation_id as string;
    const messageId = randomUUID();
    sql(env.databaseUrl, `
      insert into atum.messages (id, conversation_id, sender_type, sender_id, content, metadata)
      values (:'message_id'::uuid, :'conversation_id'::uuid, 'user', :'user_id', 'Private fixture question', '{"locale":"en"}'::jsonb);
    `, { message_id: messageId, conversation_id: conversationId, user_id: user.id });
    const { error: enqueueError } = await service.schema("atum").rpc("private_advisory_enqueue_round", {
      actor_user_id: user.id, target_conversation_id: conversationId, target_message_id: messageId, explicit_target: null, is_continue: false,
    });
    if (enqueueError) throw enqueueError;
    const [job] = await claimPrivateAdvisorySpecialistJobs(service, 1, { ownerUserId: user.id, conversationId });
    expect(job?.conversation_id).toBe(conversationId);
    if (!job) throw new Error("fixture_private_job_missing");
    expect(await processPrivateAdvisorySpecialistJob(service, job)).toBe("completed");
    const privatePin = sql(env.databaseUrl, `
      select invocation_app_version_id::text, terminal_reply_id::text
      from atum.private_advisory_turn_jobs where id = :'job_id'::uuid;
    `, { job_id: job.id });
    expect(privatePin.split("|")[0]).toBe(direct.versionId);
    expect(privatePin.split("|")[1]).toMatch(/^[0-9a-f-]{36}$/i);
    const request = JSON.parse(provider.received.at(-1)?.body ?? "{}") as { profile?: string; subject?: { subject_id?: string; installation_id?: string }; context?: { messages?: unknown[] } };
    expect(request).toMatchObject({ profile: "atum.turn-advisory/1" });
    expect(request.subject?.subject_id).toMatch(/^ps_[A-Za-z0-9_-]{43}$/);
    expect(request.subject?.installation_id).toMatch(/^[0-9a-f-]{36}$/i);
    expect(request.context?.messages).toEqual(expect.arrayContaining([expect.objectContaining({ id: messageId, text: "Private fixture question" })]));
    const replies = sql(env.databaseUrl, `
      select count(*)::text || '|' || coalesce(max(content), '')
      from atum.messages
      where conversation_id = :'conversation_id'::uuid and sender_type = 'specialist' and sender_id = :'specialist';
    `, { conversation_id: conversationId, specialist: direct.slug });
    expect(replies).toBe("1|fixture");
    const providerCallsAfterCompletion = provider.received.length;
    expect(await claimPrivateAdvisorySpecialistJobs(service, 1, { ownerUserId: user.id, conversationId })).toEqual([]);
    expect(provider.received).toHaveLength(providerCallsAfterCompletion);

    const withdrawnMessageId = randomUUID();
    sql(env.databaseUrl, `
      insert into atum.messages (id, conversation_id, sender_type, sender_id, content, metadata)
      values (:'message_id'::uuid, :'conversation_id'::uuid, 'user', :'user_id', 'Withdraw before provider', '{"locale":"en"}'::jsonb);
    `, { message_id: withdrawnMessageId, conversation_id: conversationId, user_id: user.id });
    const { error: withdrawnEnqueueError } = await service.schema("atum").rpc("private_advisory_enqueue_round", {
      actor_user_id: user.id, target_conversation_id: conversationId, target_message_id: withdrawnMessageId, explicit_target: null, is_continue: false,
    });
    if (withdrawnEnqueueError) throw withdrawnEnqueueError;
    const [withdrawnJob] = await claimPrivateAdvisorySpecialistJobs(service, 1, { ownerUserId: user.id, conversationId });
    if (!withdrawnJob) throw new Error("fixture_withdrawn_private_job_missing");
    const replacementVersion = randomUUID();
    sql(env.databaseUrl, `
      insert into atum.app_versions (id, app_id, version, runtime_kind, runtime_base_url, protocol_version, manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest)
      values (:'version_id'::uuid, :'app_id'::uuid, '1.0.1', 'remote', :'provider_url', 0, repeat('e',64), repeat('f',64), 'approved', 'passed', repeat('a',64));
      update atum.apps set active_version_id = :'version_id'::uuid where id = :'app_id'::uuid;
    `, { version_id: replacementVersion, app_id: direct.appId, provider_url: provider.url });
    const providerCalls = provider.received.length;
    expect(await processPrivateAdvisorySpecialistJob(service, withdrawnJob)).toBe("failed");
    expect(provider.received).toHaveLength(providerCalls);
    const withdrawnReplies = sql(env.databaseUrl, `select count(*) from atum.messages where conversation_id = :'conversation_id'::uuid and reply_to_message_id = :'message_id'::uuid;`, { conversation_id: conversationId, message_id: withdrawnMessageId });
    expect(withdrawnReplies).toBe("0");
    sql(env.databaseUrl, `update atum.apps set active_version_id = :'version_id'::uuid where id = :'app_id'::uuid;`, {
      app_id: direct.appId, version_id: direct.versionId,
    });
  });

  it("processes a linked shared-group room turn without sending private or direct context", async () => {
    const unsupportedConversationId = randomUUID();
    const unsupportedMessageId = randomUUID();
    sql(env.databaseUrl, `
      insert into atum.conversations (id, user_id, specialist, kind)
      values (:'conversation_id'::uuid, :'user_id'::uuid, :'specialist', 'specialist');
      insert into atum.conversation_participants (conversation_id, participant_type, user_id, specialist, display_name)
      values (:'conversation_id'::uuid, 'user', :'user_id'::uuid, null, 'Fixture owner'),
             (:'conversation_id'::uuid, 'specialist', null, :'specialist', 'Fixture Shared');
      insert into atum.messages (id, conversation_id, sender_type, sender_id, content, metadata)
      values (:'message_id'::uuid, :'conversation_id'::uuid, 'user', :'user_id', 'Do not run a shared-only app directly', '{"locale":"en"}'::jsonb);
    `, { conversation_id: unsupportedConversationId, message_id: unsupportedMessageId, user_id: user.id, specialist: shared.slug });
    const unsupportedJob = await claimSpecialistTurnJob(service, unsupportedMessageId, shared.slug);
    expect(unsupportedJob).not.toBeNull();
    if (!unsupportedJob) throw new Error("fixture_shared_only_direct_job_missing");
    const directProviderCalls = provider.received.length;
    expect(await processSpecialistTurnJob(service, unsupportedJob)).toBe("failed");
    expect(provider.received).toHaveLength(directProviderCalls);

    sql(env.databaseUrl, `
      update atum_private.group_runtime_settings
      set creation_enabled = true, addressing_enabled = true, shared_agents_enabled = true
      where singleton;
    `, {});
    const { data: created, error: createError } = await service.schema("atum").rpc("create_shared_group", {
      actor: user.id, title: "Fixture shared", humans: [peer.id], apps: [direct.slug], agents: [], operation_id: randomUUID(),
    });
    if (createError || !created?.conversation_id) throw createError ?? new Error("fixture_shared_room_missing");
    const conversationId = created.conversation_id as string;
    const peerMessageId = randomUUID();
    const peerContent = "Peer context for the shared room";
    const { error: peerMessageError } = await service.schema("atum").rpc("desktop_send_message", {
      actor_user_id: peer.id, target_conversation_id: conversationId, requested_client_message_id: peerMessageId,
      message_content: peerContent, message_locale: "en", target_reply_to_message_id: null, target_attachment_ids: [],
      normalized_request_fingerprint: createHash("sha256").update(peerContent).digest("hex"),
    });
    if (peerMessageError) throw new Error(`fixture_shared_peer_message_${peerMessageError.message}`);
    const messageId = randomUUID();
    const mention = `@Fixture Direct shared fixture`;
    const { error: messageError } = await service.schema("atum").rpc("desktop_enqueue_shared_group_message", {
      actor_user_id: user.id, target_conversation_id: conversationId, target_message_id: messageId,
      target_content: mention, target_locale: "en",
      target_mentions: {
        contract: "atum.addressed-mentions/1",
        targets: [{ target: { type: "specialist", id: direct.slug }, revision: 1, start_offset: 0, end_offset: "@Fixture Direct".length }],
      },
      target_reply_to_message_id: null, target_quoted_message: null,
    });
    if (messageError) throw new Error(`fixture_shared_addressed_message_${messageError.message}`);
    const [job] = await claimAddressedRoomJobs(service, 1);
    expect(job?.conversation_id).toBe(conversationId);
    if (!job) throw new Error("fixture_shared_room_job_missing");
    const providerCalls = provider.received.length;
    expect(await processAddressedRoomJob(service, job)).toBe("completed");
    expect(provider.received).toHaveLength(providerCalls + 1);
    expect(await claimAddressedRoomJobs(service, 1)).toEqual([]);

    const request = JSON.parse(provider.received.at(-1)?.body ?? "{}") as {
      profile?: string; subject?: { subject_id?: string; installation_id?: string };
      context?: { room?: { policy?: string; history?: { messages?: Array<{ text?: string; speaker?: { id?: string; display_name?: string } }> } } };
    };
    expect(request.profile).toBe("atum.turn-room/2");
    expect(request.context).toEqual(expect.objectContaining({
      channel: "atum", client: "desktop", room: expect.objectContaining({ policy: "shared_group" }), capabilities: { version: 1, enabled: [] },
    }));
    expect(Object.keys(request.context ?? {}).sort()).toEqual(["capabilities", "channel", "client", "room"]);
    expect(request).not.toHaveProperty("memory");
    expect(request.context).not.toHaveProperty("memory");
    expect(request.context).not.toHaveProperty("actions");
    const history = request.context?.room?.history?.messages ?? [];
    expect(history).toEqual(expect.arrayContaining([
      expect.objectContaining({ text: peerContent, speaker: expect.objectContaining({ display_name: "Fixture peer" }) }),
      expect.objectContaining({ text: mention, speaker: expect.objectContaining({ display_name: "Fixture owner" }) }),
    ]));
    expect(history.every(message => /^sp_[a-f0-9]{64}$/.test(message.speaker?.id ?? ""))).toBe(true);
    expect(JSON.stringify(request)).not.toContain(user.id);
    expect(JSON.stringify(request)).not.toContain(peer.id);
    const linkedIdentity = sql(env.databaseUrl, `
      select s.subject_token || '|' || i.id::text
      from atum.app_subjects s join atum.app_installations i on i.subject_id = s.id
      where s.app_id = :'app_id'::uuid and s.user_id = :'user_id'::uuid and i.user_id = :'user_id'::uuid;
    `, { app_id: direct.appId, user_id: user.id }).split("|");
    expect(request.subject).toMatchObject({ subject_id: linkedIdentity[0], installation_id: linkedIdentity[1] });
    const outcome = sql(env.databaseUrl, `
      select (select count(*) from atum.conversation_participants where conversation_id = :'conversation_id'::uuid
        and participant_type = 'user' and left_at is null)::text || '|' ||
        (select count(*) from atum.messages where conversation_id = :'conversation_id'::uuid
          and sender_type = 'specialist' and sender_id = :'specialist' and content = 'fixture')::text;
    `, { conversation_id: conversationId, specialist: direct.slug });
    expect(outcome).toBe("2|1");
  });

  it("keeps independently linked peer app identities isolated through peer disconnect", async () => {
    sql(env.databaseUrl, `
      select atum.set_app_launch_cohort_member(:'app_id'::uuid, :'peer_id'::uuid, true, 'fixture peer turn');
      with claim as (
        select (atum.create_app_claim(:'app_id'::uuid, :'version_id'::uuid, repeat('P', 43),
          'fixture-peer-claim', 600, 'https://fixture.example.test/linked', repeat('4', 64), repeat('5', 64))->>'claim_id')::uuid as id
      ) select atum.redeem_app_claim(id, :'peer_id'::uuid, 'fixture-peer-redeem', repeat('6', 64)) from claim;
      update atum.app_claim_lifecycle_outbox set delivered_at = clock_timestamp()
      where app_id = :'app_id'::uuid and delivered_at is null;
    `, { app_id: direct.appId, version_id: direct.versionId, peer_id: peer.id });
    const identities = sql(env.databaseUrl, `
      select s.user_id::text || '|' || s.subject_token || '|' || i.id::text
      from atum.app_subjects s join atum.app_installations i on i.subject_id = s.id
      where s.app_id = :'app_id'::uuid and s.user_id in (:'owner_id'::uuid, :'peer_id'::uuid)
      order by s.user_id;
    `, { app_id: direct.appId, owner_id: user.id, peer_id: peer.id }).split("\n").map(row => row.split("|"));
    const ownerIdentity = identities.find(([ownerId]) => ownerId === user.id);
    const peerIdentity = identities.find(([ownerId]) => ownerId === peer.id);
    expect(ownerIdentity).toBeDefined();
    expect(peerIdentity).toBeDefined();
    expect(peerIdentity?.[1]).not.toBe(ownerIdentity?.[1]);
    expect(peerIdentity?.[2]).not.toBe(ownerIdentity?.[2]);

    const peerHeaders = { authorization: `Bearer ${peer.token}` };
    const peerCatalog = await fetch(`${shell.url}/api/desktop/v1/apps`, { headers: peerHeaders });
    expect(peerCatalog.status).toBe(200);
    const peerApps = (await peerCatalog.json() as { apps: Array<{ app: string; link: { state: string } }> }).apps;
    expect(peerApps.find(app => app.app === direct.slug)).toMatchObject({ link: { state: "linked" } });
    const peerConnect = await fetch(`${shell.url}/api/desktop/v1/apps/${direct.slug}/connect/status`, { headers: peerHeaders });
    expect(peerConnect.status).toBe(200);
    expect(await peerConnect.json()).toMatchObject({ status: "linked", browser_step: "idle" });

    const disconnected = await fetch(`${shell.url}/api/identity/apps/${direct.slug}/disconnect`, {
      method: "POST", headers: { ...peerHeaders, "content-type": "application/json" }, body: "{}",
    });
    expect(disconnected.status).toBe(200);
    expect(await disconnected.json()).toMatchObject({ state: "unlinked" });
    const ownerConnect = await fetch(`${shell.url}/api/desktop/v1/apps/${direct.slug}/connect/status`, {
      headers: { authorization: `Bearer ${user.token}` },
    });
    expect(await ownerConnect.json()).toMatchObject({ status: "linked", browser_step: "idle" });
    const ownerAfterDisconnect = sql(env.databaseUrl, `
      select s.subject_token || '|' || i.id::text
      from atum.app_subjects s join atum.app_installations i on i.subject_id = s.id
      where s.app_id = :'app_id'::uuid and s.user_id = :'owner_id'::uuid;
    `, { app_id: direct.appId, owner_id: user.id });
    expect(ownerAfterDisconnect).toBe(`${ownerIdentity?.[1]}|${ownerIdentity?.[2]}`);

    const conversationId = randomUUID();
    const messageId = randomUUID();
    sql(env.databaseUrl, `
      insert into atum.conversations (id, user_id, specialist, kind)
      values (:'conversation_id'::uuid, :'user_id'::uuid, :'specialist', 'specialist');
      insert into atum.conversation_participants (conversation_id, participant_type, user_id, specialist, display_name)
      values (:'conversation_id'::uuid, 'user', :'user_id'::uuid, null, 'Fixture peer'),
             (:'conversation_id'::uuid, 'specialist', null, :'specialist', 'Fixture Direct');
    `, { conversation_id: conversationId, user_id: peer.id, specialist: direct.slug });
    const providerCalls = provider.received.length;
    const { error: disconnectedSendError } = await service.schema("atum").rpc("desktop_send_message", {
      actor_user_id: peer.id, target_conversation_id: conversationId, requested_client_message_id: messageId,
      message_content: "Peer is disconnected before provider", message_locale: "en", target_reply_to_message_id: null,
      target_attachment_ids: [], normalized_request_fingerprint: createHash("sha256").update("Peer is disconnected before provider").digest("hex"),
    });
    expect(disconnectedSendError?.message).toContain("app_connection_required");
    expect(provider.received).toHaveLength(providerCalls);
  });
  it("prepares workspace E2E fixtures through the approved runtime and pairwise authority", async () => {
    const appId = randomUUID();
    const slug = `workspace-${randomUUID().replaceAll("-", "").slice(0, 18)}`;
    const token = `workspace-token-${randomUUID()}`;
    const declaration = registration(appId, slug, true);
    sql(env.databaseUrl, `insert into atum.apps(id,slug,display_name,verification_tier,status)
      values(:'app'::uuid,:'slug','Workspace fixture','unverified','disabled');`, { app: appId, slug });
    vi.stubEnv("ATUM_APP_REGISTRATIONS_JSON", JSON.stringify([direct.registration, shared.registration, declaration]));
    vi.stubEnv("ATUM_APP_SERVICE_CREDENTIALS", JSON.stringify({
      [direct.slug]: { platform_to_app: [direct.token] },
      [shared.slug]: { platform_to_app: [shared.token] },
      [slug]: { platform_to_app: [token] },
    }));
    const freshOwner = await service.auth.admin.createUser({ email: `${slug}@example.test`, email_confirm: true });
    if (freshOwner.error || !freshOwner.data.user) throw freshOwner.error ?? new Error("workspace_owner_missing");
    const ownerId = freshOwner.data.user.id;
    const args = { databaseUrl: env.databaseUrl, ownerId, appId,
      manifestDigest: appRegistrationDigest(declaration), baseUrl: provider.url, token };
    registerWorkspaceProvider(args);
    const firstSubject = sql(env.databaseUrl, `select subject_token from atum.app_subjects
      where app_id=:'app'::uuid and user_id=:'owner'::uuid;`, { app: appId, owner: ownerId });
    const latestVersion = registerWorkspaceProvider(args);
    expect(await getSpecialistServiceConfig(slug, service)).toMatchObject({ kind: "remote", appVersionId: latestVersion });
    const { data, error } = await service.schema("atum").rpc("app_connection_state", {
      target_user_id: ownerId, target_app_id: appId,
    });
    expect(error).toBeNull();
    expect(data).toMatchObject({ state: "linked", readiness: "ready", pairwise_subject: firstSubject });
    expect(firstSubject).toMatch(/^ps_[A-Za-z0-9_-]{43}$/u);
  });

  it("serves Matrix domain slice-1 connection, disconnect, bot status, and consent revoke routes for desktop and iOS", async () => {
    const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), "../../../..");
    const mobileApiV1Root = resolve(repoRoot, "spec/mobile-native-api/v1");
    const mobileApiV15Root = resolve(repoRoot, "spec/mobile-native-api/v1.5");
    const wireDir = resolve(mobileApiV15Root, "fixtures/wire");
    const writeWire = process.env.ATUM_APP_REGISTRATION_SEAM_WRITE_WIRE === "1";

    type TokenFacts = { now: number; introspection: Record<string, unknown> };
    const v1Contract = JSON.parse(readFileSync(resolve(mobileApiV1Root, "contract.json"), "utf8")) as {
      placeholders: Record<"issuer" | "ios_matrix_client_id" | "ios_domain_client_id" | "mac_domain_client_id" | "browser_domain_client_id", string>;
    };
    const P = v1Contract.placeholders;
    const shiftFacts = (factsFile: string, subjectOverride: string) => {
      const loaded = JSON.parse(readFileSync(resolve(mobileApiV1Root, "fixtures", factsFile), "utf8")) as TokenFacts;
      const shift = Math.floor(Date.now() / 1000) - loaded.now;
      const moved: Record<string, unknown> = { ...loaded.introspection, sub: subjectOverride };
      for (const key of ["exp", "nbf", "iat"]) {
        if (typeof moved[key] === "number") moved[key] = (moved[key] as number) + shift;
      }
      return moved;
    };

    const manageSlug = "fixture-manage";
    const guestSlug = "fixture-guest";
    const manageAppId = "15100000-0000-4000-8000-000000000010";
    const manageVersionId = "15100000-0000-4000-8000-000000000011";
    const manageBotPrincipal = "15100000-0000-4000-8000-00000000b010";
    const guestAppId = "15100000-0000-4000-8000-000000000020";
    const guestVersionId = "15100000-0000-4000-8000-000000000021";
    const guestBotPrincipal = "15100000-0000-4000-8000-00000000b020";
    const manageReg: AppRegistration = {
      ...registration(manageAppId, manageSlug, true),
      specialist: {
        ...registration(manageAppId, manageSlug, true).specialist,
        name: "Fixture Manage",
        rosterOrder: 42,
      },
    };
    const guestReg: AppRegistration = {
      ...registration(guestAppId, guestSlug, true),
      ordinaryProfile: "atum.turn-memory/2",
      specialist: {
        ...registration(guestAppId, guestSlug, true).specialist,
        name: "Fixture Guest",
        rosterOrder: 43,
      },
    };

    vi.stubEnv("ATUM_APP_REGISTRATIONS_JSON", JSON.stringify([direct.registration, shared.registration, manageReg, guestReg]));
    vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED", "true");
    vi.stubEnv("ATUM_MATRIX_ISSUER", P.issuer);
    vi.stubEnv("ATUM_MATRIX_NATIVE_CLIENT_ID", P.mac_domain_client_id);
    vi.stubEnv("ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID", P.ios_domain_client_id);
    vi.stubEnv("ATUM_MATRIX_IOS_MATRIX_CLIENT_ID", P.ios_matrix_client_id);
    vi.stubEnv("ATUM_MATRIX_INTROSPECTION_CLIENT_ID", "01JREADERXPQ7R8S9T0V2W3X4Y");
    vi.stubEnv("ATUM_MATRIX_INTROSPECTION_CLIENT_SECRET", "test-only");
    vi.stubEnv("ATUM_MATRIX_OPERATOR_CLIENT_ID", "01JOPERATRPQ7R8S9T0V2W3X4Y");
    vi.stubEnv("ATUM_MATRIX_OPERATOR_CLIENT_SECRET", "test-only");
    vi.stubEnv("ATUM_MATRIX_ADMIN_BASE_URL", "https://admin.atum.test/");
    vi.stubEnv("ATUM_APP_BOTS_ENABLED", "true");
    vi.stubEnv("ATUM_MATRIX_APP_LINKS_ENABLED", "true");
    vi.stubEnv("ATUM_LINK_INITIATION_ENABLED", "true");
    vi.stubEnv("ATUM_APP_LAUNCH_ISSUER_ORIGIN", "https://api.atumplatform.com");

    // Seed both synthetic Matrix apps, their active bots, published devices, and launch eligibility.
    sql(env.databaseUrl, `
      insert into atum.apps (id, slug, display_name, verification_tier, status)
      values (:'manage_app'::uuid, :'manage_slug', 'Fixture Manage', 'unverified', 'disabled'),
             (:'guest_app'::uuid, :'guest_slug', 'Fixture Guest', 'unverified', 'disabled');
      insert into atum.app_versions (id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
        manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest)
      values (:'manage_ver'::uuid, :'manage_app'::uuid, '1.0.0', 'remote', :'provider_url', 0,
        :'manage_digest', repeat('1', 64), 'approved', 'passed', repeat('2', 64)),
             (:'guest_ver'::uuid, :'guest_app'::uuid, '1.0.0', 'remote', :'provider_url', 0,
        :'guest_digest', repeat('3', 64), 'approved', 'passed', repeat('4', 64));
      update atum.apps set active_version_id = :'manage_ver'::uuid,
        status = 'active', connection_required = true, launch_policy = 'linked_only',
        room_context_profile = 'atum.turn-room/2'
        where id = :'manage_app'::uuid;
      update atum.apps set active_version_id = :'guest_ver'::uuid,
        status = 'active', connection_required = true, launch_policy = 'linked_only',
        room_context_profile = 'atum.turn-room/2'
        where id = :'guest_app'::uuid;
      insert into atum.app_claim_return_uris (app_id, app_version_id, return_uri)
      values (:'manage_app'::uuid, :'manage_ver'::uuid, 'https://fixture.example.test/linked'),
             (:'guest_app'::uuid, :'guest_ver'::uuid, 'https://fixture.example.test/linked');
      select atum.configure_app_launch_eligibility(:'manage_app'::uuid, true, 'fixture slice1 manage', false);
      select atum.configure_app_launch_eligibility(:'guest_app'::uuid, true, 'fixture slice1 guest', false);
      insert into atum.principals (id, kind)
      values (:'manage_bot_p'::uuid, 'app'), (:'guest_bot_p'::uuid, 'app');
      insert into atum_private.app_bots (
        app_id, slug, principal, issuer, mas_user, matrix_user, handle, display_name,
        avatar_path, avatar_sha256, direct_profile, group_profile, groups_enabled, guest_enabled,
        disclosure_version, open_route, purchase_route, state, lease_expires_at
      ) values (
        :'manage_app'::uuid, :'manage_slug', :'manage_bot_p'::uuid, :'issuer', 'FIXTUREMANAGEBOT',
        '@app-fixture-manage:atumplatform.com', 'fixture_manage_bot', 'Fixture Manage',
        '/specialists/fixture-manage.png', repeat('a', 64), 'atum.turn-memory/1', 'atum.turn-room/1',
        false, false, 1, 'chat', 'chat', 'active', clock_timestamp() + interval '1 hour'
      ), (
        :'guest_app'::uuid, :'guest_slug', :'guest_bot_p'::uuid, :'issuer', 'FIXTUREGUESTBOT',
        '@app-fixture-guest:atumplatform.com', 'fixture_guest_bot', 'Fixture Guest',
        '/specialists/fixture-guest.png', repeat('b', 64), 'atum.turn-memory/2', 'atum.turn-room/1',
        false, true, 1, 'chat', 'chat', 'active', clock_timestamp() + interval '1 hour'
      );
      insert into atum_private.app_bot_devices (app_id, generation, device_id, ed25519, curve25519, published_at)
      values (:'manage_app'::uuid, 1, 'FIXTURE_MANAGE_1', repeat('A', 43), repeat('B', 43), clock_timestamp()),
             (:'guest_app'::uuid, 1, 'FIXTURE_GUEST_1', repeat('C', 43), repeat('D', 43), clock_timestamp());
    `, {
      manage_app: manageAppId, manage_slug: manageSlug, manage_ver: manageVersionId, manage_bot_p: manageBotPrincipal,
      guest_app: guestAppId, guest_slug: guestSlug, guest_ver: guestVersionId, guest_bot_p: guestBotPrincipal,
      provider_url: provider.url, issuer: P.issuer,
      manage_digest: appRegistrationDigest(manageReg), guest_digest: appRegistrationDigest(guestReg),
    });

    type ClientKind = "desktop" | "ios";
    const tokenReplies = new Map<string, Record<string, unknown>>([
      ["seam-desktop-linked", shiftFacts("native-mac-domain-token.facts.json", "01JZZZZZZZZZZZZZZZZZZZZZD1")],
      ["seam-desktop-never", shiftFacts("native-mac-domain-token.facts.json", "01JZZZZZZZZZZZZZZZZZZZZZD2")],
      ["seam-ios-linked", shiftFacts("native-ios-domain-token.facts.json", "01JZZZZZZZZZZZZZZZZZZZZZI1")],
      ["seam-ios-never", shiftFacts("native-ios-domain-token.facts.json", "01JZZZZZZZZZZZZZZZZZZZZZI2")],
    ]);

    masFetchState.fetch.mockImplementation(async (input: string | URL | Request, init?: RequestInit) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
      if (url === `${P.issuer}.well-known/openid-configuration`) {
        return Response.json({ issuer: P.issuer, introspection_endpoint: `${P.issuer}oauth2/introspect` });
      }
      if (url === `${P.issuer}oauth2/introspect`) {
        const token = new URLSearchParams(String(init?.body ?? "")).get("token") ?? "";
        return Response.json(tokenReplies.get(token) ?? { active: false });
      }
      throw new Error(`unexpected_mas_fetch:${url}`);
    });

    const resolvePrincipal = (subject: string) => {
      const row = JSON.parse(sql(env.databaseUrl,
        `select atum.matrix_resolve_principal_named(:'issuer', :'subject', 'Fixture Matrix Owner')::text;`,
        { issuer: P.issuer, subject })) as { principal: string };
      return row.principal;
    };

    const linkPrincipalToApp = (principalId: string, targetAppId: string, targetVersionId: string, origin: ClientKind, salt: string) => {
      const hex = (tag: string) => createHash("sha256").update(`${salt}:${tag}`).digest("hex");
      const redirect = origin === "ios"
        ? `https://api.atumplatform.com/atum/app-link/${"I".repeat(43)}`
        : `http://127.0.0.1:54321/atum/app-link/${"P".repeat(43)}`;
      sql(env.databaseUrl, `
        select set_config('seam.init', (atum.matrix_issue_app_link_initiation_v2(
          :'principal'::uuid, :'app_id'::uuid, :'origin',
          :'ticket_hash', :'attempt_hash', :'redirect_uri', 120, 1800
        )->>'initiation_id'), false);
        select atum.bind_app_link_initiation_v2(:'ticket_hash', :'attempt_hash');
        select set_config('seam.claim', (atum.create_bound_app_claim(
          :'app_id'::uuid, :'version_id'::uuid, :'claim_token', :'create_key',
          600, 'https://fixture.example.test/linked', :'claim_hash', :'verifier_hash', :'attempt_hash'
        )->>'claim_id'), false);
        select atum.matrix_attach_app_claim(:'claim_hash', :'return_hash');
        select atum.matrix_confirm_app_link(
          :'principal'::uuid, :'app_id'::uuid, current_setting('seam.init')::uuid, :'return_hash'
        );
        update atum.app_claim_lifecycle_outbox set delivered_at = clock_timestamp()
        where claim_id = current_setting('seam.claim')::uuid and delivered_at is null;
      `, {
        principal: principalId, app_id: targetAppId, version_id: targetVersionId, origin,
        ticket_hash: hex("ticket"), attempt_hash: hex("attempt"), claim_hash: hex("claim"),
        verifier_hash: hex("verifier"), return_hash: hex("return"),
        claim_token: `${salt.replaceAll(/[^A-Za-z0-9]/gu, "")}${"M".repeat(43)}`.slice(0, 43),
        create_key: `seam-create-${salt}`, redirect_uri: redirect,
      });
    };

    // Explicit single list of volatile fields normalized when comparing live verify-mode
    // responses against fixed committed captures (every other field is compared verbatim).
    const SLICE1_VOLATILE_FIELDS = [
      {
        path: "consent.accepted_at",
        pattern: /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/u,
        placeholder: "<timestamp>",
      },
      {
        path: "initiation.initiation_id",
        pattern: /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iu,
        placeholder: "<uuid>",
      },
    ] as const;
    const volatileFieldByPath = new Map<string, (typeof SLICE1_VOLATILE_FIELDS)[number]>(
      SLICE1_VOLATILE_FIELDS.map((entry) => [entry.path, entry]),
    );

    const normalizeVolatile = (value: unknown, path = ""): unknown => {
      if (Array.isArray(value)) return value.map((item, idx) => normalizeVolatile(item, `${path}[${idx}]`));
      if (value && typeof value === "object") {
        const out: Record<string, unknown> = {};
        for (const [key, child] of Object.entries(value)) {
          const fieldPath = path ? `${path}.${key}` : key;
          const volatile = volatileFieldByPath.get(fieldPath);
          if (volatile && typeof child === "string") {
            expect(child, fieldPath).toMatch(volatile.pattern);
            out[key] = volatile.placeholder;
          } else {
            out[key] = normalizeVolatile(child, fieldPath);
          }
        }
        return out;
      }
      return value;
    };

    const assertBotStatusAuthority = (payload: Record<string, unknown>, label: string) => {
      expect(() => canonicalRoomId(payload.room_id), `${label}: canonical room_id`).not.toThrow();
      if (payload.bot !== null) {
        const parsed = AppBotSchema.safeParse(payload.bot);
        expect(parsed.success, `${label}: AppBotSchema`).toBe(true);
      }
    };

    const callRoute = async (bearer: string, method: "GET" | "POST" | "DELETE", path: string, body?: unknown) => {
      const headers: Record<string, string> = { authorization: `Bearer ${bearer}` };
      if (body !== undefined) headers["content-type"] = "application/json";
      const response = await fetch(`${shell.url}${path}`, {
        method, headers, ...(body === undefined ? {} : { body: JSON.stringify(body) }),
      });
      // Capture exact response bytes before parsing a copy for state assertions.
      const bytes = Buffer.from(await response.arrayBuffer());
      const text = bytes.toString("utf8");
      expect(response.status, `${method} ${path} -> ${text}`).toBe(200);
      expect(response.headers.get("cache-control")).toContain("no-store");
      expect(text).not.toMatch(/pairwise_subject|installation_id|link_epoch/u);
      return { bytes, json: JSON.parse(text) as Record<string, unknown> };
    };

    const captured = new Map<string, Buffer>();
    for (const client of ["desktop", "ios"] as const) {
      const linkedBearer = `seam-${client}-linked`;
      const neverBearer = `seam-${client}-never`;
      const linkedPrincipal = resolvePrincipal(String(tokenReplies.get(linkedBearer)!.sub));
      resolvePrincipal(String(tokenReplies.get(neverBearer)!.sub));

      linkPrincipalToApp(linkedPrincipal, manageAppId, manageVersionId, client, `${client}-manage`);
      linkPrincipalToApp(linkedPrincipal, guestAppId, guestVersionId, client, `${client}-guest`);

      const record = (name: string, payload: { bytes: Buffer; json: Record<string, unknown> }) => {
        const file = `${client}.${name}.response.json`;
        captured.set(file, payload.bytes);
        return payload.json;
      };

      // 1. GET connection: linked (ready), never linked
      const connLinked = record("connection-linked", await callRoute(linkedBearer, "GET", `/api/matrix/v1/apps/${manageSlug}/connection`));
      expect(connLinked).toMatchObject({
        app: { slug: manageSlug },
        connection: { state: "linked", connectionRequired: true, available: true, readiness: "ready" },
      });
      const connNever = record("connection-never-linked", await callRoute(neverBearer, "GET", `/api/matrix/v1/apps/${manageSlug}/connection`));
      expect(connNever).toMatchObject({
        app: { slug: manageSlug },
        connection: { state: "never_linked", connectionRequired: true, available: true, readiness: "not_linked" },
        initiation: { step: "idle" },
      });

      // 2. GET bot: required -> POST consent -> GET bot: accepted -> DELETE consent: revoked
      const botRequired = record("bot-status-required", await callRoute(linkedBearer, "GET", `/api/matrix/v1/apps/${manageSlug}/bot`));
      assertBotStatusAuthority(botRequired, `${client}.bot-status-required`);
      expect(botRequired).toMatchObject({
        profile: "atum.app-bot-status/1",
        consent: { state: "required", disclosure_version: 1, locale: null },
        link: { state: "linked", ready: true, available: true },
        guest: { enabled: false, state: "unsupported" },
        room_id: null,
      });

      await callRoute(linkedBearer, "POST", `/api/matrix/v1/apps/${manageSlug}/bot/consent`, { disclosure_version: 1, locale: "vi" });
      const botAccepted = record("bot-status-accepted", await callRoute(linkedBearer, "GET", `/api/matrix/v1/apps/${manageSlug}/bot`));
      assertBotStatusAuthority(botAccepted, `${client}.bot-status-accepted`);
      expect(botAccepted).toMatchObject({
        profile: "atum.app-bot-status/1",
        consent: { state: "accepted", disclosure_version: 1, locale: "vi" },
        link: { state: "linked", ready: true, available: true },
        guest: { enabled: false, state: "unsupported" },
        room_id: null,
      });

      const botRevoked = record("bot-consent-revoked", await callRoute(linkedBearer, "DELETE", `/api/matrix/v1/apps/${manageSlug}/bot/consent`));
      assertBotStatusAuthority(botRevoked, `${client}.bot-consent-revoked`);
      expect(botRevoked).toMatchObject({
        profile: "atum.app-bot-status/1",
        consent: { state: "revoked", disclosure_version: 1, locale: null },
        link: { state: "linked", ready: true, available: true },
        guest: { enabled: false, state: "unsupported" },
        room_id: null,
      });

      // 3. POST disconnect: unlinked (with proxyCleanup) + GET connection: unlinked cleanup pending; POST disconnect: never_linked
      const discUnlinked = record("disconnect-unlinked", await callRoute(linkedBearer, "POST", `/api/matrix/v1/apps/${manageSlug}/disconnect`, {}));
      expect(discUnlinked).toEqual({ state: "unlinked", proxyCleanup: "complete" });

      const connUnlinkedPending = record("connection-unlinked-cleanup-pending", await callRoute(linkedBearer, "GET", `/api/matrix/v1/apps/${manageSlug}/connection`));
      expect(connUnlinkedPending).toMatchObject({
        app: { slug: manageSlug },
        connection: { state: "unlinked", connectionRequired: true, available: true, readiness: "not_linked", cleanup: "pending" },
      });

      const discNever = record("disconnect-never-linked", await callRoute(neverBearer, "POST", `/api/matrix/v1/apps/${manageSlug}/disconnect`, {}));
      expect(discNever).toEqual({ state: "never_linked", proxyCleanup: "complete" });

      // 4. Guest-enabled app: accept consent while linked -> disconnect (revokes consent in same tx) -> status after unlink -> agree again -> status after re-consent
      await callRoute(linkedBearer, "POST", `/api/matrix/v1/apps/${guestSlug}/bot/consent`, { disclosure_version: 1, locale: "vi" });
      const guestDisc = await callRoute(linkedBearer, "POST", `/api/matrix/v1/apps/${guestSlug}/disconnect`, {});
      expect(guestDisc.json).toEqual({ state: "unlinked", proxyCleanup: "complete" });

      const guestAfterUnlink = record("bot-status-guest-after-unlink", await callRoute(linkedBearer, "GET", `/api/matrix/v1/apps/${guestSlug}/bot`));
      assertBotStatusAuthority(guestAfterUnlink, `${client}.bot-status-guest-after-unlink`);
      expect(guestAfterUnlink).toMatchObject({
        profile: "atum.app-bot-status/1",
        consent: { state: "revoked", disclosure_version: 1, locale: null },
        link: { state: "unlinked", ready: false, available: true },
        guest: { enabled: true, state: "start_required" },
        room_id: null,
      });

      await callRoute(linkedBearer, "POST", `/api/matrix/v1/apps/${guestSlug}/bot/consent`, { disclosure_version: 1, locale: "vi" });
      const guestAfterReconsent = record("bot-status-guest-after-reconsent", await callRoute(linkedBearer, "GET", `/api/matrix/v1/apps/${guestSlug}/bot`));
      assertBotStatusAuthority(guestAfterReconsent, `${client}.bot-status-guest-after-reconsent`);
      expect(guestAfterReconsent).toMatchObject({
        profile: "atum.app-bot-status/1",
        consent: { state: "accepted", disclosure_version: 1, locale: "vi" },
        link: { state: "unlinked", ready: false, available: true },
        guest: { enabled: true, state: "ready" },
        room_id: null,
      });
    }

    expect(captured.size).toBe(20);
    const expectedPackPaths = [...captured.keys()]
      .map((file) => `fixtures/wire/${file}`)
      .sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));
    const v15Contract = JSON.parse(readFileSync(resolve(mobileApiV15Root, "contract.json"), "utf8")) as {
      pack_files?: string[];
      fixtures?: Array<{ file: string; message: string; expect: string }>;
    };
    const declaredFixtures = (v15Contract.fixtures ?? [])
      .map((entry) => entry.file)
      .sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));
    const declaredPackFixtures = (v15Contract.pack_files ?? [])
      .filter((file) => file.startsWith("fixtures/"))
      .sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));
    expect(declaredFixtures, "spec/mobile-native-api/v1.5/contract.json fixtures inventory").toEqual(expectedPackPaths);
    expect(declaredPackFixtures, "spec/mobile-native-api/v1.5/contract.json pack_files inventory").toEqual(expectedPackPaths);

    if (writeWire) {
      mkdirSync(wireDir, { recursive: true });
      for (const [file, bytes] of captured) {
        writeFileSync(resolve(wireDir, file), bytes);
      }
    } else {
      const messageByFile = new Map((v15Contract.fixtures ?? []).map((entry) => [entry.file, entry.message]));
      for (const [file, bytes] of captured) {
        const fixturePath = resolve(wireDir, file);
        expect(existsSync(fixturePath), `missing committed wire fixture ${file}`).toBe(true);
        const committed = JSON.parse(readFileSync(fixturePath, "utf8")) as Record<string, unknown>;
        if (messageByFile.get(`fixtures/wire/${file}`) === "wire.app_bot_status.response") {
          assertBotStatusAuthority(committed, `committed:${file}`);
        }
        expect(normalizeVolatile(JSON.parse(bytes.toString("utf8"))), file).toEqual(normalizeVolatile(committed));
      }
      // Verify the frozen pack digest, strict JSON bytes, and schemas without re-pinning.
      execFileSync("node", ["spec/_tools/contract_pack.mjs", "spec/mobile-native-api/v1.5"], {
        cwd: repoRoot, stdio: "pipe",
      });
      execFileSync("python3", ["spec/_tools/contract_pack.py", "spec/mobile-native-api/v1.5"], {
        cwd: repoRoot, stdio: "pipe",
      });
    }
  });

});
