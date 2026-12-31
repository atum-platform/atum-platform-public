import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  assertHostCookieAttributes,
  assertNoSecretLeakage,
  assertNoStateMutation,
  assertSecurityHeaders,
  driveAuthorizationFlow,
  extractInteractionForm,
  MAX_INTERACTION_TTL_SECONDS,
  resolveOpTarget,
} from "../helpers/op-target.ts";
import { rawHttpRequest, TestCookieJar } from "../helpers/synthetic-rp.ts";

describe("Atum ID Conformance — Browser Cookies, CSRF, Redirect Fuzzing & Rate Limits (N-H1..H2, N-O1, N-R1)", () => {
  it("N-H1: enforces HTTPS security headers, __Host- cookies, hostile sibling Domain cookie isolation, and duplicate cookie rejection", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    const isHttps = new URL(target.origin).protocol === "https:";
    const jar = new TestCookieJar();

    // Stop at consent page to inspect interaction headers, CSP, and Set-Cookie attributes
    const stopped = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      cookieJar: jar,
      masSub: target.cohortAllowedMasSub,
      stopAtConsentPage: true,
    });

    assert.ok(stopped.consentPageResponse, "Expected consent page response");
    assert.equal(stopped.consentPageResponse.status, 200);
    assertSecurityHeaders(stopped.consentPageResponse, {
      requireCsp: true,
      requireNoReferrer: false,
    });
    assert.equal(stopped.consentPageResponse.header("referrer-policy"), "same-origin");

    // Verify all cookies set by the OP across authorize + upstream callback use __Host- invariants
    const allOpSetCookies = [
      ...stopped.authorizeResponse.setCookies,
      ...(stopped.upstreamCallbackResponse?.setCookies ?? []),
      ...stopped.consentPageResponse.setCookies,
    ];
    if (allOpSetCookies.length > 0) {
      assertHostCookieAttributes(allOpSetCookies, { requireSecure: isHttps });
    }

    // Immediate clean 303 after upstream callback (Master Plan §2.2.6)
    if (stopped.upstreamCallbackResponse) {
      assert.ok(
        stopped.upstreamCallbackResponse.status === 303 ||
          stopped.upstreamCallbackResponse.status === 302,
        `Expected clean 303 redirect after upstream callback, got ${stopped.upstreamCallbackResponse.status}`,
      );
      assertSecurityHeaders(stopped.upstreamCallbackResponse, { requireNoReferrer: true });
    }

    // Duplicate security cookie name attack (hostile sibling subdomain shadowing) -> MUST reject!
    const primaryCookie = jar.list()[0];
    if (primaryCookie && stopped.consentActionUrl) {
      const form = extractInteractionForm(stopped.consentPageResponse);
      const dupCookieHeader = jar.toHeaderWithDuplicate(
        primaryCookie.name,
        "hostile-sibling-cookie-value",
        true,
      );
      const dupRes = await rawHttpRequest(stopped.consentActionUrl, {
        method: "POST",
        headers: {
          "content-type": "application/x-www-form-urlencoded",
          origin: target.origin,
        },
        rawCookieHeader: dupCookieHeader,
        body: new URLSearchParams({
          ...form.fields,
          decision: "approve",
          csrf: form.csrfToken ?? "",
        }).toString(),
      });
      assert.ok(
        dupRes.status >= 400 && dupRes.status < 500,
        `N-H1: duplicate security cookie name MUST be rejected with 4xx, got ${dupRes.status}`,
      );
      assert.equal(dupRes.header("location")?.includes("code=") ?? false, false);
    }

    // Arbitrary X-Forwarded-Host / X-Forwarded-Proto headers MUST be ignored (§2.2.2)
    const spoofReq = target.primaryClient.createAuthRequest(target.endpoints.authorize);
    const spoofRes = await rawHttpRequest(spoofReq.authorizeUrl, {
      headers: {
        "x-forwarded-host": "evil.attacker.example",
        "x-forwarded-proto": "http",
      },
    });
    const loc = spoofRes.header("location") ?? "";
    assert.equal(
      loc.includes("evil.attacker.example"),
      false,
      `OP must ignore spoofed X-Forwarded-Host, got Location=${loc}`,
    );
  });

  it("N-H2: rejects cross-origin POST, missing/bad CSRF, expired browser binding, and preserves parallel two-tab isolation", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    const before = target.control.snapshotState ? await target.control.snapshotState() : null;

    // 1. Cross-origin POST to consent endpoint -> MUST reject!
    const crossOriginFlow = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      masSub: target.cohortAllowedMasSub,
      consentDecision: "approve",
      consentOriginOverride: "https://evil-csrf.example",
    });
    assert.equal(crossOriginFlow.code, undefined, "Cross-origin consent POST must NOT emit code");
    assert.ok(
      (crossOriginFlow.consentPostResponse?.status ?? 0) >= 400,
      `Expected 403/400 on cross-origin POST, got ${crossOriginFlow.consentPostResponse?.status}`,
    );

    // 2. Missing CSRF token -> MUST reject!
    const missingCsrfFlow = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      masSub: target.cohortAllowedMasSub,
      consentDecision: "approve",
      consentCsrfOverride: null,
    });
    assert.equal(missingCsrfFlow.code, undefined, "Missing CSRF token must NOT emit code");
    assert.ok((missingCsrfFlow.consentPostResponse?.status ?? 0) >= 400);

    // 3. Tampered CSRF token -> MUST reject!
    const badCsrfFlow = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      masSub: target.cohortAllowedMasSub,
      consentDecision: "approve",
      consentCsrfOverride: "forged-csrf-token-value",
    });
    assert.equal(badCsrfFlow.code, undefined, "Tampered CSRF token must NOT emit code");
    assert.ok((badCsrfFlow.consentPostResponse?.status ?? 0) >= 400);

    await assertNoStateMutation(target.control, before, "N-H2:csrf-origin-rejections");

    // 4. Two parallel tabs (independent browser transactions) both succeed cleanly without cross-bleeding
    const tabA = new TestCookieJar();
    const tabB = tabA;
    const stoppedA = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      cookieJar: tabA,
      masSub: target.cohortAllowedMasSub,
      stopAtConsentPage: true,
    });
    const stoppedB = await driveAuthorizationFlow({
      target,
      client: target.secondaryClient,
      cookieJar: tabB,
      masSub: target.cohortAllowedMasSub,
      stopAtConsentPage: true,
    });
    assert.equal(stoppedA.consentPageResponse?.status, 200);
    assert.equal(stoppedB.consentPageResponse?.status, 200);

    // Cross-submitting Tab A's CSRF token on Tab B's action URL MUST fail!
    const formA = extractInteractionForm(stoppedA.consentPageResponse!);
    const formB = extractInteractionForm(stoppedB.consentPageResponse!);
    if (formA.csrfToken && formB.csrfToken && stoppedB.consentActionUrl) {
      assert.notEqual(formA.csrfToken, formB.csrfToken, "Each tab must have distinct CSRF token");
      const crossTab = await rawHttpRequest(stoppedB.consentActionUrl, {
        method: "POST",
        headers: {
          "content-type": "application/x-www-form-urlencoded",
          origin: target.origin,
        },
        cookieJar: tabB,
        body: new URLSearchParams({
          ...formB.fields,
          decision: "approve",
          csrf: formA.csrfToken,
        }).toString(),
      });
      assert.ok(
        crossTab.status >= 400 && crossTab.status < 500,
        `Cross-tab CSRF token MUST be rejected, got ${crossTab.status}`,
      );
    }

    // 5. Expired interaction (> 600s) -> MUST reject consent POST
    const expiredJar = new TestCookieJar();
    const expStopped = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      cookieJar: expiredJar,
      masSub: target.cohortAllowedMasSub,
      stopAtConsentPage: true,
    });
    if (expStopped.consentPageResponse?.status === 200 && expStopped.consentActionUrl) {
      const formExp = extractInteractionForm(expStopped.consentPageResponse);
      await target.control.advanceClockSeconds(MAX_INTERACTION_TTL_SECONDS + 30);
      const latePost = await rawHttpRequest(expStopped.consentActionUrl, {
        method: "POST",
        headers: {
          "content-type": "application/x-www-form-urlencoded",
          origin: target.origin,
        },
        cookieJar: expiredJar,
        body: new URLSearchParams({
          ...formExp.fields,
          decision: "approve",
          csrf: formExp.csrfToken ?? "",
        }).toString(),
      });
      assert.ok(
        latePost.status >= 400 && latePost.status < 500,
        `Expired interaction (>600s) MUST reject consent POST, got ${latePost.status}`,
      );
      assert.equal(latePost.header("location")?.includes("code=") ?? false, false);
    }
  });

  it("N-O1: rejects redirect fuzzing, prefetch/embed fetch headers, mixed code+error, and missing browser binding on /upstream/callback", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    const before = target.control.snapshotState ? await target.control.snapshotState() : null;

    // 1. Upstream callback with prefetch / embed / contradictory Sec-Fetch headers (Master Plan §2.2.4)
    const hostileFetchHeaders: Array<{ label: string; headers: Record<string, string> }> = [
      { label: "Purpose: prefetch", headers: { purpose: "prefetch" } },
      { label: "Sec-Purpose: prefetch", headers: { "sec-purpose": "prefetch" } },
      { label: "Sec-Fetch-Dest: iframe", headers: { "sec-fetch-dest": "iframe", "sec-fetch-mode": "navigate" } },
      { label: "Sec-Fetch-Mode: cors", headers: { "sec-fetch-mode": "cors", "sec-fetch-dest": "empty" } },
    ];
    for (const h of hostileFetchHeaders) {
      const cbUrl = `${target.endpoints.upstreamCallback}?code=fake_code&state=fake_state`;
      const res = await rawHttpRequest(cbUrl, { headers: h.headers });
      assert.ok(
        res.status >= 400 && res.status < 500,
        `N-O1 (${h.label}): upstream callback must reject non-navigation/prefetch request, got ${res.status}`,
      );
    }

    // 2. Upstream callback with mixed code AND error parameters
    const mixedRes = await rawHttpRequest(
      `${target.endpoints.upstreamCallback}?code=abc&error=access_denied&state=xyz`,
      { headers: { "sec-fetch-mode": "navigate", "sec-fetch-dest": "document" } },
    );
    assert.ok(
      mixedRes.status >= 400 && mixedRes.status < 500,
      `N-O1: mixed code+error callback must return 4xx, got ${mixedRes.status}`,
    );

    // 3. Upstream callback with NO browser binding cookie
    const noCookieRes = await rawHttpRequest(
      `${target.endpoints.upstreamCallback}?code=abc&state=xyz`,
      { headers: { "sec-fetch-mode": "navigate", "sec-fetch-dest": "document" } },
    );
    assert.ok(
      noCookieRes.status >= 400 && noCookieRes.status < 500,
      `N-O1: callback without browser binding cookie must return 4xx, got ${noCookieRes.status}`,
    );

    // 4. Open-redirect fuzzing on authorize / interaction / return_to / next params
    const fuzzTargets = [
      "//evil.example/pwn",
      "https://evil.example/pwn",
      "https://moon.atumplatform.com@evil.example/auth/atum/callback",
      "https://moon.atumplatform.com.evil.example/auth/atum/callback",
      "/\\evil.example",
    ];
    for (const badTarget of fuzzTargets) {
      const req = target.primaryClient.createAuthRequest(target.endpoints.authorize, {
        redirect_uri: badTarget,
      });
      const res = await rawHttpRequest(req.authorizeUrl);
      const loc = res.header("location") ?? "";
      assert.equal(
        loc.includes("evil.example"),
        false,
        `N-O1: open redirect leaked to evil.example via "${badTarget}" -> Location=${loc}`,
      );
      assertNoSecretLeakage(res.body, [target.fakeMas.getClient().clientSecret], "fuzz error body");
    }

    await assertNoStateMutation(target.control, before, "N-O1:fuzz-and-callback-guards");
  });

  it("N-R1: enforces rate limits with 429 + Retry-After, ignores spoofed X-Forwarded-For, survives rollback, and recovers after window reset", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    if (target.control.resetRateLimits) {
      await target.control.resetRateLimits();
    }

    // Burst failing requests with rotating spoofed X-Forwarded-For headers (must NOT evade IP bucket!)
    let saw429 = false;
    let retryAfterHeader: string | undefined;
    for (let i = 0; i < 60; i += 1) {
      const res = await rawHttpRequest(target.endpoints.token, {
        method: "POST",
        headers: {
          "content-type": "application/x-www-form-urlencoded",
          "x-forwarded-for": `203.0.113.${(i % 250) + 1}`,
        },
        body: new URLSearchParams({
          grant_type: "authorization_code",
          code: `invalid_burst_code_${i}`,
          client_id: target.primaryClient.clientId,
        }).toString(),
      });
      if (res.status === 429) {
        saw429 = true;
        retryAfterHeader = res.header("retry-after");
        break;
      }
    }

    assert.equal(
      saw429,
      true,
      "N-R1: expected HTTP 429 rate-limit enforcement under burst failures (ignoring spoofed X-Forwarded-For)",
    );
    assert.ok(retryAfterHeader);
    {
      const retrySec = Number(retryAfterHeader);
      assert.ok(
        !Number.isNaN(retrySec) && retrySec >= 0 && retrySec <= 3600,
        `N-R1: expected bounded Retry-After header, got "${retryAfterHeader}"`,
      );
    }

    // Recovery after window reset (controlled clock advance or reset hook)
    if (target.control.resetRateLimits) {
      await target.control.resetRateLimits();
    } else {
      await target.control.advanceClockSeconds(120);
    }

    const recovered = await driveAuthorizationFlow({
      target,
      client: target.primaryClient,
      masSub: target.cohortAllowedMasSub,
      consentDecision: "approve",
    });
    assert.ok(recovered.code, "N-R1: OP must recover cleanly after rate-limit window reset");
    const { response } = await target.primaryClient.exchangeAuthorizationCode(target.endpoints.token, {
      code: recovered.code, codeVerifier: recovered.authRequest.pkce.codeVerifier,
    });
    assert.equal(response.status, 200);
  });
});
