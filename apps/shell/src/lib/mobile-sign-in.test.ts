import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { APPLE_APP_SITE_ASSOCIATION_PATH, IOS_APP_LINK_CALLBACK_PREFIX, IOS_OAUTH_CALLBACK_PATH,
  appleAppSiteAssociation, iosAppLinkCallbackPage, iosOAuthCallbackPage, isMobileSignInDocument } from "./mobile-sign-in.ts";

// spec/mobile-native-api/v1 §3, §4: what the API host serves for the iPhone's sign-in.
type Fixture = { file: string; message: string; expect: "accept" | "reject"; value: any };
const root = new URL("../../../../spec/mobile-native-api/v1/", import.meta.url);
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as {
  routes: { callback: string; association: string }; fixtures: Omit<Fixture, "value">[];
};
const fixtures: Fixture[] = contract.fixtures.map((f) => ({ ...f, value: JSON.parse(readFileSync(new URL(f.file, root), "utf8")) }));
const of = (message: string) => fixtures.filter((f) => f.message === message);
const driveClient = JSON.parse(readFileSync(new URL(
  "../../../../spec/mobile-drive/v1/fixtures/client-registration.json", import.meta.url), "utf8")) as {
    redirect_uris: string[];
  };

test("the association file is the pack's accepted document, as JSON, with no redirect or cookie", async () => {
  const response = appleAppSiteAssociation();
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("content-type"), "application/json");
  assert.equal(response.headers.get("location"), null);
  assert.equal(response.headers.get("set-cookie"), null);
  const served = JSON.parse(await response.text());
  const documents = of("aasa.document");
  assert.ok(documents.some((f) => f.expect === "accept") && documents.some((f) => f.expect === "reject"));
  for (const f of documents) {
    if (f.expect === "accept") assert.deepEqual(served, {
      ...f.value,
      applinks: { ...f.value.applinks, details: f.value.applinks.details.map((detail: any) => ({
        ...detail, components: [...detail.components, { "/": `${IOS_APP_LINK_CALLBACK_PREFIX}*` }],
      })) },
    }, f.file);
    else assert.notDeepEqual(served, f.value, f.file);
  }
});

test("the association, all three grants' redirects and the served paths name the same callback", async () => {
  const served = JSON.parse(await appleAppSiteAssociation().text());
  assert.deepEqual(served.applinks.details.flatMap((d: { components: unknown[] }) => d.components), [
    { "/": IOS_OAUTH_CALLBACK_PATH }, { "/": `${IOS_APP_LINK_CALLBACK_PREFIX}*` },
  ]);
  assert.deepEqual(served.webcredentials.apps, served.applinks.details[0].appIDs);
  for (const f of of("ios.client_registration").filter((x) => x.expect === "accept"))
    for (const uri of f.value.redirect_uris) assert.equal(new URL(uri).pathname, IOS_OAUTH_CALLBACK_PATH, f.file);
  for (const uri of driveClient.redirect_uris)
    assert.equal(new URL(uri).pathname, IOS_OAUTH_CALLBACK_PATH, "mobile-drive client-registration.json");
  assert.equal(new URL(contract.routes.callback.replace(/^GET /, "")).pathname, IOS_OAUTH_CALLBACK_PATH);
  assert.equal(new URL(contract.routes.association.replace(/^GET /, "")).pathname, APPLE_APP_SITE_ASSOCIATION_PATH);
});

test("the callback page is static, bilingual, never cached, never referred and sets no cookie", async () => {
  const first = iosOAuthCallbackPage(), second = iosOAuthCallbackPage(), appLink = iosAppLinkCallbackPage();
  for (const response of [first, second, appLink]) {
    assert.equal(response.status, 200);
    assert.equal(response.headers.get("content-type"), "text/html; charset=utf-8");
    assert.equal(response.headers.get("cache-control"), "no-store");
    assert.equal(response.headers.get("referrer-policy"), "no-referrer");
    assert.equal(response.headers.get("set-cookie"), null);
    assert.equal(response.headers.get("location"), null);
  }
  const body = await first.text();
  assert.equal(body, await second.text());
  assert.equal(body, await appLink.text());
  assert.match(body, /Quay lại Atum/);
  assert.match(body, /Return to Atum/);
  // Nothing on the page loads or links anywhere that could carry the callback URL on.
  assert.doesNotMatch(body, /<script|\bsrc=|\bhref=|<form|<iframe|url\(/i);
  assert.match(first.headers.get("content-security-policy") ?? "", /default-src 'none'/);
});

test("only the association, OAuth callback and exact app-link nonce paths are sign-in documents", () => {
  const appLink = `${IOS_APP_LINK_CALLBACK_PREFIX}${"A".repeat(43)}`;
  assert.equal(isMobileSignInDocument(APPLE_APP_SITE_ASSOCIATION_PATH), true);
  assert.equal(isMobileSignInDocument(IOS_OAUTH_CALLBACK_PATH), true);
  assert.equal(isMobileSignInDocument(appLink), true);
  for (const near of [`${APPLE_APP_SITE_ASSOCIATION_PATH}/`, `${APPLE_APP_SITE_ASSOCIATION_PATH}.json`, "/.well-known/assetlinks.json",
    "/apple-app-site-association", `${IOS_OAUTH_CALLBACK_PATH}/`, `${IOS_OAUTH_CALLBACK_PATH}s`, `${IOS_OAUTH_CALLBACK_PATH}/extra`,
    "/oauth/ios", "/oauth/android/callback", "/OAUTH/IOS/CALLBACK", `/api${IOS_OAUTH_CALLBACK_PATH}`,
    IOS_APP_LINK_CALLBACK_PREFIX, `${appLink}/`, `${IOS_APP_LINK_CALLBACK_PREFIX}${"A".repeat(42)}`,
    `${IOS_APP_LINK_CALLBACK_PREFIX}${"A".repeat(44)}`, `${IOS_APP_LINK_CALLBACK_PREFIX}${"A".repeat(42)}%2F`, ""])
    assert.equal(isMobileSignInDocument(near), false, near);
});
