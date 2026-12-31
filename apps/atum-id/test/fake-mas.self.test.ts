import assert from "node:assert/strict";
import { after, before, beforeEach, describe, it } from "node:test";
import {
  computeLinkCompleteRequestDigest,
  decodeJwt,
  generateEs256KeyPair,
  generatePkceS256,
  randomBase64Url,
  signJwtEs256,
  verifyJwtEs256,
} from "./helpers/crypto.ts";
import { FakeMasServer } from "./helpers/fake-mas.ts";
import {
  assertFrozenIdTokenProfile,
  assertHostCookieAttributes,
  assertNoSecretLeakage,
} from "./helpers/op-target.ts";
import {
  LINK_COMPLETE_ASSERTION_TYP,
  rawHttpRequest,
  SyntheticRpClient,
  TestCookieJar,
} from "./helpers/synthetic-rp.ts";

describe("WS-P5 standalone self-test: Recording Fake MAS + Synthetic RP + Frozen Token Profile", () => {
  let mas: FakeMasServer;
  let masOrigin: string;
  let nowMs = 1_767_110_400_000; // deterministic test epoch

  before(async () => {
    mas = new FakeMasServer({
      nowMs: () => nowMs,
      client: {
        clientId: "atum_id_upstream_self_test",
        clientSecret: "self_test_upstream_secret_9f8e7d6c",
        redirectUris: ["https://id.atumplatform.com/upstream/callback"],
      },
      defaultSub: "01JMASUSERSELF000000000001",
      alternateSub: "01JMASUSERSELF000000000002",
    });
    masOrigin = await mas.start();
  });

  after(async () => {
    await mas.close();
  });

  beforeEach(() => {
    mas.clearFaults();
    mas.resetMetrics();
    nowMs = 1_767_110_400_000;
  });

  function basicAuthHeader(): string {
    const c = mas.getClient();
    return `Basic ${Buffer.from(`${c.clientId}:${c.clientSecret}`, "utf8").toString("base64")}`;
  }

  async function doCleanMasExchange(options?: {
    prompt?: string;
    cookieJar?: TestCookieJar;
    revoke?: boolean;
  }) {
    const c = mas.getClient();
    const pkce = generatePkceS256();
    const state = randomBase64Url(24);
    const nonce = randomBase64Url(24);
    const jar = options?.cookieJar ?? new TestCookieJar();

    const authUrl = new URL(`${masOrigin}/authorize`);
    authUrl.searchParams.set("client_id", c.clientId);
    authUrl.searchParams.set("redirect_uri", c.redirectUris[0]);
    authUrl.searchParams.set("response_type", "code");
    authUrl.searchParams.set("scope", "openid");
    authUrl.searchParams.set("state", state);
    authUrl.searchParams.set("nonce", nonce);
    authUrl.searchParams.set("code_challenge", pkce.codeChallenge);
    authUrl.searchParams.set("code_challenge_method", "S256");
    if (options?.prompt) {
      authUrl.searchParams.set("prompt", options.prompt);
    }

    const authRes = await rawHttpRequest(authUrl.toString(), { cookieJar: jar });
    assert.equal(authRes.status, 302);
    const cbUrl = new URL(authRes.header("location")!);
    const code = cbUrl.searchParams.get("code");
    assert.ok(code, "Expected MAS authorization code");

    const tokForm = new URLSearchParams({
      grant_type: "authorization_code",
      code,
      redirect_uri: c.redirectUris[0],
      code_verifier: pkce.codeVerifier,
    });
    const tokRes = await rawHttpRequest(`${masOrigin}/oauth2/token`, {
      method: "POST",
      headers: {
        authorization: basicAuthHeader(),
        "content-type": "application/x-www-form-urlencoded",
      },
      body: tokForm.toString(),
    });
    assert.equal(tokRes.status, 200);
    const tokBody = tokRes.json<{
      access_token: string;
      id_token: string;
      refresh_token?: string;
    }>();

    if (options?.revoke !== false) {
      const revokeRes = await rawHttpRequest(`${masOrigin}/oauth2/revoke`, {
        method: "POST",
        headers: {
          authorization: basicAuthHeader(),
          "content-type": "application/x-www-form-urlencoded",
        },
        body: new URLSearchParams({
          token: tokBody.access_token,
          token_type_hint: "access_token",
        }).toString(),
      });
      assert.equal(revokeRes.status, 200);
    }

    return { cbUrl, state, nonce, tokBody, jar };
  }

  it("serves MAS discovery and JWKS matching §1.1 profile and completes clean S256 + revocation flow", async () => {
    const discRes = await rawHttpRequest(`${masOrigin}/.well-known/openid-configuration`);
    assert.equal(discRes.status, 200);
    const disc = discRes.json<Record<string, unknown>>();
    assert.equal(disc.issuer, `${masOrigin}/`);
    assert.equal(disc.authorization_endpoint, `${masOrigin}/authorize`);
    assert.equal(disc.token_endpoint, `${masOrigin}/oauth2/token`);
    assert.equal(disc.jwks_uri, `${masOrigin}/oauth2/keys.json`);
    assert.equal(disc.revocation_endpoint, `${masOrigin}/oauth2/revoke`);
    assert.deepEqual(disc.id_token_signing_alg_values_supported, ["ES256"]);

    const jwksRes = await rawHttpRequest(`${masOrigin}/oauth2/keys.json`);
    assert.equal(jwksRes.status, 200);
    const jwks = jwksRes.json<{ keys: Record<string, unknown>[] }>();
    assert.equal(jwks.keys.length, 1);

    const { cbUrl, state, nonce, tokBody, jar } = await doCleanMasExchange();
    assert.equal(cbUrl.searchParams.get("state"), state);

    const verified = verifyJwtEs256(tokBody.id_token, jwks.keys);
    assert.equal(verified.payload.iss, `${masOrigin}/`);
    assert.equal(verified.payload.sub, "01JMASUSERSELF000000000001");
    assert.equal(verified.payload.aud, "atum_id_upstream_self_test");
    assert.equal(verified.payload.nonce, nonce);

    // Browser MAS session MUST survive access_token revocation (§2.2.4)
    const masSession = jar.get("session");
    assert.ok(masSession, "Expected MAS session cookie");
    assert.equal(mas.isBrowserSessionActive(masSession.value), true);

    // Strict MAS compliance assertion passes
    mas.assertStrictMasCompliance({ minExchanges: 1 });
    const metrics = mas.getMetrics();
    assert.equal(metrics.authorizeCalls.length, 1);
    assert.equal(metrics.tokenCalls.length, 1);
    assert.equal(metrics.revokeCalls.length, 1);
    assert.equal(metrics.forbiddenCalls.length, 0);
    assert.deepEqual(metrics.pkceMethodsSeen, ["S256"]);
  });

  it("supports ES256 key rotation, overlap verification, and compromise key removal", async () => {
    const oldKid = mas.getActiveKid();
    const { tokBody: beforeRot } = await doCleanMasExchange();

    const rotated = mas.rotateSigningKey("mas-es256-rotated-k2");
    assert.notEqual(rotated.kid, oldKid);
    const { tokBody: afterRot } = await doCleanMasExchange();

    // During overlap window, BOTH old and new tokens verify against JWKS
    const overlapJwks = (await rawHttpRequest(`${masOrigin}/oauth2/keys.json`)).json<{
      keys: Record<string, unknown>[];
    }>();
    assert.equal(overlapJwks.keys.length, 2);
    verifyJwtEs256(beforeRot.id_token, overlapJwks.keys);
    verifyJwtEs256(afterRot.id_token, overlapJwks.keys);

    // After retiring old keys, old token MUST fail verification while new token passes
    mas.retireOldKeys();
    const postOverlapJwks = (await rawHttpRequest(`${masOrigin}/oauth2/keys.json`)).json<{
      keys: Record<string, unknown>[];
    }>();
    assert.equal(postOverlapJwks.keys.length, 1);
    assert.throws(() => verifyJwtEs256(beforeRot.id_token, postOverlapJwks.keys));
    verifyJwtEs256(afterRot.id_token, postOverlapJwks.keys);

    // Emergency compromise removal removes active key immediately and rotates
    mas.removeKeyByKid(rotated.kid);
    const postCompromiseJwks = (await rawHttpRequest(`${masOrigin}/oauth2/keys.json`)).json<{
      keys: Record<string, unknown>[];
    }>();
    assert.throws(() => verifyJwtEs256(afterRot.id_token, postCompromiseJwks.keys));
  });

  it("injects every N-U1..U6 and G4/A3 fault cleanly and records forbidden endpoints", async () => {
    // 1. Wrong iss, wrong aud, bad nonce, expired exp, canary PII, unexpected refresh_token
    mas.setFaults({
      wrongIssuer: "https://evil-mas.example/",
      wrongAudience: "wrong-client-id",
      badNonce: "wrong-nonce-value",
      expiredIdTokenSeconds: -600,
      injectRefreshToken: "mas_unexpected_rt_canary",
      canaryClaims: {
        email: "canary-leak@privaterelay.appleid.com",
        preferred_username: "canary_user_42",
        phone_number: "+84912345678",
      },
    });
    const { tokBody } = await doCleanMasExchange({ revoke: false });
    const decoded = decodeJwt(tokBody.id_token);
    assert.equal(decoded.payload.iss, "https://evil-mas.example/");
    assert.equal(decoded.payload.aud, "wrong-client-id");
    assert.equal(decoded.payload.nonce, "wrong-nonce-value");
    assert.ok((decoded.payload.exp as number) < Math.floor(nowMs / 1000));
    assert.equal(decoded.payload.email, "canary-leak@privaterelay.appleid.com");
    assert.equal(decoded.payload.phone_number, "+84912345678");
    assert.equal(tokBody.refresh_token, "mas_unexpected_rt_canary");

    // assertStrictMasCompliance MUST fail because access_token & refresh_token were not revoked
    assert.throws(() => mas.assertStrictMasCompliance(), /NOT revoked/);

    // 2. Wrong signing key fails JWKS verification
    mas.setFaults({ wrongSigningKey: true });
    const jwks = (await rawHttpRequest(`${masOrigin}/oauth2/keys.json`)).json<{
      keys: Record<string, unknown>[];
    }>();
    const { tokBody: badKeyTok } = await doCleanMasExchange({ revoke: true });
    assert.throws(() => verifyJwtEs256(badKeyTok.id_token, jwks.keys));

    // 3. Switch-account returning same sub vs alternate sub
    const jar = new TestCookieJar();
    const first = await doCleanMasExchange({ cookieJar: jar });
    assert.equal(decodeJwt(first.tokBody.id_token).payload.sub, "01JMASUSERSELF000000000001");

    mas.setFaults({ switchAccountReturnsSameSub: true });
    const sameSwitch = await doCleanMasExchange({ prompt: "login", cookieJar: jar });
    assert.equal(decodeJwt(sameSwitch.tokBody.id_token).payload.sub, "01JMASUSERSELF000000000001");

    mas.clearFaults();
    const realSwitch = await doCleanMasExchange({ prompt: "login", cookieJar: jar });
    assert.equal(decodeJwt(realSwitch.tokBody.id_token).payload.sub, "01JMASUSERSELF000000000002");

    // 4. Failed revocation fault
    mas.setFaults({ failRevocation: { status: 500, body: '{"error":"server_error"}' } });
    const failRevRes = await rawHttpRequest(`${masOrigin}/oauth2/revoke`, {
      method: "POST",
      headers: {
        authorization: basicAuthHeader(),
        "content-type": "application/x-www-form-urlencoded",
      },
      body: "token=some_token",
    });
    assert.equal(failRevRes.status, 500);

    // 5. Forbidden endpoints are recorded and cause compliance failure
    mas.clearFaults();
    for (const ep of [
      { method: "POST", path: "/oauth2/registration" },
      { method: "POST", path: "/oauth2/device" },
      { method: "GET", path: "/userinfo" },
      { method: "POST", path: "/oauth2/introspect" },
    ]) {
      await rawHttpRequest(`${masOrigin}${ep.path}`, {
        method: ep.method,
        headers: { authorization: basicAuthHeader() },
      });
    }
    assert.equal(mas.getMetrics().forbiddenCalls.length, 4);
    assert.throws(() => mas.assertStrictMasCompliance(), /Forbidden MAS endpoints/);
  });

  it("builds and verifies ES256 RFC 7523 assertions for /token and /link/complete with canonical digest", () => {
    const rp = new SyntheticRpClient({
      clientId: "moon-web-test",
      redirectUri: "https://moon.atumplatform.com/auth/atum/callback",
      nowMs: () => nowMs,
    });

    const tokenEndpoint = "https://id.atumplatform.com/token";
    const linkCompleteUrl = "https://id.atumplatform.com/link/complete";

    // /token client assertion
    const tokAssertion = rp.buildTokenClientAssertion(tokenEndpoint);
    const verifiedTok = verifyJwtEs256(tokAssertion.assertion, rp.getJwks().keys);
    assert.equal(verifiedTok.header.alg, "ES256");
    assert.equal(verifiedTok.header.kid, rp.getActiveKey().kid);
    assert.equal(verifiedTok.payload.iss, "moon-web-test");
    assert.equal(verifiedTok.payload.sub, "moon-web-test");
    assert.equal(verifiedTok.payload.aud, tokenEndpoint);
    assert.equal(verifiedTok.payload.jti, tokAssertion.jti);
    assert.ok((verifiedTok.payload.exp as number) - (verifiedTok.payload.iat as number) <= 60);

    // /link/complete client assertion with canonical digest
    const claimId = "11111111-2222-4333-8444-555555555555";
    const claimToken = randomBase64Url(32);
    const bearerToken = `atum_opaque_${randomBase64Url(32)}`;

    const lcAssertion = rp.buildLinkCompleteAssertion({
      linkCompleteUrl,
      bearerToken,
      claimId,
      claimToken,
    });
    const verifiedLc = verifyJwtEs256(lcAssertion.assertion, rp.getJwks().keys);
    assert.equal(verifiedLc.header.typ, LINK_COMPLETE_ASSERTION_TYP);
    assert.equal(verifiedLc.payload.aud, linkCompleteUrl);
    assert.notEqual(verifiedLc.payload.aud, tokenEndpoint);
    const expectedDigest = computeLinkCompleteRequestDigest({
      method: "POST",
      url: linkCompleteUrl,
      bearerToken,
      claimId,
      claimToken,
    });
    assert.equal(verifiedLc.payload.atum_request_digest, expectedDigest);

    // Tampering with ANY canonical field produces a different digest
    const tamperedDigest = computeLinkCompleteRequestDigest({
      method: "POST",
      url: linkCompleteUrl,
      bearerToken,
      claimId,
      claimToken: `${claimToken}x`,
    });
    assert.notEqual(tamperedDigest, expectedDigest);
  });

  it("enforces TestCookieJar __Host- attributes, duplicate cookie crafting, and frozen ID token profile", () => {
    // Valid __Host- cookies pass
    assertHostCookieAttributes([
      "__Host-atum_interaction=abc123; Path=/; HttpOnly; Secure; SameSite=Lax",
      "__Host-atum_session=xyz789; Path=/; HttpOnly; Secure; SameSite=Strict",
    ]);

    // Missing __Host- or Domain present fails
    assert.throws(() =>
      assertHostCookieAttributes(["atum_session=abc; Path=/; HttpOnly; Secure; SameSite=Lax"]),
    );
    assert.throws(() =>
      assertHostCookieAttributes([
        "__Host-atum_session=abc; Domain=.atumplatform.com; Path=/; HttpOnly; Secure; SameSite=Lax",
      ]),
    );

    const jar = new TestCookieJar();
    jar.ingestSetCookie("__Host-atum_interaction=legit; Path=/; HttpOnly; Secure; SameSite=Lax");
    const dupHeader = jar.toHeaderWithDuplicate("__Host-atum_interaction", "hostile", true);
    assert.equal(dupHeader, "__Host-atum_interaction=hostile; __Host-atum_interaction=legit");

    // Frozen ID token profile verification (positive & negative controls)
    const opKey = generateEs256KeyPair("op-es256-k1");
    const nowSec = Math.floor(nowMs / 1000);
    const validNeverLinked = signJwtEs256(
      {
        iss: "https://id.atumplatform.com/",
        sub: `ps_${"A".repeat(43)}`,
        aud: "moon-web-test",
        iat: nowSec,
        exp: nowSec + 300,
        nonce: "nonce-123",
        atum_installation_id: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
        atum_link_state: "never_linked",
        atum_link_epoch: 0,
        atum_link_attempt: "B".repeat(43),
      },
      opKey,
    );

    assertFrozenIdTokenProfile(validNeverLinked, {
      issuer: "https://id.atumplatform.com/",
      clientId: "moon-web-test",
      nonce: "nonce-123",
      jwks: [opKey.publicJwk],
      nowSec,
      expectedLinkState: "never_linked",
      expectLinkAttempt: true,
    });

    // Rejects forbidden sid claim
    const withSid = signJwtEs256(
      {
        iss: "https://id.atumplatform.com/",
        sub: `ps_${"A".repeat(43)}`,
        aud: "moon-web-test",
        iat: nowSec,
        exp: nowSec + 300,
        nonce: "nonce-123",
        atum_installation_id: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
        atum_link_state: "linked",
        atum_link_epoch: 1,
        sid: "forbidden-session-id",
      },
      opKey,
    );
    assert.throws(
      () =>
        assertFrozenIdTokenProfile(withSid, {
          issuer: "https://id.atumplatform.com/",
          clientId: "moon-web-test",
          nonce: "nonce-123",
          jwks: [opKey.publicJwk],
          nowSec,
        }),
      /Forbidden claim "sid"/,
    );

    // Rejects atum_link_attempt when linked
    const linkedWithAttempt = signJwtEs256(
      {
        iss: "https://id.atumplatform.com/",
        sub: `ps_${"A".repeat(43)}`,
        aud: "moon-web-test",
        iat: nowSec,
        exp: nowSec + 300,
        nonce: "nonce-123",
        atum_installation_id: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
        atum_link_state: "linked",
        atum_link_epoch: 2,
        atum_link_attempt: "C".repeat(43),
      },
      opKey,
    );
    assert.throws(
      () =>
        assertFrozenIdTokenProfile(linkedWithAttempt, {
          issuer: "https://id.atumplatform.com/",
          clientId: "moon-web-test",
          nonce: "nonce-123",
          jwks: [opKey.publicJwk],
          nowSec,
        }),
      /atum_link_attempt is forbidden/,
    );

    // Rejects secret leakage
    assert.throws(
      () => assertNoSecretLeakage("error: leaked canary-email@example.invalid", ["canary-email@example.invalid"]),
      /leaked/,
    );
  });
});
