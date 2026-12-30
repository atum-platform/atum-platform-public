import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";

/** Contract-only helpers for Moon/Andy account linking inside Atum. */
export const APP_LINK_HTTPS_CALLBACK_ORIGIN = "https://api.atumplatform.com" as const;
export const APP_LINK_CALLBACK_PATH_PREFIX = "/atum/app-link/" as const;

const OPAQUE_43 = /^[A-Za-z0-9_-]{43}$/u;
const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/iu;
const LOOPBACK_REDIRECT = /^http:\/\/127\.0\.0\.1:([1-9][0-9]{3,4})\/atum\/app-link\/([A-Za-z0-9_-]{43})$/u;
const HTTPS_REDIRECT = /^https:\/\/api\.atumplatform\.com\/atum\/app-link\/([A-Za-z0-9_-]{43})$/u;

/**
 * The desktop loopback grammar from `atum.claims/2`, plus the iOS associated-
 * domain grammar from `atum.claims/2.1`. A connect redirect is a base URL: it
 * has no query, fragment, credentials, alternate host spelling, or default
 * port. The random path is 32 bytes encoded as unpadded base64url.
 */
export function isAppLinkRedirectUri(value: unknown): value is string {
  if (typeof value !== "string") return false;
  const loopback = LOOPBACK_REDIRECT.exec(value);
  if (loopback) {
    const port = Number(loopback[1]);
    if (port < 1_024 || port > 65_535) return false;
  } else if (!HTTPS_REDIRECT.test(value)) {
    return false;
  }
  try {
    return new URL(value).href === value;
  } catch {
    return false;
  }
}

/**
 * A completed return adds exactly one code and one initiation id. The desktop
 * parser historically accepts either query-key order and case-insensitive UUID
 * hex; that behavior stays valid. The new HTTPS form is emitted in canonical
 * `code`, then `initiation_id`, order with a lowercase UUID.
 */
export function isAppLinkReturnUrl(value: unknown): value is string {
  if (typeof value !== "string") return false;
  const separator = value.indexOf("?");
  if (separator <= 0 || value.indexOf("?", separator + 1) !== -1) return false;
  const redirect = value.slice(0, separator);
  if (!isAppLinkRedirectUri(redirect)) return false;
  try {
    const url = new URL(value);
    if (url.hash || url.username || url.password) return false;
    const keys = [...url.searchParams.keys()];
    if (keys.length !== 2 || new Set(keys).size !== 2
      || !keys.includes("code") || !keys.includes("initiation_id")) return false;
    const code = url.searchParams.get("code");
    const initiationId = url.searchParams.get("initiation_id");
    if (!code || !OPAQUE_43.test(code) || !initiationId || !UUID.test(initiationId)) return false;

    if (redirect.startsWith(`${APP_LINK_HTTPS_CALLBACK_ORIGIN}/`)) {
      return url.search === `?code=${code}&initiation_id=${initiationId}`
        && initiationId === initiationId.toLowerCase()
        && url.href === value;
    }
    return true;
  } catch {
    return false;
  }
}

export const AppLinkRedirectUriSchema = z.string()
  .refine(isAppLinkRedirectUri, "must be an exact app-link redirect URI");
export const AppLinkReturnUrlSchema = z.string()
  .refine(isAppLinkReturnUrl, "must be an exact app-link return URL");

export const AppBotConsentLocaleSchema = z.enum(["vi", "en", "ja", "zh", "zh-hant"]);

export const AppBotConsentRequestSchema = z.object({
  disclosure_version: z.number().int().min(1).max(2_147_483_647),
  locale: AppBotConsentLocaleSchema,
}).strict();

export const APP_ONBOARDING_FIRST_VALUE_PROFILE = "atum.app-onboarding-first-value/1" as const;

const matrixRoomId = z.string().check(utf16Min(4)).check(utf16Max(1024)).regex(/^![!-9;-~]+:[!-~]+$/u);
const matrixEventId = z.string().check(utf16Min(2)).check(utf16Max(1024)).startsWith("$");
const pairwiseSubject = z.string().regex(/^ps_[A-Za-z0-9_-]{43}$/u);
const appBotUserId = z.string().regex(/^@app-[a-z][a-z0-9_-]*:atumplatform\.com$/u);

export const AppOnboardingFirstValueActionSchema = z.object({
  route_id: z.literal("readings"),
  label: z.literal("Xem lá số"),
}).strict();

export const AppOnboardingFirstValueMarkerSchema = z.enum(["fresh_teaser", "returning", "welcome"]);

export const AppOnboardingFirstValueMetadataSchema = z.object({
  profile: z.literal(APP_ONBOARDING_FIRST_VALUE_PROFILE),
  delivery_id: z.string().regex(UUID),
  app_slug: z.enum(["moon", "andy"]),
  marker: AppOnboardingFirstValueMarkerSchema,
  actions: z.array(AppOnboardingFirstValueActionSchema).max(1),
}).strict().superRefine((value, context) => {
  if (value.app_slug === "moon" && value.marker === "welcome") {
    context.addIssue({ code: "custom", message: "Moon never uses the Andy welcome marker" });
  }
  if (value.app_slug === "moon" && value.actions.length !== 1) {
    context.addIssue({ code: "custom", path: ["actions"], message: "Moon requires the readings action" });
  }
  if (value.app_slug === "andy" && (value.marker !== "welcome" || value.actions.length !== 0)) {
    context.addIssue({ code: "custom", message: "Andy uses welcome with no native action" });
  }
});

/**
 * The Atum host posts this exact content through its already-provisioned app-bot
 * Matrix session. The namespaced metadata is how native readers recognize the
 * server-owned first value without treating ordinary bot chat as onboarding.
 */
export const AppOnboardingFirstValueEventContentSchema = z.object({
  msgtype: z.literal("m.text"),
  body: z.string().min(1).check(utf16Max(16_000)),
  "com.atum.app_onboarding": AppOnboardingFirstValueMetadataSchema,
}).strict().superRefine((value, context) => {
  const metadata = value["com.atum.app_onboarding"];
  if (metadata.marker === "returning" && value.body !== "Chào mừng bạn quay lại") {
    context.addIssue({ code: "custom", path: ["body"], message: "returning Moon copy is pinned" });
  }
  if (metadata.app_slug === "andy" && value.body !== "Liên kết xong rồi. Bạn đang bận lòng điều gì? Cứ kể mình nghe nhé.") {
    context.addIssue({ code: "custom", path: ["body"], message: "Andy welcome copy is pinned" });
  }
});

/** Providers return content only. Andy's deployed GET uses its existing marker;
 * the Matrix wire keeps `welcome` for native reader compatibility. */
export const AndyOnboardingFirstValuePlanSchema = z.object({
  marker: z.literal("andy_welcome_v1"),
  text: z.literal("Liên kết xong rồi. Bạn đang bận lòng điều gì? Cứ kể mình nghe nhé."),
  action: z.null(),
}).strict();
export const MoonOnboardingFirstValuePlanSchema = z.object({
  marker: z.enum(["fresh_teaser", "returning"]),
  text: z.string().min(1).check(utf16Max(16_000)),
  action: z.object({ routeId: z.literal("readings"), label: z.literal("Xem lá số") }).strict(),
}).strict();

export function appOnboardingFirstValueContent(app: "moon" | "andy", deliveryId: string, value: unknown) {
  const plan = app === "andy" ? AndyOnboardingFirstValuePlanSchema.parse(value)
    : MoonOnboardingFirstValuePlanSchema.parse(value);
  return AppOnboardingFirstValueEventContentSchema.parse({
    msgtype: "m.text", body: plan.text,
    "com.atum.app_onboarding": {
      profile: APP_ONBOARDING_FIRST_VALUE_PROFILE, delivery_id: deliveryId, app_slug: app,
      marker: plan.marker === "andy_welcome_v1" ? "welcome" : plan.marker,
      actions: plan.action ? [{ route_id: plan.action.routeId, label: plan.action.label }] : [],
    },
  });
}

/** Query assertion sent only by the platform using the existing provider bearer.
 * The historical key is `user_id`; its value is always the app-scoped subject. */
export const AppOnboardingFirstValueRequestSchema = z.object({ user_id: pairwiseSubject }).strict();

export const AppOnboardingFirstValueReceiptSchema = z.object({
  profile: z.literal(APP_ONBOARDING_FIRST_VALUE_PROFILE),
  delivery_id: z.string().regex(UUID),
  outcome: z.enum(["sent", "replayed"]),
  event: z.object({
    event_id: matrixEventId,
    room_id: matrixRoomId,
    sender: appBotUserId,
    content: AppOnboardingFirstValueEventContentSchema,
  }).strict(),
}).strict().superRefine((value, context) => {
  const metadata = value.event.content["com.atum.app_onboarding"];
  if (metadata.delivery_id !== value.delivery_id) {
    context.addIssue({ code: "custom", path: ["event", "content"], message: "event delivery id must match receipt" });
  }
  if (value.event.sender !== `@app-${metadata.app_slug}:atumplatform.com`) {
    context.addIssue({ code: "custom", path: ["event", "sender"], message: "event sender must be the app bot" });
  }
});

export type AppOnboardingFirstValueRequest = z.infer<typeof AppOnboardingFirstValueRequestSchema>;
export type AppOnboardingFirstValueReceipt = z.infer<typeof AppOnboardingFirstValueReceiptSchema>;

export const AppLinkConnectRequestSchema = z.object({
  redirect_uri: AppLinkRedirectUriSchema,
}).strict();

const appLinkConfirmationBase = {
  initiation_id: z.string().regex(UUID),
  return_code: z.string().regex(OPAQUE_43),
  confirmation: z.literal(true),
} as const;

export const AppLinkConsentProvenanceSchema = z.object({
  chat: z.object({
    state: z.literal("accepted"),
    disclosure_version: z.number().int().min(1).max(2_147_483_647),
  }).strict(),
  exact_pair: z.object({
    state: z.literal("accepted"),
    source: z.literal("provider_page"),
  }).strict(),
}).strict();

/**
 * The three-key variant remains valid for older clients whose final explicit
 * tap supplies `confirmation`. New clients add the two consent sources already
 * shown and accepted in chat and on the provider's exact-account page. These
 * fields are assertions, not authority: the server re-reads both records.
 */
export const AppLinkConfirmRequestSchema = z.union([
  z.object(appLinkConfirmationBase).strict(),
  z.object({
    ...appLinkConfirmationBase,
    consent_provenance: AppLinkConsentProvenanceSchema,
  }).strict(),
]);

export const AppOnboardingStateSchema = z.enum([
  "consent_required",
  "authenticating",
  "return_validated",
  "provider_pending",
  "intake_required",
  "ready",
  "cancelled",
  "failed",
]);

export const AppOnboardingEventSchema = z.enum([
  "start_with_chat_consent",
  "status_poll",
  "validated_return",
  "guarded_auto_confirm",
  "confirm_replay",
  "callback_replay",
  "provider_ready_intake_required",
  "provider_ready_complete",
  "intake_complete",
  "cancel",
  "account_switched",
  "failure",
  "restart_with_current_consent",
  "disclosure_changed",
  "disconnect",
]);

export type AppOnboardingState = z.infer<typeof AppOnboardingStateSchema>;
export type AppOnboardingEvent = z.infer<typeof AppOnboardingEventSchema>;

const allowedTransitions = new Set<string>([
  "consent_required|start_with_chat_consent|authenticating",
  "authenticating|status_poll|authenticating",
  "authenticating|validated_return|return_validated",
  "authenticating|cancel|cancelled",
  "authenticating|account_switched|cancelled",
  "authenticating|failure|failed",
  "return_validated|status_poll|return_validated",
  "return_validated|callback_replay|return_validated",
  "return_validated|guarded_auto_confirm|provider_pending",
  "return_validated|cancel|cancelled",
  "return_validated|account_switched|cancelled",
  "return_validated|failure|failed",
  "provider_pending|status_poll|provider_pending",
  "provider_pending|callback_replay|provider_pending",
  "provider_pending|confirm_replay|provider_pending",
  "provider_pending|provider_ready_intake_required|intake_required",
  "provider_pending|provider_ready_complete|ready",
  "provider_pending|account_switched|cancelled",
  "provider_pending|failure|failed",
  "provider_pending|disclosure_changed|consent_required",
  "intake_required|status_poll|intake_required",
  "intake_required|confirm_replay|intake_required",
  "intake_required|intake_complete|ready",
  "intake_required|account_switched|cancelled",
  "intake_required|failure|failed",
  "intake_required|disclosure_changed|consent_required",
  "ready|confirm_replay|ready",
  "ready|callback_replay|ready",
  "ready|status_poll|ready",
  "ready|account_switched|cancelled",
  "ready|disclosure_changed|consent_required",
  "ready|disconnect|consent_required",
  "cancelled|restart_with_current_consent|authenticating",
  "failed|restart_with_current_consent|authenticating",
]);

function transitionKey(from: AppOnboardingState, event: AppOnboardingEvent, to: AppOnboardingState): string {
  return `${from}|${event}|${to}`;
}

export function isAllowedAppOnboardingTransition(
  from: AppOnboardingState,
  event: AppOnboardingEvent,
  to: AppOnboardingState,
): boolean {
  return allowedTransitions.has(transitionKey(from, event, to));
}

export const AppOnboardingTransitionSchema = z.object({
  from: AppOnboardingStateSchema,
  event: AppOnboardingEventSchema,
  to: AppOnboardingStateSchema,
}).strict().superRefine((value, context) => {
  if (!isAllowedAppOnboardingTransition(value.from, value.event, value.to)) {
    context.addIssue({ code: "custom", message: "transition is not allowed" });
  }
});

export const AppOnboardingSequenceSchema = z.object({
  steps: z.array(AppOnboardingTransitionSchema).min(1).max(32),
}).strict().superRefine((value, context) => {
  if (value.steps[0]?.from !== "consent_required") {
    context.addIssue({ code: "custom", path: ["steps", 0, "from"], message: "sequence must start at consent_required" });
  }
  for (let index = 1; index < value.steps.length; index += 1) {
    if (value.steps[index]?.from !== value.steps[index - 1]?.to) {
      context.addIssue({ code: "custom", path: ["steps", index, "from"], message: "sequence is not contiguous" });
    }
  }
});

export type AppLinkConfirmRequest = z.infer<typeof AppLinkConfirmRequestSchema>;
export type AppOnboardingSequence = z.infer<typeof AppOnboardingSequenceSchema>;
