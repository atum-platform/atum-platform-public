import assert from "node:assert/strict";

// Run against a leased production build with the documented synthetic config.
// This probe has no token or provider credential and must stay on loopback.
const base = new URL(process.argv[2] ?? "http://127.0.0.1:23116");
assert.equal(base.protocol, "http:"); assert.equal(base.hostname, "127.0.0.1");
assert.equal(base.username, ""); assert.equal(base.password, "");
const origin = "https://web.atum.test";
const send = (path, method, headers) => fetch(new URL(path, base), { method, headers,
  redirect: "manual", signal: AbortSignal.timeout(5000) });
let checks = 0;
for (const path of ["me", "assistant", "agents", "wallet", "wallet/history"]) {
  const route = `/api/matrix/web/v1/${path}`;
  const preflight = await send(route, "OPTIONS", { origin,
    "access-control-request-method": path === "assistant" ? "POST" : "GET",
    "access-control-request-headers": "authorization,content-type" });
  assert.equal(preflight.status, 204, `${path} preflight`);
  assert.equal(preflight.headers.get("access-control-allow-origin"), origin);
  assert.equal(preflight.headers.get("access-control-allow-methods"), "GET, POST, DELETE");
  assert.equal(preflight.headers.get("access-control-allow-headers"), "authorization, content-type");
  assert.equal(preflight.headers.get("access-control-max-age"), "600");
  assert.equal(await preflight.text(), ""); checks++;

  for (const refusedOrigin of [undefined, "https://evil.atum.test"]) {
    const response = await send(route, "OPTIONS", refusedOrigin ? { origin: refusedOrigin } : {});
    assert.equal(response.status, 403, `${path} foreign/missing origin`);
    assert.equal(response.headers.get("access-control-allow-origin"), null);
    // Next also varies its own routing headers; Origin must remain present once.
    assert.equal(response.headers.get("vary")?.split(",").filter(value => value.trim().toLowerCase() === "origin").length, 1);
    assert.deepEqual(await response.json(), { error: "matrix_403" }); checks++;
  }
  const cookieOnly = await send(route, path === "assistant" ? "POST" : "GET", { origin, cookie: "legacy=forged" });
  assert.equal(cookieOnly.status, 401, `${path} cookie cannot authenticate`);
  assert.equal(cookieOnly.headers.get("access-control-allow-origin"), origin);
  assert.equal(cookieOnly.headers.get("set-cookie"), null);
  assert.equal(cookieOnly.headers.get("access-control-allow-credentials"), null);
  assert.equal(cookieOnly.headers.get("cache-control"), "no-store");
  assert.deepEqual(await cookieOnly.json(), { error: "matrix_401" }); checks++;

  const unsupported = await send(route, "PUT", { origin });
  assert.equal(unsupported.status, 404, `${path} unsupported verb`);
  assert.equal(unsupported.headers.get("access-control-allow-origin"), origin);
  assert.deepEqual(await unsupported.json(), { error: "matrix_404" }); checks++;
}
const native = await send("/api/matrix/v1/me", "GET", { origin });
assert.equal(native.status, 403); assert.equal(native.headers.get("access-control-allow-origin"), null);
assert.deepEqual(await native.json(), { error: "matrix_403" }); checks++;
console.log(`Matrix browser production route proof passed ${checks} checks; no bearer or provider call was made.`);
