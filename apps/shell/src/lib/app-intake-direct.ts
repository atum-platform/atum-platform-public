import "server-only";

import {
  APP_INTAKE_DIRECT_PROFILE,
  AppIntakeAuthorityRequestSchema,
  AppIntakeAuthorityResponseSchema,
  AppIntakeProviderRequestSchema,
  AppIntakeReceiptSchema,
  AppIntakeRedemptionResponseSchema,
  AppIntakeSetupResponseSchema,
  AppIntakeVerificationResponseSchema,
} from "@atum/protocol";
import type { SupabaseClient } from "@supabase/supabase-js";
import { authenticateDatabaseInboundApp } from "./app-credential-auth";
import { sha256Hex } from "./app-credentials";
import { appRegistrationDigest, resolveAppRegistration } from "./app-registration";
import { AppBotError, botBody, botJson } from "./app-bots/input";
import { readBearer } from "./claims/server";
import { createServiceRoleClient } from "./supabase/service";
import type { Rpc } from "./matrix-authority";

const PROVIDER_SCOPE = "launch.redeem";
const invalidAuthority = () => botJson({ error: "intake_authority_invalid" }, 403);
const unavailable = () => botJson({ error: "temporarily_unavailable" }, 503);

export function intakeBusyResponse() {
  const response = unavailable();
  response.headers.set("Retry-After", "1");
  return response;
}

async function intakeRegistration(slug: string, service: SupabaseClient) {
  const result = await resolveAppRegistration(slug, service);
  if (result.status !== "ready") return result.status;
  const { registration } = result;
  if (result.runtimeKind !== "remote" || !registration.intake_profile || !registration.surface) return "not_declared";
  if (registration.intake_profile !== APP_INTAKE_DIRECT_PROFILE) return "unsupported";
  const providerHost = new URL(registration.surface.web_origin).hostname;
  if (providerHost === "api.atumplatform.com" || providerHost === process.env.ATUM_API_HOSTNAME?.trim().toLowerCase()) {
    return "feature_unavailable";
  }
  return {
    p_app: result.appId,
    p_version: result.appVersionId,
    p_digest: appRegistrationDigest(registration),
    p_origin: registration.surface.web_origin,
  };
}

export async function handleNativeAppIntake(
  principal: string, request: Request, slug: string, action: "intake-setup" | "intake-authority" | "intake-complete", rpc: Rpc,
): Promise<Response> {
  const service = createServiceRoleClient();
  if (!service) return unavailable();
  const registration = await intakeRegistration(slug, service);
  if (registration === "temporarily_unavailable") return unavailable();
  if (registration === "not_found" || registration === "not_declared") return botJson({ error: "intake_not_declared" }, 404);
  if (registration === "unsupported") return botJson({ error: "intake_profile_unsupported" }, 409);
  if (typeof registration === "string") return invalidAuthority();
  const common = { p_principal: principal, ...registration };

  if (action === "intake-setup") {
    const result = await rpc("app_bot_intake_setup", {
      p_principal: principal, p_app: registration.p_app, p_version: registration.p_version, p_digest: registration.p_digest,
    });
    if (result === null) return invalidAuthority();
    const response = AppIntakeSetupResponseSchema.safeParse(result);
    if (!response.success || response.data.app_version_id !== registration.p_version) return unavailable();
    return botJson(response.data);
  }

  const body = await botBody(request, 4096);
  if (action === "intake-authority") {
    const parsed = AppIntakeAuthorityRequestSchema.safeParse(body);
    if (!parsed.success) return botJson({ error: "invalid_request" }, 400);
    const { app_version_id, initiation_id, locale } = parsed.data;
    if (app_version_id !== registration.p_version) return invalidAuthority();
    const result = await rpc("app_bot_intake_issue", { ...common, p_initiation: initiation_id, p_locale: locale });
    if (result === null) return invalidAuthority();
    const response = AppIntakeAuthorityResponseSchema.safeParse(result);
    if (!response.success || response.data.binding.app_version_id !== app_version_id
      || response.data.binding.initiation_id !== initiation_id || response.data.origin !== registration.p_origin) return unavailable();
    return botJson(response.data);
  }

  const parsed = AppIntakeReceiptSchema.safeParse(body);
  if (!parsed.success) return botJson({ error: "invalid_request" }, 400);
  const { binding, receipt } = parsed.data;
  if (binding.app_version_id !== registration.p_version) return invalidAuthority();
  const result = await rpc("app_bot_intake_redeem", {
    ...common, p_initiation: binding.initiation_id, p_epoch: binding.link_epoch, p_session: binding.session_id,
    p_receipt_hash: sha256Hex(receipt),
  });
  if (result === null) return invalidAuthority();
  if (result?.error === "room_pending") return botJson({ error: "room_pending" }, 409);
  const response = AppIntakeRedemptionResponseSchema.safeParse(result);
  if (!response.success || response.data.binding.app_version_id !== binding.app_version_id
    || response.data.binding.initiation_id !== binding.initiation_id
    || response.data.binding.link_epoch !== binding.link_epoch
    || response.data.binding.session_id !== binding.session_id) return unavailable();
  return botJson(response.data);
}

export async function handleProviderAppIntake(request: Request, attest: boolean): Promise<Response> {
  const bearer = readBearer(request);
  const invalidCredential = () => botJson({ error: "app_credential_invalid" }, 401);
  if (!bearer || bearer.length > 512) return invalidCredential();
  if (process.env.ATUM_APP_BOTS_ENABLED !== "true") return unavailable();
  const service = createServiceRoleClient();
  if (!service) return unavailable();
  try {
    const app = await authenticateDatabaseInboundApp(service, bearer);
    if (!app?.scopes.includes(PROVIDER_SCOPE)) return invalidCredential();
    if (new URL(request.url).search) return botJson({ error: "invalid_request" }, 400);
    const parsed = AppIntakeProviderRequestSchema.safeParse(await botBody(request, 4096));
    if (!parsed.success) return botJson({ error: "invalid_request" }, 400);
    const registration = await intakeRegistration(app.appId, service);
    if (registration === "temporarily_unavailable") return unavailable();
    if (typeof registration === "string" || registration.p_app !== app.appUuid) return invalidAuthority();

    const { data, error } = await service.schema("atum").rpc("app_bot_intake_provider", {
      ...registration, p_credential: app.credentialId, p_token_hash: sha256Hex(parsed.data.token), p_attest: attest,
    });
    if (error?.code === "55P03") return intakeBusyResponse();
    if (error) return unavailable();
    if (data === null) return invalidAuthority();
    const response = (attest ? AppIntakeReceiptSchema : AppIntakeVerificationResponseSchema).safeParse(data);
    if (!response.success || response.data.binding.app_version_id !== registration.p_version
      || ("origin" in response.data && response.data.origin !== registration.p_origin)) return unavailable();
    return botJson(response.data);
  } catch (error) {
    if (error instanceof AppBotError && error.status === 400) return botJson({ error: "invalid_request" }, 400);
    return unavailable();
  }
}
