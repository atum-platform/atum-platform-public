import { execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import pg from "pg";

function execSyncStrict(bin, args, options = {}) {
  return execFileSync(bin, args, {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
    ...options,
  });
}

// Register immediately, including the window where pg_ctl has spawned the
// postmaster but has not yet reported successful startup.
function trackCluster(pgBin, dir, data, env) {
  function cleanup() {
    if (existsSync(join(data, "postmaster.pid"))) {
      execSyncStrict(pgBin("pg_ctl"), ["-D", data, "-m", "immediate", "-w", "stop"], { env });
    }
    rmSync(dir, { recursive: true, force: true });
    process.off("exit", cleanup);
  }
  process.once("exit", cleanup);
  return cleanup;
}

async function allocateLoopbackPort() {
  const srv = createServer();
  await new Promise((resolve, reject) => {
    srv.once("error", reject);
    srv.listen(0, "127.0.0.1", resolve);
  });
  const addr = srv.address();
  const port = typeof addr === "object" && addr ? addr.port : 0;
  await new Promise((resolve) => srv.close(resolve));
  if (!port) throw new Error("Failed to allocate loopback port");
  return port;
}

/**
 * Starts a disposable PostgreSQL 17.x cluster for the Atum Platform,
 * applies all canonical platform migrations through `0682_atum_id_provider.sql`,
 * configures TLS for `atum_id_login` -> `atum_id_provider`, and seeds the
 * Moon app version, claim return URI, lifecycle endpoint, launch endpoint,
 * signing keys, and `atum_id.clients` registration.
 */
export async function startPlatformPg17({
  platformRoot,
  pg17,
  appId,
  appVersionId,
  moonOrigin,
  platformApiOrigin,
  clientId,
  clientMetadataSha256,
  lifecycleKeyId,
  lifecyclePublicKey,
  launchKeyId,
  launchPublicKey,
}) {
  const port = await allocateLoopbackPort();
  const baseTmp = process.platform === "darwin" ? "/tmp" : tmpdir();
  const dir = mkdtempSync(join(baseTmp, "as-p-"));
  const data = join(dir, "db");
  const providerPassword = randomBytes(32).toString("base64url");
  let adminPool = null;

  const pgBin = pg17.bin;
  const cleanPgEnv = { PATH: process.env.PATH ?? "", LANG: "C", LC_ALL: "C" };
  const cleanup = trackCluster(pgBin, dir, data, cleanPgEnv);
  const psql = (...args) =>
    execSyncStrict(
      pgBin("psql"),
      [
        "-XqAt",
        "-h",
        dir,
        "-p",
        String(port),
        "-U",
        "postgres",
        "-d",
        "postgres",
        "-v",
        "ON_ERROR_STOP=1",
        ...args,
      ],
      { env: { ...cleanPgEnv, PGOPTIONS: "-c client_min_messages=warning" } },
    );

  const stop = async () => {
    try {
      if (adminPool) {
        await adminPool.end().catch(() => {});
        adminPool = null;
      }
    } finally {
      cleanup();
    }
  };

  try {
    writeFileSync(join(dir, "pw"), randomBytes(24).toString("base64url"), { mode: 0o600 });
    execSyncStrict(
      pgBin("initdb"),
      [
        "-D",
        data,
        "-U",
        "postgres",
        "--no-locale",
        "-E",
        "UTF8",
        "--no-sync",
        "--auth-local=trust",
        "--auth-host=scram-sha-256",
        "--pwfile=" + join(dir, "pw"),
      ],
      { env: cleanPgEnv },
    );

    execSyncStrict(process.env.OPENSSL ?? "openssl", [
      "req",
      "-x509",
      "-newkey",
      "rsa:2048",
      "-nodes",
      "-days",
      "1",
      "-subj",
      "/CN=localhost",
      "-addext",
      "subjectAltName=DNS:localhost,IP:127.0.0.1",
      "-keyout",
      join(data, "server.key"),
      "-out",
      join(data, "server.crt"),
    ]);
    chmodSync(join(data, "server.key"), 0o600);

    try {
      execSyncStrict(
        pgBin("pg_ctl"),
        [
          "-D",
          data,
          "-l",
          join(dir, "pg.log"),
          "-o",
          `-h 127.0.0.1 -k '${dir}' -p ${port} -c ssl=on -c timezone=UTC -c max_connections=64 -c log_parameter_max_length_on_error=0`,
          "-w",
          "start",
        ],
        { env: cleanPgEnv },
      );
    } catch (startErr) {
      let pgLog = "";
      try {
        pgLog = readFileSync(join(dir, "pg.log"), "utf8");
      } catch {
        // ignore
      }
      throw new Error(`Platform PG17 start failed: ${startErr.message}\n${pgLog}`);
    }

    // Apply canonical bootstrap and all migrations through 0682_atum_id_provider.sql
    psql("-f", join(platformRoot, "scripts/cloud-native-bootstrap.sql"));
    const migrationsDir = join(platformRoot, "supabase/migrations");
    const migrationFiles = readdirSync(migrationsDir)
      .filter(
        (f) =>
          /^\d+_.*\.sql$/.test(f) &&
          !f.startsWith("0682_") &&
          (f.slice(0, 4) <= "0681" || f.startsWith("20260813")),
      )
      .sort();

    for (const file of migrationFiles) {
      let path = join(migrationsDir, file);
      if (file.startsWith("0013_")) {
        const body = readFileSync(path, "utf8").replace(
          /^create extension if not exists pg_(net|cron).*$/gm,
          "",
        );
        path = join(dir, file);
        writeFileSync(path, body);
      }
      psql("-1", "-f", path);
    }

    const migration0682 = join(migrationsDir, "0682_atum_id_provider.sql");
    psql("-f", migration0682);

    // Set ephemeral password for atum_id_login via stdin (never argv)
    execFileSync(
      pgBin("psql"),
      [
        "-Xq",
        "-v",
        "ON_ERROR_STOP=1",
        "-h",
        dir,
        "-p",
        String(port),
        "-U",
        "postgres",
        "-d",
        "postgres",
      ],
      {
        stdio: ["pipe", "pipe", "pipe"],
        env: cleanPgEnv,
        input: `alter role atum_id_login password '${providerPassword}';\n`,
      },
    );

    const ca = readFileSync(join(data, "server.crt"), "utf8");
    const providerUrl = `postgres://atum_id_login:${providerPassword}@localhost:${port}/postgres`;

    adminPool = new pg.Pool({
      host: dir,
      port,
      user: "postgres",
      database: "postgres",
      max: 24,
    });

    if ((await adminPool.query("show server_version_num")).rows[0].server_version_num.slice(0, 2) !== "17") {
      throw new Error("Platform PG17 required");
    }

    // Seed Moon app approved version, claim return URI, lifecycle endpoint, launch endpoint,
    // signing keys, and atum_id.clients live registration.
    const credentialId = "68200000-0000-4000-8000-000000000099";
    await adminPool.query(
      `
      insert into atum.app_versions(
        id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
        manifest_digest, config_digest, status, conformance_status,
        conformance_evidence_digest, conformance_checked_at, approved_at
      ) values (
        $1::uuid, $2::uuid, '682.seam.1', 'remote', $3, 2,
        repeat('1', 64), repeat('a', 64), 'approved', 'passed',
        repeat('b', 64), clock_timestamp(), clock_timestamp()
      );
      `,
      [appVersionId, appId, moonOrigin],
    );

    await adminPool.query(
      `
      update atum.apps
         set active_version_id = $1::uuid,
             status = 'active',
             launch_policy = 'linked_only',
             connection_required = true,
             disabled_at = null,
             disabled_reason = null
       where id = $2::uuid;
      `,
      [appVersionId, appId],
    );

    await adminPool.query(
      `
      insert into atum.app_claim_return_uris(app_id, app_version_id, return_uri)
      values ($1::uuid, $2::uuid, $3);
      `,
      [appId, appVersionId, `${moonOrigin}/atum/lien-ket/hoan-tat`],
    );

    await adminPool.query(
      `
      insert into atum.app_service_credentials(id, app_id, direction, secret_hash, scopes)
      values ($1::uuid, $2::uuid, 'platform_to_app', repeat('4', 64), array['lifecycle.deliver']);
      `,
      [credentialId, appId],
    );

    await adminPool.query(
      `
      insert into atum.app_lifecycle_endpoints(
        app_id, app_version_id, issuer, audience, delivery_url, credential_id, enabled
      ) values (
        $1::uuid, $2::uuid, $3, $4, $5, $6::uuid, true
      );
      `,
      [
        appId,
        appVersionId,
        platformApiOrigin,
        moonOrigin,
        `${moonOrigin}/api/atum/lifecycle`,
        credentialId,
      ],
    );

    await adminPool.query(
      `select atum.configure_app_lifecycle_profiles($1::uuid, array['atum.app-lifecycle/1','atum.app-lifecycle/2']::text[])`,
      [appVersionId],
    );

    // Register lifecycle signing key
    await adminPool.query(
      `select atum.register_app_lifecycle_signing_key($1, $2, $3)`,
      [lifecycleKeyId, lifecyclePublicKey, 3600],
    );

    // Register launch endpoint + signing key
    const digestRes = await adminPool.query(
      `select atum.app_launch_declaration_digest($1::uuid, $2::uuid, '/atum/launch', array['readings','chat']::text[]) as value`,
      [appId, appVersionId],
    );
    const launchEpRes = await adminPool.query(
      `select atum.register_app_launch_endpoint($1::uuid, $2::uuid, '/atum/launch', array['readings','chat']::text[], $3) as id`,
      [appId, appVersionId, digestRes.rows[0].value],
    );
    await adminPool.query(
      `select atum.set_app_launch_endpoint_enabled($1::uuid, true)`,
      [launchEpRes.rows[0].id],
    );
    await adminPool.query(
      `select atum.register_app_launch_signing_key($1, $2)`,
      [launchKeyId, launchPublicKey],
    );

    // Activate Moon static client in atum_id.clients
    await adminPool.query(
      `
      update atum_id.clients
         set status = 'live',
             metadata_sha256 = $1,
             app_version_id = $2::uuid
       where client_id = $3;
      `,
      [clientMetadataSha256, appVersionId, clientId],
    );

    return {
      dir,
      port,
      ca,
      providerUrl,
      adminPool,
      migrationsApplied: migrationFiles.length + 1,
      stop,
    };
  } catch (err) {
    await stop();
    throw err;
  }
}

/**
 * Starts a disposable PostgreSQL 17.x cluster for Moon,
 * applies Moon's real migrations 163, 167, 168, 170, 171, 176, 218, 240, and 313,
 * and configures `atum_id.configuration` for the exact pinned registration tuple.
 */
export async function startMoonPg17({ moonRepo, pg17, registration }) {
  const baseTmp = process.platform === "darwin" ? "/tmp" : tmpdir();
  const dir = mkdtempSync(join(baseTmp, "as-m-"));
  const data = join(dir, "data");
  const socket = join(dir, "socket");
  let adminPool = null;
  let servicePool = null;

  const pgBin = pg17.bin;
  const cleanEnv = { PATH: process.env.PATH ?? "", LANG: "C", LC_ALL: "C" };

  const cleanup = trackCluster(pgBin, dir, data, cleanEnv);
  const stop = async () => {
    try {
      await Promise.all([
        servicePool ? servicePool.end().catch(() => {}) : Promise.resolve(),
        adminPool ? adminPool.end().catch(() => {}) : Promise.resolve(),
      ]);
      servicePool = null;
      adminPool = null;
    } finally {
      cleanup();
    }
  };

  try {
    execSyncStrict(
      pgBin("initdb"),
      [
        "--no-sync",
        "-D",
        data,
        "--no-locale",
        "-E",
        "UTF8",
        "-A",
        "trust",
        "-U",
        "proof_admin",
      ],
      { env: cleanEnv },
    );
    mkdirSync(socket);
    try {
      execSyncStrict(
        pgBin("pg_ctl"),
        [
          "-D",
          data,
          "-l",
          join(dir, "postgres.log"),
          "-o",
          `-k ${socket} -p 5432 -h '' -c timezone=UTC -c max_connections=64`,
          "-w",
          "start",
        ],
        { env: cleanEnv },
      );
    } catch (startErr) {
      let pgLog = "";
      try {
        pgLog = readFileSync(join(dir, "postgres.log"), "utf8");
      } catch {
        // ignore
      }
      throw new Error(`Moon PG17 start failed: ${startErr.message}\n${pgLog}`);
    }

    const baseConfig = {
      host: socket,
      port: 5432,
      user: "proof_admin",
      password: "",
      database: "postgres",
      ssl: false,
    };

    adminPool = new pg.Pool({ ...baseConfig, max: 20 });
    servicePool = new pg.Pool({ ...baseConfig, options: "-c role=service_role", max: 28 });

    if ((await adminPool.query("show server_version_num")).rows[0].server_version_num.slice(0, 2) !== "17") {
      throw new Error("Moon PG17 required");
    }

    // Supabase Auth & Moon base schema (matching moon2-app/tests/unit/atum-id-migration-313-postgres.test.ts
    // plus channel_identities for migration-240-atum-bot-panel-launch.sql)
    await adminPool.query(`
      CREATE ROLE anon;
      CREATE ROLE authenticated;
      CREATE ROLE service_role BYPASSRLS;
      CREATE ROLE authenticator;
      ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
      ALTER DEFAULT PRIVILEGES GRANT ALL ON TABLES TO service_role;
      CREATE SCHEMA auth;
      CREATE SCHEMA vault;
      CREATE TABLE vault.decrypted_secrets(name text, decrypted_secret text);
      CREATE TABLE auth.users(
        id uuid PRIMARY KEY,
        email text,
        raw_app_meta_data jsonb,
        banned_until timestamptz,
        deleted_at timestamptz
      );
      CREATE TABLE auth.sessions(
        id uuid PRIMARY KEY,
        user_id uuid,
        user_agent text
      );
      CREATE TABLE auth.refresh_tokens(
        session_id uuid,
        parent text
      );
      CREATE FUNCTION auth.role() RETURNS text LANGUAGE sql AS $$SELECT 'authenticated'::text$$;
      CREATE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql AS $$SELECT current_setting('request.jwt.claims')::jsonb$$;
      CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql AS $$SELECT (auth.jwt()->>'sub')::uuid$$;
      CREATE FUNCTION update_updated_at() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN NEW.updated_at = now(); RETURN NEW; END$$;
      CREATE TABLE profiles(
        id uuid PRIMARY KEY,
        email text,
        phone text,
        onboarded boolean,
        language text,
        suspended_at timestamptz,
        is_blocked boolean
      );
      ALTER TABLE profiles ENABLE ROW LEVEL SECURITY;
      GRANT SELECT ON profiles TO authenticated;
      CREATE POLICY sample_read ON profiles FOR SELECT TO authenticated USING (true);
      CREATE TABLE channel_identities(
        id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
        user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
        provider text NOT NULL,
        bot_id text,
        external_user_id bigint,
        UNIQUE (provider, bot_id, external_user_id)
      );
      ALTER TABLE channel_identities ENABLE ROW LEVEL SECURITY;
      GRANT ALL ON channel_identities TO service_role;
    `);

    const moonMigrations = [
      "migration-163-atum-account-link",
      "migration-167-atum-lifecycle-authority",
      "migration-168-atum-lifecycle-v2-receiver",
      "migration-170-atum-app-launch",
      "migration-171-atum-shadow-identities",
      "migration-176-atum-session-authority",
      "migration-218-atum-relink-account",
      "migration-240-atum-bot-panel-launch",
      "migration-313-atum-id-login",
    ];

    for (const name of moonMigrations) {
      let body = readFileSync(join(moonRepo, "database", `${name}.sql`), "utf8");
      if (name === "migration-176-atum-session-authority") {
        // Same local PG http-extension replacement as Moon's official PG17 test suite.
        body = body.replace(
          /CREATE EXTENSION IF NOT EXISTS http[\s\S]*?REVOKE ALL ON FUNCTION/,
          () =>
            "CREATE FUNCTION public.atum_launch_authority_current(p_launch_id uuid) RETURNS boolean LANGUAGE sql AS $$SELECT true$$; REVOKE ALL ON FUNCTION",
        );
      }
      await adminPool.query(body);
    }

    await adminPool.query(
      `
      INSERT INTO atum_id.configuration(registration, enabled, observed_at)
      VALUES ($1::jsonb, true, now());
      `,
      [JSON.stringify(registration)],
    );

    return {
      dir,
      adminPool,
      servicePool,
      migrationsApplied: moonMigrations.length,
      stop,
    };
  } catch (err) {
    await stop();
    throw err;
  }
}
