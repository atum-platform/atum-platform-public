import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { randomBase64Url } from "../helpers/crypto.ts";
import {
  assertNoSecretLeakage,
  assertNoStateMutation,
  assertRedirectErrorResponse,
  driveAuthorizationFlow,
  resolveOpTarget,
  type OpTarget,
} from "../helpers/op-target.ts";
import { rawHttpRequest, TestCookieJar } from "../helpers/synthetic-rp.ts";

/**
 * Helper that runs and asserts a valid positive authorization control before a negative test
 * (Master Plan §3: "Negative tests assert a valid positive control first").
 */
async function assertPositiveAuthorizationControl(target: OpTarget): Promise<void> {
  target.fakeMas.clearFaults();
  target.fakeMas.resetMetrics();
  const res = await driveAuthorizationFlow({
    target,
    client: target.primaryClient,
    masSub: target.cohortAllowedMasSub,
    consentDecision: "approve",
  });
  assert.ok(res.code, "Positive control failed: expected authorization code");
  assert.equal(res.state, res.authRequest.state, "Positive control state mismatch");
  assert.equal(res.iss, target.endpoints.issuer, "Positive control RFC 9207 iss mismatch");
  target.fakeMas.assertStrictMasCompliance({ minExchanges: 1 });
}

describe("Atum ID Conformance — Authorization Request Validation (N-A1..N-A8)", () => {
  it("N-A1: rejects missing code_challenge, plain PKCE, and invalid code_challenge format", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    await assertPositiveAuthorizationControl(target);

    const cases: Array<{ label: string; overrides: Record<string, string | null> }> = [
      {
        label: "missing code_challenge and method",
        overrides: { code_challenge: null, code_challenge_method: null },
      },
      {
        label: "missing code_challenge_method",
        overrides: { code_challenge_method: null },
      },
      {
        label: "plain code_challenge_method",
        overrides: {
          code_challenge: randomBase64Url(32),
          code_challenge_method: "plain",
        },
      },
      {
        label: "malformed code_challenge (too short / illegal chars)",
        overrides: {
          code_challenge: "not+valid/base64url==!",
          code_challenge_method: "S256",
        },
      },
    ];

    for (const tc of cases) {
      target.fakeMas.resetMetrics();
      const before = target.control.snapshotState ? await target.control.snapshotState() : null;
      const req = target.primaryClient.createAuthRequest(
        target.endpoints.authorize,
        tc.overrides,
      );
      const res = await rawHttpRequest(req.authorizeUrl);
      assertRedirectErrorResponse(res, {
        registeredRedirectUri: target.primaryClient.redirectUri,
        expectedIssuer: target.endpoints.issuer,
        error: "invalid_request",
        expectedState: req.state,
      });
      assert.equal(
        target.fakeMas.getMetrics().authorizeCalls.length,
        0,
        `N-A1 (${tc.label}): OP must reject before contacting MAS`,
      );
      await assertNoStateMutation(target.control, before, `N-A1:${tc.label}`);
    }
  });

  it("N-A2: rejects implicit and hybrid response_types (token, id_token, code id_token, code token)", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    await assertPositiveAuthorizationControl(target);

    for (const badResponseType of [
      "token",
      "id_token",
      "id_token token",
      "code id_token",
      "code token",
      "code id_token token",
    ]) {
      target.fakeMas.resetMetrics();
      const before = target.control.snapshotState ? await target.control.snapshotState() : null;
      const req = target.primaryClient.createAuthRequest(target.endpoints.authorize, {
        response_type: badResponseType,
      });
      const res = await rawHttpRequest(req.authorizeUrl);
      assert.equal(res.status, 400);
      assert.equal(res.header("atum-id-error"), "unsupported_response_type");
      assert.equal(res.header("location"), undefined);
      assert.deepEqual(res.setCookies, []);
      const loc = res.header("location") ?? "";
      assert.equal(loc.includes("#"), false, "Must never emit fragment tokens");
      assert.equal(target.fakeMas.getMetrics().authorizeCalls.length, 0);
      await assertNoStateMutation(target.control, before, `N-A2:${badResponseType}`);
    }
  });

  it("N-A3: rejects byte-different redirect_uri without redirecting to unverified origin", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    await assertPositiveAuthorizationControl(target);

    const base = target.primaryClient.redirectUri;
    const badRedirects = [
      `${base}/`,
      `${base}?extra=1`,
      `${base}#frag`,
      `${base}/../callback`,
      base.replace("/callback", "/%63allback"),
      "https://evil.example/callback",
      "http://127.0.0.1:9999/callback",
      "javascript:alert(1)",
    ];

    for (const badUri of badRedirects) {
      target.fakeMas.resetMetrics();
      const before = target.control.snapshotState ? await target.control.snapshotState() : null;
      const req = target.primaryClient.createAuthRequest(target.endpoints.authorize, {
        redirect_uri: badUri,
      });
      const res = await rawHttpRequest(req.authorizeUrl);
      // RFC 6749 §4.1.2.1: MUST NOT redirect to an unverified redirect_uri!
      assert.ok(
        res.status >= 400 && res.status < 500,
        `N-A3 (${badUri}): expected direct 4xx refusal without redirect, got ${res.status}`,
      );
      assert.equal(
        res.header("location"),
        undefined,
        `N-A3 (${badUri}): MUST NOT issue Location redirect to unverified URI`,
      );
      assert.equal(target.fakeMas.getMetrics().authorizeCalls.length, 0);
      await assertNoStateMutation(target.control, before, `N-A3:${badUri}`);
    }
  });

  it("N-A4: rejects extra scopes (email, profile, offline_access, phone) and empty scope", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    await assertPositiveAuthorizationControl(target);

    for (const badScope of [
      "openid email",
      "openid profile",
      "openid offline_access",
      "openid phone",
      "email",
      "",
    ]) {
      target.fakeMas.resetMetrics();
      const before = target.control.snapshotState ? await target.control.snapshotState() : null;
      const req = target.primaryClient.createAuthRequest(target.endpoints.authorize, {
        scope: badScope,
      });
      const res = await rawHttpRequest(req.authorizeUrl);
      assertRedirectErrorResponse(res, {
        registeredRedirectUri: target.primaryClient.redirectUri,
        expectedIssuer: target.endpoints.issuer,
        error: ["invalid_scope", "invalid_request"],
        expectedState: req.state,
      });
      assert.equal(target.fakeMas.getMetrics().authorizeCalls.length, 0);
      await assertNoStateMutation(target.control, before, `N-A4:${badScope}`);
    }
  });

  it("N-A5: rejects prompt=none, silent SSO bypass, and duplicate query parameters", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    await assertPositiveAuthorizationControl(target);

    for (const badPrompt of ["none", "consent", "select_account", "login none"]) {
      target.fakeMas.resetMetrics();
      const before = target.control.snapshotState ? await target.control.snapshotState() : null;
      const req = target.primaryClient.createAuthRequest(target.endpoints.authorize, {
        prompt: badPrompt,
      });
      const res = await rawHttpRequest(req.authorizeUrl);
      assertRedirectErrorResponse(res, {
        registeredRedirectUri: target.primaryClient.redirectUri,
        expectedIssuer: target.endpoints.issuer,
        error: ["invalid_request", "login_required", "interaction_required"],
        expectedState: req.state,
      });
      assert.equal(target.fakeMas.getMetrics().authorizeCalls.length, 0);
      await assertNoStateMutation(target.control, before, `N-A5:${badPrompt}`);
    }

    // Duplicate query parameters (Master Plan §2.2.3)
    const dupReq = target.primaryClient.createAuthRequest(target.endpoints.authorize);
    const dupUrl = `${dupReq.authorizeUrl}&scope=openid`;
    const dupRes = await rawHttpRequest(dupUrl);
    assert.ok(
      dupRes.status >= 400 || dupRes.header("location")?.includes("error=invalid_request"),
      `Expected duplicate query parameter rejection, got ${dupRes.status}`,
    );
  });

  it("N-A6: rejects JAR request object, request_uri, and resource overrides", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    await assertPositiveAuthorizationControl(target);

    const vectors: Array<{ label: string; overrides: Record<string, string>; expectedErrors: string[] }> = [
      {
        label: "request object",
        overrides: { request: "eyJhbGciOiJub25lIn0.eyJzY29wZSI6Im9wZW5pZCJ9." },
        expectedErrors: ["request_not_supported", "invalid_request"],
      },
      {
        label: "request_uri",
        overrides: { request_uri: "https://attacker.example/req.jwt" },
        expectedErrors: ["request_uri_not_supported", "invalid_request"],
      },
      {
        label: "resource indicator override",
        overrides: { resource: "https://api.atumplatform.com/admin" },
        expectedErrors: ["invalid_target", "invalid_request"],
      },
    ];

    for (const v of vectors) {
      target.fakeMas.resetMetrics();
      const before = target.control.snapshotState ? await target.control.snapshotState() : null;
      const req = target.primaryClient.createAuthRequest(target.endpoints.authorize, v.overrides);
      const res = await rawHttpRequest(req.authorizeUrl);
      assertRedirectErrorResponse(res, {
        registeredRedirectUri: target.primaryClient.redirectUri,
        expectedIssuer: target.endpoints.issuer,
        error: v.expectedErrors,
        expectedState: req.state,
      });
      assert.equal(target.fakeMas.getMetrics().authorizeCalls.length, 0);
      await assertNoStateMutation(target.control, before, `N-A6:${v.label}`);
    }
  });

  it("N-A7: rejects claims parameter and missing nonce/state", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    await assertPositiveAuthorizationControl(target);

    const vectors: Array<{ label: string; overrides: Record<string, string | null> }> = [
      {
        label: "claims param requesting email",
        overrides: {
          claims: JSON.stringify({ id_token: { email: { essential: true } } }),
        },
      },
      {
        label: "missing nonce",
        overrides: { nonce: null },
      },
      {
        label: "empty nonce",
        overrides: { nonce: "" },
      },
      {
        label: "missing state",
        overrides: { state: null },
      },
    ];

    for (const v of vectors) {
      target.fakeMas.resetMetrics();
      const before = target.control.snapshotState ? await target.control.snapshotState() : null;
      const req = target.primaryClient.createAuthRequest(target.endpoints.authorize, v.overrides);
      const res = await rawHttpRequest(req.authorizeUrl);
      assertRedirectErrorResponse(res, {
        registeredRedirectUri: target.primaryClient.redirectUri,
        expectedIssuer: target.endpoints.issuer,
        error: "invalid_request",
      });
      assert.equal(target.fakeMas.getMetrics().authorizeCalls.length, 0);
      await assertNoStateMutation(target.control, before, `N-A7:${v.label}`);
    }
  });

  it("N-A8: refuses unknown, dark, and disabled clients before MAS; denies non-cohort users after MAS; enforces D8 re-entry and decline access_denied", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    await assertPositiveAuthorizationControl(target);

    // 1. Unknown, dark, and disabled clients MUST stop before MAS with zero redirects to unverified URI
    const blockedClients = [
      {
        label: "unknown client",
        url: target.primaryClient.createAuthRequest(target.endpoints.authorize, {
          client_id: "unknown_rogue_client_id",
        }).authorizeUrl,
      },
      {
        label: "dark client",
        url: target.darkClient.createAuthRequest(target.endpoints.authorize).authorizeUrl,
      },
      {
        label: "disabled client",
        url: target.disabledClient.createAuthRequest(target.endpoints.authorize).authorizeUrl,
      },
    ];

    for (const bc of blockedClients) {
      target.fakeMas.resetMetrics();
      const before = target.control.snapshotState ? await target.control.snapshotState() : null;
      const res = await rawHttpRequest(bc.url);
      assert.ok(
        res.status >= 400 && res.status < 500,
        `N-A8 (${bc.label}): expected 4xx refusal before MAS, got ${res.status}`,
      );
      assert.equal(
        target.fakeMas.getMetrics().authorizeCalls.length,
        0,
        `N-A8 (${bc.label}): must NOT redirect to MAS`,
      );
      await assertNoStateMutation(target.control, before, `N-A8:${bc.label}`);
    }

    // 2. Non-cohort user against cohort-gated client receives NO grant / NO code
    target.fakeMas.resetMetrics();
    const beforeCohort = target.control.snapshotState ? await target.control.snapshotState() : null;
    const cohortDenied = await driveAuthorizationFlow({
      target,
      client: target.cohortClient,
      masSub: target.cohortDeniedMasSub,
      consentDecision: "approve",
    });
    assert.equal(cohortDenied.code, undefined, "Non-cohort user must NOT receive authorization code");
    if (cohortDenied.callbackUrl) {
      assert.equal(cohortDenied.error, "access_denied");
      assert.equal(cohortDenied.iss, target.endpoints.issuer);
    } else {
      assert.ok(
        (cohortDenied.consentPageResponse?.status ?? 0) >= 400 ||
          (cohortDenied.upstreamCallbackResponse?.status ?? 0) >= 400,
      );
    }
    assertNoSecretLeakage(
      cohortDenied.consentPageResponse?.body ?? "",
      [target.cohortDeniedMasSub],
      "cohort refusal page",
    );
    await assertNoStateMutation(target.control, beforeCohort, "N-A8:non-cohort-user");

    // 3. Declining consent yields access_denied with zero grant creation (Master Plan §2.2.6)
    target.fakeMas.resetMetrics();
    const declineFlow = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      masSub: target.cohortAllowedMasSub,
      consentDecision: "decline",
    });
    assert.equal(declineFlow.code, undefined, "Declined consent must NEVER emit code");
    assert.equal(declineFlow.error, "access_denied");
    assert.equal(declineFlow.iss, target.endpoints.issuer);

    // 4. D8: Even with retained OP cookie from a completed login, second authorization MUST re-enter MAS
    const jar = new TestCookieJar();
    const first = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      cookieJar: jar,
      masSub: target.cohortAllowedMasSub,
      consentDecision: "approve",
    });
    assert.ok(first.code, "First D8 login must succeed");

    target.fakeMas.resetMetrics();
    const second = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      cookieJar: jar,
      masSub: target.cohortAllowedMasSub,
      consentDecision: "approve",
    });
    assert.ok(second.code, "Second D8 login must succeed");
    assert.ok(
      target.fakeMas.getMetrics().authorizeCalls.length >= 1,
      "D8 violated: retained OP cookie bypassed MAS re-entry!",
    );
  });
});
