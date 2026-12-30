import { execFileSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { createClient } from "@supabase/supabase-js";
import { expect, test, type Page } from "@playwright/test";

const appId = "00000000-0000-4000-8000-000000000002";
const appVersionId = "59000000-0000-4000-8000-000000000011";
const credentialId = "59000000-0000-4000-8000-000000000012";
const moonCredential = "moon-claim-browser-e2e-credential";
const returnUri = "https://moon.example.test/atum/linked";
const testPassword = "Atum-test-claim-2026!";
const shellPort = process.env.ATUM_E2E_SHELL_PORT || "3012";
const localRedemptionUri = `http://127.0.0.1:${shellPort}/link/claim`;

type CreatedClaim = {
  claim_id: string;
  claim_token: string;
  redemption_uri: string;
  externalAccountRef: string;
};

function serviceClient() {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const key = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!url || !key) throw new Error("Claim E2E requires the local Supabase service environment");
  return createClient(url, key, { auth: { autoRefreshToken: false, persistSession: false } });
}

function provisionMoonClaims() {
  const dbUrl = process.env.SUPABASE_DB_URL;
  if (!dbUrl) throw new Error("Claim E2E requires the local Supabase database URL");
  execFileSync("psql", [dbUrl, "-v", "ON_ERROR_STOP=1", "-X", "-q", "-c", `
    insert into atum.app_versions (
      id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
      manifest_digest, config_digest, status, conformance_status,
      conformance_evidence_digest, conformance_checked_at, approved_at
    ) values (
      '${appVersionId}', '${appId}', 'claims-browser-e2e-1', 'remote',
      'https://moon.example.test/atum', 1, '${"1".repeat(64)}', '${"2".repeat(64)}',
      'approved', 'passed', '${"3".repeat(64)}', '2026-08-22T00:00:00Z', '2026-08-22T00:00:00Z'
    ) on conflict (id) do update set
      app_id = excluded.app_id,
      version = excluded.version,
      runtime_kind = excluded.runtime_kind,
      runtime_base_url = excluded.runtime_base_url,
      protocol_version = excluded.protocol_version,
      manifest_digest = excluded.manifest_digest,
      config_digest = excluded.config_digest,
      status = excluded.status,
      conformance_status = excluded.conformance_status,
      conformance_evidence_digest = excluded.conformance_evidence_digest,
      conformance_checked_at = excluded.conformance_checked_at,
      approved_at = excluded.approved_at;
    update atum.apps set active_version_id = '${appVersionId}', status = 'active' where id = '${appId}';
    insert into atum.app_service_credentials (id, app_id, direction, secret_hash, scopes)
    values (
      '${credentialId}', '${appId}', 'app_to_platform',
      '${createHash("sha256").update(moonCredential).digest("hex")}',
      array['identity.claim.create', 'identity.claim.revoke']::text[]
    ) on conflict (id) do update set
      app_id = excluded.app_id,
      direction = excluded.direction,
      secret_hash = excluded.secret_hash,
      scopes = excluded.scopes,
      revoked_at = null;
    insert into atum.app_claim_return_uris (app_id, app_version_id, return_uri)
    values ('${appId}', '${appVersionId}', '${returnUri}') on conflict do nothing;
  `], { stdio: "pipe" });
}

function queryDatabase(sql: string) {
  const dbUrl = process.env.SUPABASE_DB_URL;
  if (!dbUrl) throw new Error("Claim E2E requires the local Supabase database URL");
  return execFileSync("psql", [dbUrl, "-X", "-t", "-A", "-v", "ON_ERROR_STOP=1", "-c", sql], {
    encoding: "utf8",
  }).trim();
}

async function createUser(label: string) {
  const nonce = randomUUID();
  const email = `atum-claim-${label}-${nonce}@example.test`;
  const { data, error } = await serviceClient().auth.admin.createUser({
    email,
    password: testPassword,
    email_confirm: true,
    user_metadata: { display_name: `Moon claim ${label}` },
  });
  if (error) throw error;
  return { id: data.user.id, email };
}

async function createMoonClaim(page: Page): Promise<CreatedClaim> {
  const externalAccountRef = Buffer.from(createHash("sha256").update(randomUUID()).digest()).toString("base64url");
  const response = await page.request.post("/api/platform/identity/claims", {
    headers: { authorization: `Bearer ${moonCredential}` },
    data: {
      profile: "atum.claims/1",
      external_account_ref_hash: externalAccountRef,
      idempotency_key: `moon-e2e-${randomUUID()}`,
      ttl_seconds: 900,
      return_uri: returnUri,
    },
  });
  expect(response.status()).toBe(201);
  const created = await response.json() as Omit<CreatedClaim, "externalAccountRef">;
  expect(created.redemption_uri).toBe("https://atum.example.test/link/claim");
  return { ...created, externalAccountRef };
}

async function signIn(page: Page, email: string) {
  await expect(page).toHaveURL(/\/login(?:\?|$)/u);
  // The login controls become enabled only after hydration attaches handlers.
  await page.getByRole("button", { name: "English", exact: true }).click();
  await expect(page.getByRole("button", { name: "Tiếng Việt", exact: true })).toBeVisible();
  await page.evaluate(() => window.localStorage.setItem("atum.locale", "en"));
  await page.getByRole("textbox", { name: "Email" }).fill(email);
  await page.getByLabel("Password").fill(testPassword);
  await page.getByRole("button", { name: "Sign in", exact: true }).click();
}

function claimEvidence(claim: CreatedClaim) {
  return JSON.parse(queryDatabase(`
    select jsonb_build_object(
      'claim_status', candidate.status,
      'redeemed_user_id', candidate.redeemed_user_id,
      'installation_id', candidate.installation_id,
      'link_id', candidate.link_id,
      'links', (select count(*) from atum.app_account_links link
        where link.app_id = candidate.app_id and link.authority_state = 'active'
          and link.external_account_ref = '${claim.externalAccountRef}'),
      'outbox', (select count(*) from atum.app_claim_lifecycle_outbox event
        where event.claim_id = candidate.id and event.event_type = 'claim.redeemed'
          and event.wire_profile = 'atum.app-lifecycle/2'
          and event.installation_id = candidate.installation_id and event.link_epoch = 1),
      'pending_outbox', (select count(*) from atum.app_claim_lifecycle_outbox event
        where event.claim_id = candidate.id and event.delivered_at is null
          and event.dead_lettered_at is null),
      'payloads', (select jsonb_agg(event.payload) from atum.app_claim_lifecycle_outbox event
        where event.claim_id = candidate.id)
    ) from atum.app_claims candidate where candidate.id = '${claim.claim_id}'
  `)) as Record<string, unknown>;
}

test.beforeEach(() => provisionMoonClaims());

test("a signed-out Moon user survives navigation and session loss, then links with its lifecycle event undelivered", async ({ page }) => {
  const user = await createUser("continuation");
  const claim = await createMoonClaim(page);
  const networkUrls: string[] = [];
  page.on("request", (request) => networkUrls.push(request.url()));
  const inspectResponse = page.waitForResponse((response) =>
    new URL(response.url()).pathname === "/api/identity/claims/inspect");
  await page.addInitScript(() => window.localStorage.setItem("atum.locale", "en"));
  const documentResponse = await page.goto(`${localRedemptionUri}#${claim.claim_token}`);

  // Next's development server replaces configured no-store with its stricter
  // revalidation response. Unit/config coverage pins production to no-store.
  expect(documentResponse?.headers()["cache-control"]).toMatch(/no-store|no-cache/u);
  expect(documentResponse?.headers()["referrer-policy"]).toBe("no-referrer");
  expect(documentResponse?.headers()["content-security-policy"]).toBe("frame-ancestors 'none'");
  expect(documentResponse?.headers()["x-frame-options"]).toBe("DENY");
  await expect(page).toHaveURL(localRedemptionUri);
  const inspected = await inspectResponse;
  expect(inspected.status()).toBe(200);
  expect(inspected.headers()["cache-control"]).toBe("private, no-store");
  expect(inspected.headers()["referrer-policy"]).toBe("no-referrer");
  await expect(page.getByText("Connect your Moon account to Atum?")).toBeVisible();
  // Requests cannot contain fragments by browser definition; this catches an
  // application regression that copies the token into a path or query string.
  expect(networkUrls.every((url) => !url.includes(claim.claim_token))).toBe(true);
  const browserState = await page.evaluate((token) => ({
    href: window.location.href,
    local: Object.entries(window.localStorage),
    session: Object.entries(window.sessionStorage),
    bodyContainsToken: document.body.textContent?.includes(token) ?? false,
  }), claim.claim_token);
  expect(JSON.stringify(browserState)).not.toContain(claim.claim_token);
  expect((await page.context().cookies()).some(({ name }) => name === "atum_claim_binding")).toBe(true);

  await page.getByRole("link", { name: "Sign in to continue" }).click();
  await expect(page).toHaveURL(/\/login\?next=%2Flink%2Fclaim$/);
  await page.goBack();
  await expect(page).toHaveURL(localRedemptionUri);
  await expect(page.getByRole("link", { name: "Sign in to continue" })).toBeVisible();
  await page.getByRole("link", { name: "Sign in to continue" }).click();
  await signIn(page, user.email);
  await expect(page).toHaveURL(localRedemptionUri);
  await expect(page.getByRole("button", { name: "Connect", exact: true })).toBeVisible();

  const sessionCookies = (await page.context().cookies())
    .filter(({ name }) => name !== "atum_claim_binding");
  for (const cookie of sessionCookies) {
    await page.context().clearCookies({ name: cookie.name, domain: cookie.domain, path: cookie.path });
  }
  await page.evaluate(() => {
    for (const key of Object.keys(window.localStorage)) {
      if (key.startsWith("sb-")) window.localStorage.removeItem(key);
    }
  });
  await page.reload();
  await expect(page.getByRole("link", { name: "Sign in to continue" })).toBeVisible();
  expect(await page.evaluate(() => window.sessionStorage.getItem("atum.claim.resume.v1"))).toContain(claim.claim_id);

  await page.getByRole("link", { name: "Sign in to continue" }).click();
  await signIn(page, user.email);
  await expect(page).toHaveURL(localRedemptionUri);
  await expect(page.getByRole("button", { name: "Connect", exact: true })).toBeVisible();
  let redeemRequests = 0;
  let redeemResponseHeaders: Record<string, string> | null = null;
  const returnRequestHeaders: Record<string, string>[] = [];
  await page.route(returnUri, async (route) => {
    returnRequestHeaders.push(route.request().headers());
    await route.fulfill({ status: 200, contentType: "text/html", body: "<main>Moon return received</main>" });
  });
  page.on("request", (request) => {
    if (new URL(request.url()).pathname === "/api/identity/claims/redeem") redeemRequests += 1;
  });
  page.on("response", (response) => {
    if (new URL(response.url()).pathname === "/api/identity/claims/redeem" && response.ok()) {
      redeemResponseHeaders = response.headers();
    }
  });
  await page.getByRole("button", { name: "Connect", exact: true }).dblclick();
  await expect(page).toHaveURL(returnUri);
  await expect(page.getByText("Moon return received")).toBeVisible();
  expect(redeemRequests).toBe(1);
  expect(redeemResponseHeaders?.["cache-control"]).toBe("private, no-store");
  expect(redeemResponseHeaders?.["referrer-policy"]).toBe("no-referrer");
  expect((await page.context().cookies()).some(({ name }) => name === "atum_claim_binding")).toBe(false);
  expect(returnRequestHeaders[0]?.referer).toBeUndefined();

  // Revisiting the clean Atum page consumes no second automatic navigation;
  // the bounded tab state instead offers a manual exact-URI continuation.
  await page.goto(localRedemptionUri);
  await expect(page.getByText("Your Moon account is connected.")).toBeVisible();
  await expect(page.getByRole("link", { name: "Return to Moon" })).toHaveAttribute("href", returnUri);
  await expect(page).toHaveURL(localRedemptionUri);

  const evidence = claimEvidence(claim);
  expect(evidence).toMatchObject({
    claim_status: "redeemed",
    redeemed_user_id: user.id,
    links: 1,
    outbox: 1,
    pending_outbox: 1,
  });
  expect(JSON.stringify(evidence.payloads)).not.toContain(user.id);
  expect(JSON.stringify(evidence.payloads)).not.toContain(user.email);
});

test("two tabs converge safely: the superseded tab fails and the current binding redeems once", async ({ browser }) => {
  const context = await browser.newContext();
  const first = await context.newPage();
  const second = await context.newPage();
  const user = await createUser("two-tabs");
  await context.route(returnUri, (route) => route.fulfill({
    status: 200, contentType: "text/html", body: "<main>Moon return received</main>",
  }));
  await first.goto("/login");
  await signIn(first, user.email);
  await expect(first).toHaveURL("/");
  const claim = await createMoonClaim(first);

  await first.goto(`${localRedemptionUri}#${claim.claim_token}`);
  await expect(first.getByRole("button", { name: "Connect", exact: true })).toBeVisible();
  await second.addInitScript(() => window.localStorage.setItem("atum.locale", "en"));
  await second.goto(`${localRedemptionUri}#${claim.claim_token}`);
  await expect(second.getByRole("button", { name: "Connect", exact: true })).toBeVisible();

  await first.getByRole("button", { name: "Connect", exact: true }).click();
  await expect(first.getByText("This connection request is no longer usable. Start again from the app.")).toBeVisible();
  await second.getByRole("button", { name: "Connect", exact: true }).dblclick();
  await expect(second).toHaveURL(returnUri);

  expect(claimEvidence(claim)).toMatchObject({
    claim_status: "redeemed",
    redeemed_user_id: user.id,
    links: 1,
    outbox: 1,
  });
  await context.close();
});

test("a claim inspected by one signed-in account cannot be redeemed after an account switch", async ({ page }) => {
  const firstUser = await createUser("account-switch-first");
  const secondUser = await createUser("account-switch-second");
  await page.goto("/login");
  await signIn(page, firstUser.email);
  await expect(page).toHaveURL("/");
  const claim = await createMoonClaim(page);

  await page.goto(`${localRedemptionUri}#${claim.claim_token}`);
  await expect(page.getByRole("button", { name: "Connect", exact: true })).toBeVisible();
  expect((await page.context().cookies()).some(({ name }) => name === "atum_claim_binding")).toBe(true);
  const sessionCookies = (await page.context().cookies())
    .filter(({ name }) => name !== "atum_claim_binding");
  for (const cookie of sessionCookies) {
    await page.context().clearCookies({ name: cookie.name, domain: cookie.domain, path: cookie.path });
  }
  await page.evaluate(() => {
    for (const key of Object.keys(window.localStorage)) {
      if (key.startsWith("sb-")) window.localStorage.removeItem(key);
    }
  });
  await page.goto("/login?next=%2Flink%2Fclaim");
  await signIn(page, secondUser.email);
  await expect(page).toHaveURL(localRedemptionUri);
  await page.getByRole("button", { name: "Connect", exact: true }).click();
  await expect(page.getByText("This connection request is no longer usable. Start again from the app.")).toBeVisible();

  expect(claimEvidence(claim)).toMatchObject({
    claim_status: "pending",
    redeemed_user_id: null,
    links: 0,
    outbox: 0,
  });
});

test("a missing first-time Atum membership is created without losing the Moon claim", async ({ page }) => {
  const user = await createUser("membership-bootstrap");
  await page.route(returnUri, (route) => route.fulfill({
    status: 200, contentType: "text/html", body: "<main>Moon return received</main>",
  }));
  await page.goto("/login");
  const initialBootstrap = page.waitForResponse((response) =>
    new URL(response.url()).pathname === "/api/identity/ensure" && response.ok());
  await signIn(page, user.email);
  await expect(page).toHaveURL("/");
  await initialBootstrap;
  const claim = await createMoonClaim(page);

  await page.goto(`${localRedemptionUri}#${claim.claim_token}`);
  await expect(page.getByRole("button", { name: "Connect", exact: true })).toBeVisible();
  // Delete only after leaving the shell so its identity bootstrap cannot race
  // this deliberate first-time/no-membership authority state.
  queryDatabase(`with removed_identifiers as (
      delete from atum.account_membership_identifiers
      where membership_id = (select id from atum.account_memberships where user_id = '${user.id}')
    )
    delete from atum.account_memberships where user_id = '${user.id}';`);
  await page.getByRole("button", { name: "Connect", exact: true }).click();
  await expect(page.getByText("Your Atum account needs attention before connecting an app. This request is still saved.")).toBeVisible();
  await expect(page.getByRole("link", { name: "Check Atum account" })).toHaveAttribute(
    "href", "/?next=%2Flink%2Fclaim",
  );
  expect(await page.evaluate(() => window.sessionStorage.getItem("atum.claim.resume.v1"))).toContain(claim.claim_id);
  await page.getByRole("link", { name: "Check Atum account" }).click();
  await expect(page).toHaveURL(localRedemptionUri);
  await expect(page.getByRole("button", { name: "Connect", exact: true })).toBeVisible();
  await page.getByRole("button", { name: "Connect", exact: true }).click();
  await expect(page).toHaveURL(returnUri);
  expect(claimEvidence(claim)).toMatchObject({
    claim_status: "redeemed",
    redeemed_user_id: user.id,
    links: 1,
    outbox: 1,
  });
});

test("server expiry wins after inspection without creating a link or lifecycle event", async ({ page }) => {
  const user = await createUser("expired");
  await page.goto("/login");
  await signIn(page, user.email);
  await expect(page).toHaveURL("/");
  const claim = await createMoonClaim(page);

  await page.goto(`${localRedemptionUri}#${claim.claim_token}`);
  await expect(page.getByRole("button", { name: "Connect", exact: true })).toBeVisible();
  queryDatabase(`update atum.app_claims set expires_at = clock_timestamp() - interval '1 second'
    where id = '${claim.claim_id}';`);
  queryDatabase("select atum.expire_app_claims(200);");
  await page.getByRole("button", { name: "Connect", exact: true }).click();
  await expect(page.getByText("This connection request is no longer usable. Start again from the app.")).toBeVisible();

  expect(claimEvidence(claim)).toMatchObject({
    claim_status: "expired",
    redeemed_user_id: null,
    links: 0,
    outbox: 0,
    pending_outbox: 0,
  });
});
