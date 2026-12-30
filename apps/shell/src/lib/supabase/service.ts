import "server-only";

import { createClient, type SupabaseClient } from "@supabase/supabase-js";
import { assertSupabaseProjectAlignment, getSupabaseConfig } from "./config";
import { secretKeyCompatibleFetch } from "./secret-key-fetch";

let cachedServiceClient: { key: string; baseFetch: typeof fetch; client: SupabaseClient } | undefined;

export function createServiceRoleClient() {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const anonKey = process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY;
  const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!url || !anonKey) {
    cachedServiceClient = undefined;
    return null;
  }

  // Config-keyed process singleton (matching sharedMasAuthority): avoids per-RPC
  // SupabaseClient + 2x JWT decode allocations across 345 call sites while
  // invalidating immediately on env/key rotation or test overrides.
  const key = `${url}\0${anonKey}\0${serviceRoleKey ?? ""}\0${process.env.NEXT_PUBLIC_ATUM_DEPLOYMENT_ENV ?? ""}\0${process.env.ATUM_ENVIRONMENT ?? ""}\0${process.env.VERCEL_ENV ?? ""}\0${process.env.NEXT_PUBLIC_ATUM_VERCEL_PROJECT_ID ?? ""}\0${process.env.VERCEL_PROJECT_ID ?? ""}`;
  const baseFetch = globalThis.fetch;
  if (serviceRoleKey && cachedServiceClient?.key === key && cachedServiceClient.baseFetch === baseFetch) {
    return cachedServiceClient.client;
  }

  cachedServiceClient = undefined;
  const config = getSupabaseConfig();
  if (!config || !serviceRoleKey) return null;

  assertSupabaseProjectAlignment(config.url, serviceRoleKey);
  const client = createClient(config.url, serviceRoleKey, {
    // The SDK disables mutable auth sessions in accessToken mode. A shared
    // service client must never acquire a request's user bearer.
    accessToken: async () => serviceRoleKey,
    global: {
      fetch: secretKeyCompatibleFetch(serviceRoleKey, baseFetch),
    },
  });
  cachedServiceClient = { key, baseFetch, client };
  return client;
}
