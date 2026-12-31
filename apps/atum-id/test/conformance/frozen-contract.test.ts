import assert from "node:assert/strict";
import { test } from "node:test";
import { readFileSync } from "node:fs";
import { completionDigest, statusDigest, hostedCopy } from "../../dist/index.js";
import { driveAuthorizationFlow, resolveOpTarget, extractInteractionForm } from "../helpers/op-target.ts";
import { rawHttpRequest } from "../helpers/synthetic-rp.ts";
import { verifyJwtEs256 } from "../helpers/crypto.ts";

const pack = new URL("../../../../spec/atum-id/v1/", import.meta.url);
const contract = JSON.parse(readFileSync(new URL("contract.json", pack), "utf8"));
const vectors = JSON.parse(readFileSync(new URL("vectors.json", pack), "utf8"));
const pattern = (name: string) => new RegExp("^" + contract.types[name].pattern + "$");

test("G1 live authorization matrix, endpoint probes, assertion audience and signed token profile", async t => {
  assert.equal(contract.status, vectors.status);
  const target = await resolveOpTarget(t);
  const { issuer, authorize, token, jwks } = target.endpoints;
  let cases = 0;
  for (const v of vectors.vectors) {
    if (v.kind === "request_digest" && v.variant === "canonical") {
      const i = v.input;
      const digest = v.digest === "link_complete"
        ? completionDigest(i.url, i.access_token, i.claim_id, i.claim_token)
        : statusDigest(i.url, i.claim_id, i.link_attempt);
      assert.equal(digest, v.derived.sha256, v.id);
    }
    if (v.kind !== "authorization_request") continue;
    cases++;
    const res = await rawHttpRequest(authorize + "?" + v.request.query, { method: v.request.method });
    assert.equal(res.status, v.expect.status, v.id);
    const location = res.header("location");
    if (v.expect.disposition === "continue") {
      const next = new URL(location!, issuer);
      assert.equal(next.origin, target.origin);
      assert.match(next.pathname, /^\/interaction\/[\w-]{43}$/);
      assert.equal(res.setCookies.length, 4);
      continue;
    }
    assert.deepEqual(res.setCookies, [], v.id);
    if (v.expect.disposition === "render") {
      assert.equal(location, undefined, v.id);
      assert.equal(res.header("atum-id-error"), v.expect.error, v.id);
      assert.equal(res.header("referrer-policy"), "no-referrer");
      assert.match(res.header("content-type")!, /^text\/html/);
    } else {
      const redirect = new URL(location!);
      assert.equal(redirect.origin + redirect.pathname, v.expect.redirect.uri, v.id);
      const params = { ...v.expect.redirect.params, iss: issuer };
      assert.equal(redirect.searchParams.size, Object.keys(params).length);
      assert.deepEqual(Object.fromEntries(redirect.searchParams), params, v.id);
    }
  }
  assert.equal(cases, 67);
  assert.equal(target.fakeMas.getMetrics().authorizeCalls.length, 0);
  const client = target.primaryClient;
  const flow = await driveAuthorizationFlow({ target, client });
  assert.match(flow.interactionUid!, pattern("interaction_uid"));
  assert.match(flow.code!, pattern("authorization_code"));
  const exchange = (aud: string) => client.exchangeAuthorizationCode(token, {
    code: flow.code!, codeVerifier: flow.authRequest.pkce.codeVerifier, assertionOverrides: { aud },
  });
  const refused = await exchange(issuer);
  assert.equal(refused.response.status, 401);
  assert.equal(refused.response.json().error, "invalid_client");
  const { response } = await exchange(contract.client_assertions.token.aud.replace("<issuer>", issuer));
  assert.equal(response.status, 200);
  assert.equal(response.header("referrer-policy"), "no-referrer");
  const body = response.json<{ access_token: string; id_token: string; scope: string }>();
  assert.deepEqual(Object.keys(body).sort(), ["access_token", "expires_in", "id_token", "scope", "token_type"]);
  assert.equal(body.scope, "openid");
  assert.match(body.access_token, pattern("opaque_access_token"));
  const keys = (await rawHttpRequest(jwks)).json<{ keys: Record<string, unknown>[] }>().keys;
  const { payload, header } = verifyJwtEs256(body.id_token, keys);
  assert.deepEqual(Object.keys(header).sort(), ["alg", "kid"]);
  assert.deepEqual(Object.keys(payload).sort(), Object.keys(contract.id_token.payload.anyOf[0].required).sort());
  assert.equal(payload.iss, issuer);
  assert.equal(payload.nonce, flow.authRequest.nonce);
  for (const probe of contract.discovery.forbidden_endpoints.probes) {
    for (const path of probe.paths) for (const method of probe.methods) {
      const url = issuer + path.replace("{uid}", flow.interactionUid);
      const res = await rawHttpRequest(url, { method, headers: { authorization: "Bearer " + body.access_token } });
      assert.equal(res.status, probe.status, probe.id);
      assert.equal(res.header("location"), undefined);
      assert.deepEqual(res.setCookies, []);
    }
  }
});

test("G1 hosted assets, exact CSP origins and one-time locale binding", async t => {
  const target = await resolveOpTarget(t);
  const client = target.primaryClient;
  for (const [name, mime] of [["atum-id.css", "text/css"], ["atum-mark.svg", "image/svg+xml"]]) {
    const res = await rawHttpRequest(target.endpoints.issuer + name);
    assert.equal(res.status, 200);
    assert.equal(res.header("content-type")?.split(";")[0], mime);
    assert.match(res.header("cache-control")!, /^public, max-age=/);
    assert.equal(res.header("x-content-type-options"), "nosniff");
  }
  const flow = await driveAuthorizationFlow({ target, client, stopAtConsentPage: true });
  const page = flow.consentPageResponse!;
  const csp = page.header("content-security-policy")!;
  assert.match(csp, /style-src 'self'; img-src 'self'/);
  assert.equal(csp.split("form-action ")[1], "'self' " + new URL(client.redirectUri).origin + " " + target.fakeMas.getOrigin());
  const jar = flow.cookieJar;
  const oldForm = extractInteractionForm(page);
  assert.equal(oldForm.copyDigest, hostedCopy.vi.digest);
  const translated = await rawHttpRequest(page.url + "?lang=en", { cookieJar: jar });
  const form = extractInteractionForm(translated);
  assert.equal(form.copyDigest, hostedCopy.en.digest);
  assert.notEqual(oldForm.csrfToken, form.csrfToken);
  const submit = (fields: Record<string, string>) => rawHttpRequest(flow.consentActionUrl!, {
    cookieJar: jar, method: "POST", headers: { origin: target.origin, "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ ...fields, decision: "approve" }).toString(),
  });
  assert.equal((await submit(oldForm.fields)).status, 403);
  assert.equal((await submit({ ...form.fields, copy_digest: oldForm.copyDigest })).status, 409);
  assert.equal((await submit(form.fields)).status, 303);
});
