import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  accountRedirectTarget,
  DEFAULT_PUBLIC_SITE_ORIGIN,
  hostnamePolicy,
  isBrowserNavigation,
  publicSiteOrigin,
} from "./hostnames.ts";

const env = { ATUM_API_HOSTNAME: "api.atumplatform.com", ATUM_ACCOUNT_ORIGIN: "https://account.atumplatform.com/" };
const navigate = { "sec-fetch-dest": "document", "sec-fetch-mode": "navigate", accept: "text/html,*/*" };

function request(url: string, headers: Record<string, string> = {}, method = "GET") {
  return new Request(url, { method, headers });
}

const target = (url: string, headers: Record<string, string> = {}, method = "GET", policy: Record<string, string | undefined> = env) =>
  accountRedirectTarget(request(url, headers, method), policy)?.toString() ?? null;

describe("hostname policy", () => {
  it("uses the configured people-facing origin, with an owned-domain default", () => {
    assert.equal(publicSiteOrigin(env), "https://account.atumplatform.com");
    assert.equal(publicSiteOrigin({}), DEFAULT_PUBLIC_SITE_ORIGIN);
    assert.equal(publicSiteOrigin({ ATUM_ACCOUNT_ORIGIN: "http://atumplatform.com" }), DEFAULT_PUBLIC_SITE_ORIGIN);
    assert.equal(publicSiteOrigin({ ATUM_ACCOUNT_ORIGIN: "https://atumplatform.com/path" }), DEFAULT_PUBLIC_SITE_ORIGIN);
  });

  it("is disabled unless both names are configured and sane", () => {
    assert.equal(hostnamePolicy({}), null);
    assert.equal(hostnamePolicy({ ATUM_API_HOSTNAME: "api.atumplatform.com" }), null);
    assert.equal(hostnamePolicy({ ...env, ATUM_ACCOUNT_ORIGIN: "http://account.atumplatform.com" }), null);
    assert.equal(hostnamePolicy({ ...env, ATUM_ACCOUNT_ORIGIN: "https://account.atumplatform.com/login" }), null);
    assert.equal(hostnamePolicy({ ...env, ATUM_ACCOUNT_ORIGIN: "https://api.atumplatform.com" }), null);
    assert.deepEqual(hostnamePolicy(env), { apiHostname: "api.atumplatform.com", accountOrigin: "https://account.atumplatform.com" });
  });

  it("recognises a navigation by Fetch Metadata, then by Accept", () => {
    assert.equal(isBrowserNavigation(request("https://api.atumplatform.com/login", navigate)), true);
    assert.equal(isBrowserNavigation(request("https://api.atumplatform.com/login", { "sec-fetch-dest": "empty", accept: "text/html" })), false);
    assert.equal(isBrowserNavigation(request("https://api.atumplatform.com/login", { "sec-fetch-mode": "cors" })), false);
    assert.equal(isBrowserNavigation(request("https://api.atumplatform.com/login", { accept: "text/html;q=0.9,*/*" })), true);
    assert.equal(isBrowserNavigation(request("https://api.atumplatform.com/login", { accept: "application/json" })), false);
    assert.equal(isBrowserNavigation(request("https://api.atumplatform.com/login", { accept: "text/html" }, "POST")), false);
  });
});

describe("account redirect target", () => {
  it("moves a person off the API host, keeping path and query", () => {
    assert.equal(target("https://api.atumplatform.com/auth/desktop/abc?next=%2Fqr", navigate), "https://account.atumplatform.com/auth/desktop/abc?next=%2Fqr");
  });

  it("honours the edge's forwarded host", () => {
    assert.equal(
      target("http://localhost:3000/account?order=1", { ...navigate, "x-forwarded-host": "api.atumplatform.com, edge", host: "localhost:3000" }),
      "https://account.atumplatform.com/account?order=1",
    );
  });

  it("never redirects machines: API paths, fetches, webhooks, the Desktop's JSON calls", () => {
    assert.equal(target("https://api.atumplatform.com/api/desktop/v1/session", navigate), null);
    assert.equal(target("https://api.atumplatform.com/api/payments/payos/webhook", { accept: "*/*" }, "POST"), null);
    assert.equal(target("https://api.atumplatform.com/link/start", { accept: "application/json", "sec-fetch-dest": "empty" }), null);
  });

  it("keeps the iPhone's association file and callbacks on the API host, even for a navigation", () => {
    // mobile-native-api/1.3: Apple reads the file on api., and callback proof stays there.
    assert.equal(target("https://api.atumplatform.com/.well-known/apple-app-site-association", navigate), null);
    assert.equal(target("https://api.atumplatform.com/oauth/ios/callback?code=test-only&state=test-only", navigate), null);
    assert.equal(target(`https://api.atumplatform.com/atum/app-link/${"A".repeat(43)}?code=test-only&initiation_id=test-only`, navigate), null);
    // Only those exact paths: their neighbours still move.
    for (const path of ["/.well-known/apple-app-site-association/", "/.well-known/assetlinks.json", "/oauth/ios/callback/", "/oauth/ios/callbacks",
      "/atum/app-link/", `/atum/app-link/${"A".repeat(42)}`, `/atum/app-link/${"A".repeat(44)}`])
      assert.equal(target(`https://api.atumplatform.com${path}`, navigate), `https://account.atumplatform.com${path}`, path);
  });

  it("leaves the account host and the historical vercel.app host alone", () => {
    assert.equal(target("https://account.atumplatform.com/login", navigate), null);
    assert.equal(target("https://atum-shell-prod.vercel.app/login", navigate), null);
    assert.equal(target("https://api.atumplatform.com/login", navigate, "GET", {}), null);
  });
});

for (const path of ["/botatum_synthetic-marker/getMe", "/file/botatum_synthetic-marker/media/file"]) {
  it(`never copies bearer alias ${path} into an account redirect`, () => {
    assert.equal(target(`https://api.atumplatform.com${path}`, { accept: "text/html" }), null);
  });
}
