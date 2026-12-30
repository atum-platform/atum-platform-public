import "server-only";

import {
  APP_HISTORY_REQUEST_PROFILE,
  AppHistoryProviderRequestSchema,
  AppHistoryProviderResponseSchema,
  AppHistoryResponseSchema,
  MatrixAppHistoryReadRequestSchema,
} from "@atum/protocol";
import type { SupabaseClient } from "@supabase/supabase-js";

import { resolveAppRegistration } from "./app-registration";
import { MatrixAuthorityError, type DomainIdentity } from "./matrix-authority";
import { providerEndpoint, providerFetch } from "./provider-http";
import { getSpecialistServiceConfig } from "./specialists/server";

const PAIRWISE_SUBJECT = /^ps_[A-Za-z0-9_-]{43}$/u;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu;
const MAX_RESPONSE_BYTES = 256 * 1024;
type AppHistoryProviderResponse = ReturnType<typeof AppHistoryProviderResponseSchema.parse>;

function object(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

async function boundedJson(response: Response): Promise<unknown> {
  const length = response.headers.get("content-length");
  if (length && /^\d+$/u.test(length) && Number(length) > MAX_RESPONSE_BYTES) throw new MatrixAuthorityError(503);
  const text = await response.text();
  if (Buffer.byteLength(text, "utf8") > MAX_RESPONSE_BYTES) throw new MatrixAuthorityError(503);
  try { return text ? JSON.parse(text) : null; }
  catch { throw new MatrixAuthorityError(503); }
}

export async function readMatrixAppHistory(options: {
  owner: DomainIdentity;
  slug: string;
  appId: string;
  appVersionId: string;
  input: unknown;
  service: SupabaseClient;
  environment?: NodeJS.ProcessEnv;
  fetchProvider?: typeof providerFetch;
}) {
  const environment = options.environment ?? process.env;
  const resolved = await resolveAppRegistration(options.slug, options.service, environment);
  if (resolved.status === "temporarily_unavailable") throw new MatrixAuthorityError(503);
  if (resolved.status !== "ready" || resolved.appId !== options.appId || resolved.appVersionId !== options.appVersionId) {
    throw new MatrixAuthorityError(403);
  }
  const registration = resolved.registration;
  if (!registration.history) throw new MatrixAuthorityError(404);
  const request = MatrixAppHistoryReadRequestSchema.safeParse(options.input);
  if (!request.success || request.data.app_version_id !== options.appVersionId) throw new MatrixAuthorityError(400);

  const { data: botStatus, error: botError } = await options.service.schema("atum").rpc("app_bot_status", {
    p_principal: options.owner.principal,
    p_slug: options.slug,
  });
  const consent = object(botStatus) ? botStatus.consent : null;
  if (botError || !object(botStatus) || botStatus.profile !== "atum.app-bot-status/1" || !object(consent))
    throw new MatrixAuthorityError(503);
  if (consent.state !== "accepted" || consent.disclosure_version !== registration.history.disclosureVersion)
    throw new MatrixAuthorityError(403);

  const { data: link, error: linkError } = await options.service.schema("atum").rpc("matrix_app_connection_state", {
    target_principal: options.owner.principal,
    target_app_id: options.appId,
  });
  if (linkError || !object(link)) throw new MatrixAuthorityError(503);
  if (link.state !== "linked" || link.available !== true || link.readiness !== "ready") throw new MatrixAuthorityError(403);
  if (!PAIRWISE_SUBJECT.test(String(link.pairwise_subject ?? "")) || !UUID.test(String(link.installation_id ?? ""))
    || !Number.isSafeInteger(link.link_epoch) || Number(link.link_epoch) < 1) throw new MatrixAuthorityError(503);

  let runtime;
  try {
    runtime = await getSpecialistServiceConfig(options.slug, options.service, options.appVersionId, environment);
  } catch { throw new MatrixAuthorityError(503); }
  if (runtime?.kind !== "remote") throw new MatrixAuthorityError(503);

  const providerRequest = AppHistoryProviderRequestSchema.parse({
    profile: APP_HISTORY_REQUEST_PROFILE,
    subject_id: link.pairwise_subject,
    app_version_id: options.appVersionId,
    link_epoch: link.link_epoch,
    cursor: request.data.cursor,
    limit: request.data.limit,
  });
  let response: Response;
  try {
    response = await (options.fetchProvider ?? providerFetch)(providerEndpoint(runtime.baseUrl, registration.history.path), {
      method: "POST",
      headers: {
        authorization: `Bearer ${runtime.token}`,
        "content-type": "application/json",
        "atum-protocol-version": "0",
      },
      body: JSON.stringify(providerRequest),
      cache: "no-store",
      redirect: "error",
      signal: AbortSignal.timeout(15_000),
    });
  } catch { throw new MatrixAuthorityError(503); }
  if (!response.ok) {
    await response.body?.cancel().catch(() => undefined);
    throw new MatrixAuthorityError(response.status === 404 ? 404 : response.status === 403 ? 403 : 503);
  }
  if (!response.headers.get("content-type")?.startsWith("application/json")) {
    await response.body?.cancel().catch(() => undefined);
    throw new MatrixAuthorityError(503);
  }
  const parsed = AppHistoryProviderResponseSchema.safeParse(await boundedJson(response));
  if (!parsed.success || parsed.data.app_version_id !== options.appVersionId) throw new MatrixAuthorityError(503);
  const providerResponse: AppHistoryProviderResponse = parsed.data;
  const sources = new Map<string, { vi: string; en: string }>(
    registration.history.sources.map((source: { id: string; label: { vi: string; en: string } }) => [source.id, source.label]),
  );
  if (providerResponse.entries.some((entry) => !sources.has(entry.source_id))) throw new MatrixAuthorityError(503);

  return AppHistoryResponseSchema.parse({
    profile: "atum.app-history/1",
    app: { id: options.appId, app_version_id: options.appVersionId },
    entries: providerResponse.entries.map(({ source_id, ...entry }) => ({
      ...entry,
      source: { id: source_id, label: sources.get(source_id)! },
    })),
    next_cursor: providerResponse.next_cursor,
    has_more: providerResponse.has_more,
    freshness_ms: 0,
  });
}
