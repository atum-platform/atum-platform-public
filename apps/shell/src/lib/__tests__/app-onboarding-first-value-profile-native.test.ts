// @vitest-environment node
// Plug-and-Play Wave A Slice A2 PR 2 (migration 0650): real PostgreSQL 17 -> Shell handler seam.
// Driven by scripts/test-app-onboarding-first-value-profile-native.sh with:
//   ATUM_FIRST_VALUE_PROFILE_DB_URL=postgresql://...
//   ATUM_FIRST_VALUE_PROFILE_PHASE=head | rollback
import { createHash } from "node:crypto";
import { describe, expect, it, vi } from "vitest";
// @ts-ignore -- pg is present in the repository install; the declaration package is not.
import { Client } from "pg";

vi.mock("server-only", () => ({}));

import { APP_ONBOARDING_FIRST_VALUE_PROFILE } from "@atum/protocol/app-onboarding";
import { appBotsHost } from "../app-bots/host";
import { isProfileMismatchError } from "../app-onboarding-first-value";
import type { MasAuthority, Rpc } from "../matrix-authority";

const DB_URL = process.env.ATUM_FIRST_VALUE_PROFILE_DB_URL;
const PHASE = process.env.ATUM_FIRST_VALUE_PROFILE_PHASE ?? "head";

const OWNER = "65010000-0000-4000-8000-000000000001";
const HOST = "65010000-0000-4000-8000-0000000000f1";
const INSTANCE = "65010000-0000-4000-8000-0000000000f2";
const MOON_APP = "00000000-0000-4000-8000-000000000002";
const ANDY_APP = "00000000-0000-4000-8000-000000000003";
const ACME_APP = "65010000-0000-4000-8000-0000000000a1";
const MOON_VER = "65010000-0000-4000-8000-000000000012";
const ANDY_VER = "65010000-0000-4000-8000-000000000013";
const ACME_VER = "65010000-0000-4000-8000-0000000000a2";
const HOST_TOKEN = "T".repeat(43);
const HOST_DIGEST = createHash("sha256").update(HOST_TOKEN).digest("hex");

const ALLOWED_RPCS = new Set([
  "app_bot_onboarding_first_value",
  "prepare_app_onboarding_first_value_delivery",
  "settle_app_onboarding_first_value_delivery",
]);

function hostRequest(slug: string, body: Record<string, unknown>) {
  return new Request(`https://api.atumplatform.com/api/matrix/v1/app-bots/host/bots/${slug}/first-value`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${HOST_TOKEN}`,
      "x-atum-bot-host": HOST,
      "content-type": "application/json",
    },
    body: JSON.stringify(body),
  });
}

function makeSqlRpc(
  db: Client,
  hooks?: {
    beforeRpc?: (name: string, args: Record<string, unknown>) => Promise<void>;
    onRawResult?: (name: string, args: Record<string, unknown>, data: unknown) => void;
    onRawError?: (name: string, args: Record<string, unknown>, error: unknown) => void;
  },
): Rpc {
  return async (name, args) => {
    if (!ALLOWED_RPCS.has(name)) throw new Error(`unexpected_rpc:${name}`);
    await hooks?.beforeRpc?.(name, args);
    const keys = Object.keys(args);
    if (!keys.every(k => /^[a-z_]+$/u.test(k))) throw new Error("invalid_rpc_arg");
    const values = keys.map(k =>
      args[k] !== null && typeof args[k] === "object" ? JSON.stringify(args[k]) : args[k],
    );
    const placeholderList = keys.map((k, i) => `${k} => $${i + 1}`).join(", ");
    // Use a savepoint so a SQL exception inside an RPC does not abort the enclosing test transaction.
    const sp = `sp_${Math.random().toString(36).slice(2, 10)}`;
    await db.query(`savepoint ${sp}`);
    try {
      const result = await db.query(`select atum.${name}(${placeholderList}) as data`, values);
      await db.query(`release savepoint ${sp}`);
      const data = result.rows[0]?.data ?? null;
      hooks?.onRawResult?.(name, args, data);
      return data;
    } catch (error) {
      await db.query(`rollback to savepoint ${sp}`);
      await db.query(`release savepoint ${sp}`);
      hooks?.onRawError?.(name, args, error);
      // Mirror matrix-domain-server.ts lines 177-179 exactly.
      if (
        (name === "prepare_app_onboarding_first_value_delivery"
          || (name === "app_bot_onboarding_first_value" && args.p_operation === "authorize"))
        && isProfileMismatchError(error)
      ) {
        throw new Error("profile_mismatch");
      }
      throw error;
    }
  };
}

async function seedAppsAndHost(db: Client) {
  await db.query("insert into atum.principals(id,kind,state) values($1,'human','active')", [OWNER]);
  await db.query(
    "insert into atum.principal_identities(issuer,subject,principal) values('https://seam0650.example','SEAM0650',$1)",
    [OWNER],
  );
  await db.query(
    "insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user) values($1,'https://seam0650.example','SEAM0650','@person0650:atumplatform.com')",
    [OWNER],
  );
  await db.query("select atum.app_bot_host_add('0650 seam',$1,$2)", [HOST, HOST_DIGEST]);

  await db.query(
    "insert into atum.apps(id,slug,display_name,verification_tier,status) values($1,'acme','Acme','unverified','disabled')",
    [ACME_APP],
  );
  await db.query(
    "select atum.app_bot_enroll('0650 seam',$1,'/specialists/acme-bot.png',repeat('a',64),1,'purchase',false)",
    [ACME_APP],
  );

  for (const [appId, verId, slug, digit] of [
    [MOON_APP, MOON_VER, "moon", "1"],
    [ANDY_APP, ANDY_VER, "andy", "2"],
    [ACME_APP, ACME_VER, "acme", "3"],
  ] as const) {
    await db.query(
      `insert into atum.app_versions(
         id,app_id,version,runtime_kind,protocol_version,config_digest,status,
         conformance_status,conformance_evidence_digest,conformance_checked_at,approved_at)
       values($1,$2,$3,'internal',2,repeat($4,64),'approved','passed',repeat($4,64),clock_timestamp(),clock_timestamp())`,
      [verId, appId, `650.seam.${slug}`, digit],
    );
    await db.query(
      "update atum.apps set active_version_id=$1,status='active',launch_policy='linked_only',connection_required=true where id=$2",
      [verId, appId],
    );
    await db.query(
      "insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri) values($1,$2,$3)",
      [appId, verId, `https://${slug}.example/linked`],
    );
    await db.query("select atum.configure_app_launch_eligibility($1,true,'0650 seam',false)", [appId]);
    await db.query(
      `update atum_private.app_bots
         set issuer='https://mas.seam0650/',
             mas_user=$2,
             matrix_user=$3,
             state='active',
             lease_holder=$4,
             lease_expires_at=clock_timestamp()+interval '10 minutes'
       where slug=$1`,
      [slug, `SEAM0650${slug.toUpperCase()}`, `@app-${slug}:atumplatform.com`, INSTANCE],
    );
    const disc = (
      await db.query("select disclosure_version from atum_private.app_bots where slug=$1", [slug])
    ).rows[0]!.disclosure_version as number;
    await db.query("select atum.app_bot_consent($1,$2,$3,'vi','ios')", [OWNER, slug, disc]);
    await db.query("select atum_private.canonical_room_record($1,$2,null,$3)", [
      OWNER,
      appId,
      `!${slug}0650:atumplatform.com`,
    ]);
  }
}

async function confirmLink(db: Client, appId: string, verId: string, slug: string, tag: string) {
  const h = (n: number) => createHash("sha256").update(`${tag}:${n}`).digest("hex");
  const disc = (
    await db.query("select disclosure_version from atum_private.app_bots where app_id=$1", [appId])
  ).rows[0]!.disclosure_version as number;
  const h1 = h(1);
  const h2 = h(2);
  const h3 = h(3);
  const h4 = h(4);
  const h5 = h(5);
  const initId = (
    await db.query(
      "select (atum.matrix_issue_app_link_initiation_v2($1,$2,'ios',$3,$4,$5,120,1800)->>'initiation_id')::uuid as id",
      [OWNER, appId, h1, h2, `https://api.atumplatform.com/atum/app-link/${h1[0]!.repeat(43)}`],
    )
  ).rows[0]!.id as string;
  await db.query("select atum.bind_app_link_initiation_v2($1,$2,true)", [h1, h2]);
  const claimId = (
    await db.query(
      "select (atum.create_bound_app_claim($1,$2,$3,$4,600,$5,$6,$7,$8)->>'claim_id')::uuid as id",
      [appId, verId, h2[0]!.repeat(43), `0650-seam-${tag}`, `https://${slug}.example/linked`, h3, h4, h2],
    )
  ).rows[0]!.id as string;
  await db.query("select atum.matrix_attach_app_claim($1,$2)", [h3, h5]);
  await db.query("select atum.matrix_confirm_app_link_guarded($1,$2,$3,$4,'ios',$5,'provider_page')", [
    OWNER,
    appId,
    initId,
    h5,
    disc,
  ]);
  await db.query(
    "update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp() where claim_id=$1 and event_type='claim.redeemed'",
    [claimId],
  );
  return { initiationId: initId, claimId };
}

describe.runIf(Boolean(DB_URL))("0650 native PG17 -> Shell real-bytes first-value seam", () => {
  it.runIf(PHASE === "head")(
    "runs Moon & Andy plans through real Shell handler into SQL 0650 claim/prepare/authorize/settle, enforces synthetic null-profile skip, and refuses drift at prepare/authorize/settle",
    async () => {
      const db = new Client({ connectionString: DB_URL });
      await db.connect();
      await db.query("begin");
      try {
        await seedAppsAndHost(db);

        // 1. Synthetic 3rd bot (`acme`) with null profile produces zero delivery jobs.
        await confirmLink(db, ACME_APP, ACME_VER, "acme", "acme-null");
        expect(
          (await db.query("select count(*)::integer as n from atum_private.app_onboarding_first_value_deliveries where app_id=$1", [ACME_APP]))
            .rows[0]!.n,
        ).toBe(0);

        const rawProjections: Array<{ op: string; data: Record<string, unknown> | null }> = [];
        const rawErrors: Array<{ name: string; op: string | null; message: string }> = [];
        let driftMode: "none" | "before_prepare" | "before_authorize" | "before_settle" = "none";

        const rpc = makeSqlRpc(db, {
          beforeRpc: async (name, args) => {
            if (driftMode === "before_prepare" && name === "prepare_app_onboarding_first_value_delivery") {
              driftMode = "none";
              await db.query("update atum_private.app_bots set first_value_profile='welcome_v1' where slug='moon'");
            } else if (driftMode === "before_authorize" && name === "app_bot_onboarding_first_value" && args.p_operation === "authorize") {
              driftMode = "none";
              await db.query("update atum_private.app_bots set first_value_profile=null where slug='moon'");
            } else if (driftMode === "before_settle" && name === "app_bot_onboarding_first_value" && args.p_operation === "settle") {
              driftMode = "none";
              await db.query("update atum_private.app_bots set first_value_profile='welcome_v1' where slug='moon'");
            }
          },
          onRawResult: (name, args, data) => {
            if (name === "app_bot_onboarding_first_value") {
              rawProjections.push({ op: String(args.p_operation), data: data as Record<string, unknown> | null });
            }
          },
          onRawError: (name, args, error) => {
            rawErrors.push({
              name,
              op: typeof args.p_operation === "string" ? args.p_operation : null,
              message: error instanceof Error ? error.message : String(error),
            });
          },
        });

        const handle = appBotsHost({ issuer: "https://mas.seam0650/" }, {} as MasAuthority, {
          rpc,
          resolve: async slug => ({ kind: "remote", baseUrl: new URL(`https://${slug}.example`), token: "synthetic" }) as any,
          fetchPlan: async url => {
            const host = new URL(url).hostname;
            if (host === "andy.example") {
              return Response.json({
                marker: "andy_welcome_v1",
                text: "Liên kết xong rồi. Bạn đang bận lòng điều gì? Cứ kể mình nghe nhé.",
                action: null,
              });
            }
            return Response.json({
              marker: "fresh_teaser",
              text: "Lá số của bạn đã sẵn sàng",
              action: { routeId: "readings", label: "Xem lá số" },
            });
          },
          enabled: () => true,
          publicOrigin: () => "https://api.atumplatform.com",
          conversationKey: () => new Uint8Array(32).fill(1),
        });

        // 2. Moon: drift before prepare -> Shell catches SQL profile_mismatch and settles failure with profile_mismatch.
        const moonLink = await confirmLink(db, MOON_APP, MOON_VER, "moon", "moon-real");
        driftMode = "before_prepare";
        const driftedPrepareRes = await handle(
          hostRequest("moon", { instance: INSTANCE, operation: "claim" }),
          ["bots", "moon", "first-value"],
        );
        expect(driftedPrepareRes.status).toBe(200);
        expect(await driftedPrepareRes.json()).toEqual({ delivery: null });
        expect(
          (await db.query("select state, last_error_code, first_value_profile from atum_private.app_onboarding_first_value_deliveries where claim_id=$1", [moonLink.claimId]))
            .rows[0],
        ).toEqual({ state: "pending", last_error_code: "profile_mismatch", first_value_profile: "teaser_v1" });

        // Restore Moon profile & make immediately retryable.
        await db.query("update atum_private.app_bots set first_value_profile='teaser_v1' where slug='moon'");
        await db.query("update atum_private.app_onboarding_first_value_deliveries set next_attempt_at=clock_timestamp()-interval '1 second' where claim_id=$1", [moonLink.claimId]);

        // 3. Moon: drift before authorize -> Shell catches SQL profile_mismatch and settles failure with profile_mismatch.
        driftMode = "before_authorize";
        const driftedAuthRes = await handle(
          hostRequest("moon", { instance: INSTANCE, operation: "claim" }),
          ["bots", "moon", "first-value"],
        );
        expect(driftedAuthRes.status).toBe(200);
        expect(await driftedAuthRes.json()).toEqual({ delivery: null });
        expect(
          (await db.query("select state, last_error_code, first_value_profile, content is not null as has_content from atum_private.app_onboarding_first_value_deliveries where claim_id=$1", [moonLink.claimId]))
            .rows[0],
        ).toEqual({ state: "pending", last_error_code: "profile_mismatch", first_value_profile: "teaser_v1", has_content: true });

        // Restore Moon profile & make immediately retryable.
        await db.query("update atum_private.app_bots set first_value_profile='teaser_v1' where slug='moon'");
        await db.query("update atum_private.app_onboarding_first_value_deliveries set next_attempt_at=clock_timestamp()-interval '1 second' where claim_id=$1", [moonLink.claimId]);

        // 4. Moon happy claim + authorize (reusing frozen content) + drift before settle + happy settle.
        rawProjections.length = 0;
        const moonClaimRes = await handle(
          hostRequest("moon", { instance: INSTANCE, operation: "claim" }),
          ["bots", "moon", "first-value"],
        );
        expect(moonClaimRes.status).toBe(200);
        const moonBody = await moonClaimRes.json();
        // Wire stays frozen v1.2: first_value_profile and pairwise_subject MUST NOT leak onto host.work.
        expect(moonBody.delivery).not.toBeNull();
        expect(moonBody.delivery).not.toHaveProperty("first_value_profile");
        expect(moonBody.delivery).not.toHaveProperty("pairwise_subject");
        expect(moonBody.delivery.content["com.atum.app_onboarding"]).toMatchObject({
          profile: APP_ONBOARDING_FIRST_VALUE_PROFILE,
          app_slug: "moon",
          marker: "fresh_teaser",
          actions: [{ route_id: "readings", label: "Xem lá số" }],
        });
        // Internal SQL claim and authorize BOTH projected first_value_profile='teaser_v1'.
        expect(rawProjections.find(p => p.op === "claim")?.data?.first_value_profile).toBe("teaser_v1");
        expect(rawProjections.find(p => p.op === "authorize")?.data?.first_value_profile).toBe("teaser_v1");

        // Drift before settle -> real SQL refuses with app_onboarding_first_value_profile_mismatch and host returns redacted 503.
        rawErrors.length = 0;
        driftMode = "before_settle";
        const driftedSettleRes = await handle(
          hostRequest("moon", {
            instance: INSTANCE,
            operation: "settle",
            delivery_id: moonBody.delivery.delivery_id,
            lease_token: moonBody.delivery.lease_token,
            event_id: "$moon-drifted-settle",
          }),
          ["bots", "moon", "first-value"],
        );
        expect(driftedSettleRes.status).toBe(503);
        expect(await driftedSettleRes.json()).toEqual({ error: "unavailable" });
        expect(rawErrors).toContainEqual({
          name: "app_bot_onboarding_first_value",
          op: "settle",
          message: "app_onboarding_first_value_profile_mismatch",
        });
        expect(
          (await db.query("select state from atum_private.app_onboarding_first_value_deliveries where claim_id=$1", [moonLink.claimId]))
            .rows[0]!.state,
        ).toBe("delivering");

        // Restore Moon profile -> settle succeeds!
        await db.query("update atum_private.app_bots set first_value_profile='teaser_v1' where slug='moon'");
        const moonSettleRes = await handle(
          hostRequest("moon", {
            instance: INSTANCE,
            operation: "settle",
            delivery_id: moonBody.delivery.delivery_id,
            lease_token: moonBody.delivery.lease_token,
            event_id: "$moon-0650-seam-ok",
          }),
          ["bots", "moon", "first-value"],
        );
        expect(moonSettleRes.status).toBe(200);
        expect(await moonSettleRes.json()).toEqual({ state: "delivered" });

        // 5. Andy end-to-end real-bytes seam: claim -> prepare -> authorize -> settle.
        rawProjections.length = 0;
        const andyLink = await confirmLink(db, ANDY_APP, ANDY_VER, "andy", "andy-real");
        const andyClaimRes = await handle(
          hostRequest("andy", { instance: INSTANCE, operation: "claim" }),
          ["bots", "andy", "first-value"],
        );
        expect(andyClaimRes.status).toBe(200);
        const andyBody = await andyClaimRes.json();
        expect(andyBody.delivery).not.toBeNull();
        expect(andyBody.delivery).not.toHaveProperty("first_value_profile");
        expect(andyBody.delivery).not.toHaveProperty("pairwise_subject");
        expect(andyBody.delivery.content).toEqual({
          msgtype: "m.text",
          body: "Liên kết xong rồi. Bạn đang bận lòng điều gì? Cứ kể mình nghe nhé.",
          "com.atum.app_onboarding": {
            profile: APP_ONBOARDING_FIRST_VALUE_PROFILE,
            delivery_id: andyBody.delivery.delivery_id,
            app_slug: "andy",
            marker: "welcome",
            actions: [],
          },
        });
        expect(rawProjections.find(p => p.op === "claim")?.data?.first_value_profile).toBe("welcome_v1");
        expect(rawProjections.find(p => p.op === "authorize")?.data?.first_value_profile).toBe("welcome_v1");

        const andySettleRes = await handle(
          hostRequest("andy", {
            instance: INSTANCE,
            operation: "settle",
            delivery_id: andyBody.delivery.delivery_id,
            lease_token: andyBody.delivery.lease_token,
            event_id: "$andy-0650-seam-ok",
          }),
          ["bots", "andy", "first-value"],
        );
        expect(andySettleRes.status).toBe(200);
        expect(await andySettleRes.json()).toEqual({ state: "delivered" });
        expect(
          (await db.query("select state, marker, first_value_profile from atum_private.app_onboarding_first_value_deliveries where claim_id=$1", [andyLink.claimId]))
            .rows[0],
        ).toEqual({ state: "delivered", marker: "welcome", first_value_profile: "welcome_v1" });
      } finally {
        await db.query("rollback");
        await db.end();
      }
    },
  );

  it.runIf(PHASE === "rollback")(
    "after 0650 rollback, both the new A2 PR 1 reader and old pre-A2 reader complete Moon and Andy deliveries against restored 0260 SQL",
    async () => {
      const db = new Client({ connectionString: DB_URL });
      await db.connect();
      await db.query("begin");
      try {
        await seedAppsAndHost(db);

        const rawProjections: Array<{ op: string; data: Record<string, unknown> | null }> = [];
        const rpc = makeSqlRpc(db, {
          onRawResult: (name, args, data) => {
            if (name === "app_bot_onboarding_first_value") {
              rawProjections.push({ op: String(args.p_operation), data: data as Record<string, unknown> | null });
            }
          },
        });

        const handle = appBotsHost({ issuer: "https://mas.seam0650/" }, {} as MasAuthority, {
          rpc,
          resolve: async slug => ({ kind: "remote", baseUrl: new URL(`https://${slug}.example`), token: "synthetic" }) as any,
          fetchPlan: async url => {
            const host = new URL(url).hostname;
            if (host === "andy.example") {
              return Response.json({
                marker: "andy_welcome_v1",
                text: "Liên kết xong rồi. Bạn đang bận lòng điều gì? Cứ kể mình nghe nhé.",
                action: null,
              });
            }
            return Response.json({
              marker: "returning",
              text: "Chào mừng bạn quay lại",
              action: { routeId: "readings", label: "Xem lá số" },
            });
          },
          enabled: () => true,
          publicOrigin: () => "https://api.atumplatform.com",
          conversationKey: () => new Uint8Array(32).fill(1),
        });

        // 1. New A2 PR 1 reader against rolled-back 0260 SQL (no first_value_profile key in SQL JSON).
        const moonLink = await confirmLink(db, MOON_APP, MOON_VER, "moon", "moon-rb");
        const moonClaim = await handle(
          hostRequest("moon", { instance: INSTANCE, operation: "claim" }),
          ["bots", "moon", "first-value"],
        );
        expect(moonClaim.status).toBe(200);
        const moonBody = await moonClaim.json();
        expect(moonBody.delivery).not.toBeNull();
        expect(moonBody.delivery).not.toHaveProperty("first_value_profile");
        expect(moonBody.delivery.content["com.atum.app_onboarding"].marker).toBe("returning");
        // Restored 0260 SQL omits first_value_profile on both claim and authorize.
        expect(Object.hasOwn(rawProjections.find(p => p.op === "claim")!.data!, "first_value_profile")).toBe(false);
        expect(Object.hasOwn(rawProjections.find(p => p.op === "authorize")!.data!, "first_value_profile")).toBe(false);

        const moonSettle = await handle(
          hostRequest("moon", {
            instance: INSTANCE,
            operation: "settle",
            delivery_id: moonBody.delivery.delivery_id,
            lease_token: moonBody.delivery.lease_token,
            event_id: "$moon-rb-ok",
          }),
          ["bots", "moon", "first-value"],
        );
        expect(moonSettle.status).toBe(200);
        expect(await moonSettle.json()).toEqual({ state: "delivered" });
        expect(
          (await db.query("select state, first_value_profile from atum_private.app_onboarding_first_value_deliveries where claim_id=$1", [moonLink.claimId]))
            .rows[0],
        ).toEqual({ state: "delivered", first_value_profile: null });

        // 2. Old pre-A2 reader contract check: exact 0260 key set on Andy claim/prepare/authorize/settle.
        await confirmLink(db, ANDY_APP, ANDY_VER, "andy", "andy-rb");
        const oldClaim = (await rpc("app_bot_onboarding_first_value", {
          p_host: HOST,
          p_digest: HOST_DIGEST,
          p_slug: "andy",
          p_instance: INSTANCE,
          p_operation: "claim",
        })) as Record<string, unknown>;
        expect(oldClaim).not.toBeNull();
        expect(Object.hasOwn(oldClaim, "first_value_profile")).toBe(false);
        expect(oldClaim.profile).toBe(APP_ONBOARDING_FIRST_VALUE_PROFILE);
        expect(oldClaim.app_slug).toBe("andy");

        const andyContent = {
          msgtype: "m.text",
          body: "Liên kết xong rồi. Bạn đang bận lòng điều gì? Cứ kể mình nghe nhé.",
          "com.atum.app_onboarding": {
            profile: APP_ONBOARDING_FIRST_VALUE_PROFILE,
            delivery_id: oldClaim.delivery_id,
            app_slug: "andy",
            marker: "welcome",
            actions: [],
          },
        };
        expect(
          await rpc("prepare_app_onboarding_first_value_delivery", {
            target_delivery_id: oldClaim.delivery_id,
            target_lease_token: oldClaim.lease_token,
            event_content: andyContent,
          }),
        ).toBe(true);
        const oldAuth = (await rpc("app_bot_onboarding_first_value", {
          p_host: HOST,
          p_digest: HOST_DIGEST,
          p_slug: "andy",
          p_instance: INSTANCE,
          p_operation: "authorize",
          p_delivery: oldClaim.delivery_id,
          p_lease: oldClaim.lease_token,
        })) as Record<string, unknown>;
        expect(Object.hasOwn(oldAuth, "first_value_profile")).toBe(false);
        expect(
          await rpc("app_bot_onboarding_first_value", {
            p_host: HOST,
            p_digest: HOST_DIGEST,
            p_slug: "andy",
            p_instance: INSTANCE,
            p_operation: "settle",
            p_delivery: oldClaim.delivery_id,
            p_lease: oldClaim.lease_token,
            p_event_id: "$andy-old-reader-rb-ok",
          }),
        ).toEqual({ state: "delivered" });
      } finally {
        await db.query("rollback");
        await db.end();
      }
    },
  );
});
