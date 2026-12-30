import { APP_LAUNCH_V2_PROFILE, AppPanelEmbedSchema } from "@atum-platform/app-protocol";
import { z } from "zod";
import { AppIntakeProfileSchema } from "./app-intake-direct.js";
import { AppStarterChipsSchema } from "./bot-api-chips.js";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";

import { APP_LAUNCH_PROFILE, AppRouteIdSchema } from "./app-launch.js";

/**
 * `atum.remote-app-manifest/1` — the server-authored, account-filtered
 * declaration the desktop consumes for one approved app version.
 *
 * Ownership: the platform authors and filters it; the app attests behaviour
 * through its approved version but never self-authorises into a member's
 * manifest. Availability, verification, link state, compatibility, and
 * capabilities are server truth. Route paths are data only: Electron main
 * resolves them under the approved origin, and the renderer passes back
 * nothing but `{ app, route_id }`.
 */
/** Opt-in presentation negotiation; opaque launch codes are redeemed by the app. */
export const APP_LAUNCH_NEGOTIATION_HEADER = "Atum-App-Launch-Profile" as const;
export const APP_LAUNCH_NEGOTIATION_VALUE = APP_LAUNCH_V2_PROFILE;
export function supportsAppLaunchV2(header: string | null | undefined): boolean {
  return header === APP_LAUNCH_NEGOTIATION_VALUE;
}

/**
 * Opt-in reviewed-route projection for iOS builds that enforce it. The Shell
 * applies it only when this exact value arrives from a caller whose trusted
 * transport (derived from the admitted MAS client id) is iOS; the header alone
 * never selects it, and every other caller keeps the legacy bytes.
 */
export const APP_ROUTE_REVIEW_NEGOTIATION_HEADER = "Atum-App-Route-Review" as const;
export const APP_ROUTE_REVIEW_NEGOTIATION_VALUE = "ios-non-commerce/1" as const;
export function supportsAppRouteReview(header: string | null | undefined): boolean {
  return header === APP_ROUTE_REVIEW_NEGOTIATION_VALUE;
}

export const REMOTE_APP_MANIFEST_PROFILE = "atum.remote-app-manifest/1" as const;

const uuidSchema = z.string().uuid();
/** Same grammar as the negotiated-capability name in index.ts; local to avoid an import cycle. */
const capabilityNameSchema = z.string()
  .check(utf16Min(3))
  .check(utf16Max(100))
  .regex(/^[a-z][a-z0-9]*(?:\.[a-z][a-z0-9]*)+$/u, "capabilities must be namespaced lowercase identifiers");
const localizedTextSchema = z.object({
  vi: z.string().min(1).check(utf16Max(120)),
  en: z.string().min(1).check(utf16Max(120)),
}).strict();
const httpsUrlSchema = z.string().trim().check(utf16Max(2_048)).url().refine((value) => {
  const url = new URL(value);
  return url.protocol === "https:" && url.username === "" && url.password === "" && url.hash === "";
}, "must be an HTTPS URL");
/**
 * Absolute app-local path: no scheme, no host, no query, no fragment, no dot
 * segments, and no percent-escapes at all. Escapes are refused rather than
 * decoded so `%2e%2e`, `%2f`, `%5c`, `%3f`, and `%23` can never smuggle a
 * traversal, separator, query, or fragment past the literal checks. A path
 * that needs a non-ASCII or reserved character is declared under a route id
 * the app resolves itself.
 */
const appLocalPathSchema = z.string().min(1).check(utf16Max(512))
  .regex(/^\/(?:[A-Za-z0-9._~!$&'()*+,;=:@-]+(?:\/[A-Za-z0-9._~!$&'()*+,;=:@-]+)*\/?)?$/u)
  .refine((value) => !value.split("/").some((segment) => segment === "." || segment === ".."), "dot segments are forbidden")
  .refine((value) => {
    const resolved = new URL(value, "https://sentinel.invalid");
    return resolved.origin === "https://sentinel.invalid" && resolved.pathname === value && resolved.search === "" && resolved.hash === "";
  }, "path must survive URL resolution unchanged");
const versionSchema = z.string().regex(/^\d+\.\d+\.\d+$/u);
const iconNameSchema = z.string().regex(/^[a-z][a-z0-9-]{0,63}$/u);

export const AppSlugSchema = z.string().regex(/^[a-z][a-z0-9_-]{0,63}$/u);

export const RemoteAppAvailabilitySchema = z.enum(["available", "unavailable", "incompatible"]);
export const RemoteAppLinkModeSchema = z.enum(["none", "external_account"]);
export const RemoteAppLinkStateSchema = z.enum(["never_linked", "linked", "unlinked"]);
export const RemoteAppRoutePlacementSchema = z.enum(["menu", "composer"]);
export const RemoteAppRouteSessionSchema = z.enum(["required", "none"]);
export const RemoteAppArtifactProfileSchema = z.enum(["atum.resource-ref/0", "atum.artifact/1"]);
export const RemoteAppProviderProfileSchema = z.enum([
  "atum.turn/1",
  "atum.turn-memory/1",
  "atum.turn-memory/2",
]);

export const RemoteAppRouteSchema = z.object({
  id: AppRouteIdSchema,
  label: localizedTextSchema,
  icon: iconNameSchema,
  path: appLocalPathSchema,
  placements: z.array(RemoteAppRoutePlacementSchema).min(1).max(2),
  session: RemoteAppRouteSessionSchema,
}).strict().superRefine((route, context) => {
  if (new Set(route.placements).size !== route.placements.length) {
    context.addIssue({ code: "custom", message: "placements must be unique", path: ["placements"] });
  }
});

export const RemoteAppLaunchDeclarationSchema = z.object({
  profile: z.enum([APP_LAUNCH_PROFILE, APP_LAUNCH_V2_PROFILE]),
  path: appLocalPathSchema,
}).strict();

/**
 * An exact origin an app view may reach, and what for.
 *
 * `connect` is data connectivity only: fetch/XHR and websockets. It never
 * authorizes a document, script, worker, stylesheet, image, media, frame,
 * beacon, or report — an origin trusted with data must not quietly become an
 * origin that can execute. The set of kinds is closed so a client that meets
 * an unknown kind refuses the manifest instead of guessing.
 *
 * Exact origins only. `new URL()` parses `https://*.example` into an origin
 * equal to its input, so a hostname pattern is rejected explicitly rather
 * than left to URL parsing.
 */
const networkOriginSchema = z.string().check(utf16Max(2_048)).refine((value) => {
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    return false;
  }
  if (url.protocol !== "https:" || url.origin !== value || url.username !== "" || url.password !== "") return false;
  if (!/^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*$/u.test(url.hostname)) return false;
  // The database enforces the same DNS limits, and a row it accepts that this
  // rejects would 503 the app's manifest for good.
  if (url.hostname.length > 253 || url.hostname.split(".").some((label) => label.length > 63)) return false;
  return /^[a-z]/u.test(url.hostname.split(".").at(-1) ?? "");
}, "must be an exact HTTPS origin");

export const RemoteAppNetworkKindSchema = z.literal("connect");

export const RemoteAppNetworkOriginSchema = z.object({
  origin: networkOriginSchema,
  kinds: z.array(RemoteAppNetworkKindSchema).min(1).max(1),
}).strict();

/**
 * The list as it travels beside the manifest, next to `web_origin`. It is not
 * part of the manifest: the manifest describes the app and names no origin,
 * while origins are resolved by the platform for main to enforce.
 */
export const RemoteAppNetworkOriginsSchema = z.array(RemoteAppNetworkOriginSchema)
  .max(8)
  .refine((entries) => new Set(entries.map((entry) => entry.origin)).size === entries.length,
    "network origins must be unique");

export const RemoteAppManifestSchema = z.object({
  profile: z.literal(REMOTE_APP_MANIFEST_PROFILE),
  manifest_version: versionSchema,
  app: z.object({
    id: uuidSchema,
    slug: AppSlugSchema,
    app_version_id: uuidSchema,
    name: localizedTextSchema,
    /** `null` when the app ships no bundled icon; the desktop falls back to an initial. */
    icon: z.object({
      url: httpsUrlSchema,
      sha256: z.string().regex(/^[0-9a-f]{64}$/u),
    }).strict().nullable(),
    verified: z.boolean(),
    availability: RemoteAppAvailabilitySchema,
  }).strict(),
  compatibility: z.object({
    desktop: z.object({
      minimum: versionSchema,
      maximum_exclusive: versionSchema.nullable(),
    }).strict(),
    provider_protocol_header: z.literal("0"),
    provider_profiles: z.array(RemoteAppProviderProfileSchema).max(2),
  }).strict(),
  link: z.object({
    mode: RemoteAppLinkModeSchema,
    state: RemoteAppLinkStateSchema,
  }).strict(),
  agent: z.object({
    mode: z.literal("remote_turn"),
    profile: z.string().regex(/^[a-z][a-z0-9_-]{0,63}$/u),
    context_profile: z.literal("app-thread/1"),
    capabilities: z.array(capabilityNameSchema).max(32),
  }).strict(),
  /** `null` means the app has not implemented `atum.app-launch/1`. */
  launch: RemoteAppLaunchDeclarationSchema.nullable(),
  embed: AppPanelEmbedSchema.nullable().optional(),
  intake_profile: AppIntakeProfileSchema.optional(),
  starter_chips: AppStarterChipsSchema.optional(),
  routes: z.array(RemoteAppRouteSchema).max(32),
  artifacts: z.object({
    profile: RemoteAppArtifactProfileSchema,
  }).strict(),
}).strict().superRefine((manifest, context) => {
  const ids = manifest.routes.map((route) => route.id);
  const idSet = new Set(ids);
  if (idSet.size !== ids.length) {
    context.addIssue({ code: "custom", message: "route ids must be unique", path: ["routes"] });
  }
  manifest.starter_chips?.forEach((chip, index) => {
    if (chip.action.kind === "route" && !idSet.has(chip.action.route_id)) {
      context.addIssue({
        code: "custom",
        message: "starter chip route_id must match a declared manifest route",
        path: ["starter_chips", index, "action", "route_id"],
      });
    }
  });
  if (new Set(manifest.agent.capabilities).size !== manifest.agent.capabilities.length) {
    context.addIssue({ code: "custom", message: "capabilities must be unique", path: ["agent", "capabilities"] });
  }
  if (manifest.launch === null) {
    manifest.routes.forEach((route, index) => {
      if (route.session === "required") {
        context.addIssue({
          code: "custom",
          message: "a session-required route needs a launch declaration",
          path: ["routes", index, "session"],
        });
      }
    });
  }
  if (manifest.link.mode === "none" && manifest.link.state !== "never_linked") {
    context.addIssue({ code: "custom", message: "an app without a link lane cannot be linked", path: ["link", "state"] });
  }
});

export type RemoteAppNetworkOrigin = z.infer<typeof RemoteAppNetworkOriginSchema>;
export type RemoteAppManifest = z.infer<typeof RemoteAppManifestSchema>;
export type RemoteAppRoute = z.infer<typeof RemoteAppRouteSchema>;
