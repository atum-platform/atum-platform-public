import type { MatrixHttp, MatrixHttpRequest, MatrixHttpResponse } from "./chat-view.ts";
import { ChatViewError, isReadOnlyMatrixRequest } from "./chat-view.ts";
import type { MasAuthority, MatrixDiagnostics, Rpc } from "./matrix-authority.ts";
import { HttpBodyTooLargeError, readBoundedText } from "./http-body.ts";

// The owner's chat-view session (migration 0255). ONE stable MAS personal-session device per owner,
// `regenerate`d (1 h tokens) and never minted per call. The token lives only in this process's memory:
// the database holds the device id, the MAS session id and an expiry, never a credential, and a cold
// instance simply regenerates. Concurrent instances can invalidate each other's token (MAS regenerate
// supersedes the previous one); the loser sees a 401 and regenerates once, and the per-owner rate limit
// bounds the churn. Nothing here sends: it hands the shaper a function that signs reads with the token.
export interface ChatViewOwner { principal: string; issuer: string; masUser: string }

export interface ChatViewSessionDeps {
  mas: Pick<MasAuthority, "session" | "userMatrixId">;
  rpc: Rpc;
  /** The Synapse client-API origin (https, no path). */
  homeserverUrl: string;
  fetch?: typeof fetch;
  now?: () => number;
  report?: MatrixDiagnostics;
}

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const DEVICE = /^ATUMCV[0-9A-F]{16}$/u;
const SESSION_ID = /^[A-Za-z0-9]{1,255}$/u;
const REFRESH_MARGIN_MS = 120_000;
const MAX_BODY_BYTES = 2 * 1024 * 1024;
const REQUEST_TIMEOUT_MS = 8_000;

interface Begin { action: "create" | "rotate"; operationId: string; deviceId: string; sessionId: string | null }
interface Held { token: string; expiresAt: number }

function parseBegin(value: unknown): Begin {
  const v = value as Record<string, unknown> | null;
  if (!v || typeof v !== "object" || Array.isArray(v) || !["create", "rotate"].includes(String(v.action))
    || typeof v.operationId !== "string" || !UUID.test(v.operationId) || typeof v.deviceId !== "string" || !DEVICE.test(v.deviceId)
    || !(v.sessionId === null || (typeof v.sessionId === "string" && SESSION_ID.test(v.sessionId)))
    || (v.action === "rotate") !== (v.sessionId !== null)) throw new ChatViewError("unavailable", "session_begin_shape");
  return v as unknown as Begin;
}

export function chatViewSessions(deps: ChatViewSessionDeps) {
  const now = deps.now ?? Date.now;
  const doFetch = deps.fetch ?? fetch;
  const origin = new URL(deps.homeserverUrl);
  if (origin.protocol !== "https:" || origin.username || origin.password || origin.search || origin.hash || origin.pathname !== "/")
    throw new ChatViewError("unavailable", "homeserver_origin_invalid");
  const held = new Map<string, Held>();
  const inflight = new Map<string, Promise<Held>>();
  const userIds = new Map<string, string>();
  const note = (event: "atum_chat_view_session", fields: Record<string, string | number | boolean>) => {
    try { deps.report?.(event, fields); } catch { /* diagnostics never change an outcome */ }
  };

  async function mint(owner: ChatViewOwner): Promise<Held> {
    let begun: Begin;
    try {
      begun = parseBegin(await deps.rpc("chat_view_begin", { p_owner: owner.principal, p_issuer: owner.issuer, p_subject: owner.masUser }));
    } catch (error) {
      if (error instanceof ChatViewError) throw error;
      throw new ChatViewError("unavailable", "session_begin_failed");
    }
    const abandon = async (session: string | null) => {
      const recorded = await deps.rpc("chat_view_abandon", { p_owner: owner.principal, p_operation: begun.operationId, p_session: session })
        .then(() => true, () => false);
      const revoked = session === null ? false : await deps.mas.session("revoke", { sessionId: session }).then(() => true, () => false);
      note("atum_chat_view_session", { outcome: "abandoned", action: begun.action, recorded, revoked });
    };
    let result: any;
    try { result = await deps.mas.session(begun.action, { kind: "chat_view", masUser: owner.masUser, deviceId: begun.deviceId, sessionId: begun.sessionId }); }
    catch {
      // A failed rotation names a known session: retire it so the next begin creates afresh. An unknown
      // create is left to the 30 s fence; its session expires within the hour by itself.
      if (begun.action === "rotate") await abandon(begun.sessionId);
      throw new ChatViewError("unavailable", "session_mas_failed");
    }
    const session = result?.data?.id, attrs = result?.data?.attributes;
    const expiresAt = Date.parse(attrs?.expires_at);
    const token = attrs?.access_token;
    if (typeof session !== "string" || !SESSION_ID.test(session) || (begun.action === "rotate" && session !== begun.sessionId)
      || typeof token !== "string" || token.length === 0 || token.length > 8192
      || !Number.isFinite(expiresAt) || expiresAt <= now() || expiresAt > now() + 3_605_000) {
      await abandon(typeof session === "string" && SESSION_ID.test(session) ? session : begun.sessionId);
      throw new ChatViewError("unavailable", "session_credential_invalid");
    }
    let accepted: unknown;
    try {
      accepted = await deps.rpc("chat_view_finish", { p_owner: owner.principal, p_operation: begun.operationId, p_session: session,
        p_expires: new Date(expiresAt).toISOString() });
    } catch { accepted = false; }
    if (accepted !== true) {
      // The credential came back but was not recorded (a newer begin superseded this one). It is useless and unrecorded.
      await abandon(session);
      throw new ChatViewError("unavailable", "session_finish_rejected");
    }
    note("atum_chat_view_session", { outcome: "ready", action: begun.action });
    return { token, expiresAt };
  }

  function token(owner: ChatViewOwner, force: boolean): Promise<Held> {
    const current = held.get(owner.principal);
    if (!force && current && current.expiresAt - now() > REFRESH_MARGIN_MS) return Promise.resolve(current);
    const pending = inflight.get(owner.principal);
    if (pending) return pending;
    const next = mint(owner).then((value) => { held.set(owner.principal, value); return value; },
      (error) => { held.delete(owner.principal); throw error; })
      .finally(() => { inflight.delete(owner.principal); });
    inflight.set(owner.principal, next);
    return next;
  }

  async function matrixUserId(owner: ChatViewOwner): Promise<string> {
    const known = userIds.get(owner.principal);
    if (known) return known;
    if (!deps.mas.userMatrixId) throw new ChatViewError("unavailable", "not_configured");
    let id: string;
    try { id = await deps.mas.userMatrixId({ issuer: owner.issuer, masUser: owner.masUser }); }
    catch { throw new ChatViewError("unavailable", "user_id_unavailable"); }
    if (!/^@[^:\s]+:\S+$/u.test(id)) throw new ChatViewError("unavailable", "user_id_invalid");
    userIds.set(owner.principal, id);
    return id;
  }

  async function bounded(response: Response): Promise<unknown> {
    if (!response.body) return null;
    try {
      const text = await readBoundedText(response, MAX_BODY_BYTES);
      try { return JSON.parse(text); } catch { return null; }
    } catch (error) {
      if (error instanceof HttpBodyTooLargeError) {
        throw new ChatViewError("unavailable", "homeserver_body_too_large");
      }
      throw error;
    }
  }

  async function send(access: Held, method: "GET" | "POST", path: string, options: MatrixHttpRequest): Promise<MatrixHttpResponse> {
    const url = new URL(path, origin);
    for (const [key, value] of Object.entries(options.query ?? {})) url.searchParams.set(key, value);
    const timeout = AbortSignal.timeout(REQUEST_TIMEOUT_MS);
    const signal = options.signal ? AbortSignal.any([timeout, options.signal]) : timeout;
    const response = await doFetch(url, {
      method, redirect: "manual", signal,
      headers: { authorization: `Bearer ${access.token}`, accept: "application/json",
        ...(method === "POST" ? { "content-type": "application/json" } : {}) },
      ...(method === "POST" ? { body: JSON.stringify(options.body ?? {}) } : {}),
    });
    const json = await bounded(response);
    return { status: response.status, json };
  }

  return {
    matrixUserId,
    /** A read-only Matrix caller for this owner. A 401 (the token was superseded) regenerates once and retries. */
    http(owner: ChatViewOwner): MatrixHttp {
      return async (method, path, options = {}) => {
        // Before any token is spent: only the fixed read-only allow-list. Never a send, receipt, key or presence
        // request, the admin API, media or a traversal (the shaper checks the same list; this is the second line).
        if (!isReadOnlyMatrixRequest(method, path, options.query, { sinceSync: options.sinceSync === true })) {
          throw new ChatViewError("unavailable", "path_refused");
        }
        const first = await send(await token(owner, false), method, path, options);
        if (first.status !== 401) return first;
        return send(await token(owner, true), method, path, options);
      };
    },
    /** Drops the in-memory token (tests; a suspended owner). */
    forget(principal: string) { held.delete(principal); },
  };
}
