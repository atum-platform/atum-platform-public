// @vitest-environment node
// Plug-and-Play Wave A Slice A1 PR 2 (migration 0649): real PostgreSQL 17 -> Shell PR 1 reader seam.
// Driven by scripts/test-app-bot-policy-columns-native.sh with:
//   ATUM_APP_BOT_POLICY_DB_URL=postgresql://...
//   ATUM_APP_BOT_POLICY_PHASE=head | rollback
import { createHash } from "node:crypto";
import { describe, expect, it, vi } from "vitest";
// @ts-ignore -- pg is present in the repository install; the declaration package is not.
import { Client } from "pg";

vi.mock("server-only", () => ({}));

import { botPolicy } from "../app-bots/host";
import {
  BOT_KNOWN_PROVIDER_CODES,
  BOT_OUTCOME_CODES,
  EMPTY_BOT_POLICY,
  botAction,
  botSafeRetry,
  legacyBotPolicy,
} from "../app-bots/outcomes";

const DB_URL = process.env.ATUM_APP_BOT_POLICY_DB_URL;
const PHASE = process.env.ATUM_APP_BOT_POLICY_PHASE ?? "head";

const VIEWER = "64910000-0000-4000-8000-000000000001";
const HOST = "64910000-0000-4000-8000-0000000000f1";
const ACME_APP_ID = "64910000-0000-4000-8000-0000000000a1";
const HOST_TOKEN = "p".repeat(43);
const HOST_DIGEST = createHash("sha256").update(HOST_TOKEN).digest("hex");

const RETRY_CANDIDATES = [
  ...new Set(["turn_busy", "busy", "app_unavailable", "deadline", "rate_limited", ...BOT_KNOWN_PROVIDER_CODES]),
];

describe.runIf(Boolean(DB_URL))("0649 native PG17 -> Shell PR 1 policy reader seam", () => {
  it.runIf(PHASE === "head")(
    "reads real 0649 app_bot_host_bots JSON through botPolicy/botAction/botSafeRetry for seeded bots and synthetic 4th bot",
    async () => {
      const db = new Client({ connectionString: DB_URL });
      await db.connect();
      await db.query("begin");
      try {
        await db.query("insert into atum.principals(id,kind,state) values($1,'human','active')", [VIEWER]);
        await db.query("select atum.app_bot_host_add('0649 seam',$1,$2)", [HOST, HOST_DIGEST]);

        // Enroll and configure a synthetic 4th bot (`acme`) with custom DB policy and null Bot API transport.
        await db.query(
          "insert into atum.apps(id,slug,display_name,verification_tier,status) values($1,'acme','Acme','unverified','disabled')",
          [ACME_APP_ID],
        );
        await db.query(
          "select atum.app_bot_enroll('0649 seam',$1,'/specialists/acme-bot.png',repeat('d',64),1,'purchase',false)",
          [ACME_APP_ID],
        );
        await db.query(
          `update atum_private.app_bots
             set open_shared_memory = true,
                 safe_retry_codes = array['turn_busy','busy'],
                 canonical_retrieval = true,
                 outcome_actions = $1::jsonb
           where app_id = $2`,
          [
            JSON.stringify({
              rate_limited: "retry_later",
              app_unavailable: "connect_account",
              app_timeout: "open_app_route",
              busy: "wait",
              outcome_unknown: "acknowledge_unknown",
              allowance_exhausted: "open_app_route",
              needs_setup: "open_bot_dm",
            }),
            ACME_APP_ID,
          ],
        );
        await db.query("select atum.app_bot_provision('0649 seam','acme','https://seam.example','SEAM0649ACME')");

        const hostPayload = (
          await db.query("select atum.app_bot_host_bots($1::uuid,$2::text) as payload", [HOST, HOST_DIGEST])
        ).rows[0]!.payload as { profile: string; bots: Array<Record<string, unknown>> };

        expect(hostPayload.profile).toBe("atum.app-bots-host/1");

        // Every seeded bot has all four declared keys in the real SQL JSON, null transport row, and matches legacy matrix 100%.
        for (const slug of ["moon", "andy", "skinexa"] as const) {
          const rawEntry = hostPayload.bots.find(bot => bot.slug === slug);
          expect(rawEntry, `missing ${slug} from app_bot_host_bots`).toBeDefined();
          expect(rawEntry!.bot_id).toBeNull();
          expect(rawEntry!.transport_mode).toBeNull();
          for (const key of ["open_shared_memory", "safe_retry_codes", "canonical_retrieval", "outcome_actions"]) {
            expect(Object.hasOwn(rawEntry!, key), `${slug} missing ${key}`).toBe(true);
          }

          const resolved = botPolicy(hostPayload, slug);
          const expected = legacyBotPolicy(slug);
          expect(resolved, `${slug} policy mismatch`).toEqual(expected);

          for (const code of RETRY_CANDIDATES) {
            expect(botSafeRetry(resolved, code), `${slug} retry ${code}`).toBe(botSafeRetry(expected, code));
          }

          const botPurchaseRoute = (
            await db.query("select purchase_route from atum_private.app_bots where slug=$1", [slug])
          ).rows[0]!.purchase_route as string;

          for (const outcomeCode of BOT_OUTCOME_CODES) {
            expect(botAction(outcomeCode, slug, resolved, botPurchaseRoute), `${slug} action ${outcomeCode}`)
              .toEqual(botAction(outcomeCode, slug, expected, botPurchaseRoute));

            // Cross-check real SQL app_bot_turn_outcome against Shell botAction for every outcome code.
            const eventId = `$seam-${slug}-${outcomeCode}`;
            await db.query(
              `insert into atum_private.app_bot_turns(
                 app_id,room_id,event_id,request_hash,event_at,sender_matrix_user,sender_device,
                 sender_principal,payer_principal,room_kind,invocation_kind,profile,locale,state,outcome_code)
               select app_id,'!seam649:atum.test',$2,repeat('1',64),clock_timestamp(),'@seam649:atum.test','DEV1',
                      $3::uuid,$3::uuid,'direct','direct','atum.turn-memory/1','vi','notice',$4
                 from atum_private.app_bots where slug=$1`,
              [slug, eventId, VIEWER, outcomeCode],
            );
            const sqlOutcome = (
              await db.query("select atum.app_bot_turn_outcome($1::uuid,$2,'!seam649:atum.test',$3) as outcome", [
                VIEWER,
                slug,
                eventId,
              ])
            ).rows[0]!.outcome as { action: unknown };
            expect(sqlOutcome.action, `SQL vs Shell mismatch for ${slug}/${outcomeCode}`)
              .toEqual(botAction(outcomeCode, slug, resolved, botPurchaseRoute));
          }
        }

        // Synthetic 4th bot (`acme`) parses cleanly with null transport and derives 100% of its policy from DB columns.
        const acmeRaw = hostPayload.bots.find(bot => bot.slug === "acme");
        expect(acmeRaw).toBeDefined();
        expect(acmeRaw!.bot_id).toBeNull();
        expect(acmeRaw!.transport_mode).toBeNull();
        const acmePolicy = botPolicy(hostPayload, "acme");
        expect(acmePolicy).toEqual({
          open_shared_memory: true,
          safe_retry_codes: ["turn_busy", "busy"],
          canonical_retrieval: true,
          outcome_actions: {
            rate_limited: "retry_later",
            app_unavailable: "connect_account",
            app_timeout: "open_app_route",
            busy: "wait",
            outcome_unknown: "acknowledge_unknown",
            allowance_exhausted: "open_app_route",
            needs_setup: "open_bot_dm",
          },
        });
        expect(botSafeRetry(acmePolicy, "turn_busy")).toBe(true);
        expect(botSafeRetry(acmePolicy, "busy")).toBe(true);
        expect(botSafeRetry(acmePolicy, "app_unavailable")).toBe(false);

        for (const outcomeCode of BOT_OUTCOME_CODES) {
          const eventId = `$seam-acme-${outcomeCode}`;
          await db.query(
            `insert into atum_private.app_bot_turns(
               app_id,room_id,event_id,request_hash,event_at,sender_matrix_user,sender_device,
               sender_principal,payer_principal,room_kind,invocation_kind,profile,locale,state,outcome_code)
             values($1,'!seam649:atum.test',$2,repeat('1',64),clock_timestamp(),'@seam649:atum.test','DEV1',
                    $3::uuid,$3::uuid,'direct','direct','atum.turn-memory/1','vi','notice',$4)`,
            [ACME_APP_ID, eventId, VIEWER, outcomeCode],
          );
          const sqlOutcome = (
            await db.query("select atum.app_bot_turn_outcome($1::uuid,'acme','!seam649:atum.test',$2) as outcome", [
              VIEWER,
              eventId,
            ])
          ).rows[0]!.outcome as { action: unknown };
          expect(sqlOutcome.action, `SQL vs Shell mismatch for acme/${outcomeCode}`)
            .toEqual(botAction(outcomeCode, "acme", acmePolicy, "purchase"));
        }
      } finally {
        await db.query("rollback");
        await db.end();
      }
    },
  );

  it.runIf(PHASE === "rollback")(
    "after 0649 rollback (predecessor bodies restored, columns kept), PR 1 botPolicy reader keeps working via frozen legacy fallback",
    async () => {
      const db = new Client({ connectionString: DB_URL });
      await db.connect();
      await db.query("begin");
      try {
        await db.query("select atum.app_bot_host_add('0649 rollback seam',$1,$2)", [HOST, HOST_DIGEST]);
        await db.query(
          "insert into atum.apps(id,slug,display_name,verification_tier,status) values($1,'acme','Acme','unverified','disabled')",
          [ACME_APP_ID],
        );
        await db.query(
          "select atum.app_bot_enroll('0649 rollback seam',$1,'/specialists/acme-bot.png',repeat('d',64),1,'purchase',false)",
          [ACME_APP_ID],
        );

        const hostPayload = (
          await db.query("select atum.app_bot_host_bots($1::uuid,$2::text) as payload", [HOST, HOST_DIGEST])
        ).rows[0]!.payload as { profile: string; bots: Array<Record<string, unknown>> };

        // Predecessor 0629 body omits all four policy keys.
        for (const bot of hostPayload.bots) {
          for (const key of ["open_shared_memory", "safe_retry_codes", "canonical_retrieval", "outcome_actions"]) {
            expect(Object.hasOwn(bot, key), `${String(bot.slug)} unexpectedly has ${key} after rollback`).toBe(false);
          }
        }

        // PR 1 reader falls back cleanly for moon/andy/skinexa and returns EMPTY_BOT_POLICY for unknown slug acme.
        for (const slug of ["moon", "andy", "skinexa"] as const) {
          const policy = botPolicy(hostPayload, slug);
          expect(policy).toEqual(legacyBotPolicy(slug));
          for (const code of RETRY_CANDIDATES) {
            expect(botSafeRetry(policy, code)).toBe(botSafeRetry(legacyBotPolicy(slug), code));
          }
          for (const outcomeCode of BOT_OUTCOME_CODES) {
            expect(botAction(outcomeCode, slug, policy)).toEqual(botAction(outcomeCode, slug, legacyBotPolicy(slug)));
          }
        }
        expect(botPolicy(hostPayload, "acme")).toEqual(EMPTY_BOT_POLICY);
      } finally {
        await db.query("rollback");
        await db.end();
      }
    },
  );
});
