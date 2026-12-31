import { createServer } from "node:https";
import { once } from "node:events";
import type { AddressInfo } from "node:net";
import { localTls } from "../../dist/harness/tls.js";
import assert from "node:assert/strict";
import { test } from "node:test";
import { chromium } from "@playwright/test";
import { resolveOpTarget } from "../helpers/op-target.ts";
import { hostedCopy } from "../../dist/index.js";

test("Chrome accepts signed root cookies, localized consent and both cross-origin form chains", async t => {
  // Node runs after hooks in registration order. Close Chrome before the TLS
  // fixtures so a speculative browser connection cannot block server.close().
  let browser: Awaited<ReturnType<typeof chromium.launch>> | undefined;
  t.after(async () => { await browser?.close(); });
  const target = await resolveOpTarget(t);
  // Interception alone misses the last hop of a 303 chain. Resolve both synthetic
  // HTTPS callback hosts directly to a loopback sink inside this browser only.
  const clients = [target.primaryClient, target.secondaryClient];
  const requests = clients.map(c => c.createAuthRequest(target.endpoints.authorize));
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
