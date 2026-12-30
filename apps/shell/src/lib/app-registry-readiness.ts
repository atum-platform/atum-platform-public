import "server-only";

import { isAdminUser } from "./admin";
import { appRegistryReadiness } from "./app-registry";
import { NO_STORE_CONTENT_JSON_HEADERS as noStore } from "./http-guards";

export interface RegistryReadinessDependencies {
  auth: { auth: { getUser(): Promise<{ data: { user: { id: string } | null } }> } } | null;
  adminIds?: string;
  environment?: Record<string, string | undefined>;
}

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: noStore });

/**
 * `GET /api/admin/apps/registry/readiness` (plug-and-play plan 2.5): what this
 * deployment's app-registry verifier is configured with. The body is
 * `appRegistryReadiness`: the mode, the trust configuration's environment, project,
 * generation and key ids, the legacy allowlist's `not_after`, the build commit and the
 * statement profile it verifies. `app-promote` reads it before promoting a version that
 * has no bundled entry.
 *
 * Admin only, with the guard the other `/api/admin/**` reads use: anyone else gets the
 * same 404 an unknown path gets. Keys are named by id only. No public key, no
 * configuration text and no environment value is returned.
 *
 * `200` when the configuration is usable. `503` with the same body and `ready: false`
 * for an invalid mode, or an absent or invalid trust configuration in `shadow` or `enforce`.
 */
export async function registryReadiness(dependencies: RegistryReadinessDependencies): Promise<Response> {
  if (!dependencies.auth) return json({ error: "temporarily_unavailable" }, 503);
  const { data: { user } } = await dependencies.auth.auth.getUser();
  if (!user || !isAdminUser(user.id, dependencies.adminIds)) return json({ error: "not_found" }, 404);
  const readiness = appRegistryReadiness(dependencies.environment ?? process.env);
  return json(readiness, readiness.ready ? 200 : 503);
}
