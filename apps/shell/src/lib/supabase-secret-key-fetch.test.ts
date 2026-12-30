import assert from "node:assert/strict";
import test from "node:test";
import { createClient } from "@supabase/supabase-js";
import { secretKeyCompatibleFetch } from "./supabase/secret-key-fetch.ts";

function captureHeaders() {
  let captured: Headers | null = null;
  const baseFetch: typeof fetch = async (_input, init) => {
    captured = new Headers(init?.headers);
    return new Response(null, { status: 204 });
  };
  return { baseFetch, get headers() { return captured; } };
}

test("opaque Supabase secret keys are omitted from bearer authorization", async () => {
  const capture = captureHeaders();
  const secret = "sb_secret_example";
  await secretKeyCompatibleFetch(secret, capture.baseFetch)("https://example.test", {
    headers: { apikey: secret, authorization: `Bearer ${secret}` },
  });

  assert.equal(capture.headers?.get("apikey"), secret);
  assert.equal(capture.headers?.has("authorization"), false);
});

test("user session bearer tokens are preserved", async () => {
  const capture = captureHeaders();
  await secretKeyCompatibleFetch("sb_secret_example", capture.baseFetch)("https://example.test", {
    headers: { authorization: "Bearer user-jwt" },
  });

  assert.equal(capture.headers?.get("authorization"), "Bearer user-jwt");
});

test("legacy service-role JWT behavior is unchanged", async () => {
  const capture = captureHeaders();
  const legacyKey = "legacy-service-role-jwt";
  await secretKeyCompatibleFetch(legacyKey, capture.baseFetch)("https://example.test", {
    headers: { authorization: `Bearer ${legacyKey}` },
  });

  assert.equal(capture.headers?.get("authorization"), `Bearer ${legacyKey}`);
});

test("the installed Supabase client sends opaque secrets only as apikey", async () => {
  const capture = captureHeaders();
  const secret = "sb_secret_example";
  const client = createClient("https://projectref.supabase.co", secret, {
    auth: { autoRefreshToken: false, persistSession: false },
    global: { fetch: secretKeyCompatibleFetch(secret, capture.baseFetch) },
  });

  await client.from("probe").select("id").limit(1);

  assert.equal(capture.headers?.get("apikey"), secret);
  assert.equal(capture.headers?.has("authorization"), false);
});
