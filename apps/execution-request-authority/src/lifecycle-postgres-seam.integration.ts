import { createPublicKey, randomBytes, randomUUID, verify } from "node:crypto";
import assert from "node:assert/strict";
import { test } from "node:test";

import { parseLifecycleV2Envelope } from "@atum/protocol";
import postgres from "postgres";

import {
  createLifecycleSigningAuthority,
  type LifecycleSigningStore,
  type SignableLifecycleEnvelope,
} from "./authority.js";

const rollback = new Error("rollback_lifecycle_postgres_seam_fixture");

test("PostgreSQL lifecycle bytes cross the real signer and protocol verifier unchanged", async () => {
  const databaseUrl = process.env.ATUM_TEST_DATABASE_URL;
  assert.ok(databaseUrl, "ATUM_TEST_DATABASE_URL is required");
  const sql = postgres(databaseUrl, { max: 1 });
  try {
    await sql.begin(async (tx) => {
      const userId = randomUUID();
      const appId = randomUUID();
      const versionId = randomUUID();
      const credentialId = randomUUID();
      const keyId = `lifecycle-seam-${randomBytes(6).toString("hex")}`;
      const slug = `lifecycle-${randomBytes(6).toString("hex")}`;
      const issuer = "https://atum.example";
      const audience = "https://moon.example";

      await tx`insert into auth.users(
          id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,
          raw_app_meta_data,raw_user_meta_data,created_at,updated_at
        ) values(
          ${userId}::uuid,'00000000-0000-0000-0000-000000000000','authenticated',
          'authenticated',${`${slug}@example.test`},'',now(),'{}','{}',now(),now()
        )`;
      await tx`insert into atum.apps(id,slug,display_name,verification_tier)
        values(${appId}::uuid,${slug},'Lifecycle Seam','unverified')`;
      await tx`insert into atum.app_versions(
          id,app_id,version,runtime_kind,runtime_base_url,protocol_version,
          manifest_digest,config_digest,status,conformance_status,conformance_evidence_digest
        ) values(
          ${versionId}::uuid,${appId}::uuid,'1.0.0','remote',${audience},0,
          ${"1".repeat(64)},${"2".repeat(64)},'approved','passed',${"3".repeat(64)}
        )`;
      await tx`update atum.apps set active_version_id=${versionId}::uuid,status='active'
        where id=${appId}::uuid`;
      await tx`insert into atum.app_service_credentials(
          id,app_id,direction,secret_hash,scopes
        ) values(
          ${credentialId}::uuid,${appId}::uuid,'platform_to_app',${"4".repeat(64)},
          array['lifecycle.deliver']
        )`;
      await tx`insert into atum.app_lifecycle_endpoints(
          app_id,app_version_id,issuer,audience,delivery_url,credential_id
        ) values(
          ${appId}::uuid,${versionId}::uuid,${issuer},${audience},
          ${`${audience}/api/atum/lifecycle`},${credentialId}::uuid
        )`;
      await tx`select atum.configure_app_lifecycle_profiles(
        ${versionId}::uuid,array['atum.app-lifecycle/1','atum.app-lifecycle/2']::text[]
      )`;
      await tx`insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri)
        values(${appId}::uuid,${versionId}::uuid,${`${audience}/linked`})`;
      await tx`select atum.ensure_account_membership(
        ${userId}::uuid,${randomBytes(32)},null,1)`;
      const claims = await tx<{ claim_id: string }[]>`
        select atum.create_app_claim(
          ${appId}::uuid,${versionId}::uuid,${randomBytes(32).toString("base64url")},
          ${`seam-create-${randomBytes(6).toString("hex")}`},600,${`${audience}/linked`},
          ${randomBytes(32).toString("hex")},${randomBytes(32).toString("hex")}
        )->>'claim_id' as claim_id`;
      await tx`select atum.redeem_app_claim(
        ${claims[0]!.claim_id}::uuid,${userId}::uuid,
        ${`seam-redeem-${randomBytes(6).toString("hex")}`},${randomBytes(32).toString("hex")}
      )`;

      let exactPrepared: SignableLifecycleEnvelope | null = null;
      const seed = randomBytes(32).toString("base64url");
      const bootstrapStore: LifecycleSigningStore = {
        async assertKey() {},
        async prepareNextEnvelope() { return null; },
        async storeSignature() {},
        async quarantineEnvelope() {},
      };
      const bootstrapAuthority = createLifecycleSigningAuthority(bootstrapStore, keyId, seed);
      await tx`select atum.register_app_lifecycle_signing_key(
        ${keyId},${bootstrapAuthority.publicKey},${3600})`;
      const store: LifecycleSigningStore = {
        async assertKey(targetKeyId, publicKey) {
          await tx`select atum.assert_app_lifecycle_signing_key(${targetKeyId},${publicKey})`;
        },
        async prepareNextEnvelope(targetKeyId) {
          const rows = await tx<{ value: SignableLifecycleEnvelope | null }[]>`
            select atum.prepare_next_app_lifecycle_envelope(${targetKeyId}) as value`;
          exactPrepared = rows[0]?.value ?? null;
          return exactPrepared;
        },
        async storeSignature(outboxId, targetKeyId, payloadUtf8, signature) {
          await tx`select atum.store_app_lifecycle_signature(
            ${outboxId}::uuid,${targetKeyId},${payloadUtf8},${signature})`;
        },
        async quarantineEnvelope(outboxId, targetKeyId, errorCode) {
          await tx`select atum.quarantine_app_lifecycle_envelope(
            ${outboxId}::uuid,${targetKeyId},${errorCode})`;
        },
      };
      const authority = createLifecycleSigningAuthority(
        store, keyId, seed,
      );
      await authority.initialize();
      await tx`update atum.app_lifecycle_endpoints set enabled=true
        where app_version_id=${versionId}::uuid`;
      const signed = await authority.signNextEnvelope();
      assert.ok(signed);
      assert.ok(exactPrepared);
      const persistedPayloads = await tx<{ payload_utf8: string }[]>`
        select payload_utf8 from atum.app_claim_lifecycle_outbox
        where id=${signed.outbox_id}::uuid`;

      const deliveries = await tx<{ value: {
        outbox_id: string;
        lease_token: string;
        wire: unknown;
      } }[]>`select atum.claim_app_lifecycle_delivery(60) as value`;
      const delivery = deliveries[0]!.value;
      const key = createPublicKey({
        key: Buffer.concat([
          Buffer.from("302a300506032b6570032100", "hex"),
          Buffer.from(authority.publicKey, "base64url"),
        ]),
        format: "der",
        type: "spki",
      });
      const parsed = parseLifecycleV2Envelope(delivery.wire, {
        issuer,
        audience,
        appId,
        appVersionId: versionId,
        now: new Date(),
        verify: (input, signature) => verify(null, input, key, Buffer.from(signature, "base64url")),
      });
      assert.equal(
        Buffer.compare(Buffer.from(parsed.payload_utf8), Buffer.from(persistedPayloads[0]!.payload_utf8)),
        0,
      );
      assert.match(parsed.payload.event.data.pairwise_subject, /^ps_[A-Za-z0-9_-]{43}$/u);
      assert.ok(!parsed.payload_utf8.includes(userId));
      assert.ok(!parsed.payload_utf8.includes(`${slug}@example.test`));

      await tx`select atum.settle_app_lifecycle_delivery(
        ${delivery.outbox_id}::uuid,${delivery.lease_token}::uuid,true,200,
        ${parsed.event_id}::uuid,${randomBytes(32).toString("hex")},null,30,true
      )`;
      const settled = await tx<{ delivered: boolean; receipts: number }[]>`
        select outbox.delivered_at is not null as delivered,
          (select count(*)::integer from atum.app_lifecycle_delivery_receipts) as receipts
        from atum.app_claim_lifecycle_outbox outbox where outbox.id=${delivery.outbox_id}::uuid`;
      assert.equal(settled[0]!.delivered, true);
      assert.equal(settled[0]!.receipts, 1);

      await tx`select atum.unlink_app_account(
        ${appId}::uuid,${userId}::uuid,'member_disconnected',
        ${`seam-unlink-${randomBytes(6).toString("hex")}`}
      )`;
      const unlinkSigned = await authority.signNextEnvelope();
      assert.ok(unlinkSigned);
      const unlinkDeliveries = await tx<{ value: {
        outbox_id: string;
        lease_token: string;
        wire: unknown;
      } }[]>`select atum.claim_app_lifecycle_delivery(60) as value`;
      const unlinkDelivery = unlinkDeliveries[0]!.value;
      const unlinkParsed = parseLifecycleV2Envelope(unlinkDelivery.wire, {
        issuer,
        audience,
        appId,
        appVersionId: versionId,
        now: new Date(),
        verify: (input, signature) => verify(null, input, key, Buffer.from(signature, "base64url")),
      });
      assert.equal(unlinkParsed.payload.operation, "link.unlinked");
      assert.equal(unlinkParsed.payload.event.data.link_epoch, 2);
      assert.ok(!unlinkParsed.payload_utf8.includes(userId));
      throw rollback;
    });
  } catch (error) {
    if (error !== rollback) throw error;
  } finally {
    await sql.end();
  }
});
