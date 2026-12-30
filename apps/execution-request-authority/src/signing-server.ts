import postgres from "postgres";

import {
  lifecycleWorkerErrorCode,
  runLifecycleWorker,
  type LifecycleQueueAuthority,
} from "./lifecycle-runtime.js";
import { createListenWake, runWithListenWake } from "./listen-wake.js";

export const AUTHORITY_DB_CONNECT_TIMEOUT_SECONDS = 5;
export const AUTHORITY_DB_STATEMENT_TIMEOUT_MS = 10_000;
export const AUTHORITY_DB_IDLE_TIMEOUT_SECONDS = 30;
export const DEFAULT_LISTEN_FALLBACK_POLL_MS = 30_000;

export type SigningAuthorityConfig = {
  databaseUrl: string;
  keyId: string;
  privateKeySeed: string;
  pollMilliseconds: number;
};

export type SigningAuthorityConfigSpec = {
  databaseUrlEnv: string;
  invalidDatabaseUrlError: string;
  keyIdEnv: string;
  privateKeyEnv: string;
  pollMsEnv: string;
};

function requiredEnv(environment: NodeJS.ProcessEnv, name: string): string {
  const value = environment[name];
  if (!value) throw new Error(`${name}_required`);
  return value;
}

function validatedDatabaseUrl(
  environment: NodeJS.ProcessEnv,
  envName: string,
  invalidError: string,
): string {
  const value = requiredEnv(environment, envName);
  try {
    const parsed = new URL(value);
    if ((parsed.protocol !== "postgres:" && parsed.protocol !== "postgresql:")
      || !parsed.username || !parsed.hostname || parsed.pathname === "/") {
      throw new Error("invalid");
    }
  } catch {
    // Do not retain the URL parser's error: ERR_INVALID_URL carries the raw
    // connection string, including its password, in an enumerable property.
    throw new Error(invalidError);
  }
  return value;
}

export function parseSigningAuthorityConfig(
  spec: SigningAuthorityConfigSpec,
  environment: NodeJS.ProcessEnv = process.env,
): SigningAuthorityConfig {
  const pollMilliseconds = Number(
    environment[spec.pollMsEnv] ?? String(DEFAULT_LISTEN_FALLBACK_POLL_MS),
  );
  if (!Number.isInteger(pollMilliseconds) || pollMilliseconds < 50 || pollMilliseconds > 60_000) {
    throw new Error(`${spec.pollMsEnv}_invalid`);
  }

  return {
    databaseUrl: validatedDatabaseUrl(environment, spec.databaseUrlEnv, spec.invalidDatabaseUrlError),
    keyId: requiredEnv(environment, spec.keyIdEnv),
    privateKeySeed: requiredEnv(environment, spec.privateKeyEnv),
    pollMilliseconds,
  };
}

export function signingAuthorityPostgresOptions(authorityRole?: string, max = 1) {
  return {
    max,
    connect_timeout: AUTHORITY_DB_CONNECT_TIMEOUT_SECONDS,
    ...(max > 1 ? { idle_timeout: AUTHORITY_DB_IDLE_TIMEOUT_SECONDS } : {}),
    connection: {
      ...(authorityRole ? { options: `-c role=${authorityRole}` } : {}),
      statement_timeout: AUTHORITY_DB_STATEMENT_TIMEOUT_MS,
    },
  };
}

export type IsolatedAuthorityHandle = LifecycleQueueAuthority & {
  keyId: string;
  initialize(): Promise<void>;
};

export type SigningAuthorityServerSpec = {
  config: SigningAuthorityConfig;
  authorityRole: string;
  roleNotAssumedError: string;
  listenChannel: string;
  logPrefix: string;
  quarantineIdField: "launch_id" | "outbox_id";
  createAuthority(sql: postgres.Sql, config: SigningAuthorityConfig): IsolatedAuthorityHandle;
};

export async function runSigningAuthorityServer(
  spec: SigningAuthorityServerSpec,
): Promise<void> {
  // postgres.js spawns a dedicated internal connection for sql.listen() with
  // max: 1, idle_timeout: null, and max_lifetime: null, inheriting the startup
  // role and statement_timeout options without starving the query pool below.
  const sql = postgres(
    spec.config.databaseUrl,
    signingAuthorityPostgresOptions(spec.authorityRole, 1),
  );
  const authority = spec.createAuthority(sql, spec.config);

  const wake = createListenWake({
    onListenReady(channel) {
      process.stdout.write(`${spec.logPrefix}: listen_ready channel=${channel}\n`);
    },
    onListenError(error) {
      process.stderr.write(
        `${spec.logPrefix}: listen_unavailable code=${lifecycleWorkerErrorCode(error)}\n`,
      );
    },
  });

  let failureCode: string | null = null;
  try {
    const result = await runWithListenWake({
      wake,
      channel: spec.listenChannel,
      async beforeRun() {
        // PostgreSQL applies this role in every new backend's startup options. This
        // survives postgres.js connection lifetime recycling and reconnection.
        const identity = await sql<{ current_user: string }[]>`select current_user`;
        if (identity[0]?.current_user !== spec.authorityRole) {
          throw new Error(spec.roleNotAssumedError);
        }
        await authority.initialize();
        process.stdout.write(
          `${spec.logPrefix}: ready key=${authority.keyId} listen=${spec.listenChannel} poll_ms=${spec.config.pollMilliseconds}\n`,
        );
      },
      subscribe: (channel, onNotify, onListen) =>
        sql.listen(channel, () => onNotify(), onListen),
      run: () =>
        runLifecycleWorker(authority, spec.config.pollMilliseconds, {
          isStopping: wake.isStopping,
          beginCycle: wake.beginCycle,
          idle: wake.idle,
          report(event, metadata) {
            const fields = [
              metadata?.errorCode ? `code=${metadata.errorCode}` : null,
              metadata?.outboxId ? `${spec.quarantineIdField}=${metadata.outboxId}` : null,
            ].filter(Boolean).join(" ");
            process.stdout.write(`${spec.logPrefix}: ${event}${fields ? ` ${fields}` : ""}\n`);
          },
        }),
      closeDatabase: () => sql.end({ timeout: 5 }),
    });
    if (result.status === "failed") {
      failureCode = result.errorCode;
    }
  } catch (error) {
    failureCode = lifecycleWorkerErrorCode(error);
  }

  if (failureCode) {
    process.stderr.write(`${spec.logPrefix}: ${failureCode}\n`);
    process.exitCode = 1;
  }
}
