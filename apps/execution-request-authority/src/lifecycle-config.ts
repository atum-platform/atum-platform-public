import {
  parseSigningAuthorityConfig,
  type SigningAuthorityConfig,
} from "./signing-server.js";

export type LifecycleAuthorityConfig = SigningAuthorityConfig;

export function lifecycleAuthorityConfig(
  environment: NodeJS.ProcessEnv = process.env,
): LifecycleAuthorityConfig {
  return parseSigningAuthorityConfig(
    {
      databaseUrlEnv: "ATUM_LIFECYCLE_AUTHORITY_DATABASE_URL",
      invalidDatabaseUrlError: "invalid_lifecycle_database_url",
      keyIdEnv: "ATUM_LIFECYCLE_SIGNING_KEY_ID",
      privateKeyEnv: "ATUM_LIFECYCLE_SIGNING_PRIVATE_KEY",
      pollMsEnv: "ATUM_LIFECYCLE_AUTHORITY_POLL_MS",
    },
    environment,
  );
}
