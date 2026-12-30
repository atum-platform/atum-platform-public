import assert from "node:assert/strict";
import test from "node:test";
import { GOOGLE_CONNECTION_PROFILE, GOOGLE_SCOPES } from "./google-connection-authority.ts";
import { missingConnectEnv, readGoogleConnection, startGoogleConnect } from "./google-connect-link.ts";

const owner = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const operation = "33333333-3333-4333-8333-333333333333";
const serviceKey = "service-role-synthetic-key-0123456789";
const env = {
  ATUM_SUPABASE_URL: "https://db.atum.test/",
  ATUM_SUPABASE_SERVICE_ROLE_KEY: serviceKey,
  ATUM_MATRIX_GOOGLE_ENABLED: "true",
  ATUM_GOOGLE_WEB_CLIENT_ID: "synthetic.apps.googleusercontent.com",
  ATUM_GOOGLE_WEB_CLIENT_SECRET: "synthetic-client-secret",
  ATUM_GOOGLE_REDIRECT_URI: "https://api.atum.test/api/matrix/v1/google/callback",
  GOOGLE_GRANT_SEALING_KEY: Buffer.alloc(32, 7).toString("base64url"),
  ATUM_GOOGLE_GRANT_SEALING_KEY_VERSION: "1",
};

interface Seen { url: string; headers: Record<string, string>; body: Record<string, unknown> }

function database(answers: Record<string, (body: Record<string, unknown>) => { status?: number; body: unknown }>) {
  const seen: Seen[] = [];
  const fetchImpl: typeof fetch = async (url, init) => {
    const name = String(url).split("/rpc/")[1]!;
    const body = JSON.parse(String(init?.body)) as Record<string, unknown>;
    seen.push({ url: String(url), headers: Object.fromEntries(new Headers(init?.headers).entries()), body });
    const answer = answers[name]?.(body);
    if (!answer) return new Response(JSON.stringify({ code: "42883", message: "no such function" }), { status: 404 });
    return new Response(JSON.stringify(answer.body), { status: answer.status ?? 200 });
  };
  return { seen, fetchImpl };
}

test("the connect link is Google's authorization URL for the named owner, started through the real owner route", async () => {
  const { seen, fetchImpl } = database({
    google_connection_begin: body => {
      const input = body.p_input as Record<string, unknown>;
      return { body: { operationId: input.operationId, state: "pending", expiresAt: Date.now() + 600_000,
        returnTo: input.returnTo, stateHash: input.stateHash, verifierCiphertext: input.verifierCiphertext,
        keyVersion: input.keyVersion } };
    },
  });
  const link = await startGoogleConnect(owner, "desktop", { env, fetchImpl, randomUUID: () => operation });
  const url = new URL(link.authorizeUrl);
  assert.equal(url.origin + url.pathname, "https://accounts.google.com/o/oauth2/v2/auth");
  assert.equal(url.searchParams.get("scope"), GOOGLE_SCOPES.join(" "));
  assert.equal(url.searchParams.get("access_type"), "offline");
  assert.equal(url.searchParams.get("redirect_uri"), env.ATUM_GOOGLE_REDIRECT_URI);
  assert.equal(link.operationId, operation);
  assert.equal(seen.length, 1);
  assert.equal(seen[0]!.url, "https://db.atum.test/rest/v1/rpc/google_connection_begin");
  assert.equal(seen[0]!.headers["content-profile"], "atum");
  assert.equal(seen[0]!.body.p_owner, owner);
  const stored = seen[0]!.body.p_input as Record<string, unknown>;
  assert.match(String(stored.verifierCiphertext), /^v1[.]/u);
  assert.doesNotMatch(JSON.stringify(link), /synthetic-client-secret|service-role|verifier|sealing/iu, "the link carries no secret");
});

test("a database refusal surfaces as a closed reason without the service key or any SQL text", async () => {
  const { fetchImpl } = database({ google_connection_begin: () => ({ status: 403,
    body: { code: "P0001", message: "matrix_denied", details: "not_eligible", hint: serviceKey } }) });
  await assert.rejects(() => startGoogleConnect(owner, "desktop", { env, fetchImpl }), error => {
    assert.match((error as Error).message, /not_eligible|403/u);
    assert.doesNotMatch((error as Error).message, new RegExp(serviceKey, "u"));
    return true;
  });
});

test("an owner that is not a principal UUID, or a closed provider flag, never reaches the database", async () => {
  const { seen, fetchImpl } = database({});
  await assert.rejects(() => startGoogleConnect("not-a-uuid", "desktop", { env, fetchImpl }), /principal UUID/u);
  await assert.rejects(() => startGoogleConnect(owner, "web" as never, { env, fetchImpl }), /desktop or mobile/u);
  await assert.rejects(() => startGoogleConnect(owner, "desktop", { env: { ...env, ATUM_MATRIX_GOOGLE_ENABLED: "false" }, fetchImpl }));
  assert.equal(seen.length, 0);
  assert.deepEqual(missingConnectEnv({ ...env, GOOGLE_GRANT_SEALING_KEY: "", ATUM_MATRIX_GOOGLE_ENABLED: undefined }),
    ["GOOGLE_GRANT_SEALING_KEY", "ATUM_MATRIX_GOOGLE_ENABLED=true"]);
  assert.deepEqual(missingConnectEnv(env), []);
});

test("the status read reports state, revision and scope count and never custody", async () => {
  const { fetchImpl } = database({ google_connection_status: () => ({ body: {
    profile: GOOGLE_CONNECTION_PROFILE, revision: 1, state: "ready", scopes: [...GOOGLE_SCOPES], approvedAgents: ["main"],
    latchState: "none", modelPolicy: "google_protected_only", connectedAt: 1_791_100_800_000 } }) });
  const status = await readGoogleConnection(owner, { env, fetchImpl });
  assert.deepEqual(status, { state: "ready", revision: 1, scopeCount: 13, latchState: "none" });
});

test("an opaque Supabase secret key travels in apikey alone, a legacy service-role JWT in both, as the Shell's own client does", async () => {
  const status = { profile: GOOGLE_CONNECTION_PROFILE, revision: 0, state: "disconnected", scopes: [], approvedAgents: ["main"],
    latchState: "none", modelPolicy: "none" };
  for (const [key, bearer] of [["sb_secret_synthetic0123456789", undefined], [serviceKey, `Bearer ${serviceKey}`]] as const) {
    const { seen, fetchImpl } = database({ google_connection_status: () => ({ body: status }) });
    await readGoogleConnection(owner, { env: { ...env, ATUM_SUPABASE_SERVICE_ROLE_KEY: key }, fetchImpl });
    assert.equal(seen[0]!.headers.apikey, key);
    assert.equal(seen[0]!.headers.authorization, bearer);
  }
});
