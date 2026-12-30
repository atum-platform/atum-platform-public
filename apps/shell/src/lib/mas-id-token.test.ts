import assert from "node:assert/strict";
import { createHmac, generateKeyPairSync, sign, type JsonWebKey, type KeyObject } from "node:crypto";
import test from "node:test";

import { masJwks, verifyMasIdToken, type MasJwks } from "./mas-id-token.ts";

// Real keys and real signatures: the bytes a MAS-issued ID token carries.
const rsa = generateKeyPairSync("rsa", { modulusLength: 2048 });
const ec = generateKeyPairSync("ec", { namedCurve: "P-256" });
const other = generateKeyPairSync("rsa", { modulusLength: 2048 });
const jwk = (key: KeyObject, kid: string, alg: string): JsonWebKey => ({ ...key.export({ format: "jwk" }), kid, alg, use: "sig" });
const RSA_JWK = jwk(rsa.publicKey, "rsa-1", "RS256");
const EC_JWK = jwk(ec.publicKey, "ec-1", "ES256");
const b64 = (value: unknown) => Buffer.from(JSON.stringify(value)).toString("base64url");
const claims = { iss: "https://auth.atumplatform.com/", aud: "01JPHNDXPQ7R8S9T0V2W3X4Y5Z", sub: "01JZZZZZZZZZZZZZZZZZZZZZZA",
  nonce: "Qm9vdHN0cmFwTm9uY2VGb3JEZWxldGlvbjEyMzQ1Njc", auth_time: 1791199960, iat: 1791199970, exp: 1791203570 };

function jws(header: Record<string, unknown>, payload: unknown, key: KeyObject | null, ecdsa = false) {
  const input = `${b64(header)}.${b64(payload)}`;
  const signature = key ? sign("sha256", Buffer.from(input), ecdsa ? { key, dsaEncoding: "ieee-p1363" } : key) : Buffer.alloc(0);
  return `${input}.${signature.toString("base64url") || "AA"}`;
}
const fixed = (keys: JsonWebKey[], refreshed: JsonWebKey[] = keys): MasJwks & { calls: boolean[] } => {
  const calls: boolean[] = [];
  return { calls, keys: async (refresh = false) => { calls.push(refresh); return refresh ? refreshed : keys; } };
};

test("RS256 and ES256 tokens from the published keys verify, and return their claims", async () => {
  const keys = fixed([RSA_JWK, EC_JWK]);
  assert.deepEqual(await verifyMasIdToken(jws({ alg: "RS256", kid: "rsa-1" }, claims, rsa.privateKey), keys),
    { signature: "valid", claims });
  assert.deepEqual(await verifyMasIdToken(jws({ alg: "ES256", kid: "ec-1" }, claims, ec.privateKey, true), keys),
    { signature: "valid", claims });
});

test("a changed payload, another key, alg none, HS256 or a crit header never verifies", async () => {
  const keys = fixed([RSA_JWK]);
  const good = jws({ alg: "RS256", kid: "rsa-1" }, claims, rsa.privateKey);
  const [header, , signature] = good.split(".");
  const tampered = `${header}.${b64({ ...claims, sub: "someone-else" })}.${signature}`;
  assert.equal((await verifyMasIdToken(tampered, keys)).signature, "invalid");
  assert.equal((await verifyMasIdToken(jws({ alg: "RS256", kid: "rsa-1" }, claims, other.privateKey), keys)).signature, "invalid");
  assert.equal((await verifyMasIdToken(jws({ alg: "none" }, claims, null), keys)).signature, "invalid");
  const hsInput = `${b64({ alg: "HS256", kid: "rsa-1" })}.${b64(claims)}`;
  const hs = `${hsInput}.${createHmac("sha256", JSON.stringify(RSA_JWK)).update(hsInput).digest("base64url")}`;
  assert.equal((await verifyMasIdToken(hs, keys)).signature, "invalid");
  assert.equal((await verifyMasIdToken(jws({ alg: "RS256", kid: "rsa-1", crit: ["x"] }, claims, rsa.privateKey), keys)).signature, "invalid");
  assert.equal((await verifyMasIdToken("not.a.jws!", keys)).signature, "invalid");
  assert.equal((await verifyMasIdToken(jws({ alg: "RS256", kid: "rsa-1" }, ["array"], rsa.privateKey), keys)).signature, "invalid");
  // An invalid result never carries claims.
  assert.equal((await verifyMasIdToken(tampered, keys)).claims, null);
});

test("an unknown kid refreshes the keys once; without a kid the key must be unambiguous", async () => {
  const rotated = fixed([], [RSA_JWK]);
  assert.equal((await verifyMasIdToken(jws({ alg: "RS256", kid: "rsa-1" }, claims, rsa.privateKey), rotated)).signature, "valid");
  assert.deepEqual(rotated.calls, [false, true]);
  const two = fixed([RSA_JWK, jwk(other.publicKey, "rsa-2", "RS256")]);
  assert.equal((await verifyMasIdToken(jws({ alg: "RS256" }, claims, rsa.privateKey), two)).signature, "invalid");
  assert.equal((await verifyMasIdToken(jws({ alg: "RS256" }, claims, rsa.privateKey), fixed([RSA_JWK]))).signature, "valid");
});

test("keys that cannot be read are unavailable, never valid", async () => {
  const down: MasJwks = { keys: async () => { throw new Error("down"); } };
  assert.deepEqual(await verifyMasIdToken(jws({ alg: "RS256", kid: "rsa-1" }, claims, rsa.privateKey), down),
    { signature: "unavailable", claims: null });
});

test("the JWKS source is pinned to the issuer's discovery document and origin, and cached", async () => {
  const issuer = "https://auth.atumplatform.com/";
  const fetched: string[] = [];
  let now = 0;
  const serve = (discovery: Record<string, unknown>) => (async (url: URL | RequestInfo, init?: RequestInit) => {
    fetched.push(String(url));
    assert.equal(init?.redirect, "error");
    const body = String(url).endsWith("openid-configuration") ? discovery : { keys: [RSA_JWK] };
    return new Response(JSON.stringify(body), { status: 200 });
  }) as typeof fetch;
  const good = masJwks(issuer, { fetch: serve({ issuer, jwks_uri: `${issuer}oauth2/keys.json` }), now: () => now });
  assert.deepEqual(await good.keys(), [RSA_JWK]);
  assert.deepEqual(fetched, [`${issuer}.well-known/openid-configuration`, `${issuer}oauth2/keys.json`]);
  await good.keys();
  now = 30_000; await good.keys(true);
  assert.equal(fetched.length, 2, "cached for five minutes, and a forced refresh at most once a minute");
  now = 61_000; await good.keys(true);
  assert.equal(fetched.length, 4);
  await assert.rejects(masJwks(issuer, { fetch: serve({ issuer: "https://evil.test/", jwks_uri: `${issuer}oauth2/keys.json` }) }).keys());
  await assert.rejects(masJwks(issuer, { fetch: serve({ issuer, jwks_uri: "https://evil.test/keys.json" }) }).keys());
  await assert.rejects(masJwks(issuer, { fetch: (async () => new Response("no", { status: 500 })) as typeof fetch }).keys());
});
