import { createHash } from "node:crypto";
import type { SupabaseClient } from "@supabase/supabase-js";
import {
  AppRegistrationSchema,
  appRegistrationDigest,
  configuredAppRegistration,
  configuredStagedAppRegistration,
  resolveAppRegistration,
  type AppRegistration,
} from "../app-registration.ts";

const SHA256_RE = /^[0-9a-f]{64}$/u;

export interface ResolveLookPackRegistrationOptions {
  slug: string;
  apply?: boolean;
  staged?: boolean;
  manifestDigest?: string | undefined;
  client?: SupabaseClient | null;
  environment?: Record<string, string | undefined>;
  stagedRegistrations?: unknown;
}

/**
 * Resolve the registration used for look-pack validation (Guardrail G7).
 *
 * - Under `--apply`, resolves from the DB-pin-selected entry via `resolveAppRegistration`
 *   (accepting either the active or P3 staged entry pinned in `atum.apps.active_version_id`),
 *   and refuses unless ready (and matching `--staged` / `--manifest-digest` when supplied).
 * - Under dry-run, selects the active entry by default, `--staged` for the explicitly staged
 *   entry in `app-registrations.staged.json` (removed in B7), or `--manifest-digest <64-hex>`.
 * - `--manifest-digest` with a client reads the stored registry document by its digest
 *   (`atum.app_registry_document_get`, plan 2.6), so a database-only app needs no bundled
 *   entry. A digest the registry does not hold, or a run with no client, matches the active or
 *   staged bundled entry by exact digest, as before.
 */
export async function resolveLookPackRegistration({
  slug,
  apply = false,
  staged = false,
  manifestDigest = undefined,
  client = null,
  environment = process.env,
  stagedRegistrations = undefined,
}: ResolveLookPackRegistrationOptions): Promise<AppRegistration> {
  if (staged && manifestDigest) {
    throw new Error("cannot pass both --staged and --manifest-digest");
  }
  if (manifestDigest !== undefined && !SHA256_RE.test(manifestDigest)) {
    throw new Error("--manifest-digest must be a 64-character lowercase hex SHA-256");
  }
  if (manifestDigest && client && !apply) {
    const stored = await registryDocument(client, slug, manifestDigest);
    if (stored) return stored;
  }
  const activeEntry = configuredAppRegistration(slug, environment);
  if (!activeEntry && !(apply && !staged)) {
    throw new Error(`unknown bundled app: ${slug}`);
  }
  const stagedEntry = stagedRegistrations === undefined
    ? await configuredStagedAppRegistration(slug, environment)
    : await configuredStagedAppRegistration(slug, environment, stagedRegistrations);

  if (apply) {
    if (!client) {
      throw new Error("--apply requires the existing Shell Supabase configuration");
    }
    const resolved = await resolveAppRegistration(slug, client, environment);
    if (resolved.status !== "ready") {
      throw new Error(`app registration "${slug}" is not ready (${resolved.status})`);
    }
    const resolvedDigest = appRegistrationDigest(resolved.registration);
    if (staged) {
      if (!stagedEntry) {
        throw new Error(`no staged registration found for app "${slug}"`);
      }
      const stagedDigest = appRegistrationDigest(stagedEntry);
      if (resolvedDigest !== stagedDigest) {
        throw new Error(
          `pinned registration for "${slug}" hashes to ${resolvedDigest.slice(0, 12)}, expected staged ${stagedDigest.slice(0, 12)}`,
        );
      }
    }
    if (manifestDigest && resolvedDigest !== manifestDigest) {
      throw new Error(
        `pinned registration for "${slug}" hashes to ${resolvedDigest.slice(0, 12)}, expected ${manifestDigest.slice(0, 12)}`,
      );
    }
    return resolved.registration;
  }

  if (staged) {
    if (!stagedEntry) {
      throw new Error(`no staged registration found for app "${slug}"`);
    }
    return stagedEntry;
  }
  if (!activeEntry) throw new Error(`unknown bundled app: ${slug}`);
  if (manifestDigest) {
    if (appRegistrationDigest(activeEntry) === manifestDigest) return activeEntry;
    if (stagedEntry && appRegistrationDigest(stagedEntry) === manifestDigest) return stagedEntry;
    throw new Error(
      `no bundled active or staged registration for "${slug}" hashes to ${manifestDigest.slice(0, 12)}`,
    );
  }
  return activeEntry;
}

/**
 * The registry's stored document for a digest, verified like the resolver verifies it: the
 * text hashes to the digest, parses, re-digests to it and names the slug. `null` when the
 * registry holds no such document. A failed read or a document that does not verify throws.
 */
async function registryDocument(client: SupabaseClient, slug: string, manifestDigest: string): Promise<AppRegistration | null> {
  const { data, error } = await client.schema("atum").rpc("app_registry_document_get", { p_digest: manifestDigest });
  if (error) throw new Error(`registry document ${manifestDigest.slice(0, 12)} could not be read`);
  if (data === null || data === undefined) return null;
  const row = data as { manifest_digest?: unknown; document?: unknown };
  const text = typeof row.document === "string" ? row.document : null;
  let parsed: ReturnType<typeof AppRegistrationSchema.safeParse> | null = null;
  if (text !== null && row.manifest_digest === manifestDigest
    && createHash("sha256").update(text, "utf8").digest("hex") === manifestDigest) {
    try { parsed = AppRegistrationSchema.safeParse(JSON.parse(text)); } catch { parsed = null; }
  }
  if (!parsed?.success || appRegistrationDigest(parsed.data) !== manifestDigest || parsed.data.specialist.id !== slug) {
    throw new Error(`registry document ${manifestDigest.slice(0, 12)} does not verify for "${slug}"`);
  }
  return parsed.data;
}
