import assert from "node:assert/strict";
import { localTls } from "./tls.js";
import { generateKeyPairSync, randomBytes } from "node:crypto";
import { createServer, request } from "node:https";
import type { AddressInfo } from "node:net";
import { createLocalJWKSet, jwtVerify, SignJWT, type JWK } from "jose";
import { calculatePKCECodeChallenge, modifyAssertion, PrivateKeyJwt } from "openid-client";
import {
  ASSERTION_TYPE,
  FixtureAuthority,
  MemoryVault,
  completionDigest,
  createAtumIdApp,
  metadataDigest,
  now,
  random,
  statusDigest,
  type AtumIdOptions,
  type MasConfig,
  type StaticClient,
} from "../index.js";

function keys(kid: string) {
  const pair = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const pub = { ...pair.publicKey.export({ format: "jwk" }), kid, use: "sig", alg: "ES256" } as JWK;
  return {
    kid,
    pub,
    privateKey: pair.privateKey,
    priv: { ...pub, ...pair.privateKey.export({ format: "jwk" }) } as JWK,
  };
}
const one = keys("op-one"),
  two = keys("op-two"),
  masKey = keys("mas-one");
const appKeys = [keys("app-a"), keys("app-b")];
const clients: StaticClient[] = appKeys.map((k) => {
  const d = {
    client_id: k.kid,
    app_id:
      k.kid === "app-a" ? "00000000-0000-4000-8000-000000000001" : "00000000-0000-4000-8000-000000000002",
    version: "1",
    redirect_uri: "https://" + k.kid + ".invalid/cb",
    jwks: { keys: [k.pub] },
  };
  return { ...d, status: "live", metadata_sha256: metadataDigest(d) };
});
const [a, b] = clients as [StaticClient, StaticClient];
const db = new FixtureAuthority(structuredClone(clients));
const vault = new MemoryVault(randomBytes(32));
const tls = localTls();
const { cert } = tls;
const server = createServer(tls);
await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
const issuer = "https://127.0.0.1:" + (server.address() as AddressInfo).port + "/";
const origin = issuer.slice(0, -1);
const upstream = "https://localhost:9443/";
const codes = new Map<string, URLSearchParams>();
let fault = "",
  exchanges = 0,
  revocations = 0;
const mas: MasConfig = {
  issuer: upstream,
  clientId: "only-mas-client",
  secret: random(),
  alg: "ES256",
  authorization_endpoint: upstream + "auth",
  token_endpoint: upstream + "token",
  jwks_uri: upstream + "keys",
  revocation_endpoint: upstream + "revoke",
  async fetch(url, options) {
    if (url === mas.jwks_uri) return Response.json({ keys: [masKey.pub] });
    const auth = new Headers(options.headers).get("authorization");
    assert(
      auth?.startsWith("Basic ") &&
        decodeURIComponent(Buffer.from(auth.slice(6), "base64").toString()) ===
          mas.clientId + ":" + mas.secret,
    );
    const p = new URLSearchParams(String(options.body));
    if (url === mas.revocation_endpoint) {
      assert(p.get("token")?.startsWith("mas-"));
      revocations++;
      return new Response(null, { status: fault === "revoke" ? 503 : 200 });
    }
    assert.equal(url, mas.token_endpoint);
    const code = p.get("code")!,
      args = codes.get(code);
    assert(args);
    codes.delete(code);
    assert.equal(p.get("redirect_uri"), issuer + "upstream/callback");
    assert.equal(args.get("code_challenge"), await calculatePKCECodeChallenge(p.get("code_verifier")!));
    exchanges++;
    const id_token = await new SignJWT({
      nonce: fault === "nonce" ? random() : args.get("nonce"),
      email: "private@example.invalid",
    })
      .setIssuer(fault === "issuer" ? "https://wrong.invalid/" : upstream)
      .setSubject("upstream-private")
      .setAudience(fault === "aud" ? "wrong" : mas.clientId)
      .setIssuedAt()
      .setExpirationTime("3m")
      .setProtectedHeader({ alg: "ES256", kid: masKey.kid })
      .sign(fault === "key" ? one.privateKey : masKey.privateKey);
    return Response.json({
      access_token: "mas-" + random(),
      token_type: "Bearer",
      expires_in: 180,
      id_token,
      ...(fault === "refresh" ? { refresh_token: "mas-" + random() } : {}),
    });
  },
};
const opts: AtumIdOptions = {
  enabled: true,
  issuer,
  clients,
  signingKeys: [one.priv],
  mas,
  vault,
  cookieKeys: [random()],
  authority: db,
};
function install(signingKeys: JWK[]) {
  const app = createAtumIdApp({ ...opts, signingKeys });
  server.removeAllListeners("request");
  server.on("request", app);
}
const jar = new Map<string, string>();
type Params = Record<string, string>;
interface Result {
  status: number;
  body: string;
  location: string;
}
function send(path: string, body?: Params, headers: Params = {}, browser = false): Promise<Result> {
  const url = new URL(path, issuer);
  assert.equal(url.origin, origin);
  return new Promise((resolve, reject) => {
    const req = request(
      url,
      {
        ca: cert,
        method: body ? "POST" : "GET",
        headers: {
          ...(browser && jar.size ? { cookie: [...jar].map(([k, v]) => k + "=" + v).join("; ") } : {}),
          ...(body ? { "content-type": "application/x-www-form-urlencoded" } : {}),
          ...headers,
        },
      },
      (res) => {
        const status = res.statusCode!;
        for (const line of res.headers["set-cookie"] ?? []) {
          assert.match(line, /^__Host-/);
          for (const attr of ["Path=/", "Secure", "HttpOnly", "SameSite=Lax"])
            assert(line.split(/;\s*/).includes(attr));
          assert(!/domain=/i.test(line));
          const [k, v] = line.split(";")[0]!.split("=");
          if (v) jar.set(k!, v);
          else jar.delete(k!);
        }
        if (url.pathname.endsWith("/consent")) {
          assert.match(String(res.headers["content-security-policy"]), /frame-ancestors 'none'/);
          assert.equal(res.headers["referrer-policy"], "same-origin");
          assert.equal(res.headers["cache-control"], "no-store");
        }
        let text = "";
        res.on("data", (d) => (text += d));
        res.on("end", () => resolve({ status, body: text, location: res.headers.location ?? "" }));
      },
    );
    req.on("error", reject);
    req.end(body ? new URLSearchParams(body).toString() : undefined);
  });
}
function ok(r: Result, status = 200) {
  assert.equal(r.status, status, r.status === status ? "" : r.body.slice(0, 200));
  return r;
}
const browser = (path: string) => send(path, undefined, {}, true);
async function assertion(d: StaticClient, url: string, typ = "JWT", request_digest?: string, jti = random()) {
  const key = appKeys.find((k) => k.kid === d.client_id)!;
  return {
    client_id: d.client_id,
    client_assertion_type: ASSERTION_TYPE,
    client_assertion: await new SignJWT({ atum_request_digest: request_digest })
      .setIssuer(d.client_id)
      .setSubject(d.client_id)
      .setAudience(url)
      .setJti(jti)
      .setIssuedAt()
      .setExpirationTime("60s")
      .setProtectedHeader({ typ, alg: "ES256", kid: key.kid })
      .sign(key.privateKey),
  };
}
async function rpCredentials(d: StaticClient, pinEndpoint = true) {
  const { priv, kid } = appKeys.find((k) => k.kid === d.client_id)!;
  const key = await crypto.subtle.importKey("jwk", priv, { name: "ECDSA", namedCurve: "P-256" }, false, [
    "sign",
  ]);
  const sign = PrivateKeyJwt(
    { key, kid },
    pinEndpoint
      ? {
          [modifyAssertion](_header, payload) {
            payload.aud = issuer + "token";
          },
        }
      : undefined,
  );
  const body = new URLSearchParams();
  await sign({ issuer, token_endpoint: issuer + "token" }, { client_id: d.client_id }, body, new Headers());
  const { payload, protectedHeader } = await jwtVerify(
    body.get("client_assertion")!,
    createLocalJWKSet(d.jwks),
    { algorithms: ["ES256"] },
  );
  assert.equal(payload.aud, pinEndpoint ? issuer + "token" : issuer);
  assert.equal(protectedHeader.typ, undefined);
  return Object.fromEntries(body);
}
async function auth(d: StaticClient) {
  const verifier = random();
  const params = {
    client_id: d.client_id,
    redirect_uri: d.redirect_uri,
    response_type: "code",
    scope: "openid",
    state: random(),
    nonce: random(),
    code_challenge: await calculatePKCECodeChallenge(verifier),
    code_challenge_method: "S256",
  };
  return { verifier, params, path: "authorize?" + new URLSearchParams(params) };
}
async function begin(d: StaticClient) {
  const tx = await auth(d);
  const route = ok(await browser(tx.path), 303).location;
  const target = ok(await browser(route), 303).location;
  return { ...tx, d, target };
}
async function callback(target: string) {
  const url = new URL(target);
  assert.equal(url.origin + "/", upstream);
  const args = url.searchParams,
    code = random();
  assert.equal(args.get("code_challenge_method"), "S256");
  assert.equal(args.get("scope"), "openid");
  assert.equal(args.get("client_id"), mas.clientId);
  codes.set(code, args);
  return "upstream/callback?" + new URLSearchParams({ code, state: args.get("state")!, iss: upstream });
}
async function screen(target: string) {
  const path = await callback(target);
  ok(await send(path), 400);
  ok(await send(path, undefined, { "sec-fetch-dest": "iframe" }, true), 400);
  const action = ok(await browser(path), 303).location;
  ok(await browser(path), 400);
  const html = ok(await browser(action)).body;
  const fields = Object.fromEntries(
    [...html.matchAll(/type="hidden" name="([^"]+)" value="([^"]+)"/g)].map((m) => [m[1], m[2]]),
  );
  return (decision: string, from = origin, override: Params = {}) =>
    decision === "switch"
      ? send(action.replace(/consent$/, "switch"), { csrf: fields.csrf }, { origin: from }, true)
      : send(
          action.replace(/consent$/, "decision"),
          { ...fields, decision, account_terms_version: "1", app_connection_version: "1", ...override },
          { origin: from },
          true,
        );
}
async function authorize(tx: Awaited<ReturnType<typeof begin>>, decision = "approve") {
  const submit = await screen(tx.target);
  ok(await submit(decision, "https://attacker.invalid"), 403);
  ok(await submit(decision, origin, { csrf: random() }), 403);
  ok(await submit(decision, origin, { copy_digest: random() }), 409);
  if (decision === "approve") ok(await submit(decision, origin, { app_connection_version: "2" }), 409);
  const resume = ok(await submit(decision), 303).location;
  ok(await submit(decision), 400);
  const result = ok(await browser(resume), 303);
  const u = new URL(result.location);
  assert.equal(u.origin + u.pathname, tx.d.redirect_uri);
  assert.equal(u.searchParams.get("iss"), issuer);
  assert.equal(u.searchParams.get("state"), tx.params.state);
  if (decision === "deny") assert.equal(u.searchParams.get("error"), "access_denied");
  else assert(u.searchParams.has("code"));
  return {
    grant_type: "authorization_code",
    code: u.searchParams.get("code")!,
    redirect_uri: tx.d.redirect_uri,
    code_verifier: tx.verifier,
  };
}
async function exchange(tx: Awaited<ReturnType<typeof begin>>, kid: string) {
  const body = await authorize(tx);
  const retry = async () => send("token", { ...body, ...(await rpCredentials(tx.d)) });
  const result = ok(await retry());
  const { access_token, id_token, refresh_token, expires_in } = JSON.parse(result.body);
  assert(!refresh_token && expires_in <= 300 && /^[\w-]{43}$/.test(access_token));
  const jwks = JSON.parse(ok(await send("jwks")).body);
  const { payload: p, protectedHeader } = await jwtVerify(id_token, createLocalJWKSet(jwks), {
    algorithms: ["ES256"],
    issuer,
    audience: tx.d.client_id,
  });
  assert.equal(protectedHeader.kid, kid);
  assert.equal(p.aud, tx.d.client_id);
  assert.match(p.sub!, /^ps_[\w-]{43}$/);
  assert.equal(p.nonce, tx.params.nonce);
  assert(p.exp! <= p.iat! + 300 && p.exp! > now());
  assert.deepEqual(
    Object.keys(p).sort(),
    [
      "iss",
      "aud",
      "sub",
      "iat",
      "exp",
      "nonce",
      "atum_installation_id",
      "atum_link_state",
      "atum_link_epoch",
      ...(p.atum_link_state === "never_linked" ? ["atum_link_attempt"] : []),
    ].sort(),
  );
  return { p, access_token, id_token, retry };
}
async function run() {
  install([one.priv]);
  const discovery = JSON.parse(
    ok(
      await send(".well-known/openid-configuration", undefined, {
        "x-forwarded-host": "wrong.invalid",
        "x-forwarded-proto": "http",
      }),
    ).body,
  );
  for (const [k, v] of Object.entries({
    issuer,
    authorization_endpoint: issuer + "authorize",
    token_endpoint: issuer + "token",
    jwks_uri: issuer + "jwks",
    grant_types_supported: ["authorization_code"],
    scopes_supported: ["openid"],
    subject_types_supported: ["pairwise"],
    response_types_supported: ["code"],
    response_modes_supported: ["query"],
    authorization_response_iss_parameter_supported: true,
    token_endpoint_auth_methods_supported: ["private_key_jwt"],
    token_endpoint_auth_signing_alg_values_supported: ["ES256"],
    id_token_signing_alg_values_supported: ["ES256"],
    code_challenge_methods_supported: ["S256"],
  }))
    assert.deepEqual(discovery[k], v, k);
  assert.deepEqual(
    Object.keys(discovery)
      .filter((k) => k.endsWith("_endpoint"))
      .sort(),
    ["authorization_endpoint", "token_endpoint"],
  );
  for (const path of [
    "reg",
    "register",
    "userinfo",
    "me",
    "token/introspection",
    "token/revocation",
    "device/auth",
    "request",
    "session/end",
    "logout",
    "interaction/dev",
  ]) {
    ok(await send(path), 404);
    ok(await send(path, {}), 404);
  }
  const { params, path } = await auth(a);
  for (const extra of [
    { scope: "openid offline_access" },
    { code_challenge_method: "plain" },
    { prompt: "none" },
    { redirect_uri: a.redirect_uri + "/" },
    { request: "x" },
  ] as Params[]) {
    const result = await browser("authorize?" + new URLSearchParams({ ...params, ...extra }));
    if (extra.redirect_uri) ok(result, 400);
    else {
      const target = new URL(ok(result, 303).location);
      assert.equal(target.origin + target.pathname, a.redirect_uri);
      assert.equal(target.searchParams.get("iss"), issuer);
      assert(target.searchParams.has("error") && !target.searchParams.has("code"));
    }
  }
  ok(await send(path, undefined, { cookie: "__Host-a=x; __Host-a=y" }), 400);
  db.states[0]!.status = "dark";
  ok(await browser(path), 400);
  db.states[0]!.status = "live";
  console.log("G1 discovery, forbidden endpoints, client and request policy passed");
  const ta = await begin(a),
    tb = await begin(b);
  const first = await exchange(ta, one.kid);
  install([two.priv, one.priv]);
  const second = await exchange(tb, two.kid);
  assert.notEqual(first.p.sub, second.p.sub);
  assert.equal(first.p.atum_link_epoch, 0);
  assert.equal(first.p.sub, [...db.pairs.values()][0]!.sub);
  assert.equal(JSON.parse((await send("jwks")).body).keys.length, 2);
  install([two.priv]);
  assert.equal(JSON.parse((await send("jwks")).body).keys.length, 1);
  console.log("G1 parallel tabs, code exchange, pairwise claims, signing-key rotation passed");
  const attempt = String(first.p.atum_link_attempt);
  const claim = db.registerClaim(a.client_id, attempt);
  const url = issuer + "link/complete";
  async function complete(token = first.access_token, d = a, aud = url, secret = claim.claim_token) {
    const digest = completionDigest(url, token, claim.claim_id, secret);
    const body = {
      ...claim,
      claim_token: secret,
      ...(await assertion(d, aud, "atum-id-link-complete+jwt", digest)),
    };
    return () => send(url, body, { authorization: "Bearer " + token });
  }
  ok(await (await complete(first.id_token))(), 401);
  ok(await (await complete(second.access_token))(), 401);
  ok(await (await complete(second.access_token, b))(), 403);
  ok(await (await complete(first.access_token, a, issuer + "token"))(), 401);
  const post = await complete();
  const receipt = ok(await post());
  install([two.priv]);
  assert.deepEqual(JSON.parse(receipt.body), {
    claim_id: claim.claim_id,
    installation_id: first.p.atum_installation_id,
    link_epoch: 1,
  });
  ok(await post(), 401);
  assert.equal(ok(await (await complete())()).body, receipt.body);
  ok(await (await complete(first.access_token, a, url, random()))(), 409);
  const status = issuer + "link/status";
  const query = {
    claim_id: claim.claim_id,
    link_attempt: attempt,
    ...(await assertion(a, status, "atum-id-link-status+jwt", statusDigest(status, claim.claim_id, attempt))),
  };
  const committed = { ...JSON.parse(receipt.body), status: "committed" };
  assert.deepEqual(JSON.parse(ok(await send(status, query)).body), committed);
  ok(await send(status, query), 401);
  const again = await exchange(await begin(a), two.kid);
  assert.equal(again.p.sub, first.p.sub);
  assert.equal(again.p.atum_link_state, "linked");
  ok(await (await complete(again.access_token))(), 401);
  ok(await first.retry(), 400);
  ok(await (await complete())(), 401);
  const freshStatus = await assertion(
    a,
    status,
    "atum-id-link-status+jwt",
    statusDigest(status, claim.claim_id, attempt),
  );
  assert.deepEqual(JSON.parse(ok(await send(status, { ...query, ...freshStatus })).body), committed);
  const wrongAttempt = random();
  const wrongStatus = await assertion(
    a,
    status,
    "atum-id-link-status+jwt",
    statusDigest(status, claim.claim_id, wrongAttempt),
  );
  assert.equal(
    JSON.parse(ok(await send(status, { ...query, ...wrongStatus, link_attempt: wrongAttempt })).body).status,
    "unknown",
  );
  console.log("G1 authenticated completion, scoped status, receipt retry, swaps and replay passed");
  await authorize(await begin(b), "deny");
  const switching = await begin(b),
    submit = await screen(switching.target);
  const target = new URL(ok(await submit("switch"), 303).location);
  assert.equal(target.searchParams.get("prompt"), "login");
  assert.notEqual(target.searchParams.get("state"), new URL(switching.target).searchParams.get("state"));
  await authorize({ ...switching, target: target.href }, "deny");
  const tx = await begin(b);
  const code = await authorize(tx);
  const token = issuer + "token";
  ok(await send(token, { ...code, ...(await rpCredentials(b, false)) }), 401);
  ok(await send(token, { ...code, ...(await assertion(b, token)), code_verifier: random() }), 400);
  ok(await send(token, { ...code, ...(await assertion(b, token)), grant_type: "refresh_token" }), 400);
  const jti = random();
  const valid = { ...code, ...(await assertion(b, token, "JWT", undefined, jti)) };
  const validResult = ok(await send(token, valid));
  ok(await send(token, valid), 401);
  const accepted = JSON.parse(validResult.body);
  const { payload } = await jwtVerify(accepted.id_token, createLocalJWKSet({ keys: [two.pub] }), {
    issuer,
    audience: b.client_id,
  });
  const alt = db.registerClaim(b.client_id, String(payload.atum_link_attempt));
  const bound = completionDigest(url, accepted.access_token, alt.claim_id, alt.claim_token);
  const signed = async (id = random()) => ({
    ...alt,
    ...(await assertion(b, url, "atum-id-link-complete+jwt", bound, id)),
  });
  const authHeaders = { authorization: "Bearer " + accepted.access_token };
  ok(await send(url, await signed(jti), authHeaders), 401);
  ok(await send(url, await signed(), { ...authHeaders, cookie: "x=y" }), 400);
  ok(await send(url, await signed(), { ...authHeaders, origin }), 400);
  ok(await send(url, { ...(await signed()), claim_token: random() }, authHeaders), 401);
  const simultaneous = await signed();
  const race = await Promise.all([
    send(url, simultaneous, authHeaders),
    send(url, simultaneous, authHeaders),
  ]);
  assert.deepEqual(race.map((r) => r.status).sort(), [200, 401]);
  db.states[1]!.status = "disabled";
  ok(await send(url, await signed(), authHeaders), 401);
  db.states[1]!.status = "live";
  const live = [...db.grants.values()].find((g) => g.receipt?.claim_id === alt.claim_id)!;
  live.deadline = now() - 1;
  ok(await send(url, await signed(), authHeaders), 401);
  const racedCode = await authorize(await begin(a));
  const bodies = await Promise.all([assertion(a, token), assertion(a, token)]);
  const results = await Promise.all(
    bodies.map((credentials) => send(token, { ...racedCode, ...credentials })),
  );
  assert.deepEqual(results.map((r) => r.status).sort(), [200, 400]);
  const racedToken = JSON.parse(results.find((r) => r.status === 200)!.body).access_token;
  assert.equal(await vault.get("AccessToken", racedToken), undefined);
  console.log(
    "G1 verifier, token audience, cross-endpoint jti, concurrent replay, disablement and expiry passed",
  );
  for (fault of ["nonce", "issuer", "aud", "key", "refresh", "revoke"]) {
    const route = await callback((await begin(a)).target);
    const resume = ok(await browser(route), 303).location;
    const refused = new URL(ok(await browser(resume), 303).location);
    assert.equal(refused.origin + refused.pathname, a.redirect_uri);
    assert.equal(refused.searchParams.get("error"), "server_error");
    assert.equal(refused.searchParams.get("iss"), issuer);
    assert(!refused.searchParams.has("code"));
  }
  assert.equal(revocations, exchanges + 1);
  console.log("G1 decline, switch, upstream signature/issuer/audience/nonce, refresh and revocation passed", {
    exchanges,
    revocations,
  });
}
try {
  await run();
} finally {
  server.closeAllConnections();
  server.close();
}
