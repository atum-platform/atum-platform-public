import { createLaunchSigningAuthority, type LaunchSigningStore } from "./authority.js";
import { launchAuthorityConfig } from "./launch-config.js";
import { runSigningAuthorityServer } from "./signing-server.js";

await runSigningAuthorityServer({
  config: launchAuthorityConfig(),
  authorityRole: "atum_launch_signing_authority",
  roleNotAssumedError: "launch_authority_role_not_assumed",
  listenChannel: "atum_app_launch_signing",
  logPrefix: "app-launch-authority",
  quarantineIdField: "launch_id",
  createAuthority(sql, config) {
    const store: LaunchSigningStore = {
      async assertKey(keyId, publicKey) {
        await sql`select atum.assert_app_launch_signing_key(${keyId},${publicKey})`;
      },
      async prepareNextEnvelope(keyId) {
        const rows = await sql`
          select atum.prepare_next_app_launch_envelope(${keyId}) as value`;
        return rows[0]?.value ?? null;
      },
      async storeSignature(launchId, keyId, payloadUtf8, signature) {
        await sql`select atum.store_app_launch_signature(
          ${launchId}::uuid,${keyId},${payloadUtf8},${signature})`;
      },
      async quarantineEnvelope(launchId, keyId) {
        await sql`select atum.quarantine_app_launch_envelope(${launchId}::uuid,${keyId})`;
      },
    };
    return createLaunchSigningAuthority(store, config.keyId, config.privateKeySeed);
  },
});
