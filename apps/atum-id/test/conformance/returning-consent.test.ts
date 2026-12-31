import assert from "node:assert/strict";
import { test, type TestContext } from "node:test";
import { FixtureAuthority, hostedCopy, random } from "../../dist/index.js";
import { atumIdViews } from "../../dist/views/index.js";
import { driveAuthorizationFlow, extractInteractionForm, resolveOpTarget, type OpTarget } from "../helpers/op-target.ts";
import { rawHttpRequest } from "../helpers/synthetic-rp.ts";

const masSub = "synthetic-returning";
const boxes = (html: string) => [...html.matchAll(/<input type="checkbox" name="([^"]+)"[^>]*>/g)].map(m => m[1]);

async function open(target: OpTarget) {
  const flow = await driveAuthorizationFlow({ target, client: target.primaryClient, masSub, stopAtConsentPage: true });
  const page = flow.consentPageResponse!;
  const submit = (fields: Record<string, string | undefined>, origin = target.origin) => rawHttpRequest(flow.consentActionUrl!, {
    cookieJar: flow.cookieJar, method: "POST",
    headers: { origin, "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams(Object.entries(fields).filter((e): e is [string, string] => e[1] !== undefined)).toString(),
  });
  const callback = async (path: string) => {
    const res = await rawHttpRequest(new URL(path, target.origin).href, { cookieJar: flow.cookieJar });
    return new URL(res.header("location")!).searchParams;
  };
  return { flow, page, ...extractInteractionForm(page), boxes: boxes(page.body), submit, callback };
}
const decisions = async (target: OpTarget) =>
  JSON.parse(await target.control.dumpRedactedStorageAndLogs!())[0] as Record<string, unknown>[];

async function firstApproval(t: TestContext) {
  const target = await resolveOpTarget(t);
  const first = await open(target);
  return { target, first };
}

test("A native link to another client cannot reuse the first client's consent", async () => {
  const authority = new FixtureAuthority(["moon", "orbit"].map(client_id => ({
    client_id, app_id: client_id, status: "live", metadata_sha256: "a".repeat(64),
  })));
  const input = { verified_issuer: "https://mas.example/", verified_sub: masSub, ip_bucket: "test" };
  const interaction = random();
  const first = await authority.begin({ ...input, client: "moon", interaction });
  await authority.authorize({ client: "moon", interaction, decision: "approve", acknowledged: true,
    versions: first.versions, locale: "vi", copy_digest: hostedCopy.vi.digest });
  authority.pairs.set("orbit:" + first.principal, {
    sub: "ps_" + random(), atum_installation_id: crypto.randomUUID(), atum_link_state: "linked", atum_link_epoch: 1,
  });
  const second = await authority.begin({ ...input, client: "orbit", interaction: random() });
  assert.equal(second.needs_ack, false);
  assert.equal(second.link_state, "linked");
  const html = atumIdViews.consent({ ...second, action: "/decision", switchAction: "/switch", csrf: random() }, hostedCopy.vi);
  assert.deepEqual(boxes(html), ["app_connection_version"]);
});

test("First-time consent needs both unticked boxes, then a linked account confirms with none", async t => {
  const { target, first } = await firstApproval(t);
  assert.deepEqual(first.boxes, ["account_terms_version", "app_connection_version"]);
  assert.doesNotMatch(first.page.body, /<input[^>]*\schecked/);
  const approve = { ...first.fields, decision: "approve" };
  for (const missing of first.boxes)
    assert.equal((await first.submit({ ...approve, [missing!]: undefined })).status, 403, missing);
  assert.equal((await decisions(target)).length, 0);
  assert.equal((await first.submit(approve)).status, 303);

  // Terms are on record now, but this app is still not linked. Its own choice stays unticked.
  const pending = await open(target);
  assert.deepEqual(pending.boxes, ["app_connection_version"]);

  await target.control.setPrincipalAppLinkState!(masSub, target.primaryClient.clientId, "linked", 1);
  const linked = await open(target);
  assert.deepEqual(linked.boxes, []);
  assert.equal(linked.page.header("cache-control"), "no-store");
  assert.equal(linked.page.header("referrer-policy"), "same-origin");
  const csp = linked.page.header("content-security-policy")!;
  assert.match(csp, /^default-src 'none';/);
  assert.equal(csp.split("form-action ")[1],
    "'self' " + new URL(target.primaryClient.redirectUri).origin + " " + new URL(target.fakeMas.getIssuer()).origin);
  const returning = { ...linked.fields, decision: "approve" };
  assert.equal((await linked.submit(returning, "https://other.example")).status, 403);
  assert.equal((await linked.submit({ ...returning, copy_digest: "0".repeat(64) })).status, 409);
  assert.equal(linked.fields.app_connection_version, "1");
  assert.equal(linked.fields.account_terms_version, undefined);
  assert.equal((await linked.submit({ ...linked.fields, account_terms_version: "1", decision: "approve" })).status, 409);
  assert.equal((await linked.submit({ ...linked.fields, app_connection_version: undefined, decision: "approve" })).status, 403);
  assert.equal((await linked.submit({ ...linked.fields, app_connection_version: "2", decision: "approve" })).status, 409);
  const done = await linked.submit({ ...linked.fields, decision: "approve" });
  assert.equal(done.status, 303);
  assert.equal((await linked.submit({ ...linked.fields, decision: "approve" })).status, 400);
  assert.match((await linked.callback(done.header("location")!)).get("code")!, /^[\w-]{43}$/);
  const receipt = (await decisions(target)).at(-1)!;
  assert.equal(receipt.copy_digest, hostedCopy.vi.digest);
  assert.deepEqual(receipt.versions, { account_terms: 1, app_connection: 1 });
  assert.equal(receipt.acknowledged, false);
});

test("A linked account can switch language or cancel, and an unlinked one must tick again", async t => {
  const { target, first } = await firstApproval(t);
  await first.submit({ ...first.fields, decision: "approve" });
  const id = target.primaryClient.clientId;
  await target.control.setPrincipalAppLinkState!(masSub, id, "linked", 1);
  const linked = await open(target);
  const english = await rawHttpRequest(linked.page.url + "?lang=en", { cookieJar: linked.flow.cookieJar });
  const form = extractInteractionForm(english);
  assert.deepEqual(boxes(english.body), []);
  assert.equal(form.copyDigest, hostedCopy.en.digest);
  assert.notEqual(form.csrfToken, linked.csrfToken);
  assert.equal((await linked.submit({ ...linked.fields, decision: "approve" })).status, 403);
  const denied = await linked.submit({ ...form.fields, decision: "deny" });
  assert.equal((await linked.callback(denied.header("location")!)).get("error"), "access_denied");

  await target.control.setPrincipalAppLinkState!(masSub, id, "unlinked", 2);
  const reconnect = await open(target);
  assert.deepEqual(reconnect.boxes, ["app_connection_version"]);
  assert.doesNotMatch(reconnect.page.body, /<input[^>]*\schecked/);
  assert.equal((await reconnect.submit({ ...reconnect.fields, app_connection_version: undefined, decision: "approve" })).status, 403);
  assert.equal((await reconnect.submit({ ...reconnect.fields, decision: "approve" })).status, 303);
});
