import { createPublicKey, randomBytes, randomUUID, verify } from "node:crypto";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { parseAppLaunchEnvelope } from "@atum/protocol";
import postgres from "postgres";

import {
  createLaunchSigningAuthority,
  type LaunchSigningStore,
  type SignableLaunchEnvelope,
} from "./authority.js";

const rollback = new Error("rollback_launch_postgres_seam_fixture");

/**
 * PostgreSQL authors the launch envelope bytes; the real signer signs them;
 * the protocol verifier accepts the redeemed wire with the route bound. The
 * whole fixture rolls back. When the target database has not applied the
 * launch migration yet (a local instance carrying other branches' history),
 * the migration itself is applied inside the same transaction.
 */
test("PostgreSQL launch bytes cross the real signer and protocol verifier unchanged", async () => {
  const databaseUrl = process.env.ATUM_TEST_DATABASE_URL;
  assert.ok(databaseUrl, "ATUM_TEST_DATABASE_URL is required");
  const sql = postgres(databaseUrl, { max: 1 });
  try {
    await sql.begin(async (tx) => {
      const applied = await tx<{ present: boolean }[]>`
        select to_regclass('atum.app_launch_codes') is not null as present`;
      if (!applied[0]?.present) {
        const migration = readFileSync(
          new URL("../../../supabase/migrations/0079_app_launch_authority.sql", import.meta.url), "utf8",
        );
        await tx.unsafe(migration);
      }
      const applied80 = await tx<{ present: boolean }[]>`
        select to_regproc('atum.purge_terminal_app_launch_rows') is not null as present`;
      if (!applied80[0]?.present) {
        const migration80 = readFileSync(
          new URL("../../../supabase/migrations/0080_app_launch_active_member.sql", import.meta.url), "utf8",
        );
        await tx.unsafe(migration80);
      }

      const userId = randomUUID();
      // Slice 1 is Moon only, so the seam launches the seeded Moon app under a
      // fresh approved version that this transaction owns and rolls back.
      const appId = "00000000-0000-4000-8000-000000000002";
      const versionId = randomUUID();
      const subjectId = randomUUID();
      const installationId = randomUUID();
      const keyId = `launch-seam-${randomBytes(6).toString("hex")}`;
      const slug = `launch-${randomBytes(6).toString("hex")}`;
      const issuer = "https://atum.example";
      const audience = "https://moon.example";
      const pairwiseSubject = `ps_${randomBytes(32).toString("base64url").slice(0, 43)}`;

      await tx`insert into auth.users(
          id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,
          raw_app_meta_data,raw_user_meta_data,created_at,updated_at
        ) values(
          ${userId}::uuid,'00000000-0000-0000-0000-000000000000','authenticated',
          'authenticated',${`${slug}@example.test`},'',now(),'{}','{}',now(),now()
        )`;
      await tx`select atum.ensure_account_membership(${userId}::uuid,${randomBytes(32)},null,1)`;
      await tx`insert into atum.app_versions(
          id,app_id,version,runtime_kind,runtime_base_url,protocol_version,
          manifest_digest,config_digest,status,conformance_status,conformance_evidence_digest
        ) values(
          ${versionId}::uuid,${appId}::uuid,${`seam-${randomBytes(4).toString("hex")}`},'remote',${audience},0,
          ${"1".repeat(64)},${"2".repeat(64)},'approved','passed',${"3".repeat(64)}
        )`;
      await tx`update atum.apps set active_version_id=${versionId}::uuid,status='active'
        where id=${appId}::uuid and slug='moon'`;
      await tx`insert into atum.app_subjects(id,app_id,user_id,subject_token)
        values(${subjectId}::uuid,${appId}::uuid,${userId}::uuid,${pairwiseSubject})`;
      await tx`insert into atum.app_installations(id,app_id,user_id,subject_id,link_epoch)
        values(${installationId}::uuid,${appId}::uuid,${userId}::uuid,${subjectId}::uuid,2)`;
      await tx`insert into atum.app_account_links(
          app_id,installation_id,subject_id,established_app_version_id,
          external_account_ref,link_origin,authority_state,linked_at
        ) values(
          ${appId}::uuid,${installationId}::uuid,${subjectId}::uuid,${versionId}::uuid,
          ${randomBytes(32).toString("base64url").slice(0, 43)},'explicit','active',now()
        )`;
      await tx`select atum.configure_app_launch_policy(${appId}::uuid,'linked_only')`;
      const digest = await tx<{ value: string }[]>`
        select atum.app_launch_declaration_digest(
          ${appId}::uuid,${versionId}::uuid,'/atum/launch',array['readings','chat']::text[]
        ) as value`;
      const endpoint = await tx<{ id: string }[]>`
        select atum.register_app_launch_endpoint(
          ${appId}::uuid,${versionId}::uuid,'/atum/launch',array['readings','chat']::text[],${digest[0]!.value}
        ) as id`;
      await tx`select atum.set_app_launch_endpoint_enabled(${endpoint[0]!.id}::uuid,true)`;

      let exactPrepared: SignableLaunchEnvelope | null = null;
      const seed = randomBytes(32).toString("base64url");
      const store: LaunchSigningStore = {
        async assertKey(requestedKeyId, publicKey) {
          await tx`select atum.register_app_launch_signing_key(${requestedKeyId},${publicKey})`;
          await tx`select atum.assert_app_launch_signing_key(${requestedKeyId},${publicKey})`;
        },
        async prepareNextEnvelope(requestedKeyId) {
          const rows = await tx<{ value: SignableLaunchEnvelope | null }[]>`
            select atum.prepare_next_app_launch_envelope(${requestedKeyId}) as value`;
          const prepared = rows[0]?.value ?? null;
          // Keep the first prepared row; the drain check that follows returns null.
          if (prepared) exactPrepared = prepared;
          return prepared;
        },
        async storeSignature(launchId, requestedKeyId, payloadUtf8, signature) {
          await tx`select atum.store_app_launch_signature(
            ${launchId}::uuid,${requestedKeyId},${payloadUtf8},${signature})`;
        },
        async quarantineEnvelope(launchId, requestedKeyId) {
          await tx`select atum.quarantine_app_launch_envelope(${launchId}::uuid,${requestedKeyId})`;
        },
      };
      const authority = createLaunchSigningAuthority(store, keyId, seed);
      await authority.initialize();

      const codeHash = randomBytes(32).toString("hex");
      const issued = await tx<{ value: { launch_id: string; path: string; expires_at: string } }[]>`
        select atum.issue_app_launch_code(
          ${userId}::uuid,${appId}::uuid,'readings',0,${codeHash},${issuer},${audience}
        ) as value`;
      assert.equal(issued[0]!.value.path, "/atum/launch");

      const signed = await authority.signNextEnvelope();
      assert.ok(signed && "launch_signature" in signed, "the real signer signed the prepared row");
      assert.ok(exactPrepared);
      assert.equal(signed.launch_id, issued[0]!.value.launch_id);
      assert.equal(await authority.signNextEnvelope(), null, "nothing else was waiting");

      const redeemed = await tx<{ value: { outcome: string; replay: boolean; wire: Record<string, string> } }[]>`
        select atum.redeem_app_launch_code(
          ${appId}::uuid,${codeHash},${randomUUID()}::uuid,${randomBytes(32).toString("hex")}
        ) as value`;
      assert.equal(redeemed[0]!.value.outcome, "redeemed");
      const wire = redeemed[0]!.value.wire;
      assert.equal(wire.signature, signed.launch_signature);
      assert.equal(
        Buffer.from(wire.payload_base64url!, "base64url").toString("utf8"),
        (exactPrepared as SignableLaunchEnvelope).payload_utf8,
        "the redeemed wire carries the exact prepared bytes",
      );

      const keys = await tx<{ key_id: string; public_key_base64url: string }[]>`
        select key_id, public_key_base64url from atum.get_app_launch_verification_keys()`;
      const ring = new Map(keys.map((row) => [row.key_id, createPublicKey({
        key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(row.public_key_base64url, "base64url")]),
        format: "der",
        type: "spki",
      })]));
      const parsed = parseAppLaunchEnvelope(wire, {
        issuer,
        audience,
        appId,
        appVersionId: versionId,
        routeId: "readings",
        now: new Date(),
        verify: (input, signature, requestedKeyId) => {
          const key = ring.get(requestedKeyId);
          return key !== undefined && verify(null, input, key, Buffer.from(signature, "base64url"));
        },
      });
      assert.equal(parsed.payload.subject.link_state, "linked");
      assert.equal(parsed.payload.subject.pairwise_subject, pairwiseSubject);
      assert.equal(parsed.payload.subject.installation_id, installationId);
      if (parsed.payload.subject.link_state === "linked") assert.equal(parsed.payload.subject.link_epoch, 2);
      assert.equal(parsed.payload.launch.route_id, "readings");
      assert.equal(parsed.payload.key_id, keyId);
      assert.throws(
        () => parseAppLaunchEnvelope(wire, { issuer, audience, appId, appVersionId: versionId, routeId: "chat", now: new Date(),
          verify: (input, signature, requestedKeyId) => {
            const key = ring.get(requestedKeyId);
            return key !== undefined && verify(null, input, key, Buffer.from(signature, "base64url"));
          } }),
        /route binding/,
      );

      // Rotation through the real authority: K2 becomes the signer, the K1
      // worker restarts inside its overlap, drains a row bound to it, and is
      // refused once the overlap lapses.
      const keyId2 = `launch-seam-${randomBytes(6).toString("hex")}`;
      const seed2 = randomBytes(32).toString("base64url");
      const codeHash2 = randomBytes(32).toString("hex");
      // Issued while K1 is current, so the row binds K1.
      const issued2 = await tx<{ value: { launch_id: string } }[]>`
        select atum.issue_app_launch_code(
          ${userId}::uuid,${appId}::uuid,'chat',1,${codeHash2},${issuer},${audience}
        ) as value`;
      const successor = createLaunchSigningAuthority(store, keyId2, seed2);
      await successor.initialize();
      const states = await tx<{ key_id: string; state: string }[]>`
        select key_id, state from atum.app_launch_signing_keys where key_id in (${keyId}, ${keyId2})`;
      assert.deepEqual(
        Object.fromEntries(states.map((row) => [row.key_id, row.state])),
        { [keyId]: "verify_only", [keyId2]: "signing" },
      );
      assert.equal(await successor.signNextEnvelope(), null, "the successor sees no row bound to the predecessor");
      const restartedPredecessor = createLaunchSigningAuthority(
        { ...store, async assertKey(requestedKeyId, publicKey) {
          await tx`select atum.assert_app_launch_signing_key(${requestedKeyId},${publicKey})`;
        } },
        keyId,
        seed,
      );
      await restartedPredecessor.initialize();
      const drained = await restartedPredecessor.signNextEnvelope();
      assert.ok(drained && "launch_signature" in drained, "the restarted predecessor drains its own row");
      assert.equal(drained.launch_id, issued2[0]!.value.launch_id);
      await tx`update atum.app_launch_signing_keys set verify_until = clock_timestamp() - interval '1 second'
        where key_id = ${keyId}`;
      // The expected refusal runs inside a savepoint: a failed statement
      // otherwise aborts the whole fixture transaction for the checks below.
      await assert.rejects(
        tx.savepoint((sp) => sp`select atum.assert_app_launch_signing_key(${keyId},${authority.publicKey})`),
        /unknown_app_launch_signing_key/,
        "a lapsed predecessor cannot start",
      );

      // Slice 4: a never-linked member under active_member gets a shadow
      // subject the real signer signs and the verifier accepts.
      const shadowUserId = randomUUID();
      await tx`insert into auth.users(
          id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,
          raw_app_meta_data,raw_user_meta_data,created_at,updated_at
        ) values(
          ${shadowUserId}::uuid,'00000000-0000-0000-0000-000000000000','authenticated',
          'authenticated',${`${slug}-shadow@example.test`},'',now(),'{}','{}',now(),now()
        )`;
      await tx`select atum.ensure_account_membership(${shadowUserId}::uuid,${randomBytes(32)},null,1)`;
      await tx`select atum.configure_app_launch_policy(${appId}::uuid,'active_member')`;
      const shadowHash = randomBytes(32).toString("hex");
      const shadowIssued = await tx<{ value: { launch_id: string } }[]>`
        select atum.issue_app_launch_code(
          ${shadowUserId}::uuid,${appId}::uuid,'chat',1,${shadowHash},${issuer},${audience}
        ) as value`;
      const shadowRows = await tx<{ n: number }[]>`
        select count(*)::int as n from atum.app_account_links l
        join atum.app_installations i on i.id = l.installation_id where i.user_id = ${shadowUserId}::uuid`;
      assert.equal(shadowRows[0]!.n, 0, "a shadow launch creates no link row");
      const shadowSigned = await successor.signNextEnvelope();
      assert.ok(shadowSigned && "launch_signature" in shadowSigned, "the signer signs the shadow envelope");
      assert.equal(shadowSigned.launch_id, shadowIssued[0]!.value.launch_id);
      const shadowRedeemed = await tx<{ value: { outcome: string; wire: Record<string, string> } }[]>`
        select atum.redeem_app_launch_code(
          ${appId}::uuid,${shadowHash},${randomUUID()}::uuid,${randomBytes(32).toString("hex")}
        ) as value`;
      assert.equal(shadowRedeemed[0]!.value.outcome, "redeemed");
      const shadowKeys = await tx<{ key_id: string; public_key_base64url: string }[]>`
        select key_id, public_key_base64url from atum.get_app_launch_verification_keys()`;
      const shadowRing = new Map(shadowKeys.map((row) => [row.key_id, createPublicKey({
        key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(row.public_key_base64url, "base64url")]),
        format: "der",
        type: "spki",
      })]));
      const shadowParsed = parseAppLaunchEnvelope(shadowRedeemed[0]!.value.wire, {
        issuer, audience, appId, appVersionId: versionId, routeId: "chat", now: new Date(),
        verify: (input, signature, requestedKeyId) => {
          const key = shadowRing.get(requestedKeyId);
          return key !== undefined && verify(null, input, key, Buffer.from(signature, "base64url"));
        },
      });
      assert.equal(shadowParsed.payload.subject.link_state, "shadow");
      assert.ok(!("link_epoch" in shadowParsed.payload.subject), "a shadow subject carries no epoch");

      throw rollback;
    });
  } catch (error) {
    if (error !== rollback) throw error;
  } finally {
    await sql.end({ timeout: 5 });
  }
});
