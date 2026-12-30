import { createHash, createPublicKey, verify } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { describe, expect, it, vi } from "vitest";

interface PgQueryResult {
  rows: Array<Record<string, unknown>>;
}
interface PgClient {
  connect(): Promise<void>;
  end(): Promise<void>;
  query(sql: string, params?: unknown[]): Promise<PgQueryResult>;
}
const { Client } = createRequire(import.meta.url)("pg") as {
  Client: new (opts: { connectionString: string }) => PgClient;
};

vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/server", () => ({ createClient: async () => null }));
vi.mock("@/lib/admin", () => ({ isAdminUser: () => false }));

let pgClient: PgClient | null = null;

async function pgRpc(name: string, args: Record<string, unknown>): Promise<{ data: unknown; error: { message: string } | null }> {
  if (!pgClient) throw new Error("pgClient not initialized");
  try {
    if (name === "bot_panel_redeem") {
      const res = await pgClient.query(
        "select atum.bot_panel_redeem($1::text,$2::text,$3::text,$4::uuid,$5::text,$6::uuid,$7::text,$8::text) as result",
        [
          args.p_key,
          args.p_digest,
          args.p_hash,
          args.p_idempotency,
          args.p_request_digest,
          args.p_version,
          args.p_audience,
          args.p_route ?? null,
        ],
      );
      return { data: res.rows[0]?.result ?? null, error: null };
    }
    if (name === "bot_panel_authorize") {
      const res = await pgClient.query(
        "select atum.bot_panel_authorize($1::text,$2::text,$3::uuid) as result",
        [args.p_key, args.p_digest, args.p_launch],
      );
      return { data: res.rows[0]?.result ?? null, error: null };
    }
    throw new Error(`unexpected RPC in native v2 exchange seam: ${name}`);
  } catch (err) {
    return { data: null, error: { message: err instanceof Error ? err.message : String(err) } };
  }
}

vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({
    schema: () => ({ rpc: pgRpc }),
  }),
}));

import {
  BotApiMethodRequestSchemas,
  BotApiMethodResponseSchemas,
  parseAppLaunchV2Envelope,
} from "@atum-platform/app-protocol";
import { createLaunchSigningAuthority } from "../../../../execution-request-authority/src/authority";
import { launchCodeHash } from "@/lib/app-launch";
import { handleBotMethod } from "./handlers";
import type { BotApiRpcAdapter } from "./rpc";
import { createBotApiService } from "./service";

const PG_URL = process.env.BOT_PANEL_EXCHANGE_PG_URL;
const UPDATE = process.env.UPDATE_APP_LAUNCH_V2_EXCHANGE === "1";
const VECTOR_PATH = "../../packages/app-protocol/vectors/app-launch-v2-exchange.json";

const APP_ID = "00000000-0000-4000-8000-000000000002";
const APP_VERSION_ID = "40000000-0000-4000-8000-000000000010";
const PRINCIPAL_ID = "63000000-0000-4000-8000-000000000001";
const ISSUER = "https://atum.example";
const AUDIENCE = "https://app.example";
const ROUTE_ID = "library";
const KEY_ID = "launch-key";
// Published non-secret fixture seed already used by spec/app-launch/v2 and app-launch-v2.test.ts.
const FIXTURE_SEED_BASE64URL = "BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc";
const FIXTURE_PUBLIC_KEY_BASE64URL = "6kpsY-KcUgq-9VB7Ey7F-ZVHdq6-vnuSQh7qaRRG0iw";
const TOKEN_KEY_ID = "VECTORKY1234";
const BOT_TOKEN = `atum_${TOKEN_KEY_ID}_${"x".repeat(43)}`;
const TOKEN_DIGEST = createHash("sha256").update(BOT_TOKEN).digest("hex");

const CODE_PRIMARY = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
const CODE_WITH_ROUTE = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB";
const IDEMPOTENCY_PRIMARY = "40000000-0000-4000-8000-000000000001";
const IDEMPOTENCY_WITH_ROUTE = "40000000-0000-4000-8000-000000000002";

const sha256Hex = (utf8: string) => createHash("sha256").update(utf8, "utf8").digest("hex");

function buildPgService(client: PgClient) {
  const unexpected = () => {
    throw new Error("unexpected BotApiRpcAdapter method in v2 exchange seam");
  };
  const rpc = {
    tokenAuthenticate: async (keyId: string, digest: string) => {
      const res = await client.query(
        "select atum.bot_api_token_authenticate($1::text,$2::text) as auth",
        [keyId, digest],
      );
      return res.rows[0]?.auth;
    },
    failedTokenRateLimitCheck: async () => ({ allowed: true, retry_after: 0, remaining: 9 }),
    rateLimitCheck: async () => ({ allowed: true, retry_after: 0, remaining: 29 }),
    pairwiseId: unexpected,
    webhookInfo: unexpected,
    webhookSet: unexpected,
    chatResolve: unexpected,
    outboundIdempotencyLookup: unexpected,
    outboundReserve: unexpected,
    mediaFetch: unexpected,
    mediaResolvePath: unexpected,
    chatChipsSet: unexpected,
    appRegister: unexpected,
    tokenPut: unexpected,
    tokenRevoke: unexpected,
    ingressAdmit: unexpected,
    webhookClaim: unexpected,
    webhookComplete: unexpected,
    outboundLease: unexpected,
    outboundClaim: unexpected,
    outboundPublish: unexpected,
    operatorPause: unexpected,
    operatorResume: unexpected,
    operatorDrop: unexpected,
    operatorReplay: unexpected,
    operatorSetMode: unexpected,
    health: unexpected,
    accessRevoke: unexpected,
    prune: unexpected,
  } as unknown as BotApiRpcAdapter;
  return createBotApiService(rpc, {
    uploadPhoto: async () => undefined,
    deletePhoto: async () => undefined,
    signPhoto: async () => {
      throw new Error("unexpected photo signing");
    },
  });
}

async function seedLaunchAuthority(client: PgClient) {
  await client.query(
    "update atum_private.app_bots set state='active',issuer='https://mas.test',mas_user='MOONVECTOR',matrix_user='@app-moon:atumplatform.com' where app_id=$1::uuid",
    [APP_ID],
  );
  await client.query(
    "insert into atum.principals(id,kind,state) values($1::uuid,'human','active')",
    [PRINCIPAL_ID],
  );
  await client.query(
    "insert into atum.principal_identities(issuer,subject,principal) values('https://mas.test','VECTOR1',$1::uuid)",
    [PRINCIPAL_ID],
  );
  await client.query(
    "insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user) values($1::uuid,'https://mas.test','VECTOR1','@vector1:atumplatform.com')",
    [PRINCIPAL_ID],
  );
  await client.query(
    `insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,
      conformance_evidence_digest,conformance_checked_at,approved_at)
     values($1::uuid,$2::uuid,'0.2.0-vector','internal',2,repeat('1',64),'approved','passed',repeat('2',64),clock_timestamp(),clock_timestamp())`,
    [APP_VERSION_ID, APP_ID],
  );
  await client.query(
    "update atum.apps set status='active',active_version_id=$1::uuid,launch_policy='linked_only' where id=$2::uuid",
    [APP_VERSION_ID, APP_ID],
  );
  await client.query("select atum.bot_api_app_register($1::uuid)", [APP_ID]);
  await client.query("select atum.bot_api_operator_set_mode($1::uuid,'bot_api','v2 exchange vector capture')", [APP_ID]);
  await client.query("select atum.configure_app_launch_eligibility($1::uuid,true,'v2 exchange vector capture',false)", [APP_ID]);
  await client.query(
    "select atum.set_app_launch_endpoint_enabled(atum.register_bot_panel_launch($1::uuid,$2::uuid,'/atum/launch/panel',array[$3::text],$4::text,true),true)",
    [APP_ID, APP_VERSION_ID, ROUTE_ID, AUDIENCE],
  );
  await client.query(
    "select atum.register_app_launch_signing_key($1::text,$2::text)",
    [KEY_ID, FIXTURE_PUBLIC_KEY_BASE64URL],
  );
  await client.query(
    "select atum.bot_api_token_put($1::uuid,$2::text,$3::text)",
    [APP_ID, TOKEN_KEY_ID, TOKEN_DIGEST],
  );
}

async function acceptConsent(client: PgClient) {
  await client.query(
    "select atum.app_bot_consent($1::uuid,'moon',(select disclosure_version from atum_private.app_bots where slug='moon'),'en','desktop')",
    [PRINCIPAL_ID],
  );
}

async function revokeConsent(client: PgClient) {
  await client.query("select atum.app_bot_consent_revoke($1::uuid,'moon')", [PRINCIPAL_ID]);
}

async function issueAndSignLaunch(client: PgClient, rawCode: string) {
  const issuedRes = await client.query(
    "select atum.matrix_issue_app_launch_code_for_version($1::uuid,$2::uuid,$3::uuid,$4::text,0,$5::text,$6::text,$7::text) as issued",
    [PRINCIPAL_ID, APP_ID, APP_VERSION_ID, ROUTE_ID, launchCodeHash(rawCode), ISSUER, AUDIENCE],
  );
  const launchId = (issuedRes.rows[0]?.issued as { launch_id: string }).launch_id;
  const rowRes = await client.query(
    "select id, signing_key_id, payload_utf8, to_char(issued_at at time zone 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS.MS\"Z\"') as issued_at, to_char(expires_at at time zone 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS.MS\"Z\"') as expires_at from atum.app_launch_codes where id=$1::uuid",
    [launchId],
  );
  const row = rowRes.rows[0] as {
    id: string;
    signing_key_id: string;
    payload_utf8: string;
    issued_at: string;
    expires_at: string;
  };
  let served = false;
  const authority = createLaunchSigningAuthority(
    {
      assertKey: async () => {},
      prepareNextEnvelope: async () => {
        if (served) return null;
        served = true;
        return { launch_id: row.id, key_id: row.signing_key_id, payload_utf8: row.payload_utf8 };
      },
      storeSignature: async (id, keyId, bytes, signature) => {
        await client.query(
          "select atum.store_app_launch_signature($1::uuid,$2::text,$3::text,$4::text)",
          [id, keyId, bytes, signature],
        );
      },
      quarantineEnvelope: async () => {
        throw new Error("unexpected quarantine during v2 exchange capture");
      },
    },
    KEY_ID,
    FIXTURE_SEED_BASE64URL,
  );
  expect(authority.publicKey).toBe(FIXTURE_PUBLIC_KEY_BASE64URL);
  await authority.signNextEnvelope();
  return {
    launch_id: row.id,
    issued_at: row.issued_at,
    expires_at: row.expires_at,
    now: new Date(Date.parse(row.issued_at) + 30_000).toISOString(),
    payload_utf8: row.payload_utf8,
  };
}

describe.skipIf(!PG_URL)("native PG17 + signing worker + Shell v2 launch exchange seam", () => {
  it("captures and verifies raw request, response, and signed payload bytes through real PG17 and handleBotMethod", async () => {
    const client = new Client({ connectionString: PG_URL! });
    await client.connect();
    pgClient = client;
    try {
      await seedLaunchAuthority(client);
      const service = buildPgService(client);
      const postRaw = async (method: "redeemLaunch" | "authorizeLaunch", body: Record<string, unknown>) => {
        const rawRequestUtf8 = JSON.stringify(body);
        const response = await handleBotMethod(
          new Request(`https://api.atumplatform.com/bot${BOT_TOKEN}/${method}`, {
            method: "POST",
            headers: { "content-type": "application/json" },
            body: rawRequestUtf8,
          }),
          BOT_TOKEN,
          method,
          service,
        );
        const rawResponseUtf8 = await response.text();
        return {
          request: {
            http_method: "POST" as const,
            method,
            raw_body_utf8: rawRequestUtf8,
            request_digest_sha256: sha256Hex(rawRequestUtf8),
            body,
          },
          response: {
            status: response.status,
            raw_body_utf8: rawResponseUtf8,
            body: JSON.parse(rawResponseUtf8) as unknown,
          },
        };
      };

      // 1. Accept consent and issue + sign Launch #1 (primary).
      await acceptConsent(client);
      const primaryLaunch = await issueAndSignLaunch(client, CODE_PRIMARY);

      const primaryRedeemBody = {
        profile: "atum.app-launch-redeem/2",
        code: CODE_PRIMARY,
        idempotency_key: IDEMPOTENCY_PRIMARY,
        app_version_id: APP_VERSION_ID,
        audience: AUDIENCE,
      };
      const redeem = await postRaw("redeemLaunch", primaryRedeemBody);
      expect(redeem.response.status).toBe(200);
      expect(BotApiMethodRequestSchemas.redeemLaunch.safeParse(redeem.request.body).success).toBe(true);
      expect(BotApiMethodResponseSchemas.redeemLaunch.safeParse(redeem.response.body).success).toBe(true);
      expect((redeem.response.body as { result: { outcome: string; replay: boolean } }).result).toMatchObject({
        outcome: "redeemed",
        replay: false,
      });

      // 2. Identical unchanged request -> real PG17 replay: true with identical wire.
      const redeemReplay = await postRaw("redeemLaunch", primaryRedeemBody);
      expect(redeemReplay.request.raw_body_utf8).toBe(redeem.request.raw_body_utf8);
      expect(redeemReplay.request.request_digest_sha256).toBe(redeem.request.request_digest_sha256);
      expect(redeemReplay.response.status).toBe(200);
      expect((redeemReplay.response.body as { result: { outcome: string; replay: boolean; wire: unknown } }).result).toEqual({
        outcome: "redeemed",
        replay: true,
        wire: (redeem.response.body as { result: { wire: unknown } }).result.wire,
      });

      // 3. Changed request under the SAME idempotency_key (adding route_id) -> real PG17 refuses with outcome: "invalid".
      const redeemChangedRequest = await postRaw("redeemLaunch", {
        ...primaryRedeemBody,
        route_id: ROUTE_ID,
      });
      expect(redeemChangedRequest.request.request_digest_sha256).not.toBe(redeem.request.request_digest_sha256);
      expect(redeemChangedRequest.response.status).toBe(200);
      expect(redeemChangedRequest.response.raw_body_utf8).toBe('{"ok":true,"result":{"outcome":"invalid"}}');

      // 4. authorizeLaunch under real eligible / current-consent state -> true.
      const authorizeTrue = await postRaw("authorizeLaunch", { launch_id: primaryLaunch.launch_id });
      expect(authorizeTrue.response.status).toBe(200);
      expect(authorizeTrue.response.raw_body_utf8).toBe('{"ok":true,"result":true}');

      // 5. Withdraw consent in real PG17 -> authorizeLaunch under 0630 -> false.
      await revokeConsent(client);
      const authorizeFalse = await postRaw("authorizeLaunch", { launch_id: primaryLaunch.launch_id });
      expect(authorizeFalse.response.status).toBe(200);
      expect(authorizeFalse.response.raw_body_utf8).toBe('{"ok":true,"result":false}');

      // 6. Re-accept consent and issue + sign a SEPARATE Launch #2, redeemed first-time WITH route_id.
      await acceptConsent(client);
      const routeLaunch = await issueAndSignLaunch(client, CODE_WITH_ROUTE);
      expect(routeLaunch.launch_id).not.toBe(primaryLaunch.launch_id);
      const redeemWithRoute = await postRaw("redeemLaunch", {
        profile: "atum.app-launch-redeem/2",
        code: CODE_WITH_ROUTE,
        idempotency_key: IDEMPOTENCY_WITH_ROUTE,
        app_version_id: APP_VERSION_ID,
        audience: AUDIENCE,
        route_id: ROUTE_ID,
      });
      expect(redeemWithRoute.response.status).toBe(200);
      expect(BotApiMethodRequestSchemas.redeemLaunch.safeParse(redeemWithRoute.request.body).success).toBe(true);
      expect(BotApiMethodResponseSchemas.redeemLaunch.safeParse(redeemWithRoute.response.body).success).toBe(true);
      expect((redeemWithRoute.response.body as { result: { outcome: string; replay: boolean } }).result).toMatchObject({
        outcome: "redeemed",
        replay: false,
      });

      // Verify BOTH signed wires from real PG17 + real signing worker with the public verifier.
      const publicKey = createPublicKey({
        key: Buffer.concat([
          Buffer.from("302a300506032b6570032100", "hex"),
          Buffer.from(FIXTURE_PUBLIC_KEY_BASE64URL, "base64url"),
        ]),
        format: "der",
        type: "spki",
      });
      const verifyWire = (wire: unknown, now: string) =>
        parseAppLaunchV2Envelope(wire, {
          issuer: ISSUER,
          audience: AUDIENCE,
          appId: APP_ID,
          appVersionId: APP_VERSION_ID,
          botId: APP_ID,
          routeId: ROUTE_ID,
          now: new Date(now),
          verify: (input, signature, keyId) =>
            keyId === KEY_ID && verify(null, input, publicKey, Buffer.from(signature, "base64url")),
        });

      const primaryVerified = verifyWire(
        (redeem.response.body as { result: { wire: unknown } }).result.wire,
        primaryLaunch.now,
      );
      expect(primaryVerified.payload_utf8).toBe(primaryLaunch.payload_utf8);
      const routeVerified = verifyWire(
        (redeemWithRoute.response.body as { result: { wire: unknown } }).result.wire,
        routeLaunch.now,
      );
      expect(routeVerified.payload_utf8).toBe(routeLaunch.payload_utf8);

      const captured = {
        version: "atum.app-launch-v2-exchange/1",
        capture_provenance: {
          producer:
            "apps/shell/src/lib/bot-api/handlers.ts#handleBotMethod + apps/shell/src/lib/bot-api/panel.ts#botPanelMethod + apps/execution-request-authority/src/authority.ts#createLaunchSigningAuthority + postgresql@17 (0001..0637)",
          capture_command: "UPDATE_APP_LAUNCH_V2_EXCHANGE=1 bash scripts/test-app-launch-v2-exchange-native.sh",
        },
        fixture_key: {
          key_id: KEY_ID,
          private_key_seed_base64url: FIXTURE_SEED_BASE64URL,
          public_key_base64url: FIXTURE_PUBLIC_KEY_BASE64URL,
        },
        expected: {
          issuer: ISSUER,
          audience: AUDIENCE,
          app_id: APP_ID,
          app_version_id: APP_VERSION_ID,
          bot_id: APP_ID,
          route_id: ROUTE_ID,
        },
        launches: {
          primary: primaryLaunch,
          with_route: routeLaunch,
        },
        redeem: { launch: "primary", ...redeem },
        redeem_replay: { launch: "primary", ...redeemReplay },
        redeem_changed_request: { launch: "primary", ...redeemChangedRequest },
        redeem_with_route: { launch: "with_route", ...redeemWithRoute },
        authorize_true: { launch: "primary", authority_state: "consent_current", ...authorizeTrue },
        authorize_false: { launch: "primary", authority_state: "consent_revoked", ...authorizeFalse },
      };

      if (UPDATE) {
        writeFileSync(VECTOR_PATH, `${JSON.stringify(captured, null, 2)}\n`);
      } else {
        const pinned = JSON.parse(readFileSync(VECTOR_PATH, "utf8")) as typeof captured;
        expect(pinned.version).toBe(captured.version);
        expect(pinned.redeem.request.raw_body_utf8).toBe(captured.redeem.request.raw_body_utf8);
        expect(pinned.redeem_replay.request.raw_body_utf8).toBe(captured.redeem_replay.request.raw_body_utf8);
        expect(pinned.redeem_changed_request.request.raw_body_utf8).toBe(captured.redeem_changed_request.request.raw_body_utf8);
        expect(pinned.redeem_changed_request.response.raw_body_utf8).toBe(captured.redeem_changed_request.response.raw_body_utf8);
        expect(pinned.redeem_with_route.request.raw_body_utf8).toBe(captured.redeem_with_route.request.raw_body_utf8);
        expect(pinned.authorize_true.response.raw_body_utf8).toBe(captured.authorize_true.response.raw_body_utf8);
        expect(pinned.authorize_false.response.raw_body_utf8).toBe(captured.authorize_false.response.raw_body_utf8);
        // Verify pinned signed envelopes also pass with the fixture key.
        expect(
          verifyWire(
            (pinned.redeem.response.body as { result: { wire: unknown } }).result.wire,
            pinned.launches.primary.now,
          ).payload_utf8,
        ).toBe(pinned.launches.primary.payload_utf8);
        expect(
          verifyWire(
            (pinned.redeem_with_route.response.body as { result: { wire: unknown } }).result.wire,
            pinned.launches.with_route.now,
          ).payload_utf8,
        ).toBe(pinned.launches.with_route.payload_utf8);
      }
    } finally {
      pgClient = null;
      await client.end();
    }
  });
});
