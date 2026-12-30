#!/usr/bin/env node
import { existsSync, lstatSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve, sep } from "node:path";
import { createRequire } from "node:module";
import { randomUUID } from "node:crypto";
import { fileURLToPath } from "node:url";
import pg from "pg";

import { canonicalAppIcon } from "../apps/shell/src/lib/look-packs/pipeline.ts";
import { resolveLookPackRegistration } from "../apps/shell/src/lib/look-packs/registration.ts";
import { importLookPack } from "../apps/shell/src/lib/look-packs/repository.ts";

export { resolveLookPackRegistration };

function fail(message) { process.stderr.write(`${message}\n`); process.exit(2); }

const SLUG = /^[a-z][a-z0-9_-]{0,63}$/u;
const USAGE = [
  "usage: look-pack import --app <slug> --pack <file> [--apply] [--staged | --manifest-digest <64-hex>] [--db-url <postgres-url>]",
  "       look-pack icon --app <slug> --file <path> [--out <dir>]",
].join("\n");

/**
 * Read-only PostgreSQL authority adapter for dry-run `--manifest-digest` lookup.
 * `atum.app_registry_document_get` is granted only to `atum_app_registry_authority`
 * (migration 0651); this adapter runs strictly inside `BEGIN READ ONLY` and can
 * never mutate the database.
 */
function createAuthorityDocumentClient(connectionString) {
  let pgClient = null;
  const client = {
    schema(schemaName) {
      if (schemaName !== "atum") {
        throw new Error(`unsupported schema for authority document client: ${schemaName}`);
      }
      return {
        async rpc(fn, params) {
          if (fn !== "app_registry_document_get") {
            return { data: null, error: { message: `authority document client only supports app_registry_document_get, got ${fn}` } };
          }
          try {
            if (!pgClient) {
              pgClient = new pg.Client({ connectionString });
              await pgClient.connect();
            }
            await pgClient.query("begin read only");
            try {
              await pgClient.query("set local role atum_app_registry_authority");
              const { rows } = await pgClient.query("select atum.app_registry_document_get($1) as result", [params?.p_digest ?? null]);
              return { data: rows[0]?.result ?? null, error: null };
            } finally {
              await pgClient.query("rollback");
            }
          } catch {
            return { data: null, error: { message: "registry document read failed" } };
          }
        },
      };
    },
  };
  return {
    client,
    async close() {
      if (pgClient) {
        const target = pgClient;
        pgClient = null;
        await target.end().catch(() => {});
      }
    },
  };
}

/**
 * Stage one app icon: render the canonical PNG, write it to a private local
 * directory and print its digest. It publishes nothing. It opens no database
 * or storage client and takes no `--apply`: the bytes reach the public look
 * store only through `app-promote`'s reviewed publication step.
 */
async function stageIcon(args, value) {
  const slug = value("--app");
  const file = value("--file");
  if (!slug || !SLUG.test(slug) || !file) fail("--app and --file are required");
  if (args.includes("--apply")) fail("look-pack icon publishes nothing; publication is an app-promote step");
  let source;
  try { source = readFileSync(resolve(file)); } catch { fail(`cannot read ${file}`); }
  const result = await canonicalAppIcon(source);
  if (!result.success) { process.stdout.write(`${JSON.stringify(result, null, 2)}\n`); process.exit(1); }
  const { icon } = result;
  const directory = resolve(value("--out") ?? join(homedir(), ".atum", "app-staging", slug, "icon"));
  // Anything under the Shell's public directory is served as a bundled asset: staging there would publish.
  // Native realpath resolves case aliases on macOS. Check the existing parent before mkdir, too.
  const publicDirectory = realpathSync.native(fileURLToPath(new URL("../apps/shell/public", import.meta.url)));
  const servedPublicly = (path) => path === publicDirectory || path.startsWith(`${publicDirectory}${sep}`);
  let parent = directory;
  while (!existsSync(parent) && dirname(parent) !== parent) parent = dirname(parent);
  if (servedPublicly(directory) || servedPublicly(realpathSync.native(parent))) fail("--out must not be inside the Shell public directory");
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  const realDirectory = realpathSync.native(directory);
  if (servedPublicly(realDirectory)) fail("--out must not be inside the Shell public directory");
  const staged = join(realDirectory, `${icon.sha256}.png`);
  const existing = lstatSync(staged, { throwIfNoEntry: false });
  if (existing && (!existing.isFile() || existing.nlink !== 1)) fail("refusing linked or non-file icon destination");
  // Never truncate or chmod an existing inode: a link can redirect either operation outside staging.
  const temporary = join(realDirectory, `.${randomUUID()}.tmp`);
  writeFileSync(temporary, icon.bytes, { flag: "wx", mode: 0o600 });
  try { renameSync(temporary, staged); } finally { rmSync(temporary, { force: true }); }
  process.stdout.write(`${JSON.stringify({ state: "staged", published: false, app: slug, icon: {
    sha256: icon.sha256, mime: icon.mime, bytes: icon.bytes.byteLength, width: icon.width, height: icon.height,
    quantized: icon.quantized, avatar_src: `/api/matrix/v1/look-assets/${icon.sha256}`, file: staged } }, null, 2)}\n`);
}

async function main() {
  const args = process.argv.slice(2);
  const value = (flag) => { const index = args.indexOf(flag); return index >= 0 ? args[index + 1] : undefined; };
  if (args[0] === "icon") return stageIcon(args, value);
  if (args[0] !== "import") fail(USAGE);
  const slug = value("--app");
  const packFile = value("--pack");
  const manifestDigest = value("--manifest-digest");
  const dbUrl = value("--db-url") ?? process.env.DATABASE_URL;
  const apply = args.includes("--apply");
  if (apply && args.includes("--dry-run")) fail("cannot pass both --apply and --dry-run");
  const staged = args.includes("--staged");
  if (!slug || !SLUG.test(slug) || !packFile) fail("--app and --pack are required");

  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const key = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (apply && (!url || !key)) fail("--apply requires the existing Shell Supabase configuration");

  let client = null;
  if (url && key) {
    const requireFromShell = createRequire(new URL("../apps/shell/package.json", import.meta.url));
    const { createClient } = requireFromShell("@supabase/supabase-js");
    client = createClient(url, key, { auth: { autoRefreshToken: false, persistSession: false } });
  }

  const authorityAdapter = !apply && manifestDigest && dbUrl ? createAuthorityDocumentClient(dbUrl) : null;
  let registration;
  try {
    registration = await resolveLookPackRegistration({
      slug,
      apply,
      staged,
      manifestDigest,
      // service_role can read pack status but has no document_get grant.
      client: apply ? client : authorityAdapter?.client ?? null,
    });
  } catch (error) {
    process.stderr.write(`${error instanceof Error ? error.message : "registration lookup failed"}\n`);
    process.exitCode = 2;
    return;
  } finally {
    await authorityAdapter?.close();
  }

  const absolutePack = resolve(packFile);
  const submission = JSON.parse(readFileSync(absolutePack, "utf8"));
  const packDirectory = dirname(absolutePack);
  const assets = {};
  for (const layer of [
    ...(submission.chat?.background?.light?.layers ?? []),
    ...(submission.chat?.background?.dark?.layers ?? []),
    ...(submission.start_card?.band?.layers ?? []),
    ...(submission.panel?.background?.light?.layers ?? []),
    ...(submission.panel?.background?.dark?.layers ?? []),
    ...(submission.panel?.chrome?.light?.layers ?? []),
    ...(submission.panel?.chrome?.dark?.layers ?? []),
  ]) {
    if (!layer.asset?.file || typeof layer.asset.file !== "string") fail("operator import accepts file assets; URL assets belong to Bot API v1.2");
    const besidePack = resolve(packDirectory, layer.asset.file);
    const fixtureAsset = resolve(packDirectory, "../assets", layer.asset.file);
    const assetPath = existsSync(besidePack) ? besidePack : fixtureAsset;
    assets[layer.asset.file] ??= { bytes: readFileSync(assetPath) };
  }

  const publisher = { kind: "app", app_id: registration.appId };
  // On dry run (`apply: false`), `importLookPack` reads `atum.look_pack_status` when
  // `client` is configured (falling back to randomUUID() / version 1 when absent or
  // not yet seeded) and returns before any storage upload or DB write.
  const result = await importLookPack(client, {
    key: slug,
    actor: "operator-cli",
    registration,
    publisher,
    submission,
    assets,
    apply,
  });
  if (!result.success) { process.stdout.write(`${JSON.stringify(result, null, 2)}\n`); process.exit(1); }
  process.stdout.write(`${JSON.stringify({ state: apply ? result.applied : "dry_run", pack: result.published,
    blobs: result.blobs.map(blob => ({ sha256: blob.sha256, mime: blob.mime, bytes: blob.bytes.byteLength })) }, null, 2)}\n`);
}

const invokedPath = process.argv[1] ? resolve(process.argv[1]) : "";
const selfPath = fileURLToPath(import.meta.url);
if (invokedPath === selfPath) {
  await main();
}
