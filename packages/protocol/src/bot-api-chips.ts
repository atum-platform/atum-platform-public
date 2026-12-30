import { z } from "zod";
import { AppRouteIdSchema } from "./app-launch.js";
export {
  APP_GLYPH_ALIASES,
  APP_GLYPH_APP_REVIEW_EXCLUDED,
  APP_GLYPH_VOCABULARY_VERSION,
  appGlyphIssue,
  chipFillGlyph,
  resolveAppGlyph,
  type AppGlyph,
} from "@atum-platform/app-protocol";
import {
  BotApiReplyTargetSchema,
  BotApiRouteTargetSchema,
  BotApiStartParamSchema,
  richButtonUrlSchema,
  singleLine,
} from "./bot-api-rich.js";
import {
  BOT_API_CHIPS_SPEC_LEVEL,
  APP_CHIPS_NEGOTIATION_HEADER,
  APP_CHIPS_NEGOTIATION_VALUE,
  APP_BOT_CHAT_CHIPS_PROFILE,
  BOT_API_CHIPS_MAX_COUNT,
  BOT_API_CHIPS_MAX_LABEL_UTF16,
  BOT_API_CHIPS_MAX_BYTES,
  BOT_API_CHIPS_DEFAULT_TTL_MS,
  BOT_API_CHIPS_MAX_TTL_MS,
  supportsAppChatChips,
  BotApiPrivateChatIdSchema,
  BotApiChipIdSchema,
  BotApiChipInstanceIdSchema,
  BotApiChipToneSchema,
  BotApiChipIconSchema,
  BotApiChipLangSchema,
  BotApiChipRefreshReasonSchema,
  BotApiAllowedUpdateKindSchema,
  BotApiFeatureNameSchema,
  BotApiAllowedUpdatesSchema,
  BotApiSetChatChipReplyInputSchema,
  BotApiSetChatChipRouteInputSchema,
  BotApiSetChatChipUrlInputSchema,
  BotApiSetChatChipInputSchema,
  BotApiSetChatChipsRequestSchema,
  BotApiSetChatChipsResultSchema,
  BotApiCapabilitiesResultSchema,
  AppStarterChipActionSchema,
  AppStarterChipSchema,
  AppStarterChipsSchema,
} from "@atum-platform/app-protocol";
// The app-facing 1.3 chips shapes and static starter chips live in the public app protocol.
export {
  BOT_API_CHIPS_SPEC_LEVEL,
  APP_CHIPS_NEGOTIATION_HEADER,
  APP_CHIPS_NEGOTIATION_VALUE,
  APP_BOT_CHAT_CHIPS_PROFILE,
  BOT_API_CHIPS_MAX_COUNT,
  BOT_API_CHIPS_MAX_LABEL_UTF16,
  BOT_API_CHIPS_MAX_BYTES,
  BOT_API_CHIPS_DEFAULT_TTL_MS,
  BOT_API_CHIPS_MAX_TTL_MS,
  supportsAppChatChips,
  BotApiPrivateChatIdSchema,
  BotApiChipIdSchema,
  BotApiChipInstanceIdSchema,
  BotApiChipToneSchema,
  BotApiChipIconSchema,
  BotApiChipLangSchema,
  BotApiChipRefreshReasonSchema,
  BotApiAllowedUpdateKindSchema,
  BotApiFeatureNameSchema,
  BotApiAllowedUpdatesSchema,
  BotApiSetChatChipReplyInputSchema,
  BotApiSetChatChipRouteInputSchema,
  BotApiSetChatChipUrlInputSchema,
  BotApiSetChatChipInputSchema,
  BotApiSetChatChipsRequestSchema,
  BotApiSetChatChipsResultSchema,
  BotApiCapabilitiesResultSchema,
  AppStarterChipActionSchema,
  AppStarterChipSchema,
  AppStarterChipsSchema,
};
export type {
  BotApiAllowedUpdateKind,
  BotApiChipTone,
  BotApiChipIcon,
  BotApiSetChatChipInput,
  BotApiSetChatChipsRequest,
  BotApiSetChatChipsResult,
  BotApiCapabilitiesResult,
  AppStarterChip,
} from "@atum-platform/app-protocol";

const positiveSafeInt = z.number().int().positive().max(Number.MAX_SAFE_INTEGER);
const nonNegativeSafeInt = z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER);

// --- Stored & Native Client Read/Dismiss Schemas ----------------------------

const nativeChipBase = {
  instance_id: BotApiChipInstanceIdSchema,
  id: BotApiChipIdSchema,
  label: singleLine(BOT_API_CHIPS_MAX_LABEL_UTF16),
  tone: BotApiChipToneSchema,
  icon: BotApiChipIconSchema.optional(),
  expires_at: positiveSafeInt,
  dismissible: z.boolean(),
};

export const BotApiNativeReplyChipSchema = z.strictObject({
  ...nativeChipBase,
  kind: z.literal("reply"),
  text: singleLine(256),
});

export const BotApiNativeRouteChipSchema = z.strictObject({
  ...nativeChipBase,
  kind: z.literal("route"),
  route_id: AppRouteIdSchema,
  start_param: BotApiStartParamSchema.optional(),
  url: richButtonUrlSchema.optional(),
});

export const BotApiNativeUrlChipSchema = z.strictObject({
  ...nativeChipBase,
  kind: z.literal("url"),
  url: richButtonUrlSchema,
});

export const BotApiNativeChatChipSchema = z.discriminatedUnion("kind", [
  BotApiNativeReplyChipSchema,
  BotApiNativeRouteChipSchema,
  BotApiNativeUrlChipSchema,
]);

export const AppBotChatChipsResponseSchema = z
  .strictObject({
    profile: z.literal(APP_BOT_CHAT_CHIPS_PROFILE),
    revision: nonNegativeSafeInt,
    cleared: z.boolean(),
    chips: z.array(BotApiNativeChatChipSchema).max(BOT_API_CHIPS_MAX_COUNT),
  })
  .superRefine((value, ctx) => {
    const seenIds = new Set<string>();
    const seenInstances = new Set<string>();
    value.chips.forEach((chip, index) => {
      if (seenIds.has(chip.id)) {
        ctx.addIssue({ code: "custom", path: ["chips", index, "id"], message: "duplicate chip id" });
      }
      if (seenInstances.has(chip.instance_id)) {
        ctx.addIssue({ code: "custom", path: ["chips", index, "instance_id"], message: "duplicate instance_id" });
      }
      seenIds.add(chip.id);
      seenInstances.add(chip.instance_id);
    });
  });

/**
 * What the Shell stores and reads back: the native chip plus the input-only
 * `lang`. Never a client payload; `filterEffectiveChatChips` strips `lang`, and
 * the client GET is re-validated with the closed `AppBotChatChipsResponseSchema`.
 */
const storedLang = { lang: BotApiChipLangSchema.optional() };
export const BotApiStoredChatChipSchema = z.discriminatedUnion("kind", [
  z.strictObject({ ...BotApiNativeReplyChipSchema.shape, ...storedLang }),
  z.strictObject({ ...BotApiNativeRouteChipSchema.shape, ...storedLang }),
  z.strictObject({ ...BotApiNativeUrlChipSchema.shape, ...storedLang }),
]);

export const AppBotChatChipsStoredReadSchema = z.strictObject({
  profile: z.literal(APP_BOT_CHAT_CHIPS_PROFILE),
  revision: nonNegativeSafeInt,
  cleared: z.boolean(),
  chips: z.array(BotApiStoredChatChipSchema).max(BOT_API_CHIPS_MAX_COUNT),
});

export const AppBotChatChipsDismissRequestSchema = z.strictObject({
  room_id: z.string().min(1).max(255).refine((value) => value.startsWith("!") && !/[\u0000-\u001f\u007f]/u.test(value), "invalid Matrix room_id"),
  instance_id: BotApiChipInstanceIdSchema,
  expected_revision: positiveSafeInt,
});

export const AppBotChatChipsDismissResponseSchema = z.strictObject({
  profile: z.literal(APP_BOT_CHAT_CHIPS_PROFILE),
  revision: nonNegativeSafeInt,
  dismissed: z.boolean(),
  duplicate: z.boolean().optional(),
});

// --- Pure Client / Server Filter Helper -------------------------------------

export type ChatChipsPlatform = "desktop" | "ios";
export type ReviewedLabelSet = Readonly<{ vi: string; en: string }>;

/**
 * The reviewed labels for a chip that declares `lang`, in preference order:
 * the label in `lang`, else the label in the request `locale`, else the other
 * reviewed label. Never app text.
 */
export function reviewedChipLabelOrder(
  labels: ReviewedLabelSet,
  lang: string,
  locale: "vi" | "en",
): string[] {
  const first = lang === "vi" || lang === "en" ? lang : locale;
  const second = first === locale ? (first === "vi" ? "en" : "vi") : locale;
  return [labels[first], labels[second]];
}

/** The first non-empty label in `reviewedChipLabelOrder` order. */
export function pickReviewedChipLabel(
  labels: ReviewedLabelSet,
  lang: string,
  locale: "vi" | "en",
): string {
  return reviewedChipLabelOrder(labels, lang, locale).find(Boolean) ?? "";
}

/**
 * The first candidate that is a valid native chip `label` (single line, at
 * most `BOT_API_CHIPS_MAX_LABEL_UTF16` UTF-16 units). Reviewed route labels may
 * be longer than a chip label (registration allows 120), so each is checked per chip.
 */
function firstValidChipLabel(candidates: ReadonlyArray<string | undefined>): string | undefined {
  return candidates.find((value): value is string =>
    value !== undefined && nativeChipBase.label.safeParse(value).success);
}

/**
 * Pure expiry + platform-boundary filter shared across Shell and clients.
 * On iOS:
 * - Drops all `url`-only chips.
 * - Fails closed on `route` chips unless `allowedRouteIds` AND
 *   `reviewedRouteLabels` explicitly authorize `route_id`; replaces the chip's
 *   label with the operator-reviewed localized label and omits any raw fallback
 *   `url`.
 * - The replacement label is the operator-reviewed label for that chip `id`
 *   (`reviewedChipLabels`) when one exists, else the reviewed route label. A
 *   chip label never authorizes a route: both checks above still apply first.
 * - Preserves unexpired draft-fill `reply` chips.
 *
 * `atum.bot-api/1.5` `lang` (input only, every platform): a `route` chip that
 * declares `lang` and has a reviewed label set (`reviewedChipLabelSets` for its
 * `id`, then `reviewedRouteLabelSets` for its `route_id`) shows a reviewed
 * label in `reviewedChipLabelOrder(set, lang, locale)` order, never app text.
 * Without `lang` the behaviour above is unchanged. `reply` and `url` chips keep
 * app text. `lang` is always stripped: the output keeps the closed
 * `atum.chat-chips/1` keys.
 *
 * Every reviewed label is checked per chip against the native chip `label`
 * rule. An invalid one (for example a 41+ unit route label) is skipped for the
 * next reviewed candidate; a route chip with no valid reviewed label is dropped
 * alone, so one chip never invalidates the strip.
 */
export function filterEffectiveChatChips(
  chips: readonly BotApiStoredChatChip[],
  options: {
    nowMs: number;
    platform: ChatChipsPlatform;
    allowedRouteIds?: ReadonlySet<string>;
    reviewedRouteLabels?: ReadonlyMap<string, string>;
    /** Operator-reviewed localized label per chip id; iOS `route` chips only. */
    chipLabelInstanceRoutes?: ReadonlyMap<string, string> | undefined;
    reviewedChipLabels?: ReadonlyMap<string, string>;
    /** Both reviewed labels per route id, for chips that declare `lang`. */
    reviewedRouteLabelSets?: ReadonlyMap<string, ReviewedLabelSet> | undefined;
    /** Both reviewed labels per chip id, for `route` chips that declare `lang`. */
    reviewedChipLabelSets?: ReadonlyMap<string, ReviewedLabelSet> | undefined;
    /** The request locale, the preferred fallback when `lang` has no reviewed label. */
    locale?: "vi" | "en" | undefined;
  },
): BotApiNativeChatChip[] {
  const out: BotApiNativeChatChip[] = [];
  const ios = options.platform === "ios";
  const locale = options.locale ?? "vi";
  for (const stored of chips) {
    if (out.length >= BOT_API_CHIPS_MAX_COUNT) break;
    const { lang, ...chip } = stored;
    if (chip.expires_at <= options.nowMs) continue;
    if (chip.kind !== "route") {
      if (!(ios && chip.kind === "url")) out.push(chip);
      continue;
    }
    if (ios && (!options.allowedRouteIds?.has(chip.route_id) || !options.reviewedRouteLabels?.get(chip.route_id))) {
      continue;
    }
    // Only label lookup can use the declared base. Keep both dismissal identifiers intact.
    const base = /^(.+)_([0-9a-f]{16})$/u.exec(chip.id)?.[1];
    const labelId = base && options.chipLabelInstanceRoutes?.get(base) === chip.route_id
      ? base : chip.id;
    const langSets = lang === undefined ? [] : [
      options.reviewedChipLabelSets?.get(chip.id) ?? options.reviewedChipLabelSets?.get(labelId),
      options.reviewedRouteLabelSets?.get(chip.route_id),
    ].filter((set): set is ReviewedLabelSet => set !== undefined);
    const label = lang !== undefined && langSets.length > 0
      ? firstValidChipLabel(langSets.flatMap(set => reviewedChipLabelOrder(set, lang, locale)))
      : ios
        ? firstValidChipLabel([options.reviewedChipLabels?.get(chip.id) ?? options.reviewedChipLabels?.get(labelId), options.reviewedRouteLabels?.get(chip.route_id)])
        : chip.label;
    if (label === undefined) continue;
    if (ios) {
      const { url: _omittedUrl, ...iosRouteChip } = chip;
      out.push({ ...iosRouteChip, label });
    } else {
      out.push({ ...chip, label });
    }
  }
  return out;
}

export type BotApiNativeChatChip = z.infer<typeof BotApiNativeChatChipSchema>;
export type BotApiStoredChatChip = z.infer<typeof BotApiStoredChatChipSchema>;
export type AppBotChatChipsStoredRead = z.infer<typeof AppBotChatChipsStoredReadSchema>;
export type AppBotChatChipsResponse = z.infer<typeof AppBotChatChipsResponseSchema>;
export type AppBotChatChipsDismissRequest = z.infer<typeof AppBotChatChipsDismissRequestSchema>;
export type AppBotChatChipsDismissResponse = z.infer<typeof AppBotChatChipsDismissResponseSchema>;
