import {
  LOOK_PACK_LIMITS,
  LOOK_PACK_NEGOTIATION_HEADER,
  LOOK_PACK_NEGOTIATION_VALUE,
  LOOK_PACK_PROFILE,
  LOOK_PACK_REFUSAL_REASONS,
  LOOK_PACK_SVG_ALLOWED_ATTRIBUTES,
  LOOK_PACK_SVG_ALLOWED_ELEMENTS,
  LookPackAssetVariantSchema,
  LookPackChatTokensSchema,
  LookPackDerivedGroundSchema,
  LookPackFontSchema,
  LookPackPublishedAssetRefSchema,
  LookPackPublishedGroundSchema,
  LookPackPublishedSchema,
  LookPackRadiusSchema,
  LookPackRefusalReasonSchema,
  LookPackSubmissionAssetRefSchema,
  LookPackSubmissionGroundSchema,
  LookPackSubmissionSchema,
  LookPanelAppearanceSchema,
  decodeLookPack,
  deriveLookGround,
  lookContrastRatio,
  lookPackCanonicalJson,
  lookPackDigest,
  lookPackDigestPreimage,
  lookRelativeLuminance,
  resolveLookPanelAppearance,
  sanitizeLookPackSvg,
  validateLookPackSubmission,
} from "@atum-platform/app-protocol";
import { z } from "zod";

// Public look-pack schemas, sanitizer, and validator live in @atum-platform/app-protocol (wire slice 2).
export {
  LOOK_PACK_LIMITS,
  LOOK_PACK_NEGOTIATION_HEADER,
  LOOK_PACK_NEGOTIATION_VALUE,
  LOOK_PACK_PROFILE,
  LOOK_PACK_REFUSAL_REASONS,
  LOOK_PACK_SVG_ALLOWED_ATTRIBUTES,
  LOOK_PACK_SVG_ALLOWED_ELEMENTS,
  LookPackAssetVariantSchema,
  LookPackChatTokensSchema,
  LookPackDerivedGroundSchema,
  LookPackFontSchema,
  LookPackPublishedAssetRefSchema,
  LookPackPublishedGroundSchema,
  LookPackPublishedSchema,
  LookPackRadiusSchema,
  LookPackRefusalReasonSchema,
  LookPackSubmissionAssetRefSchema,
  LookPackSubmissionGroundSchema,
  LookPackSubmissionSchema,
  LookPanelAppearanceSchema,
  decodeLookPack,
  deriveLookGround,
  lookContrastRatio,
  lookPackCanonicalJson,
  lookPackDigest,
  lookPackDigestPreimage,
  lookRelativeLuminance,
  resolveLookPanelAppearance,
  sanitizeLookPackSvg,
  validateLookPackSubmission,
};
export type {
  LookPackAssetInput,
  LookPackDerivedGround,
  LookPackProblem,
  LookPackPublished,
  LookPackPublishedGround,
  LookPackRefusalReason,
  LookPackSubmission,
  LookPackSvgSanitizeResult,
  LookPackValidationOptions,
  LookPackValidationResult,
} from "@atum-platform/app-protocol";

// Platform-internal gallery, Matrix room account-data, and catalog-v2 deprecation constants stay private.
export const LOOK_GALLERY_PROFILE = "atum.look-gallery/1" as const;
export const LOOK_ROOM_ACCOUNT_DATA_TYPE = "io.atum.chat.look" as const;
/** Catalog v2 compatibility only. Producers write null; clients never render this app-named literal. */
export const LOOK_PACK_DEPRECATED_CATALOG_V2_FIELDS = Object.freeze(["presentation.background_pattern"] as const);

const UUIDSchema = z.string().uuid();

export const LookPackGallerySchema = z.object({
  profile: z.literal(LOOK_GALLERY_PROFILE),
  items: z.array(LookPackPublishedSchema).max(24),
}).strict();

export const LookRoomAccountDataSchema = z.union([
  z.object({ v: z.literal(1), background: z.object({ kind: z.literal("default") }).strict() }).strict(),
  z.object({ v: z.literal(1), background: z.object({ kind: z.literal("pack"), pack_id: UUIDSchema }).strict() }).strict(),
  z.object({ v: z.literal(1), background: z.object({ kind: z.literal("none") }).strict() }).strict(),
]);

export type LookRoomAccountData = z.infer<typeof LookRoomAccountDataSchema>;

export function decodeLookRoomAccountData(value: unknown): LookRoomAccountData | { v: 1; background: { kind: "default" } } {
  const parsed = LookRoomAccountDataSchema.safeParse(value);
  return parsed.success ? parsed.data : { v: 1, background: { kind: "default" } };
}
