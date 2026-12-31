import { createServer } from "node:https";
import { once } from "node:events";
import type { AddressInfo } from "node:net";
import { localTls } from "../../dist/harness/tls.js";
import assert from "node:assert/strict";
import { test, type TestContext } from "node:test";
import { chromium } from "@playwright/test";
import { resolveOpTarget } from "../helpers/op-target.ts";
import { hostedCopy } from "../../dist/index.js";
import { atumIdViews } from "../../dist/views/index.js";

async function launch(t: TestContext) {
  // Node runs after hooks in registration order. Close Chrome before the TLS
  // fixtures so a speculative browser connection cannot block server.close().
  let browser: Awaited<ReturnType<typeof chromium.launch>> | undefined;
  t.after(async () => { await browser?.close(); });
  const target = await resolveOpTarget(t);
  // Interception alone misses the last hop of a 303 chain. Resolve both synthetic
  // HTTPS callback hosts directly to a loopback sink inside this browser only.
  const clients = [target.primaryClient, target.secondaryClient];
  const sink = createServer(localTls(), (req, res) => {
    if (req.url?.startsWith("/auth/")) assert.equal(req.headers.referer, undefined);
    res.setHeader("content-type", "text/html");
    res.end("<title>Synthetic callback</title>");
  });
  sink.listen(0, "127.0.0.1");
  await once(sink, "listening");
  t.after(() => { sink.closeAllConnections(); sink.close(); });
  const port = (sink.address() as AddressInfo).port;
  const rules = clients.map(c => "MAP " + new URL(c.redirectUri).hostname + " 127.0.0.1:" + port);
  browser = await chromium.launch({ channel: process.env.ATUM_ID_BROWSER ?? "chrome",
    args: ["--no-proxy-server", "--host-resolver-rules=" + rules.join(",") + ",EXCLUDE 127.0.0.1,MAP * ~NOTFOUND"],
  });
  t.diagnostic("Browser " + browser.version());
  return { target, clients, browser };
}

test("Chrome accepts signed root cookies, localized consent and both cross-origin form chains", async t => {
  const { target, clients, browser } = await launch(t);
  const requests = clients.map(c => c.createAuthRequest(target.endpoints.authorize));
  const context = await browser.newContext({ ignoreHTTPSErrors: true, locale: "vi-VN" });
  const tabs = await Promise.all(requests.map(async request => {
    const page = await context.newPage();
    await page.goto(request.authorizeUrl);
    await page.waitForURL("**/consent");
    assert.equal(await page.locator("html").getAttribute("lang"), "vi");
    assert.equal(await page.locator('[name="copy_digest"]').inputValue(), hostedCopy.vi.digest);
    assert.equal(await page.locator('input:checked').count(), 0);
    return page;
  }));
  const cookies = async () => (await context.cookies(target.origin)).filter(c => c.name.startsWith("__Host-atum-id-"));
  const bindings = await cookies();
  assert.equal(bindings.length, 8);
  for (const c of bindings) {
    assert.match(c.name, /^__Host-atum-id-(interaction|resume)-[a-f0-9]{40}(\.sig)?$/);
    assert.ok(c.secure && c.httpOnly && c.path === "/" && c.sameSite === "Lax");
  }
  const first = tabs[0]!;
  await first.locator("a.language").click();
  await first.waitForURL("**/consent?lang=en");
  assert.equal(await first.locator('[name="copy_digest"]').inputValue(), hostedCopy.en.digest);
  await first.locator(".switch button").click();
  await first.waitForURL("**/consent");
  assert.equal(target.fakeMas.getMetrics().authorizeCalls.at(-1)?.prompt, "login");
  assert.equal(await first.locator('[name="copy_digest"]').inputValue(), hostedCopy.en.digest);
  await Promise.all(tabs.map(async (page, i) => {
    for (const box of await page.locator('input[type="checkbox"]').all()) await box.check();
    await page.locator('button[value="approve"]').click();
    await page.waitForURL(clients[i]!.redirectUri + "?**");
    const params = new URL(page.url()).searchParams;
    assert.equal(params.get("state"), requests[i]!.state);
    assert.equal(params.get("iss"), target.endpoints.issuer);
    assert.match(params.get("code")!, /^[\w-]{43}$/);
  }));
  assert.deepEqual((await cookies()).map(c => c.name).sort(), ["__Host-atum-id-session", "__Host-atum-id-session.sig"]);
});

test("Chrome requires both first-time ticks, then a linked account continues in one click", async t => {
  const { target, browser } = await launch(t);
  const client = target.primaryClient, masSub = "synthetic-returning";
  target.fakeMas.setDefaultSub(masSub);
  const context = await browser.newContext({ ignoreHTTPSErrors: true, locale: "vi-VN",
    viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true });
  const visit = async () => {
    const page = await context.newPage();
    const request = client.createAuthRequest(target.endpoints.authorize);
    await page.goto(request.authorizeUrl);
    await page.waitForURL("**/consent");
    return { page, request, boxes: page.locator('input[type="checkbox"]'), approve: page.locator('button[value="approve"]') };
  };
  const arrive = async ({ page, request }: Awaited<ReturnType<typeof visit>>) => {
    await page.waitForURL(client.redirectUri + "?**");
    const params = new URL(page.url()).searchParams;
    assert.equal(params.get("state"), request.state);
    return params;
  };

  const first = await visit();
  assert.equal(await first.boxes.count(), 2);
  assert.equal(await first.page.locator("input:checked").count(), 0);
  await first.approve.click();
  assert.match(first.page.url(), /\/consent$/);
  await first.boxes.first().check();
  await first.approve.click();
  assert.match(first.page.url(), /\/consent$/);
  assert.equal((await target.control.snapshotState!()).consentReceiptsCount, 0);
  const notes = first.page.locator("details.more").first();
  assert.equal(await notes.locator(".note").first().isVisible(), false);
  await notes.locator("summary").click();
  assert.equal(await notes.locator(".note").first().isVisible(), true);
  await first.boxes.last().check();
  await first.approve.click();
  assert.match((await arrive(first)).get("code")!, /^[\w-]{43}$/);

  await target.control.setPrincipalAppLinkState!(masSub, client.clientId, "linked", 1);
  const returning = await visit();
  assert.equal(await returning.boxes.count(), 0);
  await returning.approve.click();
  assert.match((await arrive(returning)).get("code")!, /^[\w-]{43}$/);
  const cancelled = await visit();
  await cancelled.page.locator('button[value="deny"]').click();
  assert.equal((await arrive(cancelled)).get("error"), "access_denied");

  await target.control.setPrincipalAppLinkState!(masSub, client.clientId, "unlinked", 2);
  const reconnect = await visit();
  assert.equal(await reconnect.boxes.count(), 1);
  assert.equal(await reconnect.boxes.first().isChecked(), false);
});

test("Chrome fits both first-time choices and the buttons on one phone screen", async t => {
  const { target, browser } = await launch(t);
  const context = await browser.newContext({ ignoreHTTPSErrors: true, viewport: { width: 390, height: 844 }, isMobile: true });
  const page = await context.newPage();
  for (const locale of ["vi", "en"] as const) {
    const body = atumIdViews.consent({ action: "/", switchAction: "/", csrf: "x", account_label: "TEST_ONLY_handle",
      app_label: "Moon", needs_ack: true, link_state: "never_linked" }, hostedCopy[locale]);
    // Real stylesheet from the OP, with only this preview document substituted.
    await page.route("**/layout-preview", route => route.fulfill({ contentType: "text/html; charset=utf-8", body }));
    await page.setViewportSize({ width: 390, height: 844 });
    await page.goto(target.origin + "/layout-preview");
    const bottom = await page.locator(".actions").evaluate(e => e.getBoundingClientRect().bottom);
    t.diagnostic(locale + " buttons end at " + Math.round(bottom) + "px of 844");
    assert.ok(bottom <= 844, locale + " buttons end at " + bottom);
    await page.setViewportSize({ width: 320, height: 568 });
    assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= 320), locale + " overflows at 320px");
    await page.unroute("**/layout-preview");
  }
});
