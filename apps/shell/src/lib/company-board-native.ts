import "server-only";
import { companyBoardExecutionHuman } from "./company-board-execution.ts";
import {
  CompanyBoardActivityPageV11Schema,
  CompanyBoardActivityRequestV11Schema,
  CompanyBoardCardSchema,
  CompanyBoardCardV11Schema,
  CompanyBoardCommandResponseSchema,
  CompanyBoardCommandSchema,
  CompanyBoardCommandResultV11Schema,
  CompanyBoardCommandV11Schema,
  CompanyBoardListRequestSchema,
  CompanyBoardListRequestV11Schema,
  CompanyBoardPageSchema,
  CompanyBoardPageV11Schema,
  CompanyBoardSearchPageV11Schema,
  CompanyBoardSearchRequestV11Schema,
  CompanyBoardViewSchema,
  type CompanyBoardActivityPageV11,
  type CompanyBoardCommand,
  type CompanyBoardCommandResultV11,
  type CompanyBoardCommandV11,
  type CompanyBoardListRequest,
  type CompanyBoardListRequestV11,
  type CompanyBoardNativeHandlersV11,
  type CompanyBoardSearchPageV11,
  type CompanyBoardSearchRequestV11,
  type CompanyBoardView,
} from "@atum/protocol/company-board";
import { MatrixAuthorityError, type DomainIdentity, type Rpc } from "./matrix-authority.ts";
import { readBoundedJson } from "./http-body.ts";
import {
  NO_STORE_JSON_HEADERS as responseHeaders,
  UUID_LOWER_RE as UUID,
  hasJsonContentType,
} from "./http-guards.ts";

type CompanyBoardActivityRequestV11 = Parameters<CompanyBoardNativeHandlersV11["activity11"]>[1];

function parsed<T>(schema: { safeParse(value: unknown): { success: boolean; data?: T } }, value: unknown): T {
  const result = schema.safeParse(value);
  if (!result.success) throw new MatrixAuthorityError(503);
  return result.data as T;
}

function requestValue<T>(schema: { safeParse(value: unknown): { success: boolean; data?: T } }, value: unknown): T {
  const result = schema.safeParse(value);
  if (!result.success) throw new MatrixAuthorityError(400);
  return result.data as T;
}

async function body(request: Request): Promise<unknown> {
  if (!hasJsonContentType(request)) {
    throw new MatrixAuthorityError(400);
  }
  try { return await readBoundedJson(request, 32_768); } catch { throw new MatrixAuthorityError(400); }
}

type CompanyBoardLiveHandlers = CompanyBoardNativeHandlersV11 & {
  view(companyId: string): Promise<CompanyBoardView>;
};

export function createCompanyBoardNativeHandlers(actorPrincipal: string, rpc: Rpc): CompanyBoardLiveHandlers {
  if (!UUID.test(actorPrincipal)) throw new MatrixAuthorityError(403);
  return {
    async view(companyId) {
      if (!UUID.test(companyId)) throw new MatrixAuthorityError(400);
      const result = parsed(CompanyBoardViewSchema, await rpc("company_board_view", {
        p_actor: actorPrincipal, p_company: companyId,
      }));
      if (result.companyId !== companyId) throw new MatrixAuthorityError(503);
      return result;
    },
    async list(companyId, input) {
      if (!UUID.test(companyId)) throw new MatrixAuthorityError(400);
      const request = requestValue<CompanyBoardListRequest>(CompanyBoardListRequestSchema, input);
      const result = parsed(CompanyBoardPageSchema, await rpc("company_board_list", {
        p_actor: actorPrincipal, p_company: companyId, p_input: request,
      }));
      if (result.board.companyId !== companyId || result.cards.some(card => card.companyId !== companyId)) {
        throw new MatrixAuthorityError(503);
      }
      return result;
    },
    async card(companyId, cardId) {
      if (!UUID.test(companyId) || !UUID.test(cardId)) throw new MatrixAuthorityError(400);
      const result = parsed(CompanyBoardCardSchema, await rpc("company_board_card_read", {
        p_actor: actorPrincipal, p_company: companyId, p_card: cardId,
      }));
      if (result.companyId !== companyId || result.cardId !== cardId) throw new MatrixAuthorityError(503);
      return result;
    },
    async command(companyId, input) {
      if (!UUID.test(companyId)) throw new MatrixAuthorityError(400);
      const command = requestValue<CompanyBoardCommand>(CompanyBoardCommandSchema, input);
      const result = parsed(CompanyBoardCommandResponseSchema, await rpc("company_board_command", {
        p_actor: actorPrincipal, p_company: companyId, p_input: command,
      }));
      if (result.card.companyId !== companyId || result.card.cardId !== command.cardId) {
        throw new MatrixAuthorityError(503);
      }
      return result;
    },
    async list11(companyId, input) {
      if (!UUID.test(companyId)) throw new MatrixAuthorityError(400);
      const request = requestValue<CompanyBoardListRequestV11>(CompanyBoardListRequestV11Schema, input);
      const result = parsed(CompanyBoardPageV11Schema, await rpc("company_board_list_v11", {
        p_actor: actorPrincipal, p_company: companyId, p_input: request,
      }));
      if (result.board.companyId !== companyId || result.cards.some(card => card.companyId !== companyId)) {
        throw new MatrixAuthorityError(503);
      }
      return result;
    },
    async card11(companyId, cardId) {
      if (!UUID.test(companyId) || !UUID.test(cardId)) throw new MatrixAuthorityError(400);
      const result = parsed(CompanyBoardCardV11Schema, await rpc("company_board_card_read_v11", {
        p_actor: actorPrincipal, p_company: companyId, p_card: cardId,
      }));
      if (result.companyId !== companyId || result.cardId !== cardId) throw new MatrixAuthorityError(503);
      return result;
    },
    async command11(companyId, input) {
      if (!UUID.test(companyId)) throw new MatrixAuthorityError(400);
      const command = requestValue<CompanyBoardCommandV11>(CompanyBoardCommandV11Schema, input);
      const result = parsed<CompanyBoardCommandResultV11>(CompanyBoardCommandResultV11Schema,
        await rpc("company_board_command_v11", {
          p_actor: actorPrincipal, p_company: companyId, p_input: command,
        }));
      const card = result.state === "applied" ? result.card : result.currentCard;
      if (card.companyId !== companyId || card.cardId !== command.cardId) throw new MatrixAuthorityError(503);
      return result;
    },
    async search11(companyId, input) {
      if (!UUID.test(companyId)) throw new MatrixAuthorityError(400);
      const request = requestValue<CompanyBoardSearchRequestV11>(CompanyBoardSearchRequestV11Schema, input);
      const result = parsed<CompanyBoardSearchPageV11>(CompanyBoardSearchPageV11Schema,
        await rpc("company_board_search_v11", {
          p_actor: actorPrincipal, p_company: companyId, p_input: request,
        }));
      if (result.board.companyId !== companyId) throw new MatrixAuthorityError(503);
      return result;
    },
    async activity11(companyId, input) {
      if (!UUID.test(companyId)) throw new MatrixAuthorityError(400);
      const request = requestValue<CompanyBoardActivityRequestV11>(CompanyBoardActivityRequestV11Schema, input);
      const result = parsed<CompanyBoardActivityPageV11>(CompanyBoardActivityPageV11Schema,
        await rpc("company_board_activity_v11", {
          p_actor: actorPrincipal, p_company: companyId, p_input: request,
        }));
      if (result.cardId !== request.cardId) throw new MatrixAuthorityError(503);
      return result;
    },
  };
}

function failure(error: unknown): Response {
  const status = error instanceof MatrixAuthorityError && [400, 403, 404, 409].includes(error.status)
    ? error.status : 503;
  const code = status === 400 ? "invalid" : status === 403 ? "denied"
    : status === 404 ? "not_found" : status === 409 ? "conflict" : "unavailable";
  return new Response(JSON.stringify({ schemaVersion: 1, error: { code } }), { status, headers: responseHeaders });
}

/** Native Board HTTP seam mounted by the shared company authority and Board route modules. */
export function companyBoardNativeRoute(actor: DomainIdentity, rpc: Rpc, executionEnabled = false) {
  const handlers = createCompanyBoardNativeHandlers(actor.principal, rpc);
  return async (request: Request, companyId: string, path: readonly string[]): Promise<Response> => {
    try {
      const url = new URL(request.url);
      const boardVersion = request.headers.get("x-atum-company-board") ?? "1";
      if (boardVersion !== "1" && boardVersion !== "1.1") throw new MatrixAuthorityError(400);
      const capability = path.length === 1 && path[0] === "execution-capability";
      const executions = path.length === 3 && path[0] === "cards" && path[2] === "executions";
      if (capability || executions) {
        if (url.search || !UUID.test(companyId) || !["GET", "POST"].includes(request.method)
          || (capability && request.method !== "GET")) throw new MatrixAuthorityError(400);
        const value = await companyBoardExecutionHuman(rpc, actor.principal, companyId,
          capability ? undefined : path[1], executionEnabled, request.method,
          request.method === "POST" ? await body(request) : undefined);
        return new Response(JSON.stringify(value), { headers: responseHeaders });
      }
      if (request.method === "GET" && path.length === 1 && path[0] === "revision") {
        if (url.search || (await request.text()).length !== 0) throw new MatrixAuthorityError(400);
        return new Response(JSON.stringify(await handlers.view(companyId)), { headers: responseHeaders });
      }
      if (request.method === "GET" && path.length === 0) {
        const allowed = new Set(["cursor", "projectId", "ownerMemberRef", "due", "includeArchived",
          ...(boardVersion === "1.1" ? ["priority", "limit"] : [])]);
        if ([...url.searchParams.keys()].some(key => !allowed.has(key))) throw new MatrixAuthorityError(400);
        const includeArchived = url.searchParams.get("includeArchived");
        if (includeArchived !== null && includeArchived !== "true" && includeArchived !== "false") {
          throw new MatrixAuthorityError(400);
        }
        if (boardVersion === "1.1") {
          const limit = url.searchParams.get("limit");
          if (limit !== null && !/^[1-9][0-9]{0,2}$/u.test(limit)) throw new MatrixAuthorityError(400);
          const requestInput = requestValue<CompanyBoardListRequestV11>(CompanyBoardListRequestV11Schema, {
            schemaVersion: 1, cursor: url.searchParams.get("cursor"), projectId: url.searchParams.get("projectId"),
            ownerMemberRef: url.searchParams.get("ownerMemberRef"), due: url.searchParams.get("due") ?? "all",
            includeArchived: includeArchived === "true", priority: url.searchParams.get("priority"),
            limit: limit === null ? 100 : Number(limit),
          });
          return new Response(JSON.stringify(await handlers.list11(companyId, requestInput)), { headers: responseHeaders });
        }
        const requestInput = requestValue<CompanyBoardListRequest>(CompanyBoardListRequestSchema, {
          schemaVersion: 1, cursor: url.searchParams.get("cursor"), projectId: url.searchParams.get("projectId"),
          ownerMemberRef: url.searchParams.get("ownerMemberRef"), due: url.searchParams.get("due") ?? "all",
          includeArchived: includeArchived === "true",
        });
        return new Response(JSON.stringify(await handlers.list(companyId, requestInput)), { headers: responseHeaders });
      }
      if (request.method === "GET" && path.length === 2 && path[0] === "cards" && UUID.test(path[1] ?? "")) {
        if (url.search || (await request.text()).length !== 0) throw new MatrixAuthorityError(400);
        const card = boardVersion === "1.1" ? await handlers.card11(companyId, path[1]!)
          : await handlers.card(companyId, path[1]!);
        return new Response(JSON.stringify(card), { headers: responseHeaders });
      }
      if (boardVersion === "1.1" && request.method === "GET" && path.length === 3
        && path[0] === "cards" && UUID.test(path[1] ?? "") && path[2] === "activity") {
        if ([...url.searchParams.keys()].some(key => !["cursor", "limit"].includes(key))) {
          throw new MatrixAuthorityError(400);
        }
        const limit = url.searchParams.get("limit");
        if (limit !== null && !/^[1-9][0-9]{0,2}$/u.test(limit)) throw new MatrixAuthorityError(400);
        const input = requestValue<CompanyBoardActivityRequestV11>(CompanyBoardActivityRequestV11Schema, {
          schemaVersion: 1, cardId: path[1], cursor: url.searchParams.get("cursor"),
          limit: limit === null ? 100 : Number(limit),
        });
        return new Response(JSON.stringify(await handlers.activity11(companyId, input)), { headers: responseHeaders });
      }
      if (boardVersion === "1.1" && request.method === "GET" && path.length === 1 && path[0] === "search") {
        const allowed = new Set(["query", "cursor", "limit", "projectId", "ownerMemberRef", "due", "priority",
          "includeArchived"]);
        if ([...url.searchParams.keys()].some(key => !allowed.has(key))) throw new MatrixAuthorityError(400);
        const includeArchived = url.searchParams.get("includeArchived");
        if (includeArchived !== null && includeArchived !== "true" && includeArchived !== "false") {
          throw new MatrixAuthorityError(400);
        }
        const limit = url.searchParams.get("limit");
        if (limit !== null && !/^[1-9][0-9]?$/u.test(limit)) throw new MatrixAuthorityError(400);
        const input = requestValue<CompanyBoardSearchRequestV11>(CompanyBoardSearchRequestV11Schema, {
          schemaVersion: 1, query: url.searchParams.get("query"), cursor: url.searchParams.get("cursor"),
          limit: limit === null ? 50 : Number(limit), fields: ["title", "description", "checklist_text"],
          projectId: url.searchParams.get("projectId"), ownerMemberRef: url.searchParams.get("ownerMemberRef"),
          due: url.searchParams.get("due") ?? "all", priority: url.searchParams.get("priority"),
          includeArchived: includeArchived === "true",
        });
        return new Response(JSON.stringify(await handlers.search11(companyId, input)), { headers: responseHeaders });
      }
      if (request.method === "POST" && path.length === 1 && path[0] === "commands" && !url.search) {
        const parsedBody = await body(request);
        if (boardVersion === "1.1") {
          const command = requestValue<CompanyBoardCommandV11>(CompanyBoardCommandV11Schema, parsedBody);
          return new Response(JSON.stringify(await handlers.command11(companyId, command)), { headers: responseHeaders });
        }
        const command = requestValue<CompanyBoardCommand>(CompanyBoardCommandSchema, parsedBody);
        return new Response(JSON.stringify(await handlers.command(companyId, command)), { headers: responseHeaders });
      }
      throw new MatrixAuthorityError(400);
    } catch (error) { return failure(error); }
  };
}
