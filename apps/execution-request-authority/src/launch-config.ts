import {
  parseSigningAuthorityConfig,
  type SigningAuthorityConfig,
} from "./signing-server.js";

export type LaunchAuthorityConfig = SigningAuthorityConfig;

/**
 * Launch-only settings. The launch worker wakes immediately on PostgreSQL
 * `LISTEN atum_app_launch_signing` and falls back to polling every 30 seconds
 * so dropped-LISTEN events are still drained while cutting idle polls by ~97%.
 * The envelope bounds overrides (50 ms – 60 s) so a misconfiguration cannot
 * spin or stall the database.
 */
export function launchAuthorityConfig(
  environment: NodeJS.ProcessEnv = process.env,
): LaunchAuthorityConfig {
  return parseSigningAuthorityConfig(
    {
      databaseUrlEnv: "ATUM_LAUNCH_AUTHORITY_DATABASE_URL",
      invalidDatabaseUrlError: "invalid_launch_database_url",
      keyIdEnv: "ATUM_LAUNCH_SIGNING_KEY_ID",
      privateKeyEnv: "ATUM_LAUNCH_SIGNING_PRIVATE_KEY",
      pollMsEnv: "ATUM_LAUNCH_AUTHORITY_POLL_MS",
    },
    environment,
  );
}
