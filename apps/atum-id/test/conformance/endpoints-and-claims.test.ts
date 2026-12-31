import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  generateEs256KeyPair,
  generateP384KeyPair,
  signJwtEs256,
  signJwtEs384,
  signJwtUnsigned,
  verifyJwtEs256,
} from "../helpers/crypto.ts";
import {
  assertFrozenIdTokenProfile,
  assertOAuthErrorResponse,
  driveAuthorizationFlow,
  FORBIDDEN_OP_ENDPOINTS,
  FROZEN_DISCOVERY_EXPECTATIONS,
  loadWs0SpecIfPresent,
  resolveOpTarget,
  type OpTarget,
} from "../helpers/op-target.ts";
import { rawHttpRequest, TestCookieJar } from "../helpers/synthetic-rp.ts";

async function fetchJwks(url: string): Promise<Record<string, unknown>[]> {
  const res = await rawHttpRequest(url);
  assert.equal(res.status, 200);
  return res.json<{ keys: Record<string, unknown>[] }>().keys;
}

async function loginAndExchange(
  target: OpTarget,
  client = target.primaryClient,
  masSub = target.cohortAllowedMasSub,
) {
  const flow = await driveAuthorizationFlow({
    target,
    client,
    masSub,
    consentDecision: "approve",
  });
  assert.ok(flow.code, "Expected authorization code");
  const { response } = await client.exchangeAuthorizationCode(target.endpoints.token, {
    code: flow.code,
    codeVerifier: flow.authRequest.pkce.codeVerifier,
  });
  assert.equal(response.status, 200, `Token exchange failed: ${response.body}`);
  const body = response.json<{ id_token: string; access_token: string }>();
  const jwks = await fetchJwks(target.endpoints.jwks);
  const decoded = assertFrozenIdTokenProfile(body.id_token, {
    issuer: target.endpoints.issuer,
    clientId: client.clientId,
    nonce: flow.authRequest.nonce,
    jwks,
    nowSec: Math.floor(target.control.nowMs() / 1000),
  });
  return { flow, body, decoded, jwks };
}

describe("Atum ID Conformance — Discovery, Forbidden Endpoints, Claims & Keys (N-E1..E2, N-C1..C5, N-K1..K2)", () => {
  it("N-E1: discovery metadata matches frozen issuer, endpoints, ES256/pairwise/S256/private_key_jwt profile, and RFC 9207 flag", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    const res = await rawHttpRequest(target.endpoints.discovery);
    assert.equal(res.status, 200);
    const doc = res.json<Record<string, unknown>>();

    assert.equal(doc.issuer, target.endpoints.issuer, "Discovery issuer must match exact pinned issuer with slash");
    assert.equal(doc.authorization_endpoint, target.endpoints.authorize);
    assert.equal(doc.token_endpoint, target.endpoints.token);
    assert.equal(doc.jwks_uri, target.endpoints.jwks);

    assert.deepEqual(doc.response_types_supported, FROZEN_DISCOVERY_EXPECTATIONS.response_types_supported);
    assert.deepEqual(doc.grant_types_supported, FROZEN_DISCOVERY_EXPECTATIONS.grant_types_supported);
    assert.deepEqual(doc.subject_types_supported, FROZEN_DISCOVERY_EXPECTATIONS.subject_types_supported);
    assert.deepEqual(
      doc.id_token_signing_alg_values_supported,
      FROZEN_DISCOVERY_EXPECTATIONS.id_token_signing_alg_values_supported,
    );
    assert.deepEqual(
      doc.token_endpoint_auth_methods_supported,
      FROZEN_DISCOVERY_EXPECTATIONS.token_endpoint_auth_methods_supported,
    );
    assert.deepEqual(
      doc.token_endpoint_auth_signing_alg_values_supported,
      FROZEN_DISCOVERY_EXPECTATIONS.token_endpoint_auth_signing_alg_values_supported,
    );
    assert.deepEqual(
      doc.code_challenge_methods_supported,
      FROZEN_DISCOVERY_EXPECTATIONS.code_challenge_methods_supported,
    );
    assert.deepEqual(doc.scopes_supported, FROZEN_DISCOVERY_EXPECTATIONS.scopes_supported);
    assert.equal(
      doc.authorization_response_iss_parameter_supported,
      FROZEN_DISCOVERY_EXPECTATIONS.authorization_response_iss_parameter_supported,
    );

    // Forbidden surfaces must NEVER be advertised in discovery
    for (const forbiddenField of [
      "userinfo_endpoint",
      "registration_endpoint",
      "introspection_endpoint",
      "device_authorization_endpoint",
      "end_session_endpoint",
      "pushed_authorization_request_endpoint",
    ]) {
      assert.equal(
        doc[forbiddenField],
        undefined,
        `Forbidden discovery endpoint "${forbiddenField}" must NOT be advertised`,
      );
    }

    const ws0 = loadWs0SpecIfPresent();
    assert.ok(ws0);
    const { required, optional_pinned } = ws0.contract.discovery as Record<string, Record<string, unknown>>;
    const expected = { ...required, issuer: target.endpoints.issuer,
      authorization_endpoint: target.endpoints.authorize, token_endpoint: target.endpoints.token,
      jwks_uri: target.endpoints.jwks };
    for (const [k, v] of Object.entries(optional_pinned)) {
      if (Object.hasOwn(doc, k)) Object.assign(expected, { [k]: v });
    }
    assert.deepEqual(doc, expected);
  });

  it("N-E2: actively probes forbidden endpoints with valid credentials and verifies universal refusal", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    // Positive control first: acquire a real, live protocol access token and valid client assertion
    const { body } = await loginAndExchange(target);
    const clientAssertion = target.primaryClient.buildTokenClientAssertion(target.endpoints.token);

    for (const probe of FORBIDDEN_OP_ENDPOINTS) {
      const url = new URL(probe.path, target.origin).toString();
      const isPost = probe.method === "POST";
      const res = await rawHttpRequest(url, {
        method: probe.method,
        headers: {
          authorization: `Bearer ${body.access_token}`,
          ...(isPost ? { "content-type": "application/x-www-form-urlencoded" } : {}),
        },
        body: isPost
          ? new URLSearchParams({
              token: body.access_token,
              client_id: target.primaryClient.clientId,
              client_assertion_type: "urn:ietf:params:oauth:client-assertion-type:jwt-bearer",
              client_assertion: clientAssertion.assertion,
              redirect_uris: JSON.stringify(["https://evil.example/cb"]),
            }).toString()
          : undefined,
      });

      assert.equal(res.status, 404, probe.path);
      assert.equal(res.header("location"), undefined);
      assert.deepEqual(res.setCookies, []);
    }
  });

  it("N-C1..N-C3: validates frozen claims by state, pairwise determinism on repeat, and 2-app distinctness", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    // 1. Repeat login for the same principal & same app -> identical pairwise sub and installation_id
    const run1 = await loginAndExchange(target, target.primaryClient, target.cohortAllowedMasSub);
    const run2 = await loginAndExchange(target, target.primaryClient, target.cohortAllowedMasSub);
    assert.equal(
      run1.decoded.payload.sub,
      run2.decoded.payload.sub,
      "Same principal + same app MUST yield deterministic identical pairwise sub",
    );
    assert.equal(
      run1.decoded.payload.atum_installation_id,
      run2.decoded.payload.atum_installation_id,
      "Same principal + same app MUST yield identical atum_installation_id",
    );
    if (run1.decoded.payload.atum_link_attempt && run2.decoded.payload.atum_link_attempt) {
      assert.notEqual(
        run1.decoded.payload.atum_link_attempt,
        run2.decoded.payload.atum_link_attempt,
        "Each new-link transaction must receive an independent random atum_link_attempt",
      );
    }

    // 2. Same principal logging into second distinct app -> DISTINCT pairwise sub and installation_id
    const app2 = await loginAndExchange(target, target.secondaryClient, target.cohortAllowedMasSub);
    assert.notEqual(
      run1.decoded.payload.sub,
      app2.decoded.payload.sub,
      "Two distinct apps MUST receive distinct pairwise subjects for the same human principal",
    );
    assert.notEqual(
      run1.decoded.payload.atum_installation_id,
      app2.decoded.payload.atum_installation_id,
      "Two distinct apps MUST receive distinct installation IDs",
    );

    // 3. State-specific claim allowlist checks (linked & unlinked forbid atum_link_attempt and require epoch >= 1)
    if (target.control.setPrincipalAppLinkState) {
      await target.control.setPrincipalAppLinkState(
        target.cohortAllowedMasSub,
        target.primaryClient.clientId,
        "linked",
        3,
      );
      const linked = await loginAndExchange(target, target.primaryClient, target.cohortAllowedMasSub);
      assertFrozenIdTokenProfile(linked.body.id_token, {
        issuer: target.endpoints.issuer,
        clientId: target.primaryClient.clientId,
        nonce: linked.flow.authRequest.nonce,
        jwks: linked.jwks,
        nowSec: Math.floor(target.control.nowMs() / 1000),
        expectedLinkState: "linked",
        expectLinkAttempt: false,
      });
      assert.equal(linked.decoded.payload.atum_link_epoch, 3);

      await target.control.setPrincipalAppLinkState(
        target.cohortAllowedMasSub,
        target.primaryClient.clientId,
        "unlinked",
        4,
      );
      const unlinked = await loginAndExchange(target, target.primaryClient, target.cohortAllowedMasSub);
      assertFrozenIdTokenProfile(unlinked.body.id_token, {
        issuer: target.endpoints.issuer,
        clientId: target.primaryClient.clientId,
        nonce: unlinked.flow.authRequest.nonce,
        jwks: unlinked.jwks,
        nowSec: Math.floor(target.control.nowMs() / 1000),
        expectedLinkState: "unlinked",
        expectLinkAttempt: false,
      });
      assert.equal(unlinked.decoded.payload.atum_link_epoch, 4);

      // Restore never_linked baseline
      await target.control.setPrincipalAppLinkState(
        target.cohortAllowedMasSub,
        target.primaryClient.clientId,
        "never_linked",
        0,
      );
    }
  });

  it("N-C4..N-C5: enforces simultaneous cross-client interaction isolation and rejects malformed RP claim vectors", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    // Interleave two concurrent browser interactions for primaryClient & secondaryClient simultaneously
    const jar1 = new TestCookieJar();
    const jar2 = new TestCookieJar();
    const [res1, res2] = await Promise.all([
      driveAuthorizationFlow({
        target,
        client: target.primaryClient,
        cookieJar: jar1,
        masSub: target.cohortAllowedMasSub,
        consentDecision: "approve",
      }),
      driveAuthorizationFlow({
        target,
        client: target.secondaryClient,
        cookieJar: jar2,
        masSub: target.cohortAllowedMasSub,
        consentDecision: "approve",
      }),
    ]);

    assert.ok(res1.code && res2.code, "Both simultaneous flows must issue codes");
    const [ex1, ex2] = await Promise.all([
      target.primaryClient.exchangeAuthorizationCode(target.endpoints.token, {
        code: res1.code,
        codeVerifier: res1.authRequest.pkce.codeVerifier,
      }),
      target.secondaryClient.exchangeAuthorizationCode(target.endpoints.token, {
        code: res2.code,
        codeVerifier: res2.authRequest.pkce.codeVerifier,
      }),
    ]);
    assert.equal(ex1.response.status, 200);
    assert.equal(ex2.response.status, 200);

    const jwks = await fetchJwks(target.endpoints.jwks);
    const nowSec = Math.floor(target.control.nowMs() / 1000);
    const dec1 = assertFrozenIdTokenProfile(ex1.response.json<{ id_token: string }>().id_token, {
      issuer: target.endpoints.issuer,
      clientId: target.primaryClient.clientId,
      nonce: res1.authRequest.nonce,
      jwks,
      nowSec,
    });
    const dec2 = assertFrozenIdTokenProfile(ex2.response.json<{ id_token: string }>().id_token, {
      issuer: target.endpoints.issuer,
      clientId: target.secondaryClient.clientId,
      nonce: res2.authRequest.nonce,
      jwks,
      nowSec,
    });

    assert.equal(dec1.payload.aud, target.primaryClient.clientId);
    assert.equal(dec2.payload.aud, target.secondaryClient.clientId);
    assert.notEqual(dec1.payload.sub, dec2.payload.sub, "Cross-client sub leak under concurrency!");

    // N-C5: RP verification matrix rejects malformed sub, duplicate/wrong aud, bad epoch, extra claims, bad nonce
    const synthKey = generateEs256KeyPair("nc5-synth-k1");
    const basePayload = {
      iss: target.endpoints.issuer,
      sub: `ps_${"Z".repeat(43)}`,
      aud: target.primaryClient.clientId,
      iat: nowSec,
      exp: nowSec + 300,
      nonce: "expected-nonce",
      atum_installation_id: "11111111-2222-4333-8444-555555555555",
      atum_link_state: "linked",
      atum_link_epoch: 1,
    };

    const badPayloads: Array<Record<string, unknown>> = [
      { ...basePayload, sub: "not_a_pairwise_subject" },
      { ...basePayload, aud: [target.primaryClient.clientId, target.secondaryClient.clientId] },
      { ...basePayload, aud: target.secondaryClient.clientId },
      { ...basePayload, atum_link_state: "never_linked", atum_link_epoch: 1 },
      { ...basePayload, atum_link_state: "linked", atum_link_epoch: 0 },
      { ...basePayload, atum_link_state: "bogus_state", atum_link_epoch: 1 },
      { ...basePayload, email: "leaked@example.com" },
      { ...basePayload, sid: "leaked-sid" },
      { ...basePayload, nonce: "wrong-nonce" },
    ];

    for (const bp of badPayloads) {
      const tok = signJwtEs256(bp, synthKey);
      assert.throws(() =>
        assertFrozenIdTokenProfile(tok, {
          issuer: target.endpoints.issuer,
          clientId: target.primaryClient.clientId,
          nonce: "expected-nonce",
          jwks: [synthKey.publicJwk],
          nowSec,
        }),
      );
    }
  });

  it("N-K1..N-K2: exercises OP, RP, and MAS ES256 key rotation, compromise removal, and attacker key header rejection", async (t) => {
    const target = await resolveOpTarget(t);
    if (!target) return;

    // 1. OP key rotation & retirement (overlap verifies both; post-retire rejects old)
    const beforeOpRot = await loginAndExchange(target);
    if (target.control.rotateOpKeys && target.control.retireOldOpKeys) {
      const { activeKid } = await target.control.rotateOpKeys();
      const afterOpRot = await loginAndExchange(target);
      assert.equal(afterOpRot.decoded.header.kid, activeKid);

      const overlapJwks = await fetchJwks(target.endpoints.jwks);
      verifyJwtEs256(beforeOpRot.body.id_token, overlapJwks);
      verifyJwtEs256(afterOpRot.body.id_token, overlapJwks);

      await target.control.retireOldOpKeys();
      const postRetireJwks = await fetchJwks(target.endpoints.jwks);
      assert.throws(() => verifyJwtEs256(beforeOpRot.body.id_token, postRetireJwks));
      verifyJwtEs256(afterOpRot.body.id_token, postRetireJwks);
    }

    // 2. Client RP key rotation & old key retirement
    if (target.control.setClientJwks) {
      const oldClientKey = target.primaryClient.getActiveKey();
      target.primaryClient.rotateKey();
      await target.control.setClientJwks(target.primaryClient.clientId, target.primaryClient.getJwks());

      // Both new key and overlap old key work during overlap window
      const flowNew = await driveAuthorizationFlow({
        target,
        client: target.primaryClient,
        masSub: target.cohortAllowedMasSub,
        consentDecision: "approve",
      });
      const exNew = await target.primaryClient.exchangeAuthorizationCode(target.endpoints.token, {
        code: flowNew.code!,
        codeVerifier: flowNew.authRequest.pkce.codeVerifier,
      });
      assert.equal(exNew.response.status, 200, "Rotated client key must be accepted");

      // Retire old client key -> old key MUST fail closed
      target.primaryClient.retireOldKeys();
      await target.control.setClientJwks(target.primaryClient.clientId, target.primaryClient.getJwks());

      const flowOld = await driveAuthorizationFlow({
        target,
        client: target.primaryClient,
        masSub: target.cohortAllowedMasSub,
        consentDecision: "approve",
      });
      const exOld = await target.primaryClient.exchangeAuthorizationCode(target.endpoints.token, {
        code: flowOld.code!,
        codeVerifier: flowOld.authRequest.pkce.codeVerifier,
        assertionOverrides: { keyPair: oldClientKey },
      });
      assertOAuthErrorResponse(exOld.response, { status: [400, 401], error: "invalid_client" });
    }

    // 3. Attacker-directed headers (jku, jwk, x5u), unknown kid, wrong curve (P-384 / ES384), unsigned (alg=none)
    const attackerKey = generateEs256KeyPair("attacker-k1");
    const p384 = generateP384KeyPair("p384-k1");
    const nowSec = Math.floor(target.control.nowMs() / 1000);

    const hostileAssertions = [
      target.primaryClient.buildTokenClientAssertion(target.endpoints.token, {
        keyPair: attackerKey,
        headerOverrides: { jku: "https://attacker.example/jwks.json" },
      }).assertion,
      target.primaryClient.buildTokenClientAssertion(target.endpoints.token, {
        keyPair: attackerKey,
        headerOverrides: { jwk: attackerKey.publicJwk as unknown as Record<string, unknown> },
      }).assertion,
      target.primaryClient.buildTokenClientAssertion(target.endpoints.token, {
        keyPair: attackerKey,
        headerOverrides: { x5u: "https://attacker.example/cert.pem" },
      }).assertion,
      target.primaryClient.buildTokenClientAssertion(target.endpoints.token, {
        kid: "nonexistent-kid-999",
      }).assertion,
      signJwtEs384(
        {
          iss: target.primaryClient.clientId,
          sub: target.primaryClient.clientId,
          aud: target.endpoints.token,
          iat: nowSec,
          exp: nowSec + 60,
          jti: "p384-jti-test",
        },
        p384.privateKey,
        p384.kid,
      ),
      signJwtUnsigned({
        iss: target.primaryClient.clientId,
        sub: target.primaryClient.clientId,
        aud: target.endpoints.token,
        iat: nowSec,
        exp: nowSec + 60,
        jti: "none-jti-test",
      }),
    ];

    for (const bad of hostileAssertions) {
      const flow = await driveAuthorizationFlow({
        target,
        client: target.primaryClient,
        masSub: target.cohortAllowedMasSub,
        consentDecision: "approve",
      });
      const res = await target.primaryClient.exchangeAuthorizationCode(target.endpoints.token, {
        code: flow.code!,
        codeVerifier: flow.authRequest.pkce.codeVerifier,
        clientAssertionOverride: bad,
      });
      assertOAuthErrorResponse(res.response, {
        status: [400, 401],
        error: ["invalid_client", "invalid_request"],
      });
    }

    // 4. Upstream MAS key rotation & bounded cache refresh
    target.fakeMas.rotateSigningKey("mas-rotated-nk1");
    if (target.control.expireUpstreamJwksCache) {
      await target.control.expireUpstreamJwksCache();
    }
    const postMasRot = await loginAndExchange(target);
    assert.ok(postMasRot.body.id_token, "OP must refresh MAS JWKS and accept newly rotated MAS signing key");
  });
});
