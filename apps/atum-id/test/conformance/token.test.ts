import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  generateEs256KeyPair,
  generateRs256KeyPair,
  randomBase64Url,
  signJwtRs256,
} from "../helpers/crypto.ts";
import {
  assertFrozenIdTokenProfile,
  assertNoSecretLeakage,
  assertNoStateMutation,
  assertOAuthErrorResponse,
  driveAuthorizationFlow,
  MAX_CODE_TTL_SECONDS,
  MAX_TOKEN_TTL_SECONDS,
  resolveOpTarget,
  type OpTarget,
} from "../helpers/op-target.ts";
import { rawHttpRequest } from "../helpers/synthetic-rp.ts";

async function issueFreshCode(target: OpTarget, client = target.primaryClient) {
  target.fakeMas.clearFaults();
  const flow = await driveAuthorizationFlow({
    target,
    client,
    masSub: target.cohortAllowedMasSub,
    consentDecision: "approve",
  });
  assert.ok(flow.code, "Expected fresh authorization code from positive flow");
  return flow;
}

async function fetchOpJwks(target: OpTarget): Promise<Record<string, unknown>[]> {
  const res = await rawHttpRequest(target.endpoints.jwks);
  assert.equal(res.status, 200);
  return res.json<{ keys: Record<string, unknown>[] }>().keys;
}

describe("Atum ID Conformance — Token Endpoint, Replay & Client Assertions (N-T1..N-T7)", () => {
  it("N-T1: rejects missing or wrong PKCE code_verifier after verifying positive control", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    // Positive control first
    const positiveFlow = await issueFreshCode(target);
    const { response: okRes } = await target.primaryClient.exchangeAuthorizationCode(
      target.endpoints.token,
      {
        code: positiveFlow.code!,
        codeVerifier: positiveFlow.authRequest.pkce.codeVerifier,
      },
    );
    assert.equal(okRes.status, 200, `Positive token exchange failed: ${okRes.body}`);
    const okData = okRes.json<{ id_token: string; access_token: string; expires_in: number; refresh_token?: string }>();
    assert.equal(okData.refresh_token, undefined, "Positive control must NOT return refresh_token");
    assert.ok(okData.expires_in > 0 && okData.expires_in <= MAX_TOKEN_TTL_SECONDS);

    // Missing code_verifier
    const flowMissing = await issueFreshCode(target);
    const { response: missRes } = await target.primaryClient.exchangeAuthorizationCode(
      target.endpoints.token,
      {
        code: flowMissing.code!,
        codeVerifier: undefined,
      },
    );
    assertOAuthErrorResponse(missRes, { status: 400, error: "invalid_grant" });

    // Wrong code_verifier
    const flowWrong = await issueFreshCode(target);
    const { response: wrongRes } = await target.primaryClient.exchangeAuthorizationCode(
      target.endpoints.token,
      {
        code: flowWrong.code!,
        codeVerifier: randomBase64Url(32),
      },
    );
    assertOAuthErrorResponse(wrongRes, { status: 400, error: "invalid_grant" });
    for (const flow of [flowMissing, flowWrong]) {
      const retried = await target.primaryClient.exchangeAuthorizationCode(target.endpoints.token, {
        code: flow.code!, codeVerifier: flow.authRequest.pkce.codeVerifier,
      });
      assert.equal(retried.response.status, 200, "PKCE refusal must precede code consumption");
    }
  });

  it("N-T2: rejects wrong client_id and byte-different redirect_uri on code exchange", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    const flowForWrongClient = await issueFreshCode(target, target.primaryClient);
    const { response: wrongClientRes } = await target.secondaryClient.exchangeAuthorizationCode(
      target.endpoints.token,
      {
        code: flowForWrongClient.code!,
        codeVerifier: flowForWrongClient.authRequest.pkce.codeVerifier,
        redirectUri: target.primaryClient.redirectUri,
      },
    );
    assertOAuthErrorResponse(wrongClientRes, { status: [400, 401], error: ["invalid_grant", "invalid_client"] });

    const flowForWrongRedirect = await issueFreshCode(target, target.primaryClient);
    const { response: wrongRedirRes } = await target.primaryClient.exchangeAuthorizationCode(
      target.endpoints.token,
      {
        code: flowForWrongRedirect.code!,
        codeVerifier: flowForWrongRedirect.authRequest.pkce.codeVerifier,
        redirectUri: `${target.primaryClient.redirectUri}/`,
      },
    );
    assertOAuthErrorResponse(wrongRedirRes, { status: 400, error: "invalid_grant" });
  });

  it("N-T3: rejects expired authorization code (TTL <= 60s) via controlled clock", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    const flow = await issueFreshCode(target);
    await target.control.advanceClockSeconds(MAX_CODE_TTL_SECONDS + 5);

    const { response } = await target.primaryClient.exchangeAuthorizationCode(
      target.endpoints.token,
      {
        code: flow.code!,
        codeVerifier: flow.authRequest.pkce.codeVerifier,
      },
    );
    assertOAuthErrorResponse(response, { status: 400, error: "invalid_grant" });
  });

  it("N-T4: sequential and simultaneous code replay wins at most once and revokes grant + completion authority", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    // 1. Sequential replay: first exchange succeeds, second fails AND revokes the issued opaque completion token!
    const seqFlow = await issueFreshCode(target);
    const first = await target.primaryClient.exchangeAuthorizationCode(target.endpoints.token, {
      code: seqFlow.code!,
      codeVerifier: seqFlow.authRequest.pkce.codeVerifier,
    });
    assert.equal(first.response.status, 200);
    const firstJson = first.response.json<{ id_token: string; access_token: string }>();
    const jwks = await fetchOpJwks(target);
    const decoded = assertFrozenIdTokenProfile(firstJson.id_token, {
      issuer: target.endpoints.issuer,
      clientId: target.primaryClient.clientId,
      nonce: seqFlow.authRequest.nonce,
      jwks,
      nowSec: Math.floor(target.control.nowMs() / 1000),
    });

    // Replay the exact same authorization code
    const replay = await target.primaryClient.exchangeAuthorizationCode(target.endpoints.token, {
      code: seqFlow.code!,
      codeVerifier: seqFlow.authRequest.pkce.codeVerifier,
    });
    assertOAuthErrorResponse(replay.response, { status: 400, error: "invalid_grant" });

    // Because code replay occurred, the previously issued completion authority MUST be revoked!
    if (decoded.payload.atum_link_attempt) {
      const claim = await target.control.seedPendingClaim({
        clientId: target.primaryClient.clientId,
        browserAttempt: decoded.payload.atum_link_attempt as string,
      });
      const lc = await target.primaryClient.callLinkComplete(target.endpoints.linkComplete, {
        bearerToken: firstJson.access_token,
        claimId: claim.claimId,
        claimToken: claim.claimToken,
      });
      assert.ok(
        lc.response.status === 401 || lc.response.status === 403,
        `Grant/completion authority must be revoked after code replay, got ${lc.response.status}`,
      );
    }

    // 2. Simultaneous concurrent code replay (race across 5 parallel requests) -> EXACTLY ONE wins!
    const raceFlow = await issueFreshCode(target);
    const attempts = await Promise.all(
      Array.from({ length: 5 }, () =>
        target.primaryClient.exchangeAuthorizationCode(target.endpoints.token, {
          code: raceFlow.code!,
          codeVerifier: raceFlow.authRequest.pkce.codeVerifier,
        }),
      ),
    );
    const winners = attempts.filter((a) => a.response.status === 200);
    const losers = attempts.filter((a) => a.response.status !== 200);
    assert.equal(winners.length, 1, `Expected exactly 1 race winner, got ${winners.length}`);
    assert.equal(losers.length, 4);
    for (const l of losers) {
      assertOAuthErrorResponse(l.response, { status: 400, error: "invalid_grant" });
    }
  });

  it("N-T5: rejects unsupported client auth methods (none, client_secret_basic/post) and unsupported grant types", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    const flow = await issueFreshCode(target);

    // No client authentication
    const noAuth = await target.primaryClient.exchangeAuthorizationCode(target.endpoints.token, {
      code: flow.code!,
      codeVerifier: flow.authRequest.pkce.codeVerifier,
      omitClientAssertion: true,
      extraFormParams: { client_id: target.primaryClient.clientId },
    });
    assertOAuthErrorResponse(noAuth.response, { status: [400, 401], error: "invalid_client" });

    // Basic secret auth
    const basicAuth = await target.primaryClient.exchangeAuthorizationCode(target.endpoints.token, {
      code: flow.code!,
      codeVerifier: flow.authRequest.pkce.codeVerifier,
      omitClientAssertion: true,
      headers: {
        authorization: `Basic ${Buffer.from(`${target.primaryClient.clientId}:fake_secret`).toString("base64")}`,
      },
    });
    assertOAuthErrorResponse(basicAuth.response, { status: [400, 401], error: "invalid_client" });

    const secretPost = await target.primaryClient.exchangeAuthorizationCode(target.endpoints.token, {
      code: flow.code!, codeVerifier: flow.authRequest.pkce.codeVerifier, omitClientAssertion: true,
      extraFormParams: { client_secret: "synthetic" },
    });
    assertOAuthErrorResponse(secretPost.response, { status: 401, error: "invalid_client" });
    const wrongType = await target.primaryClient.exchangeAuthorizationCode(target.endpoints.token, {
      code: flow.code!, codeVerifier: flow.authRequest.pkce.codeVerifier,
      clientAssertionTypeOverride: "urn:ietf:params:oauth:client-assertion-type:saml2-bearer",
    });
    assertOAuthErrorResponse(wrongType.response, { status: 400, error: "invalid_request" });
    // Unsupported grant types: refresh_token, client_credentials, device_code, token-exchange
    for (const grantType of [
      "refresh_token",
      "client_credentials",
      "urn:ietf:params:oauth:grant-type:device_code",
      "urn:ietf:params:oauth:grant-type:token-exchange",
      "password",
    ]) {
      const before = target.control.snapshotState ? await target.control.snapshotState() : null;
      const built = target.primaryClient.buildTokenClientAssertion(target.endpoints.token);
      const res = await rawHttpRequest(target.endpoints.token, {
        method: "POST",
        headers: { "content-type": "application/x-www-form-urlencoded" },
        body: new URLSearchParams({
          client_id: target.primaryClient.clientId,
          grant_type: grantType,
          client_assertion_type: "urn:ietf:params:oauth:client-assertion-type:jwt-bearer",
          client_assertion: built.assertion,
          refresh_token: "fake_rt",
        }).toString(),
      });
      assertOAuthErrorResponse(res, {
        status: 400,
        error: "unsupported_grant_type",
      });
      await assertNoStateMutation(target.control, before, `N-T5:${grantType}`);
    }
  });

  it("N-T6: enforces client assertion aud/iss/sub/key/alg/exp and jti replay across restart/secondary process", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    const rogueEs256 = generateEs256KeyPair("rogue-k1");
    const rsaKey = generateRs256KeyPair("rogue-rsa-k1");
    const nowSec = Math.floor(target.control.nowMs() / 1000);

    const badAssertions: Array<{ label: string; assertion: string }> = [
      {
        label: "wrong aud (link/complete URL instead of /token)",
        assertion: target.primaryClient.buildTokenClientAssertion(target.endpoints.linkComplete).assertion,
      },
      {
        label: "wrong aud (issuer instead of token endpoint)",
        assertion: target.primaryClient.buildTokenClientAssertion(target.endpoints.issuer).assertion,
      },
      {
        label: "wrong iss",
        assertion: target.primaryClient.buildTokenClientAssertion(target.endpoints.token, {
          iss: target.secondaryClient.clientId,
        }).assertion,
      },
      {
        label: "wrong sub",
        assertion: target.primaryClient.buildTokenClientAssertion(target.endpoints.token, {
          sub: target.secondaryClient.clientId,
        }).assertion,
      },
      {
        label: "rogue unregistered ES256 key",
        assertion: target.primaryClient.buildTokenClientAssertion(target.endpoints.token, {
          keyPair: rogueEs256,
        }).assertion,
      },
      {
        label: "unsigned alg=none",
        assertion: target.primaryClient.buildTokenClientAssertion(target.endpoints.token, {
          unsigned: true,
        }).assertion,
      },
      {
        label: "disallowed RS256 alg",
        assertion: signJwtRs256(
          {
            iss: target.primaryClient.clientId,
            sub: target.primaryClient.clientId,
            aud: target.endpoints.token,
            iat: nowSec,
            exp: nowSec + 60,
            jti: `rsa-${randomBase64Url(12)}`,
          },
          rsaKey.privateKey,
          rsaKey.kid,
        ),
      },
      {
        label: "expired assertion",
        assertion: target.primaryClient.buildTokenClientAssertion(target.endpoints.token, {
          iat: nowSec - 180,
          exp: nowSec - 120,
        }).assertion,
      },
      {
        label: "excessive exp (> 60s lifetime)",
        assertion: target.primaryClient.buildTokenClientAssertion(target.endpoints.token, {
          iat: nowSec,
          exp: nowSec + 600,
        }).assertion,
      },
    ];

    for (const tc of badAssertions) {
      const flow = await issueFreshCode(target);
      const { response } = await target.primaryClient.exchangeAuthorizationCode(
        target.endpoints.token,
        {
          code: flow.code!,
          codeVerifier: flow.authRequest.pkce.codeVerifier,
          clientAssertionOverride: tc.assertion,
        },
      );
      assertOAuthErrorResponse(response, {
        status: [400, 401],
        error: ["invalid_client", "invalid_request"],
      });
    }

    // JTI replay test — including across secondary process or primary restart sharing storage!
    const fixedJti = `replayed-jti-${randomBase64Url(16)}`;
    const flow1 = await issueFreshCode(target);
    const first = await target.primaryClient.exchangeAuthorizationCode(target.endpoints.token, {
      code: flow1.code!,
      codeVerifier: flow1.authRequest.pkce.codeVerifier,
      assertionOverrides: { jti: fixedJti },
    });
    assert.equal(first.response.status, 200, "First use of unique jti must succeed");

    // Same-process replay
    const flow2 = await issueFreshCode(target);
    const replaySame = await target.primaryClient.exchangeAuthorizationCode(target.endpoints.token, {
      code: flow2.code!,
      codeVerifier: flow2.authRequest.pkce.codeVerifier,
      assertionOverrides: { jti: fixedJti },
    });
    assertOAuthErrorResponse(replaySame.response, {
      status: [400, 401],
      error: ["invalid_client", "invalid_request"],
    });

    // Cross-process / post-restart replay (shared durable replay protection)
    const secondaryOrigin = target.control.getSecondaryOrigin
      ? await target.control.getSecondaryOrigin()
      : null;
    if (secondaryOrigin) {
      const flow3 = await issueFreshCode(target);
      const secondaryTokenUrl = new URL(
        new URL(target.endpoints.token).pathname,
        secondaryOrigin,
      ).toString();
      const replayCross = await target.primaryClient.exchangeAuthorizationCode(secondaryTokenUrl, {
        code: flow3.code!,
        codeVerifier: flow3.authRequest.pkce.codeVerifier,
        assertionOverrides: { jti: fixedJti, aud: target.endpoints.token },
      });
      assertOAuthErrorResponse(replayCross.response, {
        status: [400, 401],
        error: ["invalid_client", "invalid_request"],
      });
    } else if (target.control.restartPrimary) {
      await target.control.restartPrimary();
      const flow3 = await issueFreshCode(target);
      const replayAfterRestart = await target.primaryClient.exchangeAuthorizationCode(
        target.endpoints.token,
        {
          code: flow3.code!,
          codeVerifier: flow3.authRequest.pkce.codeVerifier,
          assertionOverrides: { jti: fixedJti },
        },
      );
      assertOAuthErrorResponse(replayAfterRestart.response, {
        status: [400, 401],
        error: ["invalid_client", "invalid_request"],
      });
    }
  });

  it("N-T7: enforces zero refresh_token issuance, opaque access token (non-JWT), and TTL <= 300s", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    const flow = await issueFreshCode(target);
    const { response } = await target.primaryClient.exchangeAuthorizationCode(
      target.endpoints.token,
      {
        code: flow.code!,
        codeVerifier: flow.authRequest.pkce.codeVerifier,
      },
    );
    assert.equal(response.status, 200);
    assert.match(response.header("cache-control")?.toLowerCase() ?? "", /no-store/);
    const data = response.json<{
      access_token: string;
      token_type: string;
      expires_in: number;
      id_token: string;
      refresh_token?: unknown;
      scope?: string;
    }>();

    assert.equal(data.refresh_token, undefined, "OP must NEVER issue refresh_token");
    assert.equal(data.token_type.toLowerCase(), "bearer");
    assert.ok(
      typeof data.expires_in === "number" &&
        data.expires_in > 0 &&
        data.expires_in <= MAX_TOKEN_TTL_SECONDS,
      `Access token TTL must be <= ${MAX_TOKEN_TTL_SECONDS}s, got ${String(data.expires_in)}`,
    );
    assert.equal(
      data.access_token.split(".").length === 3,
      false,
      "Protocol access token must be opaque, not a JWT",
    );
    if (data.scope !== undefined) {
      assert.equal(data.scope.trim(), "openid");
    }

    const jwks = await fetchOpJwks(target);
    assertFrozenIdTokenProfile(data.id_token, {
      issuer: target.endpoints.issuer,
      clientId: target.primaryClient.clientId,
      nonce: flow.authRequest.nonce,
      jwks,
      nowSec: Math.floor(target.control.nowMs() / 1000),
    });

    // Ensure no upstream secret or MAS access token leaked into token response
    assertNoSecretLeakage(
      response.body,
      [
        target.fakeMas.getClient().clientSecret,
        ...target.fakeMas.getMetrics().issuedAccessTokens,
      ],
      "token response",
    );
  });
});
