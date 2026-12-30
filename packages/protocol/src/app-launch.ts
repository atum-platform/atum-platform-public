import { z } from "zod";
import { utf16Max } from "./utf16-string-bounds.ts";

import {
  APP_LAUNCH_ISSUED_AT_SKEW_MS,
  APP_LAUNCH_MAX_PAYLOAD_BYTES,
  APP_LAUNCH_MAX_TTL_MS,
  APP_LAUNCH_ORIGIN_PATTERN,
  APP_LAUNCH_PROFILE,
  APP_LAUNCH_REDEEM_PROFILE,
  APP_LAUNCH_SIGNING_DOMAIN,
  AppLaunchCodeSchema,
  AppLaunchEnvelopePayloadSchema,
  AppLaunchEnvelopeWireSchema,
  AppLaunchRedeemErrorCodeSchema,
  AppLaunchRedeemErrorResponseSchema,
  AppLaunchRedeemRequestSchema,
  AppLaunchSubjectSchema,
  AppLaunchTargetSchema,
  AppRouteIdSchema,
  appLaunchSigningInput,
  decodeAppLaunchPayloadBytes,
  isCanonicalAppLaunchOrigin,
  parseAppLaunchEnvelope,
} from "@atum-platform/app-protocol";

// The launch wire, signed payload, and verifier live in the public app protocol.
export {
  APP_LAUNCH_ISSUED_AT_SKEW_MS,
  APP_LAUNCH_MAX_PAYLOAD_BYTES,
  APP_LAUNCH_MAX_TTL_MS,
  APP_LAUNCH_ORIGIN_PATTERN,
  APP_LAUNCH_PROFILE,
  APP_LAUNCH_REDEEM_PROFILE,
  APP_LAUNCH_SIGNING_DOMAIN,
  AppLaunchCodeSchema,
  AppLaunchEnvelopePayloadSchema,
  AppLaunchEnvelopeWireSchema,
  AppLaunchRedeemErrorCodeSchema,
  AppLaunchRedeemErrorResponseSchema,
  AppLaunchRedeemRequestSchema,
  AppLaunchSubjectSchema,
  AppLaunchTargetSchema,
  AppRouteIdSchema,
  appLaunchSigningInput,
  decodeAppLaunchPayloadBytes,
  isCanonicalAppLaunchOrigin,
  parseAppLaunchEnvelope,
};
export type {
  AppLaunchEnvelopeExpectations,
  AppLaunchEnvelopePayload,
  AppLaunchEnvelopeWire,
  ParsedAppLaunchEnvelope,
} from "@atum-platform/app-protocol";

const utcMillisSchema = z.string()
  .regex(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/u)
  .refine((value) => {
    const parsed = new Date(value);
    return Number.isFinite(parsed.getTime()) && parsed.toISOString() === value;
  }, "must be a valid UTC millisecond timestamp");

/** Desktop main → platform. The renderer never sees either side of this call. */
export const AppLaunchIssueRequestSchema = z.object({
  route_id: AppRouteIdSchema,
}).strict();

const launchUrlSchema = z.string().trim().check(utf16Max(2_048)).url().refine((value) => {
  const url = new URL(value);
  if (url.protocol !== "https:" || url.username !== "" || url.password !== "" || url.hash !== "") return false;
  const keys = [...url.searchParams.keys()];
  return keys.length === 1 && keys[0] === "code" && AppLaunchCodeSchema.safeParse(url.searchParams.get("code")).success;
}, "must be an HTTPS URL whose only query parameter is a launch code");

export const AppLaunchIssueResponseSchema = z.object({
  launch_url: launchUrlSchema,
  expires_at: utcMillisSchema,
}).strict();

export const AppLaunchIssueErrorCodeSchema = z.enum([
  "not_linked",
  "unlinked",
  "membership_inactive",
  "app_unavailable",
  "app_version_incompatible",
  "route_unknown",
  "route_session_not_required",
  "temporarily_unavailable",
]);
