import "server-only";

import { randomUUID } from "node:crypto";
import { isIP } from "node:net";
import { APP_INTAKE_ERROR_STATUS, type AppIntakeErrorCode, type AppIntakeFile } from "@atum-platform/app-protocol";
import type { ZodError } from "zod";
import { HttpBodyTooLargeError, readBoundedText } from "../http-body.ts";

/** Every intake and admin-intake answer is `no-store` (§2.14). */
export const NO_STORE_HEADERS = Object.freeze({ "Cache-Control": "no-store", "Content-Type": "application/json" });

export function intakeJson(body: unknown, status = 200, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(body), { status, headers: { ...NO_STORE_HEADERS, ...headers } });
}

export interface IntakeErrorExtras {
  issues?: Array<{ path: string; message: string }>;
  missing?: AppIntakeFile[];
  retry_after_seconds?: number;
}

export class IntakeHttpError extends Error {
  constructor(readonly code: AppIntakeErrorCode, readonly extras: IntakeErrorExtras = {}) { super(code); }
}

/** The C1a `AppIntakeErrorSchema` body. 422s carry `issues`; a 422 without one gets a generic issue. */
export function intakeError(code: AppIntakeErrorCode, extras: IntakeErrorExtras = {}): Response {
  const status = APP_INTAKE_ERROR_STATUS[code];
  const body: Record<string, unknown> = { error: code, request_id: randomUUID() };
  if (status === 422) {
    body.issues = (extras.issues?.length ? extras.issues : [{ path: "", message: code }]).slice(0, 64);
  }
  if (code === "files_incomplete") body.missing = extras.missing;
  const headers: Record<string, string> = {};
  if (code === "budget_exceeded") {
    const seconds = Math.min(86_400, Math.max(1, Math.ceil(extras.retry_after_seconds ?? 60)));
    body.retry_after_seconds = seconds;
    headers["Retry-After"] = String(seconds);
  }
  return intakeJson(body, status, headers);
}

export function zodIssues(error: ZodError): Array<{ path: string; message: string }> {
  return error.issues.slice(0, 64).map((issue) => ({
    path: issue.path.map(String).join(".").slice(0, 512),
    message: (issue.message || "invalid").slice(0, 512),
  }));
}

function secondsToUtcMidnight(now = Date.now()): number {
  const next = new Date(now);
  next.setUTCHours(24, 0, 0, 0);
  return Math.max(1, Math.ceil((next.getTime() - now) / 1000));
}

/**
 * Maps a 0653 database refusal (`app_intake:<code>[:detail]`) to the C1a error contract.
 * Anything unrecognised is `temporarily_unavailable`: the route never echoes a database message.
 */
export function intakeErrorFromDatabase(error: unknown): IntakeHttpError {
  const message = error !== null && typeof error === "object" && "message" in error
    ? String((error as { message?: unknown }).message ?? "") : "";
  const match = /^app_intake:([a-z_]+)(?::([A-Za-z0-9_.:-]{1,120}))?$/u.exec(message);
  if (!match) return new IntakeHttpError("temporarily_unavailable");
  const [, code, detail] = match;
  switch (code) {
    case "not_found": return new IntakeHttpError("not_found");
    case "unauthorized": return new IntakeHttpError("unauthorized");
    case "origin_owned": return new IntakeHttpError("origin_owned");
    case "invalid_state": return new IntakeHttpError("invalid_state");
    case "stale_revision": return new IntakeHttpError("stale_revision");
    case "file_not_expected": return new IntakeHttpError("file_not_expected", { issues: [{ path: "sha256", message: "no expected file has this hash" }] });
    case "file_mismatch": return new IntakeHttpError("file_mismatch", { issues: [{ path: "body", message: "the bytes do not match the expected hash and size" }] });
    case "invalid_request": return new IntakeHttpError("invalid_request", { issues: [{ path: detail ?? "", message: "rejected by the intake" }] });
    case "budget_exceeded":
      return new IntakeHttpError("budget_exceeded", {
        retry_after_seconds: detail === "open_submissions" ? 300 : secondsToUtcMidnight(),
      });
    default: return new IntakeHttpError("temporarily_unavailable");
  }
}

export function respondToFailure(error: unknown): Response {
  const mapped = error instanceof IntakeHttpError ? error : intakeErrorFromDatabase(error);
  return intakeError(mapped.code, mapped.extras);
}

/** The Bot API client-address rule (`bot-api/handlers.ts`): the platform's forwarded address only. */
export function intakeClientIp(request: Request): string {
  for (const name of ["x-vercel-forwarded-for", "cf-connecting-ip", "x-real-ip"]) {
    const value = request.headers.get(name)?.split(",", 1)[0]?.trim();
    if (value && isIP(value)) return value;
  }
  return "unknown";
}

export const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
export const SHA256_PATTERN = /^[0-9a-f]{64}$/u;

async function readCappedText(request: Request, maxBytes: number): Promise<string | null> {
  try {
    return await readBoundedText(request, maxBytes, { checkContentLength: "numeric" });
  } catch (error) {
    if (error instanceof HttpBodyTooLargeError) return null;
    throw error;
  }
}

/** Reads a JSON body under a byte cap without trusting `content-length`. */
export async function readCappedJson(request: Request, maxBytes: number): Promise<{ ok: true; value: unknown } | { ok: false; error: IntakeHttpError }> {
  const type = request.headers.get("content-type")?.split(";", 1)[0]?.trim().toLowerCase();
  if (type !== "application/json") {
    return { ok: false, error: new IntakeHttpError("invalid_request", { issues: [{ path: "content-type", message: "expected application/json" }] }) };
  }
  const text = await readCappedText(request, maxBytes);
  if (text === null) return { ok: false, error: new IntakeHttpError("payload_too_large") };
  try {
    return { ok: true, value: JSON.parse(text) };
  } catch {
    return { ok: false, error: new IntakeHttpError("invalid_request", { issues: [{ path: "", message: "the body is not valid JSON" }] }) };
  }
}

/** `complete` and `withdraw` take `{}`; an absent body means the same. */
export async function readEmptyObject(request: Request): Promise<IntakeHttpError | null> {
  const text = await readCappedText(request, 64);
  if (text === null) return new IntakeHttpError("payload_too_large");
  if (text.trim() === "") return null;
  try {
    const value: unknown = JSON.parse(text);
    if (value !== null && typeof value === "object" && !Array.isArray(value) && Object.keys(value).length === 0) return null;
  } catch { /* fall through */ }
  return new IntakeHttpError("invalid_request", { issues: [{ path: "", message: "expected an empty object" }] });
}
