import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import test from "node:test";

import { accountDeletionHandler, accountDeletionProgressHandler, deletionBodyDigest, parseDeletionRequest } from "./account-deletion.ts";
import { masAuthority } from "./matrix-authority.ts";
import type { IdTokenVerification } from "./mas-id-token.ts";

// The frozen pack: route outputs are compared with its own fixtures, byte for byte after JSON parsing.
const pack = new URL("../../../../spec/account-deletion/v1/", import.meta.url);
const fixture = (name: string) => JSON.parse(readFileSync(new URL(`fixtures/${name}`, pack), "utf8"));
const NONCE = "Qm9vdHN0cmFwTm9uY2VGb3JEZWxldGlvbjEyMzQ1Njc";
const STATUS_TOKEN = "U3RhdHVzVG9rZW5Gb3JEZWxldGlvblJlcXVlc3QxMjM";
const REQUEST_ID = "1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d";
const ISSUER = "https://auth.atumplatform.com/";
const PHONE = "01JPHNDXPQ7R8S9T0V2W3X4Y5Z";
const COMBINED = "01MDQW96M08CJ0D1ZS9C69PAMX";
const sha = (value: string) => createHash("sha256").update(value).digest("hex");

function setup(options: { rpc?: (name: string, args: Record<string, unknown>) => unknown; enabled?: boolean;
  verification?: IdTokenVerification; introspection?: unknown; iosCombinedClientId?: string; randoms?: string[];
  fenceMatrix?: (issuer: string, subject: string) => Promise<void>; drainDrive?: () => Promise<void> } = {}) {
  const calls: { name: string; args: Record<string, unknown> }[] = [];
  const introspections: string[] = [];
  const verified: string[] = [];
  const randoms = [...(options.randoms ?? [NONCE])];
  const handle = accountDeletionHandler({
    config: { issuer: ISSUER, nativeClientId: "01JNATIVEMACCLIENT00000000", iosDomainClientId: PHONE,
      ...(options.iosCombinedClientId ? { iosCombinedClientId: options.iosCombinedClientId } : {}) },
    mas: { introspect: async (token) => { introspections.push(token); return options.introspection ?? {
      active: true, client_id: PHONE, token_type: "access_token", sub: "01JZZZZZZZZZZZZZZZZZZZZZZA", scope: "openid",
      exp: Date.now() / 1000 + 600, nbf: Date.now() / 1000 - 5 }; } },
    rpc: async (name, args) => { calls.push({ name, args }); return options.rpc ? options.rpc(name, args) : null; },
    enabled: () => options.enabled ?? true,
    verifyIdToken: async (jws) => { verified.push(jws); return options.verification ?? { signature: "valid", claims: { sub: "x" } }; },
    fenceMatrix: options.fenceMatrix ?? (async () => {}),
    drainDrive: options.drainDrive ?? (async () => {}),
    random: () => Buffer.from(randoms.shift() ?? NONCE, "base64url"),
  });
  return { handle, calls, introspections, verified };
}
const path = "https://api.atum.test/api/matrix/v1/account/deletion";
const get = (headers: Record<string, string> = { authorization: "Bearer domain-token" }) => new Request(path, { headers });
const post = (body: unknown, headers: Record<string, string> = {}) => new Request(path, { method: "POST",
  headers: { authorization: "Bearer domain-token", "content-type": "application/json", ...headers },
  body: typeof body === "string" ? body : JSON.stringify(body) });
const requestBody = fixture("request.json");
const statusRow = { state: "none", blockers: [], protons: { availableMicroProtons: 42000000000, refundEligible: true },
  reauthNonceExpiresAt: 1791200600000 };

test("GET answers the frozen status-none fixture and stores only the nonce's hash", async () => {
  const { handle, calls, introspections } = setup({ rpc: () => statusRow });
  const response = await handle(get());
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.equal(response.headers.get("referrer-policy"), "no-referrer");
  assert.deepEqual(await response.json(), fixture("status-none.response.json"));
  assert.deepEqual(introspections, ["domain-token"]);
  assert.deepEqual(calls, [{ name: "account_deletion_status", args: { p_issuer: ISSUER,
    p_subject: "01JZZZZZZZZZZZZZZZZZZZZZZA", p_client: PHONE, p_nonce_hash: sha(NONCE) } }]);
});

test("GET answers the frozen blocked fixture (actionUrl is optional and not sent)", async () => {
  const { handle } = setup({ rpc: () => ({ ...statusRow, state: "blocked", blockers: ["company_owner_with_members"] }) });
  const expected = fixture("status-blocked.response.json");
  expected.blockers = expected.blockers.map(({ code }: { code: string }) => ({ code }));
  assert.deepEqual(await (await handle(get())).json(), expected);
});

test("the combined iPhone bearer can get a reauth nonce and request account deletion when configured", async () => {
  const now = Math.floor(Date.now() / 1000);
  const subject = "01JZZZZZZZZZZZZZZZZZZZZZZA";
  const introspection = { active: true, client_id: COMBINED, token_type: "access_token", sub: subject,
    scope: "openid urn:atum:account urn:matrix:client:api:* urn:matrix:client:device:COMBINEDDEVICE",
    exp: now + 600, nbf: now - 5 };
  const headers = { authorization: "Bearer combined-token" };
  const { handle, calls, introspections } = setup({
    introspection, iosCombinedClientId: COMBINED, randoms: [NONCE, STATUS_TOKEN],
    verification: { signature: "valid", claims: { iss: ISSUER, aud: COMBINED, sub: subject, nonce: NONCE } },
    rpc: (name) => name === "account_deletion_status" ? statusRow
      : { outcome: "accepted", requestId: REQUEST_ID, completesBy: 1791286400000, lockConfirmed: true },
  });
  const status = await handle(get(headers));
  assert.equal(status.status, 200);
  assert.equal((await status.json()).reauthNonce, NONCE);
  const response = await handle(post(requestBody, headers));
  assert.equal(response.status, 202);
  assert.deepEqual(await response.json(), fixture("accepted.response.json"));
  assert.deepEqual(introspections, ["combined-token", "combined-token"]);
  assert.deepEqual(calls.map(({ name, args }) => [name, args.p_issuer, args.p_subject, args.p_client]), [
    ["account_deletion_status", ISSUER, subject, COMBINED],
    ["account_deletion_request", ISSUER, subject, COMBINED],
  ]);

  for (const refused of [
    setup({ introspection }),
    setup({ iosCombinedClientId: COMBINED, introspection: { ...introspection, exp: now - 1 } }),
    setup({ iosCombinedClientId: COMBINED, introspection: { ...introspection, scope: "openid" } }),
  ]) {
    assert.equal((await refused.handle(get(headers))).status, 401);
    assert.equal((await refused.handle(post(requestBody, headers))).status, 401);
    assert.equal(refused.calls.length + refused.verified.length, 0);
  }
});

test("admission comes first: origin, bearer, cookie, then the switch, all before MAS or the database", async () => {
  for (const [headers, status, body] of [
    [{ authorization: "Bearer t", origin: "https://evil.test" }, 403, { error: "matrix_403" }],
    [{}, 401, { error: "matrix_401" }],
    [{ authorization: "Basic abc" }, 401, { error: "matrix_401" }],
    [{ authorization: "Bearer t", cookie: "sb=1" }, 403, { error: "matrix_403" }],
    [{ authorization: "Bearer t", "x-atum-principal": "someone" }, 403, { error: "matrix_403" }],
  ] as const) {
    const { handle, calls, introspections } = setup();
    const response = await handle(get(headers as Record<string, string>));
    assert.equal(response.status, status);
    assert.deepEqual(await response.json(), body);
    assert.equal(calls.length + introspections.length, 0);
  }
  const off = setup({ enabled: false });
  const response = await off.handle(get());
  assert.equal(response.status, 503);
  assert.deepEqual(await response.json(), { error: "matrix_503", details: { reason: "deletion_unavailable" } });
  assert.equal(off.introspections.length + off.calls.length, 0, "the switch is read before introspection");
  const query = setup();
  assert.equal((await query.handle(new Request(`${path}?owner=x`, { headers: { authorization: "Bearer t" } }))).status, 400);
});

test("an inactive or foreign-client token is 401; the Matrix client's token is not admitted", async () => {
  const { handle, calls } = setup({ introspection: { active: true, client_id: "01JMATRIXCLIENT00000000000", token_type: "access_token",
    sub: "s", scope: "openid", exp: Date.now() / 1000 + 600, nbf: 0 } });
  assert.equal((await handle(get())).status, 401);
  assert.equal(calls.length, 0);
  assert.equal((await setup({ introspection: { active: false } }).handle(get())).status, 401);
});

test("MAS or the database failing answers 503 deletion_unavailable", async () => {
  const failing = accountDeletionHandler({ config: { issuer: ISSUER, nativeClientId: "n" }, mas: { introspect: async () => {
    throw new Error("mas down"); } }, rpc: async () => null, enabled: () => true,
  verifyIdToken: async () => ({ signature: "valid", claims: {} }), fenceMatrix: async () => {}, drainDrive: async () => {} });
  assert.deepEqual(await (await failing(get())).json(), { error: "matrix_503", details: { reason: "deletion_unavailable" } });
  const { handle } = setup({ rpc: () => { throw new Error("db"); } });
  assert.equal((await handle(get())).status, 503);
  const malformed = setup({ rpc: () => ({ ...statusRow, blockers: ["something_else"] }) });
  assert.equal((await malformed.handle(get())).status, 503, "an unknown blocker is never forwarded");
});

test("the request body is the frozen deletion.request, nothing more", () => {
  assert.ok(parseDeletionRequest(requestBody));
  assert.ok(parseDeletionRequest(fixture("request-with-apple-code.json")));
  assert.equal(parseDeletionRequest(fixture("request-wrong-confirmation.json")), null);
  assert.equal(parseDeletionRequest(fixture("request-names-principal.json")), null);
  assert.equal(parseDeletionRequest({ ...requestBody, idempotencyKey: "has space" }), null);
  assert.equal(parseDeletionRequest({ ...requestBody, reauthIdToken: "not-a-jws" }), null);
  assert.equal(deletionBodyDigest(requestBody), deletionBodyDigest({ ...requestBody }));
  assert.notEqual(deletionBodyDigest(requestBody), deletionBodyDigest({ ...requestBody, appleAuthorizationCode: "c" }));
});

test("POST passes server facts only, and answers the frozen accepted fixture", async () => {
  const { handle, calls, verified } = setup({ randoms: [STATUS_TOKEN],
    verification: { signature: "valid", claims: { sub: "x", iss: ISSUER, aud: PHONE, nonce: NONCE,
      auth_time: 1791199960, email: "ignored@example.test" } },
    rpc: () => ({ outcome: "accepted", requestId: REQUEST_ID, completesBy: 1791286400000, lockConfirmed: true }) });
  const response = await handle(post(requestBody));
  assert.equal(response.status, 202);
  const body = await response.json();
  assert.deepEqual(body, fixture("accepted.response.json"));
  assert.deepEqual(verified, [requestBody.reauthIdToken]);
  assert.equal(calls.length, 1);
  assert.equal(calls[0]!.name, "account_deletion_request");
  assert.deepEqual(JSON.parse(JSON.stringify(calls[0]!.args)), { p_issuer: ISSUER, p_subject: "01JZZZZZZZZZZZZZZZZZZZZZZA", p_client: PHONE,
    p_key: requestBody.idempotencyKey, p_digest: deletionBodyDigest(requestBody), p_status_token_hash: sha(body.statusToken),
    p_bearer_hash: sha("domain-token"), p_apple_code: false,
    p_reauth: { signature: "valid", claims: { sub: "x", iss: ISSUER, aud: PHONE, auth_time: 1791199960, nonce_hash: sha(NONCE) } } });
});

test("POST forwards claims only from a valid signature, and the Apple code only as a fact", async () => {
  for (const signature of ["invalid", "unavailable"] as const) {
    const { handle, calls } = setup({ verification: { signature, claims: { sub: "forged" } }, rpc: () => ({ outcome: "reauth_required" }) });
    await handle(post(fixture("request-with-apple-code.json")));
    assert.deepEqual(calls[0]!.args.p_reauth, { signature, claims: null });
    assert.equal(calls[0]!.args.p_apple_code, true);
    assert.ok(!JSON.stringify(calls[0]!.args).includes(fixture("request-with-apple-code.json").appleAuthorizationCode),
      "the Apple code never reaches the database");
  }
});

test("POST maps every outcome to the frozen error envelope", async () => {
  const cases: [unknown, number, unknown][] = [
    [{ outcome: "deletion_blocked", blockers: ["seller_payout_pending"] }, 409, fixture("error-blocked.response.json")],
    [{ outcome: "already_requested", requestId: REQUEST_ID }, 409, fixture("error-already-requested.response.json")],
    [{ outcome: "request_conflict" }, 409, fixture("error-request-conflict.response.json")],
    [{ outcome: "reauth_required" }, 401, { error: "matrix_401", details: { reason: "reauth_required" } }],
    [{ outcome: "reauth_subject_mismatch" }, 403, { error: "matrix_403", details: { reason: "reauth_subject_mismatch" } }],
    [{ outcome: "deletion_unavailable" }, 503, { error: "matrix_503", details: { reason: "deletion_unavailable" } }],
    [{ outcome: "replayed", requestId: REQUEST_ID, completesBy: 1791286400000, lockConfirmed: true }, 202, null],
    [{ outcome: "deletion_blocked", blockers: ["not_a_blocker"] }, 503, { error: "matrix_503", details: { reason: "deletion_unavailable" } }],
    [{ outcome: "surprise" }, 503, { error: "matrix_503", details: { reason: "deletion_unavailable" } }],
  ];
  for (const [result, status, expected] of cases) {
    const { handle } = setup({ rpc: () => result });
    const response = await handle(post(requestBody));
    assert.equal(response.status, status, JSON.stringify(result));
    if (expected) assert.deepEqual(await response.json(), expected);
  }
});

test("a malformed POST is 400 invalid before the token is verified or the database is called", async () => {
  for (const request of [
    post(fixture("request-wrong-confirmation.json")), post(fixture("request-names-principal.json")), post("{not json"),
    post(requestBody, { "content-type": "text/plain" }),
  ]) {
    const { handle, calls, verified } = setup();
    const response = await handle(request);
    assert.equal(response.status, 400);
    assert.deepEqual(await response.json(), { error: "matrix_400", details: { reason: "invalid" } });
    assert.equal(calls.length + verified.length, 0);
  }
});

test("the HTTP handler returns reauth_required for a missing or malformed proof", async () => {
  const { handle, verified, calls } = setup();
  for (const reauthIdToken of [undefined, null, "bad-proof", `${"a".repeat(17000)}.b.c`]) {
    const response = await handle(post({ ...requestBody, reauthIdToken }));
    assert.deepEqual([response.status, await response.json()], [401, { error: "matrix_401", details: { reason: "reauth_required" } }]);
  }
  assert.equal(verified.length + calls.length, 0);
});

test("a pending request has no 202 until both external fences complete", async () => {
  const deferred = () => {
    let resolve!: () => void;
    const promise = new Promise<void>((done) => { resolve = done; });
    return { promise, resolve };
  };
  const lock = deferred();
  const drive = deferred();
  const waiting = deferred();
  const subject = "01JZZZZZZZZZZZZZZZZZZZZZZA";
  const { handle, calls } = setup({
    fenceMatrix: async (issuer, masSubject) => { assert.deepEqual([issuer, masSubject], [ISSUER, subject]); await lock.promise; },
    drainDrive: () => { waiting.resolve(); return drive.promise; },
    rpc: (name) => name === "account_deletion_confirm_lock" ? true
      : { outcome: "accepted", requestId: REQUEST_ID, completesBy: 1791286400000, masSubject: subject, lockConfirmed: false },
  });
  const pending = handle(post(requestBody));
  await waiting.promise;
  lock.resolve();
  assert.deepEqual(calls.map(({ name }) => name), ["account_deletion_request"]);
  drive.resolve();
  assert.equal((await pending).status, 202);
  assert.deepEqual(calls.map(({ name }) => name), ["account_deletion_request", "account_deletion_confirm_lock"]);
});

test("D1 locks MAS, finishes all active grants and suspends the exact local Synapse user", async () => {
  const subject = "01JZZZZZZZZZZZZZZZZZZZZZZA";
  const first = "01J00000000000000000000001";
  const second = "01J00000000000000000000002";
  const compat = "01J00000000000000000000003";
  const date = "2026-11-30T00:00:00Z";
  const query = `?filter%5Buser%5D=${subject}&filter%5Bstatus%5D=active&page%5Bfirst%5D=100`;
  const oauthPath = "/api/admin/v1/oauth2-sessions";
  const compatPath = "/api/admin/v1/compat-sessions";
  const userPath = `/api/admin/v1/users/${subject}/lock`;
  const synapsePath = "/_synapse/admin/v1/suspend/%40user-1%3Aatumplatform.com";
  const calls: string[] = [];
  const oauth = (id: string, finished_at: string | null = null) => ({
    id, type: "oauth2-session", attributes: { user_id: subject, finished_at,
      scope: id === first ? "openid urn:matrix:client:api:* urn:matrix:client:device:PHONE" : "openid" },
  });
  const legacy = (finished_at: string | null) => ({
    id: compat, type: "compat-session", attributes: { user_id: subject, device_id: "LEGACY", finished_at },
  });
  let oauthFinished = false;
  let compatFinished = false;
  let suspendConfirmed = false;
  const masFetch: typeof fetch = async (input, init) => {
    const url = new URL(String(input));
    if (url.pathname.endsWith("/.well-known/openid-configuration")) {
      assert.equal(url.origin, new URL(ISSUER).origin);
      return Response.json({ issuer: ISSUER, token_endpoint: `${ISSUER}oauth2/token` });
    }
    if (url.pathname === "/oauth2/token") {
      assert.equal(url.origin, new URL(ISSUER).origin);
      return Response.json({ access_token: "operator-fixture", token_type: "Bearer", expires_in: 60 });
    }
    assert.equal(url.origin, "https://admin.deletion.test");
    assert.equal(new Headers(init?.headers).get("authorization"), "Bearer operator-fixture");
    assert.equal(init?.redirect, "error");
    const path = `${init?.method} ${url.pathname}${url.search}`;
    calls.push(path);
    switch (path) {
      case `POST ${userPath}`:
        return Response.json({ data: { type: "user", id: subject, attributes: { locked_at: date, username: "user-1" } } });
      case "GET /api/admin/v1/site-config":
        return Response.json({ server_name: "atumplatform.com" });
      case `GET ${oauthPath}${query}`:
        // The transport reconstructs the cursor and never follows a returned URL.
        return Response.json(oauthFinished ? { data: [], links: {} }
          : { data: [oauth(first)], links: { next: "https://elsewhere.test/never-follow" } });
      case `GET ${oauthPath}${query}&page%5Bafter%5D=${first}`:
        return Response.json({ data: [oauth(second)], links: {} });
      case `GET ${compatPath}${query}`:
        return Response.json({ data: compatFinished ? [] : [legacy(null)], links: {} });
      case `POST ${oauthPath}/${first}/finish`:
        return Response.json({ data: oauth(first, date) });
      case `POST ${oauthPath}/${second}/finish`:
        oauthFinished = true;
        return Response.json({ data: oauth(second, date) });
      case `POST ${compatPath}/${compat}/finish`:
        compatFinished = true;
        return new Response(null, { status: 400 });
      case `GET ${compatPath}/${compat}`:
        return Response.json({ data: legacy(date) });
      default:
        assert.fail(`unexpected MAS admin call ${path}`);
    }
  };
  const synapseFetch: typeof fetch = async (input, init) => {
    assert.equal(String(input), `https://admin.deletion.test${synapsePath}`);
    assert.equal(init?.method, "PUT");
    assert.equal(init.redirect, "error");
    assert.equal(new Headers(init.headers).get("authorization"), "Bearer synapse-fixture");
    assert.deepEqual(JSON.parse(String(init.body)), { suspend: true });
    calls.push(`PUT ${synapsePath}`);
    return Response.json({ "user_@user-1:atumplatform.com_suspended": suspendConfirmed });
  };
  const mas = masAuthority({ issuer: ISSUER, nativeClientId: PHONE, adminBaseUrl: "https://admin.deletion.test/",
    introspectionClientId: "reader", introspectionClientSecret: "reader-fixture", operatorClientId: "operator",
    operatorClientSecret: "operator-fixture", accountDeletionSynapseAdminToken: "synapse-fixture",
  }, { pooledFetch: masFetch, freshFetch: masFetch, synapseFetch });
  await assert.rejects(mas.fenceAccount!(ISSUER, subject), /matrix_503/);
  // A refused Synapse confirmation still lets the MAS session drain finish.
  assert.deepEqual(calls.filter(call => call !== `PUT ${synapsePath}`), [
    `POST ${userPath}`, "GET /api/admin/v1/site-config", `GET ${oauthPath}${query}`,
    `GET ${oauthPath}${query}&page%5Bafter%5D=${first}`, `GET ${compatPath}${query}`,
    `POST ${oauthPath}/${first}/finish`, `POST ${oauthPath}/${second}/finish`,
    `POST ${compatPath}/${compat}/finish`, `GET ${compatPath}/${compat}`,
  ]);
  assert.equal(calls.filter(call => call === `PUT ${synapsePath}`).length, 1);
  calls.length = 0;
  suspendConfirmed = true;
  await mas.fenceAccount!(ISSUER, subject);
  assert.deepEqual(calls.slice().sort(), [
    `POST ${userPath}`, "GET /api/admin/v1/site-config", `GET ${oauthPath}${query}`, `GET ${compatPath}${query}`,
    `PUT ${synapsePath}`,
  ].sort());
});

// ── The public progress read ──────────────────────────────────────────────────────────
function progress(row: unknown, options: { enabled?: boolean; allowed?: boolean } = {}) {
  const calls: unknown[] = [];
  const consumed: [string, string][] = [];
  const handle = accountDeletionProgressHandler({
    rpc: async (name, args) => { calls.push([name, args]); return row; },
    enabled: () => options.enabled ?? true,
    consume: async (requestId, source) => { consumed.push([requestId, source]); return { allowed: options.allowed ?? true, retryAfterSeconds: 42 }; },
    source: () => "hashed-source",
  });
  return { handle, calls, consumed };
}
const progressRequest = (headers: Record<string, string> = { "atum-deletion-status": STATUS_TOKEN }) =>
  new Request(`https://api.atum.test/api/public/v1/account-deletion/${REQUEST_ID}`, { headers });
const stored = (name: string) => ({ tokenHash: sha(STATUS_TOKEN), ...fixture(name) });

test("progress answers the frozen fixtures for the right token", async () => {
  for (const name of ["progress-in-progress.response.json", "progress-completed.response.json"]) {
    const { handle, calls, consumed } = progress(stored(name));
    const response = await handle(progressRequest(), REQUEST_ID);
    assert.equal(response.status, 200);
    assert.equal(response.headers.get("cache-control"), "no-store");
    assert.equal(response.headers.get("referrer-policy"), "no-referrer");
    assert.equal(response.headers.get("access-control-allow-origin"), null);
    assert.deepEqual(await response.json(), fixture(name));
    assert.deepEqual(calls, [["account_deletion_progress", { p_request: REQUEST_ID }]]);
    assert.deepEqual(consumed, [[REQUEST_ID, "hashed-source"]]);
  }
});

test("a wrong token and an unknown request are the same 404", async () => {
  const other = "A".repeat(43);
  for (const [row, token] of [[stored("progress-completed.response.json"), other], [null, STATUS_TOKEN]] as const) {
    const response = await progress(row).handle(progressRequest({ "atum-deletion-status": token }), REQUEST_ID);
    assert.equal(response.status, 404);
    assert.deepEqual(await response.json(), { error: "matrix_404" });
  }
  for (const [headers, id] of [[{}, REQUEST_ID], [{ "atum-deletion-status": "short" }, REQUEST_ID],
    [{ "atum-deletion-status": STATUS_TOKEN }, REQUEST_ID.toUpperCase()]] as const) {
    const { handle, calls, consumed } = progress(stored("progress-completed.response.json"));
    assert.equal((await handle(progressRequest(headers as Record<string, string>), id)).status, 404);
    assert.equal(calls.length + consumed.length, 0, "a malformed read costs nothing");
  }
});

test("progress: rate limit, origin, switch, and no identity in the answer", async () => {
  const limited = await progress(stored("progress-completed.response.json"), { allowed: false }).handle(progressRequest(), REQUEST_ID);
  assert.equal(limited.status, 429);
  assert.equal(limited.headers.get("retry-after"), "42");
  assert.equal((await progress(null).handle(progressRequest({ "atum-deletion-status": STATUS_TOKEN, origin: "https://x.test" }),
    REQUEST_ID)).status, 403);
  assert.equal((await progress(null, { enabled: false }).handle(progressRequest(), REQUEST_ID)).status, 503);
  const leaky = { ...stored("progress-completed.response.json"), principal: "p", subject: "s" };
  const body = await (await progress(leaky).handle(progressRequest(), REQUEST_ID)).json();
  assert.deepEqual(Object.keys(body).sort(), ["completesBy", "state", "steps"]);
  const bad = { ...stored("progress-completed.response.json"), steps: [] };
  assert.equal((await progress(bad).handle(progressRequest(), REQUEST_ID)).status, 503);
});
