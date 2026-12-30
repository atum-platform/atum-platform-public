import "server-only";

import type { Locale } from "@/i18n/messages";
import { resolveAppRegistration } from "@/lib/app-registration";
import { providerFetch } from "@/lib/provider-http";
import type { IntakeFieldSpec } from "@/lib/specialists/config";
import { createServiceRoleClient } from "@/lib/supabase/service";
import { getSpecialistServiceConfig, specialistEndpoint } from "@/lib/specialists/server";

const FIELD_NAME_PATTERN = /^[a-z][a-z0-9_]*$/;
const MAX_INTAKE_FIELDS = 32;
const MAX_INTAKE_VALUE_LENGTH = 512;
const UPSTREAM_TIMEOUT_MS = 15_000;
const MAX_UPSTREAM_RESPONSE_BYTES = 64 * 1024;

export interface AppIntakeStatus {
  complete: boolean;
  missing: string[];
  fields: Array<{
    name: string;
    type: IntakeFieldSpec["type"];
    options?: Array<{ value: string; label: string }>;
  }>;
}

export class AppIntakeError extends Error {
  constructor(
    readonly status: 400 | 404 | 409 | 503,
    readonly field: string | null = null,
  ) {
    super(`app_intake_${status}`);
  }
}

export const DIRECT_INTAKE_UPGRADE = { error: "direct_intake_required", action: "upgrade_client" } as const;

export async function requireLegacyAppIntake(app: string): Promise<readonly IntakeFieldSpec[]> {
  const service = createServiceRoleClient();
  if (!service) throw new AppIntakeError(503);
  const result = await resolveAppRegistration(app, service);
  if (result.status === "not_found") throw new AppIntakeError(404);
  if (result.status !== "ready") throw new AppIntakeError(503);
  if (result.registration.intake_profile) throw new AppIntakeError(409);
  return result.registration.specialist.intake?.fields ?? [];
}

function projectFields(fields: readonly IntakeFieldSpec[], language: Locale): AppIntakeStatus["fields"] {
  return fields.slice(0, MAX_INTAKE_FIELDS).map((field) => ({
    name: field.name,
    type: field.type,
    ...(field.options === undefined ? {} : {
      options: field.options.map((option) => ({ value: option.value, label: option.label[language] })),
    }),
  }));
}

function object(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function missingFields(body: unknown): string[] | null {
  if (!object(body) || typeof body.complete !== "boolean") return null;
  if (body.missing === undefined || body.missing === null) return [];
  if (!Array.isArray(body.missing)) return null;
  const missing: string[] = [];
  for (const entry of body.missing.slice(0, MAX_INTAKE_FIELDS)) {
    if (typeof entry !== "string" || !FIELD_NAME_PATTERN.test(entry)) return null;
    if (!missing.includes(entry)) missing.push(entry);
  }
  return missing;
}

function rejectedField(body: unknown): string | null {
  if (!object(body) || typeof body.field !== "string") return null;
  return FIELD_NAME_PATTERN.test(body.field) ? body.field : null;
}

async function upstreamBody(response: Response): Promise<unknown> {
  const declaredLength = response.headers.get("content-length");
  if (declaredLength && /^\d+$/.test(declaredLength) && Number(declaredLength) > MAX_UPSTREAM_RESPONSE_BYTES) {
    return null;
  }
  const text = await response.text();
  if (Buffer.byteLength(text, "utf8") > MAX_UPSTREAM_RESPONSE_BYTES) return null;
  try { return text ? JSON.parse(text) : null; }
  catch { return null; }
}

function intakeStatus(body: unknown, fields: readonly IntakeFieldSpec[], language: Locale): AppIntakeStatus {
  const missing = missingFields(body);
  if (missing === null) throw new AppIntakeError(503);
  return {
    complete: (body as { complete: boolean }).complete && missing.length === 0,
    missing,
    fields: projectFields(fields, language),
  };
}

// Re-resolve the version at egress, in case the active pin changed while
// the handler verified the link or parsed the legacy request.
export async function getLegacyAppIntakeRuntime(app: string) {
  let runtime;
  try { runtime = await getSpecialistServiceConfig(app); }
  catch { throw new AppIntakeError(503); }
  if (runtime?.registration.intake_profile) throw new AppIntakeError(409);
  if (runtime?.kind !== "remote") throw new AppIntakeError(503);
  return runtime;
}

export async function readAppIntake(
  app: string,
  subjectId: string,
  language: Locale,
  fields: readonly IntakeFieldSpec[],
): Promise<AppIntakeStatus> {
  if (fields.length === 0) return { complete: true, missing: [], fields: [] };

  const service = await getLegacyAppIntakeRuntime(app);
  const url = specialistEndpoint(service.baseUrl, "/api/atum/intake/status");
  url.searchParams.set("user_id", subjectId);
  try {
    const response = await providerFetch(url, {
      headers: { authorization: `Bearer ${service.token}`, "atum-protocol-version": "0" },
      cache: "no-store",
      redirect: "error",
      signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
    });
    if (!response.ok) throw new AppIntakeError(503);
    return intakeStatus(await upstreamBody(response), fields, language);
  } catch (error) {
    if (error instanceof AppIntakeError) throw error;
    throw new AppIntakeError(503);
  }
}

function submittedValues(value: unknown, fields: readonly IntakeFieldSpec[]): Record<string, string> {
  if (!object(value)) throw new AppIntakeError(400);
  const entries = Object.entries(value);
  const allowed = new Set<string>(fields.map((field) => field.name));
  if (entries.length === 0 || entries.length > MAX_INTAKE_FIELDS || entries.some(
    ([name, entry]) => !allowed.has(name) || typeof entry !== "string" || entry.length > MAX_INTAKE_VALUE_LENGTH,
  )) throw new AppIntakeError(400);
  return Object.fromEntries(entries) as Record<string, string>;
}

export async function submitAppIntake(
  app: string,
  subjectId: string,
  language: Locale,
  value: unknown,
  fields: readonly IntakeFieldSpec[],
): Promise<AppIntakeStatus> {
  if (fields.length === 0) throw new AppIntakeError(404);
  const values = submittedValues(value, fields);
  const service = await getLegacyAppIntakeRuntime(app);
  const url = specialistEndpoint(service.baseUrl, "/api/atum/intake");

  try {
    const response = await providerFetch(url, {
      method: "POST",
      headers: {
        authorization: `Bearer ${service.token}`,
        "atum-protocol-version": "0",
        "content-type": "application/json",
      },
      body: JSON.stringify({ ...values, user_id: subjectId }),
      cache: "no-store",
      redirect: "error",
      signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
    });
    const body = await upstreamBody(response);
    if (!response.ok) {
      if (response.status >= 500 || response.status === 429) throw new AppIntakeError(503);
      throw new AppIntakeError(400, rejectedField(body));
    }
    return intakeStatus(body, fields, language);
  } catch (error) {
    if (error instanceof AppIntakeError) throw error;
    throw new AppIntakeError(503);
  }
}
