import { AudienceDraftSchema } from "@atum/protocol";
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { WebStandardStreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/webStandardStreamableHttp.js";
import { CallToolRequestSchema, ErrorCode, ListToolsRequestSchema, McpError } from "@modelcontextprotocol/sdk/types.js";
import { BoundaryError, boundedBody } from "./connection-device-flow";
import { googleOwnerTurn, ownerEventHeader, stopAfterHeader } from "./google/owner-turn";
import { MatrixAuthorityError, type MasAuthority, type Rpc } from "./matrix-authority";
import { CloudAuthorityError } from "./cloud-execution-authority";
import { ownerChatsMcpFailure } from "./owner-chats-mcp";
import { mcpAuthorizer, sameMcpBinding } from "./owner-mcp-binding";

const tools = [{
  name: "read", description: "Read Friends settings and request counts.",
  inputSchema: { type: "object" as const, properties: {}, additionalProperties: false },
}, {
  name: "propose", description: "Draft a Public Card or Friends Context update for owner review.",
  inputSchema: { type: "object" as const, required: ["operations", "selected"], additionalProperties: false, properties: {
    operations: { type: "array", minItems: 1, maxItems: 2, items: {
      type: "object", required: ["op", "target", "value"], additionalProperties: false, properties: {
        op: { const: "put_intro" }, target: { enum: ["public_card", "friends_context"] }, value: { type: "string", maxLength: 2000 },
      },
    } },
    selected: { type: "array", minItems: 1, maxItems: 2, items: { type: "integer", minimum: 0, maximum: 1 } },
  } },
}];

export function audienceMcp(deps: { issuer: string; mas: MasAuthority; rpc: Rpc }) {
  return async (request: Request): Promise<Response> => {
    let server: Server | undefined;
    try {
      if (process.env.ATUM_AUDIENCE_SCOPES_ENABLED !== "true") throw new BoundaryError(503);
      if (request.headers.has("cookie") || request.headers.has("origin")) throw new BoundaryError(403);
      if (request.method !== "POST") return new Response(null, { status: 405, headers: { Allow: "POST" } });
      if (new URL(request.url).search) throw new BoundaryError(400);
      const authorize = mcpAuthorizer(deps, request);
      const before = await authorize();
      if (before.agent === null) throw new BoundaryError(403);
      const binding = { ...before, agent: before.agent };
      const args = { p_owner: binding.owner, p_agent: binding.agent };
      let frame: unknown;
      try { frame = JSON.parse(await boundedBody(request, 20_000)); }
      catch { throw new BoundaryError(400); }
      if (!frame || typeof frame !== "object" || Array.isArray(frame)) throw new BoundaryError(400);
      const transport = new WebStandardStreamableHTTPServerTransport({ enableJsonResponse: true, maxRequestBodySize: 20_000 });
      server = new Server({ name: "atum-audience", version: "1.0.0" }, { capabilities: { tools: {} } });
      server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools }));
      server.setRequestHandler(CallToolRequestSchema, async ({ params }) => {
        const payload = params.arguments ?? {};
        if (!sameMcpBinding(before, await authorize())) throw new McpError(ErrorCode.InvalidRequest, "binding_denied");
        const rate = await deps.rpc("check_rate_limit", {
          bucket_key: `audience-mcp:${binding.owner}:${binding.agent}`, limit_count: 30, window_seconds: 60,
        });
        if ((Array.isArray(rate) ? rate[0] : rate)?.allowed !== true) {
          throw new McpError(ErrorCode.InvalidRequest, "rate_limited");
        }
        let result: unknown;
        if (params.name === "read" && !Object.keys(payload).length) {
          result = await deps.rpc("audience_agent_read", args);
        } else if (params.name === "propose" && !Object.hasOwn(payload, "action")) {
          const draft = AudienceDraftSchema.safeParse({ ...payload, action: "propose" });
          if (!draft.success || draft.data.operations.some(op => op.op !== "put_intro")) {
            throw new McpError(ErrorCode.InvalidParams, "invalid_proposal");
          }
          const turn = await Promise.resolve().then(() => googleOwnerTurn(deps.mas, deps.rpc, binding,
            ownerEventHeader(request), stopAfterHeader(request))).catch(() => null);
          if (!turn) throw new McpError(ErrorCode.InvalidRequest, "owner_turn_required");
          if (!sameMcpBinding(before, await authorize())) throw new McpError(ErrorCode.InvalidRequest, "binding_denied");
          try {
            result = await deps.rpc("audience_proposal_create", { ...args, p_room: turn.room, p_event: turn.event,
              p_generation: turn.generation, p_event_ms: turn.timestamp, p_operations: draft.data.operations,
              p_selected: draft.data.selected });
          } catch (error) {
            const status = error instanceof MatrixAuthorityError || error instanceof CloudAuthorityError ? error.status : 503;
            throw new McpError(ErrorCode.InvalidRequest, status === 403 ? "owner_turn_required"
              : status === 429 ? "proposal_limit" : status === 409 ? "proposal_conflict" : "unavailable");
          }
        } else {
          throw new McpError(ErrorCode.InvalidParams, "unsupported_tool_or_arguments");
        }
        if (!sameMcpBinding(before, await authorize())) throw new McpError(ErrorCode.InvalidRequest, "binding_denied");
        return { content: [{ type: "text" as const, text: JSON.stringify(result) }] };
      });
      await server.connect(transport);
      const response = await transport.handleRequest(request, { parsedBody: frame });
      const body = await response.arrayBuffer();
      const headers = new Headers(response.headers);
      headers.set("cache-control", "no-store");
      return new Response(body.byteLength ? body : null, { status: response.status, headers });
    } catch (error) {
      return ownerChatsMcpFailure(error instanceof BoundaryError || error instanceof MatrixAuthorityError || error instanceof CloudAuthorityError ? error.status : 503);
    } finally {
      await server?.close();
    }
  };
}
