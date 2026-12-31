import assert from "node:assert/strict";
import test from "node:test";
import { GoogleErrorSchema } from "@atum/protocol";
import {
  GOOGLE_CONNECTION_PROFILE,
  GOOGLE_SCOPES,
  googleCallbackPage,
  googleConnectionAuthority,
  googleIdentity,
  invalidateCachedGoogleAccessToken,
  invalidateCachedGoogleAccessTokenByValue,
  openGoogleCredential,
  sealGoogleCredential,
  wantsHtml,
} from "./google-connection-authority.ts";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { domainRpcError } from "./domain-rpc-error.ts";

const owner = { issuer: "https://issuer.test", subject: "owner", principal: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" };
const agent = "11111111-1111-4111-8111-111111111111";
const executor = "22222222-2222-4222-8222-222222222222";
const operation = "33333333-3333-4333-8333-333333333333";
const requestId = "44444444-4444-4444-8444-444444444444";
const lease = "55555555-5555-4555-8555-555555555555";
const invocation = "66666666-6666-4666-8666-666666666666";
const controller = "77777777-7777-4777-8777-777777777777";
const key = Buffer.alloc(32, 7);
const env = {
  ATUM_MATRIX_GOOGLE_ENABLED: "true",
  ATUM_GOOGLE_WEB_CLIENT_ID: "synthetic.apps.googleusercontent.com",
  ATUM_GOOGLE_WEB_CLIENT_SECRET: "synthetic-client-secret",
  ATUM_GOOGLE_REDIRECT_URI: "https://api.atum.test/api/matrix/v1/google/callback",
  GOOGLE_GRANT_SEALING_KEY: key.toString("base64url"),
  ATUM_GOOGLE_GRANT_SEALING_KEY_VERSION: "1",
};
const fixedRandom = (size: number) => Buffer.alloc(size, 9);

// The id_token Google returns on the code exchange, as its payload alone matters here (the exchange is a direct TLS call).
function idToken(claims: Record<string, unknown> = {}) {
  const part = (value: unknown) => Buffer.from(JSON.stringify(value)).toString("base64url");
  return `${part({ alg: "RS256" })}.${part({ iss: "https://accounts.google.com", aud: env.ATUM_GOOGLE_WEB_CLIENT_ID,
    exp: Math.floor(Date.now() / 1000) + 3600, sub: "1001", email: "Owner@Example.com", email_verified: true, ...claims })}.sig`;
}

function request(path: string, method: "GET" | "POST", body?: unknown) {
  return new Request(`https://api.atum.test${path}`, {
    method,
    ...(body === undefined ? {} : { headers: { "content-type": "application/json" }, body: JSON.stringify(body) }),
  });
}

test("sealed Google custody is purpose-, owner- and operation-bound", () => {
  const sealed = sealGoogleCredential("refresh-synthetic", key, "refresh", owner.principal, undefined, fixedRandom);
  assert.match(sealed, /^v1[.]/u);
  assert.equal(openGoogleCredential(sealed, key, "refresh", owner.principal), "refresh-synthetic");
  assert.throws(() => openGoogleCredential(sealed, key, "refresh", agent));
  const pkce = sealGoogleCredential("pkce-synthetic", key, "pkce", owner.principal, operation, fixedRandom);
  assert.equal(openGoogleCredential(pkce, key, "pkce", owner.principal, operation), "pkce-synthetic");
  assert.throws(() => openGoogleCredential(pkce, key, "pkce", owner.principal, requestId));
  assert.throws(() => sealGoogleCredential("carriage\rreturn", key, "refresh", owner.principal, undefined, fixedRandom));
  assert.throws(() => sealGoogleCredential("line\nbreak", key, "refresh", owner.principal, undefined, fixedRandom));
  assert.throws(() => sealGoogleCredential("nul\0byte", key, "refresh", owner.principal, undefined, fixedRandom));
});

test("callback records a Google refusal even when the provider supplies error_uri", async () => {
  const state = Buffer.alloc(32, 3).toString("base64url");
  const verifier = Buffer.alloc(32, 4).toString("base64url");
  const sealedPkce = sealGoogleCredential(JSON.stringify({ state, verifier }), key, "pkce", owner.principal, operation, fixedRandom);
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const authority = googleConnectionAuthority(async (name, args) => {
    calls.push({ name, args });
    if (name === "google_connection_callback_take") return { state: "exchange", operationId: operation,
      ownerPrincipal: owner.principal, returnTo: "desktop", verifierCiphertext: sealedPkce, keyVersion: 1 };
    if (name === "google_connection_callback_finish") return {
      profile: GOOGLE_CONNECTION_PROFILE, state: "refused", operationId: operation, reason: "provider_refused",
    };
    throw new Error(`unexpected ${name}`);
  }, { env: () => env });
  const response = await authority.callback(request(`/api/matrix/v1/google/callback?state=${state}&error=access_denied&error_uri=https%3A%2F%2Fsupport.google.com`, "GET"));
  assert.deepEqual([response.status, await response.json()], [200,
    { profile: GOOGLE_CONNECTION_PROFILE, state: "refused", operationId: operation, reason: "provider_refused" }]);
  const finish = calls.find(call => call.name === "google_connection_callback_finish")!;
  assert.deepEqual(finish.args.p_input, {
    profile: GOOGLE_CONNECTION_PROFILE, state: "refused", reason: "provider_refused",
  });
});

test("connect stores only sealed PKCE custody and returns the exact Google authorization offer", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const authority = googleConnectionAuthority(async (name, args) => {
    calls.push({ name, args });
    const input = args.p_input as Record<string, unknown>;
    return { operationId: input.operationId, state: "pending", expiresAt: 1_791_101_400_000,
      returnTo: input.returnTo, stateHash: input.stateHash,
      verifierCiphertext: input.verifierCiphertext, keyVersion: input.keyVersion };
  }, { env: () => env, now: () => 1_791_100_800_000, randomBytes: fixedRandom,
    randomUUID: () => operation });
  const response = await authority.owner(owner, request("/api/matrix/v1/google/connect", "POST", {
    profile: GOOGLE_CONNECTION_PROFILE, requestId, returnTo: "desktop",
  }), "google-connect");
  assert.equal(response.status, 200);
  const body = await response.json();
  assert.equal(body.operationId, operation);
  const authorize = new URL(body.authorizeUrl);
  assert.equal(authorize.origin + authorize.pathname, "https://accounts.google.com/o/oauth2/v2/auth");
  assert.equal(authorize.searchParams.get("scope"), GOOGLE_SCOPES.join(" "));
  assert.equal(authorize.searchParams.get("code_challenge_method"), "S256");
  assert.ok(authorize.searchParams.get("state"));
  assert.doesNotMatch(JSON.stringify(body), /client-secret|sealing|verifier|refresh/iu);
  assert.equal(calls[0]?.name, "google_connection_begin");
  const stored = calls[0]?.args.p_input as Record<string, unknown>;
  assert.equal(calls[0]?.args.p_owner, owner.principal);
  assert.match(String(stored.verifierCiphertext), /^v1[.]/u);
  assert.ok(!Object.hasOwn(stored, "clientSecret") && !Object.hasOwn(stored, "sealingKey"));
});

test("callback exchanges one code and persists only Shell-sealed refresh ciphertext", async () => {
  const state = Buffer.alloc(32, 3).toString("base64url");
  const verifier = Buffer.alloc(32, 4).toString("base64url");
  const sealedPkce = sealGoogleCredential(JSON.stringify({ state, verifier }), key, "pkce", owner.principal, operation, fixedRandom);
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  let providerBody = "";
  const authority = googleConnectionAuthority(async (name, args) => {
    calls.push({ name, args });
    if (name === "google_connection_callback_take") return { state: "exchange", operationId: operation,
      ownerPrincipal: owner.principal, returnTo: "mobile", verifierCiphertext: sealedPkce, keyVersion: 1 };
    if (name === "google_connection_callback_finish") return {
      profile: GOOGLE_CONNECTION_PROFILE, state: "connected", operationId: operation,
    };
    throw new Error(`unexpected ${name}`);
  }, { env: () => env, randomBytes: fixedRandom, fetchImpl: async (_url, init) => {
    providerBody = String(init?.body);
    return new Response(JSON.stringify({ access_token: "ya29.synthetic-access-token-1234567890", token_type: "Bearer",
      expires_in: 3600, refresh_token: "synthetic-refresh-token", scope: GOOGLE_SCOPES.join(" "), id_token: idToken() }),
    { status: 200, headers: { "content-type": "application/json" } });
  } });
  const response = await authority.callback(request(`/api/matrix/v1/google/callback?state=${state}&code=synthetic-code`, "GET"));
  assert.deepEqual([response.status, await response.json()], [200,
    { profile: GOOGLE_CONNECTION_PROFILE, state: "connected", operationId: operation }]);
  assert.match(providerBody, /code=synthetic-code/u);
  assert.match(providerBody, /code_verifier=/u);
  assert.match(providerBody, /client_secret=synthetic-client-secret/u);
  const finish = calls.find(call => call.name === "google_connection_callback_finish")!;
  const stored = finish.args.p_input as Record<string, unknown>;
  assert.match(String(stored.refreshCiphertext), /^v1[.]/u);
  assert.doesNotMatch(JSON.stringify(finish.args), /synthetic-refresh-token|synthetic-code|client-secret/u);
  assert.deepEqual(stored.scopes, GOOGLE_SCOPES);
  assert.equal(stored.googleSub, "1001", "the verified Google subject travels to SQL with the grant");
  assert.equal(stored.googleEmail, "owner@example.com", "and so does the verified email, lower-cased");
  assert.doesNotMatch(JSON.stringify(finish.args), /id_token|RS256/u, "the id_token itself is never stored or forwarded");
});

test("owner and controller token mint expose only a bounded access token", async () => {
  const refreshCiphertext = sealGoogleCredential("synthetic-refresh-token", key, "refresh", owner.principal, undefined, fixedRandom);
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc = async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    if (["google_owner_token_prepare", "google_controller_token_prepare"].includes(name)) return {
      ownerPrincipal: owner.principal, agentPrincipal: agent, revision: 2, refreshCiphertext,
      keyVersion: 1, scopes: [...GOOGLE_SCOPES], latchedAt: 1_791_100_800_000,
    };
    if (["google_owner_token_confirm", "google_controller_token_confirm"].includes(name)) return true;
    throw new Error(`unexpected ${name}`);
  };
  const authority = googleConnectionAuthority(rpc, { env: () => env, now: () => 1_791_100_800_000,
    fetchImpl: async (_url, init) => {
      assert.match(String(init?.body), /refresh_token=synthetic-refresh-token/u);
      return new Response(JSON.stringify({ access_token: "ya29.synthetic-access-token-1234567890",
        token_type: "Bearer", expires_in: 1800, scope: GOOGLE_SCOPES.join(" ") }), { status: 200 });
    } });
  const ownerResponse = await authority.owner(owner, request(`/api/matrix/v1/agents/${agent}/google-token`, "POST", {
    profile: GOOGLE_CONNECTION_PROFILE, requestId,
  }), { kind: "agent", id: agent, action: "google-token" });
  const ownerBody = await ownerResponse.json();
  assert.equal(ownerResponse.status, 200);assert.equal(ownerBody.expiresAt, 1_791_102_600_000);
  assert.doesNotMatch(JSON.stringify(ownerBody), /refresh|ciphertext/iu);
  const controllerBody = await authority.controllerToken(controller, "a".repeat(64), {
    profile: GOOGLE_CONNECTION_PROFILE, operation: "mint", requestId, executorId: executor,
    leaseToken: lease, invocationId: invocation,
  });
  assert.equal(controllerBody.latchState, "latched");
  assert.deepEqual(calls.map(call => call.name), ["google_owner_token_prepare", "google_owner_token_confirm",
    "google_controller_token_prepare", "google_controller_token_confirm"]);
});

test("permanent refresh failure closes attention and maps invalid_grant truthfully without leaking provider body", async () => {
  const refreshCiphertext = sealGoogleCredential("synthetic-refresh-token", key, "refresh", owner.principal, undefined, fixedRandom);
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const authority = googleConnectionAuthority(async (name, args) => {
    calls.push({ name, args });
    if (name === "google_owner_token_prepare") return { ownerPrincipal: owner.principal, agentPrincipal: agent,
      revision: 3, refreshCiphertext, keyVersion: 1, scopes: [...GOOGLE_SCOPES], latchedAt: 1 };
    if (name === "google_connection_token_failed_if_current") return true;
    throw new Error(`unexpected ${name}`);
  }, { env: () => env, fetchImpl: async () => new Response(JSON.stringify({ error: "invalid_grant",
    error_description: "private provider text" }), { status: 400 }) });
  const response = await authority.owner(owner, request(`/api/matrix/v1/agents/${agent}/google-token`, "POST", {
    profile: GOOGLE_CONNECTION_PROFILE, requestId,
  }), { kind: "agent", id: agent, action: "google-token" });
  const body = await response.json();
  assert.equal(response.status, 403);
  assert.deepEqual(body, { error: "matrix_403", details: { reason: "not_connected" } });
  assert.doesNotMatch(JSON.stringify(body), /private provider text|synthetic-refresh-token/u);
  assert.equal(GoogleErrorSchema.safeParse(body).success, true);
  assert.deepEqual(calls.map(c => c.name), ["google_owner_token_prepare", "google_connection_token_failed_if_current"]);
  assert.deepEqual(calls[1]!.args, {
    p_owner: owner.principal,
    p_revision: 3,
    p_expected_refresh_ciphertext: refreshCiphertext,
  });
});

test("disconnect racing refresh discards the access token before it reaches a consumer", async () => {
  const refreshCiphertext = sealGoogleCredential("synthetic-refresh-token", key, "refresh", owner.principal, undefined, fixedRandom);
  const calls: string[] = [];
  const authority = googleConnectionAuthority(async (name) => {
    calls.push(name);
    if (name === "google_owner_token_prepare") return { ownerPrincipal: owner.principal, agentPrincipal: agent,
      revision: 3, refreshCiphertext, keyVersion: 1, scopes: [...GOOGLE_SCOPES], latchedAt: 1 };
    if (name === "google_owner_token_confirm") return false;
    throw new Error(`unexpected ${name}`);
  }, { env: () => env, fetchImpl: async () => new Response(JSON.stringify({
    access_token: "ya29.synthetic-access-token-1234567890", token_type: "Bearer",
    expires_in: 3600, scope: GOOGLE_SCOPES.join(" "),
  }), { status: 200 }) });
  const response = await authority.owner(owner, request(`/api/matrix/v1/agents/${agent}/google-token`, "POST", {
    profile: GOOGLE_CONNECTION_PROFILE, requestId,
  }), { kind: "agent", id: agent, action: "google-token" });
  assert.equal(response.status, 403);
  assert.deepEqual(await response.json(), { error: "matrix_403", details: { reason: "not_connected" } });
  assert.deepEqual(calls, ["google_owner_token_prepare", "google_owner_token_confirm"]);
});

test("disconnect confirms only a successful Google revocation and never clears the latch itself", async () => {
  const refreshCiphertext = sealGoogleCredential("synthetic-refresh-token", key, "refresh", owner.principal, undefined, fixedRandom);
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const authority = googleConnectionAuthority(async (name, args) => {
    calls.push({ name, args });
    if (name === "google_connection_disconnect_begin") return { operationId: operation, revision: 4,
      refreshCiphertext, keyVersion: 1 };
    if (name === "google_connection_disconnect_finish") return { profile: GOOGLE_CONNECTION_PROFILE,
      revision: 4, state: "attention", scopes: GOOGLE_SCOPES, approvedAgents: ["main"],
      latchState: "latched", modelPolicy: "google_protected_only", reason: "revocation_unknown" };
    throw new Error(`unexpected ${name}`);
  }, { env: () => env, fetchImpl: async () => new Response("provider refused", { status: 503 }) });
  const response = await authority.owner(owner, request("/api/matrix/v1/google/disconnect", "POST", {
    profile: GOOGLE_CONNECTION_PROFILE, requestId, expectedRevision: 3,
  }), "google-disconnect");
  const body = await response.json();
  assert.deepEqual(body, { profile: GOOGLE_CONNECTION_PROFILE, state: "revoking",
    operationId: operation, revision: 4 });
  assert.equal(calls.at(-1)?.args.p_outcome, "unknown");
  assert.doesNotMatch(JSON.stringify(body), /refresh|ciphertext/iu);
});

test("disconnect confirms a credential Google reports as already expired or revoked", async () => {
  const refreshCiphertext = sealGoogleCredential("synthetic-refresh-token", key, "refresh", owner.principal, undefined, fixedRandom);
  const outcome = async (status: number, body: string) => {
    const calls: Array<Record<string, unknown>> = [];
    const authority = googleConnectionAuthority(async (name, args) => {
      if (name === "google_connection_disconnect_begin") return { operationId: operation, revision: 4,
        refreshCiphertext, keyVersion: 1 };
      if (name === "google_connection_disconnect_finish") { calls.push(args); return null; }
      throw new Error(`unexpected ${name}`);
    }, { env: () => env, fetchImpl: async () => new Response(body, { status }) });
    const response = await authority.owner(owner, request("/api/matrix/v1/google/disconnect", "POST", {
      profile: GOOGLE_CONNECTION_PROFILE, requestId, expectedRevision: 3,
    }), "google-disconnect");
    assert.equal(response.status, 200);
    return calls.at(-1)?.p_outcome;
  };
  assert.equal(await outcome(400, JSON.stringify({ error: "invalid_token", error_description: "Token expired or revoked" })), "confirmed");
  // Any other refusal, or the same code on another status, proves nothing about the credential.
  assert.equal(await outcome(400, JSON.stringify({ error: "invalid_request" })), "unknown");
  assert.equal(await outcome(400, "not json"), "unknown");
  assert.equal(await outcome(401, JSON.stringify({ error: "invalid_token" })), "unknown");
  assert.equal(await outcome(503, JSON.stringify({ error: "invalid_token" })), "unknown");
});

test("stale disconnect_finish PT409 request_conflict returns HTTP 409 without repeating or touching a replacement", async () => {
  const refreshCiphertext = sealGoogleCredential("synthetic-refresh-token", key, "refresh", owner.principal, undefined, fixedRandom);
  for (const [label, revokeStatus, revokeBody, expectedOutcome] of [
    ["confirmed (200)", 200, "{}", "confirmed"],
    ["confirmed (400 invalid_token)", 400, JSON.stringify({ error: "invalid_token" }), "confirmed"],
    ["unknown (503)", 503, "provider unavailable", "unknown"],
  ] as const) {
    const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
    let revokes = 0;
    const authority = googleConnectionAuthority(async (name, args) => {
      calls.push({ name, args });
      if (name === "google_connection_disconnect_begin") return { operationId: operation, revision: 4,
        refreshCiphertext, keyVersion: 1 };
      if (name === "google_connection_disconnect_finish") {
        throw domainRpcError(name, { code: "PT409", message: "matrix_conflict", details: "request_conflict" });
      }
      throw new Error(`unexpected ${name}`);
    }, { env: () => env, fetchImpl: async () => { revokes += 1; return new Response(revokeBody, { status: revokeStatus }); } });
    const response = await authority.owner(owner, request("/api/matrix/v1/google/disconnect", "POST", {
      profile: GOOGLE_CONNECTION_PROFILE, requestId, expectedRevision: 3,
    }), "google-disconnect");
    const body = await response.json();
    assert.equal(response.status, 409, label);
    assert.match(response.headers.get("cache-control") ?? "", /no-store/u, label);
    assert.deepEqual(body, { error: "matrix_409", details: { reason: "request_conflict" } }, label);
    assert.doesNotMatch(JSON.stringify(body), /revoking|refresh|ciphertext/iu, label);
    assert.equal(revokes, 1, label);
    assert.deepEqual(calls.map(call => call.name), [
      "google_connection_disconnect_begin",
      "google_connection_disconnect_finish",
    ], label);
    assert.deepEqual(calls[1]?.args, {
      p_owner: owner.principal,
      p_operation: operation,
      p_outcome: expectedOutcome,
    }, label);
  }
});

test("owner Google requests are closed against identity and credential fields", async () => {
  let calls = 0;
  const authority = googleConnectionAuthority(async () => { calls += 1; return null; }, { env: () => env });
  for (const [resource, body] of [
    ["google-connect", { profile: GOOGLE_CONNECTION_PROFILE, requestId, returnTo: "desktop", ownerPrincipal: owner.principal }],
    [{ kind: "agent", id: agent, action: "google-token" }, { profile: GOOGLE_CONNECTION_PROFILE, requestId, refreshToken: "secret" }],
    [{ kind: "agent", id: agent, action: "google-latch" }, { profile: GOOGLE_CONNECTION_PROFILE, requestId, agentPrincipal: agent }],
  ] as const) {
    const response = await authority.owner(owner, request("/api/matrix/v1/google/test", "POST", body), resource as never);
    assert.equal(response.status, 400);
  }
  assert.equal(calls, 0);
});

test("the closed provider flag prevents controller latch and grant mutations", async () => {
  let calls = 0;
  const authority = googleConnectionAuthority(async () => { calls += 1; return null; }, {
    env: () => ({ ...env, ATUM_MATRIX_GOOGLE_ENABLED: "false" }),
  });
  await assert.rejects(() => authority.controllerToken(controller, "a".repeat(64), {
    profile: GOOGLE_CONNECTION_PROFILE, operation: "mint", requestId, executorId: executor,
    leaseToken: lease, invocationId: invocation,
  }));
  assert.equal(calls, 0);
});

test("Google SQL conflicts and denials retain only their closed public reasons", () => {
  const stale = domainRpcError("google_connection_disconnect_begin", {
    code: "PT409", message: "matrix_conflict", details: "stale_revision",
  });
  assert.ok(stale instanceof CloudAuthorityError);
  assert.deepEqual({ status: stale.status, reason: stale.reason }, { status: 409, reason: "stale_revision" });
  const missing = domainRpcError("google_owner_token_prepare", {
    code: "P0001", message: "matrix_denied", details: "not_connected",
  });
  assert.ok(missing instanceof CloudAuthorityError);
  assert.deepEqual({ status: missing.status, reason: missing.reason }, { status: 403, reason: "not_connected" });
  const provider = domainRpcError("google_connection_callback_finish", {
    code: "P0001", message: "matrix_denied", details: "provider_unavailable",
  });
  assert.ok(provider instanceof CloudAuthorityError);
  assert.deepEqual({ status: provider.status, reason: provider.reason }, { status: 503, reason: "provider_unavailable" });
});

// The ordered array supabase/migrations/0290 compares against (atum_private.google_scopes_valid). The native harness feeds this export
// to the real SQL (scripts/matrix-authority/google-full-power-seam.mjs); this literal is its twin in the unit suite.
const HERMES_SCOPES = [
  "openid",
  "https://www.googleapis.com/auth/userinfo.email",
  "https://www.googleapis.com/auth/gmail.readonly",
  "https://www.googleapis.com/auth/gmail.send",
  "https://www.googleapis.com/auth/calendar.calendarlist.readonly",
  "https://www.googleapis.com/auth/calendar.events",
  "https://www.googleapis.com/auth/drive.readonly",
  "https://www.googleapis.com/auth/gmail.modify",
  "https://www.googleapis.com/auth/calendar",
  "https://www.googleapis.com/auth/drive",
  "https://www.googleapis.com/auth/contacts.readonly",
  "https://www.googleapis.com/auth/spreadsheets",
  "https://www.googleapis.com/auth/documents",
];

test("the connection asks Google for Hermes' full scope set, in the order SQL validates", async () => {
  assert.deepEqual([...GOOGLE_SCOPES], HERMES_SCOPES);
  const authority = googleConnectionAuthority(async (_name, args) => {
    const input = args.p_input as Record<string, unknown>;
    return { operationId: input.operationId, state: "pending", expiresAt: 1_791_101_400_000, returnTo: input.returnTo,
      stateHash: input.stateHash, verifierCiphertext: input.verifierCiphertext, keyVersion: input.keyVersion };
  }, { env: () => env, now: () => 1_791_100_800_000, randomBytes: fixedRandom, randomUUID: () => operation });
  const response = await authority.owner(owner, request("/api/matrix/v1/google/connect", "POST", {
    profile: GOOGLE_CONNECTION_PROFILE, requestId, returnTo: "desktop",
  }), "google-connect");
  const asked = new URL((await response.json()).authorizeUrl).searchParams.get("scope")!.split(" ");
  for (const scope of ["gmail.modify", "calendar", "drive", "contacts.readonly", "spreadsheets", "documents"]) {
    assert.ok(asked.includes(`https://www.googleapis.com/auth/${scope}`), `${scope} is requested`);
  }
});

function callbackRig(grantedScope: string | undefined, extra: Record<string, unknown> = {}) {
  const state = Buffer.alloc(32, 3).toString("base64url");
  const verifier = Buffer.alloc(32, 4).toString("base64url");
  const sealedPkce = sealGoogleCredential(JSON.stringify({ state, verifier }), key, "pkce", owner.principal, operation, fixedRandom);
  const finishes: Array<Record<string, unknown>> = [];
  const authority = googleConnectionAuthority(async (name, args) => {
    if (name === "google_connection_callback_take") return { state: "exchange", operationId: operation,
      ownerPrincipal: owner.principal, returnTo: "desktop", verifierCiphertext: sealedPkce, keyVersion: 1 };
    if (name === "google_connection_callback_finish") {
      const input = args.p_input as Record<string, unknown>;
      finishes.push(input);
      return input.state === "connected"
        ? { profile: GOOGLE_CONNECTION_PROFILE, state: "connected", operationId: operation }
        : { profile: GOOGLE_CONNECTION_PROFILE, state: "refused", operationId: operation, reason: input.reason };
    }
    throw new Error(`unexpected ${name}`);
  }, { env: () => env, randomBytes: fixedRandom, fetchImpl: async () => new Response(JSON.stringify({
    access_token: "ya29.synthetic-access-token-1234567890", token_type: "Bearer", expires_in: 3600,
    refresh_token: "synthetic-refresh-token", id_token: idToken(), ...(grantedScope === undefined ? {} : { scope: grantedScope }), ...extra }), { status: 200 }) });
  return { authority, finishes, state };
}

test("Google reporting a broad scope for the narrower ones it contains still counts as the full grant", async () => {
  const collapsed = HERMES_SCOPES.filter(scope => !["gmail.readonly", "gmail.send", "calendar.calendarlist.readonly",
    "calendar.events", "drive.readonly"].some(narrow => scope.endsWith(`/${narrow}`))).join(" ");
  const { authority, finishes, state } = callbackRig(collapsed);
  const response = await authority.callback(request(`/api/matrix/v1/google/callback?state=${state}&code=synthetic-code`, "GET"));
  assert.equal((await response.json()).state, "connected");
  assert.deepEqual(finishes[0]?.scopes, HERMES_SCOPES, "the stored set is always the canonical thirteen");
});

test("a consent screen with any permission box unticked is refused, whatever else Google adds", async () => {
  for (const missing of ["drive", "gmail.modify", "contacts.readonly", "spreadsheets", "documents", "calendar"]) {
    const unticked = HERMES_SCOPES.filter(scope => !scope.endsWith(`/${missing}`)
      && !(missing === "drive" && scope.endsWith("/drive.readonly"))
      && !(missing === "calendar" && (scope.endsWith("/calendar.events") || scope.endsWith("/calendar.calendarlist.readonly")))
      && !(missing === "gmail.modify" && (scope.endsWith("/gmail.readonly") || scope.endsWith("/gmail.send"))));
    const { authority, finishes, state } = callbackRig([...unticked, "https://www.googleapis.com/auth/userinfo.profile"].join(" "));
    const response = await authority.callback(request(`/api/matrix/v1/google/callback?state=${state}&code=synthetic-code`, "GET"));
    assert.deepEqual([missing, (await response.json()).state], [missing, "refused"]);
    assert.deepEqual([missing, finishes[0]?.reason], [missing, "provider_refused"]);
  }
  const { authority, state } = callbackRig(HERMES_SCOPES.slice(0, 7).join(" "));
  const former = await authority.callback(request(`/api/matrix/v1/google/callback?state=${state}&code=synthetic-code`, "GET"));
  assert.equal((await former.json()).state, "refused", "the former seven scopes are no longer enough");
});

test("a controller mint accepts a preparation without a latch (latchedAt 0) and releases the access token", async () => {
  const refreshCiphertext = sealGoogleCredential("synthetic-refresh-token", key, "refresh", owner.principal, undefined, fixedRandom);
  const calls: string[] = [];
  const authority = googleConnectionAuthority(async (name) => {
    calls.push(name);
    if (name === "google_controller_token_prepare") return { ownerPrincipal: owner.principal, agentPrincipal: agent,
      revision: 2, refreshCiphertext, keyVersion: 1, scopes: [...GOOGLE_SCOPES], latchedAt: 0 };
    if (name === "google_controller_token_confirm") return true;
    throw new Error(`unexpected ${name}`);
  }, { env: () => env, now: () => 1_791_100_800_000, fetchImpl: async () => new Response(JSON.stringify({
    access_token: "ya29.synthetic-access-token-1234567890", token_type: "Bearer", expires_in: 3000,
    scope: HERMES_SCOPES.join(" ") }), { status: 200 }) });
  const minted = await authority.controllerToken(controller, "a".repeat(64), {
    profile: GOOGLE_CONNECTION_PROFILE, operation: "mint", requestId, executorId: executor, leaseToken: lease, invocationId: invocation });
  assert.equal(minted.accessToken, "ya29.synthetic-access-token-1234567890");
  assert.equal(minted.expiresAt, 1_791_100_800_000 + 3_000_000);
  assert.deepEqual(minted.scopes, HERMES_SCOPES);
  assert.deepEqual(calls, ["google_controller_token_prepare", "google_controller_token_confirm"]);
});

test("the status read reports the thirteen scopes and refuses a connection stored with the former seven", async () => {
  const status = (scopes: readonly string[]) => googleConnectionAuthority(async () => ({
    profile: GOOGLE_CONNECTION_PROFILE, revision: 1, state: "ready", scopes: [...scopes], approvedAgents: ["main"],
    latchState: "none", modelPolicy: "google_protected_only", connectedAt: 1_791_100_800_000,
  }), { env: () => env }).owner(owner, request("/api/matrix/v1/google/status", "GET"), "google-status");
  const ready = await status(HERMES_SCOPES);
  assert.equal(ready.status, 200);
  assert.equal((await ready.json()).scopes.length, 13);
  assert.equal((await status(HERMES_SCOPES.slice(0, 7))).status, 503);
});

test("the page for Google's redirect is short, bilingual and chosen only by the result's closed vocabulary", async () => {
  const get = (state: string, query = "code=synthetic-code") =>
    new Request(`https://api.atum.test/api/matrix/v1/google/callback?state=${state}&${query}`, { method: "GET" });
  const connected = callbackRig(HERMES_SCOPES.join(" "));
  const json = await connected.authority.callback(get(connected.state));
  assert.match(json.headers.get("content-type")!, /application\/json/u, "the authority itself still answers JSON");
  const page = await googleCallbackPage(json);
  const text = await page.text();
  assert.equal(page.status, 200);
  assert.match(page.headers.get("content-type")!, /^text\/html; charset=utf-8$/u);
  assert.match(text, /Đã kết nối Google/u);
  assert.match(text, /Google is connected/u);
  assert.doesNotMatch(text, /"state"|operationId|synthetic-code|synthetic-refresh/u, "no raw JSON, and nothing from the request");
  assert.match(page.headers.get("content-security-policy")!, /default-src 'none'/u);
  assert.equal(page.headers.get("cache-control"), "no-store");

  const refused = callbackRig(HERMES_SCOPES.slice(0, 7).join(" "));
  const refusedPage = await (await googleCallbackPage(await refused.authority.callback(get(refused.state)))).text();
  assert.match(refusedPage, /Google chưa cấp quyền/u);
  assert.match(refusedPage, /every permission box ticked/u);
  const denied = callbackRig(HERMES_SCOPES.join(" "));
  const deniedPage = await googleCallbackPage(await denied.authority.callback(get(denied.state, "error=access_denied")));
  assert.match(await deniedPage.text(), /Google chưa cấp quyền/u);
});

test("an unreadable or failed result is a plain failure page with the same status, never JSON or an echo", async () => {
  const bad = await googleCallbackPage(await googleConnectionAuthority(async () => null, { env: () => env }).callback(new Request(
    "https://api.atum.test/api/matrix/v1/google/callback?state=short&code=<script>alert(1)</script>", { method: "GET" })));
  const text = await bad.text();
  assert.equal(bad.status, 400);
  assert.match(bad.headers.get("content-type")!, /^text\/html/u);
  assert.match(text, /Chưa kết nối được/u);
  assert.doesNotMatch(text, /<script>|alert|short/u);
  const unreadable = await googleCallbackPage(new Response("not json", { status: 503 }));
  assert.equal(unreadable.status, 503);
  assert.match(await unreadable.text(), /Could not connect/u);
  assert.equal(wantsHtml(new Request("https://x.test/", { headers: { accept: "text/html,application/xhtml+xml" } })), true);
  assert.equal(wantsHtml(new Request("https://x.test/", { headers: { accept: "application/json" } })), false);
  assert.equal(wantsHtml(new Request("https://x.test/")), false);
});


test("owner status needs no OAuth secrets, but connect still requires configuration", async () => {
  const snapshot = { profile: GOOGLE_CONNECTION_PROFILE, revision: 9, state: "ready",
    scopes: [...GOOGLE_SCOPES], approvedAgents: ["main"], latchState: "none",
    modelPolicy: "google_protected_only", connectedAt: 1_791_100_800_000 };
  const calls: unknown[] = [];
  const authority = googleConnectionAuthority(async (name, args) => {
    calls.push({ name, args });
    return snapshot;
  }, { env: () => ({}), fetchImpl: async () => { throw new Error("unexpected provider request"); } });
  const response = await authority.owner(owner, request("/api/matrix/v1/google/status", "GET"), "google-status");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), snapshot);
  assert.match(response.headers.get("cache-control") ?? "", /no-store/u);
  const connect = await authority.owner(owner, request("/api/matrix/v1/google/connect", "POST", {
    profile: GOOGLE_CONNECTION_PROFILE, requestId, returnTo: "desktop",
  }), "google-connect");
  assert.equal(connect.status, 503);
  assert.deepEqual(calls, [{ name: "google_connection_status", args: { p_owner: owner.principal } }]);
});

// A small model of what 0416 does in SQL: the first connect pins; the same subject reconnects; another subject is refused and the
// stored grant is left exactly as it was.
function pinRig(pinned: { sub: string; email: string } | null, idTokenFor: string | undefined) {
  const state = Buffer.alloc(32, 3).toString("base64url");
  const verifier = Buffer.alloc(32, 4).toString("base64url");
  const sealedPkce = sealGoogleCredential(JSON.stringify({ state, verifier }), key, "pkce", owner.principal, operation, fixedRandom);
  const db = { pin: pinned, grant: pinned ? "existing-grant" : null as string | null, finishes: [] as Array<Record<string, unknown>> };
  const provider: Array<{ url: string; body: string }> = [];
  const authority = googleConnectionAuthority(async (name, args) => {
    if (name === "google_connection_callback_take") return { state: "exchange", operationId: operation,
      ownerPrincipal: owner.principal, returnTo: "desktop", verifierCiphertext: sealedPkce, keyVersion: 1 };
    if (name !== "google_connection_callback_finish") throw new Error(`unexpected ${name}`);
    const input = args.p_input as Record<string, unknown>;
    db.finishes.push(input);
    if (input.state === "refused") return { profile: GOOGLE_CONNECTION_PROFILE, state: "refused", operationId: operation, reason: input.reason };
    if (db.pin && input.googleSub !== db.pin.sub) return { profile: GOOGLE_CONNECTION_PROFILE, state: "refused",
      operationId: operation, reason: "google_account_mismatch" };
    db.pin = { sub: String(input.googleSub), email: String(input.googleEmail) };
    db.grant = String(input.refreshCiphertext);
    return { profile: GOOGLE_CONNECTION_PROFILE, state: "connected", operationId: operation };
  }, { env: () => env, randomBytes: fixedRandom, fetchImpl: async (url, init) => {
    provider.push({ url: String(url), body: String(init?.body) });
    if (String(url).endsWith("/revoke")) return new Response("{}", { status: 200 });
    return new Response(JSON.stringify({ access_token: "ya29.synthetic-access-token-1234567890", token_type: "Bearer",
      expires_in: 3600, refresh_token: "foreign-refresh-token", scope: GOOGLE_SCOPES.join(" "),
      ...(idTokenFor === undefined ? {} : { id_token: idTokenFor }) }), { status: 200 });
  } });
  return { authority, db, provider, state };
}
const cookieless = (state: string) => new Request(
  `https://api.atum.test/api/matrix/v1/google/callback?state=${state}&code=synthetic-code`, { method: "GET" });

test("a callback for a different Google account than the pinned one is refused and the grant is untouched", async () => {
  // The reproduced attack: the owner's authorization link is completed by someone else, with no cookie at all.
  const attack = pinRig({ sub: "1001", email: "owner@example.com" }, idToken({ sub: "2002", email: "attacker@example.net" }));
  const response = await attack.authority.callback(cookieless(attack.state));
  assert.deepEqual([response.status, await response.json()], [200,
    { profile: GOOGLE_CONNECTION_PROFILE, state: "refused", operationId: operation, reason: "google_account_mismatch" }]);
  assert.deepEqual(attack.db.pin, { sub: "1001", email: "owner@example.com" }, "the pin is unchanged");
  assert.equal(attack.db.grant, "existing-grant", "and so is the stored grant");
  const revoke = attack.provider.find(call => call.url.endsWith("/revoke"));
  assert.match(revoke?.body ?? "", /token=foreign-refresh-token/u, "the refresh token Google issued to the other account is revoked");
  const page = await (await googleCallbackPage(await attack.authority.callback(cookieless(attack.state)))).text();
  assert.match(page, /Wrong Google account/u);
  assert.match(page, /isn't the one connected to Atum/u);
  assert.match(page, /Sai tài khoản Google/u);
});

test("the same Google account reconnects, and the first connect pins whichever account consents", async () => {
  const same = pinRig({ sub: "1001", email: "old@example.com" }, idToken());
  assert.equal((await (await same.authority.callback(cookieless(same.state))).json()).state, "connected");
  assert.deepEqual(same.db.pin, { sub: "1001", email: "owner@example.com" }, "the email is refreshed");
  assert.ok(!same.provider.some(call => call.url.endsWith("/revoke")), "nothing is revoked for the same account");
  const first = pinRig(null, idToken({ sub: "3003", email: "New@Example.org" }));
  assert.equal((await (await first.authority.callback(cookieless(first.state))).json()).state, "connected");
  assert.deepEqual(first.db.pin, { sub: "3003", email: "new@example.org" });
});

test("a code exchange without a verified Google identity is refused and stores nothing", async () => {
  const bad: Array<[string, string | undefined]> = [
    ["no id_token", undefined],
    ["not a token", "not-a-jwt"],
    ["another audience", idToken({ aud: "other.apps.googleusercontent.com" })],
    ["another issuer", idToken({ iss: "https://evil.example" })],
    ["expired", idToken({ exp: 1 })],
    ["unverified email", idToken({ email_verified: false })],
    ["no subject", idToken({ sub: undefined })],
    ["not an email", idToken({ email: "nope" })],
  ];
  for (const [label, token] of bad) {
    const rig = pinRig(null, token);
    const result = await (await rig.authority.callback(cookieless(rig.state))).json();
    assert.deepEqual([label, result.state, result.reason], [label, "refused", "provider_refused"]);
    assert.equal(rig.db.grant, null, `${label}: no grant was stored`);
    assert.ok(rig.db.finishes.every(finish => finish.googleSub === undefined && finish.refreshCiphertext === undefined));
  }
  assert.deepEqual(googleIdentity(idToken({ aud: [env.ATUM_GOOGLE_WEB_CLIENT_ID, "x"] }), env.ATUM_GOOGLE_WEB_CLIENT_ID, Date.now()),
    null, "an audience list containing an untrusted additional client is refused");
});

test("Google identity validates audience shape and the authorized party when present", () => {
  const client = env.ATUM_GOOGLE_WEB_CLIENT_ID;
  for (const aud of [undefined, null, 42, {}, [], [client, 42], [client, null], [""], ["x", client]]) {
    assert.equal(googleIdentity(idToken({ aud }), client, Date.now()), null, `invalid audience: ${JSON.stringify(aud)}`);
  }
  for (const azp of [null, 42, [], "", "other.apps.googleusercontent.com"]) {
    assert.equal(googleIdentity(idToken({ azp }), client, Date.now()), null, `invalid azp: ${JSON.stringify(azp)}`);
  }
  for (const aud of [client, [client]]) {
    assert.deepEqual(googleIdentity(idToken({ aud, azp: client }), client, Date.now()),
      { sub: "1001", email: "owner@example.com" }, "our sole audience and matching azp remain accepted");
  }
});

test("the status read returns the pinned email and a mismatch refusal, and only while connected", async () => {
  const status = (extra: Record<string, unknown>, state = "ready") => googleConnectionAuthority(async () => ({
    profile: GOOGLE_CONNECTION_PROFILE, revision: 1, state, scopes: state === "disconnected" ? [] : [...GOOGLE_SCOPES],
    approvedAgents: ["main"], latchState: "none", modelPolicy: state === "disconnected" ? "none" : "google_protected_only",
    ...(state === "ready" ? { connectedAt: 1_791_100_800_000 } : state === "attention" ? { reason: "provider_unavailable" } : {}),
    ...extra }), { env: () => env }).owner(owner, request("/api/matrix/v1/google/status", "GET"), "google-status");
  const ready = await status({ googleEmail: "owner@example.com", refusal: "google_account_mismatch" });
  assert.equal(ready.status, 200);
  assert.deepEqual([(await ready.json()).googleEmail], ["owner@example.com"]);
  assert.equal((await status({ googleEmail: "owner@example.com" }, "attention")).status, 200);
  assert.equal((await status({})).status, 200, "a connection that was never pinned still reads");
  assert.equal((await status({ refusal: "something_else" })).status, 503, "an unknown refusal is not passed on");
  assert.equal((await status({ googleEmail: 7 })).status, 503);
  assert.equal((await status({ googleEmail: "owner@example.com" }, "disconnected")).status, 503, "a disconnected account has no email");
});

test("M-T2: transient 408/429/503 (even with invalid_grant body) and invalid_client never flip attention, keep GoogleErrorSchema, and preserve Retry-After", async () => {
  const refreshCiphertext = sealGoogleCredential("synthetic-refresh-token", key, "refresh", owner.principal, undefined, fixedRandom);
  const tokenRequest = () => request(`/api/matrix/v1/agents/${agent}/google-token`, "POST", {
    profile: GOOGLE_CONNECTION_PROFILE, requestId,
  });

  // Transient statuses 408, 429, 503 NEVER inspect invalid_grant or park the connection, and 429/503 preserve Retry-After.
  for (const [statusCode, headers, expectedRetryAfter] of [
    [429, { "retry-after": "45" }, "45"],
    [408, {}, null],
    [503, { "retry-after": "12" }, "12"],
  ] as const) {
    const calls: string[] = [];
    const auth = googleConnectionAuthority(async (name) => {
      calls.push(name);
      if (name === "google_owner_token_prepare") return { ownerPrincipal: owner.principal, agentPrincipal: agent,
        revision: 5, refreshCiphertext, keyVersion: 1, scopes: [...GOOGLE_SCOPES], latchedAt: 1 };
      throw new Error(`unexpected ${name}`);
    }, { env: () => env, now: () => 1_800_000_000_000, fetchImpl: async () => new Response(
      JSON.stringify({ error: "invalid_grant", error_description: "must be ignored on transient HTTP status" }),
      { status: statusCode, headers },
    ) });
    const res = await auth.owner(owner, tokenRequest(), { kind: "agent", id: agent, action: "google-token" });
    const body = await res.json();
    assert.equal(res.status, 503, `status ${statusCode}`);
    assert.equal(res.headers.get("retry-after"), expectedRetryAfter, `Retry-After for ${statusCode}`);
    assert.deepEqual(body, { error: "matrix_503", details: { reason: "provider_unavailable" } });
    assert.equal(GoogleErrorSchema.safeParse(body).success, true, `GoogleErrorSchema valid for ${statusCode}`);
    assert.deepEqual(calls, ["google_owner_token_prepare"]);
  }

  // Non-400 status (e.g., 401) with invalid_grant also must NOT park the connection (strictly 400 + invalid_grant).
  const calls401: string[] = [];
  const auth401 = googleConnectionAuthority(async (name) => {
    calls401.push(name);
    if (name === "google_owner_token_prepare") return { ownerPrincipal: owner.principal, agentPrincipal: agent,
      revision: 5, refreshCiphertext, keyVersion: 1, scopes: [...GOOGLE_SCOPES], latchedAt: 1 };
    throw new Error(`unexpected ${name}`);
  }, { env: () => env, fetchImpl: async () => new Response(JSON.stringify({ error: "invalid_grant" }), { status: 401 }) });
  const res401 = await auth401.owner(owner, tokenRequest(), { kind: "agent", id: agent, action: "google-token" });
  assert.equal(res401.status, 503);
  assert.deepEqual(await res401.json(), { error: "matrix_503", details: { reason: "provider_unavailable" } });
  assert.deepEqual(calls401, ["google_owner_token_prepare"]);

  // invalid_client is an operator/application credential incident: never calls google_connection_token_failed_if_current.
  const callsInvalidClient: string[] = [];
  const origConsoleError = console.error;
  const logged: unknown[][] = [];
  console.error = (...args: unknown[]) => { logged.push(args); };
  try {
    const authInvalidClient = googleConnectionAuthority(async (name) => {
      callsInvalidClient.push(name);
      if (name === "google_owner_token_prepare") return { ownerPrincipal: owner.principal, agentPrincipal: agent,
        revision: 5, refreshCiphertext, keyVersion: 1, scopes: [...GOOGLE_SCOPES], latchedAt: 1 };
      throw new Error(`unexpected ${name}`);
    }, { env: () => env, fetchImpl: async () => new Response(JSON.stringify({
      error: "invalid_client", error_description: "Unauthorized secret detail",
    }), { status: 401 }) });
    const resInvalidClient = await authInvalidClient.owner(owner, tokenRequest(), { kind: "agent", id: agent, action: "google-token" });
    const invalidClientBody = await resInvalidClient.json();
    assert.equal(resInvalidClient.status, 503);
    assert.deepEqual(invalidClientBody, { error: "matrix_503", details: { reason: "provider_unavailable" } });
    assert.equal(GoogleErrorSchema.safeParse(invalidClientBody).success, true);
    assert.deepEqual(callsInvalidClient, ["google_owner_token_prepare"]);
    assert.equal(logged.length, 1);
    assert.equal(logged[0]?.[0], "atum_google_oauth_invalid_client");
    assert.doesNotMatch(JSON.stringify(logged), /Unauthorized secret detail|synthetic-client-secret/u);
  } finally {
    console.error = origConsoleError;
  }
});

test("M-T2: RFC 6749 rotated refresh_token uses ciphertext CAS and protects against concurrent stale invalid_grant races", async () => {
  const refreshCiphertext = sealGoogleCredential("synthetic-refresh-token", key, "refresh", owner.principal, undefined, fixedRandom);
  const tokenRequest = () => request(`/api/matrix/v1/agents/${agent}/google-token`, "POST", {
    profile: GOOGLE_CONNECTION_PROFILE, requestId,
  });

  // Happy rotation: re-sealed and persisted with exact expected ciphertext CAS against revision 7, then confirmed.
  let storedCiphertext = refreshCiphertext;
  let storedState: "ready" | "attention" = "ready";
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  let fetchStep = 0;
  const authority = googleConnectionAuthority(async (name, args) => {
    calls.push({ name, args });
    if (name === "google_owner_token_prepare") return { ownerPrincipal: owner.principal, agentPrincipal: agent,
      revision: 7, refreshCiphertext, keyVersion: 1, scopes: [...GOOGLE_SCOPES], latchedAt: 1 };
    if (name === "google_connection_token_rotate") {
      if (storedState === "ready" && args.p_revision === 7 && args.p_expected_refresh_ciphertext === storedCiphertext) {
        storedCiphertext = String(args.p_refresh_ciphertext);
        return true;
      }
      return false;
    }
    if (name === "google_connection_token_failed_if_current") {
      if (storedState === "ready" && args.p_revision === 7 && args.p_expected_refresh_ciphertext === storedCiphertext) {
        storedState = "attention";
        return true;
      }
      return false;
    }
    if (name === "google_owner_token_confirm") return storedState === "ready";
    throw new Error(`unexpected ${name}`);
  }, { env: () => env, now: () => 1_800_000_000_000, randomBytes: fixedRandom, fetchImpl: async () => {
    fetchStep += 1;
    if (fetchStep === 1) {
      return new Response(JSON.stringify({
        access_token: "ya29.rotated-access-token-1234567890", token_type: "Bearer", expires_in: 3600,
        scope: GOOGLE_SCOPES.join(" "), refresh_token: "rotated-refresh-token-v2",
      }), { status: 200 });
    }
    // Simulated concurrent late request B failing with invalid_grant on old C1 after A rotated C1 -> C2.
    return new Response(JSON.stringify({ error: "invalid_grant" }), { status: 400 });
  } });

  const okRes = await authority.owner(owner, tokenRequest(), { kind: "agent", id: agent, action: "google-token" });
  assert.equal(okRes.status, 200);
  const okBody = await okRes.json();
  assert.equal(okBody.accessToken, "ya29.rotated-access-token-1234567890");
  assert.doesNotMatch(JSON.stringify(okBody), /rotated-refresh-token-v2/u);
  assert.deepEqual(calls.map(c => c.name), [
    "google_owner_token_prepare",
    "google_connection_token_rotate",
    "google_owner_token_confirm",
  ]);
  const rotateArgs = calls[1]!.args;
  assert.equal(rotateArgs.p_owner, owner.principal);
  assert.equal(rotateArgs.p_revision, 7);
  assert.equal(rotateArgs.p_expected_refresh_ciphertext, refreshCiphertext);
  assert.equal(rotateArgs.p_key_version, 1);
  assert.equal(
    openGoogleCredential(String(rotateArgs.p_refresh_ciphertext), key, "refresh", owner.principal),
    "rotated-refresh-token-v2",
  );

  // Late concurrent request B (on another instance with empty cache, carrying old C1) hits 400 invalid_grant ->
  // calls google_connection_token_failed_if_current(..., C1) which returns false; connection STAYS ready with C2!
  const lateB = googleConnectionAuthority(async (name, args) => {
    calls.push({ name, args });
    if (name === "google_owner_token_prepare") return { ownerPrincipal: owner.principal, agentPrincipal: agent,
      revision: 7, refreshCiphertext, keyVersion: 1, scopes: [...GOOGLE_SCOPES], latchedAt: 1 };
    if (name === "google_connection_token_failed_if_current") {
      if (storedState === "ready" && args.p_revision === 7 && args.p_expected_refresh_ciphertext === storedCiphertext) {
        storedState = "attention";
        return true;
      }
      return false;
    }
    throw new Error(`unexpected ${name}`);
  }, { env: () => env, now: () => 1_800_000_000_000, fetchImpl: async () => new Response(JSON.stringify({ error: "invalid_grant" }), { status: 400 }) });

  const lateBRes = await lateB.owner(owner, tokenRequest(), { kind: "agent", id: agent, action: "google-token" });
  const lateBBody = await lateBRes.json();
  assert.equal(lateBRes.status, 503);
  assert.deepEqual(lateBBody, { error: "matrix_503", details: { reason: "provider_unavailable" } });
  assert.equal(GoogleErrorSchema.safeParse(lateBBody).success, true);
  assert.equal(storedState, "ready", "stale invalid_grant on C1 must NOT flip connection out of ready");
  assert.equal(openGoogleCredential(storedCiphertext, key, "refresh", owner.principal), "rotated-refresh-token-v2");

  // Reverse write order (Sol R2 P1 #1): concurrent request B's invalid_grant commits 'attention'
  // BEFORE request A's valid replacement token C2 commits -> rotate matches (owner, rev, C1) in
  // attention (provider_unavailable), rescues state back to 'ready' with C2, and request A succeeds!
  let revState: "ready" | "attention" = "ready";
  let revReason: string | null = null;
  let revCiphertext = refreshCiphertext;
  let releaseA!: () => void;
  const waitForB = new Promise<void>(resolve => { releaseA = resolve; });
  const sharedRpc = async (name: string, args: Record<string, unknown>) => {
    if (name === "google_owner_token_prepare") return { ownerPrincipal: owner.principal, agentPrincipal: agent,
      revision: 7, refreshCiphertext, keyVersion: 1, scopes: [...GOOGLE_SCOPES], latchedAt: 1 };
    if (name === "google_connection_token_failed_if_current") {
      if (revState === "ready" && args.p_revision === 7 && args.p_expected_refresh_ciphertext === revCiphertext) {
        revState = "attention";
        revReason = "provider_unavailable";
        return true;
      }
      return false;
    }
    if (name === "google_connection_token_rotate") {
      if ((revState === "ready" || (revState === "attention" && revReason === "provider_unavailable"))
        && args.p_revision === 7 && args.p_expected_refresh_ciphertext === revCiphertext) {
        revCiphertext = String(args.p_refresh_ciphertext);
        revState = "ready";
        revReason = null;
        return true;
      }
      return false;
    }
    if (name === "google_owner_token_confirm") return revState === "ready";
    throw new Error(`unexpected ${name}`);
  };
  const authA = googleConnectionAuthority(sharedRpc, {
    env: () => env, now: () => 1_800_000_000_000, randomBytes: fixedRandom,
    fetchImpl: async () => {
      await waitForB;
      return new Response(JSON.stringify({
        access_token: "ya29.rescued-access-token-1234567890", token_type: "Bearer", expires_in: 3600,
        scope: GOOGLE_SCOPES.join(" "), refresh_token: "rescued-refresh-token-v3",
      }), { status: 200 });
    },
  });
  const authB = googleConnectionAuthority(sharedRpc, {
    env: () => env, now: () => 1_800_000_000_000,
    fetchImpl: async () => new Response(JSON.stringify({ error: "invalid_grant" }), { status: 400 }),
  });
  const reqAPromise = authA.owner(owner, tokenRequest(), { kind: "agent", id: agent, action: "google-token" });
  const reqBRes = await authB.owner(owner, tokenRequest(), { kind: "agent", id: agent, action: "google-token" });
  assert.equal(reqBRes.status, 403);
  assert.deepEqual(await reqBRes.json(), { error: "matrix_403", details: { reason: "not_connected" } });
  assert.equal(revState, "attention", "B committed attention before A's rotate reached Postgres");
  releaseA();
  const reqARes = await reqAPromise;
  assert.equal(reqARes.status, 200);
  assert.equal((await reqARes.json()).accessToken, "ya29.rescued-access-token-1234567890");
  assert.equal(revState, "ready", "A's valid rotation must rescue connection back to ready");
  assert.equal(revReason, null);
  assert.equal(openGoogleCredential(revCiphertext, key, "refresh", owner.principal), "rescued-refresh-token-v3");

  // Stale revision/ciphertext mid-flight: rotate returns false -> retryable 503 and no token cached/released.
  const staleCalls: string[] = [];
  const staleAuthority = googleConnectionAuthority(async (name) => {
    staleCalls.push(name);
    if (name === "google_owner_token_prepare") return { ownerPrincipal: owner.principal, agentPrincipal: agent,
      revision: 7, refreshCiphertext, keyVersion: 1, scopes: [...GOOGLE_SCOPES], latchedAt: 1 };
    if (name === "google_connection_token_rotate") return false;
    throw new Error(`unexpected ${name}`);
  }, { env: () => env, now: () => 1_800_000_000_000, randomBytes: fixedRandom, fetchImpl: async () => new Response(JSON.stringify({
    access_token: "ya29.stale-access-token-1234567890", token_type: "Bearer", expires_in: 3600,
    scope: GOOGLE_SCOPES.join(" "), refresh_token: "stale-rotated-refresh-token",
  }), { status: 200 }) });
  const staleRes = await staleAuthority.owner(owner, tokenRequest(), { kind: "agent", id: agent, action: "google-token" });
  assert.equal(staleRes.status, 503);
  const staleBody = await staleRes.json();
  assert.deepEqual(staleBody, { error: "matrix_503", details: { reason: "provider_unavailable" } });
  assert.equal(GoogleErrorSchema.safeParse(staleBody).success, true);
  assert.deepEqual(staleCalls, ["google_owner_token_prepare", "google_connection_token_rotate"]);

  // Identical refresh_token echo: skips google_connection_token_rotate and still confirms + returns access token.
  const echoCalls: string[] = [];
  const echoAuthority = googleConnectionAuthority(async (name) => {
    echoCalls.push(name);
    if (name === "google_owner_token_prepare") return { ownerPrincipal: owner.principal, agentPrincipal: agent,
      revision: 7, refreshCiphertext, keyVersion: 1, scopes: [...GOOGLE_SCOPES], latchedAt: 1 };
    if (name === "google_owner_token_confirm") return true;
    throw new Error(`unexpected ${name}`);
  }, { env: () => env, now: () => 1_800_000_000_000, randomBytes: fixedRandom, fetchImpl: async () => new Response(JSON.stringify({
    access_token: "ya29.echoed-access-token-1234567890", token_type: "Bearer", expires_in: 3600,
    scope: GOOGLE_SCOPES.join(" "), refresh_token: "synthetic-refresh-token",
  }), { status: 200 }) });
  const echoRes = await echoAuthority.owner(owner, tokenRequest(), { kind: "agent", id: agent, action: "google-token" });
  assert.equal(echoRes.status, 200);
  assert.equal((await echoRes.json()).accessToken, "ya29.echoed-access-token-1234567890");
  assert.deepEqual(echoCalls, ["google_owner_token_prepare", "google_owner_token_confirm"]);
});

test("M-T2: access-token cache keys by (owner, revision) until 5m pre-expiry and enforces confirm() on every hit", async () => {
  const refreshCiphertext = sealGoogleCredential("synthetic-refresh-token", key, "refresh", owner.principal, undefined, fixedRandom);
  let clock = 1_800_000_000_000;
  let revision = 10;
  let confirmed = true;
  let fetchCount = 0;
  const confirmRevisions: number[] = [];

  const authority = googleConnectionAuthority(async (name, args) => {
    if (name === "google_owner_token_prepare") return { ownerPrincipal: owner.principal, agentPrincipal: agent,
      revision, refreshCiphertext, keyVersion: 1, scopes: [...GOOGLE_SCOPES], latchedAt: 1 };
    if (name === "google_owner_token_confirm") {
      confirmRevisions.push(Number(args.p_revision));
      return confirmed;
    }
    throw new Error(`unexpected ${name}`);
  }, {
    env: () => env,
    now: () => clock,
    fetchImpl: async () => {
      fetchCount += 1;
      return new Response(JSON.stringify({
        access_token: `ya29.cached-access-token-${String(fetchCount).padStart(8, "0")}`,
        token_type: "Bearer",
        expires_in: 3600,
        scope: GOOGLE_SCOPES.join(" "),
      }), { status: 200 });
    },
  });

  const mintOnce = () => authority.owner(owner, request(`/api/matrix/v1/agents/${agent}/google-token`, "POST", {
    profile: GOOGLE_CONNECTION_PROFILE, requestId,
  }), { kind: "agent", id: agent, action: "google-token" });

  // 1. Cold mint hits Google once.
  const first = await mintOnce();
  assert.equal(first.status, 200);
  assert.equal((await first.json()).accessToken, "ya29.cached-access-token-00000001");
  assert.equal(fetchCount, 1);
  assert.deepEqual(confirmRevisions, [10]);

  // 2. Warm hit 54m59s later (still > 5m before expiry): 0 extra Google calls, confirm() still called!
  clock += (55 * 60 - 1) * 1000;
  const second = await mintOnce();
  assert.equal(second.status, 200);
  assert.equal((await second.json()).accessToken, "ya29.cached-access-token-00000001");
  assert.equal(fetchCount, 1);
  assert.deepEqual(confirmRevisions, [10, 10]);

  // 3. Disconnect/revocation mid-TTL: confirm() returns false on cache hit -> immediate 403 and cache eviction!
  confirmed = false;
  const revoked = await mintOnce();
  assert.equal(revoked.status, 403);
  assert.deepEqual(await revoked.json(), { error: "matrix_403", details: { reason: "not_connected" } });
  assert.equal(fetchCount, 1);
  assert.deepEqual(confirmRevisions, [10, 10, 10]);

  // Re-enabled after eviction -> must re-mint fresh because failed confirm evicted the entry.
  confirmed = true;
  const afterEvict = await mintOnce();
  assert.equal(afterEvict.status, 200);
  assert.equal((await afterEvict.json()).accessToken, "ya29.cached-access-token-00000002");
  assert.equal(fetchCount, 2);

  // 4. At exact 5-minute safety boundary (55m later), cached entry expires and re-mints fresh.
  clock += 55 * 60 * 1000;
  const expired = await mintOnce();
  assert.equal(expired.status, 200);
  assert.equal((await expired.json()).accessToken, "ya29.cached-access-token-00000003");
  assert.equal(fetchCount, 3);

  // 5. Revision bump invalidates cache immediately even within TTL.
  revision = 11;
  const bumped = await mintOnce();
  assert.equal(bumped.status, 200);
  assert.equal((await bumped.json()).accessToken, "ya29.cached-access-token-00000004");
  assert.equal(fetchCount, 4);
});

test("M-T2: googleCallbackPage honors allowlisted desktop/mobile returnTo deep link and refuses untrusted values", async () => {
  for (const returnTo of ["desktop", "mobile"] as const) {
    const state = Buffer.alloc(32, 3).toString("base64url");
    const verifier = Buffer.alloc(32, 4).toString("base64url");
    const sealedPkce = sealGoogleCredential(JSON.stringify({ state, verifier }), key, "pkce", owner.principal, operation, fixedRandom);
    const authority = googleConnectionAuthority(async (name) => {
      if (name === "google_connection_callback_take") return { state: "exchange", operationId: operation,
        ownerPrincipal: owner.principal, returnTo, verifierCiphertext: sealedPkce, keyVersion: 1 };
      if (name === "google_connection_callback_finish") return {
        profile: GOOGLE_CONNECTION_PROFILE, state: "connected", operationId: operation,
      };
      throw new Error(`unexpected ${name}`);
    }, { env: () => env, randomBytes: fixedRandom, fetchImpl: async () => new Response(JSON.stringify({
      access_token: "ya29.synthetic-access-token-1234567890", token_type: "Bearer", expires_in: 3600,
      refresh_token: "synthetic-refresh-token", scope: GOOGLE_SCOPES.join(" "), id_token: idToken(),
    }), { status: 200 }) });

    const jsonRes = await authority.callback(request(`/api/matrix/v1/google/callback?state=${state}&code=synthetic-code`, "GET"));
    assert.deepEqual(await jsonRes.clone().json(), {
      profile: GOOGLE_CONNECTION_PROFILE, state: "connected", operationId: operation,
    });
    const html = await (await googleCallbackPage(jsonRes)).text();
    assert.match(html, /href="atum:\/\/connections\/google"/u);
    assert.match(html, /Open Atum/u);
    assert.match(html, /You can close this tab/u);
  }

  // Untrusted or absent returnTo renders NO deep-link CTA and zero untrusted text interpolation.
  const injected = new Response(JSON.stringify({
    profile: GOOGLE_CONNECTION_PROFILE, state: "connected", operationId: operation,
    returnTo: "javascript:alert(1)",
  }), { status: 200, headers: { "content-type": "application/json" } });
  const injectedHtml = await (await googleCallbackPage(injected)).text();
  assert.doesNotMatch(injectedHtml, /atum:\/\/|javascript:|alert/u);
  assert.match(injectedHtml, /You can close this tab/u);

  const explicit = await (await googleCallbackPage(
    new Response(JSON.stringify({ profile: GOOGLE_CONNECTION_PROFILE, state: "connected", operationId: operation }), { status: 200 }),
    "mobile",
  )).text();
  assert.match(explicit, /href="atum:\/\/connections\/google"/u);
  assert.match(explicit, /Open Atum/u);
});

test("P0-GG2: single-flight refresh coalesces concurrent callers into 1 OAuth call and 1 rotation CAS while confirming each caller", async () => {
  const refreshCiphertext = sealGoogleCredential("synthetic-refresh-token", key, "refresh", owner.principal, undefined, fixedRandom);
  let storedCiphertext = refreshCiphertext;
  let fetchCalls = 0;
  let rotateCalls = 0;
  let confirmCalls = 0;
  let releaseRefresh!: () => void;
  const gate = new Promise<void>(resolve => { releaseRefresh = resolve; });

  const authority = googleConnectionAuthority(async (name, args) => {
    if (name === "google_owner_token_prepare") return { ownerPrincipal: owner.principal, agentPrincipal: agent,
      revision: 12, refreshCiphertext: storedCiphertext, keyVersion: 1, scopes: [...GOOGLE_SCOPES], latchedAt: 1 };
    if (name === "google_connection_token_rotate") {
      rotateCalls += 1;
      if (args.p_expected_refresh_ciphertext !== storedCiphertext) return false;
      storedCiphertext = String(args.p_refresh_ciphertext);
      return true;
    }
    if (name === "google_owner_token_confirm") {
      confirmCalls += 1;
      return true;
    }
    throw new Error(`unexpected ${name}`);
  }, {
    env: () => env,
    now: () => 1_800_000_000_000,
    randomBytes: fixedRandom,
    fetchImpl: async () => {
      fetchCalls += 1;
      await gate;
      return new Response(JSON.stringify({
        access_token: "ya29.coalesced-access-token-1234567890",
        token_type: "Bearer",
        expires_in: 3600,
        scope: GOOGLE_SCOPES.join(" "),
        refresh_token: "rotated-once-refresh-token",
      }), { status: 200 });
    },
  });

  const mintReq = () => authority.owner(owner, request(`/api/matrix/v1/agents/${agent}/google-token`, "POST", {
    profile: GOOGLE_CONNECTION_PROFILE, requestId,
  }), { kind: "agent", id: agent, action: "google-token" });

  const pending = Promise.all([mintReq(), mintReq(), mintReq(), mintReq()]);
  await new Promise(resolve => setTimeout(resolve, 10));
  assert.equal(fetchCalls, 1, "4 concurrent requests on cache miss MUST coalesce into 1 OAuth refresh call");
  releaseRefresh();

  const responses = await pending;
  for (const res of responses) {
    assert.equal(res.status, 200);
    assert.equal((await res.json()).accessToken, "ya29.coalesced-access-token-1234567890");
  }
  assert.equal(fetchCalls, 1);
  assert.equal(rotateCalls, 1, "rotated refresh_token MUST execute CAS write once with zero 403 contention");
  assert.equal(confirmCalls, 4, "every coalesced caller MUST still pass its own confirm()");
});

test("P0-GG2: explicit cache eviction invalidates revoked token immediately and MCP maps invalid_grant to reconnect", async () => {
  const refreshCiphertext = sealGoogleCredential("synthetic-refresh-token", key, "refresh", owner.principal, undefined, fixedRandom);
  const tokenCache = new Map();
  const inFlight = new Map();
  let fetchStep = 0;
  let parkedCount = 0;

  const authority = googleConnectionAuthority(async (name) => {
    if (name === "google_mcp_human_prepare") return { ownerPrincipal: owner.principal, revision: 15,
      refreshCiphertext, keyVersion: 1, scopes: [...GOOGLE_SCOPES] };
    if (name === "google_mcp_human_confirm") return true;
    if (name === "google_connection_token_failed_if_current") {
      parkedCount += 1;
      return true;
    }
    throw new Error(`unexpected ${name}`);
  }, {
    env: () => env,
    now: () => 1_800_000_000_000,
    tokenCache,
    inFlightRefreshes: inFlight,
    fetchImpl: async () => {
      fetchStep += 1;
      if (fetchStep === 1) {
        return new Response(JSON.stringify({
          access_token: "ya29.revoked-shortly-token-00000001",
          token_type: "Bearer", expires_in: 3600, scope: GOOGLE_SCOPES.join(" "),
        }), { status: 200 });
      }
      if (fetchStep === 2) {
        return new Response(JSON.stringify({
          access_token: "ya29.fresh-after-evict-token-00000002",
          token_type: "Bearer", expires_in: 3600, scope: GOOGLE_SCOPES.join(" "),
        }), { status: 200 });
      }
      return new Response(JSON.stringify({ error: "invalid_grant", error_description: "Token has been revoked" }), { status: 400 });
    },
  });

  // 1) Initial mint caches token 1.
  const first = await authority.mcpOwnerToken(owner.principal);
  assert.equal(first.accessToken, "ya29.revoked-shortly-token-00000001");
  assert.equal(fetchStep, 1);

  // 2) Evict by token value (as api-executor does on 401) -> immediately forces fresh refresh!
  assert.equal(invalidateCachedGoogleAccessTokenByValue(first.accessToken, tokenCache, inFlight), true);
  const second = await authority.mcpOwnerToken(owner.principal);
  assert.equal(second.accessToken, "ya29.fresh-after-evict-token-00000002");
  assert.equal(fetchStep, 2);

  // 3) Evict by (owner, revision) -> next refresh hits 400 invalid_grant -> parks connection & throws 403 reconnect!
  invalidateCachedGoogleAccessToken(owner.principal, 15, tokenCache, inFlight);
  await assert.rejects(
    authority.mcpOwnerToken(owner.principal),
    (error: unknown) => error instanceof CloudAuthorityError && error.status === 403 && error.reason === "reconnect",
  );
  assert.equal(parkedCount, 1);
  assert.equal(tokenCache.size, 0);
});

test("P0-GG2: late joiners share an outstanding confirm, denied callers stay isolated and eviction fences release", async () => {
  const cache = new Map();
  const flights = new Map();
  const bearer = "ya29.confirm-pending-0000000001";
  let signalEntered!: () => void;
  let allow!: (value: boolean) => void;
  const entered = new Promise<void>(resolve => { signalEntered = resolve; });
  const allowed = new Promise<boolean>(resolve => { allow = resolve; });
  let confirmations = 0;
  let mints = 0;
  let releaseHit!: (value: boolean) => void;
  const hit = new Promise<boolean>(resolve => { releaseHit = resolve; });
  const auth = googleConnectionAuthority(async name => {
    if (name === "google_mcp_human_prepare") return { ownerPrincipal: owner.principal, revision: 9,
      refreshCiphertext: sealGoogleCredential("synthetic-refresh-token", key, "refresh", owner.principal, undefined),
      keyVersion: 1, scopes: [...GOOGLE_SCOPES] };
    if (name === "google_mcp_human_confirm") {
      confirmations++;
      if (confirmations === 1) { signalEntered(); return allowed; }
      if (confirmations === 4) return hit;
      return confirmations !== 2 && confirmations !== 5;
    }
    throw new Error("unexpected RPC");
  }, {
    env: () => env, tokenCache: cache, inFlightRefreshes: flights,
    fetchImpl: async () => {
      mints++;
      return Response.json({ access_token: bearer, token_type: "Bearer", expires_in: 3600 });
    },
  });
  const pending = auth.mcpOwnerToken(owner.principal);
  await entered;
  await assert.rejects(auth.mcpOwnerToken(owner.principal), { status: 403, message: "not_connected" });
  assert.equal((await auth.mcpOwnerToken(owner.principal)).accessToken, bearer);
  const warm = auth.mcpOwnerToken(owner.principal);
  await assert.rejects(auth.mcpOwnerToken(owner.principal), { status: 403 });
  releaseHit(true);
  assert.equal((await warm).accessToken, bearer);
  assert.equal(mints, 1);
  assert.equal(cache.size, 1);
  assert.equal(invalidateCachedGoogleAccessTokenByValue(bearer, cache, flights), true);
  allow(true);
  await assert.rejects(pending, { status: 503, message: "provider_unavailable" });
  assert.equal(cache.size, 0);
  assert.equal(flights.size, 0);
});

const personal = "atum.google-connection/3";
const personalEnv = { ...env, ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED: "true" };
const mail = GOOGLE_SCOPES.slice(0, 3);
const drive = GOOGLE_SCOPES[6]!;
const calendar = "https://www.googleapis.com/auth/calendar.readonly";

test("only negotiated /3 status carries live server offer availability, independently of custody", async () => {
  const get = (profile?: string) => new Request("https://api.atum.test/google/status",
    profile ? { headers: { "X-Atum-Google-Profile": profile } } : {});
  const base = { revision: 7, approvedAgents: ["main"], latchState: "none", modelPolicy: "google_protected_only",
    googleEmail: "owner@example.test" };
  const ready = { ...base, state: "ready", connectedAt: 300 };
  const attention = { ...base, state: "attention", reason: "revocation_unknown" };
  const disconnected = { state: "disconnected", profile: GOOGLE_CONNECTION_PROFILE, revision: 0,
    scopes: [], approvedAgents: ["main"], latchState: "none", modelPolicy: "none" };
  for (const value of [
    disconnected,
    { ...ready, profile: GOOGLE_CONNECTION_PROFILE, scopes: GOOGLE_SCOPES },
    { ...attention, profile: GOOGLE_CONNECTION_PROFILE, scopes: GOOGLE_SCOPES },
    { ...ready, profile: personal, scopes: mail },
    { ...attention, profile: personal, scopes: mail },
  ]) {
    let settings: Record<string, string> = env;
    const authority = googleConnectionAuthority(async () => value, { env: () => settings });
    const status = (profile?: string) => authority.owner(owner, get(profile), "google-status");
    assert.equal((await status("unknown")).status, 400);
    for (const version of [undefined, GOOGLE_CONNECTION_PROFILE]) {
      const response = await status(version);
      if (value.profile === personal) assert.equal(response.status, 403);
      else assert.deepEqual(await response.json(), value);
    }
    for (const [config, readOnlyConnectEnabled] of [
      [env, false],
      [{ ...personalEnv, ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED: "false" }, false],
      [{ ...personalEnv, ATUM_MATRIX_GOOGLE_ENABLED: "false" }, false],
      [{ ...personalEnv, ATUM_GOOGLE_WEB_CLIENT_SECRET: "" }, false],
      [{ ...personalEnv, GOOGLE_GRANT_SEALING_KEY: "invalid" }, false],
      [personalEnv, true],
    ] as const) {
      settings = config;
      assert.deepEqual(await (await status(personal)).json(), { ...value, profile: personal, readOnlyConnectEnabled });
    }
    const spoofed = googleConnectionAuthority(async () => ({ ...value, readOnlyConnectEnabled: true }), { env: () => env });
    assert.equal((await spoofed.owner(owner, get(personal), "google-status")).status, 503);
  }
  for (const value of [
    { ...disconnected, profile: personal },
    { ...ready, profile: personal, scopes: GOOGLE_SCOPES },
    { ...ready, profile: GOOGLE_CONNECTION_PROFILE, scopes: mail },
  ]) {
    const authority = googleConnectionAuthority(async () => value, { env: () => personalEnv });
    assert.equal((await authority.owner(owner, get(personal), "google-status")).status, 503);
  }
});

test("new offers require explicit activation, valid services and an exact revision", async () => {
  let calls = 0;
  const input = { profile: personal, requestId, returnTo: "desktop", expectedRevision: 0, services: ["drive"] };
  const offer = (body: unknown, enabled = true) => googleConnectionAuthority(async () => { calls++; },
    { env: () => enabled ? personalEnv : env }).owner(owner, request("/google/connect", "POST", body), "google-connect");
  assert.equal((await offer(input, false)).status, 403);
  const unconfigured = googleConnectionAuthority(async () => { calls++; },
    { env: () => ({ ...personalEnv, GOOGLE_GRANT_SEALING_KEY: "invalid" }) });
  const disconnect = request("/google/disconnect", "POST", { profile: personal, requestId, expectedRevision: 2 });
  assert.equal((await unconfigured.owner(owner, disconnect, "google-disconnect")).status, 503);
  for (const [profile, body] of [[personal, { profile: GOOGLE_CONNECTION_PROFILE, requestId, returnTo: "desktop" }],
    [GOOGLE_CONNECTION_PROFILE, input]] as const) {
    const mixed = request("/google/connect", "POST", body);
    mixed.headers.set("X-Atum-Google-Profile", profile);
    const authority = googleConnectionAuthority(async () => { calls++; }, { env: () => personalEnv });
    assert.equal((await authority.owner(owner, mixed, "google-connect")).status, 400);
  }
  for (const fields of [{ services: [] }, { services: ["drive", "drive"] }, { services: ["mail"] },
    { services: ["gmail.send"] }, { expectedRevision: undefined }, { expectedRevision: -1 },
    { scopes: mail }, { readOnlyConnectEnabled: true }, { profile: GOOGLE_CONNECTION_PROFILE }, { owner: agent }]) {
    assert.equal((await offer({ ...input, ...fields })).status, 400);
  }
  assert.equal(calls, 0);
});

test("personal callback binds to the server selection and accepts only verified partial read grants", async () => {
  const state = Buffer.alloc(32, 2).toString("base64url");
  const verifier = Buffer.alloc(32, 3).toString("base64url");
  const verifierCiphertext = sealGoogleCredential(JSON.stringify({ state, verifier }), key, "pkce", owner.principal, operation);
  // With new offers closed, an already issued operation may still finish.
  const selected = [...mail, calendar];
  for (const [scope, identity, accepted] of [
    [[calendar, ...mail.slice(0, 2)].join(" "), idToken(), true],
    [mail.join(" "), idToken(), true],
    [selected.join(" "), idToken(), true],
    [mail.join(" "), undefined, false],
    [mail.join(" "), idToken({ email_verified: false }), false],
    [undefined, idToken(), false],
    [mail.slice(0, 2).join(" "), idToken(), false],
    [mail.slice(1).join(" "), idToken(), false],
    [[...mail, drive].join(" "), idToken(), false],
    [[...mail, "unknown"].join(" "), idToken(), false],
    [GOOGLE_SCOPES.join(" "), idToken(), false],
  ] as const) {
    const authority = googleConnectionAuthority(async (name, args) => {
      if (name === "google_connection_callback_take") return { state: "exchange", operationId: operation,
        ownerPrincipal: owner.principal, returnTo: "desktop", profile: personal, requestedScopes: selected,
        verifierCiphertext, keyVersion: 1 };
      assert.equal(name, "google_connection_callback_finish");
      const input = args.p_input as Record<string, unknown>;
      assert.equal(input.profile, personal);
      if (accepted) assert.deepEqual(input.scopes, selected.filter(s => scope?.split(" ").includes(s)));
      else assert.equal(input.refreshCiphertext, undefined);
      return { profile: personal, operationId: operation, state: input.state,
        ...(input.reason ? { reason: input.reason } : {}) };
    }, { env: () => env, fetchImpl: async () => Response.json({
      scope, refresh_token: "synthetic-refresh", id_token: identity,
    }) });
    const res = await authority.callback(request("/callback?state=" + state + "&code=test&scope=untrusted", "GET"));
    const outcome = await res.clone().json();
    assert.equal(outcome.profile, personal);
    assert.equal(outcome.state, accepted ? "connected" : "refused");
    assert.equal("readOnlyConnectEnabled" in outcome, false);
    const html = await (await googleCallbackPage(res)).text();
    assert.match(html, accepted ? /Google services you allowed/ : /No Google services were connected/);
    assert.doesNotMatch(html, /every permission box|Gmail, Calendar and Drive/);
  }
});

test("callback completion rejects a switched profile or injected status flag even with offers disabled", async () => {
  const state = Buffer.alloc(32, 2).toString("base64url");
  const verifierCiphertext = sealGoogleCredential("test", key, "pkce", owner.principal, operation);
  for (const result of [{ profile: GOOGLE_CONNECTION_PROFILE }, { profile: personal, readOnlyConnectEnabled: true }]) {
    const authority = googleConnectionAuthority(async name => name === "google_connection_callback_take"
      ? { state: "exchange", operationId: operation, ownerPrincipal: owner.principal, profile: personal,
        requestedScopes: mail, verifierCiphertext, keyVersion: 1 }
      : { ...result, operationId: operation, state: "refused", reason: "provider_refused" }, { env: () => env });
    const response = await authority.callback(request("/callback?state=" + state + "&error=access_denied", "GET"));
    assert.equal(response.status, 503);
  }
});

test("personal refresh rejects scope loss, expansion, missing proof and account changes before rotation or release", async () => {
  const refreshCiphertext = sealGoogleCredential("test-refresh-google", key, "refresh", owner.principal, undefined);
  for (const fields of [{}, { scope: mail.slice(0, 2).join(" ") }, { scope: GOOGLE_SCOPES.join(" ") },
    { scope: [...mail, drive].join(" ") }, { scope: mail.join(" "), id_token: idToken({ sub: "2002" }) }]) {
    const calls: string[] = [];
    const authority = googleConnectionAuthority(async (name, args) => {
      calls.push(name);
      if (name === "google_mcp_human_prepare") return { ownerPrincipal: owner.principal, googleSub: "1001",
        revision: 2, scopes: mail, keyVersion: 1, refreshCiphertext };
      assert.equal(args.p_expected_refresh_ciphertext, refreshCiphertext);
      return true;
    }, { env: () => personalEnv, fetchImpl: async () => Response.json({ ...fields, access_token: "ya29.synthetic-rotating-token",
      expires_in: 3600, token_type: "Bearer", refresh_token: "synthetic-rotation" }) });
    await assert.rejects(authority.mcpOwnerToken(owner.principal, "waiting"), { status: 403 });
    assert.deepEqual(calls, ["google_mcp_human_prepare", "google_connection_token_failed_if_current"]);
  }
});

test("a limited agent mint cannot reuse a full cached bearer, cross owners or mint after disconnect", async () => {
  const refreshCiphertext = sealGoogleCredential("synthetic-mail-refresh", key, "refresh", owner.principal, undefined);
  const grant = { ownerPrincipal: owner.principal, agentPrincipal: agent, googleSub: "1001", revision: 1, latchedAt: 0,
    scopes: mail, keyVersion: 1, refreshCiphertext };
  let confirms = true;
  let refreshed = 0;
  const authority = googleConnectionAuthority(async name => {
    if (name === "google_mcp_prepare" || name === "agent_runtime_google_prepare") return grant;
    if (name === "google_mcp_confirm") return confirms;
    throw new Error(name);
  }, { env: () => personalEnv, tokenCache: new Map([[owner.principal + "\0" + "1", {
    accessToken: "ya29.stale-full-access-token", expiresAt: Date.now() + 3600000, reusableUntil: Date.now() + 1800000,
    clientId: env.ATUM_GOOGLE_WEB_CLIENT_ID, keyVersion: 1, scopes: GOOGLE_SCOPES,
  }]]), fetchImpl: async () => {
    refreshed++;
    return Response.json({ scope: mail.join(" "), access_token: "ya29.synthetic-mail-read-token",
      token_type: "Bearer", expires_in: 3600 });
  } });
  await assert.rejects(authority.mcpToken(agent, agent, "waiting"), { status: 403 });
  await assert.rejects(authority.mcpToken(owner.principal, agent, "send_email"), { status: 403 });
  await assert.rejects(authority.hostToken("synthetic"), { status: 403 });
  await assert.rejects(authority.hostDriveIndexToken("synthetic"), { status: 403 });
  assert.equal(refreshed, 0);
  const token = await authority.mcpToken(owner.principal, agent, "search_mail");
  assert.equal(token.accessToken, "ya29.synthetic-mail-read-token");
  assert.deepEqual(token.scopes, mail);
  assert.equal(refreshed, 1);
  confirms = false;
  await assert.rejects(authority.mcpToken(owner.principal, agent, "search_mail"), { status: 403 });
});

test("explicit legacy compatibility serves /1 status only for valid /1 custody under healthy core and fails closed on conflicts or bad flags", async () => {
  const get = (profile?: string) => new Request("https://api.atum.test/google/status",
    profile !== undefined ? { headers: { "X-Atum-Google-Profile": profile } } : {});
  const base = { revision: 7, approvedAgents: ["main"], latchState: "none", modelPolicy: "google_protected_only",
    googleEmail: "owner@example.test" };
  const legacyRecords = [
    { state: "disconnected", profile: GOOGLE_CONNECTION_PROFILE, revision: 0, scopes: [],
      approvedAgents: ["main"], latchState: "none", modelPolicy: "none" },
    { state: "disconnected", profile: GOOGLE_CONNECTION_PROFILE, revision: 4, scopes: [],
      approvedAgents: ["main"], latchState: "latched", modelPolicy: "google_protected_only" },
    { ...base, profile: GOOGLE_CONNECTION_PROFILE, state: "ready", scopes: [...GOOGLE_SCOPES], connectedAt: 300,
      refusal: "google_account_mismatch" },
    { ...base, profile: GOOGLE_CONNECTION_PROFILE, state: "attention", scopes: [...GOOGLE_SCOPES],
      reason: "provider_unavailable" },
    { ...base, profile: GOOGLE_CONNECTION_PROFILE, state: "attention", scopes: [...GOOGLE_SCOPES],
      reason: "revocation_unknown" },
  ] as const;
  const limitedRecords = [
    { ...base, profile: personal, state: "ready", scopes: [...mail], connectedAt: 300 },
    { ...base, profile: personal, state: "attention", scopes: [...mail], reason: "provider_unavailable" },
    { ...base, profile: personal, state: "attention", scopes: [...mail], reason: "revocation_unknown" },
  ] as const;

  const envMatrix: ReadonlyArray<[string, Record<string, string | undefined>, "legacy" | "enabled" | "disabled"]> = [
    ["default off", env, "disabled"],
    ["compat absent + personal empty", { ...env, ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED: "" }, "disabled"],
    ["compat absent + personal malformed", { ...env, ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED: "yes" }, "disabled"],
    ["compat false + personal absent", { ...env, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "false" }, "disabled"],
    ["compat false + personal false", { ...env, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "false", ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED: "false" }, "disabled"],
    ["compat false + personal empty", { ...env, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "false", ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED: "" }, "disabled"],
    ["compat false + personal malformed", { ...env, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "false", ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED: "yes" }, "disabled"],
    ["compat true + personal absent", { ...env, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "true" }, "legacy"],
    ["compat true + personal false", { ...env, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "true", ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED: "false" }, "legacy"],
    ["compat true + personal empty", { ...env, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "true", ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED: "" }, "disabled"],
    ["compat true + personal malformed", { ...env, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "true", ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED: "yes" }, "disabled"],
    ["compat true + personal true (conflict)", { ...personalEnv, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "true" }, "disabled"],
    ["compat empty + personal absent", { ...env, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "" }, "disabled"],
    ["compat malformed + personal false", { ...env, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "1", ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED: "false" }, "disabled"],
    ["compat empty + personal true", { ...personalEnv, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "" }, "disabled"],
    ["compat malformed + personal true", { ...personalEnv, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "1" }, "disabled"],
    ["compat false + personal true", { ...personalEnv, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "false" }, "enabled"],
    ["compat absent + personal true", personalEnv, "enabled"],
    ["compat true + core off", { ...env, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "true", ATUM_MATRIX_GOOGLE_ENABLED: "false" }, "disabled"],
    ["compat true + missing core secret", { ...env, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "true", ATUM_GOOGLE_WEB_CLIENT_SECRET: "" }, "disabled"],
    ["compat true + bad core key", { ...env, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "true", GOOGLE_GRANT_SEALING_KEY: "invalid" }, "disabled"],
  ];

  for (const [label, settings, expectedMode] of envMatrix) {
    for (const record of [...legacyRecords, ...limitedRecords]) {
      let envReads = 0;
      let rpcCalls = 0;
      const authority = googleConnectionAuthority(async () => { rpcCalls += 1; return record; }, {
        env: () => { envReads += 1; return settings; },
      });
      const res = await authority.owner(owner, get(personal), "google-status");
      assert.equal(res.status, 200, `${label} / ${record.profile} / ${record.state}`);
      assert.equal(envReads, 1, `${label}: single settings snapshot`);
      assert.equal(rpcCalls, 1);
      const body = await res.json();
      if (record.profile === GOOGLE_CONNECTION_PROFILE && expectedMode === "legacy") {
        assert.deepEqual(body, record, `${label}: exact /1 record without offer key`);
        assert.equal("readOnlyConnectEnabled" in body, false);
      } else {
        assert.deepEqual(body, { ...record, profile: personal, readOnlyConnectEnabled: expectedMode === "enabled" }, label);
      }
    }
  }

  // Malformed or spoofed RPC records fail 503 on BOTH /1 and /3 headers; unknown header fails 400 with 0 RPCs;
  // RPC errors propagate directly.
  for (const badRecord of [
    { ...legacyRecords[0], profile: personal },
    { ...legacyRecords[2], readOnlyConnectEnabled: true },
    { ...limitedRecords[0], readOnlyConnectEnabled: true },
    { ...limitedRecords[0], scopes: [...GOOGLE_SCOPES] },
  ]) {
    for (const hdr of [undefined, GOOGLE_CONNECTION_PROFILE, personal]) {
      const authority = googleConnectionAuthority(async () => badRecord, {
        env: () => ({ ...env, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "true" }),
      });
      assert.equal((await authority.owner(owner, get(hdr), "google-status")).status, 503);
    }
  }
  let badHeaderRpcs = 0;
  const badHeaderAuth = googleConnectionAuthority(async () => { badHeaderRpcs += 1; return legacyRecords[0]; }, { env: () => env });
  for (const badHdr of ["", "atum.google-connection/2", "unknown"]) {
    assert.equal((await badHeaderAuth.owner(owner, get(badHdr), "google-status")).status, 400);
  }
  assert.equal(badHeaderRpcs, 0);
  for (const [statusCode, reason] of [[403, "not_eligible"], [503, "unavailable"]] as const) {
    const errAuth = googleConnectionAuthority(async () => { throw new CloudAuthorityError(statusCode, reason); }, {
      env: () => ({ ...env, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "true" }),
    });
    const res = await errAuth.owner(owner, get(personal), "google-status");
    assert.equal(res.status, statusCode);
    assert.deepEqual(await res.json(), { error: `matrix_${statusCode}`, details: { reason } });
  }
});

test("/3 connect uses the single settings snapshot predicate while /1 connect remains independent", async () => {
  const v3ConnectBody = { profile: personal, requestId, returnTo: "desktop", expectedRevision: 0, services: ["gmail"] };
  const v1ConnectBody = { profile: GOOGLE_CONNECTION_PROFILE, requestId, returnTo: "mobile" };
  const cases: ReadonlyArray<[string, Record<string, string | undefined>, number]> = [
    ["default off", env, 403],
    ["legacy compat true", { ...env, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "true" }, 403],
    ["conflict compat+personal true", { ...personalEnv, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "true" }, 403],
    ["malformed compat + personal true", { ...personalEnv, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "invalid" }, 403],
    ["empty compat + personal true", { ...personalEnv, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "" }, 403],
    ["bad core + personal true", { ...personalEnv, GOOGLE_GRANT_SEALING_KEY: "invalid" }, 503],
    ["core off + personal true", { ...personalEnv, ATUM_MATRIX_GOOGLE_ENABLED: "false" }, 503],
  ];
  for (const [label, settings, expectedStatus] of cases) {
    let envReads = 0;
    let rpcs = 0;
    const auth = googleConnectionAuthority(async () => { rpcs += 1; return null; }, {
      env: () => { envReads += 1; return settings; },
    });
    const res = await auth.owner(owner, request("/google/connect", "POST", v3ConnectBody), "google-connect");
    assert.equal(res.status, expectedStatus, label);
    assert.equal(envReads, 1, `${label}: single settings snapshot`);
    assert.equal(rpcs, 0, `${label}: refused before begin`);
  }

  // Explicit /1 connect (including headerless mobile) stays allowed when /3 is disabled or compat is set.
  for (const settings of [env, { ...env, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "true" },
    { ...personalEnv, ATUM_MATRIX_GOOGLE_LEGACY_COMPAT: "true" }]) {
    const auth = googleConnectionAuthority(async (_name, args) => {
      const input = args.p_input as Record<string, unknown>;
      return { operationId: input.operationId, state: "pending", expiresAt: 1_791_101_400_000,
        returnTo: input.returnTo, stateHash: input.stateHash,
        verifierCiphertext: input.verifierCiphertext, keyVersion: input.keyVersion };
    }, { env: () => settings, now: () => 1_791_100_800_000, randomBytes: fixedRandom, randomUUID: () => operation });
    const res = await auth.owner(owner, request("/google/connect", "POST", v1ConnectBody), "google-connect");
    assert.equal(res.status, 200);
    assert.equal((await res.json()).profile, GOOGLE_CONNECTION_PROFILE);
  }
});

test("/3 disconnect validates custody once, sends /1 internally for full custody, preserves /3 for limited, and rejects disconnected/malformed without retry", async () => {
  const refreshCiphertext = sealGoogleCredential("synthetic-refresh-token", key, "refresh", owner.principal, undefined, fixedRandom);
  const fullReady = { profile: GOOGLE_CONNECTION_PROFILE, revision: 7, state: "ready", scopes: [...GOOGLE_SCOPES],
    approvedAgents: ["main"], latchState: "latched", modelPolicy: "google_protected_only", connectedAt: 300 };
  const fullAttention = { profile: GOOGLE_CONNECTION_PROFILE, revision: 8, state: "attention", scopes: [...GOOGLE_SCOPES],
    approvedAgents: ["main"], latchState: "latched", modelPolicy: "google_protected_only", reason: "revocation_unknown" };
  const limitedReady = { profile: personal, revision: 3, state: "ready", scopes: [...mail],
    approvedAgents: ["main"], latchState: "none", modelPolicy: "google_protected_only", connectedAt: 300,
    googleEmail: "owner@example.test" };
  const limitedAttention = { profile: personal, revision: 4, state: "attention", scopes: [...mail],
    approvedAgents: ["main"], latchState: "none", modelPolicy: "google_protected_only", reason: "revocation_unknown",
    googleEmail: "owner@example.test" };

  // 1) /3 disconnect against full /1 custody sends /1 internally; against limited /3 custody sends /3 internally;
  //    both preserve owner/requestId/expectedRevision, echo the wire /3 profile, and confirm 400 invalid_token.
  for (const [label, statusRow, expectedInternalProfile, expectedRevision, revokeStatus, revokeBody] of [
    ["full ready -> internal /1", fullReady, GOOGLE_CONNECTION_PROFILE, 7, 200, "{}"],
    ["full attention (same-request replay rev preserved) -> internal /1", fullAttention, GOOGLE_CONNECTION_PROFILE, 7, 400, JSON.stringify({ error: "invalid_token" })],
    ["limited ready (offers off) -> internal /3", limitedReady, personal, 3, 200, "{}"],
    ["limited attention (already revoked, offers off) -> internal /3", limitedAttention, personal, 4, 400, JSON.stringify({ error: "invalid_token" })],
  ] as const) {
    const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
    const auth = googleConnectionAuthority(async (name, args) => {
      calls.push({ name, args });
      if (name === "google_connection_status") return statusRow;
      if (name === "google_connection_disconnect_begin") {
        return { operationId: operation, revision: statusRow.revision + 1, refreshCiphertext, keyVersion: 1 };
      }
      if (name === "google_connection_disconnect_finish") return null;
      throw new Error(`unexpected ${name}`);
    }, { env: () => env, fetchImpl: async () => new Response(revokeBody, { status: revokeStatus }) });
    const req = request("/google/disconnect", "POST", { profile: personal, requestId, expectedRevision });
    req.headers.set("X-Atum-Google-Profile", personal);
    const res = await auth.owner(owner, req, "google-disconnect");
    assert.equal(res.status, 200, label);
    assert.deepEqual(await res.json(), {
      profile: personal, state: "revoking", operationId: operation, revision: statusRow.revision + 1,
    });
    assert.deepEqual(calls.map(c => c.name), [
      "google_connection_status", "google_connection_disconnect_begin", "google_connection_disconnect_finish",
    ]);
    assert.deepEqual(calls[1]!.args, {
      p_owner: owner.principal,
      p_input: { profile: expectedInternalProfile, requestId, expectedRevision },
    }, label);
    assert.equal(calls[2]!.args.p_outcome, "confirmed", label);
  }

  // 2) Disconnected, malformed/spoofed status, and status read errors fail closed with 0 begin calls.
  for (const [label, statusHandler, expectedCode] of [
    ["disconnected (none)", async () => ({ profile: GOOGLE_CONNECTION_PROFILE, revision: 0, state: "disconnected", scopes: [],
      approvedAgents: ["main"], latchState: "none", modelPolicy: "none" }), 403],
    ["disconnected (latched)", async () => ({ profile: GOOGLE_CONNECTION_PROFILE, revision: 5, state: "disconnected", scopes: [],
      approvedAgents: ["main"], latchState: "latched", modelPolicy: "google_protected_only" }), 403],
    ["malformed /3 disconnected", async () => ({ profile: personal, revision: 1, state: "disconnected", scopes: [],
      approvedAgents: ["main"], latchState: "none", modelPolicy: "none" }), 503],
    ["spoofed offer field", async () => ({ ...fullReady, readOnlyConnectEnabled: true }), 503],
    ["denied status read", async () => { throw new CloudAuthorityError(403, "not_eligible"); }, 403],
    ["unavailable status read", async () => { throw new CloudAuthorityError(503, "unavailable"); }, 503],
  ] as const) {
    let calls = 0;
    const auth = googleConnectionAuthority(async (name) => {
      calls += 1;
      assert.equal(name, "google_connection_status");
      return statusHandler();
    }, { env: () => env });
    const res = await auth.owner(owner, request("/google/disconnect", "POST", {
      profile: personal, requestId, expectedRevision: 1,
    }), "google-disconnect");
    assert.equal(res.status, expectedCode, label);
    assert.equal(calls, 1, label);
  }

  // 3) Begin failure (409 stale_revision, 403 not_eligible, 503 unavailable) propagates with zero retry.
  for (const [code, reason] of [[409, "stale_revision"], [403, "not_eligible"], [503, "unavailable"]] as const) {
    const names: string[] = [];
    const auth = googleConnectionAuthority(async (name) => {
      names.push(name);
      if (name === "google_connection_status") return fullReady;
      throw new CloudAuthorityError(code, reason);
    }, { env: () => env });
    const res = await auth.owner(owner, request("/google/disconnect", "POST", {
      profile: personal, requestId, expectedRevision: 6,
    }), "google-disconnect");
    assert.equal(res.status, code);
    assert.deepEqual(await res.json(), { error: `matrix_${code}`, details: { reason } });
    assert.deepEqual(names, ["google_connection_status", "google_connection_disconnect_begin"]);
  }

  // 4) Mismatched/unknown header on disconnect fails 400 with 0 RPCs; /1 disconnect does NOT read status or translate to /3.
  const v1Calls: string[] = [];
  const v1Auth = googleConnectionAuthority(async (name, args) => {
    v1Calls.push(name);
    if (name === "google_connection_disconnect_begin") {
      assert.equal((args.p_input as Record<string, unknown>).profile, GOOGLE_CONNECTION_PROFILE);
      return { operationId: operation, revision: 8, refreshCiphertext, keyVersion: 1 };
    }
    if (name === "google_connection_disconnect_finish") return null;
    throw new Error(`unexpected ${name}`);
  }, { env: () => env, fetchImpl: async () => new Response("{}", { status: 200 }) });
  for (const [bodyProfile, hdr] of [
    [GOOGLE_CONNECTION_PROFILE, personal],
    [personal, GOOGLE_CONNECTION_PROFILE],
    [personal, "unknown"],
  ] as const) {
    const bad = request("/google/disconnect", "POST", { profile: bodyProfile, requestId, expectedRevision: 7 });
    bad.headers.set("X-Atum-Google-Profile", hdr);
    assert.equal((await v1Auth.owner(owner, bad, "google-disconnect")).status, 400);
  }
  assert.deepEqual(v1Calls, []);
  const v1Res = await v1Auth.owner(owner, request("/google/disconnect", "POST", {
    profile: GOOGLE_CONNECTION_PROFILE, requestId, expectedRevision: 7,
  }), "google-disconnect");
  assert.equal(v1Res.status, 200);
  assert.deepEqual(v1Calls, ["google_connection_disconnect_begin", "google_connection_disconnect_finish"]);
});
