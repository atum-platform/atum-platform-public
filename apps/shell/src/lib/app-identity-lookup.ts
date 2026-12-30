import type { AppIdentity, AppLookup } from "./app-registry";

/**
 * What an injected "slug to app id" dependency may answer (plan 2.6, slice B4).
 *
 * Production wiring passes the typed identity lookup (`appIdentityBySlug`), whose three
 * states keep an outage apart from "no such app". The bare `string | null` form is the
 * older synchronous shape, kept so a test double can still answer directly; it has no way
 * to say "unavailable", so it is never what the Shell itself wires.
 */
export type AppIdLookupResult = AppLookup<AppIdentity> | AppLookup<string> | string | null;
export type AppIdLookup = (slug: string) => AppIdLookupResult | Promise<AppIdLookupResult>;

/** One answer: the app id, `missing`, or `unavailable`. Never throws for a rejected lookup: that is `unavailable`. */
export async function settleAppIdLookup(
  lookup: AppIdLookup, slug: string,
): Promise<{ status: "found"; appId: string } | { status: "missing" } | { status: "unavailable" }> {
  let value: AppIdLookupResult;
  try {
    value = await lookup(slug);
  } catch {
    return { status: "unavailable" };
  }
  if (value === null) return { status: "missing" };
  if (typeof value === "string") return value ? { status: "found", appId: value } : { status: "missing" };
  if (value.status !== "found") return { status: value.status };
  const appId = typeof value.value === "string" ? value.value : value.value.appId;
  return appId ? { status: "found", appId } : { status: "missing" };
}
