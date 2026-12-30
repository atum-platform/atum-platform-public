import test from "node:test";
import assert from "node:assert/strict";
import {
  NO_STORE_HEADERS,
  NO_STORE_JSON_HEADERS,
  NO_STORE_REFERRER_HEADERS,
  REFUSED_BOUNDARY_HEADERS,
  REFUSED_DOMAIN_HEADERS,
  UUID_LOWER_RE,
  UUID_RE,
  UUID_V15_RE,
  asPlainObject,
  assertNoForbiddenHeaders,
  bearerToken,
  exactKeys,
  findForbiddenHeader,
  hasJsonContentType,
  isLowerUuid,
  isPlainObject,
  isUuid,
  noStoreJson,
  onlyAllowedKeys,
  resolveMatrixTransport,
  validIntrospectedAccessToken,
} from "./http-guards.ts";

test("validates UUID variants strictly", () => {
  const lower = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
  const upper = lower.toUpperCase();
  const zero = "00000000-0000-0000-0000-000000000000";
  assert.equal(UUID_RE.test(lower), true);
  assert.equal(UUID_RE.test(upper), true);
  assert.equal(UUID_LOWER_RE.test(lower), true);
  assert.equal(UUID_LOWER_RE.test(upper), false);
  assert.equal(UUID_V15_RE.test(lower), true);
  assert.equal(UUID_V15_RE.test(zero), false);
  assert.equal(isUuid(upper), true);
  assert.equal(isLowerUuid(lower), true);
  assert.equal(isLowerUuid(upper), false);
  assert.equal(isUuid(null), false);
});

test("detects forbidden headers and throws via assertNoForbiddenHeaders", () => {
  const clean = new Headers({ authorization: "Bearer abc" });
  assert.equal(findForbiddenHeader(clean), null);
  assert.doesNotThrow(() => assertNoForbiddenHeaders(clean, () => { throw new Error("nope"); }));

  const bad = new Headers({ "x-atum-principal": "spoof" });
  assert.equal(findForbiddenHeader(bad, REFUSED_DOMAIN_HEADERS), "x-atum-principal");
  assert.equal(findForbiddenHeader(bad, REFUSED_BOUNDARY_HEADERS), "x-atum-principal");
  assert.throws(
    () => assertNoForbiddenHeaders(bad, (h) => { throw new Error(`refused:${h}`); }),
    /refused:x-atum-principal/,
  );
});

test("checks plain objects, exactKeys, and onlyAllowedKeys", () => {
  assert.equal(isPlainObject({}), true);
  assert.equal(isPlainObject(null), false);
  assert.equal(isPlainObject([]), false);
  assert.equal(isPlainObject("x"), false);
  assert.deepEqual(asPlainObject({ a: 1 }), { a: 1 });
  assert.equal(asPlainObject([]), null);

  assert.equal(exactKeys({ a: 1, b: 2 }, ["a"], ["b", "c"]), true);
  assert.equal(exactKeys({ a: 1 }, ["a", "b"]), false);
  assert.equal(exactKeys({ a: 1, extra: 2 }, ["a"]), false);
  assert.equal(onlyAllowedKeys({ a: 1 }, ["a", "b"]), true);
  assert.equal(onlyAllowedKeys({ a: 1, c: 2 }, ["a", "b"]), false);
});

test("parses bearer tokens, JSON content type, introspected access tokens, transport, and no-store JSON responses", async () => {
  assert.equal(bearerToken(new Request("https://x.test", { headers: { authorization: "Bearer tok_1" } })), "tok_1");
  assert.equal(bearerToken(new Request("https://x.test", { headers: { authorization: "Bearer a b" } })), null);
  assert.equal(bearerToken(new Request("https://x.test", { headers: { authorization: `Bearer ${"a".repeat(20)}` } }), 10), null);

  assert.equal(hasJsonContentType(new Request("https://x.test", { headers: { "content-type": "application/json; charset=utf-8" } })), true);
  assert.equal(hasJsonContentType(new Request("https://x.test", { headers: { "content-type": "text/plain" } })), false);

  const nowSec = 1_700_000_000;
  const goodToken = {
    active: true,
    token_type: "access_token",
    client_id: "mac",
    sub: "sub-1",
    exp: nowSec + 60,
    nbf: nowSec - 1,
    iss: "https://auth.example",
  };
  assert.ok(validIntrospectedAccessToken(goodToken, "https://auth.example", nowSec));
  assert.equal(validIntrospectedAccessToken({ ...goodToken, active: false }, "https://auth.example", nowSec), null);
  assert.equal(validIntrospectedAccessToken({ ...goodToken, exp: nowSec }, "https://auth.example", nowSec), null);
  assert.equal(validIntrospectedAccessToken({ ...goodToken, iss: "https://other.example" }, "https://auth.example", nowSec), null);

  const cfg = { nativeClientId: "mac", iosDomainClientId: "ios-d", iosCombinedClientId: "ios-c", macCombinedClientId: "mac-c" };
  assert.equal(resolveMatrixTransport(cfg, "ios-d"), "ios");
  assert.equal(resolveMatrixTransport(cfg, "ios-c"), "ios");
  assert.equal(resolveMatrixTransport(cfg, "mac"), "desktop");
  assert.equal(resolveMatrixTransport(cfg, "mac-c"), "desktop");
  assert.equal(resolveMatrixTransport(cfg, "other"), null);

  const res = noStoreJson({ ok: true }, 201, NO_STORE_REFERRER_HEADERS);
  assert.equal(res.status, 201);
  assert.equal(res.headers.get("cache-control"), "no-store");
  assert.equal(res.headers.get("referrer-policy"), "no-referrer");
  assert.equal(NO_STORE_HEADERS["Cache-Control"], "no-store");
  assert.equal(NO_STORE_JSON_HEADERS["Content-Type"], "application/json");
  assert.deepEqual(await res.json(), { ok: true });
});
