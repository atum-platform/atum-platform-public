import assert from "node:assert/strict";
import { test } from "node:test";
import { matrixBrowserConfig, matrixBrowserHeaders, matrixBrowserPreflight, matrixBrowserResourceAllowed,
  matrixBrowserUnavailable, type MatrixBrowserConfig } from "./matrix-browser-policy.ts";
import { FIRST_PARTY_CLIENT_IDS } from "./first-party-clients.ts";

const native = { nativeClientId: "native", introspectionClientId: "reader", operatorClientId: "operator" };
const env = {
  ATUM_MATRIX_DOMAIN_ENABLED: "true",
  ATUM_MATRIX_BROWSER_CLIENT_ID: "browser-domain",
  ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID: "browser-matrix",
  ATUM_MATRIX_DRIVE_COMPANION_CLIENT_ID: "drive-companion",
  ATUM_MATRIX_BROWSER_ORIGINS: '["https://web.atum.test","https://phone.atum.test:8443"]',
};
const configured = (): MatrixBrowserConfig => matrixBrowserConfig(env, native)!;
const request = (origin?: string, method = "GET") => new Request("https://api.atum.test/api/matrix/web/v1/me", {
  method, headers: origin === undefined ? {} : { origin },
});

test("browser policy is off unless the Matrix domain and both browser settings are configured", () => {
  assert.equal(matrixBrowserConfig({ ATUM_MATRIX_BROWSER_CLIENT_ID: "bad" }, native), null);
  assert.equal(matrixBrowserConfig({ ATUM_MATRIX_DOMAIN_ENABLED: "true" }, native), null);
  assert.equal(matrixBrowserConfig({ ATUM_MATRIX_DOMAIN_ENABLED: "true", ATUM_MATRIX_BROWSER_CLIENT_ID: "", ATUM_MATRIX_BROWSER_ORIGINS: "" }, native), null);
  assert.equal(matrixBrowserConfig({ ATUM_MATRIX_DOMAIN_ENABLED: "true", ATUM_MATRIX_BROWSER_ORIGINS: "[]" }, native), null);
  assert.throws(() => matrixBrowserConfig({ ATUM_MATRIX_DOMAIN_ENABLED: "true", ATUM_MATRIX_BROWSER_CLIENT_ID: "browser" }, native));
  assert.throws(() => matrixBrowserConfig({ ATUM_MATRIX_DOMAIN_ENABLED: "true", ATUM_MATRIX_BROWSER_ORIGINS: '["https://web.atum.test"]' }, native));

  assert.deepEqual(configured(), { clientId: "browser-domain", origins: ["https://web.atum.test", "https://phone.atum.test:8443"] });
});

test("browser config rejects malformed origins and every client-id confusion", () => {
  for (const origins of ["", "null", "{}", '[null]', '["https://web.atum.test/"]', '["https://web.atum.test/path"]',
    '["http://web.atum.test"]', '["https://user:pass@web.atum.test"]', '["https://web.atum.test?q"]',
    '["https://web.atum.test#fragment"]', '["https://*.atum.test"]', '["https://web.atum.test","https://web.atum.test"]',
    '["https://web.atum.test:443"]', JSON.stringify(Array.from({ length: 33 }, (_, index) => `https://a${index}.atum.test`)),
    JSON.stringify([`https://${"a".repeat(4090)}.test`])]) {
    assert.throws(() => matrixBrowserConfig({ ...env, ATUM_MATRIX_BROWSER_ORIGINS: origins }, native), origins);
  }
  for (const id of ["", " browser-domain", "browser-domain ", "browser\n-domain", "browser\0domain", "b".repeat(1025)])
    assert.throws(() => matrixBrowserConfig({ ...env, ATUM_MATRIX_BROWSER_CLIENT_ID: id }, native), JSON.stringify(id));
  for (const key of ["ATUM_MATRIX_BROWSER_CLIENT_ID", "ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID", "ATUM_MATRIX_DRIVE_COMPANION_CLIENT_ID"] as const)
    assert.throws(() => matrixBrowserConfig({ ...env, [key]: "native" }, native), key);
  for (const [left, right] of [["ATUM_MATRIX_BROWSER_CLIENT_ID", "ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID"],
    ["ATUM_MATRIX_BROWSER_CLIENT_ID", "ATUM_MATRIX_DRIVE_COMPANION_CLIENT_ID"],
    ["ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID", "ATUM_MATRIX_DRIVE_COMPANION_CLIENT_ID"]] as const)
    assert.throws(() => matrixBrowserConfig({ ...env, [right]: env[left] }, native), `${left} and ${right}`);
  for (const key of ["ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID", "ATUM_MATRIX_DRIVE_COMPANION_CLIENT_ID"] as const)
    assert.throws(() => matrixBrowserConfig({ ...env, [key]: undefined }, native), key);
  // Cross-role first-party IDs are rejected even when native/iOS sibling env vars are unset.
  assert.equal(
    matrixBrowserConfig({ ...env, ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID: FIRST_PARTY_CLIENT_IDS.browser_combined }, native)?.combinedClientId,
    FIRST_PARTY_CLIENT_IDS.browser_combined,
  );
  assert.equal(
    matrixBrowserConfig({ ...env, ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID: "01J00000000000000000000WEB" }, native)?.combinedClientId,
    "01J00000000000000000000WEB",
  );
  for (const wrongId of [FIRST_PARTY_CLIENT_IDS.mac_combined, FIRST_PARTY_CLIENT_IDS.ios_combined, FIRST_PARTY_CLIENT_IDS.mac_domain, FIRST_PARTY_CLIENT_IDS.browser_domain, FIRST_PARTY_CLIENT_IDS.admin_account]) {
    assert.throws(() => matrixBrowserConfig({ ...env, ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID: wrongId }, native), wrongId);
  }
  for (const wrongId of [FIRST_PARTY_CLIENT_IDS.mac_domain, FIRST_PARTY_CLIENT_IDS.ios_domain, FIRST_PARTY_CLIENT_IDS.mac_combined, FIRST_PARTY_CLIENT_IDS.browser_combined]) {
    assert.throws(() => matrixBrowserConfig({ ...env, ATUM_MATRIX_BROWSER_CLIENT_ID: wrongId }, native), wrongId);
  }
});

test("allowed origins receive exact CORS headers and foreign origins receive none", () => {
  const config = configured();
  const headers = matrixBrowserHeaders(request("https://web.atum.test"), config);
  assert.ok(headers);
  assert.equal(headers.get("access-control-allow-origin"), "https://web.atum.test");
  assert.equal(headers.get("access-control-allow-credentials"), null);
  assert.equal(headers.get("cache-control"), "no-store");
  assert.equal(headers.get("content-type"), "application/json");
  assert.equal(headers.get("x-content-type-options"), "nosniff");
  assert.equal(headers.get("referrer-policy"), "no-referrer");
  assert.equal(headers.get("vary"), "Origin");
  for (const origin of [undefined, "https://evil.atum.test", "https://web.atum.test/"])
    assert.equal(matrixBrowserHeaders(request(origin), config), null, String(origin));
});

test("preflight and unavailable responses preserve redaction and do not grant foreign CORS", async () => {
  const config = configured();
  const allowed = matrixBrowserPreflight(request("https://phone.atum.test:8443", "OPTIONS"), config);
  assert.equal(allowed.status, 204);
  assert.equal(allowed.headers.get("access-control-allow-origin"), "https://phone.atum.test:8443");
  assert.equal(allowed.headers.get("access-control-allow-methods"), "GET, POST, DELETE");
  assert.equal(allowed.headers.get("access-control-allow-headers"), "authorization, content-type");
  assert.equal(allowed.headers.get("access-control-max-age"), "600");
  assert.equal(allowed.headers.get("vary"), "Origin");

  for (const denied of [matrixBrowserPreflight(request("https://evil.atum.test", "OPTIONS"), config),
    matrixBrowserPreflight(request("https://web.atum.test"), config)]) assert.equal(denied.status, 403);
  const foreign = matrixBrowserPreflight(request("https://evil.atum.test", "OPTIONS"), config);
  assert.equal(await foreign.text(), '{"error":"matrix_403"}');
  assert.equal(foreign.headers.get("access-control-allow-origin"), null);
  assert.equal(foreign.headers.get("vary"), "Origin");
  const unavailable = matrixBrowserUnavailable();
  assert.equal(unavailable.status, 503);
  assert.equal(await unavailable.text(), '{"error":"matrix_503"}');
  assert.equal(unavailable.headers.get("access-control-allow-origin"), null);
  assert.equal(unavailable.headers.get("vary"), "Origin");
});

test("browser resource policy admits only the five explicitly exposed operations", () => {
  for (const [resource, method] of [["me", "GET"], ["assistant", "POST"], ["agents", "GET"], ["wallet", "GET"], ["wallet-history", "GET"]] as const)
    assert.equal(matrixBrowserResourceAllowed(resource, method), true, `${method} ${resource}`);
  for (const [resource, method] of [["me", "POST"], ["assistant", "GET"], ["agents", "POST"], ["wallet", "DELETE"],
    ["executor", "POST"], ["invocation", "POST"], ["pets", "GET"], [{ kind: "agent", action: "pet" }, "GET"],
    [{ kind: "work", action: "pet" }, "GET"], [{ kind: "work", action: "pet" }, "PUT"],
    [{ kind: "work", action: "pets" }, "GET"], [{ kind: "work", action: "pets-visit" }, "POST"],
    [{ kind: "pets", action: "work_selection" }, "GET"], ["createagents", "POST"],
    [{ kind: "audience", action: "preview" }, "GET"],
    [{ kind: "audience", action: "approve" }, "POST"], ["wallet-history", "get"]] as const)
    assert.equal(matrixBrowserResourceAllowed(resource, method), false, `${method} ${String(resource)}`);
});
