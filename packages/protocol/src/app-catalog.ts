import {
  APP_PUBLIC_URL_PATTERN,
  APP_PUBLIC_URL_PATTERN_SOURCE,
  AppAboutSchema,
  AppPublicUrlSchema,
  isAppPublicUrl,
  type AppAbout,
} from "@atum-platform/app-protocol";
import { z } from "zod";
import { utf16Max } from "./utf16-string-bounds.ts";
import { AppRouteIdSchema } from "./app-launch.js";
import { AppSlugSchema, RemoteAppManifestSchema, RemoteAppNetworkOriginSchema, RemoteAppNetworkOriginsSchema } from "./app-manifest.js";
import { VerificationTierSchema } from "./official-accounts.js";
import { RosterStateSchema } from "./roster-state.js";

// The public `about` and canonical public-URL rules live in @atum-platform/app-protocol (wire slice 2).
export {
  APP_PUBLIC_URL_PATTERN,
  APP_PUBLIC_URL_PATTERN_SOURCE,
  AppAboutSchema,
  AppPublicUrlSchema,
  isAppPublicUrl,
  type AppAbout,
};

/** Presentation is platform-authored, never a grant or a provider's self-awarded badge. */
export const APP_CATALOG_PROFILE = "atum.app-catalog/1" as const;
export const APP_WORKSPACE_PROFILE = "atum.app-workspace/1" as const;
export const AppLocalizedCopySchema = z.record(
  z.string().regex(/^[a-z]{2,3}(?:-[A-Za-z0-9]{2,8})*$/u),
  z.string().trim().min(1).check(utf16Max(1000)),
).refine(value => Object.keys(value).length <= 16, "at most 16 locales");
export const AppAccentSchema = z.string().regex(/^#[0-9a-fA-F]{6}$/u);
export const AppAffiliationSchema = z.enum(["first_party", "partner"]);

/** Published platform pins; presence does not grant room membership or consent. */
export const AppBotSchema = z.object({
  v: z.literal(1),
  user_id: z.string().regex(/^@app-[a-z][a-z0-9_-]*:atumplatform\.com$/u),
  handle: z.string().regex(/^[a-z][a-z0-9_]*_bot$/u),
  display_name: z.string().trim().min(1).check(utf16Max(100)),
  avatar: RemoteAppManifestSchema.shape.app.shape.icon.unwrap(),
  device_generation: z.number().int().positive().max(2147483647),
  device: z.object({
    device_id: z.string().min(1).check(utf16Max(255)),
    ed25519: z.string().regex(/^[A-Za-z0-9+/]{43}$/u),
    curve25519: z.string().regex(/^[A-Za-z0-9+/]{43}$/u),
  }).nullable(),
  state: z.enum(["starting", "active", "paused", "unavailable"]),
  groups: z.boolean(),
  consent: z.enum(["accepted", "required"]),
  disclosure_version: z.number().int().positive(),
  open_route_id: AppRouteIdSchema,
  open_shared_memory: z.boolean(),
  purchase_route_id: AppRouteIdSchema,
  /** Absent older catalogs remain on the compatibility transport. */
  transport_mode: z.enum(["legacy_turn", "bot_api"]).default("legacy_turn"),
  /** Absent legacy values parse to linked-only v1 behavior. */
  guest_enabled: z.boolean().default(false),
  direct_profile: z.enum(["atum.turn-memory/1", "atum.turn-memory/2"]).default("atum.turn-memory/1"),
}).superRefine((bot, context) => {
  if (bot.state === "active" && bot.device === null)
    context.addIssue({ code: "custom", message: "active bot requires a published device" });
  if (bot.guest_enabled !== (bot.direct_profile === "atum.turn-memory/2"))
    context.addIssue({
      code: "custom",
      message: "guest-enabled bots must use the explicit turn-memory/2 authority profile",
      path: ["direct_profile"],
    });
});

export const AppDescriptorSchema = z.object({
  app: AppSlugSchema,
  app_id: z.string().uuid(),
  app_version_id: z.string().uuid(),
  name: AppLocalizedCopySchema,
  subtitle: AppLocalizedCopySchema.nullable(),
  description: AppLocalizedCopySchema.nullable(),
  icon: RemoteAppManifestSchema.shape.app.shape.icon,
  accent: AppAccentSchema.nullable(),
  // Future/unknown affiliation must not be interpreted as first-party.
  affiliation: z.string().min(1).check(utf16Max(64)).nullable(),
  // Kept for the manifest agreement check; it no longer draws a mark.
  verified: z.boolean(),
  // The platform's tier for the app (atum.apps.verification_tier; unverified is null):
  // official draws the filled mark, verified the hollow one, null none. Never registration bytes.
  verification: VerificationTierSchema.nullable().default(null),
  availability: z.enum(["available", "unavailable"]),
  roster_default: z.boolean(),
  roster_order: z.number().int().nonnegative().max(2147483647),
  /**
   * Optional, presentation-only. Absent is the legacy/available presentation.
   * `coming_soon` draws an inert row and never grants a bot, room, launch route,
   * consent or link operation; executable availability stays `availability`.
   */
  roster_state: RosterStateSchema.optional(),
  supported_modes: z.array(z.enum(["direct", "private_group", "shared_group"])).max(3),
  // Native Matrix uses the approved addressed-only room protocol, independently
  // of legacy ordinary/advisory/history modes. This is not a room/key grant.
  matrix_room_context: z.literal("addressed_only").nullable().default(null),
  bot: AppBotSchema.nullable().default(null),
  has_surface: z.boolean(),
  /**
   * The app's approved web origin (the manifest's `web_origin`), so a client can
   * recognise the app's own links at cold start, before any manifest read.
   * Catalog only; absent when the app has no web surface. Never launch authority.
   */
  web_origin: RemoteAppNetworkOriginSchema.shape.origin.optional(),
  /**
   * Optional operator-reviewed About fields (`presentation.about`), emitted in
   * the catalog handler only so un-negotiated manifests stay byte-identical.
   */
  developer_name: z.string().trim().min(1).check(utf16Max(120)).optional(),
  website_url: AppPublicUrlSchema.optional(),
  privacy_url: AppPublicUrlSchema.optional(),
  terms_url: AppPublicUrlSchema.optional(),
  support_url: AppPublicUrlSchema.optional(),
  has_history: z.boolean().default(false),
  intake_profile: RemoteAppManifestSchema.shape.intake_profile,
  link: RemoteAppManifestSchema.shape.link,
}).superRefine((app, context) => {
  if (new Set(app.supported_modes).size !== app.supported_modes.length)
    context.addIssue({ code: "custom", message: "modes must be unique" });
  if (app.link.mode === "none" && app.link.state !== "never_linked")
    context.addIssue({ code: "custom", message: "a non-linkable app cannot be linked" });
});

export const AppCatalogSchema = z.object({
  profile: z.literal(APP_CATALOG_PROFILE),
  apps: z.array(AppDescriptorSchema).max(100),
}).superRefine((catalog, context) => {
  if (new Set(catalog.apps.map(app => app.app_id)).size !== catalog.apps.length
    || new Set(catalog.apps.map(app => app.app)).size !== catalog.apps.length)
    context.addIssue({ code: "custom", message: "catalog identities must be unique" });
});

/** Native-only companion; frozen manifest v1 is reused without widening it. */
export const AppWorkspaceSchema = z.object({
  profile: z.literal(APP_WORKSPACE_PROFILE),
  descriptor: AppDescriptorSchema,
  manifest: RemoteAppManifestSchema,
  web_origin: RemoteAppNetworkOriginSchema.shape.origin,
  network_origins: RemoteAppNetworkOriginsSchema,
}).superRefine(({ descriptor, manifest }, context) => {
  if (descriptor.app !== manifest.app.slug || descriptor.app_id !== manifest.app.id
    || descriptor.app_version_id !== manifest.app.app_version_id
    || descriptor.verified !== manifest.app.verified || descriptor.availability !== manifest.app.availability
    || descriptor.link.mode !== manifest.link.mode || descriptor.link.state !== manifest.link.state
    || !descriptor.has_surface)
    context.addIssue({ code: "custom", message: "descriptor and manifest authority must agree" });
});

/** Strict native intent. Identity/origin/path/permission fields are never caller-selected. */
export const MatrixAppLaunchRequestSchema = z.object({
  app_version_id: z.string().uuid(),
  route_id: AppRouteIdSchema,
}).strict();

export type AppDescriptor = z.infer<typeof AppDescriptorSchema>;
export type AppBot = z.infer<typeof AppBotSchema>;
export type AppCatalog = z.infer<typeof AppCatalogSchema>;
export type AppWorkspace = z.infer<typeof AppWorkspaceSchema>;

export function appLocalizedCopy(copy: Record<string, string> | null, locale: string, fallback = ""): string {
  return copy && Object.hasOwn(copy, locale) ? copy[locale]! : copy && Object.hasOwn(copy, "en") ? copy.en! : fallback;
}
