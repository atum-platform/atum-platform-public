import "server-only";
import { createHash } from "node:crypto";
import {
  CompanyBoardEvidenceRequestSchema,
  CompanyBoardEvidenceRequestV11Schema,
  CompanyBoardEvidenceResponseSchema,
  CompanyBoardNotificationCommitRequestV11Schema,
  CompanyBoardNotificationCommitResponseV11Schema,
  CompanyBoardNotificationWorkPageV11Schema,
  CompanyBoardReminderCommitRequestSchema,
  CompanyBoardReminderCommitResponseSchema,
  CompanyBoardReminderCommitRequestV11Schema,
  CompanyBoardReminderWorkPageSchema,
  CompanyBoardReminderWorkPageV11Schema,
  CompanyBoardWorkPageSchema,
  type CompanyBoardControllerHandlers,
  type CompanyBoardControllerHandlersV11Complete,
} from "@atum/protocol/company-board";
import { MatrixAuthorityError, type Rpc } from "./matrix-authority.ts";
import { readBoundedJson } from "./http-body.ts";
import {
  NO_STORE_JSON_HEADERS as headers,
  REFUSED_BOUNDARY_HEADERS,
  UUID_LOWER_RE as UUID,
  findForbiddenHeader,
  hasJsonContentType,
  isPlainObject as object,
} from "./http-guards.ts";

const CURSOR = /^[A-Za-z0-9_-]{1,512}$/u;
type ObjectValue = Record<string, unknown>;

export interface CompanyBoardEvidenceVerifier {
  verify(input: unknown, auth: { controller: string; credentialDigest: string }): Promise<ObjectValue>;
}

function parse<T>(schema: { safeParse(value: unknown): { success: boolean; data?: T } }, value: unknown): T {
  const result = schema.safeParse(value);
  if (!result.success) throw new MatrixAuthorityError(503);
  return result.data as T;
}
function requestValue<T>(schema: { safeParse(value: unknown): { success: boolean; data?: T } }, value: unknown): T {
  const result = schema.safeParse(value);
  if (!result.success) throw new MatrixAuthorityError(400);
  return result.data as T;
}
function credentials(request: Request): { controller: string; digest: string } {
  const controller = request.headers.get("x-atum-controller") ?? "";
  const token = /^Bearer ([A-Za-z0-9_-]{43})$/u.exec(request.headers.get("authorization") ?? "")?.[1];
  if (!UUID.test(controller) || !token || findForbiddenHeader(request.headers, REFUSED_BOUNDARY_HEADERS)) {
    throw new MatrixAuthorityError(403);
  }
  return { controller, digest: createHash("sha256").update(token, "utf8").digest("hex") };
}
async function body(request: Request, limit = 32_768): Promise<unknown> {
  if (!hasJsonContentType(request)) {
    throw new MatrixAuthorityError(400);
  }
  try { return await readBoundedJson(request, limit); } catch { throw new MatrixAuthorityError(400); }
}
function workCursor(value: string | null): { companyId: string | null; channelId: string | null } {
  if (value === null) return { companyId: null, channelId: null };
  if (!CURSOR.test(value)) throw new MatrixAuthorityError(400);
  try {
    const [companyId, channelId, extra] = Buffer.from(value, "base64").toString("utf8").split(",");
    if (extra !== undefined || !UUID.test(companyId ?? "") || !UUID.test(channelId ?? "")) throw new Error();
    return { companyId: companyId!, channelId: channelId! };
  } catch { throw new MatrixAuthorityError(400); }
}
function reminderCursor(value: string | null): string | null {
  if (value === null) return null;
  if (!CURSOR.test(value)) throw new MatrixAuthorityError(400);
  try { const decoded = Buffer.from(value, "base64").toString("utf8");
    if (!UUID.test(decoded)) throw new Error(); return decoded; } catch { throw new MatrixAuthorityError(400); }
}

export function createCompanyBoardControllerHandlers(
  controller: string, digest: string, rpc: Rpc, verifier: CompanyBoardEvidenceVerifier,
): CompanyBoardControllerHandlersV11Complete {
  if (!UUID.test(controller) || !/^[a-f0-9]{64}$/u.test(digest)) throw new MatrixAuthorityError(403);
  const handlers: CompanyBoardControllerHandlers = {
    async work(cursorValue) {
      const cursor = workCursor(cursorValue);
      return parse(CompanyBoardWorkPageSchema, await rpc("company_board_work", {
        p_controller: controller, p_credential_digest: digest,
        p_after_company: cursor.companyId, p_after_channel: cursor.channelId,
      }));
    },
    async evidence(input) {
      const request = requestValue(CompanyBoardEvidenceRequestSchema, input);
      const verified = await verifier.verify(request, { controller, credentialDigest: digest });
      if (!object(verified)) throw new MatrixAuthorityError(503);
      return parse(CompanyBoardEvidenceResponseSchema, await rpc("company_board_evidence", {
        p_controller: controller, p_credential_digest: digest, p_input: request, p_verified_event: verified,
      }));
    },
    async reminders(cursorValue) {
      return parse(CompanyBoardReminderWorkPageSchema, await rpc("company_board_reminders", {
        p_controller: controller, p_credential_digest: digest, p_after: reminderCursor(cursorValue),
      }));
    },
    async reminder(input) {
      const request = requestValue(CompanyBoardReminderCommitRequestSchema, input);
      return parse(CompanyBoardReminderCommitResponseSchema, await rpc("company_board_reminder_commit", {
        p_controller: controller, p_credential_digest: digest, p_input: request,
      }));
    },
  };
  return {
    ...handlers,
    async reminders11(cursorValue) {
      return parse(CompanyBoardReminderWorkPageV11Schema, await rpc("company_board_reminders_v11", {
        p_controller: controller, p_credential_digest: digest, p_after: reminderCursor(cursorValue),
      }));
    },
    async reminder11(input) {
      const request = requestValue(CompanyBoardReminderCommitRequestV11Schema, input);
      return parse(CompanyBoardReminderCommitResponseSchema, await rpc("company_board_reminder_commit_v11", {
        p_controller: controller, p_credential_digest: digest, p_input: request,
      }));
    },
    async evidence11(input) {
      const request = requestValue(CompanyBoardEvidenceRequestV11Schema, input);
      const verified = await verifier.verify(request, { controller, credentialDigest: digest });
      if (!object(verified)) throw new MatrixAuthorityError(503);
      return parse(CompanyBoardEvidenceResponseSchema, await rpc("company_board_evidence_v11", {
        p_controller: controller, p_credential_digest: digest, p_input: request, p_verified_event: verified,
      }));
    },
    async notifications11(cursorValue) {
      return parse(CompanyBoardNotificationWorkPageV11Schema, await rpc("company_board_notifications_v11", {
        p_controller: controller, p_credential_digest: digest, p_after: reminderCursor(cursorValue),
      }));
    },
    async notification11(input) {
      const request = requestValue(CompanyBoardNotificationCommitRequestV11Schema, input);
      return parse(CompanyBoardNotificationCommitResponseV11Schema,
        await rpc("company_board_notification_commit_v11", {
          p_controller: controller, p_credential_digest: digest, p_input: request,
        }));
    },
  };
}

function failure(error: unknown): Response {
  const status = error instanceof MatrixAuthorityError && [400, 403, 404, 409].includes(error.status)
    ? error.status : 503;
  const code = status === 400 ? "invalid" : status === 403 ? "denied"
    : status === 404 ? "not_found" : status === 409 ? "conflict" : "unavailable";
  return new Response(JSON.stringify({ schemaVersion: 1, error: { code } }), { status, headers });
}

/** Controller Board HTTP seam. Shared route/middleware registration remains integration-owned. */
export function companyBoardControllerRoute(rpc: Rpc, verifier: CompanyBoardEvidenceVerifier) {
  return async (request: Request, path: readonly string[]): Promise<Response> => {
    try {
      const auth = credentials(request);
      const boardVersion = request.headers.get("x-atum-company-board") ?? "1";
      if (boardVersion !== "1" && boardVersion !== "1.1") throw new MatrixAuthorityError(400);
      const handlers = createCompanyBoardControllerHandlers(
        auth.controller, auth.digest, rpc, verifier);
      const url = new URL(request.url);
      if (request.method === "GET" && path.length === 1 && path[0] === "work") {
        if ([...url.searchParams.keys()].some(key => key !== "cursor")) throw new MatrixAuthorityError(400);
        return new Response(JSON.stringify(await handlers.work(url.searchParams.get("cursor"))), { headers });
      }
      if (request.method === "POST" && path.length === 1 && path[0] === "evidence" && !url.search) {
        const parsedBody = await body(request);
        if (boardVersion === "1.1") {
          const requestInput = requestValue(CompanyBoardEvidenceRequestV11Schema, parsedBody);
          return new Response(JSON.stringify(await handlers.evidence11(requestInput)), { headers });
        }
        const requestInput = requestValue(CompanyBoardEvidenceRequestSchema, parsedBody);
        return new Response(JSON.stringify(await handlers.evidence(requestInput)), { headers });
      }
      if (path.length === 1 && path[0] === "reminders" && request.method === "GET") {
        if ([...url.searchParams.keys()].some(key => key !== "cursor")) throw new MatrixAuthorityError(400);
        const reminders = boardVersion === "1.1" ? handlers.reminders11 : handlers.reminders;
        return new Response(JSON.stringify(await reminders.call(handlers, url.searchParams.get("cursor"))), { headers });
      }
      if (path.length === 1 && path[0] === "reminders" && request.method === "POST" && !url.search) {
        const parsedBody = await body(request);
        if (boardVersion === "1.1") {
          const requestInput = requestValue(CompanyBoardReminderCommitRequestV11Schema, parsedBody);
          return new Response(JSON.stringify(await handlers.reminder11(requestInput)), { headers });
        }
        const requestInput = requestValue(CompanyBoardReminderCommitRequestSchema, parsedBody);
        return new Response(JSON.stringify(await handlers.reminder(requestInput)), { headers });
      }
      if (path.length === 1 && path[0] === "notifications" && boardVersion === "1.1"
        && request.method === "GET") {
        if ([...url.searchParams.keys()].some(key => key !== "cursor")) throw new MatrixAuthorityError(400);
        return new Response(JSON.stringify(await handlers.notifications11(url.searchParams.get("cursor"))), { headers });
      }
      if (path.length === 1 && path[0] === "notifications" && boardVersion === "1.1"
        && request.method === "POST" && !url.search) {
        const requestInput = requestValue(CompanyBoardNotificationCommitRequestV11Schema, await body(request));
        return new Response(JSON.stringify(await handlers.notification11(requestInput)), { headers });
      }
      throw new MatrixAuthorityError(400);
    } catch (error) { return failure(error); }
  };
}
