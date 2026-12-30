import { createLifecycleSigningAuthority, type LifecycleSigningStore } from "./authority.js";
import { lifecycleAuthorityConfig } from "./lifecycle-config.js";
import { runSigningAuthorityServer } from "./signing-server.js";

await runSigningAuthorityServer({
  config: lifecycleAuthorityConfig(),
  authorityRole: "atum_lifecycle_signing_authority",
  roleNotAssumedError: "lifecycle_authority_role_not_assumed",
  listenChannel: "atum_app_lifecycle_signing",
  logPrefix: "app-lifecycle-authority",
  quarantineIdField: "outbox_id",
  createAuthority(sql, config) {
    const store: LifecycleSigningStore = {
      async assertKey(keyId, publicKey) {
        await sql`select atum.assert_app_lifecycle_signing_key(${keyId},${publicKey})`;
      },
      async prepareNextEnvelope(keyId) {
        const rows = await sql`
          select atum.prepare_next_app_lifecycle_envelope(${keyId}) as value`;
        return rows[0]?.value ?? null;
      },
      async storeSignature(outboxId, keyId, payloadUtf8, signature) {
        await sql`select atum.store_app_lifecycle_signature(
          ${outboxId}::uuid,${keyId},${payloadUtf8},${signature})`;
      },
      async quarantineEnvelope(outboxId, keyId, errorCode) {
        await sql`select atum.quarantine_app_lifecycle_envelope(
          ${outboxId}::uuid,${keyId},${errorCode})`;
      },
    };
    return createLifecycleSigningAuthority(store, config.keyId, config.privateKeySeed);
  },
});
