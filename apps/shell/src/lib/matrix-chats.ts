import { AgentChatsCompanySpaceSchema } from "@atum/protocol";
import type { AgentChatsCompanySpace } from "@atum/protocol";
import { chatView, ChatViewError } from "./chat-view.ts";
import { chatViewSessions } from "./chat-view-session.ts";
import type { ChatViewOwner } from "./chat-view-session.ts";
import { parseChatMemoryListPayload, toChatViewMemoryPolicy } from "./chat-memory-shared.ts";
import { consoleDiagnostics } from "./matrix-authority.ts";
import type { MasAuthority, MatrixDiagnostics, Rpc } from "./matrix-authority.ts";

// atum.agent-chats/1.1: the one runner both route fronts call (the cloud controller's
// `POST .../executors/{id}/chats` and the native `POST /api/matrix/v1/chats`). The caller has already
// proved who the owner is; this admits the call (the flag and the homeserver), rate-limits it per owner,
// runs the pure shaper over the owner's own Matrix session, and answers with the contract's closed
// shapes. It stores nothing and writes one structure-only line: the operation, the outcome, counts, the
// response size and the elapsed time, never a message, a query, a room, a name, a label or a token.
export const CHATS_PER_MINUTE = 30;
/** Operations running at once for one owner (per Shell instance); a third is `rate_limited` until one finishes. */
export const CHATS_MAX_IN_FLIGHT = 2;
const AGENT = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;

export interface MatrixChatsDeps {
  rpc: Rpc;
  mas: MasAuthority;
  enabled(): boolean;
  homeserverUrl(): string | undefined;
  report?: MatrixDiagnostics;
  fetch?: typeof fetch;
  now?: () => number;
}

export interface ChatsAnswer { status: number; body: unknown; headers?: Record<string, string> }
export type MatrixChatsDomain = (owner: ChatViewOwner, input: unknown, context: {
  route: "native" | "cloud"; agent?: string | null; source?: "schedule" | "owner_turn";
}) => Promise<ChatsAnswer>;

const closed = (status: number, error: string, headers?: Record<string, string>): ChatsAnswer =>
  ({ status, body: { error }, ...(headers ? { headers } : {}) });

export function matrixChats(deps: MatrixChatsDeps): MatrixChatsDomain {
  const report = deps.report ?? consoleDiagnostics;
  const now = deps.now ?? (() => performance.now());
  const inFlight = new Map<string, number>();
  let sessions: { origin: string; value: ReturnType<typeof chatViewSessions> } | undefined;
  const sessionsFor = (origin: string) => {
    if (sessions?.origin !== origin) {
      sessions = { origin, value: chatViewSessions({ mas: deps.mas, rpc: deps.rpc, homeserverUrl: origin, report,
        ...(deps.fetch ? { fetch: deps.fetch } : {}) }) };
    }
    return sessions.value;
  };

  return async (owner, input, context) => {
    const started = now();
    const counts: Record<string, number> = {};
    const op = typeof input === "object" && input !== null && !Array.isArray(input) && ["list", "read", "search"].includes(String((input as { op?: unknown }).op))
      ? String((input as { op: string }).op) : "invalid";
    let answer: ChatsAnswer, reason = "ok";
    let counted = false;
    try {
      const origin = deps.homeserverUrl();
      if (!deps.enabled() || !origin) throw new ChatViewError("unavailable", "not_configured");

      if ((inFlight.get(owner.principal) ?? 0) >= CHATS_MAX_IN_FLIGHT)
        throw Object.assign(new ChatViewError("rate_limited", "per_owner_in_flight"), { retryAfter: 1 });
      inFlight.set(owner.principal, (inFlight.get(owner.principal) ?? 0) + 1);
      counted = true;

      let verdict: { allowed: boolean; retry_after_seconds?: number } | undefined;
      try {
        const rows = await deps.rpc("check_rate_limit", { bucket_key: `chat-view:${owner.principal}`, limit_count: CHATS_PER_MINUTE, window_seconds: 60 });
        verdict = Array.isArray(rows) ? rows[0] : rows;
      } catch { throw new ChatViewError("unavailable", "rate_limit_unavailable"); }
      if (!verdict || typeof verdict.allowed !== "boolean") throw new ChatViewError("unavailable", "rate_limit_shape");
      if (!verdict.allowed) {
        const retry = Math.max(1, Math.min(60, Number(verdict.retry_after_seconds) || 60));
        throw Object.assign(new ChatViewError("rate_limited", "per_owner_budget"), { retryAfter: retry });
      }

      const readMemoryPolicy = async () => {
        let rawPolicy: unknown;
        try {
          rawPolicy = await deps.rpc("chat_memory_list", { p_owner: owner.principal });
        } catch {
          throw new ChatViewError("unavailable", "chat_memory_unavailable");
        }
        const parsed = parseChatMemoryListPayload(rawPolicy);
        if (!parsed) throw new ChatViewError("unavailable", "chat_memory_shape");
        return toChatViewMemoryPolicy(parsed);
      };

      const memoryPolicy = await readMemoryPolicy();

      const session = sessionsFor(origin);
      const body = await chatView({
        http: session.http(owner), ownerUserId: await session.matrixUserId(owner),
        note: (field, value) => { counts[field] = (counts[field] ?? 0) + value; },
        memoryPolicy,
        companySpaces: async (roomIds) => {
          let raw: unknown;
          try {
            raw = await deps.rpc("agent_chat_company_spaces", { p_owner: owner.principal, p_rooms: roomIds });
          } catch {
            throw new ChatViewError("unavailable", "company_space_unavailable");
          }
          if (raw === null || typeof raw !== "object" || Array.isArray(raw)) {
            throw new ChatViewError("unavailable", "company_space_shape");
          }
          const result: Record<string, AgentChatsCompanySpace> = {};
          for (const [roomId, value] of Object.entries(raw)) {
            if (!roomIds.includes(roomId)) throw new ChatViewError("unavailable", "company_space_scope");
            const parsed = AgentChatsCompanySpaceSchema.safeParse(value);
            if (!parsed.success) throw new ChatViewError("unavailable", "company_space_shape");
            result[roomId] = parsed.data;
          }
          return result;
        },
      }, input);

      // §6.4 + T3.10: Re-read owner chat-memory revision after Matrix I/O; any change fails closed.
      const afterPolicy = await readMemoryPolicy();
      if (afterPolicy.revision !== memoryPolicy.revision) {
        throw new ChatViewError("unavailable", "chat_memory_changed");
      }
      answer = { status: 200, body };
    } catch (error) {
      const failure = error instanceof ChatViewError ? error : new ChatViewError("unavailable", "internal");
      reason = failure.reason;
      const retryAfter = (error as { retryAfter?: number }).retryAfter;
      answer = closed(failure.status, failure.code, retryAfter ? { "Retry-After": String(retryAfter) } : undefined);
    } finally {
      if (counted) {
        const left = (inFlight.get(owner.principal) ?? 1) - 1;
        if (left > 0) inFlight.set(owner.principal, left); else inFlight.delete(owner.principal);
      }
    }
    try {
      report("atum_chat_view", {
        route: context.route, op, status: answer.status, reason, ms: Math.round(now() - started),
        bytes: new TextEncoder().encode(JSON.stringify(answer.body)).byteLength,
        agent: context.agent && AGENT.test(context.agent) ? context.agent : "none",
        ...(context.source ? { source: context.source } : {}),
        ...counts,
      });
    } catch { /* diagnostics never change an outcome */ }
    return answer;
  };
}

export type { ChatViewOwner };
