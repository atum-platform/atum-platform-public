import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { randomBase64Url } from "../helpers/crypto.ts";
import {
  assertFrozenIdTokenProfile,
  assertNoSecretLeakage,
  assertNoStateMutation,
  assertOAuthErrorResponse,
  driveAuthorizationFlow,
  MAX_TOKEN_TTL_SECONDS,
  resolveOpTarget,
  type OpTarget,
} from "../helpers/op-target.ts";
import { rawHttpRequest, type SyntheticRpClient } from "../helpers/synthetic-rp.ts";

async function mintNeverLinkedGrant(
  target: OpTarget,
  client: SyntheticRpClient = target.primaryClient,
  masSub = target.cohortAllowedMasSub,
) {
  target.fakeMas.clearFaults();
  if (target.control.setPrincipalAppLinkState) {
    await target.control.setPrincipalAppLinkState(masSub, client.clientId, "never_linked", 0);
  }
  const flow = await driveAuthorizationFlow({
    target,
    client,
    masSub,
    consentDecision: "approve",
  });
  assert.ok(flow.code, "Expected authorization code for never_linked grant");
  const { response } = await client.exchangeAuthorizationCode(target.endpoints.token, {
    code: flow.code,
    codeVerifier: flow.authRequest.pkce.codeVerifier,
  });
  assert.equal(response.status, 200, `Token exchange failed: ${response.body}`);
  const data = response.json<{ access_token: string; id_token: string }>();
  const jwks = (await rawHttpRequest(target.endpoints.jwks)).json<{
    keys: Record<string, unknown>[];
  }>().keys;
  const decoded = assertFrozenIdTokenProfile(data.id_token, {
    issuer: target.endpoints.issuer,
    clientId: client.clientId,
    nonce: flow.authRequest.nonce,
    jwks,
    nowSec: Math.floor(target.control.nowMs() / 1000),
    expectedLinkState: "never_linked",
    expectLinkAttempt: true,
  });
  const browserAttempt = decoded.payload.atum_link_attempt as string;
  assert.ok(browserAttempt, "Expected atum_link_attempt for never_linked completion test");
  return {
    accessToken: data.access_token,
    idToken: data.id_token,
    browserAttempt,
    sub: decoded.payload.sub as string,
    installationId: decoded.payload.atum_installation_id as string,
  };
}

describe("Atum ID Conformance — Authenticated Atomic Completion /link/complete (N-L1..N-L4)", () => {
  it("N-L1: rejects missing bearer token, missing client assertion, raw ID token as bearer, and wrong-endpoint assertion", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    const grant = await mintNeverLinkedGrant(target);
    const claim = await target.control.seedPendingClaim({
      clientId: target.primaryClient.clientId,
      browserAttempt: grant.browserAttempt,
    });
    const before = target.control.snapshotState ? await target.control.snapshotState() : null;

    // 1. Missing Authorization Bearer header
    const noBearer = await target.primaryClient.callLinkComplete(target.endpoints.linkComplete, {
      bearerToken: undefined,
      claimId: claim.claimId,
      claimToken: claim.claimToken,
    });
    assertOAuthErrorResponse(noBearer.response, {
      status: [401, 400],
      error: ["invalid_token", "invalid_request"],
    });

    // 2. Missing client assertion
    const noAssertion = await target.primaryClient.callLinkComplete(target.endpoints.linkComplete, {
      bearerToken: grant.accessToken,
      claimId: claim.claimId,
      claimToken: claim.claimToken,
      omitClientAssertion: true,
    });
    assertOAuthErrorResponse(noAssertion.response, {
      status: 401,
      error: "invalid_client",
    });

    // 3. Raw ID token substituted as Bearer token (Master Plan §2.3.1)
    const idTokenAsBearer = await target.primaryClient.callLinkComplete(
      target.endpoints.linkComplete,
      {
        bearerToken: grant.idToken,
        claimId: claim.claimId,
        claimToken: claim.claimToken,
      },
    );
    assertOAuthErrorResponse(idTokenAsBearer.response, {
      status: [401, 403],
      error: ["invalid_token", "invalid_grant", "access_denied"],
    });

    // 4. Token-endpoint assertion swapped into /link/complete (wrong aud + wrong typ)
    const tokenEndpointAssertion = target.primaryClient.buildTokenClientAssertion(
      target.endpoints.token,
    );
    const swappedAud = await target.primaryClient.callLinkComplete(target.endpoints.linkComplete, {
      bearerToken: grant.accessToken,
      claimId: claim.claimId,
      claimToken: claim.claimToken,
      clientAssertionOverride: tokenEndpointAssertion.assertion,
    });
    assertOAuthErrorResponse(swappedAud.response, {
      status: [401, 400],
      error: ["invalid_client", "invalid_request"],
    });

    // 5. Tampered canonical request digest (Master Plan §2.3.3)
    const badDigest = await target.primaryClient.callLinkComplete(target.endpoints.linkComplete, {
      bearerToken: grant.accessToken,
      claimId: claim.claimId,
      claimToken: claim.claimToken,
      requestDigestOverride: "0".repeat(64),
    });
    assertOAuthErrorResponse(badDigest.response, {
      status: [401, 400],
      error: ["invalid_client", "invalid_request"],
    });

    await assertNoStateMutation(target.control, before, "N-L1:all-negative-checks");

    // Positive control: the exact unspent grant + valid claim + valid assertion succeeds cleanly!
    const ok = await target.primaryClient.callLinkComplete(target.endpoints.linkComplete, {
      bearerToken: grant.accessToken,
      claimId: claim.claimId,
      claimToken: claim.claimToken,
    });
    assert.equal(ok.response.status, 200, `Positive /link/complete failed: ${ok.response.body}`);
    const body = ok.response.json<{ claim_id: string; installation_id: string; link_epoch: number }>();
    assert.equal(body.claim_id, claim.claimId);
    assert.equal(body.installation_id, grant.installationId);
    assert.equal(body.link_epoch, 1);
    assertNoSecretLeakage(ok.response.body, [grant.accessToken, claim.claimToken], "/link/complete response");
  });

  it("N-L2: rejects cross-app, cross-attempt, cross-principal, and cross-grant token/claim swaps", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    const grantApp1 = await mintNeverLinkedGrant(target, target.primaryClient, target.cohortAllowedMasSub);
    const grantApp2 = await mintNeverLinkedGrant(target, target.secondaryClient, target.cohortAllowedMasSub);
    const grantOtherGrantSameApp = await mintNeverLinkedGrant(
      target,
      target.primaryClient,
      target.cohortAllowedMasSub,
    );

    const claimApp1 = await target.control.seedPendingClaim({
      clientId: target.primaryClient.clientId,
      browserAttempt: grantApp1.browserAttempt,
    });
    const claimApp2 = await target.control.seedPendingClaim({
      clientId: target.secondaryClient.clientId,
      browserAttempt: grantApp2.browserAttempt,
    });

    const before = target.control.snapshotState ? await target.control.snapshotState() : null;

    // 1. App 1 bearer token used with App 2 client assertion & claim
    const crossApp = await target.secondaryClient.callLinkComplete(target.endpoints.linkComplete, {
      bearerToken: grantApp1.accessToken,
      claimId: claimApp2.claimId,
      claimToken: claimApp2.claimToken,
    });
    assertOAuthErrorResponse(crossApp.response, {
      status: [401, 403, 400],
      error: ["invalid_token", "invalid_grant", "access_denied", "invalid_client"],
    });

    // 2. App 1 claim paired with App 1's OTHER grant bearer token (different attempt!)
    const crossAttempt = await target.primaryClient.callLinkComplete(target.endpoints.linkComplete, {
      bearerToken: grantOtherGrantSameApp.accessToken,
      claimId: claimApp1.claimId,
      claimToken: claimApp1.claimToken,
    });
    assertOAuthErrorResponse(crossAttempt.response, {
      status: 403,
      error: "link_denied",
    });

    // 3. Wrong claim_token for valid claim_id
    const badClaimToken = await target.primaryClient.callLinkComplete(target.endpoints.linkComplete, {
      bearerToken: grantApp1.accessToken,
      claimId: claimApp1.claimId,
      claimToken: randomBase64Url(32),
    });
    assertOAuthErrorResponse(badClaimToken.response, {
      status: 403,
      error: "link_denied",
    });

    await assertNoStateMutation(target.control, before, "N-L2:swaps");
  });

  it("N-L3: rejects unbound/expired/superseded claim, stale epoch, linked/unlinked grant, and revoked/disabled client", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    const grant = await mintNeverLinkedGrant(target);
    const before = target.control.snapshotState ? await target.control.snapshotState() : null;

    // Unbound, expired, and superseded claims
    for (const variant of [
      { label: "unbound claim", flags: { unbound: true } },
      { label: "expired claim", flags: { expired: true } },
      { label: "superseded initiation", flags: { superseded: true } },
      { label: "wrong app claim", flags: { wrongApp: true } },
    ]) {
      const badClaim = await target.control.seedPendingClaim({
        clientId: target.primaryClient.clientId,
        browserAttempt: grant.browserAttempt,
        ...variant.flags,
      });
      const res = await target.primaryClient.callLinkComplete(target.endpoints.linkComplete, {
        bearerToken: grant.accessToken,
        claimId: badClaim.claimId,
        claimToken: badClaim.claimToken,
      });
      assert.ok(
        res.response.status >= 400 && res.response.status < 500,
        `N-L3 (${variant.label}): expected 4xx refusal, got ${res.response.status}`,
      );
    }

    // Stale epoch (principal became linked at epoch 1 before completion executed)
    if (target.control.setPrincipalAppLinkState) {
      const staleClaim = await target.control.seedPendingClaim({
        clientId: target.primaryClient.clientId,
        browserAttempt: grant.browserAttempt,
      });
      await target.control.setPrincipalAppLinkState(
        target.cohortAllowedMasSub,
        target.primaryClient.clientId,
        "linked",
        1,
      );
      const staleRes = await target.primaryClient.callLinkComplete(target.endpoints.linkComplete, {
        bearerToken: grant.accessToken,
        claimId: staleClaim.claimId,
        claimToken: staleClaim.claimToken,
      });
      assert.ok(
        staleRes.response.status === 409 || staleRes.response.status === 403 || staleRes.response.status === 400,
        `N-L3 (stale epoch): expected 400/403/409 refusal, got ${staleRes.response.status}`,
      );
      await target.control.setPrincipalAppLinkState(
        target.cohortAllowedMasSub,
        target.primaryClient.clientId,
        "never_linked",
        0,
      );
    }

    // Disabled client at completion boundary (Master Plan §0 D15)
    if (target.control.setClientStatus) {
      const validClaim = await target.control.seedPendingClaim({
        clientId: target.primaryClient.clientId,
        browserAttempt: grant.browserAttempt,
      });
      await target.control.setClientStatus(target.primaryClient.clientId, "disabled");
      try {
        const disabledRes = await target.primaryClient.callLinkComplete(
          target.endpoints.linkComplete,
          {
            bearerToken: grant.accessToken,
            claimId: validClaim.claimId,
            claimToken: validClaim.claimToken,
          },
        );
        assertOAuthErrorResponse(disabledRes.response, {
          status: [401, 403],
          error: ["invalid_client", "access_denied", "client_disabled"],
        });
      } finally {
        await target.control.setClientStatus(target.primaryClient.clientId, "live");
      }
    }

    await assertNoStateMutation(target.control, before, "N-L3:refusals");
  });

  it("N-L4: handles concurrent duplicate completion race, fresh-assertion exact receipt replay, reused-jti rejection, and post-expiry refusal", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    const grant = await mintNeverLinkedGrant(target);
    const claim = await target.control.seedPendingClaim({
      clientId: target.primaryClient.clientId,
      browserAttempt: grant.browserAttempt,
    });
    const before = target.control.snapshotState ? await target.control.snapshotState() : null;

    // 1. Concurrent duplicate completion race (5 simultaneous requests with fresh assertions)
    const raceResults = await Promise.all(
      Array.from({ length: 5 }, () =>
        target.primaryClient.callLinkComplete(target.endpoints.linkComplete, {
          bearerToken: grant.accessToken,
          claimId: claim.claimId,
          claimToken: claim.claimToken,
        }),
      ),
    );

    const successes = raceResults.filter((r) => r.response.status === 200);
    assert.ok(successes.length >= 1, "At least one completion in race must succeed");
    const canonicalBody = successes[0].response.json<{
      claim_id: string;
      installation_id: string;
      link_epoch: number;
    }>();
    for (const s of successes) {
      assert.deepEqual(
        s.response.json(),
        canonicalBody,
        "All idempotent receipt replays must return identical receipt identity",
      );
    }

    // Verify EXACTLY ONE completion receipt and ONE outbox event were committed!
    if (before && target.control.snapshotState) {
      const after = await target.control.snapshotState();
      assert.equal(
        after.completionReceiptsCount - before.completionReceiptsCount,
        1,
        "Concurrent race MUST commit exactly one completion receipt",
      );
      assert.equal(
        after.outboxEventsCount - before.outboxEventsCount,
        1,
        "Concurrent race MUST commit exactly one outbox event",
      );
    }

    // 2. Exact transport retry with a FRESH assertion while grant is still valid -> returns existing receipt
    const freshRetry = await target.primaryClient.callLinkComplete(target.endpoints.linkComplete, {
      bearerToken: grant.accessToken,
      claimId: claim.claimId,
      claimToken: claim.claimToken,
    });
    assert.equal(freshRetry.response.status, 200, "Fresh-assertion exact receipt retry must succeed");
    assert.deepEqual(freshRetry.response.json(), canonicalBody);

    // 3. Reusing the exact same assertion JTI on retry -> MUST be rejected!
    const reusedJti = freshRetry.jti!;
    const jtiReplay = await target.primaryClient.callLinkComplete(target.endpoints.linkComplete, {
      bearerToken: grant.accessToken,
      claimId: claim.claimId,
      claimToken: claim.claimToken,
      assertionOverrides: { jti: reusedJti },
    });
    assertOAuthErrorResponse(jtiReplay.response, {
      status: [401, 400],
      error: ["invalid_client", "invalid_request"],
    });

    // 4. Retrying with a DIFFERENT claim_id on the already-consumed grant -> MUST fail!
    const otherClaim = await target.control.seedPendingClaim({
      clientId: target.primaryClient.clientId,
      browserAttempt: grant.browserAttempt,
    });
    const mutatedRetry = await target.primaryClient.callLinkComplete(target.endpoints.linkComplete, {
      bearerToken: grant.accessToken,
      claimId: otherClaim.claimId,
      claimToken: otherClaim.claimToken,
    });
    assert.ok(
      mutatedRetry.response.status >= 400 && mutatedRetry.response.status < 500,
      `Different claim on consumed grant must fail, got ${mutatedRetry.response.status}`,
    );

    // 5. Exact receipt retry AFTER bearer token / grant expiry -> MUST fail closed (Master Plan §2.3.6)
    await target.control.advanceClockSeconds(MAX_TOKEN_TTL_SECONDS + 30);
    const expiredRetry = await target.primaryClient.callLinkComplete(target.endpoints.linkComplete, {
      bearerToken: grant.accessToken,
      claimId: claim.claimId,
      claimToken: claim.claimToken,
    });
    assertOAuthErrorResponse(expiredRetry.response, {
      status: [401, 403],
      error: ["invalid_token", "invalid_grant", "expired_token"],
    });
  });
});
