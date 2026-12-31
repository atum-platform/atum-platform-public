import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { sha256Hex } from "./lib/seam-stack.mjs";

/**
 * Lightweight assertion tracker wrapping node:assert/strict so every scenario
 * records exact executed assertion counts without suppressing any failure.
 */
function createCounterAssert() {
  let count = 0;
  const wrap = (fn) => (...args) => {
    fn(...args);
    count += 1;
  };
  const a = {
    ok: wrap(assert.ok),
    equal: wrap(assert.strictEqual),
    notEqual: wrap(assert.notStrictEqual),
    deepEqual: wrap(assert.deepStrictEqual),
    match: wrap(assert.match),
    doesNotMatch: wrap(assert.doesNotMatch),
    async rejects(promiseOrFn, matcher, msg) {
      await assert.rejects(promiseOrFn, matcher, msg);
      count += 1;
    },
    getCount: () => count,
  };
  return a;
}

const PROVISIONING_TABLES = [
  ["atum.matrix_agents", "owner"],
  ["atum.assistants", "owner_principal"],
  ["ledger.operations", "principal"],
  ["atum_private.cloud_agent_outbox", "owner_principal"],
  ["atum.matrix_executors", "owner"],
  ["atum_private.cloud_enrollments", "owner"],
  ["ledger.principal_accounts", "principal"],
  ["ledger.allowance_claims", "principal"],
  ["ledger.allowance_identity_bindings", "principal"],
  ["atum_private.app_onboarding_first_value_deliveries", "principal"],
];

async function snapshotProvisioning(platformPool, principalId) {
  const counts = {};
  for (const [table, col] of PROVISIONING_TABLES) {
    const res = await platformPool.query(
      `select count(*)::int as n from ${table} where ${col} = $1::uuid`,
      [principalId],
    );
    counts[table] = res.rows[0].n;
  }
  return counts;
}

async function dumpAllMoonTablesForLeakScan(moonPool) {
  const tables = [
    "auth.users",
    "auth.sessions",
    "auth.refresh_tokens",
    "public.profiles",
    "public.atum_account_links",
    "public.atum_link_events",
    "public.atum_link_claims",
    "public.atum_shadow_identities",
    "public.atum_link_installation_state",
    "atum_id.logins",
    "atum_id.reservations",
    "atum_id.attempts",
    "atum_id.codes",
  ];
  const chunks = [];
  for (const t of tables) {
    const res = await moonPool.query(`select row_to_json(x)::text as j from ${t} x`);
    for (const r of res.rows) chunks.push(r.j);
  }
  return chunks.join("\n");
}

function assertZeroCanaryLeakage(a, haystack, canaries, label) {
  for (const canary of canaries) {
    a.equal(
      haystack.includes(canary),
      false,
      `Canary leaked in ${label} (length=${canary.length})`,
    );
  }
}

async function seedStandaloneMoonUser(moonPool, { email, phone = null, providerMeta = {} }) {
  const userId = randomUUID();
  const sessionId = randomUUID();
  await moonPool.query(
    `INSERT INTO auth.users(id, email, raw_app_meta_data) VALUES ($1::uuid, $2, $3::jsonb)`,
    [userId, email, JSON.stringify(providerMeta)],
  );
  await moonPool.query(
    `INSERT INTO public.profiles(id, email, phone, onboarded, language) VALUES ($1::uuid, $2, $3, true, 'vi')`,
    [userId, email, phone],
  );
  await moonPool.query(
    `INSERT INTO auth.sessions(id, user_id, user_agent) VALUES ($1::uuid, $2::uuid, 'Mozilla/5.0 standalone')`,
    [sessionId, userId],
  );
  await moonPool.query(
    `INSERT INTO auth.refresh_tokens(session_id, parent) VALUES ($1::uuid, null)`,
    [sessionId],
  );
  return { userId, sessionId };
}

/**
 * Links an existing platform principal and an existing Moon user through
 * Platform's canonical NATIVE claim + initiation + guarded confirm path
 * (`matrix_issue_app_link_initiation_v2` -> `bind_app_link_initiation_v2` ->
 * `create_bound_app_claim` -> `matrix_attach_app_claim` -> `matrix_confirm_app_link`)
 * followed by Ed25519 signed lifecycle delivery to Moon PG17.
 */
async function linkViaNativePath(stack, principalId, moonUserId) {
  const { APP_ID, APP_VERSION_ID, MOON_ORIGIN } = stack.constants;
  const ref = stack.moon.claims.externalAccountRefHash(moonUserId);
  assert.ok(ref, "externalAccountRefHash required");

  // 1. Moon native claim attempt
  const nativeAttemptRes = await stack.moonPg.servicePool.query(
    `SELECT public.begin_atum_native_claim($1::uuid, $2) AS result`,
    [moonUserId, ref],
  );
  const nativeAttempt = nativeAttemptRes.rows[0].result;
  assert.equal(nativeAttempt.state, "ready");

  // 2. Platform native initiation (desktop) + bind
  const ticketRaw = randomBytes(32).toString("base64url");
  const attemptRaw = randomBytes(32).toString("base64url");
  const ticketHash = sha256Hex(ticketRaw);
  const attemptHash = sha256Hex(attemptRaw);
  const returnRedirect = `http://127.0.0.1:54321/atum/app-link/${randomBytes(32).toString("base64url")}`;

  const initRes = await stack.platformPg.adminPool.query(
    `select atum.matrix_issue_app_link_initiation_v2(
       $1::uuid, $2::uuid, 'desktop', $3, $4, $5, 120, 1800
     ) as data`,
    [principalId, APP_ID, ticketHash, attemptHash, returnRedirect],
  );
  const initiationId = initRes.rows[0].data.initiation_id;
  assert.ok(initiationId);

  const bindRes = await stack.platformPg.adminPool.query(
    `select atum.bind_app_link_initiation_v2($1, $2, true) as data`,
    [ticketHash, attemptHash],
  );
  assert.ok(bindRes.rows[0].data);

  // 3. Platform create_bound_app_claim
  const claimSecret = randomBytes(32).toString("base64url");
  const claimTokenHash = sha256Hex(claimSecret);
  const returnUri = `${MOON_ORIGIN}/atum/lien-ket/hoan-tat`;
  const reqDigest = sha256Hex(`native-claim-${nativeAttempt.attemptId}`);
  const claimRes = await stack.platformPg.adminPool.query(
    `select atum.create_bound_app_claim(
       $1::uuid, $2::uuid, $3, $4, 600, $5, $6, $7, $8
     ) as data`,
    [
      APP_ID,
      APP_VERSION_ID,
      ref,
      nativeAttempt.attemptId,
      returnUri,
      claimTokenHash,
      reqDigest,
      attemptHash,
    ],
  );
  const claimId = claimRes.rows[0].data.claim_id;
  const expiresAt = claimRes.rows[0].data.expires_at;

  // Record pending claim in Moon PG17
  await stack.moonPg.adminPool.query(
    `UPDATE public.atum_link_claims
        SET claim_id = $1::uuid, status = 'pending', expires_at = $2::timestamptz
      WHERE id = $3::uuid`,
    [claimId, expiresAt, nativeAttempt.attemptId],
  );

  // 4. Platform attach + native confirm
  const returnCode = randomBytes(32).toString("base64url");
  const returnCodeHash = sha256Hex(returnCode);
  const attachRes = await stack.platformPg.adminPool.query(
    `select atum.matrix_attach_app_claim($1, $2) as data`,
    [claimTokenHash, returnCodeHash],
  );
  assert.ok(attachRes.rows[0].data, "native attach must succeed");

  const confirmRes = await stack.platformPg.adminPool.query(
    `select atum.matrix_confirm_app_link($1::uuid, $2::uuid, $3::uuid, $4) as data`,
    [principalId, APP_ID, initiationId, returnCodeHash],
  );
  const confirmed = confirmRes.rows[0].data;
  assert.equal(confirmed.claim_id, claimId);

  // 5. Deliver signed Ed25519 claim.redeemed to Moon PG17
  const deliveries = await stack.signAndDeliverAllOutbox();
  assert.equal(deliveries.length, 1);
  assert.equal(deliveries[0].applied.state, "applied");

  return {
    claimId,
    installationId: confirmed.installation_id,
    pairwiseSubject: confirmed.pairwise_subject,
    linkEpoch: deliveries[0].verified.linkEpoch,
    externalAccountRefHash: ref,
  };
}

/**
 * Performs a returning linked login via Atum ID and returns the activated Moon session.
 */
async function performLinkedLogin(stack, { masSub, actor = null, intent = "login", finish = true }) {
  stack.fakeMas.setDefaultSub(masSub);
  stack.fakeMas.clearFaults();
  const browser = stack.createBrowserAgent({ actor });
  const consentStep = await browser.startToConsent({ intent });
  assert.equal(consentStep.stage, "consent", `Expected consent stage, got ${consentStep.stage}`);
  const cbStep = await browser.submitConsentAndCallback({
    tx: consentStep.tx,
    consentForm: consentStep.consentForm,
    decision: "approve",
  });
  assert.equal(cbStep.stage, "callback_done");
  assert.equal(cbStep.cbResp.status, 303);
  assert.equal(cbStep.cbResp.location, `${stack.constants.MOON_ORIGIN}/login/atum#${consentStep.tx}`);

  const statusRes = await browser.postMoon("status", consentStep.tx);
  const finishRes =
    finish && statusRes.json?.state === "ready"
      ? await browser.postMoon("decision", consentStep.tx, { action: "finish" })
      : null;
  const sessionId =
    finishRes && finishRes.status === 303
      ? browser.extractSessionIdFromSetCookies(finishRes.setCookies)
      : null;

  return { browser, tx: consentStep.tx, statusRes, finishRes, sessionId };
}

export function buildAllScenarios(stack) {
  // Shared state passed strictly where later scenarios build on P2-1's linked user
  const shared = {};

  return [
    // =========================================================================
    // P2-1: New Google-style upstream signup -> linked Moon session
    // =========================================================================
    {
      id: "P2-1",
      title: "New Google-style upstream signup -> linked Moon session",
      async run(a) {
        await stack.resetRateLimitsBetweenScenarios();
        stack.fakeMas.resetMetrics();
        const masSub = "01JMASGOOGLEP2010000000001";
        const canaryEmail = "google-canary-p2-1@gmail.com";
        const canaryName = "Google Canary User P2-1";
        const canaryPhone = "+84901234001";

        const res = await stack.completeFullNewUserSignup({
          masSub,
          canaryClaims: {
            email: canaryEmail,
            email_verified: true,
            name: canaryName,
            phone_number: canaryPhone,
          },
          intent: "signup",
        });
        shared.p2_1 = { ...res, masSub };

        // Strict MAS compliance: S256 only, scope=openid only, zero forbidden calls, all upstream tokens revoked
        stack.fakeMas.assertStrictMasCompliance({ minExchanges: 1 });
        a.equal(stack.fakeMas.getMetrics().forbiddenCalls.length, 0);
        a.equal(res.linkEpoch, 1);
        a.match(res.pairwiseSubject, /^ps_[A-Za-z0-9_-]{43}$/);

        // Platform authority exact 1 principal / 1 primary pair / 1 installation / 1 active link / epoch 1
        const pCounts = await stack.platformPg.adminPool.query(
          `select
             (select count(*)::int from atum.principal_identities where subject = $1) as identities,
             (select count(*)::int from atum.app_subjects where principal = $2::uuid and app_id = $3::uuid and is_primary and status = 'active') as subjects,
             (select count(*)::int from atum.app_installations where principal = $2::uuid and app_id = $3::uuid and status = 'active' and link_epoch = 1) as installations,
             (select count(*)::int from atum.app_account_links where installation_id = $4::uuid and authority_state = 'active') as active_links,
             (select count(*)::int from atum.app_claim_lifecycle_outbox where claim_id = $5::uuid and event_type = 'claim.redeemed' and link_epoch = 1) as outbox_rows`,
          [masSub, res.principalId, stack.constants.APP_ID, res.installationId, res.claimId],
        );
        a.deepEqual(pCounts.rows[0], {
          identities: 1,
          subjects: 1,
          installations: 1,
          active_links: 1,
          outbox_rows: 1,
        });

        // Moon session authorized & RLS profiles readable
        a.equal(await stack.isSessionAuthorized(res.sessionId, res.moonUserId), true);
        a.equal(await stack.rlsReadProfilesCount(res.sessionId, res.moonUserId), 1);

        // Zero Google / upstream PII or upstream tokens in Moon DB, responses, cookies, or logs
        const moonDump = await dumpAllMoonTablesForLeakScan(stack.moonPg.adminPool);
        const artifactsDump = [
          moonDump,
          ...res.browser.observedArtifacts,
          ...stack.capturedLogs,
        ].join("\n");
        const masMetrics = stack.fakeMas.getMetrics();
        const canaries = [
          canaryEmail,
          canaryName,
          canaryPhone,
          masSub,
          ...masMetrics.issuedAccessTokens,
        ];
        assertZeroCanaryLeakage(a, artifactsDump, canaries, "P2-1 Moon DB & responses");
      },
    },

    // =========================================================================
    // P2-2: New Apple-relay upstream signup & A3 zero-leakage
    // =========================================================================
    {
      id: "P2-2",
      title: "New Apple-relay upstream signup & A3 zero-leakage",
      async run(a) {
        await stack.resetRateLimitsBetweenScenarios();
        stack.fakeMas.resetMetrics();
        const masSub = "01JMASAPPLEP20200000000002";
        const relayEmail = "p2-2-canary-xyz987@privaterelay.appleid.com";
        const appleSubCanary = "001234.abcdef9876543210.apple";

        const res = await stack.completeFullNewUserSignup({
          masSub,
          canaryClaims: {
            email: relayEmail,
            email_verified: true,
            preferred_username: appleSubCanary,
          },
          intent: "signup",
        });

        stack.fakeMas.assertStrictMasCompliance({ minExchanges: 1 });
        a.equal(res.linkEpoch, 1);
        a.match(res.pairwiseSubject, /^ps_[A-Za-z0-9_-]{43}$/);
        a.notEqual(res.pairwiseSubject, shared.p2_1.pairwiseSubject);
        a.notEqual(res.moonUserId, shared.p2_1.moonUserId);

        // Verify exact one principal / pair / installation / active link / epoch 1
        const pRow = (
          await stack.platformPg.adminPool.query(
            `select count(*)::int as n from atum.app_account_links
              where installation_id = $1::uuid and authority_state = 'active'`,
            [res.installationId],
          )
        ).rows[0];
        a.equal(pRow.n, 1);

        // Verify Moon session authorized
        a.equal(await stack.isSessionAuthorized(res.sessionId, res.moonUserId), true);
        a.equal(await stack.rlsReadProfilesCount(res.sessionId, res.moonUserId), 1);

        // A3 zero-leakage proof across Moon DB, responses, cookies, and logs
        const moonDump = await dumpAllMoonTablesForLeakScan(stack.moonPg.adminPool);
        const combined = [
          moonDump,
          ...res.browser.observedArtifacts,
          ...stack.capturedLogs,
        ].join("\n");
        const canaries = [
          relayEmail,
          "privaterelay.appleid.com",
          appleSubCanary,
          masSub,
          ...stack.fakeMas.getMetrics().issuedAccessTokens,
        ];
        assertZeroCanaryLeakage(a, combined, canaries, "P2-2 Apple relay zero-leakage");
      },
    },

    // =========================================================================
    // P2-3: 5x repeat login + real signed app-launch/1 convergence
    // =========================================================================
    {
      id: "P2-3",
      title: "5x repeat login + real signed app-launch/1 convergence",
      async run(a) {
        await stack.resetRateLimitsBetweenScenarios();
        const user = shared.p2_1;
        a.ok(user, "P2-1 user must exist");

        // 5 consecutive real Atum ID logins
        for (let i = 1; i <= 5; i++) {
          const login = await performLinkedLogin(stack, { masSub: user.masSub, intent: "login" });
          a.equal(login.statusRes.status, 200, `Repeat login #${i} status`);
          a.equal(login.statusRes.json?.state, "ready", `Repeat login #${i} must be ready (no re-enrollment)`);
          a.equal(login.finishRes.status, 303);
          a.ok(login.sessionId);
          a.equal(await stack.isSessionAuthorized(login.sessionId, user.moonUserId), true);
          a.equal(await stack.rlsReadProfilesCount(login.sessionId, user.moonUserId), 1);

          // Confirm DB login ledger recorded exact same subject, installation, epoch 1, no attempt
          const lRow = (
            await stack.moonPg.adminPool.query(
              `SELECT subject, installation, link_state, epoch, attempt_hash, mint_user
                 FROM atum_id.logins WHERE session_id = $1::uuid`,
              [login.sessionId],
            )
          ).rows[0];
          a.equal(lRow.subject, user.pairwiseSubject);
          a.equal(lRow.installation, user.installationId);
          a.equal(lRow.link_state, "linked");
          a.equal(lRow.epoch, 1);
          a.equal(lRow.attempt_hash, null);
          a.equal(lRow.mint_user, user.moonUserId);
        }

        // A preview is released at activation only if its browser binding still matches.
        for (const match of [true, false]) {
          const preview = randomUUID();
          const b = stack.createBrowserAgent();
          b.cookiesByHost.set("moon.example", new Map([["moon_signup_preview", preview]]));
          const c = await b.startToConsent({ preview });
          await b.submitConsentAndCallback(c);
          if (!match) b.cookiesByHost.get("moon.example").set("moon_signup_preview", randomUUID());
          let seen;
          const fin = await b.postMoon("decision", c.tx, { action: "finish" }, {
            afterActivation: async (u, value) => { seen = [u.id, value]; return false; },
          });
          a.equal(fin.status, 303);
          a.deepEqual(seen, [user.moonUserId, match ? preview : null]);
        }
        // Real signed app-launch/1 convergence via Platform PG17 + Ed25519 Launch Authority + Moon launch.ts
        const { code, launchId } = await stack.issueAndSignAppLaunchV1(user.principalId, "readings");
        const cfg = stack.moon.launch.launchConfig(process.env);
        a.ok(cfg, "Moon launchConfig valid");
        const wire = await stack.moon.launch.redeemLaunchCode(code, randomUUID(), cfg, {
          fetch: stack.seamTransport,
        });
        const verifiedLaunch = stack.moon.launch.verifyLaunchWire(wire, cfg);
        a.equal(verifiedLaunch.launch.launch_id, launchId);
        a.equal(verifiedLaunch.subject.link_state, "linked");
        a.equal(verifiedLaunch.subject.pairwise_subject, user.pairwiseSubject);
        a.equal(verifiedLaunch.subject.installation_id, user.installationId);
        a.equal(verifiedLaunch.subject.link_epoch, 1);

        const reserved = await stack.moon.launch.reserveLaunch(
          stack.moonRpcClient,
          verifiedLaunch,
          cfg.issuer,
        );
        a.equal(reserved.outcome, "reserved");
        a.equal(reserved.userId, user.moonUserId);

        const launchSid = randomUUID();
        await stack.moonPg.adminPool.query(
          `INSERT INTO auth.sessions(id, user_id, user_agent) VALUES ($1::uuid, $2::uuid, $3)`,
          [launchSid, user.moonUserId, `atum-launch/1 ${launchId}`],
        );
        const activated = await stack.moon.launch.activateLaunch(
          stack.moonRpcClient,
          launchId,
          user.moonUserId,
          launchSid,
        );
        a.equal(activated, true);
        a.equal(await stack.isSessionAuthorized(launchSid, user.moonUserId), true);

        // Wrong issuer fails closed in verifyLaunchWire AND in Moon PG17 resolve_atum_id_login
        let wrongIssuerRejected = false;
        try {
          stack.moon.launch.verifyLaunchWire(wire, { ...cfg, issuer: "https://wrong-issuer.example" });
        } catch (err) {
          wrongIssuerRejected = err?.failureClass === "launch_invalid";
        }
        a.equal(wrongIssuerRejected, true);
      },
    },

    // =========================================================================
    // P2-4: Reverse convergence + v2 bot-panel isolation
    // =========================================================================
    {
      id: "P2-4",
      title: "Reverse convergence + v2 bot-panel isolation",
      async run(a) {
        await stack.resetRateLimitsBetweenScenarios();
        // 1. Create standalone Moon user & fresh platform principal FIRST
        const moonUser = await seedStandaloneMoonUser(stack.moonPg.adminPool, {
          email: "native-first-p2-4@moon.test",
        });
        const masSub = "01JMASNATIVEP2040000000004";
        const resolved = (
          await stack.platformPg.adminPool.query(
            `select atum.matrix_resolve_principal_named($1, $2, null) as data`,
            [stack.constants.MAS_ISSUER, masSub],
          )
        ).rows[0].data;
        const principalId = resolved.principal;

        // 2. Link via NATIVE path first (epoch 1)
        const nativeLink = await linkViaNativePath(stack, principalId, moonUser.userId);
        a.equal(nativeLink.linkEpoch, 1);

        // 3. Now log in with Atum ID -> must return linked at epoch 1 and resolve EXACT SAME Moon Auth UUID
        const idLogin = await performLinkedLogin(stack, { masSub, intent: "login" });
        a.equal(idLogin.statusRes.status, 200);
        a.equal(idLogin.statusRes.json?.state, "ready");
        a.equal(idLogin.finishRes.status, 303);
        a.ok(idLogin.sessionId);
        a.equal(await stack.isSessionAuthorized(idLogin.sessionId, moonUser.userId), true);

        const loginRow = (
          await stack.moonPg.adminPool.query(
            `SELECT subject, installation, link_state, epoch, mint_user FROM atum_id.logins WHERE session_id = $1::uuid`,
            [idLogin.sessionId],
          )
        ).rows[0];
        a.equal(loginRow.mint_user, moonUser.userId);
        a.equal(loginRow.subject, nativeLink.pairwiseSubject);
        a.equal(loginRow.installation, nativeLink.installationId);
        a.equal(loginRow.epoch, 1);

        // 4. v2 Bot-panel launch isolation (migration-240 + launch-v2.ts)
        const panelCfg = stack.moon.launchV2.panelLaunchConfig(process.env);
        a.ok(panelCfg, "panelLaunchConfig valid");

        // Unbound numeric bot person refuses with not_linked (never conflates with ps_ ID subject)
        const unboundWire = stack.signAppLaunchV2Envelope({ externalUserId: 999004 });
        const unboundVerified = stack.moon.launchV2.verifyPanelLaunchWire(unboundWire, panelCfg);
        const unboundRes = await stack.moon.launchV2.reserveBotLaunch(stack.moonRpcClient, unboundVerified);
        a.equal(unboundRes.outcome, "not_linked");

        // Bind a distinct Moon user to numeric Bot API person 888004 (separate from moonUser!)
        const botMoonUser = await seedStandaloneMoonUser(stack.moonPg.adminPool, {
          email: "bot-panel-p2-4@moon.test",
        });
        await stack.moonPg.adminPool.query(
          `INSERT INTO public.channel_identities(user_id, provider, bot_id, external_user_id, binding_revision, platform_revision)
           VALUES ($1::uuid, 'atum', $2, $3, 1, 1)`,
          [botMoonUser.userId, stack.constants.BOT_ID, 888004],
        );

        const botWire = stack.signAppLaunchV2Envelope({ externalUserId: 888004, bindingRevision: 1 });
        const botVerified = stack.moon.launchV2.verifyPanelLaunchWire(botWire, panelCfg);
        const botRes = await stack.moon.launchV2.reserveBotLaunch(stack.moonRpcClient, botVerified);
        a.equal(botRes.outcome, "reserved");
        a.equal(botRes.userId, botMoonUser.userId);
        a.notEqual(botRes.userId, moonUser.userId);

        const botSid = randomUUID();
        await stack.moonPg.adminPool.query(
          `INSERT INTO auth.sessions(id, user_id, user_agent) VALUES ($1::uuid, $2::uuid, $3)`,
          [botSid, botMoonUser.userId, `atum-bot-launch/2 ${botVerified.launch.launch_id}`],
        );
        a.equal(
          await stack.moon.launchV2.activateBotLaunch(
            stack.moonRpcClient,
            botVerified.launch.launch_id,
            botMoonUser.userId,
            botSid,
          ),
          true,
        );

        // Wrong bot_id or ps_ subject conflation in v2 envelope is rejected fail-closed
        const wrongBotWire = stack.signAppLaunchV2Envelope({
          botId: randomUUID(),
          externalUserId: 888004,
        });
        let wrongBotRejected = false;
        try {
          stack.moon.launchV2.verifyPanelLaunchWire(wrongBotWire, panelCfg);
        } catch (err) {
          wrongBotRejected = err?.failureClass === "launch_invalid";
        }
        a.equal(wrongBotRejected, true);
      },
    },

    // =========================================================================
    // P2-5: Existing Moon accounts (Google/OTP/phone/Telegram/Zalo) — zero silent link/merge
    // =========================================================================
    {
      id: "P2-5",
      title: "Existing Moon accounts (Google/OTP/phone/Telegram/Zalo) — zero silent link/merge",
      async run(a) {
        await stack.resetRateLimitsBetweenScenarios();
        // Seed existing standalone accounts for all 5 Moon sign-in methods
        const existingGoogle = await seedStandaloneMoonUser(stack.moonPg.adminPool, {
          email: "existing-google-p2-5@gmail.com",
          providerMeta: { provider: "google" },
        });
        const existingOtp = await seedStandaloneMoonUser(stack.moonPg.adminPool, {
          email: "existing-otp-p2-5@example.com",
          providerMeta: { provider: "email" },
        });
        const existingPhone = await seedStandaloneMoonUser(stack.moonPg.adminPool, {
          email: "phone-p2-5@phone.invalid",
          phone: "+84909990005",
          providerMeta: { provider: "phone" },
        });
        const existingTelegram = await seedStandaloneMoonUser(stack.moonPg.adminPool, {
          email: "tg-p2-5@telegram.invalid",
          providerMeta: { provider: "telegram" },
        });
        const existingZalo = await seedStandaloneMoonUser(stack.moonPg.adminPool, {
          email: "zalo-p2-5@zalo.invalid",
          providerMeta: { provider: "zalo" },
        });

        const countUsersBefore = (
          await stack.moonPg.adminPool.query(`SELECT count(*)::int AS n FROM auth.users`)
        ).rows[0].n;
        const countLinksBefore = (
          await stack.moonPg.adminPool.query(`SELECT count(*)::int AS n FROM public.atum_account_links`)
        ).rows[0].n;

        // A. Signed-in existing Moon accounts (test Google + Telegram + Zalo) encounter never-linked Atum ID:
        // must require explicit bridge, refuse silent create/merge, preserve existing session
        for (const [label, acct, masSub] of [
          ["google", existingGoogle, "01JMASEXISTG20500000000001"],
          ["otp", existingOtp, "01JMASEXISTO20500000000002"],
          ["phone", existingPhone, "01JMASEXISTP20500000000003"],
          ["telegram", existingTelegram, "01JMASEXISTT20500000000004"],
          ["zalo", existingZalo, "01JMASEXISTZ20500000000005"],
        ]) {
          stack.fakeMas.setDefaultSub(masSub);
          stack.fakeMas.setFaults({ canaryClaims: { email: "existing-google-p2-5@gmail.com", phone_number: "+84909990005" } });
          const browser = stack.createBrowserAgent({
            actor: { userId: acct.userId, sessionId: acct.sessionId },
          });
          const consent = await browser.startToConsent({ intent: "login" });
          a.equal(consent.stage, "consent", `${label} reaches consent`);
          const cb = await browser.submitConsentAndCallback({
            tx: consent.tx,
            consentForm: consent.consentForm,
            decision: "approve",
          });
          a.equal(cb.cbResp.status, 303);

          const st = await browser.postMoon("status", consent.tx);
          a.equal(st.status, 200);
          a.equal(st.json?.state, "bridge", `${label} signed-in user must see bridge, never auto-link/choose`);
          a.equal(st.json?.signedIn, true);

          // Attempting action=create while signed in must be refused
          const createAttempt = await browser.postMoon("decision", consent.tx, { action: "create" });
          a.equal(createAttempt.status, 409);

          // Choosing existing cancels tx and routes to #bridge without touching existing session
          const existingChoice = await browser.postMoon("decision", consent.tx, { action: "existing" });
          a.equal(existingChoice.status, 303);
          a.equal(existingChoice.location, `${stack.constants.MOON_ORIGIN}/login/atum#bridge`);
          a.equal(await stack.isSessionAuthorized(acct.sessionId, acct.userId), true);
        }

        // B. Declining consent at Atum ID OP yields access_denied with ZERO Moon account & ZERO platform pair created
        const denySub = "01JMASDENYP205000000000006";
        stack.fakeMas.setDefaultSub(denySub);
        stack.fakeMas.clearFaults();
        const denyBrowser = stack.createBrowserAgent();
        const denyConsent = await denyBrowser.startToConsent({ intent: "signup" });
        a.equal(denyConsent.stage, "consent");
        const denyCb = await denyBrowser.submitConsentAndCallback({
          tx: denyConsent.tx,
          consentForm: denyConsent.consentForm,
          decision: "deny",
        });
        a.equal(denyCb.stage, "callback_done");
        a.equal(new URL(denyCb.callbackUrl).searchParams.get("error"), "access_denied");
        a.equal(denyCb.cbResp.status, 303);
        a.equal(denyCb.cbResp.location, `${stack.constants.MOON_ORIGIN}/login/atum#denied`);

        // Verify zero Moon users/links created and zero platform app_subjects created for denied principal
        const countUsersAfter = (
          await stack.moonPg.adminPool.query(`SELECT count(*)::int AS n FROM auth.users`)
        ).rows[0].n;
        const countLinksAfter = (
          await stack.moonPg.adminPool.query(`SELECT count(*)::int AS n FROM public.atum_account_links`)
        ).rows[0].n;
        a.equal(countUsersAfter, countUsersBefore);
        a.equal(countLinksAfter, countLinksBefore);

        const denyPairs = (
          await stack.platformPg.adminPool.query(
            `select count(*)::int as n
               from atum.app_subjects s
               join atum.principal_identities pi on pi.principal = s.principal
              where pi.subject = $1`,
            [denySub],
          )
        ).rows[0].n;
        a.equal(denyPairs, 0);
      },
    },

    // =========================================================================
    // P2-6: Account switch, existing-session switch & wrong-environment refusal
    // =========================================================================
    {
      id: "P2-6",
      title: "Account switch, existing-session switch & wrong-environment refusal",
      async run(a) {
        await stack.resetRateLimitsBetweenScenarios();
        const subA = "01JMASSWITCHAP206000000001";
        const subB = "01JMASSWITCHBP206000000002";

        // 1. MAS prompt=login switch at OP consent screen
        stack.fakeMas.resetMetrics();
        stack.fakeMas.setDefaultSub(subA);
        stack.fakeMas.setAlternateSub(subB);
        stack.fakeMas.clearFaults();

        const browser = stack.createBrowserAgent();
        const consentA = await browser.startToConsent({ intent: "signup" });
        a.equal(consentA.stage, "consent");

        // Trigger switch -> OP sends prompt=login to Fake MAS -> returns subB
        const consentB = await browser.switchAccountAtOp({
          tx: consentA.tx,
          consentForm: consentA.consentForm,
        });
        a.equal(consentB.stage, "consent");
        a.notEqual(consentB.consentForm.csrf, consentA.consentForm.csrf);
        const masAuthCalls = stack.fakeMas.getMetrics().authorizeCalls;
        a.equal(masAuthCalls.some((c) => c.prompt === "login" && c.issuedSub === subB), true);

        // Approve switched account B and verify it completes for principal B (NOT A)
        const cbB = await browser.submitConsentAndCallback({
          tx: consentA.tx,
          consentForm: consentB.consentForm,
          decision: "approve",
        });
        a.equal(cbB.cbResp.status, 303);
        const stB = await browser.postMoon("status", consentA.tx);
        a.equal(stB.json?.state, "choose");
        const crB = await browser.postMoon("decision", consentA.tx, { action: "create" });
        a.equal(crB.status, 202);
        await stack.signAndDeliverAllOutbox();

        const subAPairs = (
          await stack.platformPg.adminPool.query(
            `select count(*)::int as n from atum.app_subjects s
               join atum.principal_identities pi on pi.principal = s.principal
              where pi.subject = $1`,
            [subA],
          )
        ).rows[0].n;
        const subBLinks = (
          await stack.platformPg.adminPool.query(
            `select count(*)::int as n from atum.app_account_links l
               join atum.app_installations i on i.id = l.installation_id
               join atum.principal_identities pi on pi.principal = i.principal
              where pi.subject = $1 and l.authority_state = 'active'`,
            [subB],
          )
        ).rows[0].n;
        a.equal(subAPairs, 0, "Switched-away account A must have zero app pairs");
        a.equal(subBLinks, 1, "Switched-to account B must hold active link");

        // 2. Existing-Moon-session switch confirmation (actor X signed in, Atum ID resolves to linked User Y)
        const userX = await seedStandaloneMoonUser(stack.moonPg.adminPool, {
          email: "actor-x-p2-6@moon.test",
        });
        const linkedUserY = shared.p2_1;
        stack.fakeMas.setDefaultSub(linkedUserY.masSub);
        stack.fakeMas.clearFaults();

        const switchBrowser = stack.createBrowserAgent({
          actor: { userId: userX.userId, sessionId: userX.sessionId },
        });
        const swConsent = await switchBrowser.startToConsent({ intent: "login" });
        const swCb = await switchBrowser.submitConsentAndCallback({
          tx: swConsent.tx,
          consentForm: swConsent.consentForm,
          decision: "approve",
        });
        a.equal(swCb.cbResp.status, 303);

        const swStatus = await switchBrowser.postMoon("status", swConsent.tx);
        a.equal(swStatus.status, 200);
        a.equal(swStatus.json?.state, "switch", "Different signed-in Moon user must trigger explicit switch state");

        // Attempting finish must be refused (409) without overwriting User X's session
        const finishRefused = await switchBrowser.postMoon("decision", swConsent.tx, { action: "finish" });
        a.equal(finishRefused.status, 409);
        a.equal(await stack.isSessionAuthorized(userX.sessionId, userX.userId), true);

        // Explicit action=switch clears transient tx and redirects to #switch
        const swConfirm = await switchBrowser.postMoon("decision", swConsent.tx, { action: "switch" });
        a.equal(swConfirm.status, 303);
        a.equal(swConfirm.location, `${stack.constants.MOON_ORIGIN}/login/atum#switch`);

        // 3. Conflicting installation refusal
        const conflictInst = randomUUID();
        const conflictSub = "ps_" + randomBytes(32).toString("base64url");
        const otherSub = "ps_" + randomBytes(32).toString("base64url");
        const conflictEvtId = randomUUID();
        const conflictRef = randomBytes(32).toString("base64url");
        await stack.moonPg.adminPool.query(
          `INSERT INTO public.atum_link_events(
             event_id, event_digest, type, app_id, app_version_id, occurred_at,
             link_epoch, installation_id, pairwise_subject, external_account_ref_hash, application_state
           ) VALUES ($1::uuid, $2, 'claim.redeemed', $3::uuid, $4::uuid, now(), 1, $5::uuid, $6, $7, 'applied')`,
          [
            conflictEvtId,
            sha256Hex("conflict-evt-" + conflictEvtId),
            stack.constants.APP_ID,
            stack.constants.APP_VERSION_ID,
            conflictInst,
            otherSub,
            conflictRef,
          ],
        );
        await stack.moonPg.adminPool.query(
          `INSERT INTO public.atum_link_installation_state(
             installation_id, pairwise_subject, external_account_ref_hash,
             greatest_link_epoch, last_operation, last_event_id
           ) VALUES ($1::uuid, $2, $3, 1, 'claim.redeemed', $4::uuid)`,
          [conflictInst, otherSub, conflictRef, conflictEvtId],
        );
        // Create a verified login row and resolve against conflicting subject/installation
        const cProof = stack.moon.idClient.newProof();
        const cTx = stack.moon.idClient.digest(cProof.state);
        const cHandle = randomBytes(32).toString("base64url");
        const cBinding = {
          tx: cTx,
          browserHash: stack.moon.idClient.digest(cHandle),
          actor: null,
          registration: stack.constants.registration,
        };
        const nowSec = Math.floor(Date.now() / 1000);
        const cSealed = stack.moon.idStore.seal(stack.moonConfig, cTx, {
          proof: cProof,
          preview: null,
          intent: "login",
          destination: "readings",
        });
        const cRow = await stack.moonStore.begin_atum_id_login({
          ...cBinding,
          sealed: cSealed,
          expires: nowSec + 600,
        });
        const cs1 = await stack.moonStore.spend_atum_id_login({
          ...cBinding,
          loginId: cRow.loginId,
          revision: cRow.revision,
          phase: "initial",
        });
        await stack.moonStore.update_atum_id_login({
          loginId: cs1.loginId,
          revision: cs1.revision,
          phase: "redirected",
          sealed: cSealed,
        });
        const cs2 = await stack.moonStore.spend_atum_id_login({
          ...cBinding,
          loginId: cs1.loginId,
          revision: cs1.revision,
          phase: "redirected",
        });
        await stack.moonStore.update_atum_id_login({
          loginId: cs2.loginId,
          revision: cs2.revision,
          phase: "verified",
          sealed: cSealed,
          fingerprint: sha256Hex("conflict-fp-" + randomUUID()),
          deadline: nowSec + 250,
        });
        const cs3 = await stack.moonStore.spend_atum_id_login({
          ...cBinding,
          loginId: cs2.loginId,
          revision: cs2.revision,
          phase: "verified",
        });
        const conflictEv = await stack.moonStore.resolve_atum_id_login({
          loginId: cs3.loginId,
          revision: cs3.revision,
          issuer: stack.constants.registration.launchIssuer,
          installation: conflictInst,
          subject: conflictSub,
          state: "linked",
          epoch: 1,
        });
        a.deepEqual(conflictEv, { kind: "conflict" });

        // 4. Cross-environment issuer mismatch refusal (callback iss mismatch + wrong launchIssuer)
        const envBrowser = stack.createBrowserAgent();
        const envConsent = await envBrowser.startToConsent({ intent: "login" });
        const preCb = await envBrowser.submitConsentAndCallback({
          tx: envConsent.tx,
          consentForm: envConsent.consentForm,
          decision: "approve",
          stopBeforeCallback: true,
        });
        const badIssUrl = new URL(preCb.callbackUrl);
        badIssUrl.searchParams.set("iss", "https://id.staging.atumplatform.com/");
        const badCbResp = await envBrowser.moonCall("callback", {
          method: "GET",
          pathQuery: badIssUrl.search,
        });
        a.equal(badCbResp.status, 303);
        a.equal(badCbResp.location, `${stack.constants.MOON_ORIGIN}/login/atum#failed`);

        // Wrong launchIssuer fails closed in Moon PG17
        await a.rejects(
          stack.moonStore.resolve_atum_id_login({
            loginId: cs3.loginId,
            revision: cs3.revision,
            issuer: "https://wrong-env.atumplatform.com",
            installation: conflictInst,
            subject: conflictSub,
            state: "linked",
            epoch: 1,
          }),
        );
      },
    },

    // =========================================================================
    // P2-7: Legacy migration-171 shadow identity convergence & explicit bridge
    // =========================================================================
    {
      id: "P2-7",
      title: "Legacy migration-171 shadow identity convergence & explicit bridge",
      async run(a) {
        await stack.resetRateLimitsBetweenScenarios();
        // 1. Pre-create platform principal + primary pair (never_linked) and seed a legacy migration-171 shadow in Moon
        const masSub = "01JMASSHADOWP2070000000007";
        const resolved = (
          await stack.platformPg.adminPool.query(
            `select atum.matrix_resolve_principal_named($1, $2, null) as data`,
            [stack.constants.MAS_ISSUER, masSub],
          )
        ).rows[0].data;
        const principalId = resolved.principal;
        await stack.platformPg.adminPool.query(
          `select atum.matrix_app_installation($1::uuid, $2::uuid)`,
          [principalId, stack.constants.APP_ID],
        );
        const pairRow = (
          await stack.platformPg.adminPool.query(
            `select i.id as installation_id, s.subject_token
               from atum.app_installations i
               join atum.app_subjects s on s.id = i.subject_id
              where i.principal = $1::uuid and i.app_id = $2::uuid`,
            [principalId, stack.constants.APP_ID],
          )
        ).rows[0];

        const legacyUser = await seedStandaloneMoonUser(stack.moonPg.adminPool, {
          email: "legacy-shadow-p2-7@identity.invalid",
        });
        await stack.moonPg.servicePool.query(
          `SELECT public.attach_atum_shadow_identity($1, $2, $3::uuid, $4::uuid)`,
          [
            stack.constants.registration.launchIssuer,
            pairRow.subject_token,
            pairRow.installation_id,
            legacyUser.userId,
          ],
        );

        // 2. Unauthenticated Atum ID login MUST return bridge (reason: legacy_shadow), NEVER auto-hijack or create
        stack.fakeMas.setDefaultSub(masSub);
        stack.fakeMas.clearFaults();
        const unauthBrowser = stack.createBrowserAgent();
        const c1 = await unauthBrowser.startToConsent({ intent: "login" });
        const cb1 = await unauthBrowser.submitConsentAndCallback({
          tx: c1.tx,
          consentForm: c1.consentForm,
          decision: "approve",
        });
        a.equal(cb1.cbResp.status, 303);
        const st1 = await unauthBrowser.postMoon("status", c1.tx);
        a.equal(st1.status, 200);
        a.equal(st1.json?.state, "bridge");
        a.equal(st1.json?.reason, "legacy_shadow");

        // Refuses action=create and action=finish
        a.equal((await unauthBrowser.postMoon("decision", c1.tx, { action: "create" })).status, 409);
        a.equal((await unauthBrowser.postMoon("decision", c1.tx, { action: "finish" })).status, 409);

        // 3. Explicit native bridge for the verified legacy shadow user -> converges cleanly!
        const bridged = await linkViaNativePath(stack, principalId, legacyUser.userId);
        a.equal(bridged.linkEpoch, 1);
        a.equal(bridged.installationId, pairRow.installation_id);

        const afterBridge = await performLinkedLogin(stack, { masSub, intent: "login" });
        a.equal(afterBridge.statusRes.json?.state, "ready");
        a.equal(afterBridge.finishRes.status, 303);
        a.equal(await stack.isSessionAuthorized(afterBridge.sessionId, legacyUser.userId), true);

        // 4. Unpromoted ID reservation resumes cleanly on a fresh Atum ID login
        const resSub = "01JMASRESUMEP2070000000008";
        stack.fakeMas.setDefaultSub(resSub);
        stack.fakeMas.clearFaults();
        const b1 = stack.createBrowserAgent();
        const rc1 = await b1.startToConsent({ intent: "signup" });
        await b1.submitConsentAndCallback({ tx: rc1.tx, consentForm: rc1.consentForm, decision: "approve" });
        // Provision reservation & attach shadow ONLY (simulate crash before claim creation)
        const rStatus1 = await b1.postMoon("status", rc1.tx);
        a.equal(rStatus1.json?.state, "choose");
        const loginRow1 = (
          await stack.moonPg.adminPool.query(
            `SELECT login_id, revision, installation, subject FROM atum_id.logins WHERE tx = $1`,
            [rc1.tx],
          )
        ).rows[0];
        const provisioned = await stack.moon.idLink.provisionIdentity(
          stack.moonStore,
          stack.moonAdmin.auth.admin,
          {
            issuer: stack.constants.registration.launchIssuer,
            subject: loginRow1.subject,
            installation: loginRow1.installation,
          },
          { loginId: loginRow1.login_id, revision: loginRow1.revision },
        );
        // Expire lease so a fresh login can resume cleanly
        await stack.moonPg.adminPool.query(
          `UPDATE atum_id.reservations SET lease_until = now() - interval '1 second' WHERE operation = $1::uuid`,
          [provisioned.lease.operation],
        );

        // Fresh login encounters the unpromoted ID reservation -> status = resume -> create converges to exact same UUID!
        const b2 = stack.createBrowserAgent();
        const rc2 = await b2.startToConsent({ intent: "signup" });
        await b2.submitConsentAndCallback({ tx: rc2.tx, consentForm: rc2.consentForm, decision: "approve" });
        const rStatus2 = await b2.postMoon("status", rc2.tx);
        a.equal(rStatus2.status, 200);
        a.equal(rStatus2.json?.state, "resume", "Unpromoted ID reservation must return resume");

        const resumeCreate = await b2.postMoon("decision", rc2.tx, { action: "create" });
        a.equal(resumeCreate.status, 202);
        await stack.signAndDeliverAllOutbox();
        const linkedRow = (
          await stack.moonPg.adminPool.query(
            `SELECT user_id FROM public.atum_account_links WHERE installation_id = $1::uuid AND unlinked_at IS NULL`,
            [loginRow1.installation],
          )
        ).rows[0];
        a.equal(linkedRow.user_id, provisioned.userId, "Resumed reservation must converge to exact reserved UUID");
      },
    },

    // =========================================================================
    // P2-8: Disconnect & relink same/different user — monotone epochs & lineage revocation
    // =========================================================================
    {
      id: "P2-8",
      title: "Disconnect & relink same/different user — monotone epochs & lineage revocation",
      async run(a) {
        await stack.resetRateLimitsBetweenScenarios();
        const masSub = "01JMASRELINKP2080000000008";
        const signup = await stack.completeFullNewUserSignup({ masSub, intent: "signup" });
        a.equal(signup.linkEpoch, 1);

        // Also attach an independent standalone session to User A
        const standaloneSid = randomUUID();
        await stack.moonPg.adminPool.query(
          `INSERT INTO auth.sessions(id, user_id, user_agent) VALUES ($1::uuid, $2::uuid, 'Mozilla/5.0 standalone')`,
          [standaloneSid, signup.moonUserId],
        );
        a.equal(await stack.isSessionAuthorized(signup.sessionId, signup.moonUserId), true);
        a.equal(await stack.isSessionAuthorized(standaloneSid, signup.moonUserId), true);

        // 1. Canonical platform disconnect -> epoch 2 link.unlinked -> delivered to Moon
        await stack.platformPg.adminPool.query(
          `select atum_private.unlink_app_account_owned($1::uuid, null, $2::uuid, 'member_disconnected', $3)`,
          [stack.constants.APP_ID, signup.principalId, `p2-8-unlink-2-${randomUUID()}`],
        );
        const unlinkDeliveries = await stack.signAndDeliverAllOutbox();
        a.equal(unlinkDeliveries.length, 1);
        a.equal(unlinkDeliveries[0].verified.operation, "link.unlinked");
        a.equal(unlinkDeliveries[0].verified.linkEpoch, 2);
        a.equal(unlinkDeliveries[0].applied.state, "applied");

        a.equal(unlinkDeliveries[0].verified.event.data.reason, "member_disconnected");
        // Immediately verify ID session revoked (authorized=false, RLS=0, refresh tokens purged)
        // while standalone session and recovery codes remain intact!
        a.equal(await stack.isSessionAuthorized(signup.sessionId, signup.moonUserId), false);
        a.equal(await stack.rlsReadProfilesCount(signup.sessionId, signup.moonUserId), 0);
        const rtLeft = (
          await stack.moonPg.adminPool.query(
            `SELECT count(*)::int AS n FROM auth.refresh_tokens WHERE session_id = $1::uuid`,
            [signup.sessionId],
          )
        ).rows[0].n;
        a.equal(rtLeft, 0);
        a.equal(await stack.isSessionAuthorized(standaloneSid, signup.moonUserId), true);
        const codesLeft = (
          await stack.moonPg.adminPool.query(
            `SELECT count(*)::int AS n FROM atum_id.codes WHERE user_id = $1::uuid AND active AND NOT spent`,
            [signup.moonUserId],
          )
        ).rows[0].n;
        a.ok(codesLeft >= 7, "Recovery codes preserved across disconnect");

        // Atum ID login while unlinked returns bridge (unlinked) and refuses minting
        const unlinkedLogin = await performLinkedLogin(stack, { masSub });
        a.equal(unlinkedLogin.statusRes.json?.state, "bridge");
        a.equal(unlinkedLogin.statusRes.json?.reason, "unlinked");

        // 2. Relink to SAME User A -> epoch 3
        const relinkSame = await linkViaNativePath(stack, signup.principalId, signup.moonUserId);
        a.equal(relinkSame.linkEpoch, 3);
        const loginEpoch3 = await performLinkedLogin(stack, { masSub });
        a.equal(loginEpoch3.statusRes.json?.state, "ready");
        a.equal(loginEpoch3.finishRes.status, 303);
        a.equal(await stack.isSessionAuthorized(loginEpoch3.sessionId, signup.moonUserId), true);
        // Old epoch-1 session NEVER revives
        a.equal(await stack.isSessionAuthorized(signup.sessionId, signup.moonUserId), false);

        // 3. Disconnect (epoch 4) & Relink to DIFFERENT User B (epoch 5)
        await stack.platformPg.adminPool.query(
          `select atum_private.unlink_app_account_owned($1::uuid, null, $2::uuid, 'member_disconnected', $3)`,
          [stack.constants.APP_ID, signup.principalId, `p2-8-unlink-4-${randomUUID()}`],
        );
        const unlink4 = await stack.signAndDeliverAllOutbox();
        a.equal(unlink4[0].verified.linkEpoch, 4);
        a.equal(await stack.isSessionAuthorized(loginEpoch3.sessionId, signup.moonUserId), false);

        const userB = await seedStandaloneMoonUser(stack.moonPg.adminPool, {
          email: "relink-user-b-p2-8@moon.test",
        });
        const relinkDiff = await linkViaNativePath(stack, signup.principalId, userB.userId);
        a.equal(relinkDiff.linkEpoch, 5);

        const loginEpoch5 = await performLinkedLogin(stack, { masSub });
        a.equal(loginEpoch5.statusRes.json?.state, "ready");
        a.equal(loginEpoch5.finishRes.status, 303);
        a.equal(await stack.isSessionAuthorized(loginEpoch5.sessionId, userB.userId), true);
        // User A's epoch-1 and epoch-3 sessions remain revoked, while User A's standalone session still works!
        a.equal(await stack.isSessionAuthorized(signup.sessionId, signup.moonUserId), false);
        a.equal(await stack.isSessionAuthorized(loginEpoch3.sessionId, signup.moonUserId), false);
        a.equal(await stack.isSessionAuthorized(standaloneSid, signup.moonUserId), true);
      },
    },

    // =========================================================================
    // P2-9: Suspension, deletion request and Google-less recovery
    // =========================================================================
    {
      id: "P2-9",
      title: "Suspension, deletion request and Google-less recovery",
      async run(a) {
        await stack.resetRateLimitsBetweenScenarios();
        const masSub = "01JMASDELETEP2090000000009";
        const signup = await stack.completeFullNewUserSignup({ masSub, intent: "signup" });
        a.equal(await stack.isSessionAuthorized(signup.sessionId, signup.moonUserId), true);

        // Suspension (0136) and a distinct accepted deletion request (0573)
        // both invoke suspend_principal_app_connections.
        const suspended = await stack.completeFullNewUserSignup({ masSub: "01JMASSUSPEND2090000000009" });
        await stack.platformPg.adminPool.query(
          `UPDATE atum.principals SET state = 'suspended' WHERE id = $1::uuid`,
          [suspended.principalId],
        );
        const suspension = await stack.signAndDeliverAllOutbox();
        a.equal(suspension.length, 1);
        a.equal(suspension[0].verified.event.data.reason, "membership_suspended");
        a.equal(await stack.isSessionAuthorized(suspended.sessionId, suspended.moonUserId), false);

        // Synthetic verified reauth fixture, as in the 0561 authority tests.
        const db = stack.platformPg.adminPool;
        const client = "DELCLIENT00000000000000000";
        const nonce = sha256Hex(randomUUID());
        const identity = [stack.constants.MAS_ISSUER, masSub, client];
        await db.query("select atum.account_deletion_status($1,$2,$3,$4)", [...identity, nonce]);
        await db.query("update atum_private.account_deletion_reauth_nonces set created_at=created_at-interval '1 second' where nonce_hash=$1", [nonce]);
        const now = Math.floor(Date.now()/1000);
        const deletion = await db.query("select atum.account_deletion_request($1,$2,$3,$4,$5,$6,false,$7,$8) as result",
          [...identity, randomUUID(), sha256Hex(randomUUID()), sha256Hex(randomUUID()), {
            signature: "valid", claims: { iss: identity[0], sub: masSub, aud: client, nonce_hash: nonce, auth_time: now, exp: now+3600 },
          }, sha256Hex(randomUUID())]);
        a.equal(deletion.rows[0].result.outcome, "accepted");
        a.equal((await db.query("select state from atum.principals where id=$1", [signup.principalId])).rows[0].state, "deleting");
        const suspDeliveries = await stack.signAndDeliverAllOutbox();
        a.equal(suspDeliveries.length, 1);
        a.equal(suspDeliveries[0].verified.operation, "link.unlinked");
        a.equal(suspDeliveries[0].verified.event.data.reason, "membership_suspended");
        a.equal(suspDeliveries[0].verified.event.data.data_disposition, "app_retains");
        a.equal(suspDeliveries[0].verified.linkEpoch, 2);
        a.equal(suspDeliveries[0].applied.state, "applied");

        a.equal((await stack.moonPg.adminPool.query("select count(*)::int n from auth.refresh_tokens where session_id=$1", [signup.sessionId])).rows[0].n, 0);
        // 2. Moon revokes ID session lineage, preserves user profile data, refuses ID-only resurrection
        a.equal(await stack.isSessionAuthorized(signup.sessionId, signup.moonUserId), false);
        a.equal(await stack.rlsReadProfilesCount(signup.sessionId, signup.moonUserId), 0);
        const profileKept = (
          await stack.moonPg.adminPool.query(`SELECT id FROM public.profiles WHERE id = $1::uuid`, [
            signup.moonUserId,
          ])
        ).rows.length;
        a.equal(profileKept, 1, "User profile data preserved on membership_suspended");

        // Deleting principal cannot obtain a new Atum ID grant at OP (identity_denied -> access_denied)
        stack.fakeMas.setDefaultSub(masSub);
        stack.fakeMas.clearFaults();
        const deadBrowser = stack.createBrowserAgent();
        const deadStep = await deadBrowser.startToConsent({ intent: "login" });
        a.equal(deadStep.stage, "early_callback", "Deleting principal must be rejected before consent");
        a.equal(new URL(deadStep.callbackUrl).searchParams.get("error"), "access_denied");

        // 3. Clean-browser Google-less recovery restores access to EXACT SAME Moon Auth UUID!
        // Disable MAS and OP completely during recovery to prove ZERO Google/MAS/OP dependency!
        stack.faults.masDown = true;
        stack.faults.opDown = true;
        try {
          const cleanBrowser = stack.createBrowserAgent(); // fresh browser, zero cookies!
          const boot = await cleanBrowser.moonCall("start", {
            method: "GET",
            headers: { "x-atum-intent": "recover", "x-atum-destination": "readings" },
          });
          a.equal(boot.status, 200);
          const tx = boot.json.tx;

          // Redeem unused saved recovery code #1 (code #0 was spent during initial enrollment confirmation)
          const redeemRes = await cleanBrowser.postMoon("recovery", tx, {
            action: "redeem",
            code: signup.recoveryCodes[1],
          });
          a.equal(redeemRes.status, 200);
          a.equal(redeemRes.json?.state, "save");
          a.equal(redeemRes.json?.codes?.length, 8);
          const replacementCodes = redeemRes.json.codes;

          // Confirm one of the freshly rotated replacement codes
          const confirmRes = await cleanBrowser.postMoon("recovery", tx, {
            action: "confirm",
            code: replacementCodes[0],
          });
          a.equal(confirmRes.status, 200);
          a.equal(confirmRes.json?.state, "confirmed");

          // Finish -> mints real atum-recovery/1 Moon session for the EXACT SAME Moon Auth UUID!
          const finishRes = await cleanBrowser.postMoon("decision", tx, { action: "finish" });
          a.equal(finishRes.status, 303);
          a.equal(finishRes.location, `${stack.constants.MOON_ORIGIN}/readings`);
          const recoveredSid = cleanBrowser.extractSessionIdFromSetCookies(finishRes.setCookies);
          a.ok(recoveredSid);
          a.equal(await stack.isSessionAuthorized(recoveredSid, signup.moonUserId), true);
          a.equal(await stack.rlsReadProfilesCount(recoveredSid, signup.moonUserId), 1);

          // Spent recovery code cannot be replayed
          const replayBrowser = stack.createBrowserAgent();
          const rBoot = await replayBrowser.moonCall("start", {
            method: "GET",
            headers: { "x-atum-intent": "recover", "x-atum-destination": "readings" },
          });
          const replayRes = await replayBrowser.postMoon("recovery", rBoot.json.tx, {
            action: "redeem",
            code: signup.recoveryCodes[1],
          });
          a.equal(replayRes.status, 403);
          a.equal(replayRes.json?.state, "refused");
        } finally {
          stack.faults.masDown = false;
          stack.faults.opDown = false;
        }
      },
    },

    // =========================================================================
    // P2-10: Lost acknowledgements, lease recovery, fenced cancellation and activation
    // =========================================================================
    {
      id: "P2-10",
      title: "Lost acknowledgements, lease recovery, fenced cancellation and activation",
      async run(a) {
        await stack.resetRateLimitsBetweenScenarios();
        const masSub = "01JMASCRASHP21000000000010";
        stack.fakeMas.setDefaultSub(masSub);
        stack.fakeMas.clearFaults();
        const browser = stack.createBrowserAgent();
        const consent = await browser.startToConsent({ intent: "signup" });
        await browser.submitConsentAndCallback({
          tx: consent.tx,
          consentForm: consent.consentForm,
          decision: "approve",
        });
        const tx = consent.tx;
        a.equal((await browser.postMoon("status", tx)).json?.state, "choose");

        const loginRow = (
          await stack.moonPg.adminPool.query(
            `SELECT login_id, revision, installation, subject FROM atum_id.logins WHERE tx = $1`,
            [tx],
          )
        ).rows[0];
        const pair = {
          issuer: stack.constants.registration.launchIssuer,
          subject: loginRow.subject,
          installation: loginRow.installation,
        };

        const owner = { loginId: loginRow.login_id, revision: loginRow.revision };
        const loseAck = (name, before = false) => ({
          ...stack.moonStore,
          async [name](args) {
            if (!before) await stack.moonStore[name](args);
            throw new Error("lost_ack");
          },
        });
        const provision = (store) => stack.moon.idLink.provisionIdentity(store, stack.moonAdmin.auth.admin, pair, owner);
        await a.rejects(provision(loseAck("reserve_atum_id_identity")), /lost_ack/);
        const reserved = (await stack.moonPg.adminPool.query("select * from atum_id.reservations where installation=$1", [pair.installation])).rows[0];
        a.equal(reserved.user_id, null);
        // Profile and attach are one transaction. Interrupt immediately before
        // it, then drop its ack and retry from durable state.
        // Boundary 1: Crash / lost HTTP response right AFTER Auth createUser commits
        stack.faults.dropAuthCreateResponseOnce = true;
        await a.rejects(provision(loseAck("attach_atum_id_identity", true)), /lost_ack/);
        a.equal(stack.faults.dropAuthCreateResponseOnce, false);
        const auth = (await stack.moonPg.adminPool.query("select id from auth.users where email=$1", [reserved.address])).rows;
        a.equal(auth.length, 1);
        a.equal((await stack.moonPg.adminPool.query("select id from profiles where id=$1", [auth[0].id])).rowCount, 0);
        await a.rejects(provision(loseAck("attach_atum_id_identity")), /lost_ack/);
        const prov1 = await stack.moon.idLink.provisionIdentity(
          stack.moonStore,
          stack.moonAdmin.auth.admin,
          pair,
          { loginId: loginRow.login_id, revision: loginRow.revision },
        );
        a.equal(prov1.userId, auth[0].id);
        a.equal(prov1.lease.operation, reserved.operation);
        a.ok(prov1.userId, "provisionIdentity must recover lost createUser response via lookup_atum_id_auth");

        // Boundary 2: Retry attach after profile + shadow commit -> idempotent conflict_same on exact same UUID
        const attachRetry = await stack.moonStore.attach_atum_id_identity({
          ...prov1.lease,
          ...pair,
          userId: prov1.userId,
        });
        a.deepEqual(attachRetry, { outcome: "conflict_same", userId: prov1.userId });

        // Boundary 3: Worker crash + lease expiry -> new generation reclaims lease, stale lease fenced
        await stack.moonPg.adminPool.query(
          `UPDATE atum_id.reservations SET lease_until = now() - interval '1 second' WHERE operation = $1::uuid`,
          [prov1.lease.operation],
        );
        const reclaimedLease = await stack.moonStore.reserve_atum_id_identity({
          ...pair,
          loginId: loginRow.login_id,
          revision: loginRow.revision,
          operation: randomUUID(),
          address: "atum+" + randomBytes(16).toString("hex") + "@identity.invalid",
        });
        a.equal(reclaimedLease.operation, prov1.lease.operation);
        a.equal(reclaimedLease.generation, 2);
        await a.rejects(stack.moonStore.lookup_atum_id_auth(prov1.lease));

        // Boundary 4: Lost claim.create HTTP response after Platform PG17 commit -> replay returns 200 token_returned=false
        const interrupted = await browser.postMoon("decision", tx, { action: "create" },
          { storeOverride: loseAck("begin_atum_id_claim") });
        a.equal(interrupted.status, 503);
        stack.faults.dropClaimCreateResponseOnce = true;
        const createDrop = await browser.postMoon("decision", tx, { action: "create" });
        a.equal(stack.faults.dropClaimCreateResponseOnce, false);
        a.equal(createDrop.status, 202);
        a.equal(createDrop.json?.state, "pending");

        // Retry with same tx -> Platform replays 200 (no token), Moon marks pending(sending=false) and checks /link/status (open)
        const createReplay = await browser.postMoon("decision", tx, { action: "create" },
          { storeOverride: loseAck("pending_atum_id_claim") });
        a.equal(createReplay.status, 503);
        a.equal((await browser.postMoon("status", tx)).status, 202);
        const pendingClaimRow = (
          await stack.moonPg.adminPool.query(
            `SELECT claim_id FROM atum_id.attempts WHERE login_id = $1::uuid`,
            [loginRow.login_id],
          )
        ).rows[0];
        a.ok(pendingClaimRow?.claim_id, "Replayed claim_id persisted cleanly");

        // Never abandon a replay with no token. Fence the grant and require
        // a positive cancellation receipt on the original browser transaction.
        const oldClaim = pendingClaimRow.claim_id;
        a.equal((await stack.platformPg.adminPool.query(
          "update atum_id.grants set revoked_at=now() where installation=$1 returning ref", [pair.installation])).rowCount, 1);
        await browser.postMoon("status", tx);
        a.equal((await stack.platformPg.adminPool.query("select status from atum.app_claims where id=$1", [oldClaim])).rows[0].status, "revoked");
        a.equal((await stack.moonPg.adminPool.query("select fenced_at is not null as fenced from atum_id.attempts where claim_id=$1", [oldClaim])).rows[0].fenced, true);
        a.equal((await stack.moonPg.adminPool.query("select id from auth.sessions where user_id=$1", [prov1.userId])).rowCount, 0);

        // Boundary 5: Lost HTTP response after POST /link/complete commits in Platform PG17
        // Use a second clean signup principal to test /link/complete commit -> dropped response -> fresh-assertion retry
        const masSub2 = "01JMASCRASHP21000000000011";
        stack.fakeMas.setDefaultSub(masSub2);
        const b2 = stack.createBrowserAgent();
        const c2 = await b2.startToConsent({ intent: "signup" });
        await b2.submitConsentAndCallback({ tx: c2.tx, consentForm: c2.consentForm, decision: "approve" });
        a.equal((await b2.postMoon("status", c2.tx)).json?.state, "choose");

        stack.faults.dropLinkCompleteResponseOnce = true;
        const dropCompleteRes = await b2.postMoon("decision", c2.tx, { action: "create" });
        // Even though /link/complete response dropped after commit, Moon reconciled via /link/status -> committed -> pending!
        a.equal(stack.faults.dropLinkCompleteResponseOnce, false);
        a.equal(dropCompleteRes.status, 202);
        a.equal(dropCompleteRes.json?.state, "pending");

        const attempt2 = (
          await stack.moonPg.adminPool.query(
            `SELECT a.claim_id, r.user_id, r.installation
               FROM atum_id.attempts a
               JOIN atum_id.reservations r USING (operation)
               JOIN atum_id.logins l ON l.login_id = a.login_id
              WHERE l.tx = $1`,
            [c2.tx],
          )
        ).rows[0];

        // Verify Platform PG17 has EXACTLY 1 receipt & 1 outbox row
        const platSingle = (
          await stack.platformPg.adminPool.query(
            `select
               (select count(*)::int from atum_id.receipts where claim_id = $1::uuid) as receipts,
               (select count(*)::int from atum.app_claim_lifecycle_outbox where claim_id = $1::uuid) as outbox`,
            [attempt2.claim_id],
          )
        ).rows[0];
        a.deepEqual(platSingle, { receipts: 1, outbox: 1 });

        // Boundary 6: Before outbox delivery -> Moon status is pending (202) and refuses session mint
        const preDeliveryStatus = await b2.postMoon("status", c2.tx);
        a.equal(preDeliveryStatus.status, 202);
        a.equal(preDeliveryStatus.json?.state, "pending");

        // Lose the receiver ack before settlement. The restarted delivery
        // pump must recover the same event after the worker lease expires.
        const signed = await stack.signNextLifecycleEnvelope();
        const lease = (await stack.platformPg.adminPool.query("select atum.claim_app_lifecycle_delivery(60) as lease")).rows[0].lease;
        a.equal((await stack.deliverLifecycleWireToMoon(lease.wire)).applied.state, "applied");
        await stack.platformPg.adminPool.query("update atum.app_claim_lifecycle_outbox set lease_expires_at=now()-interval '1 second' where id=$1", [signed.outboxId]);
        const redelivery = await stack.signAndDeliverAllOutbox();
        a.equal(redelivery.length, 1);
        a.equal(redelivery[0].eventId, signed.eventId);
        a.equal(redelivery[0].applied.state, "replayed");
        const postDeliveryStatus = await b2.postMoon("status", c2.tx);
        a.equal(postDeliveryStatus.status, 200);
        a.equal(postDeliveryStatus.json?.state, "enroll");

        // Enroll + confirm recovery codes
        const enr = await b2.postMoon("decision", c2.tx, { action: "enroll" });
        a.equal(enr.status, 200);
        const conf = await b2.postMoon("recovery", c2.tx, { action: "confirm", code: enr.json.codes[0] });
        a.equal(conf.status, 200);

        // Interrupt after mint, on either side of activation. Both attempts
        // must revoke the exact staged session without flushing its cookies.
        for (const before of [true, false]) {
          const retry = before ? { browser: b2, tx: c2.tx } : await performLinkedLogin(stack, { masSub: masSub2, finish: false });
          let staged;
          const store = loseAck("activate_atum_id_session", before);
          const crashFinish = await retry.browser.postMoon("decision", retry.tx, { action: "finish" }, {
            storeOverride: { ...store, activate_atum_id_session(args) {
              staged = args.sessionId;
              return store.activate_atum_id_session(args);
            } },
          });
          a.ok(staged);
          a.equal(crashFinish.status, 503);
          a.equal(retry.browser.extractSessionIdFromSetCookies(crashFinish.setCookies), null);
          a.equal(await stack.isSessionAuthorized(staged, attempt2.user_id), false);
          a.equal((await stack.moonPg.adminPool.query("select id from auth.sessions where user_id=$1", [attempt2.user_id])).rowCount, 0);
        }

        // Fresh login converges to the exact same UUID cleanly
        const recoveredLogin = await performLinkedLogin(stack, { masSub: masSub2 });
        a.equal(recoveredLogin.statusRes.json?.state, "ready");
        a.equal(recoveredLogin.finishRes.status, 303);
        a.equal(await stack.isSessionAuthorized(recoveredLogin.sessionId, attempt2.user_id), true);

        a.equal((await stack.moonPg.adminPool.query(`select count(*)::int n from auth.users u
          left join atum_id.reservations r on r.operation::text=u.raw_app_meta_data->>'atum_operation' and r.user_id=u.id
          where u.raw_app_meta_data ? 'atum_operation' and r.operation is null`)).rows[0].n, 0);
        // Boundary 8: Explicit quarantine on Auth conflict (email matches without immutable atum_operation marker)
        const qInst = randomUUID();
        const qSub = "ps_" + randomBytes(32).toString("base64url");
        const qAddr = `atum+${randomBytes(16).toString("hex")}@identity.invalid`;
        const qOp = randomUUID();
        const qLease = await stack.moonStore.reserve_atum_id_identity({
          issuer: stack.constants.registration.launchIssuer,
          subject: qSub,
          installation: qInst,
          launchId: randomUUID(),
          operation: qOp,
          address: qAddr,
        });
        await stack.moonPg.adminPool.query(
          `INSERT INTO auth.users(id, email, raw_app_meta_data) VALUES ($1::uuid, $2, '{}'::jsonb)`,
          [randomUUID(), qAddr],
        );
        const qLookup = await stack.moonStore.lookup_atum_id_auth(qLease);
        a.deepEqual(qLookup, { state: "conflict" });
        a.equal((await stack.moonPg.adminPool.query("select user_id from atum_id.reservations where operation=$1", [qOp])).rows[0].user_id, null);
      },
    },

    // =========================================================================
    // P2-11: Zero-Provisioning Proof + Positive Control Detector
    // =========================================================================
    {
      id: "P2-11",
      title: "Zero-Provisioning Proof + Positive Control Detector",
      async run(a) {
        await stack.resetRateLimitsBetweenScenarios();
        stack.fakeMas.resetMetrics();
        const masSub = "01JMASZEROPROVP21100000011";

        const db = stack.platformPg.adminPool;
        a.equal((await db.query("select principal from atum.principal_identities where subject=$1", [masSub])).rowCount, 0);
        const signup = await stack.completeFullNewUserSignup({ masSub, intent: "signup" });
        a.equal(signup.linkEpoch, 1);
        a.equal(await stack.isSessionAuthorized(signup.sessionId, signup.moonUserId), true);

        // Separate queries after COMMIT see deferred trigger effects.
        const afterCommit = await snapshotProvisioning(db, signup.principalId);
        a.equal((await db.query("select atum.claim_app_onboarding_first_value_delivery(60) as job")).rows[0].job, null);
        a.equal(stack.faults.unexpectedOutbound, 0);
        const zeroSnap = await snapshotProvisioning(stack.platformPg.adminPool, signup.principalId);
        for (const [table] of PROVISIONING_TABLES) {
          a.equal(afterCommit[table], 0);
          a.equal(zeroSnap[table], 0, `Expected 0 rows in ${table} after Atum ID flow`);
        }
        // Also confirm zero forbidden MAS endpoints called
        a.equal(stack.fakeMas.getMetrics().forbiddenCalls.length, 0);

        // Run the actual first-sign-in provisioning RPCs with a synthetic MAS identity.
        const start = (await db.query("select atum.matrix_agent_provision_begin($1) as r", [signup.principalId])).rows[0].r;
        a.equal(start.state, "create");
        const finish = (await db.query("select atum.matrix_agent_provision_finish($1,$2,$3,$4) as r",
          [signup.principalId, stack.constants.MAS_ISSUER, "MASagent11", `@${start.username}:atum.local`])).rows[0].r;
        a.equal(finish.state, "bound");
        const posSnap = await snapshotProvisioning(stack.platformPg.adminPool, signup.principalId);
        a.equal(
          posSnap["atum.matrix_agents"],
          1,
          "Positive control detector MUST catch explicit Atum provisioning",
        );
      },
    },

    // =========================================================================
    // P2-12: MAS outage & OP outage — Invariant 10
    // =========================================================================
    {
      id: "P2-12",
      title: "MAS outage & OP outage — Invariant 10",
      async run(a) {
        await stack.resetRateLimitsBetweenScenarios();
        const existingIdUser = shared.p2_1;
        const standaloneUser = await seedStandaloneMoonUser(stack.moonPg.adminPool, {
          email: "standalone-outage-p2-12@moon.test",
        });

        // 1. MAS outage
        stack.faults.masDown = true;
        try {
          const bMas = stack.createBrowserAgent();
          const t0 = Date.now();
          await a.rejects(bMas.startToConsent({ intent: "login" }), /MAS outage injected/);
          a.equal(stack.fakeMas.getMetrics().forbiddenCalls.length, 0);
          a.ok(Date.now() - t0 < 5000, "MAS outage failure must be bounded");

          // Moon standalone login & valid existing local ID session continue uninterrupted
          a.equal(await stack.isSessionAuthorized(standaloneUser.sessionId, standaloneUser.userId), true);
          a.equal(await stack.rlsReadProfilesCount(standaloneUser.sessionId, standaloneUser.userId), 1);
          a.equal(await stack.isSessionAuthorized(existingIdUser.sessionId, existingIdUser.moonUserId), true);
          a.equal(await stack.rlsReadProfilesCount(existingIdUser.sessionId, existingIdUser.moonUserId), 1);
        } finally {
          stack.faults.masDown = false;
        }

        // 2. OP outage (disconnect OP right before Moon callback token exchange)
        stack.fakeMas.setDefaultSub(existingIdUser.masSub);
        stack.fakeMas.clearFaults();
        const bOp = stack.createBrowserAgent();
        const opConsent = await bOp.startToConsent({ intent: "login" });
        a.equal(opConsent.stage, "consent");
        const beforeCb = await bOp.submitConsentAndCallback({
          tx: opConsent.tx,
          consentForm: opConsent.consentForm,
          decision: "approve",
          stopBeforeCallback: true,
        });

        stack.faults.opDown = true;
        try {
          const t0 = Date.now();
          const cbRes = await bOp.moonCall("callback", {
            method: "GET",
            pathQuery: new URL(beforeCb.callbackUrl).search,
          });
          a.equal(cbRes.status, 303);
          a.equal(cbRes.location, `${stack.constants.MOON_ORIGIN}/login/atum#failed`);
          a.ok(Date.now() - t0 < 5000, "OP outage failure must be bounded");

          // Existing Moon standalone & local ID sessions remain fully operational
          a.equal(await stack.isSessionAuthorized(standaloneUser.sessionId, standaloneUser.userId), true);
          a.equal(await stack.isSessionAuthorized(existingIdUser.sessionId, existingIdUser.moonUserId), true);
          a.equal(await stack.rlsReadProfilesCount(existingIdUser.sessionId, existingIdUser.moonUserId), 1);
        } finally {
          stack.faults.opDown = false;
        }
      },
    },

    // =========================================================================
    // P2-13: Moon outage, >5m delivery-lag pause & 24h ID session ceiling
    // =========================================================================
    {
      id: "P2-13",
      title: "Moon outage, >5m delivery-lag pause & 24h ID session ceiling",
      async run(a) {
        await stack.resetRateLimitsBetweenScenarios();
        // 1. Moon outage: Atum OP authentication + consent remain independent and operational
        const opOnlySub = "01JMASOPONLYP2130000000013";
        stack.fakeMas.setDefaultSub(opOnlySub);
        stack.fakeMas.clearFaults();
        const opBrowser = stack.createBrowserAgent();
        const proof = stack.moon.idClient.newProof();
        const authUrl = await stack.moon.idClient.authorizationUrl(stack.moonConfig, proof);
        stack.faults.moonDown = true;
        try {
          await a.rejects(opBrowser.startToConsent({ intent: "login" }), /moon_offline/);
          // Navigate a prepared authorization URL directly during Moon outage.
          let cur = authUrl.href;
          let reachedConsent = false;
          for (let hop = 0; hop < 8; hop++) {
            const resp = await opBrowser.tlsGetOrPost(cur, { method: "GET" });
            if (resp.status === 200 && new URL(cur).pathname.endsWith("/consent")) {
              reachedConsent = true;
              break;
            }
            a.ok(resp.location, "OP must redirect cleanly while Moon is offline");
            cur = new URL(resp.location, cur).href;
          }
          a.equal(reachedConsent, true, "Atum OP login & consent operate independently during Moon outage");

        } finally {
          stack.faults.moonDown = false;
        }

        // 2. >5m delivery-lag pause in Moon PG17
        const user = shared.p2_1;
        const lagLogin = await performLinkedLogin(stack, { masSub: user.masSub });
        a.equal(lagLogin.statusRes.json?.state, "ready");
        const activeSid = lagLogin.sessionId;
        a.equal(await stack.isSessionAuthorized(activeSid, user.moonUserId), true);

        // Inject >5 minute undelivered lifecycle lag
        // Prepare a verified transaction BEFORE lag hits so we can test BOTH new start refusal AND mid-flow status/mint refusal!
        stack.fakeMas.setDefaultSub(user.masSub);
        stack.fakeMas.clearFaults();
        const verifiedBeforeLag = stack.createBrowserAgent();
        const vConsent = await verifiedBeforeLag.startToConsent({ intent: "login" });
        await verifiedBeforeLag.submitConsentAndCallback({
          tx: vConsent.tx,
          consentForm: vConsent.consentForm,
          decision: "approve",
        });

        await stack.moonPg.adminPool.query(
          `UPDATE atum_id.configuration SET oldest_undelivered_at = now() - interval '301 seconds'`,
        );
        try {
          a.equal(await stack.isSessionAuthorized(activeSid, user.moonUserId), true);
          // A. New start is paused fail-closed while lag > 5m
          const pausedStartBrowser = stack.createBrowserAgent();
          const pausedStart = await pausedStartBrowser.startToConsent({ intent: "login" });
          a.equal(pausedStart.stage, "moon_redirect");
          a.equal(pausedStart.location, `${stack.constants.MOON_ORIGIN}/login/atum#failed`);

          // B. Already-verified login cannot resolve or mint while lag > 5m (503 unavailable)
          const pausedStatus = await verifiedBeforeLag.postMoon("status", vConsent.tx);
          a.equal(pausedStatus.status, 503);
          a.equal(pausedStatus.json?.state, "unavailable");
        } finally {
          await stack.moonPg.adminPool.query(
            `UPDATE atum_id.configuration SET oldest_undelivered_at = null, observed_at = now()`,
          );
        }

        // 3. 24-hour absolute ID session ceiling across refreshes
        // Before 24h: refresh succeeds and session is authorized
        await stack.moonPg.adminPool.query(
          `INSERT INTO auth.refresh_tokens(session_id, parent) VALUES ($1::uuid, 'r1')`,
          [activeSid],
        );
        a.equal(await stack.isSessionAuthorized(activeSid, user.moonUserId), true);
        a.equal(await stack.rlsReadProfilesCount(activeSid, user.moonUserId), 1);

        // Advance session age past 24 hours
        await stack.moonPg.adminPool.query(
          `UPDATE atum_id.logins SET minted_at = now() - interval '24 hours 1 second' WHERE session_id = $1::uuid`,
          [activeSid],
        );
        a.equal(await stack.isSessionAuthorized(activeSid, user.moonUserId), false);
        a.equal(await stack.rlsReadProfilesCount(activeSid, user.moonUserId), 0);
        await a.rejects(
          stack.moonPg.adminPool.query(
            `INSERT INTO auth.refresh_tokens(session_id, parent) VALUES ($1::uuid, 'r2')`,
            [activeSid],
          ),
          undefined,
          "Refresh past 24h absolute ID session ceiling must be rejected by PG17",
        );
      },
    },

    // =========================================================================
    // P2-14: 20-way concurrent race storm
    // =========================================================================
    {
      id: "P2-14",
      title: "20-way concurrent race storm",
      async run(a) {
        await stack.resetRateLimitsBetweenScenarios();
        const raceSub = "01JMASRACE20P2140000000014";
        stack.fakeMas.setDefaultSub(raceSub);
        stack.fakeMas.clearFaults();

        // Prepare 20 independent real OIDC-verified browser transactions for the SAME fresh principal
        // (staggering startToConsent sequentially keeps Fake MAS cookie sessions clean while all 20 hold
        // valid never_linked grants, opaque bearer tokens, and unique attempt secrets before the storm!)
        const contenders = [];
        for (let i = 0; i < 20; i++) {
          const browser = stack.createBrowserAgent();
          const consent = await browser.startToConsent({ intent: "signup" });
          a.equal(consent.stage, "consent", `Contender ${i} reached consent`);
          const cb = await browser.submitConsentAndCallback({
            tx: consent.tx,
            consentForm: consent.consentForm,
            decision: "approve",
          });
          a.equal(cb.cbResp.status, 303);
          const csrf = await browser.getCsrf(consent.tx);
          contenders.push({ browser, tx: consent.tx, csrf });
        }

        // Launch ALL 20 concurrent first-attempt creations simultaneously!
        const authBefore = (await stack.moonPg.adminPool.query("select count(*)::int n from auth.users")).rows[0].n;
        const stormResults = await Promise.allSettled(
          contenders.map(({ browser, tx, csrf }) =>
            browser.moonCall("decision", {
              method: "POST",
              fields: { tx, csrf, action: "create" },
            }),
          ),
        );

        // Verify zero unhandled crashes / SQL deadlocks; controlled statuses only
        const settled = stormResults.filter((r) => r.status === "fulfilled").map((r) => r.value);
        a.equal(settled.length, 20, "All 20 concurrent attempts must settle cleanly without deadlocks");
        const accepted202 = settled.filter((r) => r.status === 202).length;
        a.ok(accepted202 >= 1);
        a.ok(settled.every((r) => (r.status === 202 && r.json?.state === "pending") ||
          (r.status === 503 && r.json?.state === "unavailable") ||
          (r.status === 403 && r.json?.state === "refused") || r.status === 409 || r.status === 429));
        a.ok(settled.every((r) => !r.setCookies.some((c) => c.startsWith("sb-"))));
        a.equal((await stack.moonPg.adminPool.query("select count(*)::int n from auth.users")).rows[0].n, authBefore + 1);
        a.equal(stack.faults.deadlocks, 0);

        // Resolve platform principal & verify EXACTLY ONE Auth user, ONE reservation, ONE receipt, ONE outbox event!
        const platInfo = (
          await stack.platformPg.adminPool.query(
            `select pi.principal, i.id as installation_id, s.subject_token
               from atum.principal_identities pi
               join atum.app_installations i on i.principal = pi.principal and i.app_id = $1::uuid
               join atum.app_subjects s on s.id = i.subject_id
              where pi.subject = $2`,
            [stack.constants.APP_ID, raceSub],
          )
        ).rows[0];
        a.ok(platInfo);

        const platRaceCheck = (
          await stack.platformPg.adminPool.query(
            `select
               (select count(*)::int from atum_id.receipts where installation_id = $1::uuid) as receipts,
               (select count(*)::int from atum.app_claim_lifecycle_outbox where installation_id = $1::uuid and event_type = 'claim.redeemed') as outbox_rows,
               (select count(*)::int from atum.app_account_links where installation_id = $1::uuid and authority_state = 'active') as active_links`,
            [platInfo.installation_id],
          )
        ).rows[0];
        a.deepEqual(platRaceCheck, { receipts: 1, outbox_rows: 1, active_links: 1 });

        const moonRaceCheck = (
          await stack.moonPg.adminPool.query(
            `select
               (select count(*)::int from atum_id.reservations where installation = $1::uuid) as reservations,
               (select count(*)::int from public.atum_shadow_identities where installation_id = $1::uuid) as shadows`,
            [platInfo.installation_id],
          )
        ).rows[0];
        a.deepEqual(moonRaceCheck, { reservations: 1, shadows: 1 });

        // Concurrent native claim + shadow launch races against the active pending ID claim must be fenced!
        const reservedUserId = (
          await stack.moonPg.adminPool.query(
            `SELECT user_id FROM atum_id.reservations WHERE installation = $1::uuid`,
            [platInfo.installation_id],
          )
        ).rows[0].user_id;
        const ref = stack.moon.claims.externalAccountRefHash(reservedUserId);
        const [nativeRace, launchRace] = await Promise.all([
          stack.moonPg.servicePool.query(`SELECT public.begin_atum_native_claim($1::uuid, $2) AS r`, [
            reservedUserId,
            ref,
          ]),
          stack.moonPg.servicePool.query(
            `SELECT * FROM public.reserve_atum_launch($1::uuid, 'shadow', $2, $3, $4::uuid, null, 'readings', $5::uuid, $6::uuid)`,
            [
              randomUUID(),
              stack.constants.registration.launchIssuer,
              platInfo.subject_token,
              platInfo.installation_id,
              stack.constants.APP_ID,
              stack.constants.APP_VERSION_ID,
            ],
          ),
        ]);
        a.equal(nativeRace.rows[0].r.state, "conflict", "Native claim must be blocked while ID attempt is pending");
        a.equal(launchRace.rows[0].outcome, "not_linked", "Shadow launch must be blocked while ID reservation is unpromoted");

        const attempts = await stack.moonPg.adminPool.query("select a.claim_id from atum_id.attempts a join atum_id.reservations r using(operation) where r.installation=$1", [platInfo.installation_id]);
        a.equal(attempts.rowCount, 1);
        a.ok(attempts.rows[0].claim_id);
        // Compete with claim supersession and disconnect while delivery is in flight.
        const signed = await stack.signNextLifecycleEnvelope();
        const [applied] = await Promise.all([
          stack.deliverLifecycleWireToMoon(signed.wire),
          stack.platformPg.adminPool.query("select atum_private.unlink_app_account_owned($1,null,$2,'member_disconnected',$3)",
            [stack.constants.APP_ID, platInfo.principal, randomUUID()]),
          stack.moonPg.adminPool.query("update public.atum_link_claims set status='superseded', terminal_at=now() where claim_id=$1 and status='pending'", [attempts.rows[0].claim_id])
            .catch((err) => { if (err.code !== "42501" || err.message !== "atum_id_claim_protected") throw err; }),
        ]);
        a.equal(applied.applied.state, "applied");
        const deliveries = await stack.signAndDeliverAllOutbox();
        a.equal(deliveries.length, 2);
        a.equal((await stack.moonPg.adminPool.query("select user_id from public.atum_account_links where installation_id=$1 and unlinked_at is null", [platInfo.installation_id])).rowCount, 0);
        a.equal((await stack.moonPg.adminPool.query("select status from public.atum_link_claims where claim_id=$1", [attempts.rows[0].claim_id])).rows[0].status, "redeemed");
        a.equal((await stack.moonPg.adminPool.query("select id from auth.sessions where user_id=$1", [reservedUserId])).rowCount, 0);
        a.equal(stack.faults.deadlocks, 0);
      },
    },

    // =========================================================================
    // P2-15: Mid-flow client disablement at every boundary
    // =========================================================================
    {
      id: "P2-15",
      title: "Mid-flow client disablement at every boundary",
      async run(a) {
        await stack.resetRateLimitsBetweenScenarios();
        const setStatus = async (status) => {
          await stack.platformPg.adminPool.query(
            `UPDATE atum_id.clients SET status = $1 WHERE client_id = $2`,
            [status, stack.constants.CLIENT_ID],
          );
        };

        try {
          // Retain a real completed tuple for an authenticated receipt retry.
          let original;
          stack.faults.beforeComplete = async (args) => { original = args; };
          const committed = await stack.completeFullNewUserSignup({ masSub: "01JMASSTATUSP2150000000001" });
          const receipt = (await stack.platformPg.adminPool.query("select claim_id from atum_id.receipts where installation_id=$1", [committed.installationId])).rows[0];
          a.equal(receipt.claim_id, committed.claimId);
          a.equal(original.claimId, committed.claimId);
          a.equal((await stack.moon.idClient.linkRequest(stack.moonConfig, original, stack.seamTransport)).installation_id, committed.installationId);
          // Boundary 1: Disable BEFORE MAS (/authorize)
          stack.fakeMas.resetMetrics();
          await setStatus("disabled");
          const b1 = stack.createBrowserAgent();
          const step1 = await b1.startToConsent({ intent: "login" });
          a.equal(step1.stage, "op_error");
          a.equal(step1.status, 400);
          a.equal(step1.headers.get("atum-id-error"), "invalid_client");
          a.equal(stack.fakeMas.getMetrics().authorizeCalls.length, 0, "Zero MAS calls when disabled before MAS");

          await a.rejects(stack.moon.idClient.linkRequest(stack.moonConfig, original, stack.seamTransport),
            (err) => err?.code === "invalid_client");

          // Boundary 2: Disable BEFORE consent decision
          await setStatus("live");
          const sub2 = "01JMASDIS2P215000000000002";
          stack.fakeMas.setDefaultSub(sub2);
          stack.fakeMas.clearFaults();
          const b2 = stack.createBrowserAgent();
          const c2 = await b2.startToConsent({ intent: "signup" });
          a.equal(c2.stage, "consent");
          await setStatus("disabled");
          const dec2 = await b2.submitConsentAndCallback({
            tx: c2.tx,
            consentForm: c2.consentForm,
            decision: "approve",
          });
          a.equal(dec2.stage, "decision_refused");
          a.equal(dec2.decResp.status, 401);

          // Boundary 3: Disable BEFORE /token exchange
          await setStatus("live");
          const sub3 = "01JMASDIS3P215000000000003";
          stack.fakeMas.setDefaultSub(sub3);
          const b3 = stack.createBrowserAgent();
          const c3 = await b3.startToConsent({ intent: "signup" });
          const preCb3 = await b3.submitConsentAndCallback({
            tx: c3.tx,
            consentForm: c3.consentForm,
            decision: "approve",
            stopBeforeCallback: true,
          });
          await setStatus("disabled");
          const cb3 = await b3.moonCall("callback", {
            method: "GET",
            pathQuery: new URL(preCb3.callbackUrl).search,
          });
          a.equal(cb3.status, 303);
          a.equal(cb3.location, `${stack.constants.MOON_ORIGIN}/login/atum#failed`);
          a.equal((await stack.platformPg.adminPool.query(`select count(*)::int n from atum_id.grants g
            join atum.principal_identities p using(principal) where p.subject=$1 and g.issued_at is not null`, [sub3])).rows[0].n, 0);

          // Boundary 4: Disable BEFORE /link/complete (and verify re-enabling NEVER revives fenced grant!)
          await setStatus("live");
          const sub4 = "01JMASDIS4P215000000000004";
          stack.fakeMas.setDefaultSub(sub4);
          const b4 = stack.createBrowserAgent();
          const c4 = await b4.startToConsent({ intent: "signup" });
          await b4.submitConsentAndCallback({
            tx: c4.tx,
            consentForm: c4.consentForm,
            decision: "approve",
          });
          a.equal((await b4.postMoon("status", c4.tx)).json?.state, "choose");

          let completion;
          stack.faults.beforeComplete = async (args) => {
            completion = args;
            await setStatus("disabled");
          };
          const comp4 = await b4.postMoon("decision", c4.tx, { action: "create" });
          // Moon receives 401 invalid_client -> throws EndpointError -> 503/403 (no redemption committed!)
          a.ok(completion);
          a.equal(comp4.status, 503);
          const login = (await stack.moonPg.adminPool.query("select sealed from atum_id.logins where tx=$1", [c4.tx])).rows[0];
          const attempt = stack.moon.idStore.unseal(stack.moonConfig, c4.tx, login.sealed).grant.identity.atum_link_attempt;
          await a.rejects(stack.moon.idClient.linkRequest(stack.moonConfig, completion, stack.seamTransport),
            (err) => err?.code === "invalid_client");
          const outbox4 = (
            await stack.platformPg.adminPool.query(
              `select count(*)::int as n from atum.app_claim_lifecycle_outbox o
                 join atum.app_installations i on i.id = o.installation_id
                 join atum.principal_identities pi on pi.principal = i.principal
                where pi.subject = $1`,
              [sub4],
            )
          ).rows[0].n;
          a.equal(outbox4, 0, "Zero redemption/outbox when disabled before /link/complete");

          // Boundary 5: Disable BEFORE /link/status (receipt retry) -> immediate 401 invalid_client
          await a.rejects(
            stack.moon.idClient.linkRequest(
              stack.moonConfig,
              { claimId: completion.claimId, attempt },
              stack.seamTransport,
            ),
            (err) => err?.code === "invalid_client",
          );

          // While client is STILL disabled, linked-user clean-browser recovery stays 100% operational!
          const linkedUser = shared.p2_1;
          const recBrowser = stack.createBrowserAgent();
          const rBoot = await recBrowser.moonCall("start", {
            method: "GET",
            headers: { "x-atum-intent": "recover", "x-atum-destination": "readings" },
          });
          a.equal(rBoot.status, 200);
          const rRedeem = await recBrowser.postMoon("recovery", rBoot.json.tx, {
            action: "redeem",
            code: linkedUser.recoveryCodes[2],
          });
          a.equal(rRedeem.status, 200);
          a.equal(rRedeem.json?.state, "save");
          const rConf = await recBrowser.postMoon("recovery", rBoot.json.tx, {
            action: "confirm",
            code: rRedeem.json.codes[0],
          });
          a.equal(rConf.status, 200);
          const rFin = await recBrowser.postMoon("decision", rBoot.json.tx, { action: "finish" });
          a.equal(rFin.status, 303);
          const rSid = recBrowser.extractSessionIdFromSetCookies(rFin.setCookies);
          a.equal(await stack.isSessionAuthorized(rSid, linkedUser.moonUserId), true);

          // Incident revocation must still reach Moon while the OP is disabled.
          await stack.platformPg.adminPool.query("select atum_private.unlink_app_account_owned($1,null,$2,'member_disconnected',$3)",
            [stack.constants.APP_ID, committed.principalId, randomUUID()]);
          a.equal((await stack.signAndDeliverAllOutbox())[0].applied.state, "applied");
          a.equal(await stack.isSessionAuthorized(committed.sessionId, committed.moonUserId), false);

          // Re-enable client and confirm fenced grant from Boundary 4 is NEVER revived!
          await setStatus("live");
          const retryAfterReenable = await b4.postMoon("decision", c4.tx, { action: "create" });
          a.equal(retryAfterReenable.status, 202);
          await a.rejects(stack.moon.idClient.linkRequest(stack.moonConfig, completion, stack.seamTransport),
            (err) => err?.code === "invalid_token" || err?.code === "link_denied");
          a.equal((await b4.postMoon("status", c4.tx)).status, 202);
          a.equal((await stack.platformPg.adminPool.query("select status from atum.app_claims where id=$1", [completion.claimId])).rows[0].status, "revoked");
          const outbox4After = (
            await stack.platformPg.adminPool.query(
              `select count(*)::int as n from atum.app_claim_lifecycle_outbox o
                 join atum.app_installations i on i.id = o.installation_id
                 join atum.principal_identities pi on pi.principal = i.principal
                where pi.subject = $1`,
              [sub4],
            )
          ).rows[0].n;
          a.equal(outbox4After, 0, "Re-enabling client must never revive fenced grant");
        } finally {
          await setStatus("live");
        }
      },
    },

    // =========================================================================
    // P2-16: Lifecycle delivery chaos
    // =========================================================================
    {
      id: "P2-16",
      title: "Lifecycle delivery chaos",
      async run(a) {
        await stack.resetRateLimitsBetweenScenarios();
        // Start a brand-new user and pause BEFORE lifecycle delivery
        const masSub = "01JMASCHAOSP21600000000016";
        stack.fakeMas.setDefaultSub(masSub);
        stack.fakeMas.clearFaults();
        const b = stack.createBrowserAgent();
        const c = await b.startToConsent({ intent: "signup" });
        await b.submitConsentAndCallback({ tx: c.tx, consentForm: c.consentForm, decision: "approve" });
        a.equal((await b.postMoon("status", c.tx)).json?.state, "choose");
        a.equal((await b.postMoon("decision", c.tx, { action: "create" })).status, 202);

        const attemptInfo = (
          await stack.moonPg.adminPool.query(
            `SELECT a.claim_id, a.ref, r.user_id, r.installation, r.subject
               FROM atum_id.attempts a
               JOIN atum_id.reservations r USING (operation)
               JOIN atum_id.logins l ON l.login_id = a.login_id
              WHERE l.tx = $1`,
            [c.tx],
          )
        ).rows[0];

        // 1. No session before valid delivery
        const preStatus = await b.postMoon("status", c.tx);
        a.equal(preStatus.status, 202);
        a.equal(preStatus.json?.state, "pending");

        // 2. Invalid Ed25519 signature rejected fail-closed
        const badSigWire = stack.signCustomLifecycleV2({
          operation: "claim.redeemed",
          linkEpoch: 1,
          claimId: attemptInfo.claim_id,
          installationId: attemptInfo.installation,
          pairwiseSubject: attemptInfo.subject,
          externalAccountRefHash: attemptInfo.ref,
          tamperSignature: true,
        });
        await a.rejects(
          stack.deliverLifecycleWireToMoon(badSigWire),
          (err) => err?.reason === "lifecycle_signature_invalid",
        );

        // 3. Stale/prior app version rejected on claim.redeemed (only allowed on unlink cleanup)
        const staleVerWire = stack.signCustomLifecycleV2({
          operation: "claim.redeemed",
          appVersionId: stack.constants.PRIOR_APP_VERSION_ID,
          linkEpoch: 1,
          claimId: attemptInfo.claim_id,
          installationId: attemptInfo.installation,
          pairwiseSubject: attemptInfo.subject,
          externalAccountRefHash: attemptInfo.ref,
        });
        await a.rejects(
          stack.deliverLifecycleWireToMoon(staleVerWire),
          (err) => err?.reason === "lifecycle_binding_invalid",
        );

        // Quarantine a real signed event. Only the schema quarantine is
        // operator-requeueable. A transient failure is not a dead letter.
        const signed1 = await stack.signNextLifecycleEnvelope();
        const db = stack.platformPg.adminPool;
        a.equal((await db.query("select atum.quarantine_app_lifecycle_envelope($1,$2,'payload_schema_invalid') as ok",
          [signed1.outboxId, signed1.wire.key_id])).rows[0].ok, true);
        a.equal((await db.query("select event_id from atum.app_lifecycle_dead_letters where outbox_id=$1", [signed1.outboxId])).rows[0].event_id, signed1.eventId);
        a.equal((await stack.signAndDeliverAllOutbox()).length, 0);
        const refused = await b.postMoon("decision", c.tx, { action: "finish" });
        a.equal(refused.status, 202);
        a.equal(b.extractSessionIdFromSetCookies(refused.setCookies), null);
        a.equal((await db.query("select atum.requeue_app_lifecycle_envelope($1) as ok", [signed1.outboxId])).rows[0].ok, true);
        const [lease1] = await stack.signAndDeliverAllOutbox();
        a.equal(lease1.eventId, signed1.eventId);
        a.equal(lease1.applied.state, "applied");
        const dupApply = await stack.deliverLifecycleWireToMoon(lease1.wire);
        a.equal(dupApply.applied.state, "replayed");

        // Same event_id with altered payload digest -> event_conflict!
        const conflictWire = stack.signCustomLifecycleV2({
          operation: "claim.redeemed",
          eventId: lease1.wire.event_id,
          linkEpoch: 2,
          claimId: attemptInfo.claim_id,
          installationId: attemptInfo.installation,
          pairwiseSubject: attemptInfo.subject,
          externalAccountRefHash: attemptInfo.ref,
        });
        const conflictRes = await stack.deliverLifecycleWireToMoon(conflictWire);
        a.equal(conflictRes.applied.state, "event_conflict");

        // Complete User A enrollment & activate epoch-1 ID session
        const enr = await b.postMoon("decision", c.tx, { action: "enroll" });
        await b.postMoon("recovery", c.tx, { action: "confirm", code: enr.json.codes[0] });
        const fin = await b.postMoon("decision", c.tx, { action: "finish" });
        const userASid = b.extractSessionIdFromSetCookies(fin.setCookies);
        a.equal(await stack.isSessionAuthorized(userASid, attemptInfo.user_id), true);

        // 5. Higher-epoch relink (epoch 3) for User B WITHOUT intervening epoch-2 unlink!
        const userB = await seedStandaloneMoonUser(stack.moonPg.adminPool, {
          email: "chaos-user-b-p2-16@moon.test",
        });
        const refB = stack.moon.claims.externalAccountRefHash(userB.userId);
        const natB = (
          await stack.moonPg.servicePool.query(
            `SELECT public.begin_atum_native_claim($1::uuid, $2) AS r`,
            [userB.userId, refB],
          )
        ).rows[0].r;
        const claimB = randomUUID();
        await stack.moonPg.adminPool.query(
          `UPDATE public.atum_link_claims SET claim_id = $1::uuid, status = 'pending', expires_at = now() + interval '5 minutes'
            WHERE id = $2::uuid`,
          [claimB, natB.attemptId],
        );
        const relinkEpoch3Wire = stack.signCustomLifecycleV2({
          operation: "claim.redeemed",
          linkEpoch: 3,
          claimId: claimB,
          installationId: attemptInfo.installation,
          pairwiseSubject: attemptInfo.subject,
          externalAccountRefHash: refB,
        });
        const relink3Res = await stack.deliverLifecycleWireToMoon(relinkEpoch3Wire);
        a.equal(relink3Res.applied.state, "applied");

        // User A's epoch-1 ID session MUST be immediately revoked even though epoch-2 unlink never arrived!
        a.equal(await stack.isSessionAuthorized(userASid, attemptInfo.user_id), false);
        a.equal(await stack.rlsReadProfilesCount(userASid, attemptInfo.user_id), 0);

        // 6. Out-of-order late epoch-2 unlink arrives AFTER epoch-3 relink -> discarded safely, does NOT revoke epoch 3!
        const lateUnlink2Wire = stack.signCustomLifecycleV2({
          operation: "link.unlinked",
          linkEpoch: 2,
          installationId: attemptInfo.installation,
          pairwiseSubject: attemptInfo.subject,
          externalAccountRefHash: attemptInfo.ref,
          unlinkReason: "member_disconnected",
        });
        const lateRes = await stack.deliverLifecycleWireToMoon(lateUnlink2Wire);
        a.equal(lateRes.applied.state, "replayed", "Late lower-epoch unlink must be discarded as replayed");
        const lateEventRow = (
          await stack.moonPg.adminPool.query(
            `SELECT application_state FROM public.atum_link_events WHERE event_id = $1::uuid`,
            [lateUnlink2Wire.event_id],
          )
        ).rows[0];
        a.equal(lateEventRow.application_state, "discarded");

        // Verify epoch stays 3 and User B remains the active link!
        const stateRow = (
          await stack.moonPg.adminPool.query(
            `SELECT s.greatest_link_epoch, s.last_operation, l.user_id
               FROM public.atum_link_installation_state s
               JOIN public.atum_account_links l ON l.installation_id = s.installation_id AND l.unlinked_at IS NULL
              WHERE s.installation_id = $1::uuid`,
            [attemptInfo.installation],
          )
        ).rows[0];
        a.equal(stateRow.greatest_link_epoch, 3);
        a.equal(stateRow.last_operation, "claim.redeemed");
        a.equal(stateRow.user_id, userB.userId);
        // User A's old session remains revoked (no privilege restoration from stale events)
        a.equal(await stack.isSessionAuthorized(userASid, attemptInfo.user_id), false);
      },
    },
  ];
}

export async function runAllScenarios(stack) {
  const scenarios = buildAllScenarios(stack);
  const expectedIds = Array.from({ length: 16 }, (_, idx) => `P2-${idx + 1}`);
  const actualIds = scenarios.map((s) => s.id);
  if (JSON.stringify(actualIds) !== JSON.stringify(expectedIds)) {
    throw new Error(
      `FAIL_CLOSED: Scenario roster mismatch. Expected ${expectedIds.join(",")}, got ${actualIds.join(",")}`,
    );
  }

  const results = [];
  for (const scenario of scenarios) {
    const a = createCounterAssert();
    const t0 = Date.now();
    try {
      await scenario.run(a);
      const count = a.getCount();
      if (count <= 0) {
        throw new Error(`FAIL_CLOSED: Scenario ${scenario.id} executed 0 assertions`);
      }
      results.push({
        id: scenario.id,
        title: scenario.title,
        status: "passed",
        assertions: count,
        durationMs: Date.now() - t0,
      });
    } catch (err) {
      results.push({
        id: scenario.id,
        title: scenario.title,
        status: "failed",
        assertions: a.getCount(),
        durationMs: Date.now() - t0,
        error: "failed at " + (err?.stack?.match(/(?:scenarios|seam-stack)\.mjs:\d{3,}/)?.[0] ?? "scenario"),
      });
    }
  }
  return results;
}
