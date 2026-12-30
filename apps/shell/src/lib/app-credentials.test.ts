import assert from "node:assert/strict";
import test from "node:test";
import {
  buildLifecycleSsmParameterName,
  createAwsSsmParameterReader,
  createAwsSsmParameterReaderFromEnv,
  createLifecycleCredentialCache,
  identifyInboundAppCredential,
  outboundAppCredential,
  outboundAppCredentials,
  outboundAppLifecycleCredentials,
  resolveOutboundAppLifecycleCredential,
  secretMatchesSha256Hex,
  sha256Hex,
  type CredentialEnv,
} from "./app-credentials.ts";

function env(values: Record<string, string | undefined>): CredentialEnv {
  return { ...values };
}

test("directional outbound credentials are selected per app", () => {
  const credential = outboundAppCredential("Moon", env({
    ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ moon: { platform_to_app: ["moon-new", "moon-old"] } }),
    ATUM_PLATFORM_TOKEN: "shared-old",
  }));
  assert.deepEqual(credential, { token: "moon-new", source: "directional" });
});

test("an app's own invoke secret onboards it without touching the shared bundle", () => {
  const credentials = env({
    ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ moon: { platform_to_app: ["moon-invoke"] } }),
    ATUM_APP_INVOKE_CREDENTIAL_SKINEXA: " skinexa-invoke ",
  });
  assert.deepEqual(outboundAppCredential("Skinexa", credentials), { token: "skinexa-invoke", source: "directional" });
  assert.deepEqual(outboundAppCredentials("skinexa", credentials), ["skinexa-invoke"]);
  assert.deepEqual(outboundAppCredential("moon", credentials), { token: "moon-invoke", source: "directional" });
});

test("an app's own invoke secret is authoritative, and an empty one means none", () => {
  const bundle = JSON.stringify({ skinexa: { platform_to_app: ["bundled"] } });
  assert.deepEqual(outboundAppCredentials("skinexa", env({
    ATUM_APP_SERVICE_CREDENTIALS: bundle, ATUM_APP_INVOKE_CREDENTIAL_SKINEXA: "own",
  })), ["own"]);
  assert.equal(outboundAppCredential("skinexa", env({
    ATUM_APP_SERVICE_CREDENTIALS: bundle, ATUM_APP_INVOKE_CREDENTIAL_SKINEXA: "  ",
  })), null);
  assert.deepEqual(outboundAppCredentials("skinexa", env({ ATUM_APP_SERVICE_CREDENTIALS: bundle })), ["bundled"]);
});

test("outbound credentials reject the shared legacy fallback", () => {
  assert.equal(outboundAppCredential("moon", env({ ATUM_PLATFORM_TOKEN: "shared-old" })), null);
});

test("lifecycle credentials use their purpose-scoped inventory without replacing invoke credentials", () => {
  const credentials = env({
    ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ moon: { platform_to_app: ["moon-invoke"] } }),
    ATUM_APP_LIFECYCLE_CREDENTIALS: JSON.stringify({ moon: ["moon-lifecycle-new", "moon-lifecycle-old"] }),
  });
  assert.deepEqual(outboundAppCredential("moon", credentials), {
    token: "moon-invoke",
    source: "directional",
  });
  assert.deepEqual(outboundAppLifecycleCredentials("Moon", credentials), [
    "moon-lifecycle-new",
    "moon-lifecycle-old",
  ]);
});

test("an explicitly malformed lifecycle inventory fails closed", () => {
  const credentials = env({
    ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ moon: { platform_to_app: ["moon-invoke"] } }),
    ATUM_APP_LIFECYCLE_CREDENTIALS: "not-json",
  });
  assert.deepEqual(outboundAppLifecycleCredentials("moon", credentials), []);
});

test("lifecycle delivery falls back to the pre-dedicated inventory only when unset", () => {
  const credentials = env({
    ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ moon: { platform_to_app: ["moon-existing"] } }),
  });
  assert.deepEqual(outboundAppLifecycleCredentials("moon", credentials), ["moon-existing"]);
});

test("individual lifecycle entries normalize UUID case without changing invoke credentials", () => {
  const credentials = env({
    ATUM_LIFECYCLE_CREDENTIAL_ABCDEF12_3456_4789_ABCD_123456789ABC: "  individual  ",
    ATUM_APP_LIFECYCLE_CREDENTIALS: JSON.stringify({ andy: ["bundled"] }),
    ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ andy: { platform_to_app: ["invoke"] } }),
  });
  for (const id of ["abcdef12-3456-4789-abcd-123456789abc", "ABCDEF12-3456-4789-ABCD-123456789ABC", "AbCdEf12-3456-4789-aBcD-123456789aBc"]) {
    assert.deepEqual(outboundAppLifecycleCredentials("andy", credentials, id), ["individual"]);
  }
  assert.deepEqual(outboundAppCredential("andy", credentials), { token: "invoke", source: "directional" });
  assert.deepEqual(outboundAppCredentials("andy", credentials), ["invoke"]);
});

test("missing individual entries and nonstandard credential IDs retain the bundle", () => {
  const credentials = env({ ATUM_APP_LIFECYCLE_CREDENTIALS: JSON.stringify({ andy: ["bundled"] }) });
  for (const id of ["abcdef12-3456-4789-abcd-123456789abc", "00000000-0000-0000-0000-000000000000", "not-a-uuid"]) {
    assert.deepEqual(outboundAppLifecycleCredentials("andy", credentials, id), ["bundled"]);
  }
});

test("whitespace-only individual entries fail closed instead of using the bundle", () => {
  const credentials = env({
    ATUM_LIFECYCLE_CREDENTIAL_ABCDEF12_3456_4789_ABCD_123456789ABC: "   ",
    ATUM_APP_LIFECYCLE_CREDENTIALS: JSON.stringify({ andy: ["bundled"] }),
  });
  assert.deepEqual(outboundAppLifecycleCredentials("andy", credentials, "abcdef12-3456-4789-abcd-123456789abc"), []);
});

test("inbound identity is bound to the bearer instead of the request body", () => {
  const credentials = env({
    ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({
      moon: { app_to_platform: ["moon-a3"] },
      andy: { app_to_platform: ["andy-a3"] },
    }),
  });
  assert.deepEqual(identifyInboundAppCredential("moon-a3", credentials), { appId: "moon", source: "directional" });
  assert.deepEqual(identifyInboundAppCredential("andy-a3", credentials), { appId: "andy", source: "directional" });
});

test("duplicate inbound secrets fail closed", () => {
  const credentials = env({
    ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({
      moon: { app_to_platform: ["duplicate"] },
      andy: { app_to_platform: ["duplicate"] },
    }),
  });
  assert.equal(identifyInboundAppCredential("duplicate", credentials), null);
});

test("legacy inbound tokens are resolved independently of any claimed specialist", () => {
  const credentials = env({ ATUM_SPECIALIST_TOKENS: JSON.stringify({ moon: "moon-old", troly: "troly-old" }) });
  assert.deepEqual(identifyInboundAppCredential("moon-old", credentials), { appId: "moon", source: "legacy" });
  assert.equal(identifyInboundAppCredential("missing", credentials), null);
});

test("environment inbound credentials are limited to the v0 messages scope", () => {
  const credentials = env({
    ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ moon: { app_to_platform: ["moon-a3"] } }),
  });
  assert.deepEqual(
    identifyInboundAppCredential("moon-a3", credentials, "messages.write"),
    { appId: "moon", source: "directional" },
  );
  assert.equal(identifyInboundAppCredential("moon-a3", credentials, "memory.write"), null);
});

test("credential hashes are stable lowercase SHA-256", () => {
  assert.match(sha256Hex("secret"), /^[0-9a-f]{64}$/);
  assert.equal(sha256Hex("secret"), sha256Hex("secret"));
  assert.equal(secretMatchesSha256Hex("secret", sha256Hex("secret")), true);
  assert.equal(secretMatchesSha256Hex("other", sha256Hex("secret")), false);
  assert.equal(secretMatchesSha256Hex("secret", "not-a-hash"), false);
  for (const hash of [sha256Hex("secret").toUpperCase(), "a".repeat(63), "b".repeat(65), "g".repeat(64)]) {
    assert.equal(secretMatchesSha256Hex("secret", hash), false);
  }
});

test("buildLifecycleSsmParameterName validates environment and credential ID strictly", () => {
  const id = "ABCDEF12-3456-4789-ABCD-123456789ABC";
  assert.equal(
    buildLifecycleSsmParameterName("prod", id),
    "/atum/prod/app-lifecycle/abcdef12-3456-4789-abcd-123456789abc",
  );
  assert.equal(
    buildLifecycleSsmParameterName("nonprod-1", id),
    "/atum/nonprod-1/app-lifecycle/abcdef12-3456-4789-abcd-123456789abc",
  );
  for (const badEnv of ["", "PROD", "../prod", "prod/sub", "prod*", " prod", "1prod", "a".repeat(33)]) {
    assert.throws(() => buildLifecycleSsmParameterName(badEnv, id), /lifecycle_ssm_invalid_environment/);
  }
  for (const badId of ["", "not-a-uuid", "../abcdef12-3456-4789-abcd-123456789abc", "00000000-0000-0000-0000-000000000000", "abcdef12-3456-4789-abcd-123456789abc/extra"]) {
    assert.throws(() => buildLifecycleSsmParameterName("prod", badId), /lifecycle_ssm_invalid_credential_id/);
  }
});

test("resolveOutboundAppLifecycleCredential enforces strict source precedence: env 1 -> env 2 -> SSM 3", async () => {
  const credId = "abcdef12-3456-4789-abcd-123456789abc";
  const env1Token = "env1-individual-secret";
  const env2Token = "env2-bundle-secret";
  const ssmToken = "ssm-managed-secret";

  let ssmCalls = 0;
  const ssmReader = async (name: string) => {
    ssmCalls += 1;
    assert.equal(name, `/atum/prod/app-lifecycle/${credId}`);
    return ssmToken;
  };

  // Source 1 wins and never calls SSM.
  const fromEnv1 = await resolveOutboundAppLifecycleCredential({
    appId: "moon",
    credentialId: credId,
    expectedSecretHash: sha256Hex(env1Token),
    env: env({
      ATUM_LIFECYCLE_CREDENTIAL_ABCDEF12_3456_4789_ABCD_123456789ABC: env1Token,
      ATUM_APP_LIFECYCLE_CREDENTIALS: JSON.stringify({ moon: [env2Token] }),
      ATUM_LIFECYCLE_SSM_ENV: "prod",
    }),
    ssmReader,
  });
  assert.deepEqual(fromEnv1, { token: env1Token, source: "env_individual" });
  assert.equal(ssmCalls, 0);

  // Source 1 set to mismatched secret fails closed without falling back to bundle or SSM.
  const failedEnv1 = await resolveOutboundAppLifecycleCredential({
    appId: "moon",
    credentialId: credId,
    expectedSecretHash: sha256Hex(ssmToken),
    env: env({
      ATUM_LIFECYCLE_CREDENTIAL_ABCDEF12_3456_4789_ABCD_123456789ABC: "wrong-env1",
      ATUM_APP_LIFECYCLE_CREDENTIALS: JSON.stringify({ moon: [ssmToken] }),
      ATUM_LIFECYCLE_SSM_ENV: "prod",
    }),
    ssmReader,
  });
  assert.equal(failedEnv1, null);
  assert.equal(ssmCalls, 0);

  // Source 2 wins when Source 1 is unset and never calls SSM.
  const fromEnv2 = await resolveOutboundAppLifecycleCredential({
    appId: "moon",
    credentialId: credId,
    expectedSecretHash: sha256Hex(env2Token),
    env: env({
      ATUM_APP_LIFECYCLE_CREDENTIALS: JSON.stringify({ moon: [env2Token] }),
      ATUM_LIFECYCLE_SSM_ENV: "prod",
    }),
    ssmReader,
  });
  assert.deepEqual(fromEnv2, { token: env2Token, source: "env_bundle" });
  assert.equal(ssmCalls, 0);

  // Source 3 (SSM) resolves when env 1 is unset and env 2 has no matching secret.
  const fromSsm = await resolveOutboundAppLifecycleCredential({
    appId: "moon",
    credentialId: credId,
    expectedSecretHash: sha256Hex(ssmToken),
    env: env({
      ATUM_APP_LIFECYCLE_CREDENTIALS: JSON.stringify({ moon: [env2Token] }),
      ATUM_LIFECYCLE_SSM_ENV: "prod",
    }),
    ssmReader,
  });
  assert.deepEqual(fromSsm, { token: ssmToken, source: "ssm" });
  assert.equal(ssmCalls, 1);
});

test("resolveOutboundAppLifecycleCredential rejects invalid env or credential ID before calling SSM", async () => {
  let ssmCalls = 0;
  const ssmReader = async () => {
    ssmCalls += 1;
    return "should-never-be-read";
  };

  const badEnvResult = await resolveOutboundAppLifecycleCredential({
    appId: "acme",
    credentialId: "abcdef12-3456-4789-abcd-123456789abc",
    expectedSecretHash: sha256Hex("should-never-be-read"),
    env: env({ ATUM_LIFECYCLE_SSM_ENV: "../prod" }),
    ssmReader,
  });
  assert.equal(badEnvResult, null);
  assert.equal(ssmCalls, 0);

  const badIdResult = await resolveOutboundAppLifecycleCredential({
    appId: "acme",
    credentialId: "../not-a-uuid",
    expectedSecretHash: sha256Hex("should-never-be-read"),
    env: env({ ATUM_LIFECYCLE_SSM_ENV: "prod" }),
    ssmReader,
  });
  assert.equal(badIdResult, null);
  assert.equal(ssmCalls, 0);
});

test("resolveOutboundAppLifecycleCredential verifies SHA-256 hash and isolates per-invocation cache", async () => {
  const credId = "11111111-2222-4333-8444-555555555555";
  let currentSecret = "ssm-secret-v1";
  let reads = 0;
  const ssmReader = async () => {
    reads += 1;
    return currentSecret;
  };

  // Mismatched hash from SSM returns null.
  const mismatch = await resolveOutboundAppLifecycleCredential({
    appId: "acme",
    credentialId: credId,
    expectedSecretHash: sha256Hex("expected-different-secret"),
    env: env({ ATUM_LIFECYCLE_SSM_ENV: "prod" }),
    ssmReader,
  });
  assert.equal(mismatch, null);
  assert.equal(reads, 1);

  // Within one invocation cache, SSM is read only once.
  const invocationCache = createLifecycleCredentialCache();
  const first = await resolveOutboundAppLifecycleCredential({
    appId: "acme",
    credentialId: credId,
    expectedSecretHash: sha256Hex("ssm-secret-v1"),
    env: env({ ATUM_LIFECYCLE_SSM_ENV: "prod" }),
    ssmReader,
    credentialCache: invocationCache,
  });
  const second = await resolveOutboundAppLifecycleCredential({
    appId: "acme",
    credentialId: credId,
    expectedSecretHash: sha256Hex("ssm-secret-v1"),
    env: env({ ATUM_LIFECYCLE_SSM_ENV: "prod" }),
    ssmReader,
    credentialCache: invocationCache,
  });
  assert.deepEqual(first, { token: "ssm-secret-v1", source: "ssm" });
  assert.deepEqual(second, { token: "ssm-secret-v1", source: "ssm" });
  assert.equal(reads, 2);
  assert.equal(invocationCache.size, 1);

  // Clearing the invocation cache drops all cached secrets for the next invocation.
  invocationCache.clear();
  assert.equal(invocationCache.size, 0);
  currentSecret = "ssm-secret-v2";
  const nextInvocation = await resolveOutboundAppLifecycleCredential({
    appId: "acme",
    credentialId: credId,
    expectedSecretHash: sha256Hex("ssm-secret-v2"),
    env: env({ ATUM_LIFECYCLE_SSM_ENV: "prod" }),
    ssmReader,
    credentialCache: invocationCache,
  });
  assert.deepEqual(nextInvocation, { token: "ssm-secret-v2", source: "ssm" });
  assert.equal(reads, 3);
});

test("createAwsSsmParameterReader supports Vercel OIDC STS AssumeRoleWithWebIdentity and static IAM fallback", async () => {
  const paramA = "/atum/prod/app-lifecycle/11111111-2222-4333-8444-555555555555";
  const paramB = "/atum/prod/app-lifecycle/66666666-7777-4888-8999-aaaaaaaaaaaa";
  const requests: Array<{ url: string; method: string; headers: Headers; body: string }> = [];

  const oidcFetch: typeof fetch = async (input, init) => {
    const url = String(input);
    const headers = new Headers(init?.headers);
    const body = String(init?.body ?? "");
    requests.push({ url, method: init?.method ?? "GET", headers, body });

    if (url.startsWith("https://sts.ap-southeast-1.amazonaws.com/")) {
      assert.match(body, /Action=AssumeRoleWithWebIdentity/u);
      assert.match(body, /WebIdentityToken=oidc-jwt-token/u);
      return new Response(
        "<AssumeRoleWithWebIdentityResponse><AssumeRoleWithWebIdentityResult><Credentials>"
        + "<AccessKeyId>ASIATESTKEY123456789</AccessKeyId>"
        + "<SecretAccessKey>sts-temp-secret-key</SecretAccessKey>"
        + "<SessionToken>sts-temp-session-token</SessionToken>"
        + "</Credentials></AssumeRoleWithWebIdentityResult></AssumeRoleWithWebIdentityResponse>",
        { status: 200, headers: { "content-type": "application/xml" } },
      );
    }

    assert.equal(url, "https://ssm.ap-southeast-1.amazonaws.com/");
    assert.equal(headers.get("x-amz-target"), "AmazonSSM.GetParameter");
    assert.equal(headers.get("x-amz-security-token"), "sts-temp-session-token");
    assert.match(
      headers.get("authorization") ?? "",
      /^AWS4-HMAC-SHA256 Credential=ASIATESTKEY123456789\/20261214\/ap-southeast-1\/ssm\/aws4_request,/u,
    );
    const parsed = JSON.parse(body) as { Name: string; WithDecryption: boolean };
    assert.equal(parsed.WithDecryption, true);
    if (parsed.Name === paramB) {
      return new Response(JSON.stringify({ __type: "ParameterNotFound" }), { status: 400 });
    }
    return new Response(
      JSON.stringify({ Parameter: { Name: parsed.Name, Type: "SecureString", Value: "decrypted-bearer-value" } }),
      { status: 200, headers: { "content-type": "application/x-amz-json-1.1" } },
    );
  };

  const oidcReader = createAwsSsmParameterReader({
    region: "ap-southeast-1",
    roleArn: "arn:aws:iam::123456789012:role/atum-shell-app-lifecycle-ssm-prod",
    oidcToken: "oidc-jwt-token",
    fetchImpl: oidcFetch,
    now: () => new Date("2026-12-14T10:00:00.000Z"),
  });

  // First call assumes role + reads paramA; second call reuses the invocation's STS creds and handles ParameterNotFound.
  assert.equal(await oidcReader(paramA), "decrypted-bearer-value");
  // Independent Botocore SigV4Auth vector for the fixed instant, session and JSON bytes above.
  assert.equal(requests[1]?.headers.get("authorization"),
    "AWS4-HMAC-SHA256 Credential=ASIATESTKEY123456789/20261214/ap-southeast-1/ssm/aws4_request,"
    + "SignedHeaders=content-type;host;x-amz-content-sha256;x-amz-date;x-amz-security-token;x-amz-target,"
    + "Signature=e211c9e4b4b352ed2afd3d1db25ec02add15c13bdbe8da11d3386bf3096f4860");
  assert.equal(await oidcReader(paramB), null);
  assert.equal(requests.filter((r) => r.url.includes("sts.")).length, 1);
  assert.equal(requests.filter((r) => r.url.includes("ssm.")).length, 2);

  // Static IAM fallback calls SSM directly without STS.
  const staticRequests: string[] = [];
  const staticReader = createAwsSsmParameterReader({
    region: "ap-southeast-1",
    accessKeyId: "AKIAEXAMPLE123456789",
    secretAccessKey: "static-secret-key",
    fetchImpl: async (input, init) => {
      const url = String(input);
      staticRequests.push(url);
      const headers = new Headers(init?.headers);
      assert.equal(headers.get("x-amz-security-token"), null);
      assert.match(
        headers.get("authorization") ?? "",
        /^AWS4-HMAC-SHA256 Credential=AKIAEXAMPLE123456789\/20261214\/ap-southeast-1\/ssm\/aws4_request,/u,
      );
      return new Response(
        JSON.stringify({ Parameter: { Name: paramA, Type: "SecureString", Value: "static-decrypted-bearer" } }),
        { status: 200 },
      );
    },
    now: () => new Date("2026-12-14T10:00:00.000Z"),
  });
  assert.equal(await staticReader(paramA), "static-decrypted-bearer");
  assert.deepEqual(staticRequests, ["https://ssm.ap-southeast-1.amazonaws.com/"]);

  // Non-SecureString parameters are rejected.
  const plainStringReader = createAwsSsmParameterReader({
    region: "ap-southeast-1",
    accessKeyId: "AKIAEXAMPLE123456789",
    secretAccessKey: "static-secret-key",
    fetchImpl: async () => new Response(
      JSON.stringify({ Parameter: { Name: paramA, Type: "String", Value: "plaintext-not-allowed" } }),
      { status: 200 },
    ),
  });
  await assert.rejects(() => plainStringReader(paramA), /lifecycle_ssm_not_secure_string/);
});

test("SSM requires the named SecureString and hashes its exact bytes before caching", async () => {
  const credentialId = "11111111-2222-4333-8444-555555555555";
  const Name = buildLifecycleSsmParameterName("prod", credentialId);
  const Value = "synthetic-value";
  const credentialCache = createLifecycleCredentialCache();
  const responses = [
    { Name, Value },
    { Name: "some-other-name", Type: "SecureString", Value },
    { Name, Type: "SecureString", Value: Value + " " },
    { Name, Type: "SecureString", Value },
  ];
  const ssmReader = createAwsSsmParameterReader({
    accessKeyId: "fixture", secretAccessKey: "fixture",
    fetchImpl: async () => Response.json({ Parameter: responses.shift() }),
  });
  const resolve = () => resolveOutboundAppLifecycleCredential({
    appId: "acme", env: {}, credentialId, expectedSecretHash: sha256Hex(Value), ssmReader, credentialCache,
  });
  for (let index = 0; index < 3; index++) {
    assert.equal(await resolve(), null);
    assert.equal(credentialCache.size, 0);
  }
  assert.deepEqual(await resolve(), { token: Value, source: "ssm" });
  assert.equal(credentialCache.size, 1);
});

test("dedicated static credentials do not inherit parts of an ambient AWS session", async () => {
  const keys = {
    AWS_ACCESS_KEY_ID: "ambient", AWS_SECRET_ACCESS_KEY: "ambient-secret", AWS_SESSION_TOKEN: "ambient-session",
    ATUM_LIFECYCLE_SSM_ACCESS_KEY_ID: "dedicated",
  };
  assert.equal(createAwsSsmParameterReaderFromEnv(keys), null);
  const name = "/atum/prod/app-lifecycle/11111111-2222-4333-8444-555555555555";
  const reader = createAwsSsmParameterReaderFromEnv({ ...keys, ATUM_LIFECYCLE_SSM_SECRET_ACCESS_KEY: "fixture" }, {
    fetchImpl: async (_url, init) => {
      const request = new Headers(init?.headers);
      assert.equal(request.has("x-amz-security-token"), false);
      assert.match(request.get("authorization")!, /Credential=dedicated\//);
      return Response.json({ Parameter: { Name: name, Type: "SecureString", Value: "fixture" } });
    },
  });
  assert.equal(await reader!(name), "fixture");
});
