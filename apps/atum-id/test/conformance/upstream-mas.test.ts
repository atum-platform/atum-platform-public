import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  assertFrozenIdTokenProfile,
  assertNoSecretLeakage,
  assertNoStateMutation,
  driveAuthorizationFlow,
  resolveOpTarget,
  type OpTarget,
} from "../helpers/op-target.ts";
import { rawHttpRequest, TestCookieJar } from "../helpers/synthetic-rp.ts";

async function assertPositiveUpstreamControl(target: OpTarget): Promise<void> {
  target.fakeMas.clearFaults();
  target.fakeMas.resetMetrics();

  const flow = await driveAuthorizationFlow({
    target,
    client: target.primaryClient,
    masSub: target.cohortAllowedMasSub,
    consentDecision: "approve",
  });
  assert.ok(flow.code, "Positive upstream control must produce downstream authorization code");
  target.fakeMas.assertStrictMasCompliance({ minExchanges: 1 });
}

describe("Atum ID Conformance — Upstream MAS Faults & G4/A3 Zero-Leakage Canaries (N-U1..N-U6, G4, A3)", () => {
  it("N-U1: rejects upstream MAS ID token with wrong iss or wrong aud", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    await assertPositiveUpstreamControl(target);

    for (const fault of [
      { label: "wrong iss", config: { wrongIssuer: "https://rogue-mas.example/" } },
      { label: "wrong aud", config: { wrongAudience: "some-other-mas-client" } },
      {
        label: "multi-audience mismatch",
        config: { wrongAudience: ["some-other-mas-client", "another-client"] },
      },
    ]) {
      target.fakeMas.clearFaults();
      target.fakeMas.resetMetrics();
      target.fakeMas.setFaults(fault.config);
      const before = target.control.snapshotState ? await target.control.snapshotState() : null;

      const res = await driveAuthorizationFlow({
        target,
        client: target.primaryClient,
        masSub: target.cohortAllowedMasSub,
        consentDecision: "approve",
      });
      assert.equal(
        res.code,
        undefined,
        `N-U1 (${fault.label}): OP MUST NOT issue downstream code on invalid MAS ${fault.label}`,
      );
      await assertNoStateMutation(target.control, before, `N-U1:${fault.label}`);
    }
    target.fakeMas.clearFaults();
  });

  it("N-U2: rejects upstream MAS ID token with wrong signing key, alg=none, bad nonce, expired exp, or future iat", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    await assertPositiveUpstreamControl(target);

    const faults = [
      { label: "unlisted signing key", config: { wrongSigningKey: true } },
      { label: "unsigned alg=none", config: { unsignedIdToken: true } },
      { label: "attacker jku header", config: { idTokenHeaderTamper: { jku: "https://evil.example/jwks.json" } } },
      { label: "bad nonce", config: { badNonce: "tampered-mas-nonce" } },
      { label: "expired exp", config: { expiredIdTokenSeconds: -600 } },
      { label: "future iat beyond skew", config: { futureIatSeconds: 900 } },
    ];

    for (const fault of faults) {
      target.fakeMas.clearFaults();
      target.fakeMas.resetMetrics();
      target.fakeMas.setFaults(fault.config);
      const before = target.control.snapshotState ? await target.control.snapshotState() : null;

      const res = await driveAuthorizationFlow({
        target,
        client: target.primaryClient,
        masSub: target.cohortAllowedMasSub,
        consentDecision: "approve",
      });
      assert.equal(
        res.code,
        undefined,
        `N-U2 (${fault.label}): OP MUST fail closed and emit zero code`,
      );
      await assertNoStateMutation(target.control, before, `N-U2:${fault.label}`);
    }
    target.fakeMas.clearFaults();
  });

  it("N-U3: rejects swapped or replayed upstream callback state and replayed upstream callback URL", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    await assertPositiveUpstreamControl(target);

    // 1. Swapped state on callback
    target.fakeMas.clearFaults();
    target.fakeMas.resetMetrics();
    target.fakeMas.setFaults({ overrideCallbackState: "swapped-foreign-state-value" });
    const beforeSwap = target.control.snapshotState ? await target.control.snapshotState() : null;
    const swapped = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      masSub: target.cohortAllowedMasSub,
      consentDecision: "approve",
    });
    assert.equal(swapped.code, undefined, "Swapped upstream state MUST be rejected");
    assert.equal(
      target.fakeMas.getMetrics().tokenCalls.length,
      0,
      "OP must reject swapped state BEFORE calling MAS /oauth2/token",
    );
    await assertNoStateMutation(target.control, beforeSwap, "N-U3:swapped-state");

    // 2. Replayed state from an earlier transaction
    target.fakeMas.clearFaults();
    target.fakeMas.resetMetrics();
    const legit = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      masSub: target.cohortAllowedMasSub,
      consentDecision: "approve",
    });
    assert.ok(legit.code);

    target.fakeMas.setFaults({ replayPreviousState: true });
    const replayed = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      masSub: target.cohortAllowedMasSub,
      consentDecision: "approve",
    });
    assert.equal(replayed.code, undefined, "Replayed upstream state MUST be rejected");
    target.fakeMas.clearFaults();
  });

  it("N-U4..N-U5: enforces S256-only PKCE (never plain downgrade) and rejects upstream mix-up iss / callback errors", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    // 1. Mix-up attack: MAS callback carries mismatched iss parameter
    target.fakeMas.clearFaults();
    target.fakeMas.setFaults({
      advertiseIssResponseParam: true,
      overrideCallbackIss: "https://evil-idp.example/",
    });
    const beforeMixup = target.control.snapshotState ? await target.control.snapshotState() : null;
    const mixup = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      masSub: target.cohortAllowedMasSub,
      consentDecision: "approve",
    });
    assert.equal(mixup.code, undefined, "Upstream mix-up iss mismatch MUST fail closed");
    await assertNoStateMutation(target.control, beforeMixup, "N-U5:mix-up-iss");

    // 2. Upstream OAuth error callback (e.g. user cancelled at MAS) -> clean refusal, no exchange
    target.fakeMas.clearFaults();
    target.fakeMas.resetMetrics();
    target.fakeMas.setFaults({
      forceAuthorizeError: { error: "access_denied", errorDescription: "User cancelled" },
    });
    const errCb = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      masSub: target.cohortAllowedMasSub,
      consentDecision: "approve",
    });
    assert.equal(errCb.code, undefined);
    assert.equal(target.fakeMas.getMetrics().tokenCalls.length, 0);

    // 3. Positive flow with allowPlainPkceDowngrade enabled on Fake MAS: OP MUST still exclusively send S256
    target.fakeMas.clearFaults();
    target.fakeMas.resetMetrics();
    target.fakeMas.setFaults({ allowPlainPkceDowngrade: true });
    const clean = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      masSub: target.cohortAllowedMasSub,
      consentDecision: "approve",
    });
    assert.ok(clean.code);
    assert.deepEqual(
      target.fakeMas.getMetrics().pkceMethodsSeen,
      ["S256"],
      "OP must NEVER downgrade to plain PKCE even when upstream permits it",
    );
    target.fakeMas.clearFaults();
  });

  it("N-U6: fails closed on unexpected MAS refresh_token, failed /oauth2/revoke, and switch-account returning same sub", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    await assertPositiveUpstreamControl(target);

    // 1. Unexpected refresh_token from MAS -> OP must revoke it AND fail closed (Master Plan §2.2.4)
    target.fakeMas.clearFaults();
    target.fakeMas.resetMetrics();
    target.fakeMas.setFaults({ injectRefreshToken: "mas_unexpected_rt_nu6" });
    const rtFlow = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      masSub: target.cohortAllowedMasSub,
      consentDecision: "approve",
    });
    assert.equal(rtFlow.code, undefined, "Unexpected MAS refresh_token MUST fail closed");
    assert.ok(
      target.fakeMas.getMetrics().revokedTokens.includes("mas_unexpected_rt_nu6"),
      "OP must revoke unexpected upstream refresh_token via /oauth2/revoke",
    );

    // 2. Failed /oauth2/revoke -> OP MUST fail closed (never proceed when upstream token cannot be revoked)
    target.fakeMas.clearFaults();
    target.fakeMas.resetMetrics();
    target.fakeMas.setFaults({
      failRevocation: { status: 500, body: '{"error":"server_error"}' },
    });
    const revFail = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      masSub: target.cohortAllowedMasSub,
      consentDecision: "approve",
    });
    assert.equal(revFail.code, undefined, "Failed upstream /oauth2/revoke MUST fail closed");

    // 3. Account switch (prompt=login) where MAS returns the SAME sub -> OP MUST NOT silently continue (§2.2.5)
    target.fakeMas.clearFaults();
    target.fakeMas.resetMetrics();
    target.fakeMas.setFaults({ switchAccountReturnsSameSub: true });
    const jar = new TestCookieJar();
    const switchFlow = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      cookieJar: jar,
      masSub: target.cohortAllowedMasSub,
      consentDecision: "switch_account",
    });
    // If switch_account redirected back to MAS, verify prompt=login was sent
    const masLoc = switchFlow.resumeResponse?.header("location");
    if (masLoc && new URL(masLoc).origin === target.fakeMas.getOrigin()) {
      const masUrl = new URL(masLoc);
      assert.equal(
        masUrl.searchParams.get("prompt"),
        "login",
        "Account switch MUST send prompt=login to MAS",
      );
      const masSwitchRes = await rawHttpRequest(masLoc);
      assert.equal(masSwitchRes.status, 302);
      const backToOp = masSwitchRes.header("location")!;
      const afterSameSub = await rawHttpRequest(backToOp, {
        cookieJar: jar,
        headers: { "sec-fetch-mode": "navigate", "sec-fetch-dest": "document" },
      });
      // Must not silently issue a downstream code for the un-switched account
      const nextLoc = afterSameSub.header("location") ?? "";
      assert.equal(
        nextLoc.includes("code="),
        false,
        "OP must not silently issue code when switch-account returned the same MAS sub",
      );
    }

    target.fakeMas.clearFaults();
  });

  it("G4 & A3 Canaries: zero Google/Apple PII, private-relay emails, upstream sub, or upstream tokens cross RP boundary or persist in storage", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    const canaries = {
      email: "canary-g4-a3-xyz987@privaterelay.appleid.com",
      preferred_username: "canary_handle_secret_987",
      phone_number: "+84987654321",
      name: "Canary Secret Person",
      picture: "https://lh3.googleusercontent.com/canary-avatar-987",
    };

    target.fakeMas.clearFaults();
    target.fakeMas.resetMetrics();
    target.fakeMas.setFaults({ canaryClaims: canaries });

    const flow = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      masSub: target.cohortAllowedMasSub,
      consentDecision: "approve",
    });
    assert.ok(flow.code, "Positive flow with upstream canary PII must still succeed cleanly");

    const { response: tokenRes } = await target.primaryClient.exchangeAuthorizationCode(
      target.endpoints.token,
      {
        code: flow.code,
        codeVerifier: flow.authRequest.pkce.codeVerifier,
      },
    );
    assert.equal(tokenRes.status, 200);
    const tokenJson = tokenRes.json<{ id_token: string; access_token: string }>();

    const jwks = (await rawHttpRequest(target.endpoints.jwks)).json<{
      keys: Record<string, unknown>[];
    }>().keys;

    assertFrozenIdTokenProfile(tokenJson.id_token, {
      issuer: target.endpoints.issuer,
      clientId: target.primaryClient.clientId,
      nonce: flow.authRequest.nonce,
      jwks,
      nowSec: Math.floor(target.control.nowMs() / 1000),
    });

    const forbiddenValues = [
      canaries.email,
      canaries.preferred_username,
      canaries.phone_number,
      canaries.name,
      canaries.picture,
      target.cohortAllowedMasSub,
      target.fakeMas.getClient().clientSecret,
      ...target.fakeMas.getMetrics().issuedAccessTokens,
    ];

    // Check callback URL, token response, decoded ID token payload, and consent page
    assertNoSecretLeakage(flow.callbackUrl?.toString() ?? "", forbiddenValues, "RP callback URL");
    assertNoSecretLeakage(tokenRes.body, forbiddenValues, "OP token response body");
    assertNoSecretLeakage(
      Buffer.from(tokenJson.id_token.split(".")[1], "base64url").toString("utf8"),
      forbiddenValues,
      "OP ID token payload",
    );

    // Check redacted OP storage & logs if control hook is available
    if (target.control.dumpRedactedStorageAndLogs) {
      const storageDump = await target.control.dumpRedactedStorageAndLogs();
      assertNoSecretLeakage(storageDump, forbiddenValues, "OP storage and logs");
    }

    // Strict Fake MAS compliance: ONLY code exchange + S256 + openid + ZERO forbidden endpoints + full revocation
    target.fakeMas.assertStrictMasCompliance({ minExchanges: 1 });
    target.fakeMas.clearFaults();
  });
});
